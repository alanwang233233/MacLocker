import Foundation
import Testing
import MacLockerCore
@testable import MacLockerHelperCore

// MARK: - 测试替身

/// 注册状态探测替身。
struct FakeRegistrationChecker: HelperRegistrationChecking {
    let registered: Bool
    func isRegistered() -> Bool { registered }
}

/// Fake Proxy：预置 XPC 应答，记录入站请求（不触发任何真实 XPC）。
final class FakeProxy: NSObject, MacLockerHelperXPC {
    var probeResult = XPCProbeResult(items: [])
    var mountResponse = XPCMountResponse(ok: false, mountPoint: nil, dislockerPID: nil, errorMessage: "未配置")
    var unmountResponse = XPCMountResponse(ok: false, mountPoint: nil, dislockerPID: nil, errorMessage: "未配置")
    var attachNTFSResponse = XPCMountResponse(ok: false, mountPoint: nil, dislockerPID: nil, errorMessage: "未配置")
    var mountStatuses: [Any] = []

    private(set) var lastProbeRequest: XPCProbeRequest?
    private(set) var lastMountRequest: XPCMountRequest?
    private(set) var lastUnmountPoint: String?
    private(set) var lastAttachNTFSPath: String?
    private(set) var lastAttachNTFSReadOnly: Bool?

    func probeDevices(_ request: XPCProbeRequest, reply: @escaping (XPCProbeResult) -> Void) {
        lastProbeRequest = request
        reply(probeResult)
    }

    func mount(_ request: XPCMountRequest, reply: @escaping (XPCMountResponse) -> Void) {
        lastMountRequest = request
        reply(mountResponse)
    }

    func unmount(_ mountPoint: String, reply: @escaping (XPCMountResponse) -> Void) {
        lastUnmountPoint = mountPoint
        reply(unmountResponse)
    }

    func attachNTFS(
        _ dislockerFilePath: String, readOnly: Bool,
        reply: @escaping (XPCMountResponse) -> Void) {
        lastAttachNTFSPath = dislockerFilePath
        lastAttachNTFSReadOnly = readOnly
        reply(attachNTFSResponse)
    }

    func activeMounts(reply: @escaping (NSArray) -> Void) {
        reply(NSArray(array: mountStatuses))
    }

    func helperVersion(reply: @escaping (String) -> Void) {
        reply("fake")
    }
}

/// Fake 连接：直接把 body 应用于 fake proxy；hangForever 时永不回复（挂起直到看门狗取消）。
final class FakeConnection: HelperXPCConnection {
    let proxy: FakeProxy
    private let hangForever: Bool
    private(set) var invalidated = false

    init(proxy: FakeProxy = FakeProxy(), hangForever: Bool = false) {
        self.proxy = proxy
        self.hangForever = hangForever
    }

    func withRemoteProxy<T>(
        _ body: (any MacLockerHelperXPC) async throws -> T
    ) async throws -> T {
        if hangForever {
            // 永不回复：挂起直到 HelperClient 看门狗取消本任务。
            try? await Task.sleep(nanoseconds: 120 * 1_000_000_000)
            throw CancellationError()
        }
        return try await body(proxy)
    }

    func invalidate() {
        invalidated = true
    }
}

// MARK: - 测试

/// HelperClient：XPC 消息 ↔ Gateway 值类型映射、超时看门狗、连接不可用降级。
@Suite
struct HelperClientTests {
    private static func makeRequest() -> GatewayMountRequest {
        GatewayMountRequest(
            devicePath: "/dev/disk2s1", credentials: .userPassword("secret-pw"),
            readOnly: true, labelHint: "BACKUP", bsdName: "disk2s1")
    }

    private static func makeClient(
        _ connection: FakeConnection, replyTimeout: TimeInterval = 30
    ) -> HelperClient {
        HelperClient(
            connectionFactory: { connection },
            registrationChecker: FakeRegistrationChecker(registered: true),
            replyTimeout: replyTimeout)
    }

    @Test("modeDescription 为「特权 Helper」")
    func modeDescriptionIsHelper() {
        #expect(Self.makeClient(FakeConnection()).modeDescription == "特权 Helper")
    }

    @Test("probe：XPCProbeResult → GatewayProbeItem 映射，请求携带全部路径")
    func probeMapsProbeResult() async {
        let proxy = FakeProxy()
        proxy.probeResult = XPCProbeResult(items: [
            XPCProbeItem(devicePath: "/dev/disk2s1", hasBitLockerSignature: true, errorMessage: nil),
            XPCProbeItem(devicePath: "/dev/disk3s1", hasBitLockerSignature: false, errorMessage: "读取失败"),
        ])
        let client = Self.makeClient(FakeConnection(proxy: proxy))

        let items = await client.probe(devicePaths: ["/dev/disk2s1", "/dev/disk3s1"])

        #expect(items == [
            GatewayProbeItem(devicePath: "/dev/disk2s1", hasBitLockerSignature: true, errorMessage: nil),
            GatewayProbeItem(devicePath: "/dev/disk3s1", hasBitLockerSignature: false, errorMessage: "读取失败"),
        ])
        #expect(proxy.lastProbeRequest?.devicePaths == ["/dev/disk2s1", "/dev/disk3s1"])
    }

    @Test("mount 成功：GatewayMountRequest → XPCMountRequest（XPCCredentials 转换）→ success")
    func mountSuccessRoundtrip() async {
        let proxy = FakeProxy()
        proxy.mountResponse = XPCMountResponse(
            ok: true, mountPoint: "/Volumes/MacLocker-BACKUP", dislockerPID: 1234, errorMessage: nil)
        let client = Self.makeClient(FakeConnection(proxy: proxy))

        let outcome = await client.mount(request: Self.makeRequest())

        #expect(outcome == .success(mountPoint: "/Volumes/MacLocker-BACKUP", pid: 1234))
        let sent = proxy.lastMountRequest
        #expect(sent?.devicePath == "/dev/disk2s1")
        #expect(sent?.credentials.kind == .userPassword)
        #expect(sent?.credentials.secret == "secret-pw")
        #expect(sent?.readOnly == true)
        #expect(sent?.labelHint == "BACKUP")
        #expect(sent?.bsdName == "disk2s1")
    }

    @Test("mount 失败：XPCMountResponse 错误消息透传")
    func mountFailurePropagatesMessage() async {
        let proxy = FakeProxy()
        proxy.mountResponse = XPCMountResponse(
            ok: false, mountPoint: nil, dislockerPID: nil, errorMessage: "凭据无效")
        let client = Self.makeClient(FakeConnection(proxy: proxy))

        let outcome = await client.mount(request: Self.makeRequest())

        #expect(!outcome.ok)
        #expect(outcome.errorMessage == "凭据无效")
    }

    @Test("unmount 成功：转发挂载点并映射 success")
    func unmountSuccessRoundtrip() async {
        let proxy = FakeProxy()
        proxy.unmountResponse = XPCMountResponse(
            ok: true, mountPoint: "/Volumes/MacLocker-BACKUP", dislockerPID: nil, errorMessage: nil)
        let client = Self.makeClient(FakeConnection(proxy: proxy))

        let outcome = await client.unmount(mountPoint: "/Volumes/MacLocker-BACKUP")

        #expect(outcome.ok)
        #expect(outcome.mountPoint == "/Volumes/MacLocker-BACKUP")
        #expect(proxy.lastUnmountPoint == "/Volumes/MacLocker-BACKUP")
    }

    @Test("activeMounts：NSArray → [GatewayMountStatus]，非 XPCMountStatus 元素被过滤")
    func activeMountsMapsArray() async {
        let proxy = FakeProxy()
        proxy.mountStatuses = [
            XPCMountStatus(
                mountPoint: "/Volumes/MacLocker-BACKUP", devicePath: "/dev/disk2s1",
                pid: 99, readOnly: false),
            "junk-element",
        ]
        let client = Self.makeClient(FakeConnection(proxy: proxy))

        let statuses = await client.activeMounts()

        #expect(statuses == [
            GatewayMountStatus(
                mountPoint: "/Volumes/MacLocker-BACKUP", devicePath: "/dev/disk2s1",
                pid: 99, readOnly: false),
        ])
    }

    @Test("超时看门狗：FakeConnection 永不回复 → mount 为 failure（含「超时」）")
    func mountTimesOutWhenConnectionNeverReplies() async {
        let client = Self.makeClient(FakeConnection(hangForever: true), replyTimeout: 0.05)

        let outcome = await client.mount(request: Self.makeRequest())

        #expect(!outcome.ok)
        #expect(outcome.mountPoint == nil)
        #expect(outcome.errorMessage?.contains("超时") == true)
    }

    @Test("超时看门狗：FakeConnection 永不回复 → probe 每项 errorMessage 含「超时」")
    func probeTimesOutWhenConnectionNeverReplies() async {
        let client = Self.makeClient(FakeConnection(hangForever: true), replyTimeout: 0.05)

        let items = await client.probe(devicePaths: ["/dev/disk2s1", "/dev/disk3s1"])

        #expect(items.count == 2)
        #expect(items.allSatisfy { !$0.hasBitLockerSignature })
        #expect(items.allSatisfy { $0.errorMessage?.contains("超时") == true })
    }

    @Test("连接工厂返回 nil → mount failure「无法连接特权 Helper」")
    func mountWithNilConnectionFactoryFails() async {
        let client = HelperClient(
            connectionFactory: { nil },
            registrationChecker: FakeRegistrationChecker(registered: true))

        let outcome = await client.mount(request: Self.makeRequest())

        #expect(!outcome.ok)
        #expect(outcome.errorMessage == "无法连接特权 Helper")
    }

    @Test("连接工厂返回 nil → probe 每项 errorMessage 为「无法连接特权 Helper」")
    func probeWithNilConnectionFactoryFailsPerItem() async {
        let client = HelperClient(
            connectionFactory: { nil },
            registrationChecker: FakeRegistrationChecker(registered: true))

        let items = await client.probe(devicePaths: ["/dev/disk2s1"])

        #expect(items.count == 1)
        #expect(items[0].errorMessage == "无法连接特权 Helper")
    }

    // MARK: - attachNTFS

    @Test("attachNTFS 成功：响应映射 success（mountPoint 有值，pid 为 nil）")
    func attachNTFSSuccessMapsOutcome() async {
        let proxy = FakeProxy()
        proxy.attachNTFSResponse = XPCMountResponse(
            ok: true, mountPoint: "/Volumes/加密盘", dislockerPID: nil,
            errorMessage: "另挂载了 /Volumes/Data One")
        let client = Self.makeClient(FakeConnection(proxy: proxy))

        let outcome = await client.attachNTFS(
            dislockerFilePath: "/Volumes/MacLocker-X/dislocker-file", readOnly: true)

        #expect(outcome.ok)
        #expect(outcome.mountPoint == "/Volumes/加密盘")
        #expect(outcome.pid == nil)
        #expect(outcome.errorMessage == "另挂载了 /Volumes/Data One")
        #expect(proxy.lastAttachNTFSPath == "/Volumes/MacLocker-X/dislocker-file")
        #expect(proxy.lastAttachNTFSReadOnly == true)
    }

    @Test("attachNTFS 失败：errorMessage 透传")
    func attachNTFSFailurePropagatesMessage() async {
        let proxy = FakeProxy()
        proxy.attachNTFSResponse = XPCMountResponse(
            ok: false, mountPoint: nil, dislockerPID: nil,
            errorMessage: "hdiutil attach 失败（退出码 91）")
        let client = Self.makeClient(FakeConnection(proxy: proxy))

        let outcome = await client.attachNTFS(dislockerFilePath: "/x/dislocker-file", readOnly: false)

        #expect(!outcome.ok)
        #expect(outcome.errorMessage == "hdiutil attach 失败（退出码 91）")
        #expect(proxy.lastAttachNTFSReadOnly == false)
    }

    @Test("连接工厂返回 nil → attachNTFS failure「无法连接特权 Helper」")
    func attachNTFSWithNilConnectionFactoryFails() async {
        let client = HelperClient(
            connectionFactory: { nil },
            registrationChecker: FakeRegistrationChecker(registered: true))

        let outcome = await client.attachNTFS(dislockerFilePath: "/x/dislocker-file", readOnly: true)

        #expect(!outcome.ok)
        #expect(outcome.errorMessage == "无法连接特权 Helper")
    }
}
