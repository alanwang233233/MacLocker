import Foundation
import Testing
@testable import MacLockerCore

@Suite
struct DiskUtilParserTests {
    private func fixtureData(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(name)")
        return try Data(contentsOf: url)
    }

    /// 真实夹具的字符串变体，用于构造根键缺失等错误场景。
    private func realFixtureWithRootKeyRenamed() throws -> Data {
        var xml = String(data: try fixtureData("diskutil_list_real.plist"), encoding: .utf8)!
        xml = xml.replacingOccurrences(
            of: "<key>AllDisksAndPartitions</key>",
            with: "<key>SomethingElse</key>"
        )
        return Data(xml.utf8)
    }

    /// 手写合成 plist：覆盖分区缺 Size/VolumeName，以及盘级 Internal/Removable 为 true 的映射。
    private func syntheticFixture() -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>AllDisksAndPartitions</key>
        \t<array>
        \t\t<dict>
        \t\t\t<key>DeviceIdentifier</key>
        \t\t\t<string>disk7</string>
        \t\t\t<key>Internal</key>
        \t\t\t<true/>
        \t\t\t<key>Removable</key>
        \t\t\t<true/>
        \t\t\t<key>Partitions</key>
        \t\t\t<array>
        \t\t\t\t<dict>
        \t\t\t\t\t<key>DeviceIdentifier</key>
        \t\t\t\t\t<string>disk7s1</string>
        \t\t\t\t</dict>
        \t\t\t\t<dict>
        \t\t\t\t\t<key>DeviceIdentifier</key>
        \t\t\t\t\t<string>disk7s2</string>
        \t\t\t\t\t<key>VolumeName</key>
        \t\t\t\t\t<string>HasName</string>
        \t\t\t\t</dict>
        \t\t\t</array>
        \t\t</dict>
        \t</array>
        </dict>
        </plist>
        """.utf8)
    }

    @Test("真实夹具解析出 17 条分区且含 disk9s4")
    func parsesRealFixtureIntoPartitions() throws {
        let parts = try DiskUtilParser.parseListPlist(try fixtureData("diskutil_list_real.plist"))

        #expect(parts.count == 17)
        #expect(parts.contains { $0.bsdName == "disk9s4" })
    }

    @Test("磁盘 dict 本身不产出 CandidatePartition")
    func diskEntriesAreNotEmitted() throws {
        let parts = try DiskUtilParser.parseListPlist(try fixtureData("diskutil_list_real.plist"))

        #expect(!parts.contains { $0.bsdName == "disk0" })
        #expect(parts.allSatisfy { $0.bsdName.contains("s") })
    }

    @Test("字段映射抽查 disk0s3：类型、大小、卷名、路径")
    func mapsDisk0s3Fields() throws {
        let parts = try DiskUtilParser.parseListPlist(try fixtureData("diskutil_list_real.plist"))

        let part = try #require(parts.first { $0.bsdName == "disk0s3" })
        #expect(part.devicePath == "/dev/disk0s3")
        #expect(part.partitionTypeHint == "Microsoft Basic Data")
        #expect(part.sizeBytes == 172_022_692_864)
        #expect(part.volumeName == "DataDiskOne")
    }

    @Test("字段映射抽查 disk9s4：缺失 VolumeName 给空串，isWholeDisk 恒 false")
    func mapsDisk9s4Fields() throws {
        let parts = try DiskUtilParser.parseListPlist(try fixtureData("diskutil_list_real.plist"))

        let part = try #require(parts.first { $0.bsdName == "disk9s4" })
        #expect(part.partitionTypeHint == "Windows_NTFS")
        #expect(part.sizeBytes == 1_073_741_824)
        #expect(part.volumeName == "")
        #expect(part.isWholeDisk == false)
    }

    @Test("字段映射抽查 disk2s1 与盘级标志回退（OSInternal=false）")
    func mapsDisk2s1Fields() throws {
        let parts = try DiskUtilParser.parseListPlist(try fixtureData("diskutil_list_real.plist"))

        let part = try #require(parts.first { $0.bsdName == "disk2s1" })
        #expect(part.partitionTypeHint == "Microsoft Basic Data")
        #expect(part.sizeBytes == 715_113_019_904)
        #expect(part.volumeName == "EncryptedVolume")
        #expect(part.isInternal == false)
        #expect(part.isRemovable == false)
    }

    @Test("分区缺 Size/VolumeName/类型时取默认值，盘级 Internal/Removable=true 透传")
    func syntheticFixtureDefaultsAndDiskFlags() throws {
        let parts = try DiskUtilParser.parseListPlist(syntheticFixture())

        let missingFields = try #require(parts.first { $0.bsdName == "disk7s1" })
        #expect(missingFields.sizeBytes == 0)
        #expect(missingFields.volumeName == "")
        #expect(missingFields.partitionTypeHint == "")
        #expect(missingFields.isInternal == true)
        #expect(missingFields.isRemovable == true)

        let named = try #require(parts.first { $0.bsdName == "disk7s2" })
        #expect(named.volumeName == "HasName")
    }

    @Test("空夹具（无 Partitions 的盘）返回 []")
    func emptyFixtureYieldsNoPartitions() throws {
        let parts = try DiskUtilParser.parseListPlist(try fixtureData("diskutil_list_empty.plist"))

        #expect(parts.isEmpty)
    }

    @Test("非 plist 垃圾字节抛 malformedData")
    func malformedDataThrowsMalformed() throws {
        let data = try fixtureData("diskutil_list_malformed.plist")

        #expect(throws: DiskUtilParser.ParseError.malformedData) {
            try DiskUtilParser.parseListPlist(data)
        }
    }

    @Test("合法 plist 但缺 AllDisksAndPartitions 根键抛 missingRootDictionary")
    func missingRootKeyThrowsMissingRootDictionary() throws {
        let data = try realFixtureWithRootKeyRenamed()

        #expect(throws: DiskUtilParser.ParseError.missingRootDictionary) {
            try DiskUtilParser.parseListPlist(data)
        }
    }
}
