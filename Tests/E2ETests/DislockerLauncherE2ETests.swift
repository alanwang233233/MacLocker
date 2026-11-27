import Testing
import Foundation
@testable import MacLockerCore
@testable import MacLockerHelperCore

/// T2.3：dislocker 进程管理器 —— 真实进程 E2E（stub 脚本替代真 dislocker）。
@Suite
struct DislockerLauncherE2ETests {
    /// stub 脚本绝对路径（#filePath 相对定位 + 幂等 chmod +x）。
    private var stubScriptPath: String {
        let testsDir = URL(fileURLWithPath: #filePath)          // .../Tests/E2ETests/DislockerLauncherE2ETests.swift
            .deletingLastPathComponent()                        // .../Tests/E2ETests
        let stub = testsDir
            .appendingPathComponent("../../scripts/test-support/fake-dislocker.sh")
            .standardizedFileURL
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: stub.path)
        return stub.path
    }

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclocker-e2e-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSpec(stub: String, mountPoint: String,
                          password: String = "哨兵密码") -> DislockerLaunchSpec {
        DislockerLaunchSpec(
            argv: [stub, "-r", "-V", "/dev/disk9s9", "-u", "--", mountPoint],
            environment: ["DISLOCKER_PASSWORD": password],
            mountPoint: mountPoint,
            logFile: nil)
    }

    /// 保险清理：SIGKILL + 收尸（stub 是测试进程的子进程）。
    private func killHard(_ pid: pid_t) {
        kill(pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }

    @Test("mount 成功：返回 mounted(pid>0)，挂载点出现 dislocker-file")
    func mountSucceeds() throws {
        let stub = stubScriptPath
        let mountDir = makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: mountDir)
        }

        let launcher = DislockerLauncher(
            spawner: PosixProcessSpawner(), observer: FileSystemMountObserver(),
            pollInterval: 0.05, readinessTimeout: 5)
        let outcome = launcher.mount(spec: makeSpec(stub: stub, mountPoint: mountDir.path))

        guard case .mounted(let pid, let mountPoint) = outcome else {
            Issue.record("期望 mounted，实际 \(outcome)")
            return
        }
        #expect(pid > 0)
        #expect(mountPoint == mountDir.path)
        #expect(FileManager.default.fileExists(
            atPath: mountDir.appendingPathComponent("dislocker-file").path))
        killHard(pid)
    }

    @Test("密码卫生端到端：环境变量传导进 stub，argv 不含哨兵密码")
    func passwordHygieneEndToEnd() throws {
        let stub = stubScriptPath
        let mountDir = makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: mountDir)
        }

        let launcher = DislockerLauncher(
            spawner: PosixProcessSpawner(), observer: FileSystemMountObserver(),
            pollInterval: 0.05, readinessTimeout: 5)
        let outcome = launcher.mount(spec: makeSpec(stub: stub, mountPoint: mountDir.path))

        guard case .mounted(let pid, _) = outcome else {
            Issue.record("期望 mounted，实际 \(outcome)")
            return
        }
        defer { killHard(pid) }

        let auditPath = mountDir.appendingPathComponent(".stub-audit").path
        let audit = try String(contentsOfFile: auditPath, encoding: .utf8)
        let lines = Dictionary(uniqueKeysWithValues: audit.split(separator: "\n").map { line -> (String, String) in
            let parts = line.split(separator: "=", maxSplits: 1)
            return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
        })
        // 环境变量传导：PASSWORD 行等于哨兵密码
        #expect(lines["PASSWORD"] == "哨兵密码")
        // argv 卫生贯通到真实进程：ARGV 行不含哨兵密码
        #expect(lines["ARGV"]?.contains("哨兵密码") == false)
        #expect(lines["ARGV"]?.contains("-u") == true)
    }

    @Test("unmount 成功：返回 unmounted 且 dislocker-file 消失")
    func unmountRemovesDislockerFile() throws {
        let stub = stubScriptPath
        let mountDir = makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: mountDir)
        }

        let launcher = DislockerLauncher(
            spawner: PosixProcessSpawner(), observer: FileSystemMountObserver(),
            pollInterval: 0.05, readinessTimeout: 5)
        let outcome = launcher.mount(spec: makeSpec(stub: stub, mountPoint: mountDir.path))

        guard case .mounted(let pid, _) = outcome else {
            Issue.record("期望 mounted，实际 \(outcome)")
            return
        }

        let unmountOutcome = launcher.unmount(mountPoint: mountDir.path, pid: pid)
        #expect(unmountOutcome == .unmounted)
        #expect(!FileManager.default.fileExists(
            atPath: mountDir.appendingPathComponent("dislocker-file").path))
        // stub 已被 launcher 收尸，不重复 waitpid
    }

    @Test("readiness 超时：挂载点父目录不存在 → readinessTimeout，且不杀进程")
    func mountTimesOutWithoutKillingProcess() throws {
        let stub = stubScriptPath
        // 父目录不存在 → stub 建文件失败 → 永远不会就绪
        let mountPoint = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-such-parent-\(UUID().uuidString)")
            .appendingPathComponent("mount").path

        let spawner = RecordingSpawner(real: PosixProcessSpawner())
        let launcher = DislockerLauncher(
            spawner: spawner, observer: FileSystemMountObserver(),
            pollInterval: 0.05, readinessTimeout: 0.5)
        let outcome = launcher.mount(spec: makeSpec(stub: stub, mountPoint: mountPoint))

        guard case .readinessTimeout(let timedOutMountPoint, let timedOutPid) = outcome else {
            Issue.record("期望 readinessTimeout，实际 \(outcome)")
            return
        }
        #expect(timedOutMountPoint == mountPoint)
        #expect(timedOutPid == spawner.lastPid)

        // launcher 本身不杀进程（由上层决定去留），stub 仍存活，测试负责清理
        #expect(kill(spawner.lastPid, 0) == 0)
        killHard(spawner.lastPid)
    }
}

/// 记录最后 spawn 的 pid，供超时用例清理 stub 进程。
final class RecordingSpawner: ProcessSpawner {
    let real: ProcessSpawner
    private(set) var lastPid: pid_t = 0

    init(real: ProcessSpawner) {
        self.real = real
    }

    func spawn(spec: DislockerLaunchSpec) throws -> pid_t {
        lastPid = try real.spawn(spec: spec)
        return lastPid
    }

    func terminate(pid: pid_t) {
        real.terminate(pid: pid)
    }
}

/// T2.3 状态机单测：用替身 Spawner/Observer 验证 outcome 分支，不起真实进程。
@Suite
struct DislockerLauncherStateMachineTests {
    final class StubSpawner: ProcessSpawner {
        let errorToThrow: Error?
        private(set) var terminated: [pid_t] = []
        /// terminate 时同步触发的钩子（模拟 stub 收到 SIGTERM 后删文件），保证测试确定性。
        let onTerminate: ((pid_t) -> Void)?

        init(errorToThrow: Error? = nil, onTerminate: ((pid_t) -> Void)? = nil) {
            self.errorToThrow = errorToThrow
            self.onTerminate = onTerminate
        }

        func spawn(spec: DislockerLaunchSpec) throws -> pid_t {
            if let errorToThrow { throw errorToThrow }
            return 4242
        }

        func terminate(pid: pid_t) {
            terminated.append(pid)
            onTerminate?(pid)
        }
    }

    final class StubObserver: MountPointObserving {
        let probe: () -> Bool
        private(set) var umountCalls: [String] = []

        init(probe: @escaping () -> Bool) {
            self.probe = probe
        }

        func containsDislockerFile(at mountPoint: String) -> Bool {
            probe()
        }

        func bestEffortUmount(_ mountPoint: String) {
            umountCalls.append(mountPoint)
        }
    }

    private func makeSpec(mountPoint: String) -> DislockerLaunchSpec {
        DislockerLaunchSpec(
            argv: ["/usr/bin/dislocker", "-r", "-V", "/dev/disk9s9", "-u", "--", mountPoint],
            environment: ["DISLOCKER_PASSWORD": "pw"],
            mountPoint: mountPoint,
            logFile: nil)
    }

    private struct BoomError: Error {}

    @Test("spawn 抛错 → spawnFailed，且不触碰 observer/terminate")
    func spawnErrorBecomesSpawnFailed() {
        let spawner = StubSpawner(errorToThrow: BoomError())
        let observer = StubObserver(probe: { true })
        let launcher = DislockerLauncher(
            spawner: spawner, observer: observer, pollInterval: 0.01, readinessTimeout: 0.05)

        let outcome = launcher.mount(spec: makeSpec(mountPoint: "/tmp/mp"))

        #expect(outcome == .spawnFailed("spawn failed: BoomError()"))
        #expect(spawner.terminated.isEmpty)
        #expect(observer.umountCalls.isEmpty)
    }

    @Test("observer 恒 false → readinessTimeout 携带 pid，且不杀进程（terminate 未调用）")
    func observerNeverReadyBecomesTimeout() {
        let spawner = StubSpawner()
        let observer = StubObserver(probe: { false })
        let launcher = DislockerLauncher(
            spawner: spawner, observer: observer, pollInterval: 0.01, readinessTimeout: 0.05)

        let outcome = launcher.mount(spec: makeSpec(mountPoint: "/tmp/mp"))

        #expect(outcome == .readinessTimeout(mountPoint: "/tmp/mp", pid: 4242))
        #expect(spawner.terminated.isEmpty)
    }

    @Test("unmount：observer 恒 true（文件始终在）→ processKillFailed")
    func unmountTimesOutBecomesProcessKillFailed() {
        let spawner = StubSpawner()
        let observer = StubObserver(probe: { true })
        let launcher = DislockerLauncher(
            spawner: spawner, observer: observer, pollInterval: 0.01, readinessTimeout: 0.05)

        let outcome = launcher.unmount(mountPoint: "/tmp/mp", pid: 4242)

        #expect(outcome == .processKillFailed(pid: 4242))
        #expect(spawner.terminated == [4242])
        #expect(observer.umountCalls.isEmpty)
    }

    @Test("unmount：terminate 后文件消失 → bestEffortUmount → unmounted")
    func unmountHappyPathCallsUmount() {
        let filePresent = AtomicFlag(true)
        // 文件消失由 terminate 钩子同步触发——不依赖任何调度时序（CI 4 核并行下
        // asyncAfter 曾被饿死导致超时误报），语义与真实 stub「SIGTERM 后删文件」一致。
        let spawner = StubSpawner(onTerminate: { _ in filePresent.set(false) })
        let observer = StubObserver(probe: { filePresent.current })
        let launcher = DislockerLauncher(
            spawner: spawner, observer: observer, pollInterval: 0.01, readinessTimeout: 1)

        let outcome = launcher.unmount(mountPoint: "/tmp/mp", pid: 4242)

        #expect(outcome == .unmounted)
        #expect(spawner.terminated == [4242])
        #expect(observer.umountCalls == ["/tmp/mp"])
    }
}

/// 跨线程读写的小布尔标志（测试专用同步原语）。
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) {
        self.value = value
    }

    var current: Bool {
        lock.withLock { value }
    }

    func set(_ newValue: Bool) {
        lock.withLock { value = newValue }
    }
}
