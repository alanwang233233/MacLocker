import Foundation

/// App 侧操作日志：把关键动作（扫描/挂载/卸载/helper 注册等）追加写入本地日志文件，
/// 供 QA 与用户排查挂载失败等问题（见 README「日志排查」）。
/// 任何写入失败一律静默，绝不影响业务主流程。
public final class OperationLog {
    /// 日志文件名（位于注入的目录下）。
    private static let fileName = "operations.log"

    private let directory: String
    private let lock = NSLock()
    private let formatter = ISO8601DateFormatter()

    /// - Parameter directory: 日志目录。生产为 `~/Library/Logs/MacLocker`
    ///   （展开后的绝对路径）；测试传临时目录。
    public init(directory: String) {
        self.directory = directory
    }

    /// 追加一行 `[<ISO8601>] <line>`；目录不存在则创建；任何失败静默。线程安全。
    public func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        guard ensureDirectory() else { return }
        let entry = "[\(formatter.string(from: Date()))] \(line)\n"
        let data = Data(entry.utf8)
        if let handle = try? FileHandle(forWritingTo: logFileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            _ = try? handle.write(contentsOf: data)
        } else {
            // 首次写入：文件尚不存在
            FileManager.default.createFile(atPath: logFileURL.path, contents: data)
        }
    }

    /// 日志目录 URL（不存在时先创建，保证 Finder 打开有效）。
    public func ensureDirectoryAndURL() -> URL {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectory()
        return URL(fileURLWithPath: directory, isDirectory: true)
    }

    /// 幂等创建目录（已存在亦返回 true）；失败返回 false，由调用方静默处理。
    @discardableResult
    private func ensureDirectory() -> Bool {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory) {
            return isDirectory.boolValue
        }
        return (try? FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true)) != nil
    }

    private var logFileURL: URL {
        URL(fileURLWithPath: directory).appendingPathComponent(Self.fileName)
    }
}
