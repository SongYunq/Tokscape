import AppKit
import SwiftUI
import TokscapeCore

final class TokscapeAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct TokscapeApp: App {
    @NSApplicationDelegateAdaptor(TokscapeAppDelegate.self) private var appDelegate
    @State private var viewModel = UsageViewModel()

    var body: some Scene {
        WindowGroup("Tokscape") {
            ContentView(viewModel: viewModel)
                .frame(minWidth: 840, minHeight: 560)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 980, height: 670)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("视图") {
                Button("刷新数据") {
                    viewModel.manualRefresh()
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                Button("Totally") {
                    viewModel.selectSource(.all)
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("Antigravity") {
                    viewModel.selectSource(.agy)
                }
                .keyboardShortcut("2", modifiers: .command)

                Button("ChatGPT") {
                    viewModel.selectSource(.chatgpt)
                }
                .keyboardShortcut("3", modifiers: .command)
            }
        }
    }
}
