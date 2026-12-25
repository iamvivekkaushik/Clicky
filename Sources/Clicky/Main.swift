import SwiftUI

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--probe") {
            Probe.run(Array(arguments[(index + 1)...]))
        } else {
            ClickyApp.main()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let tv = TVController()
    private var rightClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // MenuBarExtra has no right-click hook, so catch the click on the status bar
        // window ourselves. Clicky owns a single status item, so any status bar
        // window in this process is ours.
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            guard let self, let window = event.window,
                  window.className.contains("NSStatusBarWindow"),
                  let view = window.contentView else { return event }
            self.statusMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: view)
            return nil
        }
        // At launch, then once a day.
        Task {
            while true {
                await Updates.check(automatic: true)
                try? await Task.sleep(seconds: 24 * 60 * 60)
            }
        }
    }

    private func statusMenu() -> NSMenu {
        let menu = NSMenu()
        let refresh = NSMenuItem(title: "Refresh", action: #selector(refresh), keyEquivalent: "")
        refresh.target = self
        menu.addItem(refresh)
        let updates = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updates.target = self
        menu.addItem(updates)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Clicky",
                                action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        return menu
    }

    @objc private func refresh() {
        tv.refreshNow()
    }

    @objc private func checkForUpdates() {
        Task { await Updates.check(automatic: false) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        tv.activity.flush()
    }
}

struct ClickyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            PopoverView(tv: delegate.tv)
        } label: {
            MenuBarIcon(tv: delegate.tv)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarIcon: View {
    @ObservedObject var tv: TVController

    var body: some View {
        Image(systemName: tv.menuBarSymbol)
    }
}
