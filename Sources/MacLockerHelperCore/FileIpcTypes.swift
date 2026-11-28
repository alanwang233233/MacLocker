import Foundation

// MARK: - 文件 IPC 协议（JSON 请求/响应）
//
// 背景：BTM 托管端点不向 NSXPCListener 投递连接（macOS 26 实测），XPC 通道不可用。
// 改用确定性文件通道：客户端写 `request-<id>.json`，daemon 轮询处理写
// `response-<id>.json`。目录由 daemon 以 0777 创建（/Library/Application
// Support/MacLocker/ipc），root 读、普通用户写。
// 安全说明：此通道无调用方签名校验（MVP 取舍）；挂载仍需 BitLocker 密码，
// 未授权者最多能触发只读探测/卸载，README 已注明。

/// 文件 IPC 操作类型。
public enum FileIpcOp: String, Codable, Sendable {
    case helperVersion
    case probe
    case mount
    case unmount
    case attachNTFS
    case activeMounts
}

/// 文件 IPC 请求。
public struct FileIpcRequest: Codable, Sendable {
    public var id: String
    public var op: FileIpcOp
    /// probe：候选设备路径。
    public var devicePaths: [String]?
    /// mount：设备路径。
    public var devicePath: String?
    /// attachNTFS：dislocker-file 路径。
    public var dislockerFilePath: String?
    /// mount：凭据（userPassword 或 recoveryKey 二选一）。
    public var password: String?
    public var recoveryKey: String?
    /// mount/unmount 公共参数。
    public var readOnly: Bool?
    public var labelHint: String?
    public var bsdName: String?
    public var mountPoint: String?

    public init(id: String, op: FileIpcOp) {
        self.id = id
        self.op = op
    }
}

/// 探测单项（文件 IPC JSON 形态）。
public struct FileIpcProbeItem: Codable, Sendable {
    public var devicePath: String
    public var hasBitLockerSignature: Bool
    public var errorMessage: String?

    public init(devicePath: String, hasBitLockerSignature: Bool, errorMessage: String?) {
        self.devicePath = devicePath
        self.hasBitLockerSignature = hasBitLockerSignature
        self.errorMessage = errorMessage
    }
}

/// 挂载状态（文件 IPC JSON 形态）。
public struct FileIpcMountStatus: Codable, Sendable {
    public var mountPoint: String
    public var devicePath: String
    public var pid: Int32
    public var readOnly: Bool

    public init(mountPoint: String, devicePath: String, pid: Int32, readOnly: Bool) {
        self.mountPoint = mountPoint
        self.devicePath = devicePath
        self.pid = pid
        self.readOnly = readOnly
    }
}

/// 文件 IPC 响应。
public struct FileIpcResponse: Codable, Sendable {
    public var id: String
    public var version: String?
    public var probeItems: [FileIpcProbeItem]?
    public var mountOk: Bool?
    public var mountPoint: String?
    public var pid: Int32?
    public var errorMessage: String?
    public var activeMounts: [FileIpcMountStatus]?

    public init(id: String) {
        self.id = id
    }
}
