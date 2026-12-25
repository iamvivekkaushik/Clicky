import AppKit
import CryptoKit

/// Compares this copy of Clicky with the latest GitHub release and, once the user clicks Update, replaces it.
@MainActor
enum Updates {
    private struct Release: Decodable {
        struct Asset: Decodable {
            let browser_download_url: URL
            /// "sha256:" and the file's hash in hex.
            let digest: String
        }

        let tag_name: String
        let assets: [Asset]
    }

    private static let api = URL(string: "https://api.github.com/repos/iamvivekkaushik/Clicky/releases/latest")!

    /// Automatic checks stay quiet unless there's a newer release.
    static func check(automatic: Bool) async {
        // A bare `swift build` binary has no version to compare and no app to replace.
        guard let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        let request = URLRequest(url: api, timeoutInterval: 8)
        var quiet = automatic
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let release = try JSONDecoder().decode(Release.self, from: data)
            if release.tag_name.compare("v\(version)", options: .numeric) == .orderedDescending {
                let answer = await ask("Clicky \(release.tag_name) is available",
                                       "You have v\(version). Update downloads and installs it, then reopens Clicky.",
                                       buttons: ["Update", "Later"])
                guard answer == .alertFirstButtonReturn else { return }
                quiet = false
                try await install(release)
                NSApp.terminate(nil)
            } else if !quiet {
                await ask("Clicky is up to date", "You have v\(version).")
            }
        } catch {
            if !quiet { await ask("Couldn't update Clicky", error.localizedDescription) }
        }
    }

    /// Swaps the running app for the one in the release's DMG and leaves a shell waiting to open it once Clicky quits.
    private nonisolated static func install(_ release: Release) async throws {
        guard let asset = release.assets.first(where: { $0.browser_download_url.pathExtension == "dmg" }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let (data, _) = try await URLSession.shared.data(from: asset.browser_download_url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard asset.digest == "sha256:\(hash)" else { throw CocoaError(.fileReadCorruptFile) }

        let files = FileManager.default
        let app = Bundle.main.bundleURL
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? files.removeItem(at: folder) }
        let dmg = folder.appendingPathComponent("Clicky.dmg")
        let volume = folder.appendingPathComponent("volume")
        let fresh = folder.appendingPathComponent("Clicky.app")
        try data.write(to: dmg)

        let hdiutil = URL(fileURLWithPath: "/usr/bin/hdiutil")
        let attach = try Process.run(hdiutil, arguments: ["attach", dmg.path, "-quiet", "-nobrowse", "-readonly", "-mountpoint", volume.path])
        attach.waitUntilExit()
        defer {
            let detach = try? Process.run(hdiutil, arguments: ["detach", volume.path, "-quiet"])
            detach?.waitUntilExit()
        }
        try files.copyItem(at: volume.appendingPathComponent("Clicky.app"), to: fresh)
        _ = try files.replaceItemAt(app, withItemAt: fresh, options: .usingNewMetadataOnly)

        let reopen = "while kill -0 $0 2>/dev/null; do sleep 0.1; done; open \"$1\""
        let pid = ProcessInfo.processInfo.processIdentifier
        try Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", reopen, "\(pid)", app.path])
    }

    /// The alert runs from the run loop: inside this task it would hold up all other main-actor work, the TV
    /// connection included.
    @discardableResult
    private static func ask(_ title: String, _ text: String, buttons: [String] = []) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { answer in
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let alert = NSAlert()
                    alert.messageText = title
                    alert.informativeText = text
                    for button in buttons { alert.addButton(withTitle: button) }
                    NSApp.activate(ignoringOtherApps: true)
                    let response = alert.runModal()
                    answer.resume(returning: response)
                }
            }
        }
    }
}
