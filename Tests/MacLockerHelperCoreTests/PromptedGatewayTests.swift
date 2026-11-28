import Foundation
import Testing
import MacLockerCore
@testable import MacLockerHelperCore

// MARK: - 测试替身

/// shell/osascript 替身：记录脚本、返回可配置结果。
final class FakeShell: PrivilegeShellExecuting {
    let result: (code: Int32, out: String)
    private(set) var scripts: [String] = []

    init(result: (code: Int32, out: String)) {
        self.result = result
    }

    func run(script: String) async -> (code: Int32, out: String) {
        scripts.append(script)
        return result
    }
}

/// 扇区读取替身：按路径回调产出数据，记录全部读取过的路径。
final class FakeSectorReader: RawSectorReader {
    let handler: (String) throws -> Data
    private(set) var readPaths: [String] = []

    init(handler: @escaping (String) throws -> Data) {
        self.handler = handler
    }

    func readBootSector(path: String) throws -> Data {
        readPaths.append(path)
        return try handler(path)
    }
}

/// 就绪标志持有者：测试中随时翻转 dislocker-file 出现/消失。
final class ReadinessHolder {
    var ready: Bool
    init(ready: Bool) { self.ready = ready }

    func closure() -> (String) -> Bool { { [weak self] _ in self?.ready ?? false } }
}

// MARK: - shellQuoted

@Suite
struct ShellQuotingTests {
    @Test("普通路径包单引号")
    func plainPathIsSingleQuoted() {
        #expect(PromptedGateway.shellQuoted("/tmp/a b") == "'/tmp/a b'")
    }

    @Test("路径中的单引号转义为 '\\'\\''")
    func embeddedSingleQuoteIsEscaped() {
        #expect(PromptedGateway.shellQuoted("it's") == "'it'\\''s'")
        #expect(PromptedGateway.shellQuoted("/dev/it's disk") == "'/dev/it'\\''s disk'")
    }

    @Test("空字符串转义为两个单引号")
    func emptyStringBecomesTwoQuotes() {
        #expect(PromptedGateway.shellQuoted("") == "''")
    }
}

// MARK: - probe

@Suite
struct PromptedProbeTests {
    /// 构造偏移 3 处带 BitLocker 签名的 512B 扇区。
    private static func signatureSector() -> Data {
        var sector = Data(count: 512)
        let signature = Array(BitLockerProbe.signature.utf8)
        for (offset, byte) in signature.enumerated() {
            sector[3 + offset] = byte
        }
        return sector
    }

    @Test("probe：一次 shell.run 完成全部路径，脚本带管理员授权且含全部 dd 命令")
    func probeRunsSingleShellCallWithAllPaths() async {
        let shell = FakeShell(result: (0, ""))
        let reader = FakeSectorReader(handler: { path in
            if path.hasSuffix("-0") { return Self.signatureSector() }
            return Data(repeating: 0, count: 512)
        })
        let gateway = PromptedGateway(shell: shell, sectorReader: reader, mountRoot: "/Volumes")

        let items = await gateway.probe(devicePaths: ["/dev/disk2s1", "/dev/disk3s1"])

        // 只调用一次 shell（一次扫描只弹一次密码窗）
        #expect(shell.scripts.count == 1)
        let script = shell.scripts[0]
        #expect(script.hasPrefix("do shell script \""))
        #expect(script.hasSuffix(" with administrator privileges"))
        #expect(script.contains("dd if='/dev/disk2s1'"))
        #expect(script.contains("dd if='/dev/disk3s1'"))
        #expect(script.contains("bs=512 count=1"))
        #expect(script.contains("chmod a+r"))
        // 两条路径各读一个 /tmp/maclocker-probe-<uuid>-<i> 临时文件
        #expect(reader.readPaths.count == 2)
        #expect(reader.readPaths.allSatisfy { $0.hasPrefix("/tmp/maclocker-probe-") })
        #expect(reader.readPaths.contains { $0.hasSuffix("-0") })
        #expect(reader.readPaths.contains { $0.hasSuffix("-1") })
        // 映射：路径 0 有签名，路径 1 无签名
        #expect(items == [
            GatewayProbeItem(devicePath: "/dev/disk2s1", hasBitLockerSignature: true, errorMessage: nil),
            GatewayProbeItem(devicePath: "/dev/disk3s1", hasBitLockerSignature: false, errorMessage: nil),
        ])
    }

    @Test("probe：扇区读取失败的路径产出 errorMessage")
    func probeReportsReadFailurePerPath() async {
        let shell = FakeShell(result: (0, ""))
        let reader = FakeSectorReader(handler: { path in
            if path.hasSuffix("-1") { throw SectorReadError.readFailed(path: path) }
            return Self.signatureSector()
        })
        let gateway = PromptedGateway(shell: shell, sectorReader: reader, mountRoot: "/Volumes")

        let items = await gateway.probe(devicePaths: ["/dev/disk2s1", "/dev/disk3s1"])

        #expect(items[0].hasBitLockerSignature)
        #expect(items[0].errorMessage == nil)
        #expect(!items[1].hasBitLockerSignature)
        #expect(items[1].errorMessage != nil)
    }

    @Test("probe：含单引号路径在脚本中被正确转义")
    func probeEscapesSingleQuotesInDevicePath() async {
        let shell = FakeShell(result: (0, ""))
        let reader = FakeSectorReader(handler: { _ in Data(repeating: 0, count: 512) })
        let gateway = PromptedGateway(shell: shell, sectorReader: reader, mountRoot: "/Volumes")

        _ = await gateway.probe(devicePaths: ["/dev/it's disk"])

        #expect(shell.scripts.count == 1)
        // 脚本是 osascript 字面量：shell 层的 '\'' 经 appleScriptQuoted 再转义为 '\\''
        #expect(shell.scripts[0].contains("dd if='/dev/it'\\\\''s disk'"))
    }

    @Test("probe：dd 失败（shell 非零退出）时全部路径带 errorMessage")
    func probeShellFailureMarksAllPathsWithError() async {
        let shell = FakeShell(result: (1, ""))
        let reader = FakeSectorReader(handler: { _ in Data(repeating: 0, count: 512) })
        let gateway = PromptedGateway(shell: shell, sectorReader: reader, mountRoot: "/Volumes")

        let items = await gateway.probe(devicePaths: ["/dev/disk2s1", "/dev/disk3s1"])

        // dd 失败时临时文件不存在 → reader 抛错 → 每项带 errorMessage
        #expect(items.count == 2)
        #expect(items.allSatisfy { !$0.hasBitLockerSignature && $0.errorMessage != nil })
    }
}

// MARK: - mount

@Suite
struct PromptedMountTests {
    private static func makeRequest(secret: String = "secret-pw") -> GatewayMountRequest {
        GatewayMountRequest(
            devicePath: "/dev/disk2s1", credentials: .userPassword(secret),
            readOnly: true, labelHint: "BACKUP", bsdName: "disk2s1")
    }

    private static func makeGateway(
        shell: FakeShell, holder: ReadinessHolder,
        mountRoot: String = "/Volumes", dislockerPath: String = "/opt/dislocker"
    ) -> PromptedGateway {
        PromptedGateway(
            shell: shell,
            sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: mountRoot,
            dislockerPath: dislockerPath,
            readiness: holder.closure(),
            pollInterval: 0.01,
            readinessTimeout: 0.5)
    }

    @Test("mount 成功：脚本含 DISLOCKER_PASSWORD 赋值、nohup、-- 与挂载点，pid 为 -1")
    func mountSuccessBuildsExpectedScript() async {
        let shell = FakeShell(result: (0, ""))
        let holder = ReadinessHolder(ready: true)
        let gateway = Self.makeGateway(shell: shell, holder: holder)

        let outcome = await gateway.mount(request: Self.makeRequest())

        #expect(outcome.ok)
        #expect(outcome.mountPoint == "/Volumes/MacLocker-BACKUP")
        #expect(outcome.pid == -1) // 降级模式拿不到 pid，用 -1 占位
        #expect(shell.scripts.count == 1)
        let script = shell.scripts[0]
        #expect(script.contains("mkdir -p '/Volumes/MacLocker-BACKUP'"))
        #expect(script.contains("DISLOCKER_PASSWORD='secret-pw'"))
        #expect(script.contains("nohup"))
        #expect(script.contains("'/opt/dislocker'"))
        #expect(script.contains("'-r'")) // readOnly
        #expect(script.contains("'-V'"))
        #expect(script.contains("'/dev/disk2s1'"))
        #expect(script.contains("'--'"))
        // AppleScript 包装（osascript -e 收到的是合法 AppleScript 字面量）
        #expect(script.hasPrefix("do shell script \"mkdir -p "))
        #expect(script.hasSuffix("&\" with administrator privileges"))
    }

    @Test("mount 凭据卫生：密码只出现在 DISLOCKER_PASSWORD= 赋值处（普通密码）")
    func mountKeepsPasswordOnlyInAssignment() async {
        let shell = FakeShell(result: (0, ""))
        let gateway = Self.makeGateway(shell: shell, holder: ReadinessHolder(ready: true))

        _ = await gateway.mount(request: Self.makeRequest(secret: "p@ss word"))

        let script = shell.scripts[0]
        let assignment = "DISLOCKER_PASSWORD=\(PromptedGateway.shellQuoted("p@ss word"))"
        #expect(script.contains(assignment))
        #expect(script.components(separatedBy: assignment).count - 1 == 1)
        let masked = script.replacingOccurrences(of: assignment, with: "")
        #expect(!masked.contains("p@ss word"))
    }

    @Test("mount 凭据卫生：密码含单引号/双引号时同样只出现在赋值处")
    func mountKeepsQuotedPasswordOnlyInAssignment() async {
        let shell = FakeShell(result: (0, ""))
        let gateway = Self.makeGateway(shell: shell, holder: ReadinessHolder(ready: true))

        _ = await gateway.mount(request: Self.makeRequest(secret: "it's a \"test\""))

        let script = shell.scripts[0]
        // 期望赋值经 AppleScript 层转义后的形态（与 appleScriptQuoted 同规则）
        let password = "it's a \"test\""
        let assignment = "DISLOCKER_PASSWORD=\(PromptedGateway.shellQuoted(password))"
        let appleScriptEscaped = assignment
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        #expect(script.contains(appleScriptEscaped))
        #expect(script.components(separatedBy: appleScriptEscaped).count - 1 == 1)
        let masked = script.replacingOccurrences(of: appleScriptEscaped, with: "")
        #expect(!masked.contains("it's"))
    }

    @Test("mount 就绪轮询超时 → failure「解密超时：密码可能不正确或磁盘无响应」")
    func mountTimesOutWhenNotReady() async {
        let shell = FakeShell(result: (0, ""))
        let gateway = PromptedGateway(
            shell: shell,
            sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes",
            dislockerPath: "/opt/dislocker",
            readiness: { _ in false },
            pollInterval: 0.01,
            readinessTimeout: 0.05)

        let outcome = await gateway.mount(request: Self.makeRequest())

        // 超时时无 pid 可杀进程（降级模式局限）：outcome 不携带 pid
        #expect(!outcome.ok)
        #expect(outcome.pid == nil)
        #expect(outcome.errorMessage == "解密超时：密码可能不正确或磁盘无响应")
    }

    @Test("mount shell 非零退出 → failure 且不进入就绪轮询")
    func mountFailsWhenShellFails() async {
        let shell = FakeShell(result: (1, ""))
        let gateway = Self.makeGateway(shell: shell, holder: ReadinessHolder(ready: true))

        let outcome = await gateway.mount(request: Self.makeRequest())

        #expect(!outcome.ok)
        #expect(outcome.errorMessage?.contains("退出码") == true)
        #expect(shell.scripts.count == 1)
    }
}

// MARK: - 诊断日志（logDirectory）

/// 记录 run 调用时刻目录存在性的 shell 替身（钉死「先建目录、后执行脚本」顺序）。
final class ExistenceRecordingShell: PrivilegeShellExecuting {
    let watchedDirectory: String
    private(set) var dirExistedAtRun: [Bool] = []
    init(watchedDirectory: String) { self.watchedDirectory = watchedDirectory }
    func run(script: String) async -> (code: Int32, out: String) {
        dirExistedAtRun.append(FileManager.default.fileExists(atPath: watchedDirectory))
        return (0, "")
    }
}

@Suite
struct PromptedGatewayLogTests {
    private static func makeRequest() -> GatewayMountRequest {
        GatewayMountRequest(
            devicePath: "/dev/disk2s1", credentials: .userPassword("secret-pw"),
            readOnly: true, labelHint: "BACKUP", bsdName: "disk2s1")
    }

    private static func makeGateway(
        shell: PrivilegeShellExecuting, holder: ReadinessHolder,
        logDirectory: String?
    ) -> PromptedGateway {
        PromptedGateway(
            shell: shell,
            sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes",
            dislockerPath: "/opt/dislocker",
            readiness: holder.closure(),
            pollInterval: 0.01,
            readinessTimeout: 0.5,
            logDirectory: logDirectory)
    }

    @Test("logDirectory 非 nil：mount 脚本重定向到日志文件且不含 /dev/null")
    func mountScriptRedirectsToLogFileWhenLogDirectoryProvided() async {
        let shell = FakeShell(result: (0, ""))
        let gateway = Self.makeGateway(
            shell: shell, holder: ReadinessHolder(ready: true),
            logDirectory: "/Library/Logs/MacLocker")

        _ = await gateway.mount(request: Self.makeRequest())

        let script = shell.scripts[0]
        #expect(script.contains(">'/Library/Logs/MacLocker/dislocker-disk2s1.log' 2>&1"))
        #expect(!script.contains("/dev/null"))
        // 凭据卫生与后台化形态维持不变（AppleScript 包装后缀）
        #expect(script.contains("DISLOCKER_PASSWORD='secret-pw'"))
        #expect(script.contains("nohup"))
        #expect(script.hasSuffix("&\" with administrator privileges"))
    }

    @Test("logDirectory 缺省（nil）：脚本保持旧形态 >/dev/null 2>&1")
    func mountScriptKeepsDevNullWhenLogDirectoryNil() async {
        let shell = FakeShell(result: (0, ""))
        let gateway = Self.makeGateway(
            shell: shell, holder: ReadinessHolder(ready: true), logDirectory: nil)

        _ = await gateway.mount(request: Self.makeRequest())

        let script = shell.scripts[0]
        #expect(script.contains(">/dev/null 2>&1"))
        #expect(!script.contains("dislocker-"))
    }

    @Test("readiness 超时：失败文案保留原文案且追加日志路径")
    func timeoutFailureMessageMentionsLogFilePath() async {
        let shell = FakeShell(result: (0, ""))
        let gateway = PromptedGateway(
            shell: shell,
            sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes",
            dislockerPath: "/opt/dislocker",
            readiness: { _ in false },
            pollInterval: 0.01,
            readinessTimeout: 0.05,
            logDirectory: "/Library/Logs/MacLocker")

        let outcome = await gateway.mount(request: Self.makeRequest())

        #expect(!outcome.ok)
        #expect(outcome.errorMessage == "解密超时：密码可能不正确或磁盘无响应，日志：/Library/Logs/MacLocker/dislocker-disk2s1.log")
    }

    @Test("logDirectory 指向的目录在脚本执行前被真实创建（幂等）")
    func mountCreatesLogDirectoryBeforeRunningScript() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclocker-gwlog-\(UUID().uuidString)", isDirectory: true)
            .path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(FileManager.default.fileExists(atPath: dir) == false)

        let shell = ExistenceRecordingShell(watchedDirectory: dir)
        let gateway = Self.makeGateway(
            shell: shell, holder: ReadinessHolder(ready: true), logDirectory: dir)

        _ = await gateway.mount(request: Self.makeRequest())

        #expect(shell.dirExistedAtRun == [true]) // 脚本执行时目录已存在
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)

        // 再次挂载：幂等，不崩溃
        _ = await gateway.mount(request: Self.makeRequest(bsdName: "disk3s1"))
        #expect(shell.dirExistedAtRun == [true, true])
    }

    private static func makeRequest(bsdName: String) -> GatewayMountRequest {
        GatewayMountRequest(
            devicePath: "/dev/\(bsdName)", credentials: .userPassword("secret-pw"),
            readOnly: true, labelHint: "BACKUP", bsdName: bsdName)
    }
}

// MARK: - registry / unmount / activeMounts

@Suite
struct PromptedRegistryTests {
    private static func makeRequest() -> GatewayMountRequest {
        GatewayMountRequest(
            devicePath: "/dev/disk2s1", credentials: .userPassword("secret-pw"),
            readOnly: true, labelHint: "BACKUP", bsdName: "disk2s1")
    }

    private static func makeGateway(shell: FakeShell, holder: ReadinessHolder) -> PromptedGateway {
        PromptedGateway(
            shell: shell,
            sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes",
            dislockerPath: "/opt/dislocker",
            readiness: holder.closure(),
            pollInterval: 0.01,
            readinessTimeout: 0.5)
    }

    @Test("mount 成功 → activeMounts 有记录 → unmount 后清空")
    func mountRegistersThenUnmountClears() async throws {
        let shell = FakeShell(result: (0, ""))
        let holder = ReadinessHolder(ready: true)
        let gateway = Self.makeGateway(shell: shell, holder: holder)

        let outcome = await gateway.mount(request: Self.makeRequest())
        let mountPoint = try #require(outcome.mountPoint)

        let statuses = await gateway.activeMounts()
        #expect(statuses == [
            GatewayMountStatus(
                mountPoint: mountPoint, devicePath: "/dev/disk2s1",
                pid: -1, readOnly: true),
        ])

        // dislocker-file 消失（holder.ready=false）→ 卸载成功
        holder.ready = false
        let unmountOutcome = await gateway.unmount(mountPoint: mountPoint)
        #expect(unmountOutcome.ok)
        #expect(await gateway.activeMounts().isEmpty)

        // 卸载脚本：umount + 容错；pid 为 -1（未知）时绝不出现 kill（kill -1 会广播信号）
        let unmountScript = shell.scripts[1]
        #expect(unmountScript.contains("/sbin/umount '/Volumes/MacLocker-BACKUP'"))
        #expect(unmountScript.contains("|| true"))
        #expect(!unmountScript.contains("kill"))
    }

    @Test("unmount 未注册的挂载点 → failure「挂载点未注册」，且不调用 shell")
    func unmountUnregisteredFailsWithoutShellCall() async {
        let shell = FakeShell(result: (0, ""))
        let gateway = Self.makeGateway(shell: shell, holder: ReadinessHolder(ready: false))

        let outcome = await gateway.unmount(mountPoint: "/Volumes/MacLocker-OTHER")

        #expect(!outcome.ok)
        #expect(outcome.errorMessage == "挂载点未注册")
        #expect(shell.scripts.isEmpty)
    }

    @Test("unmount 时 dislocker-file 不消失 → failure 卸载超时")
    func unmountTimesOutWhenFilePersists() async throws {
        let shell = FakeShell(result: (0, ""))
        let holder = ReadinessHolder(ready: true)
        let gateway = Self.makeGateway(shell: shell, holder: holder)

        let outcome = await gateway.mount(request: Self.makeRequest())
        let mountPoint = try #require(outcome.mountPoint)
        #expect(outcome.ok)

        let unmountOutcome = await gateway.unmount(mountPoint: mountPoint)
        #expect(!unmountOutcome.ok)
        #expect(unmountOutcome.errorMessage == "卸载失败：挂载点未能在超时内摘除")
        #expect(await gateway.activeMounts().count == 1) // 失败不移除台账
    }

    @Test("modeDescription 为「管理员授权（逐次）」")
    func modeDescriptionIsPrompted() {
        let gateway = Self.makeGateway(shell: FakeShell(result: (0, "")), holder: ReadinessHolder(ready: false))
        #expect(gateway.modeDescription == "管理员授权（逐次）")
    }
}

// MARK: - attachNTFS

@Suite
struct PromptedGatewayAttachNTFSTests {

    @Test("attachNTFS 成功：脚本含 hdiutil 参数与 -readonly，输出解析卷路径映射 success")
    func attachNTFSSuccessParsesVolumePath() async {
        let shell = FakeShell(result: (
            0,
            "/dev/disk10\t\t+\n/Volumes/加密盘\tUUID\tfile 1\n"
        ))
        let gateway = PromptedGateway(
            shell: shell, sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes")

        let outcome = await gateway.attachNTFS(
            dislockerFilePath: "/Volumes/MacLocker-X/dislocker-file", readOnly: true)

        #expect(outcome.ok)
        #expect(outcome.mountPoint == "/Volumes/加密盘")
        #expect(outcome.pid == -1)
        let script = shell.scripts[0]
        #expect(script.contains("do shell script"))
        #expect(script.contains("with administrator privileges"))
        #expect(script.contains("hdiutil attach"))
        #expect(script.contains("-imagekey diskimage-class=CRawDiskImage"))
        #expect(!script.contains("-nobrowse"))
        #expect(script.contains("-readonly"))
        #expect(script.contains("'/Volumes/MacLocker-X/dislocker-file'"))
    }

    @Test("attachNTFS：readOnly=false 时脚本不含 -readonly")
    func attachNTFSWritableScriptOmitsReadonlyFlag() async {
        let shell = FakeShell(result: (0, "/Volumes/X\tUUID\tfile 1\n"))
        let gateway = PromptedGateway(
            shell: shell, sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes")

        _ = await gateway.attachNTFS(
            dislockerFilePath: "/Volumes/MacLocker-X/dislocker-file", readOnly: false)

        #expect(!shell.scripts[0].contains("-readonly"))
    }

    @Test("attachNTFS：osascript 非零退出 → failure 带退出码与输出")
    func attachNTFSNonZeroExitFailsWithDetail() async {
        let shell = FakeShell(result: (1, "hdiutil: attach failed - no mountable file systems"))
        let gateway = PromptedGateway(
            shell: shell, sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes")

        let outcome = await gateway.attachNTFS(
            dislockerFilePath: "/x/dislocker-file", readOnly: true)

        #expect(!outcome.ok)
        #expect(outcome.errorMessage?.contains("退出码 1") == true)
        #expect(outcome.errorMessage?.contains("hdiutil: attach failed") == true)
    }

    @Test("attachNTFS：退出码 0 但无 /Volumes 行 → failure「未挂出 NTFS 卷」")
    func attachNTFSNoVolumeLinesFails() async {
        let shell = FakeShell(result: (0, "/dev/disk10\t\t+\n"))
        let gateway = PromptedGateway(
            shell: shell, sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes")

        let outcome = await gateway.attachNTFS(
            dislockerFilePath: "/x/dislocker-file", readOnly: true)

        #expect(!outcome.ok)
        #expect(outcome.errorMessage?.contains("未挂出 NTFS 卷") == true)
    }
}
