import Foundation
import MacLockerCore
import MacLockerHelperCore

/// 解密流程状态机：接收目标设备与凭据输入，经特权网关发起挂载，
/// 以 stage 发布变迁结果。全部 IO 经注入的 PrivilegedGateway，自身无直接 IO。
@MainActor
public final class DecryptFlowModel: ObservableObject {
    public enum Stage: Equatable {
        case idle
        case mounting
        case succeeded(mountPoint: String, pid: Int32)
        case failed(String)
    }

    @Published public private(set) var stage: Stage = .idle
    @Published public var password: String = ""
    @Published public var recoveryKey: String = ""
    @Published public var useRecoveryKey: Bool = false
    @Published public var readOnly: Bool = true
    public private(set) var device: BitLockerDevice?
    /// 成功后回调（mountPoint, pid）——上层用于刷新列表/自动挂载 NTFS。
    public var onMounted: ((String, Int32) -> Void)?
    /// 失败后回调（errorMessage）——上层用于记录操作日志（QA 可查线索）。
    public var onMountFailure: ((String) -> Void)?
    private let gateway: any PrivilegedGateway

    public init(gateway: any PrivilegedGateway) {
        self.gateway = gateway
    }

    /// 设定目标设备并清空输入，stage 归 .idle。
    public func begin(device: BitLockerDevice) {
        self.device = device
        password = ""
        recoveryKey = ""
        useRecoveryKey = false
        readOnly = true
        stage = .idle
    }

    /// 提交前查询：有目标设备、当前模式凭据有效，且不在提交中。
    public func canSubmit() -> Bool {
        guard device != nil else { return false }
        switch stage {
        case .idle, .failed:
            break
        case .mounting, .succeeded:
            return false
        }
        return currentCredentials() != nil
    }

    /// 发起挂载：mounting → 网关 → succeeded/failed。网关错误文案已人读，直接透传。
    public func submit() async {
        guard let device, let credentials = currentCredentials() else { return }
        stage = .mounting
        let request = GatewayMountRequest(
            devicePath: device.partition.devicePath,
            credentials: credentials,
            readOnly: readOnly,
            labelHint: device.partition.volumeName,
            bsdName: device.partition.bsdName)
        let outcome = await gateway.mount(request: request)
        if outcome.ok, let mountPoint = outcome.mountPoint, let pid = outcome.pid {
            stage = .succeeded(mountPoint: mountPoint, pid: pid)
            onMounted?(mountPoint, pid)
        } else {
            let message = outcome.errorMessage ?? "挂载失败"
            stage = .failed(message)
            onMountFailure?(message)
        }
    }

    /// 状态归零（保留目标设备）。
    public func reset() {
        password = ""
        recoveryKey = ""
        useRecoveryKey = false
        readOnly = true
        stage = .idle
    }

    /// 按当前模式构造凭据；无效输入返回 nil。
    /// 恢复密钥宽松校验：剔除空格/连字符后非空且全为数字
    ///（BitLocker 恢复密钥为 8 组 6 位数字，此处不强制位数）。
    private func currentCredentials() -> BitLockerCredentials? {
        if useRecoveryKey {
            let normalized = recoveryKey
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "-", with: "")
            guard !normalized.isEmpty, normalized.allSatisfy(\.isNumber) else { return nil }
            return .recoveryKey(normalized)
        }
        guard !password.isEmpty else { return nil }
        return .userPassword(password)
    }
}
