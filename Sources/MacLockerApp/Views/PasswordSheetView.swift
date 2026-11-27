import SwiftUI
import MacLockerCore
import MacLockerHelperCore

// MARK: - 密码面板

/// BitLocker 解密密码面板：绑定内部 DecryptFlowModel（begin(device:) 后驱动）。
/// dumb view：凭据校验/提交/结果全部来自 DecryptFlowModel。
struct PasswordSheetView: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    let device: BitLockerDevice
    @StateObject private var flow: DecryptFlowModel

    init(device: BitLockerDevice) {
        self.device = device
        _flow = StateObject(wrappedValue: {
            let model = DecryptFlowModel(gateway: AppEnvironment.shared.gateway)
            model.onMountFailure = { [operationLog = AppEnvironment.shared.operationLog] message in
                operationLog.append("mount fail: \(message)")
            }
            return model
        }())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("解密 \(displayName)")
                .font(.headline)
                .accessibilityLabel("解密 \(displayName)")

            if case .succeeded(let mountPoint, _) = flow.stage {
                successCard(mountPoint)
            } else {
                credentialForm

                if case .mounting = flow.stage {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("正在解密挂载")
                        Text("正在解密挂载…")
                            .foregroundStyle(.secondary)
                    }
                }

                if case .failed(let message) = flow.stage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityLabel("解密失败：\(message)")
                }
            }
        }
        .padding(16)
        .frame(minWidth: 420)
        .onAppear {
            flow.begin(device: device)
            flow.readOnly = UserDefaults.standard.bool(forKey: SettingsKeys.readOnlyDefault)
            flow.onMounted = { mountPoint, pid in
                env.handleMountSucceeded(mountPoint: mountPoint, pid: pid)
            }
        }
    }

    private var displayName: String {
        device.partition.volumeName.isEmpty
            ? "磁盘 \(device.partition.bsdName)"
            : device.partition.volumeName
    }

    // MARK: 凭据输入

    @ViewBuilder
    private var credentialForm: some View {
        Toggle("使用恢复密钥", isOn: $flow.useRecoveryKey)
            .accessibilityLabel("使用恢复密钥")

        if flow.useRecoveryKey {
            TextField("恢复密钥（纯数字，可含连字符）", text: $flow.recoveryKey)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("恢复密钥")
        } else {
            SecureField("BitLocker 密码", text: $flow.password)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("BitLocker 密码")
        }

        Toggle("只读挂载", isOn: $flow.readOnly)
            .accessibilityLabel("只读挂载")

        HStack {
            Spacer(minLength: 16)
            Button("取消") { dismiss() }
                .accessibilityLabel("取消解密")
            Button("解密并挂载") {
                Task { await flow.submit() }
            }
            .disabled(!flow.canSubmit())
            .keyboardShortcut(.defaultAction)
            .accessibilityLabel("解密并挂载")
        }
    }

    // MARK: 成功卡

    private func successCard(_ mountPoint: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("已解密挂载")
                    .font(.headline)
            }
            Text(mountPoint)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            HStack {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(mountPoint, forType: .string)
                } label: {
                    Label("复制路径", systemImage: "doc.on.doc")
                }
                .accessibilityLabel("复制挂载点路径")
                Spacer(minLength: 16)
                Button("关闭") { dismiss() }
                    .accessibilityLabel("关闭密码面板")
            }
        }
    }
}
