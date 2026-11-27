import Foundation

/// Helper 运行配置：dislocker 路径、挂载点根目录、连接代码签名 requirement。
public struct HelperConfiguration {
    /// dislocker 可执行文件路径。
    public let dislockerPath: String
    /// 挂载点根目录，生产为 "/Volumes"。
    public let mountRoot: String
    /// SecCode 校验 requirement 字符串。
    public let connectionCodeRequirement: String
    /// dislocker 诊断日志路径（`-l` 旗标）；nil = 不写日志。生产为固定 helper 侧路径。
    public let dislockerLogFile: String?

    public init(
        dislockerPath: String, mountRoot: String, connectionCodeRequirement: String,
        dislockerLogFile: String? = nil
    ) {
        self.dislockerPath = dislockerPath
        self.mountRoot = mountRoot
        self.connectionCodeRequirement = connectionCodeRequirement
        self.dislockerLogFile = dislockerLogFile
    }

    /// 生产配置。
    /// - dislockerPath：环境变量 MACLOCKER_DISLOCKER_PATH 优先；缺省回退相对主程序
    ///   可执行文件逐级拼接的 `../../Resources/bin/dislocker`。存在性检查失败不抛错，
    ///   保持拼接路径返回（运行时启动失败会经 mount 通道上报）。
    /// - connectionCodeRequirement：默认固定 requirement；环境变量
    ///   MACLOCKER_CODE_REQUIREMENT 可覆盖（供本地调试）。
    /// - mountRoot 恒为 "/Volumes"（测试自建实例传临时目录）。
    public static func production() -> HelperConfiguration {
        let dislockerPath: String
        if let fromEnvironment = ProcessInfo.processInfo.environment["MACLOCKER_DISLOCKER_PATH"] {
            dislockerPath = fromEnvironment
        } else if let executableURL = Bundle.main.executableURL {
            // .../Contents/MacOS/helper → ../.. → .../Contents/Resources/bin/dislocker
            dislockerPath = executableURL
                .deletingLastPathComponent()
                .appendingPathComponent("../../Resources/bin/dislocker")
                .standardizedFileURL
                .path
        } else {
            dislockerPath = "Contents/Resources/bin/dislocker"
        }

        let requirement = ProcessInfo.processInfo.environment["MACLOCKER_CODE_REQUIREMENT"]
            ?? "identifier \"com.alanwang.MacLocker\" and certificate leaf[subject.CN] = \"MacLocker Dev\""

        return HelperConfiguration(
            dislockerPath: dislockerPath,
            mountRoot: "/Volumes",
            connectionCodeRequirement: requirement,
            dislockerLogFile: "/Library/Logs/MacLocker/dislocker.log")
    }
}
