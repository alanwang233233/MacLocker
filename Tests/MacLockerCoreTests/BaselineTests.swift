import Testing
@testable import MacLockerCore

/// 基线测试：验证测试基础设施与 target 链接。
/// 后续 TDD 任务在此目录追加真实行为测试。
@Suite
struct BaselineTests {
    @Test("MacLockerCore target 链接且版本号非空")
    func coreTargetLinks() {
        #expect(!CoreInfo.version.isEmpty)
    }
}
