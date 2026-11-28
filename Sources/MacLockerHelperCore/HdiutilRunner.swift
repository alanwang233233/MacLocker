import Foundation

// MARK: - 错误

/// hdiutil attach 失败原因（调用方据此向用户提示）。
public enum HdiutilAttachError: Error, Equatable {
    /// hdiutil 进程非零退出（卷未解密完成、无 NTFS 驱动等）。
    case attachFailed(exitCode: Int32)
}

// MARK: - hdiutil 进程执行抽象

/// hdiutil 进程执行抽象（测试替身注入点；生产实现同步执行 /usr/bin/hdiutil）。
public protocol HdiutilProcessExecuting {
    /// 返回 (退出码, 标准输出+标准错误合并文本)。
    func run(arguments: [String]) -> (code: Int32, out: String)
}

// MARK: - 输出解析

/// hdiutil attach 输出解析：每行制表符分隔多列，取首个含 /Volumes 的列
/// （挂载路径列在前，镜像路径列在后——镜像文件本身也可能位于 /Volumes 下，
/// 因此取首个命中列而不是末列）。行内列间可能混有空格，列内取 /Volumes/
/// 起点到列尾并去除首尾空白。
public enum HdiutilOutputParser {
    /// 解析输出，提取全部 /Volumes/... 挂载路径，按出现顺序排列。
    /// 无 /Volumes 行（-nomount 场景）→ 空数组。
    public static func volumePaths(fromOutput text: String) -> [String] {
        var paths: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            for column in columns {
                if let range = column.range(of: "/Volumes/") {
                    let path = String(column[range.lowerBound...])
                        .trimmingCharacters(in: .whitespaces)
                    if !path.isEmpty {
                        paths.append(path)
                    }
                    break   // 每行只取首个命中列
                }
            }
        }
        return paths
    }
}

// MARK: - 生产 hdiutil 执行器

/// 生产实现：同步运行 /usr/bin/hdiutil，捕获 stdout+stderr（非零退出时 stderr
/// 携带的错误说明对排查有价值，与 stdout 一起返回）。
public struct HdiutilProcessRunner: HdiutilProcessExecuting {
    public init() {}

    public func run(arguments: [String]) -> (code: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        let stderr = Pipe()
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            return (127, "")
        }
        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var output = String(data: outputData, encoding: .utf8) ?? ""
        if let errorText = String(data: errorData, encoding: .utf8),
            !errorText.isEmpty {
            let trimmed = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                output += (output.isEmpty ? "" : "\n") + trimmed
            }
        }
        return (process.terminationStatus, output)
    }
}

// MARK: - attach 执行器

/// 对 dislocker 解密产出的 dislocker-file（NTFS 原始镜像）执行
/// `hdiutil attach -imagekey diskimage-class=CRawDiskImage -nobrowse [-readonly] <file>`，
/// 由 root 特权助手调用（用户态对 root 属主 FUSE 目录不可读，故必须 root 执行）。
public final class HdiutilAttacher {
    private let executor: any HdiutilProcessExecuting

    public init(executor: any HdiutilProcessExecuting) {
        self.executor = executor
    }

    /// attach 镜像；返回挂载出的 /Volumes 路径（按出现顺序）。
    /// 退出码非零 → 抛 attachFailed(退出码)。
    public func attach(dislockerFilePath: String, readOnly: Bool) throws -> [String] {
        var arguments = [
            "attach",
            "-imagekey", "diskimage-class=CRawDiskImage",
            "-nobrowse",
        ]
        if readOnly {
            arguments.append("-readonly")
        }
        arguments.append(dislockerFilePath)
        let (code, output) = executor.run(arguments: arguments)
        guard code == 0 else {
            throw HdiutilAttachError.attachFailed(exitCode: code)
        }
        return HdiutilOutputParser.volumePaths(fromOutput: output)
    }
}
