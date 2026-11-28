import Foundation
import Testing
import MacLockerCore
@testable import MacLockerHelperCore

/// XPC 消息层：NSSecureCoding 往返、负例与凭据脱敏。
@Suite
struct MessagesTests {
    // MARK: - 往返辅助

    /// 归档（requiringSecureCoding: true）→ 受控解档（ofClasses 白名单）→ 转回目标类型。
    private func roundtrip<T: NSObject & NSSecureCoding>(
        _ object: T,
        classes: [AnyClass]
    ) -> T? {
        guard
            let data = try? NSKeyedArchiver.archivedData(
                withRootObject: object, requiringSecureCoding: true)
        else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: data) as? T
    }

    /// 构造 kind rawValue 越界的归档数据：
    /// 以合法凭据归档后，把 plist $objects 中对象字典里的 kind 标量替换为目标越界值。
    private func craftedCredentialsData(rawKind: Int) -> Data? {
        guard
            let data = try? NSKeyedArchiver.archivedData(
                withRootObject: XPCCredentials(kind: .userPassword, secret: "kind-guard-probe"),
                requiringSecureCoding: true),
            let plist = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any],
            var objects = plist["$objects"] as? [Any]
        else { return nil }
        // kind 编码为对象字典内的标量：定位含 kind 键的字典并替换其值。
        var mutated = false
        for index in objects.indices {
            guard var object = objects[index] as? [String: Any],
                (object["kind"] as? Int) == XPCCredentials.Kind.userPassword.rawValue
            else { continue }
            object["kind"] = rawKind
            objects[index] = object
            mutated = true
            break
        }
        guard mutated else { return nil }
        var mutatedPlist = plist
        mutatedPlist["$objects"] = objects
        return try? PropertyListSerialization.data(
            fromPropertyList: mutatedPlist, format: .binary, options: 0)
    }

    // MARK: - supportsSecureCoding

    @Test("每个消息类的 supportsSecureCoding 恒为 true")
    func supportsSecureCodingIsAlwaysTrue() {
        #expect(XPCCredentials.supportsSecureCoding)
        #expect(XPCProbeRequest.supportsSecureCoding)
        #expect(XPCProbeItem.supportsSecureCoding)
        #expect(XPCProbeResult.supportsSecureCoding)
        #expect(XPCMountRequest.supportsSecureCoding)
        #expect(XPCMountResponse.supportsSecureCoding)
        #expect(XPCMountStatus.supportsSecureCoding)
    }

    // MARK: - XPCCredentials

    @Test("XPCCredentials 两种 kind 往返逐字段相等")
    func credentialsRoundtripBothKinds() {
        for kind in [XPCCredentials.Kind.userPassword, .recoveryKey] {
            let original = XPCCredentials(kind: kind, secret: "s3cr3t-\(kind.rawValue)")
            let decoded = roundtrip(original, classes: [XPCCredentials.self])
            #expect(decoded != nil)
            #expect(decoded?.kind == kind)
            #expect(decoded?.secret == original.secret)
        }
    }

    @Test("解码未知 kind（rawValue 99）的 XPCCredentials 返回 nil")
    func credentialsUnknownKindRejected() {
        guard let data = craftedCredentialsData(rawKind: 99) else {
            Issue.record("构造越界 kind 归档数据失败")
            return
        }
        let decoded = try? NSKeyedUnarchiver.unarchivedObject(
            ofClasses: [XPCCredentials.self], from: data)
        #expect(decoded == nil)
    }

    @Test("description 与 debugDescription 不泄露凭据明文")
    func credentialsRedacted() {
        let sentinel = "TOP-SECRET-SENTINEL-42"
        let credentials = XPCCredentials(kind: .userPassword, secret: sentinel)
        #expect(!credentials.description.contains(sentinel))
        #expect(!credentials.debugDescription.contains(sentinel))
    }

    @Test("BitLockerCredentials.userPassword 双向映射")
    func userPasswordMapping() {
        let xpc = XPCCredentials(BitLockerCredentials.userPassword("pw-secret"))
        #expect(xpc.kind == .userPassword)
        #expect(xpc.secret == "pw-secret")
        guard let core = xpc.toCore() else {
            Issue.record("toCore 不应返回 nil")
            return
        }
        guard case .userPassword(let secret) = core else {
            Issue.record("toCore 应返回 .userPassword")
            return
        }
        #expect(secret == "pw-secret")
    }

    @Test("BitLockerCredentials.recoveryKey 双向映射")
    func recoveryKeyMapping() {
        let xpc = XPCCredentials(BitLockerCredentials.recoveryKey("rk-secret"))
        #expect(xpc.kind == .recoveryKey)
        #expect(xpc.secret == "rk-secret")
        guard let core = xpc.toCore() else {
            Issue.record("toCore 不应返回 nil")
            return
        }
        guard case .recoveryKey(let secret) = core else {
            Issue.record("toCore 应返回 .recoveryKey")
            return
        }
        #expect(secret == "rk-secret")
    }

    // MARK: - 探测消息

    @Test("XPCProbeRequest 携带候选设备路径往返")
    func probeRequestRoundtrip() {
        let original = XPCProbeRequest(devicePaths: ["/dev/disk9s4", "/dev/disk2s1"])
        let decoded = roundtrip(original, classes: [XPCProbeRequest.self, NSArray.self, NSString.self])
        #expect(decoded?.devicePaths == original.devicePaths)
    }

    @Test("XPCProbeRequest 空列表往返")
    func probeRequestEmptyListRoundtrip() {
        let decoded = roundtrip(XPCProbeRequest(devicePaths: []), classes: [XPCProbeRequest.self, NSArray.self, NSString.self])
        #expect(decoded != nil)
        #expect(decoded?.devicePaths.isEmpty == true)
    }

    @Test("XPCProbeItem 往返逐字段相等")
    func probeItemRoundtrip() {
        let original = XPCProbeItem(
            devicePath: "/dev/disk4s1", hasBitLockerSignature: true, errorMessage: nil)
        let decoded = roundtrip(original, classes: [XPCProbeItem.self])
        #expect(decoded?.devicePath == original.devicePath)
        #expect(decoded?.hasBitLockerSignature == original.hasBitLockerSignature)
        #expect(decoded?.errorMessage == nil)
    }

    @Test("XPCProbeResult 含 nil 与非 nil errorMessage 条目往返")
    func probeResultRoundtrip() {
        let items = [
            XPCProbeItem(
                devicePath: "/dev/disk4s1", hasBitLockerSignature: true, errorMessage: nil),
            XPCProbeItem(
                devicePath: "/dev/disk5s1", hasBitLockerSignature: false,
                errorMessage: "扇区读取失败"),
        ]
        let decoded = roundtrip(
            XPCProbeResult(items: items),
            classes: [XPCProbeResult.self, XPCProbeItem.self])
        #expect(decoded?.items.count == 2)
        #expect(decoded?.items[0].devicePath == "/dev/disk4s1")
        #expect(decoded?.items[0].hasBitLockerSignature == true)
        #expect(decoded?.items[0].errorMessage == nil)
        #expect(decoded?.items[1].devicePath == "/dev/disk5s1")
        #expect(decoded?.items[1].hasBitLockerSignature == false)
        #expect(decoded?.items[1].errorMessage == "扇区读取失败")
    }

    // MARK: - 挂载消息

    @Test("XPCMountRequest 往返逐字段相等（含空 labelHint）")
    func mountRequestRoundtrip() {
        let original = XPCMountRequest(
            devicePath: "/dev/disk4s1",
            credentials: XPCCredentials(kind: .recoveryKey, secret: "111111-222222"),
            readOnly: true,
            labelHint: "",
            bsdName: "disk4s1")
        let decoded = roundtrip(
            original, classes: [XPCMountRequest.self, XPCCredentials.self])
        #expect(decoded?.devicePath == original.devicePath)
        #expect(decoded?.credentials.kind == .recoveryKey)
        #expect(decoded?.credentials.secret == "111111-222222")
        #expect(decoded?.readOnly == true)
        #expect(decoded?.labelHint == "")
        #expect(decoded?.bsdName == "disk4s1")
    }

    @Test("XPCMountResponse 失败态（mountPoint/dislockerPID 为 nil）往返")
    func mountResponseFailureRoundtrip() {
        let original = XPCMountResponse(
            ok: false, mountPoint: nil, dislockerPID: nil, errorMessage: "凭据校验失败")
        let decoded = roundtrip(original, classes: [XPCMountResponse.self])
        #expect(decoded?.ok == false)
        #expect(decoded?.mountPoint == nil)
        #expect(decoded?.dislockerPID == nil)
        #expect(decoded?.errorMessage == "凭据校验失败")
    }

    @Test("XPCMountResponse 成功态（mountPoint/dislockerPID 非nil）往返")
    func mountResponseSuccessRoundtrip() {
        let original = XPCMountResponse(
            ok: true, mountPoint: "/Volumes/BitLocker", dislockerPID: 4242, errorMessage: nil)
        let decoded = roundtrip(original, classes: [XPCMountResponse.self])
        #expect(decoded?.ok == true)
        #expect(decoded?.mountPoint == "/Volumes/BitLocker")
        #expect(decoded?.dislockerPID == 4242)
        #expect(decoded?.errorMessage == nil)
    }

    @Test("XPCMountStatus 往返逐字段相等")
    func mountStatusRoundtrip() {
        let original = XPCMountStatus(
            mountPoint: "/Volumes/BitLocker", devicePath: "/dev/disk4s1",
            pid: 7, readOnly: false)
        let decoded = roundtrip(original, classes: [XPCMountStatus.self])
        #expect(decoded?.mountPoint == original.mountPoint)
        #expect(decoded?.devicePath == original.devicePath)
        #expect(decoded?.pid == original.pid)
        #expect(decoded?.readOnly == original.readOnly)
    }

    @Test("XPCMountStatus 装入 NSArray 模拟 activeMounts 通道往返后字段不丢")
    func mountStatusNSArrayChannelRoundtrip() {
        let statuses = [
            XPCMountStatus(
                mountPoint: "/Volumes/BitLocker", devicePath: "/dev/disk4s1",
                pid: 100, readOnly: false),
            XPCMountStatus(
                mountPoint: "/Volumes/BitLocker-ro", devicePath: "/dev/disk5s1",
                pid: 200, readOnly: true),
        ]
        guard
            let data = try? NSKeyedArchiver.archivedData(
                withRootObject: NSArray(array: statuses), requiringSecureCoding: true)
        else {
            Issue.record("NSArray 归档失败")
            return
        }
        let decoded = try? NSKeyedUnarchiver.unarchivedObject(
            ofClasses: [NSArray.self, XPCMountStatus.self], from: data) as? [XPCMountStatus]
        #expect(decoded?.count == 2)
        #expect(decoded?.first?.mountPoint == "/Volumes/BitLocker")
        #expect(decoded?.first?.devicePath == "/dev/disk4s1")
        #expect(decoded?.first?.pid == 100)
        #expect(decoded?.first?.readOnly == false)
        #expect(decoded?.last?.mountPoint == "/Volumes/BitLocker-ro")
        #expect(decoded?.last?.devicePath == "/dev/disk5s1")
        #expect(decoded?.last?.pid == 200)
        #expect(decoded?.last?.readOnly == true)
    }

    // MARK: - 协议与版本

    @Test("MacLockerHelperXPC 协议可被实现并固定签名")
    func protocolShapePinned() {
        final class Spy: NSObject, MacLockerHelperXPC {
            func probeDevices(
                _ request: XPCProbeRequest, reply: @escaping (XPCProbeResult) -> Void) {
                reply(XPCProbeResult(items: []))
            }
            func mount(
                _ request: XPCMountRequest, reply: @escaping (XPCMountResponse) -> Void) {}
            func unmount(_ mountPoint: String, reply: @escaping (XPCMountResponse) -> Void) {}
            func attachNTFS(
                _ dislockerFilePath: String, readOnly: Bool,
                reply: @escaping (XPCMountResponse) -> Void) {}
            func activeMounts(reply: @escaping (NSArray) -> Void) {}
            func helperVersion(reply: @escaping (String) -> Void) {
                reply("\(HelperProtocolVersion.current)")
            }
        }
        let spy = Spy()
        var version: String?
        spy.helperVersion { version = $0 }
        #expect(version == "1")
    }

    @Test("HelperProtocolVersion.current 固定为 1")
    func protocolVersionPinned() {
        #expect(HelperProtocolVersion.current == 1)
    }
}
