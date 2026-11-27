import Foundation

/// 扇区读取失败的错误类别（errno 语义简化并入 path）。
public enum SectorReadError: Error, Equatable {
    case openFailed(path: String)
    case readFailed(path: String)
}

/// 原始扇区读取抽象：生产实现走文件/块设备，测试可替身。
public protocol RawSectorReader {
    /// 读取偏移 0 起的引导扇区，恒定尝试 512 字节；
    /// 实际读到 n 字节返回 n（文件 <512B 时返回实际长度，由调用方探测逻辑判短失败）。
    func readBootSector(path: String) throws -> Data
}

/// 基于 POSIX open/pread 的扇区读取器。
public struct FileSectorReader: RawSectorReader {
    public init() {}

    public func readBootSector(path: String) throws -> Data {
        let fd = path.withCString { cPath in
            open(cPath, O_RDONLY)
        }
        guard fd >= 0 else { throw SectorReadError.openFailed(path: path) }
        defer { close(fd) }

        var buffer = [UInt8](repeating: 0, count: 512)
        let n = buffer.withUnsafeMutableBytes { buf in
            pread(fd, buf.baseAddress, 512, 0)
        }
        guard n >= 0 else { throw SectorReadError.readFailed(path: path) }
        return Data(buffer[0..<n])
    }
}
