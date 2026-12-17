import AppKit
import MenuBarCore
import SwiftUI

@main
struct MenuBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // All UI is the status item + its floating panel (StatusController).
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: StatusController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // No Dock icon / app menu — menu bar only (bare binary and .app alike).
        NSApp.setActivationPolicy(.accessory)
        controller = StatusController()
    }
}
