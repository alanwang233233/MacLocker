import Foundation

// MARK: - 经典 launchd 安装支撑

/// 经典 launchd daemon 安装/卸载支撑：app 经管理员授权把 plist 物理安装到
/// /Library/LaunchDaemons 并 `launchctl bootstrap system` 加载。
/// SMAppService/BTM 的 Submitted job 不投递 NSXPCListener 连接；经典安装的
/// 守护进程才被 `NSXPCListener(machServiceName:)` 承诺支持。
public enum ClassicDaemonSupport {
    /// launchd daemon 的 Label（与 mach service 名一致）。
    public static let daemonLabel = "com.alanwang.MacLocker.helper"
    /// plist 物理安装路径（经典 launchd 要求，非 SMAppService 托管）。
    public static let launchdPlistPath =
        "/Library/LaunchDaemons/com.alanwang.MacLocker.helper.plist"

    /// XML 值转义（& 优先，避免二次转义）。
    private static func xmlEscaped(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// 渲染经典 LaunchDaemon plist（XML）：
    /// - Label + MachServices（mach service 名 → true）：`NSXPCListener(machServiceName:)` 端点；
    /// - ProgramArguments 用绝对路径数组（经典 launchd 不认 SMAppService 的 BundleProgram 键）；
    /// - RunAtLoad/KeepAlive：开机即启、退出即拉起。
    public static func renderPlist(helperExecutablePath: String) -> String {
        let escapedPath = xmlEscaped(helperExecutablePath)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key>
          <string>\(daemonLabel)</string>
          <key>ProgramArguments</key>
          <array>
            <string>\(escapedPath)</string>
          </array>
          <key>MachServices</key>
          <dict>
            <key>\(daemonLabel)</key>
            <true/>
          </dict>
          <key>RunAtLoad</key>
          <true/>
          <key>KeepAlive</key>
          <true/>
        </dict>
        </plist>
        """
    }

    /// 生成安装脚本（经 osascript `with administrator privileges` 执行的 shell）：
    /// 从暂存文件 cp 入 LaunchDaemons → chown root:wheel → chmod 644 →
    /// bootout 清残留（忽略失败）→ bootstrap 装载 → `; true` 收尾。
    /// 背景：base64 -D 在新版 macOS（GNU base64）不存在，曾致 0 字节 plist；
    /// 改为直接拷贝 app 预写的暂存文件，无解码步骤。
    public static func installScript(stagingPath: String) -> String {
        let dest = PromptedGateway.shellQuoted(launchdPlistPath)
        let src = PromptedGateway.shellQuoted(stagingPath)
        return "cp \(src) \(dest) && "
            + "chown root:wheel \(dest) && "
            + "chmod 644 \(dest) && "
            + "launchctl bootout system/\(daemonLabel) 2>/dev/null; "
            + "launchctl bootstrap system \(dest); true"
    }

    /// 安装脚本的 osascript 形态：经典安装脚本是 shell 文本，
    /// 经 osascript 执行必须包裹为 `do shell script "…" with administrator privileges`。
    public static func installAppleScript(stagingPath: String) -> String {
        PromptedGateway.appleScriptQuoted(installScript(stagingPath: stagingPath))
    }

    /// 生成卸载脚本：bootout（忽略失败）→ rm plist。
    public static func uninstallScript() -> String {
        "launchctl bootout system/\(daemonLabel) 2>/dev/null; "
            + "rm -f \(launchdPlistPath); true"
    }

    /// 安装前 plist 暂存路径（用户可写；经 osascript 脚本以 root 拷入 LaunchDaemons）。
    public static func stagingPath() -> String {
        (NSTemporaryDirectory() as NSString)
            .appendingPathComponent((launchdPlistPath as NSString).lastPathComponent)
    }
}

// MARK: - 经典安装注册检查

/// 经典安装注册检查：plist 文件存在即视为已注册
/// （plist 在 /Library/LaunchDaemons，普通用户可读，无需 root）。
public struct ClassicLaunchdChecker: HelperRegistrationChecking {
    private let plistPath: String

    /// - Parameter plistPath: 注入点；缺省为生产固定路径。
    public init(plistPath: String = ClassicDaemonSupport.launchdPlistPath) {
        self.plistPath = plistPath
    }

    public func isRegistered() -> Bool {
        FileManager.default.fileExists(atPath: plistPath)
    }
}
