import Foundation
import MacLockerCore

// MARK: - shell 执行抽象

/// shell/osascript 执行抽象（测试替身注入；生产用 Process 跑 /usr/bin/osascript）。
public protocol PrivilegeShellExecuting {
    /// 返回 (exitCode, stdout)；stderr 丢弃。
    func run(script: String) async -> (code: Int32, out: String)
}

/// 生产实现：Process 跑 /usr/bin/osascript（osascript 进程参数中会短暂出现完整脚本，
/// 见 PromptedGateway 的降级模式局限说明）。
public struct OsascriptShellExecutor: PrivilegeShellExecuting {
    public init() {}

    public func run(script: String) async -> (code: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let stdout = Pipe()
        process.standardOutput = stdout
        let stderr = Pipe()
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            return (127, "")
        }
        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        // 非零退出时把 osascript 的错误说明（如 User canceled. (-128)）带回给调用方，
        // 否则「退出码 1」无从排查。
        let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var output = String(data: outputData, encoding: .utf8) ?? ""
        let code = process.terminationStatus
        if code != 0, let errorText = String(data: errorData, encoding: .utf8),
            !errorText.isEmpty {
            let trimmed = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                output += (output.isEmpty ? "" : "\n") + "stderr: \(trimmed)"
            }
        }
        return (code, output)
    }
}

// MARK: - PromptedGateway

/// 降级通道：未注册 helper 时（如 CI 构建的 ad-hoc 包），每步用
/// `osascript do shell script ... with administrator privileges` 逐次弹管理员授权执行。
///
/// ## 降级模式局限（必须知晓，将写进 README）
/// - 密码经 shell 内联环境变量 `DISLOCKER_PASSWORD=...` 传递：密码会短暂出现在
///   osascript / shell 进程的 argv（`ps` 可见窗口毫秒级）。这是无 helper 构建的固有限制，
///   除非用户安装特权 Helper（HelperClient 通道），否则无法彻底消除。
/// - 脚本内所有路径与值一律经 `shellQuoted(_:)` 转义；密码只出现在
///   `DISLOCKER_PASSWORD=` 赋值处（单测钉死），绝不进入 argv 其余部分。
/// - 降级模式拿不到 dislocker 进程 pid（以 -1 占位）：就绪超时时无法杀掉 root 孤儿进程，
///   需用户手动清理；同理 unmount 脚本对 pid <= 0 不执行 kill（kill(-1) 会向全系统广播信号）。
public final class PromptedGateway: PrivilegedGateway, @unchecked Sendable {
    private let shell: PrivilegeShellExecuting
    private let sectorReader: RawSectorReader
    private let mountRoot: String
    private let dislockerPath: String
    /// disloader 输出重定向目录；nil = 维持 /dev/null 现状（无日志）。
    private let logDirectory: String?
    /// dislocker-file 就绪检测（默认文件系统实现，测试可注入缩短/翻转）。
    private let readiness: (String) -> Bool
    private let pollInterval: TimeInterval
    private let readinessTimeout: TimeInterval

    /// 内部挂载台账（简单字典 + 锁）：降级模式下 helper 不可用，由应用侧自记。
    private let registryLock = NSLock()
    private var registry: [String: GatewayMountStatus] = [:]

    public init(
        shell: PrivilegeShellExecuting,
        sectorReader: RawSectorReader = FileSectorReader(),
        mountRoot: String = "/Volumes",
        dislockerPath: String = "/usr/local/bin/dislocker",
        readiness: @escaping (String) -> Bool = PromptedGateway.defaultReadiness,
        pollInterval: TimeInterval = 0.2,
        readinessTimeout: TimeInterval = 20,
        logDirectory: String? = nil
    ) {
        self.shell = shell
        self.sectorReader = sectorReader
        self.mountRoot = mountRoot
        self.dislockerPath = dislockerPath
        self.logDirectory = logDirectory
        self.readiness = readiness
        self.pollInterval = pollInterval
        self.readinessTimeout = readinessTimeout
    }

    /// 默认就绪检测：挂载点下出现 dislocker-file。
    public static func defaultReadiness(_ mountPoint: String) -> Bool {
        let flag = (mountPoint as NSString).appendingPathComponent("dislocker-file")
        return FileManager.default.fileExists(atPath: flag)
    }

    public var modeDescription: String { "管理员授权（逐次）" }

    // MARK: - shell 引号转义

    /// POSIX 单引号转义：整段包单引号，内嵌单引号写成 '\''。
    /// 例：`it's` → `'it'\''s'`。
    public static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 把 shell 文本安全嵌入 osascript 双引号字符串字面量（转义 \ 与 "）。
    static func appleScriptQuoted(_ shellText: String) -> String {
        let escaped = shellText
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with administrator privileges"
    }

    // MARK: - probe

    /// 一次 osascript 完成全部路径的扇区采样（一次扫描只弹一次密码窗）；
    /// gateway 随后用注入的 sectorReader 读临时文件并做签名判定。
    public func probe(devicePaths: [String]) async -> [GatewayProbeItem] {
        guard !devicePaths.isEmpty else { return [] }

        let token = UUID().uuidString
        let tmpfiles = devicePaths.enumerated().map { index, _ in
            "/tmp/maclocker-probe-\(token)-\(index)"
        }
        // 每个路径：root dd 引导扇区到临时文件并放开读权限；`;` 串接使单条失败不影响后续。
        let shellCommands = devicePaths.enumerated().map { index, devicePath -> String in
            let tmpfile = Self.shellQuoted(tmpfiles[index])
            return
                "dd if=\(Self.shellQuoted(devicePath)) of=\(tmpfile) bs=512 count=1 2>/dev/null"
                + " && chmod a+r \(tmpfile)"
        }
        let script = Self.appleScriptQuoted(shellCommands.joined(separator: "; "))

        let (code, _) = await shell.run(script: script)
        if code != 0 {
            return devicePaths.map { devicePath in
                GatewayProbeItem(
                    devicePath: devicePath, hasBitLockerSignature: false,
                    errorMessage: "管理员授权命令失败（退出码 \(code)）")
            }
        }

        var items: [GatewayProbeItem] = []
        for (index, devicePath) in devicePaths.enumerated() {
            let tmpfile = tmpfiles[index]
            defer { try? FileManager.default.removeItem(atPath: tmpfile) } // 读完即删（best-effort）
            do {
                let sector = try sectorReader.readBootSector(path: tmpfile)
                items.append(GatewayProbeItem(
                    devicePath: devicePath,
                    hasBitLockerSignature: BitLockerProbe.hasSignature(inSector: sector),
                    errorMessage: nil))
            } catch {
                items.append(GatewayProbeItem(
                    devicePath: devicePath, hasBitLockerSignature: false,
                    errorMessage: "引导扇区读取失败：\(error)"))
            }
        }
        return items
    }

    // MARK: - mount

    public func mount(request: GatewayMountRequest) async -> GatewayMountOutcome {
        let mountPoint = MountPathPlanner.uniqueMountPath(
            label: request.labelHint, bsdName: request.bsdName,
            taken: takenMountPoints(), root: mountRoot)
        let spec = DislockerCommandBuilder.makeSpec(
            devicePath: request.devicePath, mountPoint: mountPoint,
            credentials: request.credentials, readOnly: request.readOnly,
            dislockerPath: dislockerPath)
        guard let secret = spec.environment["DISLOCKER_PASSWORD"] else {
            return .failure("凭据缺失")
        }

        // 日志目录 best-effort 预创建（幂等）；失败静默——脚本内重定向写不了也无碍主流程。
        let logFilePath = logDirectory.map {
            ($0 as NSString).appendingPathComponent("dislocker-\(request.bsdName).log")
        }
        if let logDirectory {
            try? FileManager.default.createDirectory(
                atPath: logDirectory, withIntermediateDirectories: true)
        }

        let script = Self.appleScriptQuoted(Self.mountScript(
            mountPoint: mountPoint, secret: secret, argv: spec.argv,
            logFilePath: logFilePath))

        let (code, output) = await shell.run(script: script)
        guard code == 0 else {
            let detail = output.isEmpty ? "" : "：\(output)"
            return .failure("管理员授权命令失败（退出码 \(code)）\(detail)")
        }

        guard await waitForReadiness(mountPoint: mountPoint) else {
            // 降级模式无 pid（-1 占位），无法杀 root 孤儿进程——见类文档局限说明。
            var message = "解密超时：密码可能不正确或磁盘无响应"
            if let logFilePath {
                message += "，日志：\(logFilePath)"
            }
            return .failure(message)
        }

        // 降级模式拿不到 dislocker pid，以 -1 占位（见类文档局限说明）。
        let status = GatewayMountStatus(
            mountPoint: mountPoint, devicePath: request.devicePath,
            pid: -1, readOnly: request.readOnly)
        register(status)
        return .success(mountPoint: mountPoint, pid: -1)
    }

    /// 构造挂载脚本。**凭据卫生**：密码只出现在 `DISLOCKER_PASSWORD=` 赋值处
    /// （经 shellQuoted 转义），绝不进入 argv 或脚本其余部分（单测钉死）。
    /// - Parameter logFilePath: 非 nil 时输出重定向到该日志文件；nil 维持 /dev/null。
    static func mountScript(
        mountPoint: String, secret: String, argv: [String], logFilePath: String? = nil
    ) -> String {
        let quotedArgv = argv.map { shellQuoted($0) }.joined(separator: " ")
        let assignment = "DISLOCKER_PASSWORD=\(shellQuoted(secret))"
        let redirect: String
        if let logFilePath {
            redirect = ">\(shellQuoted(logFilePath)) 2>&1"
        } else {
            redirect = ">/dev/null 2>&1"
        }
        return "mkdir -p \(shellQuoted(mountPoint)) && "
            + "\(assignment) nohup \(quotedArgv) \(redirect) &"
    }

    /// 轮询挂载点就绪（readiness 闭包），超时返回 false。
    private func waitForReadiness(mountPoint: String) async -> Bool {
        let deadline = Date().addingTimeInterval(readinessTimeout)
        while Date() < deadline {
            if readiness(mountPoint) { return true }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        return readiness(mountPoint)
    }

    // MARK: - unmount

    public func unmount(mountPoint: String) async -> GatewayMountOutcome {
        guard let record = record(at: mountPoint) else {
            return .failure("挂载点未注册")
        }

        let script = Self.appleScriptQuoted(Self.unmountScript(mountPoint: mountPoint, pid: record.pid))
        let (code, _) = await shell.run(script: script)
        guard code == 0 else {
            return .failure("管理员授权命令失败（退出码 \(code)）")
        }

        // 轮询 dislocker-file 消失（短超时）。
        let deadline = Date().addingTimeInterval(readinessTimeout)
        while Date() < deadline {
            if !readiness(mountPoint) {
                remove(mountPoint: mountPoint)
                return .success(mountPoint: mountPoint, pid: record.pid)
            }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        return .failure("卸载失败：挂载点未能在超时内摘除")
    }

    /// 构造卸载脚本：先杀 dislocker（若已知 pid），再容错 umount。
    /// pid <= 0（降级模式占位 -1，未知）时绝不生成 kill——kill(-1) 会向全系统广播信号。
    static func unmountScript(mountPoint: String, pid: Int32) -> String {
        var commands: [String] = []
        if pid > 0 {
            commands.append("kill \(shellQuoted(String(pid))) 2>/dev/null")
            commands.append("sleep 1")
        }
        commands.append("/sbin/umount \(shellQuoted(mountPoint)) 2>/dev/null || true")
        return commands.joined(separator: "; ")
    }

    // MARK: - attachNTFS

    /// 降级通道的 NTFS 便利挂载：osascript 管理员授权执行
    /// `hdiutil attach -imagekey diskimage-class=CRawDiskImage -nobrowse [-readonly] <file>`，
    /// 解析输出取首个 /Volumes 路径。
    public func attachNTFS(
        dislockerFilePath: String, readOnly: Bool
    ) async -> GatewayMountOutcome {
        var hdiutilArguments = [
            "attach",
            "-imagekey", "diskimage-class=CRawDiskImage",
            "-nobrowse",
        ]
        if readOnly {
            hdiutilArguments.append("-readonly")
        }
        hdiutilArguments.append(Self.shellQuoted(dislockerFilePath))
        let script = Self.appleScriptQuoted("/usr/bin/hdiutil " + hdiutilArguments.joined(separator: " "))

        let (code, output) = await shell.run(script: script)
        guard code == 0 else {
            let detail = output.isEmpty ? "" : "：\(output)"
            return .failure("管理员授权命令失败（退出码 \(code)）\(detail)")
        }
        let paths = HdiutilOutputParser.volumePaths(fromOutput: output)
        guard let mountPoint = paths.first else {
            return .failure("未挂出 NTFS 卷（可能未安装 NTFS 驱动）")
        }
        // 降级模式拿不到 pid，以 -1 占位（见类文档局限说明）。
        return .success(mountPoint: mountPoint, pid: -1)
    }

    // MARK: - activeMounts

    public func activeMounts() async -> [GatewayMountStatus] {
        registrySnapshot().sorted { $0.mountPoint < $1.mountPoint }
    }

    // MARK: - registry 私有辅助（全部为同步函数：锁不出现在 async 上下文）

    private func registrySnapshot() -> [GatewayMountStatus] {
        registryLock.lock()
        defer { registryLock.unlock() }
        return Array(registry.values)
    }

    private func takenMountPoints() -> Set<String> {
        registryLock.lock()
        defer { registryLock.unlock() }
        return Set(registry.keys)
    }

    private func register(_ status: GatewayMountStatus) {
        registryLock.lock()
        defer { registryLock.unlock() }
        registry[status.mountPoint] = status
    }

    private func record(at mountPoint: String) -> GatewayMountStatus? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return registry[mountPoint]
    }

    private func remove(mountPoint: String) {
        registryLock.lock()
        defer { registryLock.unlock() }
        registry.removeValue(forKey: mountPoint)
    }
}
