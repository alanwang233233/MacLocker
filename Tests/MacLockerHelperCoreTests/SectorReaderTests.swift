import Testing
import Foundation
@testable import MacLockerCore
@testable import MacLockerHelperCore

/// T2.2：扇区读取器 —— 从原始块/文件设备读出引导扇区供 BitLocker 探测。
@Suite
struct SectorReaderTests {
    private func makeTempImagePath() -> String {
        let dir = FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("maclocker-sector-\(UUID().uuidString).img").path
    }

    @Test("512B 随机镜像：读满 512 字节且偏移 3 带 BitLocker 签名")
    func readsFullBootSectorWithSignature() throws {
        let path = makeTempImagePath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        var sector = Data(count: 512)
        sector.replaceSubrange(3..<3 + BitLockerProbe.signature.utf8.count,
                               with: BitLockerProbe.signature.data(using: .utf8)!)
        // 其余字节填随机噪声，证明读取不依赖内容
        var byte = UInt8.random(in: 1...255)
        for i in 0..<512 where i < 3 || i >= 11 {
            byte = byte &* 31 &+ 7
            sector[i] = byte
        }
        try sector.write(to: URL(fileURLWithPath: path))

        let reader = FileSectorReader()
        let data = try reader.readBootSector(path: path)

        #expect(data.count == 512)
        #expect(data == sector)
        #expect(BitLockerProbe.hasSignature(inSector: data))
    }

    @Test("300B 小文件：返回实际 300 字节，不补齐")
    func returnsActualLengthForShortFile() throws {
        let path = makeTempImagePath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let short = Data("A".utf8).replicating(count: 300)
        try short.write(to: URL(fileURLWithPath: path))

        let data = try FileSectorReader().readBootSector(path: path)
        #expect(data.count == 300)
    }

    @Test("不存在路径：抛 openFailed(path:)")
    func openFailureThrowsOpenFailed() {
        let path = makeTempImagePath() // 不写入
        #expect(throws: SectorReadError.openFailed(path: path)) {
            try FileSectorReader().readBootSector(path: path)
        }
    }

    @Test("目录路径（/）：open 成功但 pread 失败 → 抛 readFailed")
    func directoryPathThrowsReadFailed() {
        #expect(throws: SectorReadError.readFailed(path: "/")) {
            try FileSectorReader().readBootSector(path: "/")
        }
    }
}

private extension Data {
    func replicating(count: Int) -> Data {
        let pattern = Array(self)
        return Data((0..<count).map { pattern[$0 % pattern.count] })
    }
}
