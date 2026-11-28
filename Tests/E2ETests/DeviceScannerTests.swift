import Foundation
import Testing
import MacLockerCore
import MacLockerHelperCore
@testable import MacLockerApp

// MARK: - 测试替身

/// 可编程假进程执行器：返回预置字节，记录调用参数。
final class FakeProcessRunner: ProcessRunning {
    var next: Data?
    private(set) var calls: [(command: String, arguments: [String])] = []

    init(next: Data? = nil) {
        self.next = next
    }

    func run(command: String, arguments: [String]) -> Data? {
        calls.append((command, arguments))
        return next
    }
}

/// 假网关：按 devicePath 预置探测结果，记录 probe 调用。
final class FakeGateway: @unchecked Sendable, PrivilegedGateway {
    let modeDescription = "fake-gateway"
    /// true 时全部候选按探测通过处理。
    var passAll = false
    var probeResults: [String: GatewayProbeItem] = [:]
    private(set) var probeCalls: [[String]] = []

    func probe(devicePaths: [String]) async -> [GatewayProbeItem] {
        probeCalls.append(devicePaths)
        return devicePaths.map { devicePath in
            if let preset = probeResults[devicePath] {
                return preset
            }
            if passAll {
                return GatewayProbeItem(devicePath: devicePath, hasBitLockerSignature: true,
                                        errorMessage: nil)
            }
            return GatewayProbeItem(devicePath: devicePath, hasBitLockerSignature: false,
                                    errorMessage: nil)
        }
    }

    func mount(request: GatewayMountRequest) async -> GatewayMountOutcome {
        .failure("测试未实现")
    }

    func unmount(mountPoint: String) async -> GatewayMountOutcome {
        .failure("测试未实现")
    }

    func attachNTFS(dislockerFilePath: String, readOnly: Bool) async -> GatewayMountOutcome {
        .failure("测试未实现")
    }

    func activeMounts() async -> [GatewayMountStatus] { [] }
}

// MARK: - DeviceScanner 测试

@Suite
struct DeviceScannerTests {

    /// 用 #filePath 定位读取真实 diskutil 夹具（E2ETests target 无资源声明）。
    static func loadRealFixture() throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../MacLockerCoreTests/Fixtures/diskutil_list_real.plist")
        return try Data(contentsOf: url)
    }

    /// 夹具中按 CandidateFilter 通过、probe 全 true 时的预期输出（自然磁盘序）。
    static let expectedBSDNames = [
        "disk0s3", "disk0s4",
        "disk2s1", "disk2s2", "disk2s3",
        "disk4s1", "disk4s2", "disk4s3",
        "disk9s1", "disk9s3", "disk9s4",
    ]

    /// 空设备列表夹具。
    static func loadEmptyFixture() throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../MacLockerCoreTests/Fixtures/diskutil_list_empty.plist")
        return try Data(contentsOf: url)
    }

    @Test("扫描成功：probe 全 true → 输出候选全集，按自然磁盘序")
    func scanSuccessAllProbed() async throws {
        let fixture = try Self.loadRealFixture()
        let runner = FakeProcessRunner(next: fixture)
        let gateway = FakeGateway()
        gateway.passAll = true
        let scanner = DeviceScanner(processRunner: runner, gateway: gateway)

        let devices = try await scanner.scan()

        #expect(devices.map { $0.partition.bsdName } == Self.expectedBSDNames)
        #expect(devices.allSatisfy { $0.state == .notDecrypted })
        // 进程调用参数正确
        #expect(runner.calls.count == 1)
        #expect(runner.calls[0].command == "/usr/sbin/diskutil")
        #expect(runner.calls[0].arguments == ["list", "-plist"])
        // probe 收到的 devicePath 与候选一致
        #expect(gateway.probeCalls.count == 1)
        #expect(gateway.probeCalls[0] == Self.expectedBSDNames.map { "/dev/\($0)" })
    }

    @Test("扫描成功：probe 结果只保留 hasBitLockerSignature == true 的子集")
    func scanKeepsOnlyTrueProbes() async throws {
        let fixture = try Self.loadRealFixture()
        let runner = FakeProcessRunner(next: fixture)
        let gateway = FakeGateway()
        // 只放行两个候选
        gateway.probeResults["/dev/disk0s3"] =
            GatewayProbeItem(devicePath: "/dev/disk0s3", hasBitLockerSignature: true, errorMessage: nil)
        gateway.probeResults["/dev/disk4s2"] =
            GatewayProbeItem(devicePath: "/dev/disk4s2", hasBitLockerSignature: true, errorMessage: nil)
        let scanner = DeviceScanner(processRunner: runner, gateway: gateway)

        let devices = try await scanner.scan()

        #expect(devices.map { $0.partition.bsdName } == ["disk0s3", "disk4s2"])
    }

    @Test("扫描成功：errorMessage 非空的 probe 条目按 false 处理")
    func scanTreatsProbeErrorAsFalse() async throws {
        let fixture = try Self.loadRealFixture()
        let runner = FakeProcessRunner(next: fixture)
        let gateway = FakeGateway()
        gateway.passAll = true
        // 预置结果优先于 passAll：disk0s3 带非空 errorMessage → 按 false 处理
        gateway.probeResults["/dev/disk0s3"] =
            GatewayProbeItem(devicePath: "/dev/disk0s3", hasBitLockerSignature: true,
                             errorMessage: "helper 连接失败")
        let scanner = DeviceScanner(processRunner: runner, gateway: gateway)

        let devices = try await scanner.scan()

        #expect(!devices.contains { $0.partition.bsdName == "disk0s3" })
        #expect(devices.contains { $0.partition.bsdName == "disk0s4" })
    }

    @Test("扫描事件按序上报：候选数与探测统计")
    func scanEmitsDiagnosticEvents() async throws {
        let fixture = try Self.loadRealFixture()
        let runner = FakeProcessRunner(next: fixture)
        let gateway = FakeGateway()
        gateway.passAll = true
        let scanner = DeviceScanner(processRunner: runner, gateway: gateway)
        var events: [String] = []
        scanner.onEvent = { events.append($0) }

        _ = try await scanner.scan()

        #expect(events.count == 3)
        #expect(events[0] == "scan start")
        #expect(events[1] == "scan candidates=11")
        #expect(events[2] == "scan probe ok=11 error=0 signatureTrue=11")
    }

    @Test("全部探测失败 → throw .probeFailed(首个错误文案)")
    func scanThrowsProbeFailedWhenAllProbeErrored() async throws {
        let fixture = try Self.loadRealFixture()
        let runner = FakeProcessRunner(next: fixture)
        let gateway = FakeGateway()
        for name in Self.expectedBSDNames {
            gateway.probeResults["/dev/\(name)"] =
                GatewayProbeItem(devicePath: "/dev/\(name)", hasBitLockerSignature: false,
                                 errorMessage: "特权 Helper 响应超时")
        }
        let scanner = DeviceScanner(processRunner: runner, gateway: gateway)

        await #expect(throws: ScanError.probeFailed("特权 Helper 响应超时")) {
            try await scanner.scan()
        }
    }

    @Test("部分探测失败 → 正常返回，事件统计含错误数与首错")
    func scanEmitsErrorStatsOnPartialFailure() async throws {
        let fixture = try Self.loadRealFixture()
        let runner = FakeProcessRunner(next: fixture)
        let gateway = FakeGateway()
        gateway.passAll = true
        gateway.probeResults["/dev/disk9s3"] =
            GatewayProbeItem(devicePath: "/dev/disk9s3", hasBitLockerSignature: false,
                             errorMessage: "读取失败：openFailed")
        gateway.probeResults["/dev/disk9s4"] =
            GatewayProbeItem(devicePath: "/dev/disk9s4", hasBitLockerSignature: true,
                             errorMessage: nil)
        let scanner = DeviceScanner(processRunner: runner, gateway: gateway)
        var events: [String] = []
        scanner.onEvent = { events.append($0) }

        let devices = try await scanner.scan()

        // passAll 放行其余 9 个候选；disk9s3 预置错误被滤除
        #expect(!devices.contains { $0.partition.bsdName == "disk9s3" })
        #expect(devices.contains { $0.partition.bsdName == "disk9s4" })
        #expect(events[2] == "scan probe ok=10 error=1 signatureTrue=10 firstError=读取失败：openFailed")
    }

    @Test("扫描成功：mountedPointsProvider 生效 → alreadyMounted 透传")
    func scanPassesMountedPoints() async throws {
        let fixture = try Self.loadRealFixture()
        let runner = FakeProcessRunner(next: fixture)
        let gateway = FakeGateway()
        gateway.passAll = true
        let scanner = DeviceScanner(
            processRunner: runner,
            gateway: gateway,
            mountedPointsProvider: {
                [GatewayMountStatus(
                    mountPoint: "/Volumes/disk0s3-decrypted",
                    devicePath: "/dev/disk0s3",
                    pid: 42,
                    readOnly: true)]
            })

        let devices = try await scanner.scan()

        let disk0s3 = devices.first { $0.partition.bsdName == "disk0s3" }
        #expect(disk0s3?.state == .alreadyMounted(mountPoint: "/Volumes/disk0s3-decrypted"))
        #expect(devices.first { $0.partition.bsdName == "disk0s4" }?.state == .notDecrypted)
    }

    @Test("diskutil 执行失败（返回 nil）→ throw .diskUtilFailed")
    func scanThrowsDiskUtilFailed() async {
        let runner = FakeProcessRunner(next: nil)
        let scanner = DeviceScanner(processRunner: runner, gateway: FakeGateway())

        await #expect(throws: ScanError.diskUtilFailed) {
            try await scanner.scan()
        }
    }

    @Test("diskutil 返回垃圾字节 → throw .parseFailed")
    func scanThrowsParseFailed() async throws {
        let garbage = Data("not a plist at all {{{".utf8)
        let runner = FakeProcessRunner(next: garbage)
        let scanner = DeviceScanner(processRunner: runner, gateway: FakeGateway())

        await #expect(throws: ScanError.parseFailed) {
            try await scanner.scan()
        }
    }
}
