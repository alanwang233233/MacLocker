import Foundation
import Testing
import MacLockerCore
@testable import MacLockerHelperCore

/// T2.4：HelperConfiguration —— dislocker 路径/挂载根/代码签名 requirement。
@Suite("HelperConfiguration", .serialized)
struct HelperConfigurationTests {
    @Test("production(): mountRoot 恒为 /Volumes，requirement 含 identifier 与 CN")
    func productionMountRootAndRequirement() {
        let config = HelperConfiguration.production()
        #expect(config.mountRoot == "/Volumes")
        #expect(config.connectionCodeRequirement.contains("com.alanwang.MacLocker"))
        #expect(config.connectionCodeRequirement.contains("MacLocker Dev"))
    }

    @Test("production(): MACLOCKER_DISLOCKER_PATH 环境变量优先")
    func productionDislockerPathFromEnvironment() {
        setenv("MACLOCKER_DISLOCKER_PATH", "/usr/local/bin/dislocker-custom", 1)
        defer { unsetenv("MACLOCKER_DISLOCKER_PATH") }
        #expect(HelperConfiguration.production().dislockerPath == "/usr/local/bin/dislocker-custom")
    }

    @Test("production(): 无环境变量时回退主程序相对拼接路径")
    func productionDislockerPathFallback() {
        unsetenv("MACLOCKER_DISLOCKER_PATH")
        let config = HelperConfiguration.production()
        // 测试进程非 app bundle，拼接路径为相对当前可执行文件的
        // ../../Resources/bin/dislocker；该路径不存在则原样保留返回。
        #expect(config.dislockerPath.hasSuffix("Resources/bin/dislocker"))
    }

    @Test("production(): MACLOCKER_CODE_REQUIREMENT 可覆盖 requirement")
    func productionCodeRequirementOverride() {
        setenv("MACLOCKER_CODE_REQUIREMENT", "identifier \"test.only\"", 1)
        defer { unsetenv("MACLOCKER_CODE_REQUIREMENT") }
        #expect(HelperConfiguration.production().connectionCodeRequirement == "identifier \"test.only\"")
    }
    @Test("production(): dislockerLogFile 为固定 helper 侧日志路径")
    func productionDislockerLogFileIsFixedHelperPath() {
        #expect(HelperConfiguration.production().dislockerLogFile == "/Library/Logs/MacLocker/dislocker.log")
    }

    @Test("memberwise init：dislockerLogFile 缺省为 nil（向后兼容）")
    func memberwiseInitDefaultsLogFileToNil() {
        let config = HelperConfiguration(
            dislockerPath: "/usr/bin/dislocker", mountRoot: "/Volumes",
            connectionCodeRequirement: "identifier \"x\"")
        #expect(config.dislockerLogFile == nil)
    }
}

/// T2.4：HelperEngine —— Spawner/Observer 替身驱动（DislockerLauncher 为具体 struct，
/// 经由其注入点 ProcessSpawner / MountPointObserving 打桩）。
@Suite
struct HelperEngineTests {
    // MARK: - 替身

    final class StubSectorReader: RawSectorReader {
        let result: Result<Data, Error>
        init(result: Result<Data, Error>) { self.result = result }
        func readBootSector(path: String) throws -> Data { try result.get() }
    }

    /// 恒抛错的 Spawner → launcher.mount 返回 spawnFailed。
    final class ThrowingSpawner: ProcessSpawner {
        func spawn(spec: DislockerLaunchSpec) throws -> pid_t {
            throw StubSpawnError()
        }
        func terminate(pid: pid_t) {}
    }

    struct StubSpawnError: Error {}

    /// 记录型 Spawner：spawn 成功返回 4242，terminate 记录调用并可触发副作用。
    final class RecordingSpawner: ProcessSpawner {
        var onTerminate: ((pid_t) -> Void)?
        private(set) var spawnCalls: [DislockerLaunchSpec] = []
        private(set) var terminated: [pid_t] = []
        func spawn(spec: DislockerLaunchSpec) throws -> pid_t {
            spawnCalls.append(spec)
            return 4242
        }
        func terminate(pid: pid_t) {
            terminated.append(pid)
            onTerminate?(pid)
        }
    }

    /// 可控就绪观测器：文件存在性由布尔状态决定，umount 记录调用。
    final class StubObserver: MountPointObserving {
        var filePresent: Bool
        private(set) var umountCalls: [String] = []
        init(filePresent: Bool) { self.filePresent = filePresent }
        func containsDislockerFile(at mountPoint: String) -> Bool { filePresent }
        func bestEffortUmount(_ mountPoint: String) { umountCalls.append(mountPoint) }
    }

    // MARK: - 夹具辅助

    private func makeTempMountRoot() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclocker-engine-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    private func signedSector() -> Data {
        var sector = Data(count: 512)
        sector.replaceSubrange(3..<11, with: BitLockerProbe.signature.data(using: .utf8)!)
        return sector
    }

    private func makeRequest(
        devicePath: String = "/dev/disk9s1",
        credentials: XPCCredentials = XPCCredentials(kind: .userPassword, secret: "pw"),
        labelHint: String = "Backup",
        bsdName: String = "disk9s1"
    ) -> XPCMountRequest {
        XPCMountRequest(
            devicePath: devicePath, credentials: credentials, readOnly: true,
            labelHint: labelHint, bsdName: bsdName)
    }

    /// 构造 engine + 注入的 registry（断言直接走同一实例）。
    private func makeEngine(
        mountRoot: String,
        reader: RawSectorReader,
        spawner: ProcessSpawner,
        observer: MountPointObserving,
        readinessTimeout: TimeInterval = 1,
        dislockerLogFile: String? = nil,
        hdiutilExecutor: (any HdiutilProcessExecuting)? = nil,
        mdutilRunner: (any HdiutilProcessExecuting)? = nil,
        umountRunner: (any HdiutilProcessExecuting)? = nil
    ) -> (HelperEngine, MountRegistry) {
        let registry = MountRegistry()
        let launcher = DislockerLauncher(
            spawner: spawner, observer: observer,
            pollInterval: 0.01, readinessTimeout: readinessTimeout)
        let engine = HelperEngine(
            configuration: HelperConfiguration(
                dislockerPath: "/usr/bin/dislocker",
                mountRoot: mountRoot,
                connectionCodeRequirement: "identifier \"com.alanwang.MacLocker\"",
                dislockerLogFile: dislockerLogFile),
            sectorReader: reader,
            launcher: launcher,
            registry: registry,
            hdiutilExecutor: hdiutilExecutor,
            mdutilRunner: mdutilRunner,
            umountRunner: umountRunner)
        return (engine, registry)
    }

    // MARK: - probeDevices

    @Test("probe：签名镜像 → true 且无 errorMessage")
    func probeDetectsSignature() {
        let reader = StubSectorReader(result: .success(signedSector()))
        let (engine, _) = makeEngine(
            mountRoot: "/Volumes", reader: reader,
            spawner: ThrowingSpawner(), observer: StubObserver(filePresent: false))

        var reply: XPCProbeResult?
        engine.probeDevices(XPCProbeRequest(devicePaths: ["/dev/disk9s1"])) { reply = $0 }

        let items = reply?.items ?? []
        #expect(items.count == 1)
        #expect(items.first?.devicePath == "/dev/disk9s1")
        #expect(items.first?.hasBitLockerSignature == true)
        #expect(items.first?.errorMessage == nil)
    }

    @Test("probe：读取失败 → false 且 errorMessage 非空")
    func probeReadFailureReportsError() {
        let reader = StubSectorReader(
            result: .failure(SectorReadError.openFailed(path: "/dev/disk9s1")))
        let (engine, _) = makeEngine(
            mountRoot: "/Volumes", reader: reader,
            spawner: ThrowingSpawner(), observer: StubObserver(filePresent: false))

        var reply: XPCProbeResult?
        engine.probeDevices(XPCProbeRequest(devicePaths: ["/dev/disk9s1"])) { reply = $0 }

        let item = reply?.items.first
        #expect(item?.hasBitLockerSignature == false)
        #expect(item?.errorMessage?.isEmpty == false)
    }

    @Test("probe：混合多条目按请求顺序返回")
    func probeMixedItemsInOrder() {
        let reader = StubSectorReader(result: .success(Data(repeating: 0, count: 512)))
        let (engine, _) = makeEngine(
            mountRoot: "/Volumes", reader: reader,
            spawner: ThrowingSpawner(), observer: StubObserver(filePresent: false))

        var reply: XPCProbeResult?
        engine.probeDevices(
            XPCProbeRequest(devicePaths: ["/dev/disk1s1", "/dev/disk2s1", "/dev/disk3s1"])
        ) { reply = $0 }

        let devicePaths = reply?.items.map(\.devicePath) ?? []
        #expect(devicePaths == ["/dev/disk1s1", "/dev/disk2s1", "/dev/disk3s1"])
        #expect(reply?.items.allSatisfy { !$0.hasBitLockerSignature && $0.errorMessage == nil } == true)
    }

    // MARK: - mount

    @Test("mount 成功：注册表新增记录，response 携带挂载点与 pid")
    func mountSuccessRegistersRecord() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: RecordingSpawner(), observer: StubObserver(filePresent: true))

        var reply: XPCMountResponse?
        engine.mount(makeRequest()) { reply = $0 }

        #expect(reply?.ok == true)
        #expect(reply?.mountPoint == "\(root)/MacLocker-Backup")
        #expect(reply?.dislockerPID == 4242)
        #expect(reply?.errorMessage == nil)

        let record = registry.record(at: "\(root)/MacLocker-Backup")
        #expect(record?.pid == 4242)
        #expect(record?.readOnly == true)
        #expect(record?.devicePath == "/dev/disk9s1")
    }

    @Test("mount：taken 冲突时 -2 后缀生效且两条记录并存")
    func mountPlansUniquePathWhenTaken() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: RecordingSpawner(), observer: StubObserver(filePresent: true))

        var first: XPCMountResponse?
        engine.mount(makeRequest()) { first = $0 }
        var second: XPCMountResponse?
        engine.mount(makeRequest()) { second = $0 }

        #expect(first?.mountPoint == "\(root)/MacLocker-Backup")
        #expect(second?.mountPoint == "\(root)/MacLocker-Backup-2")
        #expect(second?.ok == true)
        #expect(registry.records().count == 2)
    }

    @Test("mount spawnFailed：response 失败、挂载点目录已清理、注册表无记录")
    func mountSpawnFailedCleansMountPoint() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: ThrowingSpawner(), observer: StubObserver(filePresent: true))

        var reply: XPCMountResponse?
        engine.mount(makeRequest()) { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.mountPoint == nil)
        #expect(reply?.dislockerPID == nil)
        #expect(reply?.errorMessage?.contains("启动 dislocker 失败") == true)
        #expect(FileManager.default.fileExists(atPath: "\(root)/MacLocker-Backup") == false)
        #expect(registry.records().isEmpty)
    }

    @Test("mount readinessTimeout：终止孤儿进程、response 失败、挂载点目录已清理")
    func mountReadinessTimeoutCleansMountPoint() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let spawner = RecordingSpawner()
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: false),
            readinessTimeout: 0.05)

        var reply: XPCMountResponse?
        engine.mount(makeRequest()) { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.errorMessage?.contains("解密超时") == true)
        #expect(FileManager.default.fileExists(atPath: "\(root)/MacLocker-Backup") == false)
        #expect(registry.records().isEmpty)
        // 超时后 engine 必须终止已 spawn 的孤儿 dislocker 进程（stub 返回 pid 4242）
        #expect(spawner.terminated == [4242])
    }

    @Test("mount 目录创建失败（mountRoot 为文件）：失败 response")
    func mountFailsWhenMountPointCannotBeCreated() throws {
        // mountRoot 是一个普通文件 → createDirectory 必败
        let fileRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclocker-file-root-\(UUID().uuidString)").path
        try Data().write(to: URL(fileURLWithPath: fileRoot))
        defer { try? FileManager.default.removeItem(atPath: fileRoot) }

        let (engine, registry) = makeEngine(
            mountRoot: fileRoot, reader: StubSectorReader(result: .success(Data())),
            spawner: RecordingSpawner(), observer: StubObserver(filePresent: true))

        var reply: XPCMountResponse?
        engine.mount(makeRequest()) { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.mountPoint == nil)
        #expect(reply?.errorMessage?.contains("无法创建挂载点") == true)
        #expect(registry.records().isEmpty)
    }

    // MARK: - unmount

    @Test("unmount：前缀校验失败 → 失败 response 且未动注册表")
    func unmountRejectsForeignPath() {
        let (engine, registry) = makeEngine(
            mountRoot: "/Volumes", reader: StubSectorReader(result: .success(Data())),
            spawner: RecordingSpawner(), observer: StubObserver(filePresent: true))

        var reply: XPCMountResponse?
        engine.unmount("/tmp/evil") { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.errorMessage == "非法挂载点路径")
        #expect(registry.records().isEmpty)
    }

    @Test("unmount：未注册 → 失败 response 且不触碰 spawner")
    func unmountRejectsUnregisteredPoint() {
        let spawner = RecordingSpawner()
        let (engine, _) = makeEngine(
            mountRoot: "/Volumes", reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: true))

        var reply: XPCMountResponse?
        engine.unmount("/Volumes/MacLocker-nope") { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.errorMessage == "挂载点未注册")
        #expect(spawner.terminated.isEmpty)
    }

    @Test("unmount 成功：spawner 收到 pid，注册表移除记录")
    func unmountSuccessRemovesRecord() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        // 模拟 stub 收到 SIGTERM 后删除 dislocker-file
        let observer = StubObserver(filePresent: true)
        let spawner = RecordingSpawner()
        spawner.onTerminate = { _ in observer.filePresent = false }
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: observer)
        engine.mount(makeRequest()) { _ in }
        #expect(registry.records().count == 1)

        var reply: XPCMountResponse?
        engine.unmount("\(root)/MacLocker-Backup") { reply = $0 }

        #expect(reply?.ok == true)
        #expect(reply?.errorMessage == nil)
        #expect(spawner.terminated == [4242])
        #expect(observer.umountCalls == ["\(root)/MacLocker-Backup"])
        #expect(registry.record(at: "\(root)/MacLocker-Backup") == nil)
    }

    @Test("unmount：进程终止失败 → 失败 response 且记录保留")
    func unmountProcessKillFailedKeepsRecord() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let spawner = RecordingSpawner()
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: true),
            readinessTimeout: 0.05)
        engine.mount(makeRequest()) { _ in }

        var reply: XPCMountResponse?
        engine.unmount("\(root)/MacLocker-Backup") { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.errorMessage == "卷正被占用——请先关闭正在使用该卷的窗口后重试")
        #expect(registry.record(at: "\(root)/MacLocker-Backup") != nil)
    }

    @Test("unmount：detach NTFS 失败 → 失败详情透传到 errorMessage")
    func unmountSurfacesDetachFailureDetail() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let spawner = RecordingSpawner()
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: true),
            readinessTimeout: 0.05,
            hdiutilExecutor: FailingHdiutilExecutor())
        engine.mount(makeRequest()) { _ in }
        // detach 的门控基于真实文件系统存在性——创建实体文件使其成立
        let dislockerFile = "\(root)/MacLocker-Backup/dislocker-file"
        try? FileManager.default.createFile(atPath: dislockerFile, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: dislockerFile) }

        var reply: XPCMountResponse?
        engine.unmount("\(root)/MacLocker-Backup") { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.errorMessage?.contains("NTFS 卷正被占用") == true)
    }

    @Test("unmount：Spotlight 占用 → mdutil 关索引 + 强制卸载成功并移除记录")
    func unmountForceUnmountsWhenSpotlightHolds() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let spawner = RecordingSpawner()
        let mdutilCalls: [[[String]]] = []
        var umountCalls: [[String]] = []
        let umountLock = NSLock()
        // 定死执行器：mdutil 返回 0；umount 返回 0
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: true),
            readinessTimeout: 0.05,
            mdutilRunner: RecordingRunner(code: 0),
            umountRunner: UmountRecordingRunner(code: 0, calls: &umountCalls, lock: umountLock))
        _ = mdutilCalls
        engine.mount(makeRequest()) { _ in }

        var reply: XPCMountResponse?
        engine.unmount("\(root)/MacLocker-Backup") { reply = $0 }

        #expect(reply?.ok == true)
        #expect(reply?.errorMessage?.contains("强制卸载") == true)
        #expect(registry.record(at: "\(root)/MacLocker-Backup") == nil)
    }

    @Test("unmount：detach 失败时不强制卸载（防数据风险）")
    func unmountSkipsForceWhenDetachFailed() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let spawner = RecordingSpawner()
        var umountCalls: [[String]] = []
        let umountLock = NSLock()
        let mountDir = "\(root)/MacLocker-Backup"
        let dislockerFile = mountDir + "/dislocker-file"
        // 假 spawner 不会创建挂载点目录——先建目录再放实体文件
        try? FileManager.default.createDirectory(
            atPath: mountDir, withIntermediateDirectories: true)
        try? FileManager.default.createFile(atPath: dislockerFile, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: mountDir) }
        let (engine, registry) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: true),
            readinessTimeout: 0.05,
            hdiutilExecutor: FailingHdiutilExecutor(),
            mdutilRunner: RecordingRunner(code: 0),
            umountRunner: UmountRecordingRunner(code: 0, calls: &umountCalls, lock: umountLock))
        engine.mount(makeRequest()) { _ in }

        var reply: XPCMountResponse?
        engine.unmount("\(root)/MacLocker-Backup") { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.errorMessage?.contains("NTFS 卷正被占用") == true)
        umountLock.lock()
        let calls = umountCalls
        umountLock.unlock()
        #expect(calls.isEmpty)
    }

    // MARK: - activeMounts / helperVersion

    @Test("activeMounts：顺序保持且字段映射正确")
    func activeMountsPreservesOrder() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let (engine, _) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: RecordingSpawner(), observer: StubObserver(filePresent: true))
        engine.mount(makeRequest()) { _ in }
        engine.mount(
            makeRequest(devicePath: "/dev/disk8s1", labelHint: "RO", bsdName: "disk8s1")
        ) { _ in }

        var reply: NSArray?
        engine.activeMounts { reply = $0 }
        let statuses = reply as? [XPCMountStatus] ?? []

        #expect(statuses.count == 2)
        #expect(statuses[0].mountPoint == "\(root)/MacLocker-Backup")
        #expect(statuses[0].devicePath == "/dev/disk9s1")
        #expect(statuses[0].pid == 4242)
        #expect(statuses[0].readOnly == true)
        #expect(statuses[1].mountPoint == "\(root)/MacLocker-RO")
        #expect(statuses[1].devicePath == "/dev/disk8s1")
    }

    @Test("helperVersion 返回 CoreInfo.version")
    func helperVersionMatchesCore() {
        let (engine, _) = makeEngine(
            mountRoot: "/Volumes", reader: StubSectorReader(result: .success(Data())),
            spawner: RecordingSpawner(), observer: StubObserver(filePresent: true))
        var reply: String?
        engine.helperVersion { reply = $0 }
        #expect(reply == CoreInfo.version)
    }

    // MARK: - 密码卫生

    @Test("mount：密码只进 environment，spec 的 argv 不含凭据明文")
    func mountKeepsSecretOutOfArgv() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sentinel = "TOP-SECRET-PW-99"
        let spawner = RecordingSpawner()
        let (engine, _) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: true))

        engine.mount(
            makeRequest(credentials: XPCCredentials(kind: .userPassword, secret: sentinel))
        ) { _ in }

        let spec = spawner.spawnCalls.first
        #expect(spec?.environment["DISLOCKER_PASSWORD"] == sentinel)
        #expect(spec?.argv.contains(sentinel) == false)
    }

    // MARK: - 诊断日志透传

    @Test("mount：configuration 带 dislockerLogFile 时 spawner 收到 argv 含 -l <path> 且 spec.logFile 回填")
    func mountPassesLogFileToSpec() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let logFile = root + "/logs/dislocker.log"
        let spawner = RecordingSpawner()
        let (engine, _) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: true),
            dislockerLogFile: logFile)

        engine.mount(makeRequest()) { _ in }

        let spec = spawner.spawnCalls.first
        #expect(spec?.logFile == logFile)
        #expect(spec?.argv.contains("-l") == true)
        #expect(spec?.argv.contains(logFile) == true)
        // -l 紧随凭据 flag 之后、-- 之前
        if let argv = spec?.argv,
           let lIndex = argv.firstIndex(of: "-l"),
           let uIndex = argv.firstIndex(of: "-u"),
           let dashIndex = argv.firstIndex(of: "--") {
            #expect(lIndex == uIndex + 1)
            #expect(dashIndex == lIndex + 2)
        }
    }

    @Test("mount：dislockerLogFile 非 nil 时其父目录被创建（幂等 best-effort）")
    func mountCreatesLogFileParentDirectory() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let logFile = root + "/deep/nested/logs/dislocker.log"
        let (engine, _) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: RecordingSpawner(), observer: StubObserver(filePresent: true),
            dislockerLogFile: logFile)

        engine.mount(makeRequest()) { _ in }

        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(
            atPath: (logFile as NSString).deletingLastPathComponent, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }

    @Test("mount：dislockerLogFile 为 nil 时不建额外目录，spec.logFile 为 nil")
    func mountWithoutLogFileKeepsSpecNil() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let spawner = RecordingSpawner()
        let (engine, _) = makeEngine(
            mountRoot: root, reader: StubSectorReader(result: .success(Data())),
            spawner: spawner, observer: StubObserver(filePresent: true))

        engine.mount(makeRequest()) { _ in }

        #expect(spawner.spawnCalls.first?.logFile == nil)
    }

    // MARK: - attachNTFS

    /// 构造注入假 hdiutil executor 的 engine（attachNTFS 专用）。
    private func makeAttachEngine(
        executor: HdiutilProcessExecuting
    ) -> HelperEngine {
        let launcher = DislockerLauncher(
            spawner: RecordingSpawner(), observer: StubObserver(filePresent: true))
        return HelperEngine(
            configuration: HelperConfiguration(
                dislockerPath: "/usr/bin/dislocker", mountRoot: "/Volumes",
                connectionCodeRequirement: "identifier \"com.alanwang.MacLocker\""),
            sectorReader: StubSectorReader(result: .success(Data())),
            launcher: launcher,
            registry: MountRegistry(),
            hdiutilExecutor: executor)
    }

    @Test("attachNTFS：文件存在且 executor 成功 → ok=true，mountPoint=首个卷路径")
    func attachNTFSSuccessReturnsFirstVolume() throws {
        let executor = FakeHdiutilExecutor(
            result: (0, "/Volumes/加密盘\tUUID\tfile 1\n"))
        let engine = makeAttachEngine(executor: executor)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("dislocker-file-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: file) }

        var reply: XPCMountResponse?
        engine.attachNTFS(file.path, readOnly: true) { reply = $0 }

        #expect(reply?.ok == true)
        #expect(reply?.mountPoint == "/Volumes/加密盘")
        #expect(reply?.dislockerPID == nil)
        #expect(reply?.errorMessage == nil)
        // 首次调用为幂等查询（info -plist，FakeHdiutilExecutor 的输出非 plist →
        // 按无卷处理），attach 是第二次调用。
        #expect(executor.calls[0] == ["info", "-plist"])
        #expect(executor.calls[1].last == file.path)
    }

    @Test("attachNTFS：多卷成功 → mountPoint=首个，errorMessage 附注其余卷")
    func attachNTFSMultiVolumeNotesExtraVolumes() throws {
        let executor = FakeHdiutilExecutor(
            result: (0, "/Volumes/加密盘\tUUID\tfile 1\n/Volumes/Data One\tUUID\tfile 2\n"))
        let engine = makeAttachEngine(executor: executor)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("dislocker-file-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: file) }

        var reply: XPCMountResponse?
        engine.attachNTFS(file.path, readOnly: false) { reply = $0 }

        #expect(reply?.ok == true)
        #expect(reply?.mountPoint == "/Volumes/加密盘")
        #expect(reply?.errorMessage == "另挂载了 /Volumes/Data One")
    }

    @Test("attachNTFS：文件不存在 → ok=false「dislocker-file 不存在」且不触碰 executor")
    func attachNTFSMissingFileFailsWithoutAttach() {
        let executor = FakeHdiutilExecutor(result: (0, ""))
        let engine = makeAttachEngine(executor: executor)
        let missing = "/tmp/maclocker-tests-\(UUID().uuidString)/dislocker-file"

        var reply: XPCMountResponse?
        engine.attachNTFS(missing, readOnly: true) { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.mountPoint == nil)
        #expect(reply?.errorMessage == "dislocker-file 不存在")
        #expect(executor.calls.isEmpty)
    }

    @Test("attachNTFS：executor 非零退出 → ok=false errorMessage 带退出码")
    func attachNTFSNonZeroExitFailsWithCode() throws {
        let executor = FakeHdiutilExecutor(result: (91, ""))
        let engine = makeAttachEngine(executor: executor)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("dislocker-file-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: file) }

        var reply: XPCMountResponse?
        engine.attachNTFS(file.path, readOnly: true) { reply = $0 }

        #expect(reply?.ok == false)
        #expect(reply?.mountPoint == nil)
        #expect(reply?.errorMessage?.contains("91") == true)
    }

    @Test("attachNTFS：info 显示镜像已挂出卷 → 直接返回已有卷，不再 attach（幂等）")
    func attachNTFSAlreadyAttachedSkipsAttach() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("dislocker-file-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: file) }
        let plist = hdiutilInfoPlistOutput(images: [
            (path: file.path, mountPoints: ["/Volumes/加密盘"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            if arguments.first == "info" { return (0, plist) }
            return (0, "/Volumes/不应挂出\tUUID\tfile\n")
        }
        let engine = makeAttachEngine(executor: executor)

        var reply: XPCMountResponse?
        engine.attachNTFS(file.path, readOnly: true) { reply = $0 }

        #expect(reply?.ok == true)
        #expect(reply?.mountPoint == "/Volumes/加密盘")
        #expect(reply?.errorMessage == "已挂载")
        #expect(executor.calls.filter { $0.first == "attach" }.isEmpty)
    }

    @Test("attachNTFS：info 无匹配镜像 → 正常 attach 一次")
    func attachNTFSNoMatchingImageAttachesOnce() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("dislocker-file-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: file) }
        let plist = hdiutilInfoPlistOutput(images: [
            (path: "/y/other.img", mountPoints: ["/Volumes/无关卷"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            if arguments.first == "info" { return (0, plist) }
            return (0, "/Volumes/加密盘\tUUID\tfile 1\n")
        }
        let engine = makeAttachEngine(executor: executor)

        var reply: XPCMountResponse?
        engine.attachNTFS(file.path, readOnly: true) { reply = $0 }

        #expect(reply?.ok == true)
        #expect(reply?.mountPoint == "/Volumes/加密盘")
        let attachCalls = executor.calls.filter { $0.first == "attach" }
        #expect(attachCalls.count == 1)
        #expect(attachCalls[0].last == file.path)
    }

    // MARK: - unmount 与 NTFS 卷 detach 的顺序

    @Test("unmount：dislocker-file 在盘 → 先 detach NTFS 卷再走 FUSE 卸载（调用时序）")
    func unmountDetachesNTFSVolumesBeforeFuseUnmount() throws {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mountPoint = "\(root)/MacLocker-Backup"
        let order = TestOrderLog()
        let observer = OrderRecordingObserver(filePresent: true) {
            order.append("umount \($0)")
        }
        let spawner = RecordingSpawner()
        spawner.onTerminate = { _ in observer.filePresent = false }
        let plist = hdiutilInfoPlistOutput(images: [
            (path: "\(mountPoint)/dislocker-file", mountPoints: ["/Volumes/加密盘"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            order.append("hdiutil \(arguments.joined(separator: " "))")
            if arguments.first == "info" { return (0, plist) }
            return (0, "")
        }
        let registry = MountRegistry()
        let engine = makeUnmountEngine(
            mountRoot: root, spawner: spawner, observer: observer,
            hdiutilExecutor: executor, registry: registry)
        engine.mount(makeRequest()) { _ in }
        FileManager.default.createFile(
            atPath: "\(mountPoint)/dislocker-file", contents: Data())

        var reply: XPCMountResponse?
        engine.unmount(mountPoint) { reply = $0 }

        #expect(reply?.ok == true)
        #expect(order.snapshot == [
            "hdiutil info -plist",
            "hdiutil detach /Volumes/加密盘",
            "umount \(mountPoint)",
        ])
        #expect(registry.record(at: mountPoint) == nil)
    }

    @Test("unmount：detach 失败仅记日志，不阻断 FUSE 卸载成功")
    func unmountDetachFailureDoesNotBlockFuseUnmount() throws {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mountPoint = "\(root)/MacLocker-Backup"
        let order = TestOrderLog()
        let observer = OrderRecordingObserver(filePresent: true) {
            order.append("umount \($0)")
        }
        let spawner = RecordingSpawner()
        spawner.onTerminate = { _ in observer.filePresent = false }
        let plist = hdiutilInfoPlistOutput(images: [
            (path: "\(mountPoint)/dislocker-file", mountPoints: ["/Volumes/加密盘"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            order.append("hdiutil \(arguments.joined(separator: " "))")
            if arguments.first == "info" { return (0, plist) }
            return (16, "hdiutil: detach failed - busy")
        }
        let registry = MountRegistry()
        let engine = makeUnmountEngine(
            mountRoot: root, spawner: spawner, observer: observer,
            hdiutilExecutor: executor, registry: registry)
        engine.mount(makeRequest()) { _ in }
        FileManager.default.createFile(
            atPath: "\(mountPoint)/dislocker-file", contents: Data())

        var reply: XPCMountResponse?
        engine.unmount(mountPoint) { reply = $0 }

        #expect(reply?.ok == true)
        #expect(reply?.errorMessage == nil)
        #expect(order.snapshot == [
            "hdiutil info -plist",
            "hdiutil detach /Volumes/加密盘",
            "umount \(mountPoint)",
        ])
        #expect(registry.record(at: mountPoint) == nil)
    }

    @Test("unmount：dislocker-file 不在盘 → 不触碰 hdiutil executor（纯 FUSE 场景）")
    func unmountWithoutDislockerFileSkipsDetach() {
        let root = makeTempMountRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mountPoint = "\(root)/MacLocker-Backup"
        let observer = OrderRecordingObserver(filePresent: true) { _ in }
        let spawner = RecordingSpawner()
        spawner.onTerminate = { _ in observer.filePresent = false }
        let executor = RoutingHdiutilExecutor { _ in (0, "") }
        let registry = MountRegistry()
        let engine = makeUnmountEngine(
            mountRoot: root, spawner: spawner, observer: observer,
            hdiutilExecutor: executor, registry: registry)
        engine.mount(makeRequest()) { _ in }

        var reply: XPCMountResponse?
        engine.unmount(mountPoint) { reply = $0 }

        #expect(reply?.ok == true)
        #expect(executor.calls.isEmpty)
        #expect(registry.record(at: mountPoint) == nil)
    }

    /// 构造注入假 hdiutil executor 的 engine（unmount 顺序测试用；registry 由调用方持有）。
    private func makeUnmountEngine(
        mountRoot: String, spawner: ProcessSpawner, observer: MountPointObserving,
        hdiutilExecutor: HdiutilProcessExecuting, registry: MountRegistry,
        mdutilRunner: (any HdiutilProcessExecuting)? = nil,
        umountRunner: (any HdiutilProcessExecuting)? = nil
    ) -> HelperEngine {
        let launcher = DislockerLauncher(
            spawner: spawner, observer: observer,
            pollInterval: 0.01, readinessTimeout: 1)
        return HelperEngine(
            configuration: HelperConfiguration(
                dislockerPath: "/usr/bin/dislocker", mountRoot: mountRoot,
                connectionCodeRequirement: "identifier \"com.alanwang.MacLocker\""),
            sectorReader: StubSectorReader(result: .success(Data())),
            launcher: launcher,
            registry: registry,
            hdiutilExecutor: hdiutilExecutor,
            mdutilRunner: mdutilRunner,
            umountRunner: umountRunner)
    }
}

/// HdiutilProcessExecuting 替身（HelperEngineTests attachNTFS 用）。
final class FakeHdiutilExecutor: HdiutilProcessExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private let result: (code: Int32, out: String)
    private var _calls: [[String]] = []

    var calls: [[String]] {
        lock.withLock { _calls }
    }

    init(result: (code: Int32, out: String)) {
        self.result = result
    }

    func run(arguments: [String]) -> (code: Int32, out: String) {
        lock.withLock { _calls.append(arguments) }
        return result
    }
}

/// 按参数路由返回值的假 executor（detach 序列与时序断言用），记录全部调用。
final class RoutingHdiutilExecutor: HdiutilProcessExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: ([String]) -> (code: Int32, out: String)
    private var _calls: [[String]] = []

    var calls: [[String]] {
        lock.withLock { _calls }
    }

    init(handler: @escaping ([String]) -> (code: Int32, out: String)) {
        self.handler = handler
    }

    func run(arguments: [String]) -> (code: Int32, out: String) {
        lock.withLock { _calls.append(arguments) }
        return handler(arguments)
    }
}

/// 测试用线程安全时序日志（断言 hdiutil 调用与 FUSE 卸载的先后顺序）。
final class TestOrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
        lock.withLock { entries.append(entry) }
    }

    var snapshot: [String] {
        lock.withLock { entries }
    }
}

/// 观测器替身：FUSE 卸载调用转入外挂闭包（unmount 时序断言用）。
final class OrderRecordingObserver: MountPointObserving {
    var filePresent: Bool
    private let onUmount: (String) -> Void

    init(filePresent: Bool, onUmount: @escaping (String) -> Void) {
        self.filePresent = filePresent
        self.onUmount = onUmount
    }

    func containsDislockerFile(at mountPoint: String) -> Bool { filePresent }

    func bestEffortUmount(_ mountPoint: String) { onUmount(mountPoint) }
}

/// 构造 `hdiutil info -plist` 形态的夹具文本：images 数组，每项含
/// image-path 与 system-entities[{mount-point}]（XML plist，可经 String 往返）。
func hdiutilInfoPlistOutput(
    images: [(path: String, mountPoints: [String])]
) -> String {
    let imagesArray: [[String: Any]] = images.map { path, mountPoints in
        [
            "image-path": path,
            "system-entities": mountPoints.map { ["mount-point": $0] },
        ]
    }
    let data = try! PropertyListSerialization.data(
        fromPropertyList: ["images": imagesArray], format: .xml, options: 0)
    return String(data: data, encoding: .utf8)!
}

/// detach 恒失败的假 hdiutil 执行器（测试 detach 失败透传）。
final class FailingHdiutilExecutor: HdiutilProcessExecuting {
    func run(arguments: [String]) -> (code: Int32, out: String) {
        (16, "hdiutil: detach failed - device busy")
    }
}

/// 固定返回码的假 mdutil 执行器。
struct RecordingRunner: HdiutilProcessExecuting {
    let code: Int32
    func run(arguments: [String]) -> (code: Int32, out: String) { (code, "") }
}

/// 记录调用参数的假 umount 执行器。
final class UmountRecordingRunner: HdiutilProcessExecuting, @unchecked Sendable {
    let code: Int32
    var calls: [[String]]
    let lock: NSLock
    init(code: Int32, calls: inout [[String]], lock: NSLock) {
        self.code = code
        self.calls = calls
        self.lock = lock
    }
    func run(arguments: [String]) -> (code: Int32, out: String) {
        lock.lock()
        calls.append(arguments)
        lock.unlock()
        return (code, "")
    }
}

