import MyRSSKit
import MyRSSUI
import SwiftUI

@main
struct MyRSSApp: App {
    @State private var connection = ConnectionModel()
    @State private var preferences = ClientPreferences()
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(ReaderTerminationDelegate.self) private var terminationDelegate
    #endif

    var body: some Scene {
        WindowGroup {
            #if DEBUG && os(iOS)
            if ProcessInfo.processInfo.environment["MYRSS_PAD_LAYOUT_PROBE"] == "1" {
                PadAdaptiveLayoutProbe()
            } else {
                mainContent
            }
            #else
            mainContent
            #endif
        }

        #if os(macOS)
        .defaultSize(width: 1100, height: 720)
        .commands {
            ReaderFindCommands()
            MacNavigationCommands()
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { openWindow(id: "myrss-update") }
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { openWindow(id: "myrss-settings") }
                    .keyboardShortcut(",")
            }
        }
        #endif

        #if os(macOS)
        Window("设置", id: "myrss-settings") {
            MacThemedWindowContainer {
                NavigationStack { MacAppSettingsView() }
            }
            .environment(connection)
            .environment(preferences)
        }
        .defaultSize(width: 560, height: 560)
        .windowResizability(.contentMinSize)

        Window("检查更新", id: "myrss-update") {
            MacThemedWindowContainer {
                UpdateView()
            }
            .environment(preferences)
        }
        .windowResizability(.contentMinSize)
        #endif
    }

    @ViewBuilder private var mainContent: some View {
        #if DEBUG && os(iOS)
        if ProcessInfo.processInfo.environment["MYRSS_IMAGE_ACTIONS_PROBE"] == "1" {
            ReaderImageActionsProbe()
        } else if ProcessInfo.processInfo.environment["MYRSS_BODY_PROBE"] == "1" {
            ReaderBodyProbe()
        } else if ProcessInfo.processInfo.environment["MYRSS_NAVIGATION_PROBE"] == "1" {
            ReaderNavigationProbe()
        } else if ProcessInfo.processInfo.environment["MYRSS_RESTORE_PROBE"] == "1" {
            ReaderRestoreProbe()
        } else {
            rootView
        }
        #else
        rootView
        #endif
    }

    private var rootView: some View {
        RootView()
            .environment(connection)
            .environment(preferences)
            .task { await connection.load() }
    }
}

#if os(macOS)
@MainActor
final class ReaderTerminationDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await ReaderPositionLifecycle.saveBeforeTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
#endif
