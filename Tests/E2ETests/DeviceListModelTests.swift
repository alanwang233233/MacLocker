import Foundation
import Testing
import MacLockerCore
import MacLockerHelperCore
@testable import MacLockerApp

@Suite
struct DeviceListModelTests {

    /// 构建一个夹具驱动的扫描器：probe 全放行，disk0s3 已挂载。
    private func makeFixtureScanner(mounted: Bool = true) throws -> DeviceScanner {
        let fixture = try DeviceScannerTests.loadRealFixture()
        let gateway = FakeGateway()
        gateway.passAll = true
        let runner = FakeProcessRunner(next: fixture)
        return DeviceScanner(
            processRunner: runner,
            gateway: gateway,
            mountedPointsProvider: mounted
                ? {
                    [GatewayMountStatus(
                        mountPoint: "/Volumes/disk0s3-decrypted",
                        devicePath: "/dev/disk0s3",
                        pid: 42,
                        readOnly: true)]
                }
                : { [] })
    }

    @Test("初始状态：phase == idle，devices 为空")
    @MainActor
    func initialState() throws {
        let model = DeviceListModel(scanner: try makeFixtureScanner())
        #expect(model.phase == .idle)
        #expect(model.devices.isEmpty)
    }

    @Test("refresh 成功：devices 填充且 phase == .loaded（含空列表）")
    @MainActor
    func refreshSuccess() async throws {
        let model = DeviceListModel(scanner: try makeFixtureScanner())
        await model.refresh()
        #expect(model.phase == .loaded)
        #expect(model.devices.map { $0.partition.bsdName }
            == DeviceScannerTests.expectedBSDNames)

        // 空列表也算 loaded
        let emptyRunner = FakeProcessRunner(next: try DeviceScannerTests.loadEmptyFixture())
        let emptyScanner = DeviceScanner(
            processRunner: emptyRunner, gateway: FakeGateway(),
            mountedPointsProvider: { [] })
        let emptyModel = DeviceListModel(scanner: emptyScanner)
        await emptyModel.refresh()
        #expect(emptyModel.phase == .loaded)
        #expect(emptyModel.devices.isEmpty)
    }

    @Test("refresh 失败：phase == .failed（文案含 \"扫描\"）且 devices 保留上次结果")
    @MainActor
    func refreshFailureKeepsDevices() async throws {
        let model = DeviceListModel(scanner: try makeFixtureScanner())
        await model.refresh()
        let previous = model.devices
        #expect(!previous.isEmpty)

        // 换成必然失败的扫描器（diskutil 返回 nil）——同一次 refresh 失败
        let failingRunner = FakeProcessRunner(next: nil)
        let failingScanner = DeviceScanner(
            processRunner: failingRunner, gateway: FakeGateway(),
            mountedPointsProvider: { [] })
        let failingModel = DeviceListModel(scanner: failingScanner)
        await failingModel.refresh()
        guard case .failed(let message) = failingModel.phase else {
            Issue.record("期望 .failed，实际 \(failingModel.phase)")
            return
        }
        #expect(message.contains("扫描"))
        #expect(failingModel.devices.isEmpty)
        // 成功后失败的模型需保留旧值——用一个先成功后失败的可编程 runner 验证
        let flakyRunner = FlakyProcessRunner(first: try DeviceScannerTests.loadRealFixture(),
                                             second: nil)
        let flakyGateway = FakeGateway()
        flakyGateway.passAll = true
        let flakyModel = DeviceListModel(scanner: DeviceScanner(
            processRunner: flakyRunner, gateway: flakyGateway,
            mountedPointsProvider: { [] }))
        await flakyModel.refresh()
        let firstResult = flakyModel.devices
        #expect(!firstResult.isEmpty)
        await flakyModel.refresh()
        guard case .failed = flakyModel.phase else {
            Issue.record("期望第二次 refresh 失败")
            return
        }
        #expect(flakyModel.devices == firstResult)
    }

    @Test("并发两次 refresh 不崩溃，最终 phase 收敛为 .loaded")
    @MainActor
    func concurrentRefreshesAreSafe() async throws {
        let model = DeviceListModel(scanner: try makeFixtureScanner(mounted: false))
        async let first: Void = model.refresh()
        async let second: Void = model.refresh()
        await first
        await second
        #expect(model.phase == .loaded)
        #expect(!model.devices.isEmpty)
    }

    @Test("isMounted：alreadyMounted 设备 true，其余 false")
    @MainActor
    func isMountedChecksState() async throws {
        let model = DeviceListModel(scanner: try makeFixtureScanner())
        await model.refresh()
        let disk0s3 = model.devices.first { $0.partition.bsdName == "disk0s3" }
        let disk0s4 = model.devices.first { $0.partition.bsdName == "disk0s4" }
        #expect(model.isMounted(try #require(disk0s3)))
        #expect(!model.isMounted(try #require(disk0s4)))
    }
}

/// 先成功后失败的进程执行器。
final class FlakyProcessRunner: ProcessRunning {
    private let first: Data?
    private let second: Data?
    private var called = false

    init(first: Data?, second: Data?) {
        self.first = first
        self.second = second
    }

    func run(command: String, arguments: [String]) -> Data? {
        if called { return second }
        called = true
        return first
    }
}
