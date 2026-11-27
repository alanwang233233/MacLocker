import Foundation
import UserNotifications
import MacLockerCore

// MARK: - 新盘编排器

/// 新盘出现后的编排逻辑（测试主战场）：
/// 整盘名过滤 → 防抖 → 扫描 → 属盘过滤 → 授权路由（通知 or 应用内呈现）。
public final class NewDiskCoordinator {
    /// 同一磁盘事件的防抖窗口。
    static let debounceInterval: TimeInterval = 10

    private let watcher: DiskAppearanceWatching
    private let scanner: DeviceScanner
    private let notifier: UserNotifiering
    private let now: () -> Date
    private let onDeviceFound: (BitLockerDevice) -> Void

    /// diskName → 上次处理时间。
    private var lastHandled: [String: Date] = [:]
    private var observing = false

    /// - onDeviceFound: 未授权（或通知按钮点击）时的呈现回调。
    public init(
        watcher: DiskAppearanceWatching,
        scanner: DeviceScanner,
        notifier: UserNotifiering,
        now: @escaping () -> Date = Date.init,
        onDeviceFound: @escaping (BitLockerDevice) -> Void)
    {
        self.watcher = watcher
        self.scanner = scanner
        self.notifier = notifier
        self.now = now
        self.onDeviceFound = onDeviceFound
    }

    /// 挂 watcher 回调并启动监听。
    public func start() {
        guard !observing else { return }
        observing = true
        watcher.onDiskAppeared = { [weak self] diskName in
            guard let self else { return }
            Task { await self.handleDiskAppeared(diskName) }
        }
        watcher.start()
    }

    /// 停止监听（watcher 事件不再触发处理）。
    public func stop() {
        guard observing else { return }
        observing = false
        watcher.onDiskAppeared = nil
        watcher.stop()
    }

    /// 单盘事件处理（公开供测试直接调用；生产由 watcher 回调进入）。
    public func handleDiskAppeared(_ diskName: String) async {
        // 防御性：只接受整盘名 ^disk\d+$
        guard Self.isWholeDiskName(diskName) else { return }
        // 防抖：同盘 10 秒内的重复事件忽略
        let timestamp = now()
        if let last = lastHandled[diskName],
           timestamp.timeIntervalSince(last) < Self.debounceInterval {
            return
        }
        lastHandled[diskName] = timestamp

        // 扫描失败静默返回
        guard let devices = try? await scanner.scan() else { return }
        // 过滤属于该盘的分区设备：bsdName == diskName + "s<数字>"
        let owned = devices.filter { device in
            Self.belongsTo(device: device, diskName: diskName)
        }
        guard !owned.isEmpty else { return }

        let authorized = await notifier.requestAuthorizationIfNeeded()
        for device in owned {
            if authorized {
                await notifier.notifyBitLockerDevice(device, action: { [self] in
                    onDeviceFound(device)
                })
            } else {
                onDeviceFound(device)
            }
        }
    }

    /// 整盘名判定：^disk\d+$。
    static func isWholeDiskName(_ name: String) -> Bool {
        guard name.hasPrefix("disk"), name.count > "disk".count else { return false }
        return name.dropFirst("disk".count).allSatisfy(\.isNumber)
    }

    /// 设备是否属于该盘：bsdName 形如 diskName + "s" + 数字（disk9 → disk9s2 命中，
    /// disk9、disk91s2、disk9s4x 不命中）。
    static func belongsTo(device: BitLockerDevice, diskName: String) -> Bool {
        let bsdName = device.partition.bsdName
        guard bsdName.hasPrefix(diskName) else { return false }
        let suffix = bsdName.dropFirst(diskName.count)
        guard suffix.first == "s" else { return false }
        let digits = suffix.dropFirst()
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }
}

// MARK: - 协议

/// 用户通知抽象。薄壳不可单测；编排逻辑在 NewDiskCoordinator。
public protocol UserNotifiering: AnyObject {
    /// 未授权则请求；返回是否已授权（可用于通知）。
    func requestAuthorizationIfNeeded() async -> Bool
    /// 发一条「发现 BitLocker 磁盘」通知；action 为点击「解密」按钮后的回调。
    func notifyBitLockerDevice(_ device: BitLockerDevice, action: @escaping () -> Void) async
}

// MARK: - UNUserNotificationCenter 包装

/// 生产实现：UNUserNotificationCenter 薄壳（macOS 13 可用）。
/// 点击「解密」按钮（identifier "com.alanwang.MacLocker.decrypt"）经 delegate 桥接回调 action。
/// 通知授权选项 alert + sound。运行行为（delegate 需在 app 激活时设置）留待 T3.5/T6.2 验证。
public final class UNUserNotifier: NSObject, UserNotifiering {
    /// 点击「解密」按钮的 action identifier。
    public static let decryptActionIdentifier = "com.alanwang.MacLocker.decrypt"

    private let center = UNUserNotificationCenter.current()
    private let lock = NSLock()
    private var actionsByIdentifier: [String: () -> Void] = [:]
    private var counter = 0

    public override init() {
        super.init()
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.decryptActionIdentifier,
                actions: [
                    UNNotificationAction(
                        identifier: Self.decryptActionIdentifier,
                        title: "解密",
                        options: [.foreground])
                ],
                intentIdentifiers: [],
                options: [])
        ])
    }

    /// 须在 app 激活时由上层调用：设置 delegate 桥接按钮回调。
    public func activateDelegate() {
        center.delegate = self
    }

    public func requestAuthorizationIfNeeded() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        default:
            return false
        }
    }

    public func notifyBitLockerDevice(
        _ device: BitLockerDevice, action: @escaping () -> Void
    ) async {
        let identifier: String = lock.withLock {
            counter += 1
            return "\(Self.decryptActionIdentifier).\(counter)"
        }
        lock.withLock { actionsByIdentifier[identifier] = action }

        let content = UNMutableNotificationContent()
        content.title = "发现 BitLocker 磁盘"
        let volumeName = device.partition.volumeName
        content.body = volumeName.isEmpty
            ? "磁盘 \(device.partition.bsdName) 已接入"
            : "磁盘 \(volumeName)（\(device.partition.bsdName)）已接入"
        content.sound = .default
        content.categoryIdentifier = Self.decryptActionIdentifier

        let request = UNNotificationRequest(
            identifier: identifier, content: content, trigger: nil)
        try? await center.add(request)
    }

    /// 通知被移除/过期后清理回调表。
    private func dropAction(identifier: String) {
        lock.withLock { _ = actionsByIdentifier.removeValue(forKey: identifier) }
    }
}

extension UNUserNotifier: UNUserNotificationCenterDelegate {
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        let action: (() -> Void)?
        if response.actionIdentifier == Self.decryptActionIdentifier
            || response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            action = lock.withLock { actionsByIdentifier.removeValue(forKey: identifier) }
        } else {
            action = nil
        }
        action?()
        completionHandler()
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
