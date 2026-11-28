import Foundation
import Testing
import MacLockerCore
@testable import MacLockerHelperCore

/// PrivilegedGateway 值类型：构造与 Equatable 语义。
@Suite
struct GatewayValueTypeTests {
    @Test("GatewayMountOutcome.success 构造正确")
    func successOutcomeConstructsCorrectly() {
        let outcome = GatewayMountOutcome.success(
            mountPoint: "/Volumes/MacLocker-BACKUP", pid: 42)
        #expect(outcome == GatewayMountOutcome(
            ok: true, mountPoint: "/Volumes/MacLocker-BACKUP", pid: 42, errorMessage: nil))
        #expect(outcome.ok)
        #expect(outcome.errorMessage == nil)
    }

    @Test("GatewayMountOutcome.failure 构造正确")
    func failureOutcomeConstructsCorrectly() {
        let outcome = GatewayMountOutcome.failure("凭据无效")
        #expect(outcome == GatewayMountOutcome(
            ok: false, mountPoint: nil, pid: nil, errorMessage: "凭据无效"))
        #expect(!outcome.ok)
    }

    @Test("GatewayProbeItem 构造与相等")
    func probeItemConstructsAndCompares() {
        let ok = GatewayProbeItem(devicePath: "/dev/disk2s1", hasBitLockerSignature: true, errorMessage: nil)
        let bad = GatewayProbeItem(devicePath: "/dev/disk2s1", hasBitLockerSignature: false, errorMessage: "读取失败")
        #expect(ok != bad)
        #expect(ok.hasBitLockerSignature)
        #expect(bad.errorMessage == "读取失败")
    }

    @Test("GatewayMountRequest 构造与相等")
    func mountRequestConstructsAndCompares() {
        let request = GatewayMountRequest(
            devicePath: "/dev/disk2s1", credentials: .userPassword("pw"),
            readOnly: true, labelHint: "BACKUP", bsdName: "disk2s1")
        let same = GatewayMountRequest(
            devicePath: "/dev/disk2s1", credentials: .userPassword("pw"),
            readOnly: true, labelHint: "BACKUP", bsdName: "disk2s1")
        let different = GatewayMountRequest(
            devicePath: "/dev/disk2s1", credentials: .recoveryKey("111111-222222"),
            readOnly: true, labelHint: "BACKUP", bsdName: "disk2s1")
        #expect(request == same)
        #expect(request != different)
    }

    @Test("GatewayMountStatus 构造与相等")
    func mountStatusConstructsAndCompares() {
        let status = GatewayMountStatus(
            mountPoint: "/Volumes/MacLocker-BACKUP", devicePath: "/dev/disk2s1",
            pid: 7, readOnly: true)
        #expect(status == GatewayMountStatus(
            mountPoint: "/Volumes/MacLocker-BACKUP", devicePath: "/dev/disk2s1",
            pid: 7, readOnly: true))
        #expect(status.readOnly)
        #expect(status.pid == 7)
    }
}

/// GatewayFactory.auto：注册状态 × 连接工厂可用性 → 通道选择。
@Suite
struct GatewayFactoryTests {
    @Test("registered=true 且连接工厂可用 → HelperClient")
    func registeredWithWorkingFactoryReturnsHelperClient() {
        var factoryCalls = 0
        let gateway = GatewayFactory.auto(
            registrationChecker: FakeRegistrationChecker(registered: true),
            connectionFactory: {
                factoryCalls += 1
                return FakeConnection()
            },
            prompted: Self.makePromptedGateway())
        #expect(gateway is HelperClient)
        #expect(gateway.modeDescription == "特权 Helper")
        #expect(factoryCalls == 1)
    }

    @Test("工厂透传：每次 rpc 新建连接（不共享单一连接实例）")
    func factoryInvokedPerRpc() async {
        var factoryCalls = 0
        let gateway = GatewayFactory.auto(
            registrationChecker: FakeRegistrationChecker(registered: true),
            connectionFactory: {
                factoryCalls += 1
                return FakeConnection()
            },
            prompted: Self.makePromptedGateway())
        let before = factoryCalls  // auto 内可用性探测已消耗 1 次

        _ = await gateway.probe(devicePaths: ["/dev/disk1s1"])
        #expect(factoryCalls == before + 1)
        _ = await gateway.probe(devicePaths: ["/dev/disk1s1"])
        #expect(factoryCalls == before + 2)
    }

    @Test("registered=true 但连接工厂返回 nil → 降级 PromptedGateway")
    func registeredWithNilFactoryFallsBackToPrompted() {
        var factoryCalls = 0
        let gateway = GatewayFactory.auto(
            registrationChecker: FakeRegistrationChecker(registered: true),
            connectionFactory: {
                factoryCalls += 1
                return nil
            },
            prompted: Self.makePromptedGateway())
        #expect(gateway is PromptedGateway)
        #expect(!(gateway is HelperClient))
        #expect(gateway.modeDescription == "管理员授权（逐次）")
        #expect(factoryCalls == 1)
    }

    @Test("registered=false → PromptedGateway，且不触碰连接工厂")
    func unregisteredReturnsPromptedWithoutTouchingFactory() {
        var factoryCalls = 0
        let gateway = GatewayFactory.auto(
            registrationChecker: FakeRegistrationChecker(registered: false),
            connectionFactory: {
                factoryCalls += 1
                return FakeConnection()
            },
            prompted: Self.makePromptedGateway())
        #expect(gateway is PromptedGateway)
        #expect(gateway.modeDescription == "管理员授权（逐次）")
        #expect(factoryCalls == 0)
    }

    private static func makePromptedGateway() -> PromptedGateway {
        PromptedGateway(
            shell: FakeShell(result: (0, "")),
            sectorReader: FakeSectorReader(handler: { _ in Data() }),
            mountRoot: "/Volumes")
    }
}
