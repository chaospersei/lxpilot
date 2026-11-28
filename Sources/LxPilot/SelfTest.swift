#if DEBUG
import SwiftUI
import AppKit
import LxPilotCore

// Checks that need a real window and so cannot live in the test target. Run with
// `LXPILOT_SELFTEST_WINDOW=1 swift run`; the results go to the log.
extension AppDelegate {
    /// `LXPILOT_SELFTEST_WINDOW=1`: close the window the way the red button does, then bring it back.
    func selfTestWindow() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let window = MainWindow.window
            NSLog("selftest: window=%@ delegate=%@", window.map { "\($0)" } ?? "nil", window?.delegate.map { "\(type(of: $0))" } ?? "nil")
            window?.performClose(nil)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NSLog("selftest: after close — still in NSApp.windows=%d visible=%d windowVisible=%d",
                  window.map { NSApp.windows.contains($0) } ?? false, window?.isVisible ?? false, AppState.shared.windowVisible)
            MainWindow.toggle()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NSLog("selftest: after toggle — visible=%d key=%d windowVisible=%d policy=%d",
                  window?.isVisible ?? false, window?.isKeyWindow ?? false, AppState.shared.windowVisible, NSApp.activationPolicy().rawValue)
            // A click on the status item while the window is up: must hide and stay hidden.
            NSApp.deactivate()
            try? await Task.sleep(nanoseconds: 500_000_000)
            MainWindow.toggle()
            MainWindow.toggle()   // the spurious second call a click used to produce
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            NSLog("selftest: after inactive-app toggle pair — visible=%d (expected 1: hide, then the second call brings it back; the debounce lives in the click handler)", window?.isVisible ?? false)
            statusItem?.simulateClick()
            statusItem?.simulateClick()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            NSLog("selftest: after two status-item clicks within 0.3 s — visible=%d (expected 0)", window?.isVisible ?? false)
            MainWindow.show()
            try? await Task.sleep(nanoseconds: 500_000_000)
            @MainActor func frames() -> String {
                guard let window, let close = window.standardWindowButton(.closeButton), let zoom = window.standardWindowButton(.zoomButton),
                      let titlebar = close.superview, let container = titlebar.superview else { return "no buttons" }
                return String(format: "close=(%.0f,%.0f) zoom=(%.0f,%.0f) titlebar h=%.0f container y=%.0f h=%.0f frame h=%.0f",
                              close.frame.origin.x, close.frame.origin.y, zoom.frame.origin.x, zoom.frame.origin.y,
                              titlebar.frame.height, container.frame.origin.y, container.frame.height, container.superview?.bounds.height ?? 0)
            }
            NSLog("selftest: buttons %@", frames())
            window?.setContentSize(NSSize(width: 1000, height: 650))
            try? await Task.sleep(nanoseconds: 500_000_000)
            NSLog("selftest: buttons after resize %@", frames())
            statusItem?.simulateHover(true)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NSLog("selftest: popover after hover-in %d (expected 1)", statusItem?.popoverShown ?? false)
            statusItem?.simulateHover(false)
            try? await Task.sleep(nanoseconds: 700_000_000)
            NSLog("selftest: popover after hover-out %d (expected 0; %@)", statusItem?.popoverShown ?? false, statusItem?.hoverState ?? "")
            let state = AppState.shared
            // The Wi-Fi page looks the network up on appearing. With rules present that lookup could
            // start or stop the core, which a self-test must not do.
            if state.settings.wifiRules.isEmpty, state.settings.wifiDefault == nil {
                MainWindow.show()
                state.page = .networks
                try? await Task.sleep(nanoseconds: 4_500_000_000)
                NSLog("selftest: networks page — ssid found=%d known=%d", state.currentSSID != nil, state.knownNetworks.count)
                state.page = .dashboard
            } else {
                NSLog("selftest: networks page skipped, Wi-Fi rules exist")
            }
            // The main window's glass layers do not come out of `cacheDisplay`, so the banner is
            // drawn in a plain window of its own; what is checked in place is that it is up.
            state.showError("Проверка баннера: сообщение об ошибке занимает место сверху окна и не мешает работать со страницей.")
            try? await Task.sleep(nanoseconds: 500_000_000)
            NSLog("selftest: notice banner — shown=%d", state.notice != nil)
            if let shot = ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_SHOT"], let notice = state.notice {
                let samples = VStack(spacing: 12) {
                    NoticeBanner(notice: notice)
                    NoticeBanner(notice: Notice(text: "Сопряжение с системной службой выполнено.", kind: .info))
                }
                .padding(20)
                .frame(width: 720)
                .background(Color(nsColor: .windowBackgroundColor))
                .environmentObject(state)
                let hosting = NSHostingController(rootView: samples)
                let sampleWindow = NSWindow(contentViewController: hosting)
                sampleWindow.isReleasedWhenClosed = false
                sampleWindow.orderFront(nil)
                try? await Task.sleep(nanoseconds: 600_000_000)
                if let view = sampleWindow.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shot + ".banner.png"))
                }
                sampleWindow.close()
            }
            state.dismissNotice()
            state.report(URLError(.cancelled))
            state.report(CancellationError())
            NSLog("selftest: cancelled errors reported — notice=%d (expected 0)", state.notice != nil)
            AboutWindow.show()
            try? await Task.sleep(nanoseconds: 600_000_000)
            if let about = AboutWindow.window, let view = about.contentView {
                NSLog("selftest: about — visible=%d size=%.0fx%.0f main-capable=%d (expected 1, 360 wide, 0)",
                      about.isVisible, view.frame.width, view.frame.height, about.canBecomeMain)
                if let path = ProcessInfo.processInfo.environment["LXPILOT_SELFTEST_SHOT"],
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                about.close()
            }
            // A failed start must make the status item blink red until the state changes.
            if state.coreState == .stopped {
                state.coreState = .failed("selftest")
                try? await Task.sleep(nanoseconds: 100_000_000)
                let first = statusItem?.alarmShown ?? false
                try? await Task.sleep(nanoseconds: 600_000_000)
                let second = statusItem?.alarmShown ?? false
                NSLog("selftest: fault blink — blinking=%d phases %d/%d (expected 1, phases differ)", statusItem?.blinking ?? false, first, second)
                state.coreState = .stopped
                try? await Task.sleep(nanoseconds: 200_000_000)
                NSLog("selftest: after clearing fault — blinking=%d alarm=%d (expected 0/0)", statusItem?.blinking ?? false, statusItem?.alarmShown ?? false)
            } else {
                NSLog("selftest: fault blink skipped, core state %@", "\(state.coreState)")
            }
        }
    }
}
#endif
