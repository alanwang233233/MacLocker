import Foundation
import Testing
@testable import MacLockerApp

// MARK: - 替身

/// 记录 attach 调用参数并回预置结果的 hdiutil 替身。
final class FakeHdiutilRunner: HdiutilRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _result: Result<[String], HdiutilAttachError>
    private var _calls: [String] = []

    var calls: [String] {
        lock.withLock { _calls }
    }

    init(result: Result<[String], HdiutilAttachError>) {
        _result = result
    }

    func attach(rawDiskImagePath: String) -> Result<[String], HdiutilAttachError> {
        lock.withLock { _calls.append(rawDiskImagePath) }
        return _result
    }
}

// MARK: - hdiutil attach 输出解析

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

// MARK: - NTFSConvenienceMounter

@Suite("NTFSConvenienceMounter")
struct NTFSConvenienceMounterTests {

    @Test("mountNTFS：dislocker-file 不存在 → imageNotFound（先检查，不触发 attach）")
    func missingFileThrowsImageNotFound() {
        let runner = FakeHdiutilRunner(result: .success(["/Volumes/x"]))
        let mounter = NTFSConvenienceMounter(hdiutil: runner)
        let missing = "/tmp/maclocker-tests-\(UUID().uuidString)/dislocker-file"

        #expect(throws: HdiutilAttachError.imageNotFound) {
            try mounter.mountNTFS(dislockerFilePath: missing)
        }
        #expect(runner.calls.isEmpty)
    }

    @Test("mountNTFS：runner 非零退出 → hdiutilFailed 透传")
    func runnerFailurePropagates() throws {
        let runner = FakeHdiutilRunner(result: .failure(.hdiutilFailed(exitCode: 91)))
        let mounter = NTFSConvenienceMounter(hdiutil: runner)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("dislocker-file-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: Data())

        #expect {
            try mounter.mountNTFS(dislockerFilePath: file.path)
        } throws: { error in
            (error as? HdiutilAttachError) == HdiutilAttachError.hdiutilFailed(exitCode: 91)
        }
        #expect(runner.calls == [file.path])

        try? FileManager.default.removeItem(at: file)
    }

    @Test("mountNTFS：runner 成功 → 卷路径透传")
    func runnerSuccessPropagates() throws {
        let runner = FakeHdiutilRunner(result: .success(["/Volumes/加密盘"]))
        let mounter = NTFSConvenienceMounter(hdiutil: runner)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("dislocker-file-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: Data())

        let paths = try mounter.mountNTFS(dislockerFilePath: file.path)
        #expect(paths == ["/Volumes/加密盘"])
        #expect(runner.calls == [file.path])

        try? FileManager.default.removeItem(at: file)
    }
}
