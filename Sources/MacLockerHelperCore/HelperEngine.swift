import Foundation
import MacLockerCore

/// Helper XPC 引擎：实现 MacLockerHelperXPC，串起探测/挂载/卸载/台账。
/// 依赖全部注入（sectorReader / launcher / registry / configuration），方法同步实现。
public final class HelperEngine: NSObject, MacLockerHelperXPC {
    private let configuration: HelperConfiguration
    private let sectorReader: RawSectorReader
    private let launcher: DislockerLauncher
    private let registry: MountRegistry

    public init(
        configuration: HelperConfiguration, sectorReader: RawSectorReader,
        launcher: DislockerLauncher, registry: MountRegistry
    ) {
        self.configuration = configuration
        self.sectorReader = sectorReader
        self.launcher = launcher
        self.registry = registry
        super.init()
    }

    // MARK: - probeDevices

    public func probeDevices(
        _ request: XPCProbeRequest, reply: @escaping (XPCProbeResult) -> Void
    ) {
        let items = request.devicePaths.map { devicePath -> XPCProbeItem in
            do {
                let sector = try sectorReader.readBootSector(path: devicePath)
                let hasSignature = BitLockerProbe.hasSignature(inSector: sector)
                return XPCProbeItem(
                    devicePath: devicePath, hasBitLockerSignature: hasSignature,
                    errorMessage: nil)
            } catch {
                return XPCProbeItem(
                    devicePath: devicePath, hasBitLockerSignature: false,
                    errorMessage: "引导扇区读取失败：\(error)")
            }
        }
        reply(XPCProbeResult(items: items))
    }

    // MARK: - mount

    public func mount(
        _ request: XPCMountRequest, reply: @escaping (XPCMountResponse) -> Void
    ) {
        guard let credentials = request.credentials.toCore() else {
            reply(failureResponse("凭据无效"))
            return
        }

        let mountPoint = MountPathPlanner.uniqueMountPath(
            label: request.labelHint, bsdName: request.bsdName,
            taken: registry.takenMountPoints(), root: configuration.mountRoot)

        do {
            try FileManager.default.createDirectory(
                atPath: mountPoint, withIntermediateDirectories: true)
        } catch {
            reply(failureResponse("无法创建挂载点：\(error)"))
            return
        }

        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: request.devicePath, mountPoint: mountPoint,
            credentials: credentials, readOnly: request.readOnly,
            dislockerPath: configuration.dislockerPath)

        switch launcher.mount(spec: spec) {
        case .mounted(let pid, let mountedPoint):
            registry.add(MountRecord(
                mountPoint: mountedPoint, devicePath: request.devicePath,
                pid: pid, readOnly: request.readOnly))
            reply(XPCMountResponse(
                ok: true, mountPoint: mountedPoint, dislockerPID: pid, errorMessage: nil))
        case .spawnFailed(let message):
            cleanupFailedMountPoint(mountPoint)
            reply(failureResponse("启动 dislocker 失败：\(message)"))
        case .readinessTimeout(let timedOutPoint, _):
            cleanupFailedMountPoint(timedOutPoint)
            reply(failureResponse("解密超时：密码可能不正确或磁盘无响应"))
        }
    }

    // MARK: - unmount

    public func unmount(
        _ mountPoint: String, reply: @escaping (XPCMountResponse) -> Void
    ) {
        guard mountPoint.hasPrefix(configuration.mountRoot) else {
            reply(failureResponse("非法挂载点路径"))
            return
        }
        guard let record = registry.record(at: mountPoint) else {
            reply(failureResponse("挂载点未注册"))
            return
        }
        switch launcher.unmount(mountPoint: mountPoint, pid: record.pid) {
        case .unmounted:
            registry.remove(mountPoint: mountPoint)
            reply(XPCMountResponse(
                ok: true, mountPoint: mountPoint, dislockerPID: nil, errorMessage: nil))
        case .processKillFailed:
            reply(failureResponse("终止解密进程失败"))
        }
    }

    // MARK: - activeMounts / helperVersion

    public func activeMounts(reply: @escaping (NSArray) -> Void) {
        let statuses = registry.records().map { record in
            XPCMountStatus(
                mountPoint: record.mountPoint, devicePath: record.devicePath,
                pid: record.pid, readOnly: record.readOnly)
        }
        reply(NSArray(array: statuses))
    }

    public func helperVersion(reply: @escaping (String) -> Void) {
        reply(CoreInfo.version)
    }

    // MARK: - 私有辅助

    private func failureResponse(_ message: String) -> XPCMountResponse {
        XPCMountResponse(ok: false, mountPoint: nil, dislockerPID: nil, errorMessage: message)
    }

    /// mount 失败（非 mounted）时清理刚创建的挂载点目录。
    /// 说明：launcher 的 readinessTimeout 语义不杀进程且 outcome 不携带 pid，
    /// engine 层拿不到 pid 无法 terminate，只清目录；遗留 stub/dislocker 进程
    /// 由其自然退出或上层后续处理（见 T2.4 报告）。
    private func cleanupFailedMountPoint(_ mountPoint: String) {
        try? FileManager.default.removeItem(atPath: mountPoint)
    }
}
