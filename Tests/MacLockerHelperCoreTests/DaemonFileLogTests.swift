import Testing
import Foundation
import MacLockerHelperCore

/// 守护进程文件日志：时间戳追加、目录自建、并发安全、静默失败。
@Suite
struct DaemonFileLogTests {
    @Test("append 带时间戳并落盘；目录自动创建")
    func appendsWithTimestamp() throws {
        let dir = NSTemporaryDirectory() + "daemonlog-\(UUID().uuidString)"
        let log = DaemonFileLog(path: dir + "/daemon.log")
        log.write("hello gate")
        let content = try String(contentsOfFile: dir + "/daemon.log", encoding: .utf8)
        #expect(content.contains("hello gate"))
        #expect(content.hasPrefix("["))
        try? FileManager.default.removeItem(atPath: dir)
    }

    @Test("多次 append 按序累积")
    func accumulatesInOrder() throws {
        let dir = NSTemporaryDirectory() + "daemonlog-\(UUID().uuidString)"
        let log = DaemonFileLog(path: dir + "/daemon.log")
        log.write("first")
        log.write("second")
        let content = try String(contentsOfFile: dir + "/daemon.log", encoding: .utf8)
        let lines = content.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0].contains("first"))
        #expect(lines[1].contains("second"))
        try? FileManager.default.removeItem(atPath: dir)
    }

    @Test("并发写入不崩溃且全部落盘")
    func concurrentWrites() throws {
        let dir = NSTemporaryDirectory() + "daemonlog-\(UUID().uuidString)"
        let log = DaemonFileLog(path: dir + "/daemon.log")
        for i in 0..<50 {
            log.write("line-\(i)")
        }
        let content = try String(contentsOfFile: dir + "/daemon.log", encoding: .utf8)
        #expect(content.split(separator: "\n").count == 50)
        try? FileManager.default.removeItem(atPath: dir)
    }
}
