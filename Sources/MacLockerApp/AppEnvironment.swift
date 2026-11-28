import Foundation
import SwiftUI
import MacLockerCore
import MacLockerHelperCore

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
    let registrationChecker: SMAppServiceRegistrationChecker
    let promptedGateway: PromptedGateway
    /// 可热替换网关：helper 注册状态变化时随依赖刷新切换通道。
    let gatewayBox: GatewayBox
    /// 兼容旧引用（视图层）：当前网关即容器本身。
    var gateway: any PrivilegedGateway { gatewayBox }
    let notifier: UNUserNotifier
    let coordinator: NewDiskCoordinator
    let ntfsMounter: NTFSConvenienceMounter
    let listModel: DeviceListModel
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

    private init() {
        operationLog = OperationLog(
            directory: NSHomeDirectory() + "/Library/Logs/MacLocker")

        let registrationChecker = SMAppServiceRegistrationChecker()
        self.registrationChecker = registrationChecker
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
        ntfsMounter = NTFSConvenienceMounter(hdiutil: HdiutilProcessRunner())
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

    /// 在设置中注册特权 helper（首次安装授权），完成后刷新依赖状态。
    func registerHelper() async {
        isRegisteringHelper = true
        let result = await SMAppServiceRegistrationChecker.register()
        switch result {
        case .success:
            helperRegistrationMessage = "特权助手已启用"
            operationLog.append("helper register ok")
        case .failure(let error):
            helperRegistrationMessage = "启用失败：\(error.localizedDescription)"
            operationLog.append("helper register fail: \(error.localizedDescription)")
        }
        isRegisteringHelper = false
        refreshDependencies()
    }

    // MARK: 设备操作

    /// 刷新设备列表。
    func refreshDevices() async {
        operationLog.append("scan start")
        await listModel.refresh()
        operationLog.append(
            "scan done phase=\(listModel.phase) devices=\(listModel.devices.count)")
    }

    /// 断开已挂载的设备（unmount 后刷新列表）。
    func unmount(_ device: BitLockerDevice) async {
        guard case .alreadyMounted(let mountPoint) = device.state else { return }
        let outcome = await gateway.unmount(mountPoint: mountPoint)
        operationLog.append(
            "unmount mountPoint=\(mountPoint) ok=\(outcome.ok)"
            + (outcome.ok ? "" : " error=\(outcome.errorMessage ?? "未知")"))
        if !outcome.ok {
            ntfsMountMessage = outcome.errorMessage ?? "卸载失败"
        }
        await refreshDevices()
    }

    /// 在 Finder 中打开挂载目录。
    func openMountPoint(_ mountPoint: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: mountPoint))
    }

    /// 在 Finder 中打开日志文件夹（不存在时先创建）。
    func openLogFolder() {
        NSWorkspace.shared.open(operationLog.ensureDirectoryAndURL())
    }

    /// 手动尝试挂载 NTFS（已挂载设备行上的「挂载 NTFS」按钮）。
    func mountNTFS(at mountPoint: String) {
        let dislockerFile = (mountPoint as NSString).appendingPathComponent("dislocker-file")
        do {
            let paths = try ntfsMounter.mountNTFS(dislockerFilePath: dislockerFile)
            ntfsMountMessage = paths.isEmpty
                ? "未挂出 NTFS 卷（可能未安装 NTFS 驱动）"
                : "已挂载 NTFS：\(paths.joined(separator: "、"))"
            operationLog.append("mount ntfs mountPoint=\(mountPoint) ok=\(!paths.isEmpty)")
        } catch let error as HdiutilAttachError {
            ntfsMountMessage = Self.ntfsFailureMessage(error)
            operationLog.append("mount ntfs fail mountPoint=\(mountPoint): \(Self.ntfsFailureMessage(error))")
        } catch {
            ntfsMountMessage = "NTFS 挂载失败：\(error.localizedDescription)"
            operationLog.append("mount ntfs fail mountPoint=\(mountPoint): \(error.localizedDescription)")
        }
    }

    /// 解密成功回调（来自 DecryptFlowModel.onMounted）：刷新列表 + 可选自动挂载 NTFS。
    func handleMountSucceeded(mountPoint: String, pid: Int32) {
        operationLog.append("mount ok mountPoint=\(mountPoint) pid=\(pid)")
        Task {
            await refreshDevices()
            handleAutoMount(outcome: .success(mountPoint: mountPoint, pid: pid))
        }
    }

    /// 自动挂载编排：仅当设置开启时对 dislocker-file 调用 mountNTFS，结果写入提示。
    func handleAutoMount(outcome: GatewayMountOutcome) {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.autoMountNTFS),
              let mountPoint = outcome.mountPoint else { return }
        let dislockerFile = (mountPoint as NSString).appendingPathComponent("dislocker-file")
        do {
            let paths = try ntfsMounter.mountNTFS(dislockerFilePath: dislockerFile)
            ntfsMountMessage = paths.isEmpty
                ? "自动挂载 NTFS：未挂出卷（可能未安装 NTFS 驱动）"
                : "已自动挂载 NTFS：\(paths.joined(separator: "、"))"
        } catch let error as HdiutilAttachError {
            ntfsMountMessage = "自动挂载 NTFS 失败：" + Self.ntfsFailureMessage(error)
        } catch {
            ntfsMountMessage = "自动挂载 NTFS 失败：\(error.localizedDescription)"
        }
    }

    /// HdiutilAttachError → 用户可读文案。
    private static func ntfsFailureMessage(_ error: HdiutilAttachError) -> String {
        switch error {
        case .hdiutilFailed(let code):
            return "hdiutil 执行失败（退出码 \(code)），请确认已安装 NTFS 驱动"
        case .imageNotFound:
            return "dislocker-file 不存在，解密可能未完成"
        }
    }
}
