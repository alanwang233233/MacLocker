import Foundation
import Testing
@testable import MacLockerApp

/// T3.1 依赖检查契约：macFUSE / helper 注册 / dislocker 捆绑 三维度。
@Suite
struct DependencyCheckerTests {

    // MARK: - macFUSE 判定

    @Test("macFUSE：第一路径命中即 true")
    func macFuseFirstPathHit() {
        let checker = DependencyChecker(
            fileExists: { $0 == "/Library/Filesystems/macfuse.fs" },
            helperRegistered: { true },
            dislockerPathProvider: { nil })
        let report = checker.check()
        #expect(report.macFUSEInstalled)
    }

    @Test("macFUSE：仅第二路径命中也算 true")
    func macFuseSecondPathHit() {
        let checker = DependencyChecker(
            fileExists: { $0 == "/usr/local/lib/libfuse.2.dylib" },
            helperRegistered: { true },
            dislockerPathProvider: { nil })
        #expect(checker.check().macFUSEInstalled)
    }

    @Test("macFUSE：仅第三路径命中也算 true")
    func macFuseThirdPathHit() {
        let checker = DependencyChecker(
            fileExists: { $0 == "/opt/homebrew/lib/libfuse.2.dylib" },
            helperRegistered: { true },
            dislockerPathProvider: { nil })
        #expect(checker.check().macFUSEInstalled)
    }

    @Test("macFUSE：三路径全不命中为 false")
    func macFuseAllMiss() {
        let checker = DependencyChecker(
            fileExists: { _ in false },
            helperRegistered: { true },
            dislockerPathProvider: { nil })
        #expect(!checker.check().macFUSEInstalled)
    }

    // MARK: - helperRegistered

    @Test("helperRegistered 真/假分支直接透传")
    func helperRegisteredBranches() {
        let fileExists: (String) -> Bool = { _ in false }
        let yes = DependencyChecker(fileExists: fileExists, helperRegistered: { true },
                                    dislockerPathProvider: { nil }).check()
        let no = DependencyChecker(fileExists: fileExists, helperRegistered: { false },
                                   dislockerPathProvider: { nil }).check()
        #expect(yes.helperRegistered)
        #expect(!no.helperRegistered)
    }

    // MARK: - dislockerBundled

    @Test("dislocker：provider 返回 nil → false")
    func dislockerProviderNil() {
        let checker = DependencyChecker(
            fileExists: { _ in true },
            helperRegistered: { true },
            dislockerPathProvider: { nil })
        #expect(!checker.check().dislockerBundled)
    }

    @Test("dislocker：路径存在 → true")
    func dislockerPathExists() {
        var queried: String?
        let checker = DependencyChecker(
            fileExists: { path in
                queried = path
                return path == "/fake/dislocker"
            },
            helperRegistered: { true },
            dislockerPathProvider: { "/fake/dislocker" })
        let report = checker.check()
        #expect(report.dislockerBundled)
        #expect(queried == "/fake/dislocker")
    }

    @Test("dislocker：路径不存在 → false")
    func dislockerPathMissing() {
        let checker = DependencyChecker(
            fileExists: { _ in false },
            helperRegistered: { true },
            dislockerPathProvider: { "/fake/dislocker" })
        #expect(!checker.check().dislockerBundled)
    }

    // MARK: - allReady 组合

    @Test("allReady：全真才 true，任一为假即 false")
    func allReadyCombinations() {
        let t: (String) -> Bool = { _ in true }
        let f: (String) -> Bool = { _ in false }

        func make(file: @escaping (String) -> Bool,
                  helper: @escaping () -> Bool,
                  dislocker: @escaping () -> String?) -> DependencyChecker {
            DependencyChecker(
                fileExists: { path in path == "/fake/dislocker" ? true : file(path) },
                helperRegistered: helper,
                dislockerPathProvider: dislocker)
        }

        let allTrue = make(file: t, helper: { true }, dislocker: { "/fake/dislocker" })
        #expect(allTrue.check().allReady)

        let noFuse = make(file: f, helper: { true }, dislocker: { "/fake/dislocker" })
        #expect(!noFuse.check().allReady)

        let noHelper = make(file: t, helper: { false }, dislocker: { "/fake/dislocker" })
        #expect(!noHelper.check().allReady)

        let noDislocker = make(file: t, helper: { true }, dislocker: { nil })
        #expect(!noDislocker.check().allReady)
    }

    // MARK: - DependencyReport 语义

    @Test("DependencyReport：memberwise init 与 Equatable")
    func reportEquatable() {
        let a = DependencyReport(macFUSEInstalled: true, helperRegistered: false, dislockerBundled: true)
        let b = DependencyReport(macFUSEInstalled: true, helperRegistered: false, dislockerBundled: true)
        let c = DependencyReport(macFUSEInstalled: false, helperRegistered: false, dislockerBundled: true)
        #expect(a == b)
        #expect(a != c)
    }

    // MARK: - production 便捷构造

    @Test("production：测试环境下 dislockerBundled 为 false（bundle 无 bin/dislocker）")
    func productionDislockerMissingInTestEnv() {
        let checker = DependencyChecker.production(helperRegistered: { true })
        let report = checker.check()
        #expect(!report.dislockerBundled)
    }

    @Test("production：helperRegistered 透传，fileExists 用默认实现")
    func productionHelperRegisteredPassthrough() {
        let yes = DependencyChecker.production(helperRegistered: { true }).check()
        let no = DependencyChecker.production(helperRegistered: { false }).check()
        #expect(yes.helperRegistered)
        #expect(!no.helperRegistered)
    }
}
