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

    /// 从安装脚本中提取 `echo '<base64>' | base64 -D` 段的 base64 载荷。
    private static func extractBase64(from script: String) throws -> String {
        let pattern = #/echo '([A-Za-z0-9+/=]+)' \| base64 -D/#
        let match = try #require(try pattern.firstMatch(in: script))
        return String(match.1)
    }

    @Test("installScript：base64 内嵌可解码回原 XML（含换行与特殊字符）")
    func installScriptEmbedsDecodableBase64() throws {
        let plistXML = ClassicDaemonSupport.renderPlist(
            helperExecutablePath: "/Applications/A & B.app/Helper")
        let script = ClassicDaemonSupport.installScript(plistXML: plistXML)

        let base64 = try Self.extractBase64(from: script)
        let decoded = try #require(Data(base64Encoded: base64))
        let decodedXML = try #require(String(data: decoded, encoding: .utf8))
        #expect(decodedXML == plistXML)
    }

    @Test("installScript：chown/chmod/bootout/bootstrap 按序齐全，目标为 LaunchDaemons 固定路径")
    func installScriptContainsOwnershipAndLaunchctlSteps() throws {
        let plistXML = ClassicDaemonSupport.renderPlist(
            helperExecutablePath: "/Applications/MacLocker.app/Helper")
        let script = ClassicDaemonSupport.installScript(plistXML: plistXML)

        let plistPath = ClassicDaemonSupport.launchdPlistPath
        // 写文件与权限（&& 串联，任一步失败即中止）
        #expect(script.contains("base64 -D > \(plistPath) && chown root:wheel \(plistPath)"))
        #expect(script.contains("&& chmod 644 \(plistPath)"))
        // bootout 先清残留（忽略失败），bootstrap 再装载
        #expect(
            script.contains(
                "launchctl bootout system/\(ClassicDaemonSupport.daemonLabel) 2>/dev/null"))
        #expect(script.contains("launchctl bootstrap system \(plistPath)"))
        // bootstrap 失败不让 osascript 报错收尾（由调用方按退出码判定）
        #expect(script.hasSuffix("; true"))
        // 顺序约束：写文件 → chown → chmod → bootout → bootstrap
        let writeIndex = try #require(script.range(of: "base64 -D >")?.lowerBound)
        let chownIndex = try #require(script.range(of: "chown root:wheel")?.lowerBound)
        let chmodIndex = try #require(script.range(of: "chmod 644")?.lowerBound)
        let bootoutIndex = try #require(script.range(of: "launchctl bootout")?.lowerBound)
        let bootstrapIndex = try #require(script.range(of: "launchctl bootstrap")?.lowerBound)
        #expect(writeIndex < chownIndex)
        #expect(chownIndex < chmodIndex)
        #expect(chmodIndex < bootoutIndex)
        #expect(bootoutIndex < bootstrapIndex)
    }

    @Test("installScript：base64 载荷为单行（无换行，shell 引用安全）")
    func installScriptBase64IsSingleLine() throws {
        let plistXML = ClassicDaemonSupport.renderPlist(
            helperExecutablePath: "/Applications/MacLocker.app/Helper")
        let script = ClassicDaemonSupport.installScript(plistXML: plistXML)
        let base64 = try Self.extractBase64(from: script)
        #expect(!base64.contains("\n"))
        #expect(!base64.contains("'"))
    }

    // MARK: - uninstallScript

    @Test("uninstallScript：bootout 与 rm plist 齐全且 bootout 在前")
    func uninstallScriptContainsBootoutAndRemove() {
        let script = ClassicDaemonSupport.uninstallScript()

        #expect(
            script.contains(
                "launchctl bootout system/\(ClassicDaemonSupport.daemonLabel)"))
        #expect(script.contains("rm -f \(ClassicDaemonSupport.launchdPlistPath)"))
        let bootoutIndex = script.range(of: "launchctl bootout")!.lowerBound
        let rmIndex = script.range(of: "rm -f")!.lowerBound
        #expect(bootoutIndex < rmIndex)
        #expect(script.hasSuffix("; true"))
    }

    // MARK: - stagingPath

    @Test("stagingPath：位于临时目录且以 helper plist 名结尾")
    func stagingPathIsInTemporaryDirectory() {
        let path = ClassicDaemonSupport.stagingPath()
        #expect(path.hasPrefix(NSTemporaryDirectory()))
        #expect(path.hasSuffix("com.alanwang.MacLocker.helper.plist"))
    }

    // MARK: - ClassicLaunchdChecker

    @Test("ClassicLaunchdChecker：注入的 plist 路径存在 → 已注册；不存在 → 未注册")
    func checkerReflectsPlistExistence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let plistURL = directory.appendingPathComponent("fake-daemon.plist")
        let checker = ClassicLaunchdChecker(plistPath: plistURL.path)

        #expect(!checker.isRegistered())
        try Data("<plist/>".utf8).write(to: plistURL)
        #expect(checker.isRegistered())
    }

    @Test("ClassicLaunchdChecker：默认构造指向 /Library/LaunchDaemons 固定 plist")
    func defaultCheckerTargetsLaunchDaemons() {
        let checker = ClassicLaunchdChecker()
        #expect(!checker.isRegistered() || FileManager.default.fileExists(
            atPath: ClassicDaemonSupport.launchdPlistPath))
    }
}


@Test("installAppleScript：包裹为 do shell script 且内嵌原始 plist 的 base64")
func installAppleScriptWrapsShell() {
    let xml = ClassicDaemonSupport.renderPlist(
        helperExecutablePath: "/Applications/MacLocker.app/Contents/Library/LaunchServices/MacLockerHelper")
    let appleScript = ClassicDaemonSupport.installAppleScript(plistXML: xml)

    #expect(appleScript.hasPrefix("do shell script \""))
    #expect(appleScript.hasSuffix("\" with administrator privileges"))
    // installScript 内嵌 plist 的 base64（base64 字符集不含 \ 与 "，不会被转义破坏）
    let base64 = Data(xml.utf8).base64EncodedString()
    #expect(appleScript.contains(base64))
}

