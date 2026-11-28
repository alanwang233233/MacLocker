import Foundation

// MARK: - 错误

/// hdiutil attach 失败原因（调用方据此向用户提示）。
public enum HdiutilAttachError: Error, Equatable {
    /// hdiutil 进程非零退出（卷未解密完成、无 NTFS 驱动等）。
    case attachFailed(exitCode: Int32)
}

/// hdiutil detach 失败原因（引擎侧仅记日志，不阻断 FUSE 卸载）。
public enum HdiutilDetachError: Error, Equatable {
    /// hdiutil 子命令（info/detach）非零退出。
    case detachFailed(exitCode: Int32)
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
/// 定死可执行文件的通用命令执行器（mdutil/umount 等）。
/// 复用 HdiutilProcessExecuting 形状，便于引擎侧统一注入与测试打桩。
public struct FixedExecutableRunner: HdiutilProcessExecuting {
    private let executablePath: String

    public init(executablePath: String) {
        self.executablePath = executablePath
    }

    public func run(arguments: [String]) -> (code: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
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
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = (String(data: out, encoding: .utf8) ?? "")
            + (String(data: err, encoding: .utf8) ?? "")
        return (process.terminationStatus, text)
    }
}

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
/// `hdiutil attach -imagekey diskimage-class=CRawDiskImage [-readonly] <file>`，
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

    /// 从 `hdiutil info -plist` 找到 image-path == dislockerFilePath 的镜像
    /// 已挂载出的卷路径（按出现顺序；无匹配 → []，plist 损坏 → []）。
    /// info 非零退出 → 抛 detachFailed(退出码)。
    /// 供 attachNTFS 幂等短路使用：已挂出卷时不再重复 attach。
    public func attachedVolumePaths(forDislockerFile path: String) throws -> [String] {
        let (code, output) = executor.run(arguments: ["info", "-plist"])
        guard code == 0 else {
            throw HdiutilDetachError.detachFailed(exitCode: code)
        }
        return Self.mountPoints(fromInfoPlistOutput: output, matchingImagePath: path)
    }

    /// detach 由指定 dislocker-file 经 hdiutil attach 挂出的 NTFS 卷：
    /// `hdiutil info -plist` → 解析出 image-path 匹配镜像的全部 mount-point →
    /// 逐个 `hdiutil detach <path>`。返回被 detach 的挂载点（按出现顺序）。
    /// - 无匹配镜像 → 返回 []（幂等）。
    /// - info/detach 非零退出 → 抛 detachFailed(退出码)。
    /// - plist 损坏 → 返回 []（幂等不阻断）。
    public func detachVolumes(forDislockerFile path: String) throws -> [String] {
        let (code, output) = executor.run(arguments: ["info", "-plist"])
        guard code == 0 else {
            throw HdiutilDetachError.detachFailed(exitCode: code)
        }
        let mountPoints = Self.mountPoints(fromInfoPlistOutput: output, matchingImagePath: path)
        for mountPoint in mountPoints {
            let (detachCode, _) = executor.run(arguments: ["detach", mountPoint])
            guard detachCode == 0 else {
                throw HdiutilDetachError.detachFailed(exitCode: detachCode)
            }
        }
        return mountPoints
    }

    /// 解析 `hdiutil info -plist` 文本：顶层字典含 images 数组（每项含 image-path
    /// 与 system-entities[{mount-point}]）；数组顶层亦兼容。仅保留 image-path 匹配项
    /// 的全部 mount-point（按出现顺序）。解析失败 → 空数组。
    static func mountPoints(fromInfoPlistOutput text: String, matchingImagePath path: String) -> [String] {
        guard let data = text.data(using: .utf8) else { return [] }
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            return []
        }
        let imageEntries: [[String: Any]]
        if let dict = plist as? [String: Any] {
            imageEntries = dict["images"] as? [[String: Any]] ?? []
        } else if let array = plist as? [[String: Any]] {
            imageEntries = array
        } else {
            imageEntries = []
        }
        var points: [String] = []
        for image in imageEntries {
            guard let imagePath = image["image-path"] as? String,
                imagePath == path
            else { continue }
            let entities = image["system-entities"] as? [[String: Any]] ?? []
            for entity in entities {
                if let mountPoint = entity["mount-point"] as? String,
                    !mountPoint.isEmpty
                {
                    points.append(mountPoint)
                }
            }
        }
        return points
    }
}
