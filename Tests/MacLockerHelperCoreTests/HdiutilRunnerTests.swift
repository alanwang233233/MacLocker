import Foundation
import Testing
@testable import MacLockerHelperCore

// MARK: - hdiutil attach 输出解析（语义自 MacLockerApp 旧 HdiutilOutputParser 迁移）

@Suite("HdiutilOutputParser")
struct HdiutilOutputParserTests {

    /// 真实 hdiutil attach（CRawDiskImage）输出形态：每行制表符分隔多列，
    /// 含 /Volumes 的列即挂载路径；注意路径含非 ASCII 字符。
    private static let realOutput = """
        /dev/disk10         	                               	+
        /dev/disk10s1       	<UUID>                           	/Users/.../dislocker-file 1
        /Volumes/加密盘     	<UUID>                           	/Users/.../dislocker-file 1
        """

    @Test("真实输出形态提取 /Volumes/加密盘（非 ASCII 路径）")
    func extractsVolumePathFromRealOutput() {
        #expect(HdiutilOutputParser.volumePaths(fromOutput: Self.realOutput)
            == ["/Volumes/加密盘"])
    }

    @Test("无 /Volumes 行（-nomount 场景）→ 空数组")
    func noVolumeLinesYieldsEmpty() {
        let text = """
            /dev/disk10         	                               	+
            /dev/disk10s1       	<UUID>                           	/Users/.../dislocker-file 1
            """
        #expect(HdiutilOutputParser.volumePaths(fromOutput: text) == [])
    }

    @Test("多卷多行全部提取且保序")
    func multipleVolumesAllExtracted() {
        let text = """
            /dev/disk10         	                               	+
            /dev/disk10s1       	<UUID>                           	/Users/.../dislocker-file 1
            /Volumes/加密盘     	<UUID>                           	/Users/.../dislocker-file 1
            /dev/disk11         	                               	+
            /Volumes/Data One   	<UUID>                           	/Users/.../other-file 1
            """
        #expect(HdiutilOutputParser.volumePaths(fromOutput: text)
            == ["/Volumes/加密盘", "/Volumes/Data One"])
    }

    @Test("空字符串 → 空数组")
    func emptyStringYieldsEmpty() {
        #expect(HdiutilOutputParser.volumePaths(fromOutput: "") == [])
    }

    @Test("制表符/空格混合分隔稳健")
    func mixedSeparatorsRobust() {
        // 列间空格 + 制表符混排；路径列含空格；行尾无制表符
        let text = "/Volumes/My Disk   \t<UUID>\t/Users/x/dislocker-file 1"
        #expect(HdiutilOutputParser.volumePaths(fromOutput: text) == ["/Volumes/My Disk"])
    }

    @Test("无制表符的裸 /Volumes 行也能提取")
    func bareVolumeLineExtracted() {
        #expect(HdiutilOutputParser.volumePaths(fromOutput: "/Volumes/Bare\n")
            == ["/Volumes/Bare"])
    }
}

// MARK: - HdiutilAttacher

@Suite("HdiutilAttacher")
struct HdiutilAttacherTests {

    @Test("attach：readonly=false 参数序列精确匹配")
    func attachArgumentsWritable() throws {
        let executor = FakeHdiutilExecutor(
            result: (0, "/dev/disk10\t\t+\n/Volumes/加密盘\tUUID\tfile 1\n"))
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attach(dislockerFilePath: "/tmp/dislocker-file", readOnly: false)

        #expect(executor.calls.count == 1)
        #expect(executor.calls[0] == [
            "attach",
            "-imagekey", "diskimage-class=CRawDiskImage",
            "/tmp/dislocker-file",
        ])
        #expect(paths == ["/Volumes/加密盘"])
    }

    @Test("attach：readonly=true 参数序列含 -readonly")
    func attachArgumentsReadOnly() throws {
        let executor = FakeHdiutilExecutor(result: (0, "/Volumes/RO\tUUID\tfile 1\n"))
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attach(dislockerFilePath: "/tmp/dislocker-file", readOnly: true)

        #expect(executor.calls[0] == [
            "attach",
            "-imagekey", "diskimage-class=CRawDiskImage",
            "-readonly",
            "/tmp/dislocker-file",
        ])
        #expect(paths == ["/Volumes/RO"])
    }

    @Test("attach：executor 非零退出 → attachFailed(退出码)")
    func attachNonZeroExitThrowsAttachFailed() {
        let executor = FakeHdiutilExecutor(result: (91, ""))
        let attacher = HdiutilAttacher(executor: executor)

        #expect {
            try attacher.attach(dislockerFilePath: "/tmp/dislocker-file", readOnly: true)
        } throws: { error in
            (error as? HdiutilAttachError) == HdiutilAttachError.attachFailed(exitCode: 91)
        }
    }

    @Test("attach：多卷输出全部透传")
    func attachPassesThroughAllVolumePaths() throws {
        let executor = FakeHdiutilExecutor(
            result: (0, "/Volumes/加密盘\tUUID\tfile 1\n/Volumes/Data One\tUUID\tfile 2\n"))
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attach(dislockerFilePath: "/tmp/dislocker-file", readOnly: false)

        #expect(paths == ["/Volumes/加密盘", "/Volumes/Data One"])
    }
}

// MARK: - HdiutilAttacher.attachedVolumePaths（幂等查询）

@Suite("HdiutilAttacher.attachedVolumePaths")
struct HdiutilAttachedVolumePathsTests {

    @Test("info 含匹配镜像 → 返回其全部挂载点（保序）")
    func returnsMountPointsOfMatchingImage() throws {
        let output = hdiutilInfoPlistOutput(images: [
            (path: "/x/dislocker-file",
             mountPoints: ["/Volumes/加密盘", "/Volumes/Data One"]),
            (path: "/y/other.img", mountPoints: ["/Volumes/无关卷"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            if arguments.first == "info" { return (0, output) }
            return (0, "")
        }
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attachedVolumePaths(forDislockerFile: "/x/dislocker-file")

        #expect(paths == ["/Volumes/加密盘", "/Volumes/Data One"])
        #expect(executor.calls == [["info", "-plist"]])
    }

    @Test("info 无匹配镜像 → 空数组")
    func noMatchingImageYieldsEmpty() throws {
        let output = hdiutilInfoPlistOutput(images: [
            (path: "/y/other.img", mountPoints: ["/Volumes/无关卷"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            if arguments.first == "info" { return (0, output) }
            return (0, "")
        }
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attachedVolumePaths(forDislockerFile: "/x/dislocker-file")

        #expect(paths == [])
        #expect(executor.calls == [["info", "-plist"]])
    }

    @Test("plist 损坏 → 空数组（幂等不抛错）")
    func corruptPlistYieldsEmpty() throws {
        let executor = RoutingHdiutilExecutor { _ in (0, "not a plist at all") }
        let attacher = HdiutilAttacher(executor: executor)

        let paths = try attacher.attachedVolumePaths(forDislockerFile: "/x/dislocker-file")

        #expect(paths == [])
    }

    @Test("info 非零退出 → detachFailed(退出码)")
    func infoNonZeroExitThrows() {
        let executor = RoutingHdiutilExecutor { _ in (5, "") }
        let attacher = HdiutilAttacher(executor: executor)

        #expect {
            try attacher.attachedVolumePaths(forDislockerFile: "/x/dislocker-file")
        } throws: { error in
            (error as? HdiutilDetachError) == HdiutilDetachError.detachFailed(exitCode: 5)
        }
    }
}

// MARK: - HdiutilAttacher.detachVolumes

@Suite("HdiutilAttacher.detachVolumes")
struct HdiutilDetachVolumesTests {

    @Test("匹配镜像 → detach 其挂载点并返回；无关镜像不动")
    func detachesOnlyMatchingImage() throws {
        let output = hdiutilInfoPlistOutput(images: [
            (path: "/x/dislocker-file", mountPoints: ["/Volumes/加密盘"]),
            (path: "/y/other.img", mountPoints: ["/Volumes/无关卷"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            if arguments.first == "info" { return (0, output) }
            return (0, "")
        }
        let attacher = HdiutilAttacher(executor: executor)

        let detached = try attacher.detachVolumes(forDislockerFile: "/x/dislocker-file")

        #expect(detached == ["/Volumes/加密盘"])
        #expect(executor.calls == [["info", "-plist"], ["detach", "/Volumes/加密盘"]])
    }

    @Test("单镜像多挂载点 → 逐个 detach 且保序")
    func detachesAllMountPointsInOrder() throws {
        let output = hdiutilInfoPlistOutput(images: [
            (path: "/x/dislocker-file",
             mountPoints: ["/Volumes/加密盘", "/Volumes/Data One"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            if arguments.first == "info" { return (0, output) }
            return (0, "")
        }
        let attacher = HdiutilAttacher(executor: executor)

        let detached = try attacher.detachVolumes(forDislockerFile: "/x/dislocker-file")

        #expect(detached == ["/Volumes/加密盘", "/Volumes/Data One"])
        #expect(executor.calls == [
            ["info", "-plist"],
            ["detach", "/Volumes/加密盘"],
            ["detach", "/Volumes/Data One"],
        ])
    }

    @Test("无匹配镜像 → 空数组且不发 detach（幂等）")
    func noMatchingImageDetachesNothing() throws {
        let output = hdiutilInfoPlistOutput(images: [
            (path: "/y/other.img", mountPoints: ["/Volumes/无关卷"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            if arguments.first == "info" { return (0, output) }
            return (0, "")
        }
        let attacher = HdiutilAttacher(executor: executor)

        let detached = try attacher.detachVolumes(forDislockerFile: "/x/dislocker-file")

        #expect(detached == [])
        #expect(executor.calls == [["info", "-plist"]])
    }

    @Test("plist 损坏 → 空数组且不发 detach（幂等不阻断）")
    func corruptPlistYieldsEmpty() throws {
        let executor = RoutingHdiutilExecutor { _ in (0, "not a plist at all") }
        let attacher = HdiutilAttacher(executor: executor)

        let detached = try attacher.detachVolumes(forDislockerFile: "/x/dislocker-file")

        #expect(detached == [])
        #expect(executor.calls == [["info", "-plist"]])
    }

    @Test("info 非零退出 → detachFailed(退出码)")
    func infoNonZeroExitThrows() {
        let executor = RoutingHdiutilExecutor { _ in (5, "") }
        let attacher = HdiutilAttacher(executor: executor)

        #expect {
            try attacher.detachVolumes(forDislockerFile: "/x/dislocker-file")
        } throws: { error in
            (error as? HdiutilDetachError) == HdiutilDetachError.detachFailed(exitCode: 5)
        }
    }

    @Test("detach 非零退出 → detachFailed(退出码)")
    func detachNonZeroExitThrows() throws {
        let output = hdiutilInfoPlistOutput(images: [
            (path: "/x/dislocker-file", mountPoints: ["/Volumes/加密盘"]),
        ])
        let executor = RoutingHdiutilExecutor { arguments in
            if arguments.first == "info" { return (0, output) }
            return (16, "hdiutil: detach failed - busy")
        }
        let attacher = HdiutilAttacher(executor: executor)

        #expect {
            try attacher.detachVolumes(forDislockerFile: "/x/dislocker-file")
        } throws: { error in
            (error as? HdiutilDetachError) == HdiutilDetachError.detachFailed(exitCode: 16)
        }
    }
}
