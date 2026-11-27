import Foundation
import Testing
@testable import MacLockerCore

@Suite
struct CandidateFilterTests {
    private func part(
        _ bsdName: String,
        size: Int64 = 1_000_000_000,
        type: String = "",
        whole: Bool = false
    ) -> CandidatePartition {
        CandidatePartition(
            bsdName: bsdName,
            devicePath: "/dev/\(bsdName)",
            sizeBytes: size,
            partitionTypeHint: type,
            volumeName: "",
            isWholeDisk: whole,
            isInternal: true,
            isRemovable: false
        )
    }

    private func names(_ parts: [CandidatePartition]) -> [String] {
        parts.map(\.bsdName)
    }

    @Test("排除 isWholeDisk == true 的条目")
    func excludesWholeDiskEntries() {
        let input = [
            part("disk0s1", whole: true),
            part("disk0s2"),
        ]

        #expect(names(CandidateFilter.bitLockerCandidates(input)) == ["disk0s2"])
    }

    @Test("排除 sizeBytes < 32MiB，边界值 33_554_432 保留")
    func excludesBelow32MiB() {
        let input = [
            part("disk0s1", size: 33_554_431),
            part("disk0s2", size: 33_554_432),
        ]

        #expect(names(CandidateFilter.bitLockerCandidates(input)) == ["disk0s2"])
    }

    @Test("排除 apple_ 前缀类型（含 apple_apfs*），大小写不敏感")
    func excludesApplePrefixTypes() {
        let input = [
            part("disk0s1", type: "Apple_APFS"),
            part("disk0s2", type: "APPLE_APFS"),
            part("disk0s3", type: "Apple_APFS_Container"),
            part("disk0s4", type: "Microsoft Basic Data"),
        ]

        #expect(names(CandidateFilter.bitLockerCandidates(input)) == ["disk0s4"])
    }

    @Test("排除等于 apfs / efi 的类型，大小写不敏感")
    func excludesApfsAndEfiTypes() {
        let input = [
            part("disk0s1", type: "apfs"),
            part("disk0s2", type: "EFI"),
            part("disk0s3", type: "Efi"),
            part("disk0s4", type: "exfat"),
        ]

        #expect(names(CandidateFilter.bitLockerCandidates(input)) == ["disk0s4"])
    }

    @Test("排除含 recovery 或 swap 的类型，大小写不敏感")
    func excludesRecoveryAndSwapTypes() {
        let input = [
            part("disk0s1", type: "Windows Recovery"),
            part("disk0s2", type: "Apple Swap"),
            part("disk0s3", type: "SWAP"),
            part("disk0s4", type: "microsoft basic data"),
        ]

        #expect(names(CandidateFilter.bitLockerCandidates(input)) == ["disk0s4"])
    }

    @Test("排除 linux 前缀类型（含无尾随空格的裸 Linux）")
    func excludesLinuxPrefixTypes() {
        let input = [
            part("disk0s1", type: "Linux Filesystem"),
            part("disk0s2", type: "linux data"),
            part("disk0s3", type: "Windows_NTFS"),
            part("disk0s4", type: "Linux"),
        ]

        #expect(names(CandidateFilter.bitLockerCandidates(input)) == ["disk0s3"])
    }

    @Test("BitLocker 常见误判类型必须保留：空串、exfat、microsoft basic data")
    func keepsBitLockerLookalikeTypes() {
        let input = [
            part("disk0s1", type: ""),
            part("disk0s2", type: "exfat"),
            part("disk0s3", type: "Microsoft Basic Data"),
        ]

        #expect(names(CandidateFilter.bitLockerCandidates(input)) == ["disk0s1", "disk0s2", "disk0s3"])
    }

    @Test("输出保持输入顺序稳定")
    func preservesInputOrder() {
        let input = [
            part("disk0s1", type: "Apple_APFS"),
            part("disk0s2"),
            part("disk0s3", size: 100),
            part("disk0s4", type: "EFI"),
            part("disk0s5"),
        ]

        #expect(names(CandidateFilter.bitLockerCandidates(input)) == ["disk0s2", "disk0s5"])
    }

    @Test("真实夹具集成：解析后过滤剩 12 条 BitLocker 候选且顺序稳定")
    func filtersRealFixture() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/diskutil_list_real.plist")
        let parts = try DiskUtilParser.parseListPlist(Data(contentsOf: url))

        // EFI/apfs/apple_ 前缀/linux 前缀类型被排除；
        // disk9s2 的类型 "Linux" 同属 linux 前缀，一并排除。
        let expected = [
            "disk0s3", "disk0s4",
            "disk2s1", "disk2s2", "disk2s3",
            "disk4s1", "disk4s2", "disk4s3",
            "disk9s1", "disk9s3", "disk9s4",
        ]
        #expect(names(CandidateFilter.bitLockerCandidates(parts)) == expected)
    }
}
