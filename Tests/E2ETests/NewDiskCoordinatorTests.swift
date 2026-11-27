import Foundation
import Testing
import MacLockerCore
import MacLockerHelperCore
@testable import MacLockerApp

// MARK: - 替身

/// 可手动触发事件的 watcher 替身。
final class FakeWatcher: @unchecked Sendable, DiskAppearanceWatching {
    var onDiskAppeared: ((String) -> Void)?
    private let lock = NSLock()
    private(set) var started = false
    private(set) var stopped = false

    func start() { lock.withLock { started = true } }
    func stop() { lock.withLock { stopped = true } }

    func emit(_ diskName: String) {
        onDiskAppeared?(diskName)
    }
}

/// 可编程假进程执行器：返回预置字节或失败（nil），记录调用次数。
final class FakePlistRunner: @unchecked Sendable, ProcessRunning {
    private let lock = NSLock()
    private var _next: Data?
    private var _calls = 0

    var calls: Int { lock.withLock { _calls } }

    init(next: Data?) {
        _next = next
    }

    func run(command: String, arguments: [String]) -> Data? {
        lock.withLock {
            _calls += 1
            return _next
        }
    }
}

/// 通知器替身：授权开关可调，记录 notify 的设备与注册的 action。
final class FakeNotifier: @unchecked Sendable, UserNotifiering {
    private let lock = NSLock()
    var authorized: Bool
    private var _notifiedDevices: [BitLockerDevice] = []
    private var _registeredActions: [() -> Void] = []

    var notifiedDevices: [BitLockerDevice] { lock.withLock { _notifiedDevices } }
    var registeredActions: [() -> Void] { lock.withLock { _registeredActions } }

    init(authorized: Bool) {
        self.authorized = authorized
    }

    func requestAuthorizationIfNeeded() async -> Bool {
        lock.withLock { authorized }
    }

    func notifyBitLockerDevice(_ device: BitLockerDevice, action: @escaping () -> Void) async {
        lock.withLock {
            _notifiedDevices.append(device)
            _registeredActions.append(action)
        }
    }
}

/// 记录 onDeviceFound 被调用的设备。
final class OnDeviceFoundRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _devices: [BitLockerDevice] = []
    var devices: [BitLockerDevice] { lock.withLock { _devices } }

    func record(_ device: BitLockerDevice) {
        lock.withLock { _devices.append(device) }
    }
}

// MARK: - 夹具

@Suite
struct NewDiskCoordinatorTests {

    /// 固定时钟：从 base 起步，advance 可推进。
    private final class FixedClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ base: Date) { current = base }
        var now: Date { lock.withLock { current } }
        func advance(seconds: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }
    }

    /// 把 (bsdName, volumeName) 列表编成 diskutil list -plist 形态的内存夹具。
    private static func makePlist(partitions: [(bsdName: String, volumeName: String)]) throws -> Data {
        // 按 bsdName 中的盘号分组到所属整盘 dict
        var diskNumbers: [Int: [[String: Any]]] = [:]
        for partition in partitions {
            let number = Int(partition.bsdName
                .dropFirst("disk".count)
                .prefix(while: \.isNumber)) ?? 0
            let part: [String: Any] = [
                "DeviceIdentifier": partition.bsdName,
                "Content": "Microsoft Basic Data",
                "Size": 100_000_000,
                "VolumeName": partition.volumeName,
            ]
            diskNumbers[number, default: []].append(part)
        }
        let disks: [[String: Any]] = diskNumbers
            .sorted { $0.key < $1.key }
            .map { key, value in ["DeviceIdentifier": "disk\(key)", "Partitions": value] }
        let root: [String: Any] = ["AllDisksAndPartitions": disks]
        return try PropertyListSerialization.data(
            fromPropertyList: root, format: .xml, options: 0)
    }

    /// 组装被测对象与全部替身。
    /// - partitions: 扫描将返回的设备（经真实 DeviceScanner 管线）。
    /// - scanFails: true 时 diskutil 调用返回 nil（扫描失败）。
    @MainActor
    private func makeSUT(
        partitions: [(bsdName: String, volumeName: String)] = [],
        scanFails: Bool = false,
        authorized: Bool = true,
        now: @escaping () -> Date
    ) throws -> (NewDiskCoordinator, FakeWatcher, FakePlistRunner, FakeNotifier, OnDeviceFoundRecorder) {
        let watcher = FakeWatcher()
        let runner = FakePlistRunner(next: scanFails ? nil : try Self.makePlist(partitions: partitions))
        let gateway = FakeGateway()
        gateway.passAll = true
        let scanner = DeviceScanner(processRunner: runner, gateway: gateway)
        let notifier = FakeNotifier(authorized: authorized)
        let recorder = OnDeviceFoundRecorder()
        let coordinator = NewDiskCoordinator(
            watcher: watcher,
            scanner: scanner,
            notifier: notifier,
            now: now,
            onDeviceFound: { recorder.record($0) })
        return (coordinator, watcher, runner, notifier, recorder)
    }

    // MARK: 整盘名过滤

    @Test("非整盘名直接忽略（disk9s4、空串、disk 前缀不符）")
    @MainActor
    func ignoresNonWholeDiskNames() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, _, runner, notifier, recorder) = try makeSUT(
            partitions: [("disk9s2", "VOL")],
            now: { clock.now })
        for name in ["disk9s4", "disk", "disks9", "mydisk9", "disk9x", ""] {
            await coordinator.handleDiskAppeared(name)
        }
        #expect(runner.calls == 0)
        #expect(notifier.notifiedDevices.isEmpty)
        #expect(recorder.devices.isEmpty)
    }

    // MARK: 扫描失败静默

    @Test("扫描失败静默返回：不通知、不回调")
    @MainActor
    func scanFailureIsSilent() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, _, _, notifier, recorder) = try makeSUT(
            scanFails: true,
            authorized: true,
            now: { clock.now })
        await coordinator.handleDiskAppeared("disk9")
        #expect(notifier.notifiedDevices.isEmpty)
        #expect(recorder.devices.isEmpty)
    }

    // MARK: 防抖

    @Test("防抖：同盘 5 秒内二次事件被忽略，跨 10 秒后再次处理")
    @MainActor
    func debounceSameDisk() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, _, runner, notifier, recorder) = try makeSUT(
            partitions: [("disk9s2", "VOL")],
            authorized: true,
            now: { clock.now })

        await coordinator.handleDiskAppeared("disk9")
        clock.advance(seconds: 5)
        await coordinator.handleDiskAppeared("disk9")   // 10 秒内 → 忽略
        #expect(runner.calls == 1)
        #expect(notifier.notifiedDevices.count == 1)

        clock.advance(seconds: 10)
        await coordinator.handleDiskAppeared("disk9")   // 跨 10 秒 → 处理
        #expect(runner.calls == 2)
        #expect(notifier.notifiedDevices.count == 2)
    }

    @Test("防抖：不同盘互不影响（disk9 后 disk10 立即处理）")
    @MainActor
    func debouncePerDisk() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, _, runner, _, _) = try makeSUT(now: { clock.now })
        await coordinator.handleDiskAppeared("disk9")
        await coordinator.handleDiskAppeared("disk10")
        #expect(runner.calls == 2)
    }

    // MARK: 属盘过滤

    @Test("disk9 事件只路由 disk9s* 设备，其他盘设备不出现")
    @MainActor
    func filtersDevicesBelongingToDisk() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, _, _, notifier, recorder) = try makeSUT(
            partitions: [("disk9s1", "A"), ("disk9s2", "B"), ("disk10s1", "C")],
            authorized: true,
            now: { clock.now })

        await coordinator.handleDiskAppeared("disk9")
        #expect(notifier.notifiedDevices.map { $0.partition.bsdName } == ["disk9s1", "disk9s2"])
        #expect(recorder.devices.isEmpty)   // 授权路径：呈现回调待点击 action 才触发
    }

    @Test("分区号前缀防御：disk9 事件不匹配无分区号盘名与相邻盘号")
    @MainActor
    func prefixMatchRequiresSPlusDigits() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        // 无分区号与相邻盘号（disk91s2 属 disk91）都不属于 disk9 事件
        let (coordinator, _, runner, notifier, _) = try makeSUT(
            partitions: [("disk91s2", "X")],
            authorized: true,
            now: { clock.now })

        await coordinator.handleDiskAppeared("disk9")
        #expect(runner.calls == 1)   // 扫描发生了
        #expect(notifier.notifiedDevices.isEmpty)
    }

    // MARK: 授权路由

    @Test("授权 true：走 notify 路径，action 执行 onDeviceFound")
    @MainActor
    func authorizedNotifies() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, _, _, notifier, recorder) = try makeSUT(
            partitions: [("disk9s2", "VOL")],
            authorized: true,
            now: { clock.now })

        await coordinator.handleDiskAppeared("disk9")
        #expect(notifier.notifiedDevices.map { $0.partition.bsdName } == ["disk9s2"])
        // 点击通知按钮 → onDeviceFound(设备)
        let action = try #require(notifier.registeredActions.first)
        action()
        #expect(recorder.devices.map { $0.partition.bsdName } == ["disk9s2"])
    }

    @Test("授权 false：直接 onDeviceFound（应用内呈现），不 notify")
    @MainActor
    func unauthorizedFallsBackInApp() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, _, _, notifier, recorder) = try makeSUT(
            partitions: [("disk9s2", "VOL")],
            authorized: false,
            now: { clock.now })

        await coordinator.handleDiskAppeared("disk9")
        #expect(notifier.notifiedDevices.isEmpty)
        #expect(recorder.devices.map { $0.partition.bsdName } == ["disk9s2"])
    }

    @Test("多设备同盘：notify 每个设备各一次")
    @MainActor
    func notifiesEachDeviceOnce() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, _, _, notifier, recorder) = try makeSUT(
            partitions: [("disk9s1", "A"), ("disk9s2", "B")],
            authorized: true,
            now: { clock.now })

        await coordinator.handleDiskAppeared("disk9")
        #expect(notifier.notifiedDevices.count == 2)
        #expect(recorder.devices.isEmpty)   // 仅注册 action，尚未点击
    }

    // MARK: start / stop

    @Test("start 把回调接到 watcher 并启动；stop 后 watcher 事件不再触发处理")
    @MainActor
    func startStopWiring() async throws {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_000_000))
        let (coordinator, watcher, _, _, recorder) = try makeSUT(
            partitions: [("disk9s2", "VOL")],
            authorized: false,
            now: { clock.now })

        coordinator.start()
        #expect(watcher.started)
        #expect(watcher.onDiskAppeared != nil)

        watcher.emit("disk9")
        // 回调经 Task 进入 async 处理，轮询等待落地
        let deadline = Date().addingTimeInterval(2)
        while recorder.devices.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(recorder.devices.count == 1)

        coordinator.stop()
        #expect(watcher.stopped)
        watcher.emit("disk9")
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(recorder.devices.count == 1)   // stop 后不再处理
    }
}
