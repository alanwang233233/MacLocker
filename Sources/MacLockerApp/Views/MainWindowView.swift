import SwiftUI
import MacLockerCore

// MARK: - 主窗口

/// 主窗口装配：依赖状态卡 + 扫描失败横幅 + 设备列表/空态 + NTFS 提示 + 密码面板。
/// 纯 dumb view：全部状态与动作来自 AppEnvironment / DeviceListModel。
struct MainWindowView: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            DependencyCardView(
                report: env.report,
                isRegisteringHelper: env.isRegisteringHelper,
                helperRegistrationMessage: env.helperRegistrationMessage,
                onRefresh: { env.refreshDependencies() },
                onRegisterHelper: { Task { await env.registerHelper() } })

            if case .failed(let message) = env.listModel.phase {
                ScanFailureBanner(message: message)
            }

            if env.listModel.devices.isEmpty {
                EmptyStateView()
            } else {
                List(env.listModel.devices) { device in
                    DeviceRowView(
                        device: device,
                        isBusy: {
                            if case .alreadyMounted(let point) = device.state {
                                return env.inFlightMountPoints.contains(point)
                            }
                            return false
                        }(),
                        onDecrypt: { env.pendingDevice = device },
                        onDisconnect: { Task { await env.unmount(device) } },
                        onOpenMountPoint: {
                            if case .alreadyMounted(let point) = device.state {
                                env.openMountPoint(point)
                            }
                        },
                        onMountNTFS: {
                            if case .alreadyMounted(let point) = device.state {
                                Task { await env.mountNTFS(at: point) }
                            }
                        })
                }
            }

            if let message = env.ntfsMountMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(message)
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 400)
        .sheet(item: $env.pendingDevice) { device in
            PasswordSheetView(device: device)
                .environmentObject(env)
        }
        .task { await env.refreshDevices() }
    }
}

// MARK: - 依赖状态卡

/// 三项依赖（macFUSE / 特权 helper / dislocker）状态与修复指引。
struct DependencyCardView: View {
    let report: DependencyReport?
    let isRegisteringHelper: Bool
    let helperRegistrationMessage: String?
    let onRefresh: () -> Void
    let onRegisterHelper: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("依赖状态")
                    .font(.headline)
                Spacer()
                Button {
                    onRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("重新检查依赖")
                .help("重新检查依赖")
            }

            DependencyItemView(
                title: "macFUSE", statusText: status(report?.macFUSEInstalled),
                hint: "运行 brew install --cask macfuse 安装后重新检查")

            DependencyItemView(
                title: "特权助手", statusText: status(report?.helperRegistered),
                hint: nil,
                                accessory: report?.helperRegistered == false ? AnyView(
                    HStack(spacing: 8) {
                        Button("启用特权助手（需管理员密码）") { onRegisterHelper() }
                            .disabled(isRegisteringHelper)
                            .accessibilityLabel("启用特权助手（需管理员密码）")
                        if isRegisteringHelper {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("正在启用特权助手")
                        }
                    }) : nil)

            DependencyItemView(
                title: "dislocker", statusText: status(report?.dislockerBundled),
                hint: "重新构建项目以打包 dislocker 二进制")

            if let message = helperRegistrationMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(message)
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    /// 状态三元组（图标 + 文案 + 语义色）：nil 表示尚未检查。
    private func status(_ ready: Bool?) -> (symbol: String, color: Color, text: String) {
        switch ready {
        case .some(true): return ("checkmark.circle.fill", .green, "已就绪")
        case .some(false): return ("xmark.octagon.fill", .red, "缺失")
        case nil: return ("clock", .yellow, "检查中")
        }
    }
}

/// 单行依赖条目：图标 + 名称 + 状态（文字/图标/颜色三重表达）+ 修复指引。
struct DependencyItemView: View {
    let title: String
    let statusText: (symbol: String, color: Color, text: String)
    let hint: String?
    var accessory: AnyView?

    init(
        title: String, statusText: (symbol: String, color: Color, text: String),
        hint: String?, accessory: AnyView? = nil
    ) {
        self.title = title
        self.statusText = statusText
        self.hint = hint
        self.accessory = accessory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: statusText.symbol)
                    .foregroundStyle(statusText.color)
                    .accessibilityHidden(true)
                Text(title)
                Text(statusText.text)
                    .foregroundStyle(statusText.color)
                Spacer(minLength: 8)
                accessory
            }
            if let hint, statusText.text == "缺失" {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 24)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)：\(statusText.text)")
    }
}

// MARK: - 扫描失败横幅

struct ScanFailureBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(message)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("扫描失败：\(message)")
    }
}

// MARK: - 空态

struct EmptyStateView: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("未检测到 BitLocker 分区")
                .font(.headline)
            Text("只有接入 BitLocker 磁盘或内置 BitLocker 分区时才会显示设备。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("未检测到 BitLocker 分区")
    }
}

// MARK: - 设备行

struct DeviceRowView: View {
    let device: BitLockerDevice
    /// 该设备的解密挂载点正在执行 unmount / 挂载 NTFS——禁用按钮并显示进度。
    var isBusy: Bool = false
    let onDecrypt: () -> Void
    let onDisconnect: () -> Void
    let onOpenMountPoint: () -> Void
    let onMountNTFS: () -> Void

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .decimal
        return formatter
    }()

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "internaldrive")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(displayName)
                    .font(.body.weight(.medium))
                HStack(spacing: 8) {
                    Text(device.partition.bsdName)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(Self.byteFormatter.string(fromByteCount: device.partition.sizeBytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 16)
            statusBadge
            actionButtons
        }
        .padding(.vertical, 4)
    }

    private var displayName: String {
        device.partition.volumeName.isEmpty
            ? "磁盘 \(device.partition.bsdName)"
            : device.partition.volumeName
    }

    /// 状态徽章：文字 + 图标 + 颜色三重表达，不依赖颜色单独传达。
    @ViewBuilder
    private var statusBadge: some View {
        switch device.state {
        case .notDecrypted:
            Label("未解密", systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.yellow)
                .accessibilityLabel("状态：未解密")
        case .alreadyMounted:
            Label("已挂载", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .accessibilityLabel("状态：已挂载")
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch device.state {
        case .notDecrypted:
            Button("解密…") { onDecrypt() }
                .accessibilityLabel("解密磁盘 \(device.partition.bsdName)")
        case .alreadyMounted:
            HStack(spacing: 8) {
                if isBusy {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("正在处理")
                        Text("正在处理…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button("断开") { onDisconnect() }
                    .accessibilityLabel("断开挂载")
                Button("打开目录") { onOpenMountPoint() }
                    .accessibilityLabel("在 Finder 打开挂载目录")
                Button("挂载 NTFS") { onMountNTFS() }
                    .accessibilityLabel("挂载 NTFS 卷")
            }
            .disabled(isBusy)
        }
    }
}
