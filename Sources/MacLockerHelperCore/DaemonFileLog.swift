import Foundation

/// 守护进程文件日志：写入 /Library/Logs/MacLocker/daemon.log。
/// 背景：部分系统上 launchd root 进程的 os_log 不进统一日志存储（本机实测），
/// 文件日志是唯一可靠的可观测通道。线程安全、静默失败、绝不影响业务。
public final class DaemonFileLog {
    public static let shared = DaemonFileLog(path: "/Library/Logs/MacLocker/daemon.log")

    private let path: String
    private let lock = NSLock()

    public init(path: String) {
        self.path = path
    }

    /// 追加一行 `[<ISO8601>] <line>`；目录不存在则创建；任何失败静默。
    public func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        let stamped = "[\(formatter.string(from: Date()))] \(line)\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            if let data = stamped.data(using: .utf8) {
                try? handle.write(contentsOf: data)
            }
            return
        }
        // 文件不存在：首写用 String.write 落盘
        let existing = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        try? (existing + stamped).write(toFile: path, atomically: true, encoding: .utf8)
    }
}
