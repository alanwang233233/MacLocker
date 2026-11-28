import Foundation
import MacLockerCore

// MARK: - Gateway 值类型

/// 单个块设备的探测结果（应用侧视角）。
public struct GatewayProbeItem: Equatable {
    public let devicePath: String
    public let hasBitLockerSignature: Bool
    public let errorMessage: String?

    public init(devicePath: String, hasBitLockerSignature: Bool, errorMessage: String?) {
        self.devicePath = devicePath
        self.hasBitLockerSignature = hasBitLockerSignature
        self.errorMessage = errorMessage
    }
}

/// 挂载请求（应用侧视角）。
/// BitLockerCredentials 本身不是 Equatable（外部类型，禁止改动），
/// 故自定义 == 逐字段比较（含凭据类别与明文）。
public struct GatewayMountRequest: Equatable {
    public let devicePath: String
    public let credentials: BitLockerCredentials
    public let readOnly: Bool
    public let labelHint: String
    public let bsdName: String

    public init(
        devicePath: String, credentials: BitLockerCredentials,
        readOnly: Bool, labelHint: String, bsdName: String
    ) {
        self.devicePath = devicePath
        self.credentials = credentials
        self.readOnly = readOnly
        self.labelHint = labelHint
        self.bsdName = bsdName
    }

    public static func == (lhs: GatewayMountRequest, rhs: GatewayMountRequest) -> Bool {
        lhs.devicePath == rhs.devicePath
            && lhs.readOnly == rhs.readOnly
            && lhs.labelHint == rhs.labelHint
            && lhs.bsdName == rhs.bsdName
            && Self.credentialKey(lhs.credentials) == Self.credentialKey(rhs.credentials)
    }

    /// 凭据类别 + 明文的比较键（仅用于 == 语义，不落日志）。
    private static func credentialKey(_ credentials: BitLockerCredentials) -> (String, String) {
        switch credentials {
        case .userPassword(let secret): return ("userPassword", secret)
        case .recoveryKey(let secret): return ("recoveryKey", secret)
        }
    }
}

/// 挂载结果（应用侧视角）。
public struct GatewayMountOutcome: Equatable {
    public let ok: Bool
    public let mountPoint: String?
    public let pid: Int32?
    public let errorMessage: String?

    public init(ok: Bool, mountPoint: String?, pid: Int32?, errorMessage: String?) {
        self.ok = ok
        self.mountPoint = mountPoint
        self.pid = pid
        self.errorMessage = errorMessage
    }

    public static func success(mountPoint: String, pid: Int32) -> GatewayMountOutcome {
        GatewayMountOutcome(ok: true, mountPoint: mountPoint, pid: pid, errorMessage: nil)
    }

    public static func failure(_ message: String) -> GatewayMountOutcome {
        GatewayMountOutcome(ok: false, mountPoint: nil, pid: nil, errorMessage: message)
    }
}

/// 一条活跃挂载的状态（应用侧视角）。
public struct GatewayMountStatus: Equatable {
    public let mountPoint: String
    public let devicePath: String
    public let pid: Int32
    public let readOnly: Bool

    public init(mountPoint: String, devicePath: String, pid: Int32, readOnly: Bool) {
        self.mountPoint = mountPoint
        self.devicePath = devicePath
        self.pid = pid
        self.readOnly = readOnly
    }
}

// MARK: - 网关协议

/// 应用进程获取 root 能力的统一入口。
/// 实现一：HelperClient（SMAppService 注册的 root Helper + NSXPC，密码经 XPC 内存传递）；
/// 实现二：PromptedGateway（降级通道，逐次管理员授权跑 osascript）。
public protocol PrivilegedGateway: Sendable {
    /// 通道描述，如 "特权 Helper" / "管理员授权（逐次）"。
    var modeDescription: String { get }

    func probe(devicePaths: [String]) async -> [GatewayProbeItem]
    func mount(request: GatewayMountRequest) async -> GatewayMountOutcome
    func unmount(mountPoint: String) async -> GatewayMountOutcome
    /// NTFS 便利挂载：对 dislocker 解密产出的 dislocker-file 经 hdiutil attach
    /// 挂出 /Volumes 卷（必须由 root 执行）。
    func attachNTFS(dislockerFilePath: String, readOnly: Bool) async -> GatewayMountOutcome
    func activeMounts() async -> [GatewayMountStatus]
}

// MARK: - 工厂

/// 按注册状态自动选择特权通道。
public enum GatewayFactory {
    /// 已注册 helper 且连接工厂可用 → HelperClient；否则降级 prompted。
    /// 注意：connectionFactory 必须**透传**给 HelperClient——它每次 rpc 都要新建连接
    /// （XPC 连接经 `defer { connection.invalidate() }` 单次使用；共享一条连接会让
    /// 第二个 rpc 起全部 4097 失效超时——曾是本通道的隐蔽致命 bug）。
    public static func auto(
        registrationChecker: HelperRegistrationChecking,
        connectionFactory: @escaping () -> (any HelperXPCConnection)?,
        prompted: PromptedGateway
    ) -> any PrivilegedGateway {
        guard registrationChecker.isRegistered() else {
            return prompted
        }
        // 可用性探测：工厂造不出连接（如端点缺失）→ 降级。探测品立即丢弃。
        guard let probe = connectionFactory() else {
            return prompted
        }
        probe.invalidate()
        return HelperClient(
            connectionFactory: connectionFactory,
            registrationChecker: registrationChecker)
    }
}
