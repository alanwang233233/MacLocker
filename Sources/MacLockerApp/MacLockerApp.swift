import SwiftUI

// MacLocker SwiftUI 主程序入口（T3.5 装配版）：
// AppEnvironment 构建生产对象图，MainWindowView / SettingsView 为 dumb view。

@main
struct MacLockerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var environment = AppEnvironment.shared

    var body: some Scene {
        WindowGroup("MacLocker") {
            MainWindowView()
                .environmentObject(environment)
                .task {
                    environment.refreshDependencies()
                    environment.start()
                }
        }
        Settings {
            SettingsView()
                .environmentObject(environment)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // 通知点击「解密」按钮的路由依赖 delegate，须在 app 激活前安装。
        AppEnvironment.shared.notifier.activateDelegate()
    }
}
