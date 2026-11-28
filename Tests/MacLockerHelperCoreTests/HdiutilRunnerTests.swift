import Foundation
import Testing
@testable import MacLockerHelperCore

// MARK: - hdiutil attach 输出解析（语义自 MacLockerApp 旧 HdiutilOutputParser 迁移）

@Suite("HdiutilOutputParser")
struct HdiutilOutputParserTests {

    /// 真实 hdiutil attach（CRawDiskImage）输出形态：每行制表符分隔多列，
    /// 含 /Volumes 的列即挂载路径；注意路径含非 ASCII 字符。
    private static let realOutput = """
        /dev/disk10         	                               	+
        /dev/disk10s1       	<UUID>                           	/Users/.../dislocker-file 1
        /Volumes/加密盘     	<UUID>                           	/Users/.../dislocker-file 1
        """

    @Test("真实输出形态提取 /Volumes/加密盘（非 ASCII 路径）")
    func extractsVolumePathFromRealOutput() {
        #expect(HdiutilOutputParser.volumePaths(fromOutput: Self.realOutput)
            == ["/Volumes/加密盘"])
    }

    @Test("无 /Volumes 行（-nomount 场景）→ 空数组")
    func noVolumeLinesYieldsEmpty() {
        let text = """
            /dev/disk10         	                               	+
            /dev/disk10s1       	<UUID>                           	/Users/.../dislocker-file 1
            """
        #expect(HdiutilOutputParser.volumePaths(fromOutput: text) == [])
    }

    @Test("多卷多行全部提取且保序")
    func multipleVolumesAllExtracted() {
        let text = """
            /dev/disk10         	                               	+
            /dev/disk10s1       	<UUID>                           	/Users/.../dislocker-file 1
            /Volumes/加密盘     	<UUID>                           	/Users/.../dislocker-file 1
            /dev/disk11         	                               	+
            /Volumes/Data One   	<UUID>                           	/Users/.../other-file 1
            """
        #expect(HdiutilOutputParser.volumePaths(fromOutput: text)
            == ["/Volumes/加密盘", "/Volumes/Data One"])
    }

    @Test("空字符串 → 空数组")
    func emptyStringYieldsEmpty() {
        #expect(HdiutilOutputParser.volumePaths(fromOutput: "") == [])
    }

    @Test("制表符/空格混合分隔稳健")
    func mixedSeparatorsRobust() {
        // 列间空格 + 制表符混排；路径列含空格；行尾无制表符
        let text = "/Volumes/My Disk   \t<UUID>\t/Users/x/dislocker-file 1"
        #expect(HdiutilOutputParser.volumePaths(fromOutput: text) == ["/Volumes/My Disk"])
    }

    @Test("无制表符的裸 /Volumes 行也能提取")
    func bareVolumeLineExtracted() {
        #expect(HdiutilOutputParser.volumePaths(fromOutput: "/Volumes/Bare\n")
            == ["/Volumes/Bare"])
    }
}

// MARK: - HdiutilAttacher

/// 记录参数并回预置 (退出码, 输出) 的 hdiutil 进程替身。
final class FakeHdiutilExecutor: HdiutilProcessExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private let result: (code: Int32, out: String)
    private var _calls: [[String]] = []

    var calls: [[String]] {
        lock.withLock { _calls }
    }

    init(result: (code: Int32, out: String)) {
        self.result = result
    }

    func run(arguments: [String]) -> (code: Int32, out: String) {
        lock.withLock { _calls.append(arguments) }
        return result
    }
}

@Suite("HdiutilAttacher")
struct HdiutilAttacherTests {

    @Test("attach：readonly=false 参数序列精确匹配")
    func attachArgumentsWritable() throws {
        let executor = FakeHdiutilExecutor(
            result: (0, "/dev/disk10\t\t+\n/Volumes/加密盘\tUUID\tfile 1\n"))
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attach(dislockerFilePath: "/tmp/dislocker-file", readOnly: false)

        #expect(executor.calls.count == 1)
        #expect(executor.calls[0] == [
            "attach",
            "-imagekey", "diskimage-class=CRawDiskImage",
            "-nobrowse",
            "/tmp/dislocker-file",
        ])
        #expect(paths == ["/Volumes/加密盘"])
    }

    @Test("attach：readonly=true 参数序列含 -readonly")
    func attachArgumentsReadOnly() throws {
        let executor = FakeHdiutilExecutor(result: (0, "/Volumes/RO\tUUID\tfile 1\n"))
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attach(dislockerFilePath: "/tmp/dislocker-file", readOnly: true)

        #expect(executor.calls[0] == [
            "attach",
            "-imagekey", "diskimage-class=CRawDiskImage",
            "-nobrowse",
            "-readonly",
            "/tmp/dislocker-file",
        ])
        #expect(paths == ["/Volumes/RO"])
    }

    @Test("attach：executor 非零退出 → attachFailed(退出码)")
    func attachNonZeroExitThrowsAttachFailed() {
        let executor = FakeHdiutilExecutor(result: (91, ""))
        let attacher = HdiutilAttacher(executor: executor)

        #expect {
            try attacher.attach(dislockerFilePath: "/tmp/dislocker-file", readOnly: true)
        } throws: { error in
            (error as? HdiutilAttachError) == HdiutilAttachError.attachFailed(exitCode: 91)
        }
    }

    @Test("attach：多卷输出全部透传")
    func attachPassesThroughAllVolumePaths() throws {
        let executor = FakeHdiutilExecutor(
            result: (0, "/Volumes/加密盘\tUUID\tfile 1\n/Volumes/Data One\tUUID\tfile 2\n"))
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attach(dislockerFilePath: "/tmp/dislocker-file", readOnly: false)

        #expect(paths == ["/Volumes/加密盘", "/Volumes/Data One"])
    }
}
