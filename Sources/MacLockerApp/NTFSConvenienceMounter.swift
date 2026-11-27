import Foundation

// MARK: - 错误

/// hdiutil attach 失败原因（调用方据此向用户提示）。
public enum HdiutilAttachError: Error, Equatable {
    /// hdiutil 进程非零退出（卷未解密完成、无 NTFS 驱动等）。
    case hdiutilFailed(exitCode: Int32)
    /// 镜像文件不存在（或 hdiutil 启动失败）。
    case imageNotFound
}

// MARK: - hdiutil 执行抽象

public protocol HdiutilRunning {
    /// 返回 .success(/Volumes 挂载路径数组) 或 .failure。
    func attach(rawDiskImagePath: String) -> Result<[String], HdiutilAttachError>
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

/// 生产实现：同步运行 /usr/bin/hdiutil attach（CRawDiskImage + -nobrowse），
/// 非零退出 → .failure(.hdiutilFailed)；启动失败 → .failure(.imageNotFound)。
public final class HdiutilProcessRunner: HdiutilRunning {
    public init() {}

    public func attach(rawDiskImagePath: String) -> Result<[String], HdiutilAttachError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = [
            "attach",
            "-imagekey", "diskimage-class=CRawDiskImage",
            "-nobrowse",
            rawDiskImagePath,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .failure(.imageNotFound)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            return .failure(.hdiutilFailed(exitCode: process.terminationStatus))
        }
        let output = String(data: data, encoding: .utf8) ?? ""
        return .success(HdiutilOutputParser.volumePaths(fromOutput: output))
    }
}

// MARK: - NTFS 便利挂载

/// 对 dislocker 解密产出的 dislocker-file 尝试经系统 hdiutil/NTFS 驱动挂载
/// 出可读写的 /Volumes 卷。可选便利功能：仅当用户开启自动挂载设置时由
/// AppEnvironment 调用。
public final class NTFSConvenienceMounter {
    private let hdiutil: HdiutilRunning
    private let fileExists: (String) -> Bool

    public init(
        hdiutil: HdiutilRunning,
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.hdiutil = hdiutil
        self.fileExists = fileExists
    }

    /// 对 dislocker-file 尝试挂载 NTFS；返回挂载出的 /Volumes 路径（空 = 未挂出）。
    /// 失败（卷未加密完成/无 NTFS 驱动）向上抛 HdiutilAttachError 由调用方提示。
    public func mountNTFS(dislockerFilePath: String) throws -> [String] {
        guard fileExists(dislockerFilePath) else {
            throw HdiutilAttachError.imageNotFound
        }
        switch hdiutil.attach(rawDiskImagePath: dislockerFilePath) {
        case .success(let paths):
            return paths
        case .failure(let error):
            throw error
        }
    }
}
