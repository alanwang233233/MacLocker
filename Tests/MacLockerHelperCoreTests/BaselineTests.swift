import Testing
@testable import MacLockerHelperCore

/// 基线测试：验证测试基础设施与 target 链接。
/// 后续 TDD 任务在此目录追加真实行为测试。
@Suite
struct BaselineTests {
    @Test("MacLockerHelperCore target 链接且 mach service 名已定义")
    func helperCoreTargetLinks() {
        #expect(HelperCoreInfo.helperMachServiceName == "com.alanwang.MacLocker.helper")
    }
}
