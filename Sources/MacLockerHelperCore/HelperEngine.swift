import Foundation
import MacLockerCore

/// Helper XPC 引擎：实现 MacLockerHelperXPC，串起探测/挂载/卸载/台账。
/// 依赖全部注入（sectorReader / launcher / registry / configuration），方法同步实现。
public final class HelperEngine: NSObject, MacLockerHelperXPC {
    /// 调用日志（文件：/Library/Logs/MacLocker/daemon.log，本机 os_log 不落存储）。
    static let callLog = DaemonFileLog.shared

    private let configuration: HelperConfiguration
    private let sectorReader: RawSectorReader
    private let launcher: DislockerLauncher
    private let registry: MountRegistry
    /// hdiutil 进程执行器（nil 时懒加载生产实现；测试注入假 executor）。
    private let hdiutilExecutor: (any HdiutilProcessExecuting)?
    /// attachNTFS 用的 attach 执行器（懒加载：普通路径不触碰 hdiutil 类型）。
    private lazy var attacher: HdiutilAttacher = HdiutilAttacher(
        executor: hdiutilExecutor ?? HdiutilProcessRunner())
    /// Spotlight 释放执行器（mdutil -i off；nil = 禁用辅助，测试默认禁用）。
    private let mdutilRunner: (any HdiutilProcessExecuting)?
    /// 强制卸载执行器（umount -f；nil = 禁用辅助）。
    private let umountRunner: (any HdiutilProcessExecuting)?

    public init(
        configuration: HelperConfiguration, sectorReader: RawSectorReader,
        launcher: DislockerLauncher, registry: MountRegistry,
        hdiutilExecutor: (any HdiutilProcessExecuting)? = nil,
        mdutilRunner: (any HdiutilProcessExecuting)? = nil,
        umountRunner: (any HdiutilProcessExecuting)? = nil
    ) {
        self.configuration = configuration
        self.sectorReader = sectorReader
        self.launcher = launcher
        self.registry = registry
        self.hdiutilExecutor = hdiutilExecutor
        self.mdutilRunner = mdutilRunner
        self.umountRunner = umountRunner
        super.init()
    }

    // MARK: - probeDevices

    public func probeDevices(
        _ request: XPCProbeRequest, reply: @escaping (XPCProbeResult) -> Void
    ) {
        Self.callLog.write("probeDevices count=\(request.devicePaths.count)")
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
        Self.callLog.write("mount device=\(request.devicePath)")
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
            dislockerPath: configuration.dislockerPath,
            logFile: configuration.dislockerLogFile)
        // 日志父目录 best-effort 预创建（幂等）；失败静默——dislocker 写不了日志不影响挂载。
        if let logFile = configuration.dislockerLogFile {
            try? FileManager.default.createDirectory(
                atPath: (logFile as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
        }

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
        case .readinessTimeout(let timedOutPoint, let orphanPid):
            // 密码错误或设备无响应时避免遗留 root 孤儿进程：立即终止再清目录
            launcher.terminate(pid: orphanPid)
            cleanupFailedMountPoint(timedOutPoint)
            reply(failureResponse("解密超时：密码可能不正确或磁盘无响应"))
        }
    }

    // MARK: - attachNTFS

    /// NTFS 便利挂载：对 dislocker 解密产出的 dislocker-file（NTFS 原始镜像）
    /// 经 hdiutil attach 挂出 /Volumes 卷。必须由 root 助手执行——root 属主
    /// FUSE 目录对普通用户不可读，用户态执行会在文件存在性检查处误判。
    public func attachNTFS(
        _ dislockerFilePath: String, readOnly: Bool,
        reply: @escaping (XPCMountResponse) -> Void
    ) {
        Self.callLog.write("attachNTFS file=\(dislockerFilePath) readOnly=\(readOnly)")
        guard FileManager.default.fileExists(atPath: dislockerFilePath) else {
            reply(failureResponse("dislocker-file 不存在"))
            return
        }
        // 幂等短路：镜像已挂出卷时不再重复 attach（hdiutil attach 非幂等）。
        // 查询失败（info 非零/plist 损坏）按无卷处理，走正常 attach 流程。
        if let existing = try? attacher.attachedVolumePaths(
            forDislockerFile: dislockerFilePath), let mountedPoint = existing.first {
            Self.callLog.write(
                "attachNTFS already attached: \(mountedPoint)")
            reply(XPCMountResponse(
                ok: true, mountPoint: mountedPoint, dislockerPID: nil,
                errorMessage: "已挂载"))
            return
        }
        do {
            let paths = try attacher.attach(
                dislockerFilePath: dislockerFilePath, readOnly: readOnly)
            guard let mountPoint = paths.first else {
                reply(failureResponse("未挂出 NTFS 卷（可能未安装 NTFS 驱动）"))
                return
            }
            // 单卷：errorMessage 保持 nil；多卷：mountPoint=首个，其余附注进 errorMessage。
            let extra = paths.count > 1
                ? "另挂载了 " + paths[1...].joined(separator: "、") : nil
            reply(XPCMountResponse(
                ok: true, mountPoint: mountPoint, dislockerPID: nil, errorMessage: extra))
        } catch let error as HdiutilAttachError {
            switch error {
            case .attachFailed(let code):
                reply(failureResponse("hdiutil attach 失败（退出码 \(code)），请确认已安装 NTFS 驱动"))
            }
        } catch {
            reply(failureResponse("NTFS 挂载失败：\(error)"))
        }
    }

    // MARK: - unmount

    public func unmount(
        _ mountPoint: String, reply: @escaping (XPCMountResponse) -> Void
    ) {
        Self.callLog.write("unmount point=\(mountPoint)")
        guard mountPoint.hasPrefix(configuration.mountRoot) else {
            reply(failureResponse("非法挂载点路径"))
            return
        }
        guard let record = registry.record(at: mountPoint) else {
            reply(failureResponse("挂载点未注册"))
            return
        }
        let detachFailure = detachNTFSVolumesIfPresent(mountPoint: mountPoint)
        // Spotlight 的 mds 常持有新挂载卷导致 umount EBUSY——先关该卷索引再卸载。
        if let mdutilRunner {
            _ = mdutilRunner.run(arguments: ["-i", "off", mountPoint])
        }
        switch launcher.unmount(mountPoint: mountPoint, pid: record.pid) {
        case .unmounted:
            registry.remove(mountPoint: mountPoint)
            reply(XPCMountResponse(
                ok: true, mountPoint: mountPoint, dislockerPID: nil, errorMessage: nil))
        case .processKillFailed:
            // NTFS 已干净分离（或从未挂出）时，允许强制卸载——Spotlight 占用的兜底。
            if detachFailure == nil, let umountRunner {
                let (code, _) = umountRunner.run(arguments: ["-f", mountPoint])
                if code == 0 {
                    registry.remove(mountPoint: mountPoint)
                    reply(XPCMountResponse(
                        ok: true, mountPoint: mountPoint, dislockerPID: nil,
                        errorMessage: "已强制卸载（Spotlight 索引占用）"))
                    return
                }
            }
            // FUSE 卸载失败的最常见原因：NTFS 卷仍被占用导致 detach/umount 未完成。
            reply(failureResponse(
                detachFailure ?? "卷正被占用——请先关闭正在使用该卷的窗口后重试"))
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
    /// spawnFailed：进程未起，无孤儿；readinessTimeout：engine 先 terminate 孤儿进程再清目录。
    private func cleanupFailedMountPoint(_ mountPoint: String) {
        try? FileManager.default.removeItem(atPath: mountPoint)
    }

    /// 卸载前先 detach 由 dislocker-file 经 hdiutil attach 挂出的 NTFS 卷。
    /// 直接卸载 FUSE 挂载点会因 NTFS 卷占用而 busy 失败，故必须先摘 NTFS 卷。
    /// dislocker-file 不在盘（纯 FUSE 场景）→ 不触碰 hdiutil；detach 失败仅记
    /// DaemonFileLog，不阻断后续 FUSE 卸载流程（失败时会走既有 best-effort umount）。
    /// NTFS 卷若从本挂载点挂出，先 detach；返回失败详情（nil = 成功或无需 detach）。
    private func detachNTFSVolumesIfPresent(mountPoint: String) -> String? {
        let dislockerFile = (mountPoint as NSString).appendingPathComponent("dislocker-file")
        guard FileManager.default.fileExists(atPath: dislockerFile) else { return nil }
        do {
            let detached = try attacher.detachVolumes(forDislockerFile: dislockerFile)
            if !detached.isEmpty {
                Self.callLog.write(
                    "unmount detached NTFS volumes: \(detached.joined(separator: ", "))")
            }
            return nil
        } catch {
            Self.callLog.write("unmount detach NTFS volumes failed: \(error)")
            return "NTFS 卷正被占用（Finder 或其他应用可能正在使用），请先推出该卷后重试"
        }
    }
}
