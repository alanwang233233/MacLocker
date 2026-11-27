import Foundation
import Testing
@testable import MacLockerApp

@Suite("OperationLogTests")
struct OperationLogTests {
    private func makeTempDirectoryPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("maclocker-oplog-\(UUID().uuidString)", isDirectory: true)
            .path
    }

    private func logFileURL(in directory: String) -> URL {
        URL(fileURLWithPath: directory).appendingPathComponent("operations.log")
    }

    @Test("append：文件包含 [<ISO8601>] 时间戳与内容")
    func appendWritesTimestampedLine() throws {
        let dir = makeTempDirectoryPath()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let log = OperationLog(directory: dir)

        log.append("mount ok /Volumes/x")

        let content = try String(contentsOf: logFileURL(in: dir), encoding: .utf8)
        let line = content.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(line.hasSuffix("mount ok /Volumes/x"))
        #expect(line.range(of: #"^\[\d{4}-\d{2}-\d{2}T"#, options: .regularExpression) != nil)
    }

    @Test("append：多次追加按序累积")
    func appendAccumulatesLines() throws {
        let dir = makeTempDirectoryPath()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let log = OperationLog(directory: dir)

        log.append("first")
        log.append("second")

        let content = try String(contentsOf: logFileURL(in: dir), encoding: .utf8)
        let lines = content.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix("first"))
        #expect(lines[1].hasSuffix("second"))
    }

    @Test("append：多线程 100 条全部落盘")
    func concurrentAppendWritesAllLines() throws {
        let dir = makeTempDirectoryPath()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let log = OperationLog(directory: dir)

        DispatchQueue.concurrentPerform(iterations: 100) { i in
            log.append("line-\(i)")
        }

        let content = try String(contentsOf: logFileURL(in: dir), encoding: .utf8)
        for i in 0..<100 {
            #expect(content.contains("line-\(i)"))
        }
        #expect(content.split(separator: "\n").count == 100)
    }

    @Test("append：目录不存在时自动创建")
    func appendCreatesMissingDirectory() throws {
        let dir = makeTempDirectoryPath()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(FileManager.default.fileExists(atPath: dir) == false)

        let log = OperationLog(directory: dir)
        log.append("bootstrapped")

        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(try String(contentsOf: logFileURL(in: dir), encoding: .utf8)
            .contains("bootstrapped"))
    }

    @Test("append：目标不可写（目录路径被文件占用）时静默失败，不崩溃")
    func appendFailsSilentlyWhenDirectoryIsFile() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("maclocker-oplog-file-\(UUID().uuidString)").path
        try Data().write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }

        let log = OperationLog(directory: path)
        log.append("should not crash") // 静默：不抛错、不崩溃
    }

    @Test("ensureDirectoryAndURL：目录被创建且两次调用幂等")
    func ensureDirectoryAndURLIsIdempotent() {
        let dir = makeTempDirectoryPath()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let log = OperationLog(directory: dir)

        let first = log.ensureDirectoryAndURL()
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: first.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)

        let second = log.ensureDirectoryAndURL()
        #expect(first.path == second.path)
    }
}
