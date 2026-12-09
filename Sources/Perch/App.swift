import AppKit
import ServiceManagement
import SwiftUI

enum LaunchAtLogin {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let fetcher = UsageFetcher()
    let status = StatusItemController()
    let store = SessionStore()
    let queue = PromptQueue()
    let health = Health()
    var server: SocketServer!
    var panel: PanelController!
    private var lastCount = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        panel = PanelController(store: store, queue: queue, fetcher: fetcher, health: health, anchor: status.item.button)
        server = SocketServer(store: store, queue: queue)
        server.dnd = { [panel] in panel?.model.dnd ?? false }
        do { try server.start() } catch { NSLog("Perch: socket server failed: \(error)") } // hooks fail open without it
        status.item.button?.target = self
        status.item.button?.action = #selector(toggle)
        status.update()
        fetcher.start()
        store.startPruning()
        checkHealth()
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHealth(); self?.fetcher.tick(); self?.status.update() } // update: reset outline is time-based
        }
        Hotkey.register { [weak self] in self?.panel.toggle(prompt: true) }
        track()
    }

    /// Re-render the icon and react to the queue whenever usage / queue / DND change.
    private func track() {
        withObservationTracking {
            status.usage = fetcher.displayUsage
            status.stale = fetcher.isStale
            status.dot = AgentDot.from(statuses: store.sessions.values.map(\.status), pending: queue.items.count,
                                       alert: !health.problems.isEmpty)
            status.dnd = panel.model.dnd
        } onChange: { [weak self] in
            Task { @MainActor in self?.track(); self?.queueChanged() }
        }
    }

    private func queueChanged() {
        let n = queue.items.count
        defer { lastCount = n }
        if n == 0 && lastCount > 0 { panel.queueEmptied() }
        else if n > lastCount && !panel.model.dnd { panel.show(prompt: true, auto: true) }
    }

    /// Double-clicking the app (Finder/Spotlight/Dock) while it's already running opens the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        panel.show(prompt: false, auto: false)
        return false
    }

    /// Self-heal the socket first, then report whatever is still broken.
    func checkHealth() { health.check(serverUp: server.heal()) }

    @objc func toggle(_ sender: NSStatusBarButton) {
        fetcher.refresh()
        checkHealth()
        panel.toggle(prompt: false)
    }
}

@main
enum PerchApp {
    @MainActor static func main() {
        // Headless setup for Scripts/setup.sh: `Perch --install-hooks` / `--uninstall-hooks`, then exit.
        let args = CommandLine.arguments
        if args.contains("--install-hooks") || args.contains("--uninstall-hooks") {
            let hook = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/perch-hook").path
            let saved = UserDefaults.standard.integer(forKey: "hookTimeout")
            do {
                if args.contains("--uninstall-hooks") { try HookInstaller.uninstall(settings: SettingsLogic.settingsURL) }
                else { try HookInstaller.install(settings: SettingsLogic.settingsURL, hookPath: hook,
                                                 timeout: SettingsLogic.clampTimeout(saved == 0 ? 120 : saved)) }
                exit(0)
            } catch { FileHandle.standardError.write(Data("Perch: \(error)\n".utf8)); exit(1) }
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
