import Testing
@testable import MacLockerCore

@Suite("MountPathPlannerTests")
struct MountPathPlannerTests {
    private let root = "/Volumes"

    @Test("正常 label → MacLocker-<label>")
    func usesLabelAsBase() {
        let path = MountPathPlanner.uniqueMountPath(
            label: "加密卷", bsdName: "disk9s4", taken: [], root: root)
        #expect(path == "/Volumes/MacLocker-加密卷")
    }

    @Test("空 label 回退 bsdName")
    func fallsBackToBsdNameWhenLabelEmpty() {
        let path = MountPathPlanner.uniqueMountPath(
            label: "", bsdName: "disk9s4", taken: [], root: root)
        #expect(path == "/Volumes/MacLocker-disk9s4")
    }

    @Test("特殊字符清洗：斜杠、冒号、空白折叠为单个 -")
    func sanitizesSpecialCharacters() {
        let path = MountPathPlanner.uniqueMountPath(
            label: "我的 数据/加密:v2", bsdName: "disk9s4", taken: [], root: root)
        #expect(path == "/Volumes/MacLocker-我的-数据-加密-v2")
    }

    @Test("清洗后为空回退 bsdName")
    func fallsBackToBsdNameWhenSanitizedEmpty() {
        let path = MountPathPlanner.uniqueMountPath(
            label: "/", bsdName: "disk9s4", taken: [], root: root)
        #expect(path == "/Volumes/MacLocker-disk9s4")
    }

    @Test("label 恰为纯空格 → 清洗为空回退 bsdName")
    func whitespaceOnlyLabelFallsBack() {
        let path = MountPathPlanner.uniqueMountPath(
            label: "   ", bsdName: "disk9s4", taken: [], root: root)
        #expect(path == "/Volumes/MacLocker-disk9s4")
    }

    @Test("一次冲突追加 -2")
    func appends2OnFirstConflict() {
        let path = MountPathPlanner.uniqueMountPath(
            label: "vault", bsdName: "disk9s4",
            taken: ["/Volumes/MacLocker-vault"], root: root)
        #expect(path == "/Volumes/MacLocker-vault-2")
    }

    @Test("多次冲突递增到 -3")
    func appends3OnRepeatedConflicts() {
        let path = MountPathPlanner.uniqueMountPath(
            label: "vault", bsdName: "disk9s4",
            taken: ["/Volumes/MacLocker-vault", "/Volumes/MacLocker-vault-2"],
            root: root)
        #expect(path == "/Volumes/MacLocker-vault-3")
    }

    @Test("root 带尾斜杠正确拼接")
    func handlesRootWithTrailingSlash() {
        let path = MountPathPlanner.uniqueMountPath(
            label: "vault", bsdName: "disk9s4", taken: [], root: "/Volumes/")
        #expect(path == "/Volumes/MacLocker-vault")
    }
}
