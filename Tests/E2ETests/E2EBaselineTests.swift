import Testing
import Foundation
@testable import MacLockerCore
@testable import MacLockerHelperCore

/// E2E 基线：验证两个业务 target 可同时链接。
/// 真实端到端用例（夹具镜像探测、stub dislocker 生命周期）由 T2.x/T3.x 任务追加。
@Suite
struct E2EBaselineTests {
    @Test("业务版本号一致")
    func versionsAlign() {
        #expect(CoreInfo.version == HelperCoreInfo.version)
    }
}
