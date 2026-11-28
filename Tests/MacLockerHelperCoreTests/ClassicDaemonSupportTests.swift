import Foundation
import Testing
@testable import MacLockerHelperCore

/// ClassicDaemonSupport：经典 launchd 安装支撑（plist 渲染、安装/卸载脚本、暂存路径、注册检查）。
@Suite
struct ClassicDaemonSupportTests {

    // MARK: - 常量

    @Test("daemonLabel 与 launchdPlistPath 固定值")
    func constantsAreFixed() {
        #expect(ClassicDaemonSupport.daemonLabel == "com.alanwang.MacLocker.helper")
        #expect(
            ClassicDaemonSupport.launchdPlistPath
                == "/Library/LaunchDaemons/com.alanwang.MacLocker.helper.plist")
    }

    // MARK: - renderPlist

    @Test("renderPlist 含 Label/ProgramArguments 绝对路径/MachServices/RunAtLoad/KeepAlive")
    func renderPlistContainsRequiredKeys() {
        let xml = ClassicDaemonSupport.renderPlist(
            helperExecutablePath: "/Applications/MacLocker.app/Contents/Library/LaunchServices/MacLockerHelper")

        #expect(xml.contains("<key>Label</key>"))
        #expect(xml.contains("<string>com.alanwang.MacLocker.helper</string>"))
        // ProgramArguments：数组 + 绝对路径元素（经典 launchd 不认 BundleProgram）。
        #expect(xml.contains("<key>ProgramArguments</key>"))
        #expect(xml.contains("<array>"))
        #expect(
            xml.contains(
                "<string>/Applications/MacLocker.app/Contents/Library/LaunchServices/MacLockerHelper</string>"))
        // MachServices：mach service 名 → true。
        #expect(xml.contains("<key>MachServices</key>"))
        #expect(xml.contains("<key>com.alanwang.MacLocker.helper</key>"))
        #expect(xml.contains("<true/>"))
        #expect(xml.contains("<key>RunAtLoad</key>"))
        #expect(xml.contains("<key>KeepAlive</key>"))
        #expect(!xml.contains("BundleProgram"))
    }

    @Test("renderPlist：含 & 的路径被 XML 转义，无裸 & 残留")
    func renderPlistEscapesXMLSpecials() {
        let rawPath = "/Applications/A & B.app/MacLocker<1>\"helper\""
        let xml = ClassicDaemonSupport.renderPlist(helperExecutablePath: rawPath)

        let escaped = "/Applications/A &amp; B.app/MacLocker&lt;1&gt;&quot;helper&quot;"
        #expect(xml.contains(escaped))
        // 转义后 ProgramArguments 值中不应再有未转义的 & < > "
        #expect(!xml.contains("A & B"))
        #expect(!xml.contains("MacLocker<1>"))
    }

    @Test("renderPlist：XML 语法合法（XMLDocument 可解析）")
    func renderPlistIsParseableXML() throws {
        let xml = ClassicDaemonSupport.renderPlist(
            helperExecutablePath: "/Applications/MacLocker.app/Contents/Library/LaunchServices/MacLockerHelper")
        let document = try XMLDocument(xmlString: xml)
        let root = try #require(document.rootElement())
        #expect(root.name == "plist")
        let dict = try #require(root.children?.first(where: { $0.name == "dict" }))
        let keys = dict.children?.compactMap { $0.name == "key" ? $0.stringValue : nil } ?? []
        #expect(keys.contains("Label"))
        #expect(keys.contains("ProgramArguments"))
        #expect(keys.contains("MachServices"))
        #expect(keys.contains("RunAtLoad"))
        #expect(keys.contains("KeepAlive"))
    }

    // MARK: - installScript


    @Test("installScript：cp 暂存 → chown → chmod → bootout → bootstrap，路径单引号包裹")
    func installScriptBuildsCopyChain() {
        let script = ClassicDaemonSupport.installScript(stagingPath: "/tmp/staging.plist")
        #expect(script.contains("cp '/tmp/staging.plist' '/Library/LaunchDaemons/com.alanwang.MacLocker.helper.plist'"))
        #expect(script.contains("chown root:wheel '/Library/LaunchDaemons/com.alanwang.MacLocker.helper.plist'"))
        #expect(script.contains("chmod 644 '/Library/LaunchDaemons/com.alanwang.MacLocker.helper.plist'"))
        #expect(script.contains("launchctl bootout system/com.alanwang.MacLocker.helper 2>/dev/null"))
        #expect(script.contains("launchctl bootstrap system '/Library/LaunchDaemons/com.alanwang.MacLocker.helper.plist'"))
        #expect(script.hasSuffix("; true"))
        #expect(!script.contains("base64"))
    }


@Test("installAppleScript：包裹为 do shell script 且包含 cp 暂存路径")
    func installAppleScriptWrapsShell() {
        let appleScript = ClassicDaemonSupport.installAppleScript(stagingPath: "/tmp/staging.plist")
        #expect(appleScript.hasPrefix("do shell script \""))
        #expect(appleScript.hasSuffix("\" with administrator privileges"))
        #expect(appleScript.contains("cp '/tmp/staging.plist'"))
        #expect(!appleScript.contains("base64"))
    }
}
