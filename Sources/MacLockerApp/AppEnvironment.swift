import Combine
import Foundation
import SwiftUI
import MacLockerCore
import MacLockerHelperCore
import ServiceManagement

// MARK: - 设置键常量

enum SettingsKeys {
    /// 解密成功后自动尝试挂载 NTFS。
    static let autoMountNTFS = "autoMountNTFS"
    /// 默认只读挂载。
    static let readOnlyDefault = "readOnlyDefault"
    /// 新 BitLocker 磁盘接入时提醒。
    static let notifyOnNewDisk = "notifyOnNewDisk"
}

// MARK: - 装配容器

/// 应用级装配容器：构建生产对象图并承载跨视图的应用状态。
/// 视图保持 dumb，全部业务编排收敛在此；自身 IO 仅限依赖检查与设置读取。
@MainActor
final class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()

    // MARK: 生产对象图（T3.5 装配）

    let dependencyChecker: DependencyChecker
    /// 经典 launchd 注册检查（plist 物理存在即已注册）。
    let registrationChecker: ClassicLaunchdChecker
    let promptedGateway: PromptedGateway
    /// 管理员授权 shell（registerHelper 经它跑安装脚本；与 PromptedGateway 各自独立实例）。
    let adminShell: OsascriptShellExecutor
    /// 可热替换网关：helper 注册状态变化时随依赖刷新切换通道。
    let gatewayBox: GatewayBox
    /// 兼容旧引用（视图层）：当前网关即容器本身。
    var gateway: any PrivilegedGateway { gatewayBox }
    let notifier: UNUserNotifier
    let coordinator: NewDiskCoordinator
    let listModel: DeviceListModel
    private var listModelCancellable: AnyCancellable?
    /// 操作日志（~/Library/Logs/MacLocker/operations.log）——QA 排查挂载失败线索。
    let operationLog: OperationLog

    // MARK: 应用状态（驱动 UI）

    /// 三项依赖检测结果；nil = 尚未检查。
    @Published var report: DependencyReport?
    /// sheet(item:) 驱动的密码面板目标设备。
    @Published var pendingDevice: BitLockerDevice?
    /// NTFS 便利挂载结果提示（成功与失败共用一行文案）。
    @Published var ntfsMountMessage: String?
    /// helper 注册动作进行中/结果提示。
    @Published var helperRegistrationMessage: String?
    @Published var isRegisteringHelper = false
    /// 解密挂载点 → 已挂出的 NTFS 卷路径。「打开目录」据此优先打开 NTFS 卷目录
    ///（挂载 NTFS 成功写入，断开设备清除）。
    @Published private(set) var ntfsVolumeByMountPoint: [String: String] = [:]
    /// 正在执行 unmount / 挂载 NTFS 的解密挂载点集合——设备卡片据此禁用按钮并显示进度。
    @Published var inFlightMountPoints: Set<String> = []

    private init() {
        operationLog = OperationLog(
            directory: NSHomeDirectory() + "/Library/Logs/MacLocker")

        let registrationChecker = ClassicLaunchdChecker()
        self.registrationChecker = registrationChecker
        self.adminShell = OsascriptShellExecutor()
        dependencyChecker = DependencyChecker.production(
            helperRegistered: { [registrationChecker] in registrationChecker.isRegistered() })

        let prompted = PromptedGateway(
            shell: OsascriptShellExecutor(),
            mountRoot: "/Volumes",
            dislockerPath: Bundle.main.resourceURL?
                .appendingPathComponent("bin/dislocker").path ?? "bin/dislocker",
            logDirectory: NSHomeDirectory() + "/Library/Logs/MacLocker")
        self.promptedGateway = prompted
        // 网关装进可热替换容器：refreshDependencies 时按最新注册状态切换通道，
        // 避免「启动时未注册 → 之后注册成功仍困在降级模式」的陈旧网关缺陷。
        gatewayBox = GatewayBox(initial: Self.makeGateway(
            checker: registrationChecker, prompted: prompted, connectionFactory: {
                NSXPCConnectionFactory().make()
            }))

        let scanner = DeviceScanner(
            processRunner: DiskUtilProcessRunner(),
            gateway: gatewayBox,
            mountedPointsProvider: { [gatewayBox] in await gatewayBox.activeMounts() })
        scanner.onEvent = { [operationLog] event in operationLog.append(event) }
        listModel = DeviceListModel(scanner: scanner)

        notifier = UNUserNotifier()
        coordinator = NewDiskCoordinator(
            watcher: DiskArbitrationWatcher(),
            scanner: scanner,
            notifier: notifier,
            onDeviceFound: { device in
                // 经静态 shared 延迟取实例：init 期间捕获 self 尚不合法。
                Task { @MainActor in AppEnvironment.shared.pendingDevice = device }
            })
        // 视图只订阅 env（AppEnvironment）；listModel 是嵌套 ObservableObject，
        // 其 @Published 变化不会自动传播——init 末尾手动转发，否则设备列表/状态
        // 变化后 UI 不刷新（曾是「启动不显示分区」「解密后卡片不变」的根因）。
        listModelCancellable = listModel.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    // MARK: 生命周期

    /// 启动编排：依赖检查 → 通知开启且依赖就绪时启动新盘监听。
    func start() {
        refreshDependencies()
        if UserDefaults.standard.bool(forKey: SettingsKeys.notifyOnNewDisk),
           report?.allReady == true {
            coordinator.start()
        }
    }

    /// 重新检查三项依赖；网关按最新注册状态热切换。
    func refreshDependencies() {
        report = dependencyChecker.check()
        gatewayBox.swap(Self.makeGateway(
            checker: registrationChecker, prompted: promptedGateway, connectionFactory: {
                NSXPCConnectionFactory().make()
            }))
        operationLog.append(
            "refresh deps registered=\(report?.helperRegistered ?? false) gateway=\(gatewayBox.modeDescription)")
    }

    /// 按注册状态构建网关：已注册 → Helper XPC 通道；否则降级 osascript 通道。
    private static func makeGateway(
        checker: HelperRegistrationChecking, prompted: PromptedGateway,
        connectionFactory: @escaping () -> (any HelperXPCConnection)?
    ) -> any PrivilegedGateway {
        GatewayFactory.auto(
            registrationChecker: checker,
            connectionFactory: connectionFactory,
            prompted: prompted)
    }

    /// 设置开关变化时同步启停新盘监听。
    func setNotificationsEnabled(_ enabled: Bool) {
        if enabled {
            coordinator.start()
        } else {
            coordinator.stop()
        }
    }

    // MARK: 依赖修复

    /// 在设置中注册特权 helper（经典 launchd 经典安装），完成后刷新依赖状态。
    /// 流程：清 BTM 遗留注册 → 渲染 plist 写暂存 → 管理员授权跑安装脚本 → 刷新依赖。
    func registerHelper() async {
        isRegisteringHelper = true

        // 1) 先清 SMAppService/BTM 遗留注册（幂等，忽略失败）。
        try? await SMAppService.daemon(plistName: HelperService.daemonPlistName).unregister()

        // 2) 渲染 plist 并写入用户可写的暂存路径（留存排查线索）。
        let helperExecutablePath = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchServices/MacLockerHelper")
            .path
        let plistXML = ClassicDaemonSupport.renderPlist(helperExecutablePath: helperExecutablePath)
        let staging = ClassicDaemonSupport.stagingPath()
        do {
            try plistXML.write(toFile: staging, atomically: true, encoding: .utf8)
        } catch {
            helperRegistrationMessage = "启用失败：无法写入暂存文件（\(error.localizedDescription)）"
            operationLog.append(
                "helper register fail: staging write error \(error.localizedDescription)")
            isRegisteringHelper = false
            refreshDependencies()
            return
        }

        // 3) 经 osascript 管理员授权执行安装脚本（写 LaunchDaemons + bootstrap）。
        let (code, output) = await adminShell.run(
            script: ClassicDaemonSupport.installAppleScript(stagingPath: staging))

        // 4) 依据 shell 退出码给出结果提示与操作日志。
        if code == 0 {
            helperRegistrationMessage = "特权助手已启用"
            operationLog.append("helper register ok")
        } else {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            helperRegistrationMessage = "启用失败：\(detail.isEmpty ? "退出码 \(code)" : detail)"
            operationLog.append(
                "helper register fail: exit=\(code) \(detail.isEmpty ? "" : detail)")
        }
        isRegisteringHelper = false

        // 5) 依赖刷新：checker 因 plist 落地而翻转，网关随之切到 HelperClient（XPC）。
        refreshDependencies()
    }

    // MARK: 设备操作

    /// 刷新设备列表。
    func refreshDevices() async {
        operationLog.append("scan start")
        await listModel.refresh()
        operationLog.append(
            "scan done phase=\(listModel.phase) devices=\(listModel.devices.count)")
        // UI 状态判定追踪：每台设备的最终展示状态
        let states = listModel.devices.map { device -> String in
            switch device.state {
            case .notDecrypted: return "\(device.partition.bsdName)=notDecrypted"
            case .alreadyMounted(let mp): return "\(device.partition.bsdName)=mounted(\(mp))"
            }
        }
        operationLog.append("ui states: \(states.joined(separator: ", "))")
    }

    /// 断开已挂载的设备（unmount 后刷新列表）。失败写入 ntfsMountMessage（UI 横幅可见）。
    /// 期间设备卡片呈忙碌态（inFlightMountPoints）；成功后清除 NTFS 卷映射。
    func unmount(_ device: BitLockerDevice) async {
        guard case .alreadyMounted(let mountPoint) = device.state else { return }
        inFlightMountPoints.insert(mountPoint)
        defer { inFlightMountPoints.remove(mountPoint) }
        let outcome = await gateway.unmount(mountPoint: mountPoint)
        operationLog.append(
            "unmount mountPoint=\(mountPoint) ok=\(outcome.ok)"
            + (outcome.ok ? "" : " error=\(outcome.errorMessage ?? "未知")"))
        if outcome.ok {
            ntfsVolumeByMountPoint.removeValue(forKey: mountPoint)
        } else {
            ntfsMountMessage = "卸载失败：\(outcome.errorMessage ?? "未知")"
        }
        await refreshDevices()
    }

    /// 在 Finder 中打开挂载目录（挂载 NTFS 后优先打开 NTFS 卷目录；
    /// open 失败时兜底为 Finder 选中显示）。
    func openMountPoint(_ mountPoint: String) {
        let target = OpenTargetResolver.resolveOpenTarget(
            mountPoint: mountPoint, ntfsVolumeByMountPoint: ntfsVolumeByMountPoint)
        let url = URL(fileURLWithPath: target)
        if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// 在 Finder 中打开日志文件夹（不存在时先创建）。
    func openLogFolder() {
        NSWorkspace.shared.open(operationLog.ensureDirectoryAndURL())
    }

    /// 手动尝试挂载 NTFS（已挂载设备行上的「挂载 NTFS」按钮）。
    /// 经网关（root 助手执行 hdiutil attach）——root 属主 FUSE 目录对用户不可读，
    /// 用户态 hdiutil 无法完成此步骤。
    func mountNTFS(at mountPoint: String) async {
        let dislockerFile = (mountPoint as NSString).appendingPathComponent("dislocker-file")
        inFlightMountPoints.insert(mountPoint)
        defer { inFlightMountPoints.remove(mountPoint) }
        let outcome = await gatewayBox.attachNTFS(
            dislockerFilePath: dislockerFile,
            readOnly: UserDefaults.standard.bool(forKey: SettingsKeys.readOnlyDefault))
        if outcome.ok, let mountedPoint = outcome.mountPoint {
            ntfsVolumeByMountPoint[mountPoint] = mountedPoint
            var message = "已挂载 NTFS：\(mountedPoint)"
            if let extra = outcome.errorMessage {
                message += "（\(extra)）"
            }
            ntfsMountMessage = message
            operationLog.append("mount ntfs mountPoint=\(mountPoint) ok=true point=\(mountedPoint)")
        } else {
            let failure = outcome.errorMessage ?? "未挂出 NTFS 卷（可能未安装 NTFS 驱动）"
            ntfsMountMessage = failure
            operationLog.append("mount ntfs fail mountPoint=\(mountPoint): \(failure)")
        }
    }

    /// 解密成功回调（来自 DecryptFlowModel.onMounted）：刷新列表 + 可选自动挂载 NTFS。
    func handleMountSucceeded(mountPoint: String, pid: Int32) {
        operationLog.append("mount ok mountPoint=\(mountPoint) pid=\(pid)")
        Task {
            await refreshDevices()
            await handleAutoMount(outcome: .success(mountPoint: mountPoint, pid: pid))
        }
    }

    /// 自动挂载编排：仅当设置开启时经网关对 dislocker-file 执行 attachNTFS，结果写入提示。
    func handleAutoMount(outcome: GatewayMountOutcome) async {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.autoMountNTFS),
              let mountPoint = outcome.mountPoint else { return }
        let dislockerFile = (mountPoint as NSString).appendingPathComponent("dislocker-file")
        inFlightMountPoints.insert(mountPoint)
        defer { inFlightMountPoints.remove(mountPoint) }
        let attachOutcome = await gatewayBox.attachNTFS(
            dislockerFilePath: dislockerFile,
            readOnly: UserDefaults.standard.bool(forKey: SettingsKeys.readOnlyDefault))
        if attachOutcome.ok, let mountedPoint = attachOutcome.mountPoint {
            ntfsVolumeByMountPoint[mountPoint] = mountedPoint
            var message = "已自动挂载 NTFS：\(mountedPoint)"
            if let extra = attachOutcome.errorMessage {
                message += "（\(extra)）"
            }
            ntfsMountMessage = message
        } else {
            let failure = attachOutcome.errorMessage ?? "未挂出卷（可能未安装 NTFS 驱动）"
            ntfsMountMessage = "自动挂载 NTFS 失败：\(failure)"
        }
    }
}
