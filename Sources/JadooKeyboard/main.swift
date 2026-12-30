import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import ServiceManagement

// MARK: - Settings

/// Volume the system output is forced to while notes play (0.0–1.0).
let forcedVolume: Float = 0.80
/// How long after the last note finishes before the user's volume is put back.
let idleGap: Double = Double(ProcessInfo.processInfo.environment["TT_IDLE_GAP"] ?? "") ?? 0.5
/// Jadoo shows up each time the full set of notes has been played this many times.
let roundsPerVisit = 2
/// How often we check the keyboard (seconds).
let pollInterval: TimeInterval = 0.02

// MARK: - Track loading

/// Finds track.mp3 in the app bundle, or Resources/track.mp3 when run via `swift run`.
/// TT_TRACK=/path/to/file overrides both.
func trackURL() -> URL? {
    if let override = ProcessInfo.processInfo.environment["TT_TRACK"] {
        return URL(fileURLWithPath: override)
    }
    if let url = Bundle.main.url(forResource: "track", withExtension: "mp3") { return url }
    let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Resources/track.mp3")
    return FileManager.default.fileExists(atPath: local.path) ? local : nil
}

// MARK: - System volume (CoreAudio)

/// Reads/writes the default output device's main volume and mute state.
/// AVAudioPlayer volume is relative to the system volume, so to get a fixed
/// level regardless of what the user set, we drive the system volume itself.
enum SystemVolume {
    private static func outputDevice() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return status == noErr && id != 0 ? id : nil
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static var volume: Float? {
        get {
            guard let dev = outputDevice() else { return nil }
            var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
            var value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr ? value : nil
        }
        set {
            guard let dev = outputDevice(), var value = newValue else { return }
            var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
            AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        }
    }

    static var muted: Bool? {
        get {
            guard let dev = outputDevice() else { return nil }
            var addr = address(kAudioDevicePropertyMute)
            guard AudioObjectHasProperty(dev, &addr) else { return nil }
            var value = UInt32(0)
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr ? value != 0 : nil
        }
        set {
            guard let dev = outputDevice(), let newValue else { return }
            var addr = address(kAudioDevicePropertyMute)
            guard AudioObjectHasProperty(dev, &addr) else { return }
            var value = UInt32(newValue ? 1 : 0)
            AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        }
    }
}

// MARK: - Typing DJ

/// The clip's notes as (start, end) seconds. Each key press plays the next one.
/// Boundaries found from the pitch changes in Jadoo_cleaned.mp3; the last note
/// runs to the end of the file.
let notes: [(start: TimeInterval, end: TimeInterval)] = [
    (0.00, 0.43),
    (0.46, 0.79),
    (0.79, 1.18),
    (1.18, .infinity),
]

let debug = ProcessInfo.processInfo.environment["TT_DEBUG"] == "1"

/// Plays the next note of the clip on every key press, cycling through them.
/// Reads the system's key-down counter, which needs no Accessibility /
/// Input Monitoring permission — no prompts, nothing to approve.
final class TypingDJ {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let noteBuffers: [AVAudioPCMBuffer]
    private var timer: Timer?
    private(set) var enabled = true
    private var lastKeyCount: UInt32?
    private var nextNote = 0
    /// Full rounds of the notes played since Jadoo's last visit.
    private var rounds = 0
    /// Called as the last note of every `roundsPerVisit`-th round starts.
    var onRoundsComplete: (() -> Void)?
    /// When the note that's playing finishes.
    private var noteEndsAt: TimeInterval = -.infinity

    /// True from a key press until its note is done and idleGap has passed.
    private var sessionActive = false
    /// The user's own volume/mute, saved when a session starts and put back when it ends.
    private var savedVolume: Float?
    private var savedMute: Bool?

    init(url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard let whole = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw NSError(domain: "JadooKeyboard", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't allocate audio buffer"])
        }
        try file.read(into: whole)
        noteBuffers = notes.compactMap { TypingDJ.slice(whole, from: $0.start, to: $0.end) }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    /// Copies [from, to) seconds of `buf` into its own buffer, with a short fade
    /// in/out so cutting between notes doesn't click.
    private static func slice(_ buf: AVAudioPCMBuffer, from: TimeInterval, to: TimeInterval) -> AVAudioPCMBuffer? {
        let rate = buf.format.sampleRate
        let first = min(Int(from * rate), Int(buf.frameLength))
        let last = to.isFinite ? min(Int(to * rate), Int(buf.frameLength)) : Int(buf.frameLength)
        let count = last - first
        guard count > 0, let out = AVAudioPCMBuffer(pcmFormat: buf.format, frameCapacity: AVAudioFrameCount(count)),
              let src = buf.floatChannelData, let dst = out.floatChannelData else { return nil }
        out.frameLength = AVAudioFrameCount(count)
        let fade = min(Int(0.005 * rate), count / 2)
        for ch in 0..<Int(buf.format.channelCount) {
            for i in 0..<count {
                var g: Float = 1
                if i < fade { g = Float(i) / Float(fade) }
                else if i >= count - fade { g = Float(count - 1 - i) / Float(fade) }
                dst[ch][i] = src[ch][first + i] * g
            }
        }
        return out
    }

    func start() {
        timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        if !on { stopMusic() }
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let count = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
        let presses = lastKeyCount.map { count &- $0 } ?? 0
        lastKeyCount = count

        if presses > 0 && enabled {
            if debug { print(String(format: "%.3f", now), "presses:", presses, "-> note", nextNote + 1) }
            playNextNote(now: now)
        }

        if sessionActive {
            if now >= noteEndsAt + idleGap {
                endSession()
            } else {
                enforceVolume()
            }
        }
    }

    private func playNextNote(now: TimeInterval) {
        guard !noteBuffers.isEmpty else { return }
        if !sessionActive {
            sessionActive = true
            savedVolume = SystemVolume.volume
            savedMute = SystemVolume.muted
        }
        enforceVolume()

        let buf = noteBuffers[nextNote]
        nextNote = (nextNote + 1) % noteBuffers.count

        if !engine.isRunning { try? engine.start() }
        node.stop()   // cut off the previous note
        node.scheduleBuffer(buf, at: nil, options: [])
        node.play()
        noteEndsAt = now + Double(buf.frameLength) / buf.format.sampleRate

        if nextNote == 0 {
            rounds += 1
            if rounds == roundsPerVisit {
                rounds = 0
                onRoundsComplete?()
            }
        }
    }

    /// Runs every tick during a session, so turning it down or muting mid-typing doesn't stick.
    private func enforceVolume() {
        if SystemVolume.muted == true { SystemVolume.muted = false }
        if let v = SystemVolume.volume, abs(v - forcedVolume) > 0.01 { SystemVolume.volume = forcedVolume }
    }

    /// Typing stopped: put the user's volume back.
    private func endSession() {
        sessionActive = false
        restoreVolume()
    }

    func stopMusic() {
        node.stop()
        noteEndsAt = -.infinity
        if sessionActive { endSession() }
    }

    func restoreVolume() {
        if let v = savedVolume { SystemVolume.volume = v }
        if let m = savedMute { SystemVolume.muted = m }
        savedVolume = nil
        savedMute = nil
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var dj: TypingDJ!
    private var peeker: Peeker!
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let url = trackURL() else {
            fail("track.mp3 not found", "Put track.mp3 in the Resources folder and rebuild.")
            return
        }
        do {
            dj = try TypingDJ(url: url)
        } catch {
            fail("Couldn't open \(url.lastPathComponent)", error.localizedDescription)
            return
        }
        guard let jadoo = loadJadoo() else {
            fail("jadoo.png not found", "Put jadoo.png in the Resources folder and rebuild.")
            return
        }
        peeker = Peeker(image: jadoo)
        dj.onRoundsComplete = { [weak self] in self?.peeker.peek() }
        dj.start()
        handleTerminationSignals()

        // Stealth by default: no menu bar icon. Set TT_SHOW_ICON=1 to show it.
        if ProcessInfo.processInfo.environment["TT_SHOW_ICON"] == "1" {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem.button?.title = "♪"
            rebuildMenu()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        dj?.stopMusic()
    }

    /// `pkill JadooKeyboard` sends SIGTERM, which skips applicationWillTerminate —
    /// catch it so the victim's original volume is put back on the way out.
    private func handleTerminationSignals() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                self?.dj?.stopMusic()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func fail(_ title: String, _ info: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func rebuildMenu() {
        guard statusItem != nil else { return }
        let menu = NSMenu()
        let toggle = menu.addItem(withTitle: dj.enabled ? "Pause" : "Resume",
                                  action: #selector(togglePause), keyEquivalent: "")
        toggle.target = self

        let login = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off

        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    @objc private func togglePause() {
        dj.setEnabled(!dj.enabled)
        rebuildMenu()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change login item"
            alert.informativeText = "\(error.localizedDescription)\n\nThis only works when running the bundled .app (scripts/build-app.sh)."
            alert.runModal()
        }
        rebuildMenu()
    }
}

/// Holds a per-user lock for as long as the app runs, so a second copy can't
/// bring a second Jadoo. The system releases it on exit, even after a crash.
func isOnlyInstance() -> Bool {
    let path = NSTemporaryDirectory() + "jadoo-keyboard.lock"
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return true }
    return flock(fd, LOCK_EX | LOCK_NB) == 0
}

guard isOnlyInstance() else { exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // no Dock icon
app.run()
