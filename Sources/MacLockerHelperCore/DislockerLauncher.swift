import Foundation
import MacLockerCore

/// dislocker 进程启动/终止抽象（测试可替身）。
public protocol ProcessSpawner {
    func spawn(spec: DislockerLaunchSpec) throws -> pid_t
    func terminate(pid: pid_t)
}

public enum DislockerMountOutcome: Equatable {
    case mounted(pid: Int32, mountPoint: String)
    case spawnFailed(String)
    /// readiness 超时。携带已 spawn 的 pid，供上层决定终止（launcher 本身不杀）。
    case readinessTimeout(mountPoint: String, pid: Int32)
}

public enum DislockerUnmountOutcome: Equatable {
    case unmounted
    case processKillFailed(pid: Int32)
}

/// 挂载点就绪/卸载观测抽象：生产走文件系统 + umount 命令，测试可替身。
public protocol MountPointObserving {
    /// 挂载点下是否出现 dislocker-file（dislocker 就绪标志）。
    func containsDislockerFile(at mountPoint: String) -> Bool
    /// best-effort 卸载：失败不抛（FUSE 服务进程死后内核自动卸载）。
    func bestEffortUmount(_ mountPoint: String)
}

// MARK: - 生产实现

/// 基于 Foundation Process 的进程启动器；terminate 走 SIGTERM → 3s → SIGKILL，并收尸防僵尸。
public struct PosixProcessSpawner: ProcessSpawner {
    enum SpawnError: Error {
        case emptyArgv
    }

    public init() {}

    public func spawn(spec: DislockerLaunchSpec) throws -> pid_t {
        guard let executable = spec.argv.first else {
            throw SpawnError.emptyArgv
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(spec.argv.dropFirst())
        // 进程环境 = 当前环境 + spec.environment（spec 值优先）
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in spec.environment {
            environment[key] = value
        }
        process.environment = environment
        try process.run()
        return process.processIdentifier
    }

    public func terminate(pid: pid_t) {
        guard kill(pid, SIGTERM) == 0 else { return }
        // WNOHANG 轮询 3 秒等退出（daemon 无僵尸：每次轮询即收尸机会）
        let deadline = Date().addingTimeInterval(3)
        var status: Int32 = 0
        while Date() < deadline {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid || result == -1 { return } // 已收尸 / 非子进程
            usleep(50_000)
        }
        kill(pid, SIGKILL)
        _ = waitpid(pid, &status, 0) // 阻塞收尸
    }
}

/// 文件系统观测器：以 `mountPoint/dislocker-file` 存在性判就绪；umount best-effort。
public struct FileSystemMountObserver: MountPointObserving {
    static let readyFileName = "dislocker-file"

    public init() {}

    public func containsDislockerFile(at mountPoint: String) -> Bool {
        let path = (mountPoint as NSString).appendingPathComponent(Self.readyFileName)
        return FileManager.default.fileExists(atPath: path)
    }

    public func bestEffortUmount(_ mountPoint: String) {
        let candidates = ["/sbin/umount", "/usr/sbin/umount"]
        guard let umount = candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: umount)
        process.arguments = [mountPoint]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}

// MARK: - 生命周期门面

/// dislocker 进程生命周期管理：spawn → 轮询就绪 → unmount 收尾。
public struct DislockerLauncher {
    let spawner: ProcessSpawner
    let observer: MountPointObserving
    let pollInterval: TimeInterval
    let readinessTimeout: TimeInterval

    public init(
        spawner: ProcessSpawner, observer: MountPointObserving,
        pollInterval: TimeInterval = 0.2, readinessTimeout: TimeInterval = 20
    ) {
        self.spawner = spawner
        self.observer = observer
        self.pollInterval = pollInterval
        self.readinessTimeout = readinessTimeout
    }

    /// 启动 dislocker 并轮询挂载点就绪。
    /// readiness 超时返回 `.readinessTimeout` 时**不杀进程**——由上层决定重试或终止。
    public func mount(spec: DislockerLaunchSpec) -> DislockerMountOutcome {
        let pid: pid_t
        do {
            pid = try spawner.spawn(spec: spec)
        } catch {
            return .spawnFailed("spawn failed: \(error)")
        }

        let deadline = Date().addingTimeInterval(readinessTimeout)
        while Date() < deadline {
            if observer.containsDislockerFile(at: spec.mountPoint) {
                return .mounted(pid: pid, mountPoint: spec.mountPoint)
            }
            usleep(useconds_t(pollInterval * 1_000_000))
        }
        return .readinessTimeout(mountPoint: spec.mountPoint, pid: pid)
    }

    /// 直通终止（超时清理等场景）：委托给注入的 spawner。
    public func terminate(pid: Int32) {
        spawner.terminate(pid: pid)
    }

    /// 终止 dislocker 进程并等待挂载点摘除；超时仍就绪则报 kill 失败。
    public func unmount(mountPoint: String, pid: Int32) -> DislockerUnmountOutcome {
        spawner.terminate(pid: pid)

        let deadline = Date().addingTimeInterval(readinessTimeout)
        while Date() < deadline {
            if !observer.containsDislockerFile(at: mountPoint) {
                observer.bestEffortUmount(mountPoint)
                return .unmounted
            }
            usleep(useconds_t(pollInterval * 1_000_000))
        }
        return .processKillFailed(pid: pid)
    }
}
