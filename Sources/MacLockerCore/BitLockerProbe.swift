import Foundation

public enum BitLockerProbe {
    /// BitLocker 卷引导扇区偏移 3 起的 8 字节标识（dislocker `BITLOCKER_SIGNATURE`）。
    public static let signature = "-FVE-FS-"

    /// 判断引导扇区在偏移 3 处是否带有 BitLocker 签名。
    public static func hasSignature(inSector sector: Data) -> Bool {
        let signatureBytes = Array(signature.utf8)
        guard sector.count >= 3 + signatureBytes.count else { return false }
        return Array(sector[3..<3 + signatureBytes.count]) == signatureBytes
    }
}
