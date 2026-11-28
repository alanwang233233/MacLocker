import Testing
import Foundation
import MacLockerCore
import MacLockerHelperCore

/// AsyncEngineBox：同步引擎派发到串行队列，reply 经闭包异步返回。
@Suite
struct AsyncEngineBoxTests {
    /// 真实引擎（stub 依赖）+ 异步代理；helperVersion 应在超时内回包。
    @Test("helperVersion 经代理异步回包")
    func helperVersionRoundtrip() {
        let registry = MountRegistry()
        let engine = HelperEngine(
            configuration: HelperConfiguration(
                dislockerPath: "/usr/bin/dislocker",
                mountRoot: "/tmp/asyncbox-\(UUID().uuidString)",
                connectionCodeRequirement: "identifier \"com.alanwang.MacLocker\""),
            sectorReader: LocalStubSectorReader(result: .success(Data())),
            launcher: DislockerLauncher(
                spawner: LocalStubSpawner(), observer: LocalStubObserver(filePresent: false),
                pollInterval: 0.01, readinessTimeout: 0.05),
            registry: registry)
        let box = AsyncEngineBox(engine: engine)

        let received = NSLock()
        var version: String?
        box.helperVersion { version = $0 }

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            received.lock()
            let current = version
            received.unlock()
            if current != nil { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        received.lock()
        let final = version
        received.unlock()
        #expect(final != nil)
        #expect(final?.isEmpty == false)
    }
}

// MARK: - 本地替身（E2ETests 的替身跨 target 不可见）

private struct LocalStubSectorReader: RawSectorReader {
    let result: Result<Data, Error>
    func readBootSector(path: String) throws -> Data { try result.get() }
}

private struct LocalStubSpawner: ProcessSpawner {
    func spawn(spec: DislockerLaunchSpec) throws -> pid_t { 4242 }
    func terminate(pid: pid_t) {}
}

private struct LocalStubObserver: MountPointObserving {
    let filePresent: Bool
    func containsDislockerFile(at mountPoint: String) -> Bool { filePresent }
    func bestEffortUmount(_ mountPoint: String) {}
}
