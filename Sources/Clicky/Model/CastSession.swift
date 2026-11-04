import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Where a file plays: Samsung's DLNA renderer, or the Default Media Receiver on a Google Cast device.
@MainActor
protocol MediaRenderer {
    func load(_ url: URL, title: String, mime: String) async throws
    func play() async throws
    func pause() async throws
    func stop() async throws
    /// The state in UPnP terms (PLAYING, PAUSED_PLAYBACK, STOPPED…), with position and length as H:MM:SS.
    func status() async throws -> (state: String, elapsed: String, duration: String)
    /// Lets go of the TV without stopping what plays there.
    func close()
}

extension UPnPClient: MediaRenderer {
    func status() async throws -> (state: String, elapsed: String, duration: String) {
        let position = try? await position()
        return (try await transportState(), position?.elapsed ?? "", position?.duration ?? "")
    }

    func close() {}
}

/// Plays a local file on the TV: this Mac serves it over HTTP and the TV pulls it, through DLNA on Samsung
/// and Google Cast on Android TV.
@MainActor
final class CastSession: ObservableObject {
    enum State: Equatable {
        case idle, starting, playing, paused, finished
        case failed(String)
    }

    @Published var file: URL?
    @Published private(set) var state: State = .idle
    @Published private(set) var elapsed = ""
    @Published private(set) var duration = ""

    private let server = MediaServer()
    private var renderer: MediaRenderer?
    private var monitor: Task<Void, Never>?
    private var awake: NSObjectProtocol?

    var isActive: Bool { state == .starting || state == .playing || state == .paused }

    func play(on host: String, kind: TVKind) async {
        guard let file else { return }
        guard let mime = DLNA.mime(for: file) else {
            state = .failed("This file type can't be sent. Try MP4 (H.264), MP3 or JPEG.")
            return
        }
        guard let local = LocalNetwork.localAddress(toward: host) else {
            state = .failed("This Mac doesn't seem to be on the TV's network.")
            return
        }
        state = .starting
        do {
            let (port, path) = try await server.serve(file, mime: mime)
            guard let url = URL(string: "http://\(local):\(port)\(path)") else { throw TVError.badResponse("media URL") }
            let renderer: MediaRenderer = kind == .android ? GoogleCastClient(host: host) : UPnPClient(host: host)
            try? await (self.renderer ?? renderer).stop()
            self.renderer = renderer
            try await renderer.load(url, title: file.deletingPathExtension().lastPathComponent, mime: mime)
            try await renderer.play()
            state = .playing
            keepAwake(true)
            watch()
        } catch {
            server.stop()
            renderer?.close()
            renderer = nil
            state = .failed(error.localizedDescription)
        }
    }

    func togglePause() async {
        guard let renderer else { return }
        if state == .playing {
            try? await renderer.pause()
            state = .paused
        } else if state == .paused {
            try? await renderer.play()
            state = .playing
        }
    }

    func stop() async {
        try? await renderer?.stop()
        end(.idle)
    }

    private func watch() {
        monitor?.cancel()
        monitor = Task { [weak self] in
            var stoppedTicks = 0
            var started = false
            let began = Date()
            while !Task.isCancelled {
                try? await Task.sleep(seconds: 2)
                guard let self, let renderer = self.renderer, self.isActive else { return }
                guard let status = try? await renderer.status() else { continue }
                if !status.elapsed.isEmpty {
                    self.elapsed = Self.trim(status.elapsed)
                    self.duration = Self.trim(status.duration)
                }
                switch status.state {
                case "PLAYING": self.state = .playing; stoppedTicks = 0; started = true
                case "PAUSED_PLAYBACK": self.state = .paused; stoppedTicks = 0; started = true
                case "STOPPED", "NO_MEDIA_PRESENT":
                    // The TV reports STOPPED while it buffers; only treat it as the end once playback began.
                    stoppedTicks += 1
                    if stoppedTicks >= 2, started || Date().timeIntervalSince(began) > 30 { self.end(.finished) }
                default: break
                }
            }
        }
    }

    private func end(_ final: State) {
        monitor?.cancel()
        server.stop()
        renderer?.close()
        renderer = nil
        keepAwake(false)
        state = final
        elapsed = ""
        duration = ""
    }

    private func keepAwake(_ on: Bool) {
        if on, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Casting to TV")
        } else if !on, let awake {
            ProcessInfo.processInfo.endActivity(awake)
            self.awake = nil
        }
    }

    private static func trim(_ time: String) -> String {
        time.hasPrefix("0:") ? String(time.dropFirst(2)) : time.hasPrefix("00:") ? String(time.dropFirst(3)) : time
    }
}

enum ImagePrep {
    /// Re-encodes any image (HEIC, oversized, rotated by EXIF) to a JPEG the Frame accepts.
    static func jpeg(from url: URL, maxPixels: Int = 3840, quality: Double = 0.92) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw TVError.badResponse("unreadable image") }
        return try jpeg(from: source, maxPixels: maxPixels, quality: quality)
    }

    static func jpeg(from data: Data, maxPixels: Int, quality: Double = 0.85) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw TVError.badResponse("unreadable image") }
        return try jpeg(from: source, maxPixels: maxPixels, quality: quality)
    }

    private static func jpeg(from source: CGImageSource, maxPixels: Int, quality: Double) throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw TVError.badResponse("unreadable image")
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw TVError.badResponse("JPEG encoder")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw TVError.badResponse("JPEG encoder") }
        return output as Data
    }
}

/// Disk cache for art thumbnails and app icons, per TV.
struct ImageCache {
    static let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.vivekkaushik.clicky/Images", isDirectory: true)

    let folder: URL

    init(tv: String, kind: String) {
        folder = Self.root.appendingPathComponent("\(tv)/\(kind)", isDirectory: true)
    }

    func image(_ key: String) -> NSImage? {
        NSImage(contentsOf: file(key))
    }

    func store(_ data: Data, for key: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file(key), options: .atomic)
    }

    func remove(_ key: String) {
        try? FileManager.default.removeItem(at: file(key))
    }

    private func file(_ key: String) -> URL {
        folder.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_") + ".img")
    }
}
