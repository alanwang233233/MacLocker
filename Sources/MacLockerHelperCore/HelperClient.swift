import Foundation
import MacLockerCore
import ServiceManagement

// MARK: - 常量

/// Helper 部署常量。
public enum HelperService {
    /// launchd daemon 的 plist 名（与 SMPrivilegedExecutables / SMAppService 对齐）。
    public static let daemonPlistName = "com.alanwang.MacLocker.helper.plist"
    /// 文件 IPC 目录（daemon 0777 创建；客户端写请求、读响应）。
    /// BTM 托管端点不投递 NSXPCListener 连接（macOS 26 实测），故用文件通道。
    public static let ipcDirectoryPath = "/Library/Application Support/MacLocker/ipc"
}

// MARK: - 错误

/// Helper RPC 层错误（Gateway 侧把它映射为 GatewayMountOutcome.failure）。
public enum HelperRPCError: Error, Equatable {
    /// replyTimeout 内 helper 未应答（helper 崩溃/挂起的看门狗兜底）。
    case timeout
    /// connectionFactory 返回 nil：无法建立 XPC 连接。
    case connectionUnavailable
    /// 无法从连接取得 remote object proxy。
    case proxyUnavailable
    /// 应答内容与协议不符。
    case invalidReply
}

// MARK: - 抽象

/// XPC 连接抽象（测试替身注入点）。
/// body 允许 async：HelperClient 在 body 内用 withCheckedContinuation 桥接 reply 回调
/// （同步闭包传入 async 位置在 Swift 中合法，规格中的同步用法不受影响）。
public protocol HelperXPCConnection: AnyObject {
    func withRemoteProxy<T>(
        _ body: @escaping (any MacLockerHelperXPC) async throws -> T
    ) async throws -> T
    func invalidate()
}

/// SMAppService 状态探测抽象。
public protocol HelperRegistrationChecking {
    func isRegistered() -> Bool
}

// MARK: - 看门狗与续体安全

/// 一次性放行闸：看门狗与正常完成二选一，后者到者被拒，保证 continuation 恰好 resume 一次。
final class CompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    /// 首个调用者胜出并返回 true；此后一律 false。
    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

/// reply 回调 → async 的续体持有者：锁保证正常应答/取消/超时三者中恰好一个 resume，
/// 消除「任务永久挂起」的续体泄漏。
final class ReplyContinuation<Reply>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Reply, Error>?

    func store(_ continuation: CheckedContinuation<Reply, Error>) {
        lock.lock()
        defer { lock.unlock() }
        self.continuation = continuation
    }

    func resume(returning value: Reply) {
        takeAndResume { $0.resume(returning: value) }
    }

    func resume(throwing error: Error) {
        takeAndResume { $0.resume(throwing: error) }
    }

    private func takeAndResume(_ action: (CheckedContinuation<Reply, Error>) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard let continuation else { return }
        self.continuation = nil
        action(continuation)
    }
}

enum RPCWatchdog {
    /// 在 replyTimeout 内竞速 work；超时则取消 work 任务并抛 HelperRPCError.timeout。
    /// continuation 必然 resume（超时与正常二选一，CompletionGate 防重复）。
    static func run<T>(
        _ timeout: TimeInterval, _ work: @escaping () async throws -> T
    ) async throws -> T {
        let gate = CompletionGate()
        return try await withCheckedThrowingContinuation { continuation in
            let workTask = Task {
                do {
                    let value = try await work()
                    if gate.tryAcquire() {
                        continuation.resume(returning: value)
                    }
                } catch {
                    if gate.tryAcquire() {
                        continuation.resume(throwing: error)
                    }
                }
            }
            let watchdog = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
                if gate.tryAcquire() {
                    workTask.cancel()
                    continuation.resume(throwing: HelperRPCError.timeout)
                }
            }
            _ = watchdog // 由 gate 保证二选一；watchdog 到点自然退出
        }
    }
}

// MARK: - NSXPC 生产连接

/// NSXPCConnection 的 HelperXPCConnection 封装（生产路径）。
final class NSXPCConnectionBox: HelperXPCConnection, @unchecked Sendable {
    private let connection: NSXPCConnection
    private let replyTimeout: TimeInterval

    init(connection: NSXPCConnection, replyTimeout: TimeInterval) {
        self.connection = connection
        self.replyTimeout = replyTimeout
    }

    func withRemoteProxy<T>(
        _ body: @escaping (any MacLockerHelperXPC) async throws -> T
    ) async throws -> T {
        // 错误回调（连接中断等）不恢复任何 continuation：应答缺失统一交给
        // replyTimeout 看门狗兜底，避免双通道竞争 resume。
        let rawProxy = connection.remoteObjectProxyWithErrorHandler { _ in }
        guard let proxy = rawProxy as? any MacLockerHelperXPC else {
            throw HelperRPCError.proxyUnavailable
        }
        return try await RPCWatchdog.run(replyTimeout) { try await body(proxy) }
    }

    func invalidate() {
        connection.invalidate()
    }
}

/// 生产连接工厂：建立到 root helper mach service 的 NSXPCConnection。
public final class NSXPCConnectionFactory {
    private let replyTimeout: TimeInterval

    public init(replyTimeout: TimeInterval = 30) {
        self.replyTimeout = replyTimeout
    }

    /// 生产路径专用：到 root helper mach service 的 NSXPCConnection
    /// （经典 launchd 安装在 /Library/LaunchDaemons 的守护进程才承诺投递连接）。
    public func make() -> (any HelperXPCConnection)? {
        let connection = NSXPCConnection(machServiceName: HelperCoreInfo.helperMachServiceName)
        connection.exportedInterface = nil
        connection.remoteObjectInterface = Self.remoteObjectInterface
        connection.resume()
        return NSXPCConnectionBox(connection: connection, replyTimeout: replyTimeout)
    }

    /// 与 HelperEngine 侧一致的入站类白名单：全部 XPC 消息类 + 容器所需 NSArray/NSString。
    static let remoteObjectInterface: NSXPCInterface = {
        let interface = NSXPCInterface(with: MacLockerHelperXPC.self)
        let messageClasses = NSSet(array: [
            XPCCredentials.self, XPCProbeRequest.self, XPCProbeItem.self,
            XPCProbeResult.self, XPCMountRequest.self, XPCMountResponse.self,
            XPCMountStatus.self, NSArray.self, NSString.self,
        ])
        let mountReplyClasses = NSSet(array: [XPCMountResponse.self, NSArray.self, NSString.self])
        let mountsReplyClasses = NSSet(array: [NSArray.self, XPCMountStatus.self])
        // 类元类型无法直接进 Swift Set<AnyHashable>，只能经 NSSet 桥接；
        // 桥接失败时返回空白名单（fail-closed：消息全部拒收，绝不放宽）。
        func hashable(_ set: NSSet) -> Set<AnyHashable> {
            (set as? Set<AnyHashable>) ?? []
        }
        let messageAllowed = hashable(messageClasses)
        let mountReplyAllowed = hashable(mountReplyClasses)
        let mountsReplyAllowed = hashable(mountsReplyClasses)
        interface.setClasses(
            messageAllowed, for: #selector(MacLockerHelperXPC.probeDevices(_:reply:)),
            argumentIndex: 0, ofReply: false)
        interface.setClasses(
            messageAllowed, for: #selector(MacLockerHelperXPC.probeDevices(_:reply:)),
            argumentIndex: 0, ofReply: true)
        interface.setClasses(
            messageAllowed, for: #selector(MacLockerHelperXPC.mount(_:reply:)),
            argumentIndex: 0, ofReply: false)
        interface.setClasses(
            mountReplyAllowed, for: #selector(MacLockerHelperXPC.mount(_:reply:)),
            argumentIndex: 0, ofReply: true)
        interface.setClasses(
            messageAllowed, for: #selector(MacLockerHelperXPC.unmount(_:reply:)),
            argumentIndex: 0, ofReply: false)
        interface.setClasses(
            mountReplyAllowed, for: #selector(MacLockerHelperXPC.unmount(_:reply:)),
            argumentIndex: 0, ofReply: true)
        interface.setClasses(
            mountsReplyAllowed, for: #selector(MacLockerHelperXPC.activeMounts(reply:)),
            argumentIndex: 0, ofReply: true)
        return interface
    }()
}

// MARK: - SMAppService 注册

/// SMAppService 生产实现：注册状态查询与注册动作（仅生产工厂引用；单测不触发）。
public final class SMAppServiceRegistrationChecker: HelperRegistrationChecking {
    public init() {}

    public func isRegistered() -> Bool {
        SMAppService.daemon(plistName: HelperService.daemonPlistName).status == .enabled
    }

    /// 注册 helper（首次安装授权）；结果以 Result 返回，由调用方决定提示与降级。
    public static func register() async -> Result<Void, Error> {
        do {
            try await SMAppService.daemon(
                plistName: HelperService.daemonPlistName
            ).register()
            return .success(())
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - HelperClient

/// 首选通道：SMAppService 注册的 root 守护进程 + NSXPCConnection（密码经 XPC 内存传递）。
public final class HelperClient: PrivilegedGateway, @unchecked Sendable {
    private let connectionFactory: () -> (any HelperXPCConnection)?
    private let registrationChecker: HelperRegistrationChecking
    private let replyTimeout: TimeInterval

    public init(
        connectionFactory: @escaping () -> (any HelperXPCConnection)?,
        registrationChecker: HelperRegistrationChecking,
        replyTimeout: TimeInterval = 30
    ) {
        self.connectionFactory = connectionFactory
        self.registrationChecker = registrationChecker
        self.replyTimeout = replyTimeout
    }

    public var modeDescription: String { "特权 Helper" }

    // MARK: PrivilegedGateway

    public func probe(devicePaths: [String]) async -> [GatewayProbeItem] {
        do {
            let result: XPCProbeResult = try await rpc { proxy, reply in
                proxy.probeDevices(XPCProbeRequest(devicePaths: devicePaths), reply: reply)
            }
            return result.items.map { item in
                GatewayProbeItem(
                    devicePath: item.devicePath,
                    hasBitLockerSignature: item.hasBitLockerSignature,
                    errorMessage: item.errorMessage)
            }
        } catch {
            return devicePaths.map { devicePath in
                GatewayProbeItem(
                    devicePath: devicePath, hasBitLockerSignature: false,
                    errorMessage: Self.describe(error))
            }
        }
    }

    public func mount(request: GatewayMountRequest) async -> GatewayMountOutcome {
        do {
            let xpcRequest = XPCMountRequest(
                devicePath: request.devicePath,
                credentials: XPCCredentials(request.credentials),
                readOnly: request.readOnly,
                labelHint: request.labelHint,
                bsdName: request.bsdName)
            let response: XPCMountResponse = try await rpc { proxy, reply in
                proxy.mount(xpcRequest, reply: reply)
            }
            if response.ok, let mountPoint = response.mountPoint, let pid = response.dislockerPID {
                return .success(mountPoint: mountPoint, pid: pid)
            }
            return .failure(response.errorMessage ?? "挂载失败")
        } catch {
            return .failure(Self.describe(error))
        }
    }

    public func unmount(mountPoint: String) async -> GatewayMountOutcome {
        do {
            let response: XPCMountResponse = try await rpc { proxy, reply in
                proxy.unmount(mountPoint, reply: reply)
            }
            if response.ok, let point = response.mountPoint {
                return .success(mountPoint: point, pid: response.dislockerPID ?? 0)
            }
            return .failure(response.errorMessage ?? "卸载失败")
        } catch {
            return .failure(Self.describe(error))
        }
    }

    public func attachNTFS(
        dislockerFilePath: String, readOnly: Bool
    ) async -> GatewayMountOutcome {
        do {
            let response: XPCMountResponse = try await rpc { proxy, reply in
                proxy.attachNTFS(dislockerFilePath, readOnly: readOnly, reply: reply)
            }
            if response.ok, let mountPoint = response.mountPoint {
                return GatewayMountOutcome(
                    ok: true, mountPoint: mountPoint, pid: nil,
                    errorMessage: response.errorMessage)
            }
            return .failure(response.errorMessage ?? "挂载失败")
        } catch {
            return .failure(Self.describe(error))
        }
    }

    public func activeMounts() async -> [GatewayMountStatus] {
        do {
            let array: NSArray = try await rpc { proxy, reply in
                proxy.activeMounts(reply: reply)
            }
            return array.compactMap { element in
                guard let status = element as? XPCMountStatus else { return nil }
                return GatewayMountStatus(
                    mountPoint: status.mountPoint, devicePath: status.devicePath,
                    pid: status.pid, readOnly: status.readOnly)
            }
        } catch {
            return []
        }
    }

    // MARK: - RPC 骨架

    /// 单次 XPC 调用：建连（失败即 connectionUnavailable）→ withRemoteProxy +
    /// withCheckedContinuation 桥接 reply → replyTimeout 看门狗兜底。
    /// ReplyContinuation 保证正常应答 / 取消 / 超时三者恰好 resume 一次，无挂起泄漏。
    private func rpc<Reply>(
        _ invoke: @escaping (any MacLockerHelperXPC, @escaping (Reply) -> Void) -> Void
    ) async throws -> Reply {
        guard let connection = connectionFactory() else {
            throw HelperRPCError.connectionUnavailable
        }
        defer { connection.invalidate() }
        return try await RPCWatchdog.run(replyTimeout) {
            let holder = ReplyContinuation<Reply>()
            return try await withTaskCancellationHandler {
                try await connection.withRemoteProxy { proxy in
                    try await withCheckedThrowingContinuation {
                        (continuation: CheckedContinuation<Reply, Error>) in
                        holder.store(continuation)
                        invoke(proxy) { reply in holder.resume(returning: reply) }
                    }
                }
            } onCancel: {
                holder.resume(throwing: HelperRPCError.timeout)
            }
        }
    }

    /// 错误 → 用户可读消息（凭据相关的 XPC 消息内容永不进入任何日志或错误文本）。
    private static func describe(_ error: Error) -> String {
        switch error as? HelperRPCError {
        case .timeout: return "特权 Helper 响应超时"
        case .connectionUnavailable: return "无法连接特权 Helper"
        case .proxyUnavailable: return "无法获得特权 Helper 代理"
        case .invalidReply: return "特权 Helper 应答格式无效"
        case .none: return "调用特权 Helper 失败：\(error)"
        }
    }
}
