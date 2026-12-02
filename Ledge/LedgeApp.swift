import AppKit
import SwiftUI

enum LedgeWindowID {
    static let onboarding = "onboarding"
}

@MainActor
final class LedgeAppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.shutdown()
    }
}

@main
struct LedgeApp: App {
    @NSApplicationDelegateAdaptor(LedgeAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Ledge", image: "MenuBarIcon") {
            MenuBarView(coordinator: appDelegate.coordinator)
        }
        .menuBarExtraStyle(.window)

        Window("Welcome to Ledge", id: LedgeWindowID.onboarding) {
            OnboardingView(coordinator: appDelegate.coordinator)
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView(coordinator: appDelegate.coordinator)
        }
    }
}
