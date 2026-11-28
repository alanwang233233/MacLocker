import Foundation
import MacLockerCore

/// Helper XPC 消息层协议版本。
public enum HelperProtocolVersion {
    public static let current = 1
}

// MARK: - 消息基元

/// XPC 传输的凭据：明文只存在于内存与 XPC 传输中，
/// description/debugDescription 一律脱敏，绝不输出 secret。
public final class XPCCredentials: NSObject, NSSecureCoding {
    public enum Kind: Int {
        case userPassword = 0
        case recoveryKey = 1
    }

    public let kind: Kind
    public let secret: String

    public static var supportsSecureCoding: Bool { true }

    private enum CodingKeys {
        static let kind = "kind"
        static let secret = "secret"
    }

    public init(kind: Kind, secret: String) {
        self.kind = kind
        self.secret = secret
        super.init()
    }

    public required init?(coder: NSCoder) {
        let rawKind = coder.decodeInteger(forKey: CodingKeys.kind)
        guard let decodedKind = Kind(rawValue: rawKind) else { return nil }
        guard
            let decodedSecret = coder.decodeObject(
                of: NSString.self, forKey: CodingKeys.secret) as? String
        else { return nil }
        self.kind = decodedKind
        self.secret = decodedSecret
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(kind.rawValue, forKey: CodingKeys.kind)
        coder.encode(secret, forKey: CodingKeys.secret)
    }

    public override var description: String {
        "XPCCredentials(kind: \(kind.rawValue), secret: <redacted>)"
    }

    public override var debugDescription: String { description }
}

public extension XPCCredentials {
    /// Core 凭据 → XPC 凭据。
    convenience init(_ credentials: BitLockerCredentials) {
        switch credentials {
        case .userPassword(let password):
            self.init(kind: .userPassword, secret: password)
        case .recoveryKey(let key):
            self.init(kind: .recoveryKey, secret: key)
        }
    }

    /// XPC 凭据 → Core 凭据；kind 已由解码层保证合法。
    func toCore() -> BitLockerCredentials? {
        switch kind {
        case .userPassword: return .userPassword(secret)
        case .recoveryKey: return .recoveryKey(secret)
        }
    }
}

// MARK: - 探测消息

/// 探测请求载荷：主程序把 diskutil 过滤后的候选分区设备路径交给 Helper 逐一探测。
public final class XPCProbeRequest: NSObject, NSSecureCoding {
    public let devicePaths: [String]

    public static var supportsSecureCoding: Bool { true }

    private enum CodingKeys {
        static let devicePaths = "devicePaths"
    }

    public init(devicePaths: [String]) {
        self.devicePaths = devicePaths
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard
            let decoded = coder.decodeObject(
                of: [NSArray.self, NSString.self], forKey: CodingKeys.devicePaths)
                as? [String]
        else { return nil }
        self.devicePaths = decoded
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(devicePaths, forKey: CodingKeys.devicePaths)
    }
}

/// 单个块设备的探测结果。
public final class XPCProbeItem: NSObject, NSSecureCoding {
    public let devicePath: String
    public let hasBitLockerSignature: Bool
    public let errorMessage: String?

    public static var supportsSecureCoding: Bool { true }

    private enum CodingKeys {
        static let devicePath = "devicePath"
        static let hasBitLockerSignature = "hasBitLockerSignature"
        static let errorMessage = "errorMessage"
    }

    public init(devicePath: String, hasBitLockerSignature: Bool, errorMessage: String?) {
        self.devicePath = devicePath
        self.hasBitLockerSignature = hasBitLockerSignature
        self.errorMessage = errorMessage
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard
            let devicePath = coder.decodeObject(
                of: NSString.self, forKey: CodingKeys.devicePath) as? String
        else { return nil }
        self.devicePath = devicePath
        self.hasBitLockerSignature = coder.decodeBool(forKey: CodingKeys.hasBitLockerSignature)
        self.errorMessage =
            coder.decodeObject(of: NSString.self, forKey: CodingKeys.errorMessage) as? String
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(devicePath, forKey: CodingKeys.devicePath)
        coder.encode(hasBitLockerSignature, forKey: CodingKeys.hasBitLockerSignature)
        if let errorMessage {
            coder.encode(errorMessage, forKey: CodingKeys.errorMessage)
        }
    }
}

/// 一次探测的完整结果。
public final class XPCProbeResult: NSObject, NSSecureCoding {
    public let items: [XPCProbeItem]

    public static var supportsSecureCoding: Bool { true }

    private enum CodingKeys {
        static let items = "items"
    }

    public init(items: [XPCProbeItem]) {
        self.items = items
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard
            let decoded = coder.decodeObject(
                of: [NSArray.self, XPCProbeItem.self], forKey: CodingKeys.items)
                as? [XPCProbeItem]
        else { return nil }
        self.items = decoded
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(items, forKey: CodingKeys.items)
    }
}

// MARK: - 挂载消息

/// 挂载请求。
public final class XPCMountRequest: NSObject, NSSecureCoding {
    public let devicePath: String
    public let credentials: XPCCredentials
    public let readOnly: Bool
    public let labelHint: String
    public let bsdName: String

    public static var supportsSecureCoding: Bool { true }

    private enum CodingKeys {
        static let devicePath = "devicePath"
        static let credentials = "credentials"
        static let readOnly = "readOnly"
        static let labelHint = "labelHint"
        static let bsdName = "bsdName"
    }

    public init(
        devicePath: String, credentials: XPCCredentials, readOnly: Bool,
        labelHint: String, bsdName: String
    ) {
        self.devicePath = devicePath
        self.credentials = credentials
        self.readOnly = readOnly
        self.labelHint = labelHint
        self.bsdName = bsdName
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard
            let devicePath = coder.decodeObject(
                of: NSString.self, forKey: CodingKeys.devicePath) as? String,
            let credentials = coder.decodeObject(
                of: XPCCredentials.self, forKey: CodingKeys.credentials),
            let labelHint = coder.decodeObject(
                of: NSString.self, forKey: CodingKeys.labelHint) as? String,
            let bsdName = coder.decodeObject(
                of: NSString.self, forKey: CodingKeys.bsdName) as? String
        else { return nil }
        self.devicePath = devicePath
        self.credentials = credentials
        self.readOnly = coder.decodeBool(forKey: CodingKeys.readOnly)
        self.labelHint = labelHint
        self.bsdName = bsdName
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(devicePath, forKey: CodingKeys.devicePath)
        coder.encode(credentials, forKey: CodingKeys.credentials)
        coder.encode(readOnly, forKey: CodingKeys.readOnly)
        coder.encode(labelHint, forKey: CodingKeys.labelHint)
        coder.encode(bsdName, forKey: CodingKeys.bsdName)
    }
}

/// 挂载应答：ok 为 true 时 mountPoint 与 dislockerPID 有值。
public final class XPCMountResponse: NSObject, NSSecureCoding {
    public let ok: Bool
    public let mountPoint: String?
    public let dislockerPID: Int32?
    public let errorMessage: String?

    public static var supportsSecureCoding: Bool { true }

    private enum CodingKeys {
        static let ok = "ok"
        static let mountPoint = "mountPoint"
        static let dislockerPID = "dislockerPID"
        static let errorMessage = "errorMessage"
    }

    public init(
        ok: Bool, mountPoint: String?, dislockerPID: Int32?, errorMessage: String?
    ) {
        self.ok = ok
        self.mountPoint = mountPoint
        self.dislockerPID = dislockerPID
        self.errorMessage = errorMessage
        super.init()
    }

    public required init?(coder: NSCoder) {
        self.ok = coder.decodeBool(forKey: CodingKeys.ok)
        self.mountPoint =
            coder.decodeObject(of: NSString.self, forKey: CodingKeys.mountPoint) as? String
        self.errorMessage =
            coder.decodeObject(of: NSString.self, forKey: CodingKeys.errorMessage) as? String
        if coder.containsValue(forKey: CodingKeys.dislockerPID) {
            self.dislockerPID = coder.decodeInt32(forKey: CodingKeys.dislockerPID)
        } else {
            self.dislockerPID = nil
        }
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(ok, forKey: CodingKeys.ok)
        if let mountPoint {
            coder.encode(mountPoint, forKey: CodingKeys.mountPoint)
        }
        if let dislockerPID {
            coder.encode(dislockerPID, forKey: CodingKeys.dislockerPID)
        }
        if let errorMessage {
            coder.encode(errorMessage, forKey: CodingKeys.errorMessage)
        }
    }
}

/// 一条活跃挂载的状态（activeMounts 通道的元素）。
public final class XPCMountStatus: NSObject, NSSecureCoding {
    public let mountPoint: String
    public let devicePath: String
    public let pid: Int32
    public let readOnly: Bool

    public static var supportsSecureCoding: Bool { true }

    private enum CodingKeys {
        static let mountPoint = "mountPoint"
        static let devicePath = "devicePath"
        static let pid = "pid"
        static let readOnly = "readOnly"
    }

    public init(mountPoint: String, devicePath: String, pid: Int32, readOnly: Bool) {
        self.mountPoint = mountPoint
        self.devicePath = devicePath
        self.pid = pid
        self.readOnly = readOnly
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard
            let mountPoint = coder.decodeObject(
                of: NSString.self, forKey: CodingKeys.mountPoint) as? String,
            let devicePath = coder.decodeObject(
                of: NSString.self, forKey: CodingKeys.devicePath) as? String
        else { return nil }
        self.mountPoint = mountPoint
        self.devicePath = devicePath
        self.pid = coder.decodeInt32(forKey: CodingKeys.pid)
        self.readOnly = coder.decodeBool(forKey: CodingKeys.readOnly)
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(mountPoint, forKey: CodingKeys.mountPoint)
        coder.encode(devicePath, forKey: CodingKeys.devicePath)
        coder.encode(pid, forKey: CodingKeys.pid)
        coder.encode(readOnly, forKey: CodingKeys.readOnly)
    }
}

// MARK: - Helper XPC 协议

/// Helper 暴露给主程序的 XPC 接口。
/// 所有消息对象均为 NSSecureCoding，连接侧须以 `NSSet` 白名单校验入站类。
@objc public protocol MacLockerHelperXPC {
    func probeDevices(_ request: XPCProbeRequest, reply: @escaping (XPCProbeResult) -> Void)
    func mount(_ request: XPCMountRequest, reply: @escaping (XPCMountResponse) -> Void)
    func unmount(_ mountPoint: String, reply: @escaping (XPCMountResponse) -> Void)
    func attachNTFS(
        _ dislockerFilePath: String, readOnly: Bool,
        reply: @escaping (XPCMountResponse) -> Void)
    func activeMounts(reply: @escaping (NSArray) -> Void)
    func helperVersion(reply: @escaping (String) -> Void)
}
