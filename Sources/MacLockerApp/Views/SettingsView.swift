import SwiftUI
import MacLockerHelperCore

// MARK: - 设置

/// 设置面板（Settings scene）：三个设置开关 + 当前特权模式/版本展示。
/// dumb view：开关直接读写 @AppStorage（UserDefaults），启停动作转发 env。
struct SettingsView: View {
    @EnvironmentObject private var env: AppEnvironment
    @AppStorage(SettingsKeys.autoMountNTFS) private var autoMountNTFS = false
    @AppStorage(SettingsKeys.notifyOnNewDisk) private var notifyOnNewDisk = true
    @AppStorage(SettingsKeys.readOnlyDefault) private var readOnlyDefault = true

    var body: some View {
        Form {
            Section {
                Toggle("解密后自动尝试挂载 NTFS", isOn: $autoMountNTFS)
                    .accessibilityLabel("解密后自动尝试挂载 NTFS")
                Text("由系统已安装的 NTFS 驱动完成读写；MacLocker 本身不负责 NTFS。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(
                    "新 BitLocker 磁盘接入时提醒",
                    isOn: Binding(
                        get: { notifyOnNewDisk },
                        set: { enabled in
                            notifyOnNewDisk = enabled
                            env.setNotificationsEnabled(enabled)
                        }))
                    .accessibilityLabel("新 BitLocker 磁盘接入时提醒")
                Text("开启后接入新 BitLocker 磁盘会收到系统通知，点击可打开解密面板。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("默认只读挂载", isOn: $readOnlyDefault)
                    .accessibilityLabel("默认只读挂载")
                Text("关闭后 dislocker 允许写入，数据损坏风险自担。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("当前特权模式", value: env.gateway.modeDescription)
                LabeledContent("版本", value: HelperCoreInfo.version)
            }

            Section {
                Button {
                    env.openLogFolder()
                } label: {
                    Label("打开日志文件夹", systemImage: "wrench.and.screwdriver")
                }
                .accessibilityLabel("打开日志文件夹")
                Text("特权助手路径的 dislocker 日志位于 /Library/Logs/MacLocker/dislocker.log。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
