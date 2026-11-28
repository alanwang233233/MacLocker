import Foundation
import Testing
@testable import MacLockerCore
import MacLockerHelperCore
@testable import MacLockerApp

// MARK: - 替身

/// 记录 mount 请求并回预置 outcome 的网关替身。
final class DecryptFlowFakeGateway: @unchecked Sendable, PrivilegedGateway {
    private let lock = NSLock()
    let modeDescription = "fake-gateway"

    private var _outcome: GatewayMountOutcome
    private var _mountRequests: [GatewayMountRequest] = []

    var mountRequests: [GatewayMountRequest] {
        lock.withLock { _mountRequests }
    }

    init(outcome: GatewayMountOutcome) {
        _outcome = outcome
    }

    func mount(request: GatewayMountRequest) async -> GatewayMountOutcome {
        lock.withLock { _mountRequests.append(request) }
        return _outcome
    }

    func probe(devicePaths: [String]) async -> [GatewayProbeItem] { [] }
    func unmount(mountPoint: String) async -> GatewayMountOutcome { .failure("未实现") }
    func attachNTFS(dislockerFilePath: String, readOnly: Bool) async -> GatewayMountOutcome {
        .failure("未实现")
    }
    func activeMounts() async -> [GatewayMountStatus] { [] }
}

// MARK: - 夹具

@Suite
struct DecryptFlowModelTests {

    /// 构造一个 BitLocker 设备夹具。
    @MainActor
    private func makeDevice(
        bsdName: String = "disk9s2",
        volumeName: String = "BITLOCKER",
        state: MountState = .notDecrypted
    ) -> BitLockerDevice {
        BitLockerDevice(
            partition: CandidatePartition(
                bsdName: bsdName,
                devicePath: "/dev/\(bsdName)",
                sizeBytes: 1_000_000,
                partitionTypeHint: "Windows BitLocker",
                volumeName: volumeName,
                isWholeDisk: false,
                isInternal: false,
                isRemovable: true),
            state: state)
    }

    @MainActor
    private func makeModel(
        device: BitLockerDevice?,
        outcome: GatewayMountOutcome = .success(mountPoint: "/Volumes/disk9s2-decrypted", pid: 4321)
    ) -> (DecryptFlowModel, DecryptFlowFakeGateway) {
        let gateway = DecryptFlowFakeGateway(outcome: outcome)
        let model = DecryptFlowModel(gateway: gateway)
        if let device {
            model.begin(device: device)
        }
        return (model, gateway)
    }

    // MARK: canSubmit 分支

    @Test("canSubmit：无设备时为 false")
    @MainActor
    func canSubmitWithoutDevice() {
        let (model, _) = makeModel(device: nil)
        model.password = "secret"
        #expect(!model.canSubmit())
    }

    @Test("canSubmit：密码模式凭据为空时为 false，非空为 true")
    @MainActor
    func canSubmitPasswordMode() {
        let (model, _) = makeModel(device: makeDevice())
        #expect(!model.canSubmit())
        model.password = "secret"
        #expect(model.canSubmit())
    }

    @Test("canSubmit：恢复密钥模式剔除空格与连字符后须全为数字")
    @MainActor
    func canSubmitRecoveryKeyMode() {
        let (model, _) = makeModel(device: makeDevice())
        model.useRecoveryKey = true

        model.recoveryKey = "123456-123456-123456-123456-123456-123456-123456-123456"
        #expect(model.canSubmit())

        model.recoveryKey = "123456 123456 123456"
        #expect(model.canSubmit())

        model.recoveryKey = ""
        #expect(!model.canSubmit())

        model.recoveryKey = "123456-ABCDEF"
        #expect(!model.canSubmit())

        model.recoveryKey = "  12 34 56 "
        #expect(model.canSubmit())
    }

    @Test("canSubmit：mounting 中禁止重复提交，成功与失败态均允许")
    @MainActor
    func canSubmitRespectsStage() async {
        // 失败态：允许重试
        let (failedModel, _) = makeModel(
            device: makeDevice(),
            outcome: .failure("密码错误"))
        failedModel.password = "secret"
        await failedModel.submit()
        guard case .failed = failedModel.stage else {
            Issue.record("期望 .failed，实际 \(failedModel.stage)")
            return
        }
        #expect(failedModel.canSubmit())

        // 成功态：不再允许提交
        let (okModel, _) = makeModel(device: makeDevice())
        okModel.password = "secret"
        await okModel.submit()
        guard case .succeeded = okModel.stage else {
            Issue.record("期望 .succeeded，实际 \(okModel.stage)")
            return
        }
        #expect(!okModel.canSubmit())
    }

    @Test("canSubmit：mounting 中禁止提交（慢网关期间）")
    @MainActor
    func canSubmitFalseWhileMounting() async {
        // 成功 outcome 但 submit 尚未返回前检查：用有副作用的 outcome 延迟验证 mounting 中标志
        // 简化：提交前填好凭据，submit 进行中 canSubmit 必须为 false。
        let gateway = SlowMountGateway()
        let model = DecryptFlowModel(gateway: gateway)
        model.begin(device: makeDevice())
        model.password = "secret"
        let task = Task { await model.submit() }
        // 等待网关被调用，此刻模型处于 mounting
        await gateway.waitUntilCalled()
        #expect(!model.canSubmit())
        guard case .mounting = model.stage else {
            Issue.record("期望 .mounting，实际 \(model.stage)")
            return
        }
        gateway.release()
        await task.value
    }

    // MARK: submit 成功

    @Test("submit 成功：stage 变迁且请求字段逐项正确")
    @MainActor
    func submitSuccessRequestFields() async throws {
        let (model, gateway) = makeModel(device: makeDevice())
        model.password = "secret"
        model.readOnly = false
        await model.submit()

        guard case .succeeded(let mountPoint, let pid) = model.stage else {
            Issue.record("期望 .succeeded，实际 \(model.stage)")
            return
        }
        #expect(mountPoint == "/Volumes/disk9s2-decrypted")
        #expect(pid == 4321)

        #expect(gateway.mountRequests.count == 1)
        let request = try #require(gateway.mountRequests.first)
        #expect(request.devicePath == "/dev/disk9s2")
        #expect(request.readOnly == false)
        #expect(request.labelHint == "BITLOCKER")
        #expect(request.bsdName == "disk9s2")
        guard case .userPassword(let secret) = request.credentials else {
            Issue.record("期望 .userPassword，实际 \(request.credentials)")
            return
        }
        #expect(secret == "secret")
    }

    @Test("submit 成功：恢复密钥清洗后以 .recoveryKey 传递")
    @MainActor
    func submitRecoveryKeyNormalized() async throws {
        let (model, gateway) = makeModel(device: makeDevice())
        model.useRecoveryKey = true
        model.recoveryKey = " 123456-123456-123456-123456-123456-123456-123456-123456 "
        await model.submit()

        let request = try #require(gateway.mountRequests.first)
        guard case .recoveryKey(let key) = request.credentials else {
            Issue.record("期望 .recoveryKey，实际 \(request.credentials)")
            return
        }
        #expect(key == "123456-123456-123456-123456-123456-123456-123456-123456".replacingOccurrences(of: "-", with: ""))
    }

    @Test("submit 成功：onMounted 被调用且参数正确")
    @MainActor
    func submitSuccessCallsOnMounted() async {
        let (model, _) = makeModel(device: makeDevice())
        var reported: [(String, Int32)] = []
        model.onMounted = { mountPoint, pid in reported.append((mountPoint, pid)) }
        model.password = "secret"
        await model.submit()

        #expect(reported.count == 1)
        #expect(reported.first?.0 == "/Volumes/disk9s2-decrypted")
        #expect(reported.first?.1 == 4321)
    }

    // MARK: submit 失败

    @Test("submit 失败：failed 透传 errorMessage 且可重试")
    @MainActor
    func submitFailureTransfersMessage() async {
        let (model, _) = makeModel(
            device: makeDevice(),
            outcome: .failure("密码错误，剩余尝试 2 次"))
        model.password = "wrong"
        await model.submit()

        guard case .failed(let message) = model.stage else {
            Issue.record("期望 .failed，实际 \(model.stage)")
            return
        }
        #expect(message == "密码错误，剩余尝试 2 次")
        #expect(model.canSubmit())
    }

    @Test("submit 失败：onMountFailure 钩子收到同一文案；未设置钩子时静默")
    @MainActor
    func submitFailureCallsOnMountFailureHook() async {
        let (model, _) = makeModel(
            device: makeDevice(),
            outcome: .failure("解密超时：密码可能不正确或磁盘无响应"))
        var received: [String] = []
        model.onMountFailure = { message in received.append(message) }
        model.password = "wrong"
        await model.submit()

        #expect(received == ["解密超时：密码可能不正确或磁盘无响应"])

        // 未设置钩子：不崩溃
        let (plainModel, _) = makeModel(device: makeDevice(), outcome: .failure("挂载失败"))
        plainModel.password = "wrong"
        await plainModel.submit()
        guard case .failed = plainModel.stage else {
            Issue.record("期望 .failed，实际 \(plainModel.stage)")
            return
        }
    }

    @Test("submit 成功：onMountFailure 不被调用")
    @MainActor
    func submitSuccessDoesNotCallOnMountFailure() async {
        let (model, _) = makeModel(device: makeDevice())
        var called = false
        model.onMountFailure = { _ in called = true }
        model.password = "secret"
        await model.submit()

        #expect(called == false)
        guard case .succeeded = model.stage else {
            Issue.record("期望 .succeeded，实际 \(model.stage)")
            return
        }
    }

    // MARK: begin / reset

    @Test("begin：设定目标并清空输入，stage 归 idle")
    @MainActor
    func beginClearsInputs() {
        let (model, _) = makeModel(device: makeDevice(bsdName: "disk1s3"))
        model.password = "old"
        model.recoveryKey = "999999"
        model.useRecoveryKey = true
        model.readOnly = false

        let next = makeDevice(bsdName: "disk9s2", volumeName: "NEXT")
        model.begin(device: next)

        #expect(model.device?.partition.bsdName == "disk9s2")
        #expect(model.password.isEmpty)
        #expect(model.recoveryKey.isEmpty)
        #expect(!model.useRecoveryKey)
        #expect(model.readOnly)
        #expect(model.stage == .idle)
    }

    @Test("reset：状态归零但保留 device")
    @MainActor
    func resetKeepsDevice() async {
        let (model, _) = makeModel(device: makeDevice())
        var reported: [(String, Int32)] = []
        model.onMounted = { mountPoint, pid in reported.append((mountPoint, pid)) }
        model.password = "secret"
        model.useRecoveryKey = false
        model.readOnly = false
        await model.submit()
        #expect(reported.count == 1)

        model.reset()
        #expect(model.stage == .idle)
        #expect(model.password.isEmpty)
        #expect(model.recoveryKey.isEmpty)
        #expect(!model.useRecoveryKey)
        #expect(model.readOnly)
        #expect(model.device?.partition.bsdName == "disk9s2")
    }
}

// MARK: - 慢网关（用于验证 mounting 中间态）

final class SlowMountGateway: @unchecked Sendable, PrivilegedGateway {
    private let lock = NSLock()
    private var called = false
    private var shouldReturn = false
    let modeDescription = "slow-gateway"

    func waitUntilCalled(timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if lock.withLock({ called }) { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func release() {
        lock.withLock { shouldReturn = true }
    }

    func mount(request: GatewayMountRequest) async -> GatewayMountOutcome {
        lock.withLock { called = true }
        // 悬停直到测试放行，保证 mounting 状态可被观察
        while !lock.withLock({ shouldReturn }) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return .success(mountPoint: "/Volumes/slow", pid: 1)
    }

    func probe(devicePaths: [String]) async -> [GatewayProbeItem] { [] }
    func unmount(mountPoint: String) async -> GatewayMountOutcome { .failure("未实现") }
    func attachNTFS(dislockerFilePath: String, readOnly: Bool) async -> GatewayMountOutcome {
        .failure("未实现")
    }
    func activeMounts() async -> [GatewayMountStatus] { [] }
}
