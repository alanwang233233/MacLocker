import Foundation
import MacLockerCore
import MacLockerHelperCore

// MARK: - 进程执行抽象

/// diskutil 进程执行抽象。
public protocol ProcessRunning {
    /// 返回 nil 表示执行失败（非零退出/进程错误）。
    func run(command: String, arguments: [String]) -> Data?
}

/// 生产实现：同步运行 /usr/sbin/diskutil，收集 stdout；非零退出或启动失败返回 nil。
/// scan() 已运行在 async 上下文中，这里采用同步阻塞调用（Swift 5 语言模式，项目约定可接受）；
/// 真机扫描是低频操作，阻塞成本可控。
public final class DiskUtilProcessRunner: ProcessRunning {
    public init() {}

    public func run(command: String, arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }
}

// MARK: - 扫描服务

/// 设备扫描失败原因。
public enum ScanError: Error, Equatable {
    case diskUtilFailed
    case parseFailed
    /// 全部候选探测失败（如 Helper 无响应），携带首个错误文案。
    case probeFailed(String)
}

/// 设备扫描服务：diskutil 列表 → 解析 → 候选过滤 → 网关探测 → 目录组装。
/// 纯逻辑组件，不含任何 UI 概念；全部 IO 经注入的 processRunner / gateway / mountedPointsProvider。
public final class DeviceScanner {
    private let processRunner: any ProcessRunning
    private let gateway: any PrivilegedGateway
    private let mountedPointsProvider: () async -> [GatewayMountStatus]
    /// 扫描过程事件（诊断用）：候选数、探测统计。App 侧接入操作日志。
    public var onEvent: ((String) -> Void)?

    public init(
        processRunner: any ProcessRunning,
        gateway: any PrivilegedGateway,
        mountedPointsProvider: @escaping () async -> [GatewayMountStatus] = { [] }
    ) {
        self.processRunner = processRunner
        self.gateway = gateway
        self.mountedPointsProvider = mountedPointsProvider
    }

    /// 执行一次完整扫描。
    /// - diskutil 失败 → .diskUtilFailed；plist 解析失败 → .parseFailed。
    /// - probe 结果按 bsdName 组字典（errorMessage 非空的条目按 false 处理）。
    /// - 全部候选探测失败 → .probeFailed(首个错误文案)（如 Helper 无响应，避免静默空列表）。
    public func scan() async throws -> [BitLockerDevice] {
        onEvent?("scan start")
        guard let data = processRunner.run(command: "/usr/sbin/diskutil",
                                           arguments: ["list", "-plist"]) else {
            onEvent?("scan throw diskUtilFailed")
            throw ScanError.diskUtilFailed
        }
        let parsed: [CandidatePartition]
        do {
            parsed = try DiskUtilParser.parseListPlist(data)
        } catch {
            onEvent?("scan throw parseFailed")
            throw ScanError.parseFailed
        }
        let candidates = CandidateFilter.bitLockerCandidates(parsed)
        onEvent?("scan candidates=\(candidates.count)")

        let probeItems = await gateway.probe(devicePaths: candidates.map { $0.devicePath })

        var probeResults: [String: Bool] = [:]
        var errorCount = 0
        var signatureTrueCount = 0
        var firstError: String?
        for item in probeItems {
            let bsdName = item.devicePath.hasPrefix("/dev/")
                ? String(item.devicePath.dropFirst("/dev/".count))
                : item.devicePath
            let hasError = item.errorMessage.map { !$0.isEmpty } ?? false
            if hasError {
                errorCount += 1
                if firstError == nil { firstError = item.errorMessage }
            }
            if item.hasBitLockerSignature, !hasError { signatureTrueCount += 1 }
            probeResults[bsdName] = hasError ? false : item.hasBitLockerSignature
        }

        if !candidates.isEmpty, errorCount == candidates.count {
            throw ScanError.probeFailed(firstError ?? "未知探测错误")
        }
        var stats = "scan probe ok=\(probeItems.count - errorCount) error=\(errorCount)" +
            " signatureTrue=\(signatureTrueCount)"
        if let firstError { stats += " firstError=\(firstError)" }
        onEvent?(stats)

        let mountedPoints = Set(await mountedPointsProvider().map { $0.mountPoint })
        return DeviceCatalog.assemble(
            candidates: candidates,
            probeResults: probeResults,
            mountedPoints: mountedPoints)
    }
}
