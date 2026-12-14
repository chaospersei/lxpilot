import SwiftUI
import AppKit
import LxPilotCore

@main
struct LxPilotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var state = AppState.shared

    var body: some Scene {
        Window("LxPilot", id: "main") {
            RootView()
                .id(state.language)   // strings are read when a view is built: a new language rebuilds the window
                .background(MainWindowAccessor())
                .environment(state)
                .environment(state.live)
                .environment(state.logStore)
                .preferredColorScheme(state.settings.appearance.colorScheme)
                .task { await state.bootstrap() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1060, height: 720)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var termSource: DispatchSourceSignal?
    private(set) var statusItem: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
        ]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                // After the notification settles: willClose fires while the window is still visible.
                Task { @MainActor in AppDelegate.updateWindowVisibility() }
            }
        }
        // `kill <pid>` would skip applicationWillTerminate and leave the core and the system proxy behind.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termSource = source

        // Menu bar app: no Dock icon, no app switcher entry (LSUIElement does the same for the bundle).
        NSApp.setActivationPolicy(.accessory)
        if let icon = AppIcon.full { NSApp.applicationIconImage = icon }   // used by alerts and the password prompt
        statusItem = StatusItemController(state: AppState.shared)
        NSApp.activate(ignoringOtherApps: true)

        #if DEBUG
        if ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_WINDOW"] == "1" { selfTestWindow() }
        if ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_CORE"] == "1" { selfTestCore() }
        if let invite = ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_SERVICE"] { selfTestService(invite: invite) }
        if let folder = ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_PAGES"] { selfTestPages(into: folder) }
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false   // keeps running in the menu bar, like FlClash in the tray
    }

    /// The status item owns a window as well; only windows that can become main count as "the window".
    static func updateWindowVisibility() {
        let visible = NSApp.windows.contains { window in
            window.canBecomeMain && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }
        let state = AppState.shared
        let hasSheet = MainWindow.window?.attachedSheet != nil
        if state.windowHasSheet != hasSheet { state.windowHasSheet = hasSheet }
        state.setWindowVisible(visible)
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppState.shared.shutdownSync()
    }
}
