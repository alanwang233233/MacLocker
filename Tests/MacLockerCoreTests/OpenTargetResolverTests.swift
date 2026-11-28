import Testing
@testable import MacLockerCore

@Suite("OpenTargetResolver")
struct OpenTargetResolverTests {

    @Test("映射含解密挂载点 → 返回对应 NTFS 卷路径")
    func mappedMountPointReturnsNTFSVolume() {
        let target = OpenTargetResolver.resolveOpenTarget(
            mountPoint: "/Volumes/MacLocker-Backup",
            ntfsVolumeByMountPoint: ["/Volumes/MacLocker-Backup": "/Volumes/加密盘"])
        #expect(target == "/Volumes/加密盘")
    }

    @Test("映射不含解密挂载点 → 原样返回解密挂载点")
    func unmappedMountPointReturnsItself() {
        let target = OpenTargetResolver.resolveOpenTarget(
            mountPoint: "/Volumes/MacLocker-Backup",
            ntfsVolumeByMountPoint: ["/Volumes/Other": "/Volumes/加密盘"])
        #expect(target == "/Volumes/MacLocker-Backup")
    }

    @Test("空映射 → 原样返回解密挂载点")
    func emptyMapReturnsMountPoint() {
        let target = OpenTargetResolver.resolveOpenTarget(
            mountPoint: "/Volumes/MacLocker-Backup", ntfsVolumeByMountPoint: [:])
        #expect(target == "/Volumes/MacLocker-Backup")
    }
}
