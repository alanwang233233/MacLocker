import Foundation
import Testing
@testable import MacLockerCore

/// 手工构造 512 字节引导扇区：偏移 3 起写入给定签名字节，其余为 0。
private func makeSector(signatureAtOffset3 signature: String) -> Data {
    var sector = Data(repeating: 0, count: 512)
    let bytes = Array(signature.utf8)
    for (i, byte) in bytes.enumerated() {
        sector[3 + i] = byte
    }
    return sector
}

private func makeSector(bytes: [UInt8]) -> Data {
    Data(bytes)
}

@Suite("BitLockerProbeTests")
struct BitLockerProbeTests {

    @Test("签名常量为 -FVE-FS-")
    func signatureConstant() {
        #expect(BitLockerProbe.signature == "-FVE-FS-")
    }

    @Test("512B 合法扇区偏移 3 带签名 → true")
    func validSectorHasSignature() {
        let sector = makeSector(signatureAtOffset3: "-FVE-FS-")
        #expect(BitLockerProbe.hasSignature(inSector: sector))
    }

    @Test("签名写在偏移 2 → false")
    func signatureAtOffset2IsRejected() {
        var sector = Data(repeating: 0, count: 512)
        let bytes = Array("-FVE-FS-".utf8)
        for (i, byte) in bytes.enumerated() {
            sector[2 + i] = byte
        }
        #expect(!BitLockerProbe.hasSignature(inSector: sector))
    }

    @Test("签名写在偏移 4 → false")
    func signatureAtOffset4IsRejected() {
        var sector = Data(repeating: 0, count: 512)
        let bytes = Array("-FVE-FS-".utf8)
        for (i, byte) in bytes.enumerated() {
            sector[4 + i] = byte
        }
        #expect(!BitLockerProbe.hasSignature(inSector: sector))
    }

    @Test("恰好 11 字节带签名 → true")
    func minimalLengthSectorWithSignature() {
        // 3 字节前缀（偏移 0~2）+ 8 字节签名 = 11 字节。
        let sector = makeSector(bytes: [0, 0, 0] + Array("-FVE-FS-".utf8))
        #expect(BitLockerProbe.hasSignature(inSector: sector))
    }

    @Test("10 字节带签名 → false")
    func tooShortSectorIsRejected() {
        // 3 字节前缀 + 7 字节不完整签名 = 10 字节。
        let sector = makeSector(bytes: [0, 0, 0] + Array("-FVE-FS".utf8))
        #expect(!BitLockerProbe.hasSignature(inSector: sector))
    }

    @Test("空 Data → false")
    func emptyDataIsRejected() {
        #expect(!BitLockerProbe.hasSignature(inSector: Data()))
    }

    @Test("全 0 扇区 → false")
    func allZeroSectorIsRejected() {
        let sector = Data(repeating: 0, count: 512)
        #expect(!BitLockerProbe.hasSignature(inSector: sector))
    }

    @Test("大小写变体 -fve-fs- → false")
    func lowercasedSignatureIsRejected() {
        let sector = makeSector(signatureAtOffset3: "-fve-fs-")
        #expect(!BitLockerProbe.hasSignature(inSector: sector))
    }
}
