import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import Foundation

// MARK: - Carbon Global Hotkeys (Control-Option-S to show/speak, Control-Option-. to interrupt voice)

final class HotkeyBridge: @unchecked Sendable {
    static let shared = HotkeyBridge()
    var onToggleSpeak: (() -> Void)?
    var onInterruptVoice: (() -> Void)?
}

private let hotkeyCallback: EventHandlerUPP = { _, eventRef, _ in
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        eventRef,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    if status == noErr {
        let id = hotKeyID.id
        DispatchQueue.main.async {
            if id == 1 {
                HotkeyBridge.shared.onToggleSpeak?()
            } else if id == 2 {
                HotkeyBridge.shared.onInterruptVoice?()
            }
        }
    }
    return noErr
}

final class GlobalHotKey {
    private var toggleRef: EventHotKeyRef?
    private var stopRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    func registerAll() -> (OSStatus, OSStatus) {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            hotkeyCallback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
        guard installStatus == noErr else { return (installStatus, installStatus) }

        let modifiers = UInt32(controlKey | optionKey)
        let sID = EventHotKeyID(signature: 0x534B5956, id: 1) // 'SKYV' Ctrl-Opt-S
        let sStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_S),
            modifiers,
            sID,
            GetApplicationEventTarget(),
            0,
            &toggleRef
        )

        let dotID = EventHotKeyID(signature: 0x534B5956, id: 2) // 'SKYV' Ctrl-Opt-.
        let dotStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_Period),
            modifiers,
            dotID,
            GetApplicationEventTarget(),
            0,
            &stopRef
        )
        return (sStatus, dotStatus)
    }

    func unregister() {
        if let toggleRef {
            UnregisterEventHotKey(toggleRef)
            self.toggleRef = nil
        }
        if let stopRef {
            UnregisterEventHotKey(stopRef)
            self.stopRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    deinit {
        unregister()
    }
}

// MARK: - Hands-Free Voice Barge-In Monitor (only active while companion is speaking)

final class VoiceBargeInMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var monitoring = false
    private var triggered = false
    private var startTime: CFAbsoluteTime = 0
    private var noiseFloor: Float = 0.008
    private var consecutiveSpeechMs: Double = 0
    private var isBuiltInSpeakers = false
    var onInterrupt: (() -> Void)?

    static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestPermission(completion: @escaping @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            completion(granted)
        }
    }

    private static func defaultOutputLooksLikeSpeakers() -> Bool {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr else {
            return false
        }
        var cfName: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &cfName) == noErr,
              let name = cfName?.takeRetainedValue() as String? else {
            return false
        }
        return name.lowercased().contains("speaker")
    }

    func startMonitoring() {
        guard Self.authorizationStatus() == .authorized else { return }
        lock.lock()
        if monitoring {
            lock.unlock()
            return
        }
        monitoring = true
        triggered = false
        startTime = CFAbsoluteTimeGetCurrent()
        noiseFloor = 0.008
        consecutiveSpeechMs = 0
        isBuiltInSpeakers = Self.defaultOutputLooksLikeSpeakers()

        let eng = AVAudioEngine()
        let input = eng.inputNode
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            monitoring = false
            lock.unlock()
            return
        }

        let bufFrames = AVAudioFrameCount(max(256, Int(hwFormat.sampleRate * 0.02))) // ~20ms frames
        input.installTap(onBus: 0, bufferSize: bufFrames, format: hwFormat) { [weak self] buffer, _ in
            self?.processBuffer(buffer)
        }
        do {
            eng.prepare()
            try eng.start()
            self.engine = eng
        } catch {
            input.removeTap(onBus: 0)
            monitoring = false
        }
        lock.unlock()
    }

    func stopMonitoring() {
        lock.lock()
        let eng = self.engine
        self.engine = nil
        self.monitoring = false
        self.triggered = false
        self.consecutiveSpeechMs = 0
        lock.unlock()

        if let eng {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
    }

    private func processBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let n = Int(buffer.frameLength)
        if n <= 0 { return }

        var sumSq: Float = 0
        var zeroCrossings = 0
        var prev = ch[0]
        for i in 0..<n {
            let v = ch[i]
            sumSq += v * v
            if (v >= 0 && prev < 0) || (v < 0 && prev >= 0) {
                zeroCrossings += 1
            }
            prev = v
        }
        let rms = sqrt(sumSq / Float(n))
        let frameMs = (Double(n) / buffer.format.sampleRate) * 1000.0
        let zcrPerSec = Double(zeroCrossings) / (Double(n) / buffer.format.sampleRate)

        var shouldFire = false
        lock.lock()
        if !monitoring || triggered {
            lock.unlock()
            return
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        // Calibrate room noise floor for the first 120ms after audio starts.
        if elapsedMs < 120.0 {
            noiseFloor = noiseFloor * 0.75 + rms * 0.25
            lock.unlock()
            return
        }

        // Speech-band gate: human speech has moderate ZCR (~300 to 6500 Hz) and sustained RMS > 140ms.
        let minAbsRms: Float = isBuiltInSpeakers ? 0.065 : 0.020
        let mult: Float = isBuiltInSpeakers ? 5.0 : 3.6
        let threshold = max(minAbsRms, noiseFloor * mult)
        let speechLikeZCR = zcrPerSec >= 180.0 && zcrPerSec <= 7500.0

        if rms > threshold && speechLikeZCR {
            consecutiveSpeechMs += frameMs
            if consecutiveSpeechMs >= 140.0 {
                triggered = true
                shouldFire = true
            }
        } else {
            consecutiveSpeechMs = max(0, consecutiveSpeechMs - frameMs * 0.7)
            if rms < threshold * 0.75 {
                noiseFloor = noiseFloor * 0.96 + rms * 0.04
            }
        }
        lock.unlock()

        if shouldFire {
            stopMonitoring()
            DispatchQueue.main.async { [weak self] in
                self?.onInterrupt?()
            }
        }
    }
}

// MARK: - SpeakTextView (Return speaks, Shift+Return adds newline, Esc stops/cancels queue)

final class SpeakTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn {
            let hasShift = event.modifierFlags.contains(.shift)
            if !hasShift {
                onSubmit?()
                return
            }
        }
        if event.keyCode == 53 { // Escape
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - API Client (with serialized FIFO request delivery)

struct APIHealth: Sendable {
    let apiReachable: Bool
    let kokoroReachable: Bool
    let kokoroDetail: String
    let queueActive: Bool
    let playing: Bool
    let queueDepth: Int
    let lastError: String?
}

struct SpeakResult: Sendable {
    let ok: Bool
    let message: String
    let mode: String
}

struct StopResult: Sendable {
    let ok: Bool
    let cancelledChunks: Int
    let errorMessage: String?
}

final class VoiceAPIClient: @unchecked Sendable {
    let baseURL: URL
    private let sendQueue = DispatchQueue(label: "local.skydive.voice.serial-send")
    private let epochLock = NSLock()
    private var stopEpoch: Int = 0

    init(baseURLString: String) {
        self.baseURL = URL(string: baseURLString) ?? URL(string: "http://127.0.0.1:8765")!
    }

    private func currentEpoch() -> Int {
        epochLock.lock()
        defer { epochLock.unlock() }
        return stopEpoch
    }

    private func bumpEpoch() -> Int {
        epochLock.lock()
        defer { epochLock.unlock() }
        stopEpoch += 1
        return stopEpoch
    }

    func checkHealth(completion: @escaping @Sendable (APIHealth) -> Void) {
        let url = baseURL.appendingPathComponent("health")
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0

        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error {
                completion(APIHealth(
                    apiReachable: false,
                    kokoroReachable: false,
                    kokoroDetail: "Local API offline (\(error.localizedDescription))",
                    queueActive: false,
                    playing: false,
                    queueDepth: 0,
                    lastError: nil
                ))
                return
            }
            guard
                let http = response as? HTTPURLResponse,
                (200..<300).contains(http.statusCode),
                let data,
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                completion(APIHealth(
                    apiReachable: false,
                    kokoroReachable: false,
                    kokoroDetail: "Local API returned an unexpected response",
                    queueActive: false,
                    playing: false,
                    queueDepth: 0,
                    lastError: nil
                ))
                return
            }

            let kokoro = json["kokoro"] as? [String: Any]
            let reachable = kokoro?["reachable"] as? Bool ?? false
            let detail = kokoro?["detail"] as? String ?? (reachable ? "Kokoro ready" : "Kokoro offline")
            let queue = json["queue"] as? [String: Any]
            let queueActive = queue?["active"] as? Bool ?? false
            let playing = (queue?["playing"] as? Bool) ?? (json["playing"] as? Bool) ?? false
            let queueDepth = queue?["queue_depth"] as? Int ?? 0
            let lastError = queue?["last_error"] as? String
            completion(APIHealth(
                apiReachable: true,
                kokoroReachable: reachable,
                kokoroDetail: detail,
                queueActive: queueActive,
                playing: playing,
                queueDepth: queueDepth,
                lastError: lastError
            ))
        }.resume()
    }

    func speak(
        text: String,
        engine: String,
        voice: String,
        speed: Double,
        cleanMarkdown: Bool,
        incrementalQueue: Bool,
        completion: @escaping @Sendable (SpeakResult) -> Void
    ) {
        let mode = incrementalQueue ? "queue" : "replace"
        let myEpoch = incrementalQueue ? currentEpoch() : bumpEpoch()

        sendQueue.async { [weak self] in
            guard let self else { return }
            if myEpoch != self.currentEpoch() {
                return
            }

            let url = self.baseURL.appendingPathComponent("speak")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = incrementalQueue ? 10.0 : 35.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let body: [String: Any] = [
                "text": text,
                "engine": engine,
                "voice": voice,
                "speed": speed,
                "clean_markdown": cleanMarkdown,
                "mode": mode,
                "chunked": incrementalQueue,
                "play": true,
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            let sem = DispatchSemaphore(value: 0)
            var result = SpeakResult(ok: false, message: "Request cancelled.", mode: mode)

            URLSession.shared.dataTask(with: req) { data, response, error in
                defer { sem.signal() }
                if let error {
                    result = SpeakResult(ok: false, message: "Local API unreachable: \(error.localizedDescription)", mode: mode)
                    return
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 500
                let json = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
                if (200..<300).contains(status), let json, (json["ok"] as? Bool) == true {
                    if mode == "queue" {
                        let skipped = json["skipped_duplicate"] as? Bool ?? false
                        let trimmed = json["prefix_trimmed"] as? Bool ?? false
                        let chunks = json["enqueued_chunks"] as? [String] ?? []
                        let depth = json["queue_depth"] as? Int ?? chunks.count
                        if skipped {
                            result = SpeakResult(ok: true, message: "Skipped duplicate (queue: \(depth))", mode: mode)
                        } else if trimmed {
                            result = SpeakResult(ok: true, message: "Queued new ending (+\(chunks.count), queue: \(depth))", mode: mode)
                        } else {
                            let noun = chunks.count == 1 ? "part" : "parts"
                            result = SpeakResult(ok: true, message: "Queued \(chunks.count) \(noun) (queue: \(depth))", mode: mode)
                        }
                    } else {
                        let usedEngine = json["engine"] as? String ?? engine
                        let latency = json["latency_ms"] as? Int ?? 0
                        result = SpeakResult(ok: true, message: "Spoken via \(usedEngine) (\(latency) ms)", mode: mode)
                    }
                } else {
                    let errMsg = json?["error"] as? String ?? "Speech request failed (HTTP \(status))"
                    result = SpeakResult(ok: false, message: errMsg, mode: mode)
                }
            }.resume()

            sem.wait()
            if myEpoch == self.currentEpoch() {
                completion(result)
            }
        }
    }

    func stop(completion: @escaping @Sendable (StopResult) -> Void) {
        _ = bumpEpoch()
        let url = baseURL.appendingPathComponent("stop")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        req.timeoutInterval = 3.0
        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error {
                completion(StopResult(ok: false, cancelledChunks: 0, errorMessage: "Stop failed: \(error.localizedDescription)"))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 500
            guard (200..<300).contains(status) else {
                completion(StopResult(ok: false, cancelledChunks: 0, errorMessage: "Stop failed (HTTP \(status))"))
                return
            }
            let json = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
            let cancelled = json?["cancelled_chunks"] as? Int ?? 0
            completion(StopResult(ok: true, cancelledChunks: cancelled, errorMessage: nil))
        }.resume()
    }
}

// MARK: - Main Desktop Companion Controller

@MainActor
final class CompanionAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private enum PrefKey {
        static let panelFrame = "panelFrame"
        static let speedIndex = "speedIndex"
        static let engineIndex = "engineIndex"
        static let voiceIndex = "voiceIndex"
        static let cleanMarkdown = "cleanMarkdown"
        static let clipboardHotkey = "clipboardHotkey"
        static let incrementalQueue = "incrementalQueue"
        static let voiceBargeIn = "voiceBargeIn"
    }

    private static let defaultPanelFrame = NSRect(x: 0, y: 0, width: 620, height: 304)
    private static let defaultSpeedIndex = 6 // 1.75x

    private let apiClient: VoiceAPIClient
    private let hotKey = GlobalHotKey()
    private let bargeInMonitor = VoiceBargeInMonitor()
    private let defaults = UserDefaults.standard

    private var statusItem: NSStatusItem!
    private var panel: NSPanel!
    private var textView: SpeakTextView!
    private var enginePopup: NSPopUpButton!
    private var voicePopup: NSPopUpButton!
    private var speedPopup: NSPopUpButton!
    private var incrementalCheckbox: NSButton!
    private var voiceBargeInCheckbox: NSButton!
    private var cleanMarkdownCheckbox: NSButton!
    private var clipboardHotkeyCheckbox: NSButton!
    private var statusBadge: NSTextField!
    private var feedbackLabel: NSTextField!
    private var healthTimer: Timer?
    private var currentPollInterval: TimeInterval = 5.0
    private var lastReportedBackendError: String?

    private let kokoroVoices: [(id: String, label: String)] = [
        ("af_heart", "Heart (US F)"),
        ("af_bella", "Bella (US F)"),
        ("af_nicole", "Nicole (US F)"),
        ("af_sarah", "Sarah (US F)"),
        ("af_sky", "Sky (US F)"),
        ("am_adam", "Adam (US M)"),
        ("am_michael", "Michael (US M)"),
        ("bf_emma", "Emma (UK F)"),
        ("bm_george", "George (UK M)"),
    ]

    private let macosVoices: [(id: String, label: String)] = [
        ("Samantha", "Samantha (macOS)"),
        ("Daniel", "Daniel (macOS UK)"),
        ("Karen", "Karen (macOS AU)"),
        ("Moira", "Moira (macOS IE)"),
    ]

    private let speeds: [(value: Double, label: String)] = [
        (0.9, "0.9x"),
        (1.0, "1.0x"),
        (1.1, "1.1x"),
        (1.2, "1.2x"),
        (1.35, "1.35x"),
        (1.5, "1.5x"),
        (1.75, "1.75x"),
        (2.0, "2x"),
    ]

    override init() {
        let envURL = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_API_URL"] ?? "http://127.0.0.1:8765"
        self.apiClient = VoiceAPIClient(baseURLString: envURL)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupStatusBar()
        setupPanel()
        registerHotKey()
        setupBargeIn()
        refreshHealth()
        scheduleHealthTimer(interval: 5.0)
        showPanel()
    }

    func applicationWillTerminate(_ notification: Notification) {
        savePanelFrame()
        bargeInMonitor.stopMonitoring()
        hotKey.unregister()
        healthTimer?.invalidate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    func windowDidMove(_ notification: Notification) {
        savePanelFrame()
    }

    func windowDidResize(_ notification: Notification) {
        savePanelFrame()
    }

    private func scheduleHealthTimer(interval: TimeInterval) {
        if abs(currentPollInterval - interval) < 0.05 && healthTimer != nil {
            return
        }
        healthTimer?.invalidate()
        currentPollInterval = interval
        healthTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshHealth()
            }
        }
    }

    private func savePanelFrame() {
        guard let panel else { return }
        defaults.set(NSStringFromRect(panel.frame), forKey: PrefKey.panelFrame)
    }

    private func restorePanelFrame() {
        if let savedStr = defaults.string(forKey: PrefKey.panelFrame) {
            let candidate = NSRectFromString(savedStr)
            let isOnAnyScreen = NSScreen.screens.contains { $0.frame.intersects(candidate) }
            if candidate.width >= 400, candidate.height >= 220, isOnAnyScreen {
                panel.setFrame(candidate, display: false)
                return
            }
        }
        panel.setContentSize(Self.defaultPanelFrame.size)
        panel.center()
    }

    private func setupBargeIn() {
        bargeInMonitor.onInterrupt = { [weak self] in
            Task { @MainActor in
                self?.handleVoiceBargeInInterrupt()
            }
        }
        // If user enabled voice barge-in and permission hasn't been asked yet, leave the
        // standard macOS Microphone permission prompt for the user to review.
        if voiceBargeInCheckbox.state == .on {
            let status = VoiceBargeInMonitor.authorizationStatus()
            if status == .notDetermined {
                feedbackLabel.stringValue = "Review the macOS Microphone prompt to enable hands-free voice barge-in."
                VoiceBargeInMonitor.requestPermission { [weak self] granted in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if granted {
                            self.feedbackLabel.stringValue = "Voice barge-in ready: start talking anytime to stop voice (Skydive stays listening)."
                        } else {
                            self.voiceBargeInCheckbox.state = .off
                            self.defaults.set(false, forKey: PrefKey.voiceBargeIn)
                            self.feedbackLabel.stringValue = "Mic access not granted. Use Ctrl-Opt-. or Stop to interrupt voice."
                        }
                    }
                }
            } else if status == .denied || status == .restricted {
                feedbackLabel.stringValue = "Mic permission denied in System Settings. Use Ctrl-Opt-. to interrupt voice."
            }
        }
    }

    private func handleVoiceBargeInInterrupt() {
        apiClient.stop { [weak self] res in
            DispatchQueue.main.async {
                guard let self else { return }
                if res.ok {
                    if res.cancelledChunks > 0 {
                        self.feedbackLabel.stringValue = "Interrupted by your voice (cleared \(res.cancelledChunks) queued; Skydive still listening)."
                    } else {
                        self.feedbackLabel.stringValue = "Interrupted by your voice (Skydive still listening)."
                    }
                } else {
                    self.feedbackLabel.stringValue = res.errorMessage ?? "Voice interrupt failed."
                }
                self.refreshHealth()
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Skydive Voice Companion", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let symbol = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Skydive Voice") {
                symbol.isTemplate = true
                button.image = symbol
            } else {
                button.title = "Voice"
            }
            button.toolTip = "Skydive Voice Companion (⌃⌥S open, ⌃⌥. stop voice)"
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "Show / Hide Companion (⌃⌥S)", action: #selector(togglePanel), keyEquivalent: "")
        menu.addItem(withTitle: "Move to Current Screen", action: #selector(moveToCurrentScreen), keyEquivalent: "")
        menu.addItem(withTitle: "Usage & Idle Evaluator...", action: #selector(openUsageDashboard), keyEquivalent: "")
        menu.addItem(withTitle: "Speak Clipboard Now", action: #selector(speakClipboardNow), keyEquivalent: "")
        menu.addItem(withTitle: "Interrupt Voice Only (⌃⌥.)", action: #selector(stopSpeaking), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Refresh Status", action: #selector(refreshHealthAction), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    private func setupPanel() {
        let frame = Self.defaultPanelFrame
        panel = NSPanel(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "Skydive Voice Companion"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 520, height: 250)
        panel.delegate = self
        restorePanelFrame()

        let content = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
        content.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = content

        let titleLabel = NSTextField(labelWithString: "Paste a Skydive reply and press Return to speak")
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)

        statusBadge = NSTextField(labelWithString: "Checking Kokoro...")
        statusBadge.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        statusBadge.textColor = .secondaryLabelColor
        statusBadge.alignment = .right

        let headerStack = NSStackView(views: [titleLabel, NSView(), statusBadge])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        textView = SpeakTextView()
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = NSFont.systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.autoresizingMask = [.width]
        textView.onSubmit = { [weak self] in
            self?.speakCurrentText()
        }
        textView.onEscape = { [weak self] in
            self?.stopSpeaking()
        }
        scrollView.documentView = textView

        enginePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        enginePopup.addItems(withTitles: ["Kokoro (Local API)", "macOS Voice (Preview)"])
        let savedEngine = defaults.object(forKey: PrefKey.engineIndex) as? Int ?? 0
        if savedEngine >= 0 && savedEngine < enginePopup.numberOfItems {
            enginePopup.selectItem(at: savedEngine)
        }
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)

        voicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        voicePopup.target = self
        voicePopup.action = #selector(voiceChanged)
        populateVoices()
        let savedVoice = defaults.object(forKey: PrefKey.voiceIndex) as? Int ?? 0
        if savedVoice >= 0 && savedVoice < voicePopup.numberOfItems {
            voicePopup.selectItem(at: savedVoice)
        }

        speedPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for item in speeds {
            speedPopup.addItem(withTitle: item.label)
        }
        let savedSpeed = defaults.object(forKey: PrefKey.speedIndex) as? Int ?? Self.defaultSpeedIndex
        if savedSpeed >= 0 && savedSpeed < speeds.count {
            speedPopup.selectItem(at: savedSpeed)
        } else {
            speedPopup.selectItem(at: Self.defaultSpeedIndex)
        }
        speedPopup.target = self
        speedPopup.action = #selector(speedChanged)

        let stopButton = NSButton(title: "Stop", target: self, action: #selector(stopSpeaking))
        let speakButton = NSButton(title: "Speak", target: self, action: #selector(speakButtonPressed))
        speakButton.bezelStyle = .rounded
        speakButton.keyEquivalent = ""

        let controlsStack = NSStackView(views: [enginePopup, voicePopup, speedPopup, NSView(), stopButton, speakButton])
        controlsStack.orientation = .horizontal
        controlsStack.spacing = 8
        controlsStack.alignment = .centerY
        controlsStack.translatesAutoresizingMaskIntoConstraints = false

        incrementalCheckbox = NSButton(checkboxWithTitle: "Incremental queue", target: self, action: #selector(optionsChanged))
        let savedIncremental = defaults.object(forKey: PrefKey.incrementalQueue) as? Bool ?? true
        incrementalCheckbox.state = savedIncremental ? .on : .off
        incrementalCheckbox.toolTip = "Start talking on the first short part and queue later parts in order without cutting off speech."

        voiceBargeInCheckbox = NSButton(checkboxWithTitle: "Voice barge-in", target: self, action: #selector(voiceBargeInToggled))
        let savedBargeIn = defaults.object(forKey: PrefKey.voiceBargeIn) as? Bool ?? false
        voiceBargeInCheckbox.state = savedBargeIn ? .on : .off
        voiceBargeInCheckbox.toolTip = "Stop companion voice and clear queue automatically when you start talking (keeps Skydive listening)."

        cleanMarkdownCheckbox = NSButton(checkboxWithTitle: "Clean markdown", target: self, action: #selector(optionsChanged))
        let savedClean = defaults.object(forKey: PrefKey.cleanMarkdown) as? Bool ?? true
        cleanMarkdownCheckbox.state = savedClean ? .on : .off

        clipboardHotkeyCheckbox = NSButton(checkboxWithTitle: "⌃⌥S speaks clipboard", target: self, action: #selector(optionsChanged))
        let savedClip = defaults.object(forKey: PrefKey.clipboardHotkey) as? Bool ?? false
        clipboardHotkeyCheckbox.state = savedClip ? .on : .off

        let optionsStack = NSStackView(views: [incrementalCheckbox, voiceBargeInCheckbox, cleanMarkdownCheckbox, clipboardHotkeyCheckbox, NSView()])
        optionsStack.orientation = .horizontal
        optionsStack.spacing = 10
        optionsStack.alignment = .centerY
        optionsStack.translatesAutoresizingMaskIntoConstraints = false

        feedbackLabel = NSTextField(labelWithString: "Return: speak/queue | ⌃⌥.: interrupt voice (Skydive stays listening) | Esc: stop")
        feedbackLabel.font = NSFont.systemFont(ofSize: 11)
        feedbackLabel.textColor = .secondaryLabelColor
        feedbackLabel.lineBreakMode = .byTruncatingTail
        feedbackLabel.translatesAutoresizingMaskIntoConstraints = false

        let rootStack = NSStackView(views: [headerStack, scrollView, controlsStack, optionsStack, feedbackLabel])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            rootStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            rootStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            rootStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            headerStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            scrollView.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            controlsStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            optionsStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            feedbackLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
        ])
    }

    private func registerHotKey() {
        HotkeyBridge.shared.onToggleSpeak = { [weak self] in
            Task { @MainActor in
                self?.handleHotKey()
            }
        }
        HotkeyBridge.shared.onInterruptVoice = { [weak self] in
            Task { @MainActor in
                self?.stopSpeaking()
            }
        }
        let (sStatus, dotStatus) = hotKey.registerAll()
        if sStatus != noErr {
            feedbackLabel.stringValue = "Could not register Ctrl-Opt-S (OSStatus \(sStatus)). Use menu bar icon."
        } else if dotStatus != noErr {
            feedbackLabel.stringValue = "Ctrl-Opt-S ready; Ctrl-Opt-. unavailable (OSStatus \(dotStatus))."
        }
    }

    private func handleHotKey() {
        if clipboardHotkeyCheckbox.state == .on {
            if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !clip.isEmpty {
                if !isIncrementalMode() {
                    textView.string = clip
                }
                speakText(clip)
                return
            }
        }
        // Always show and focus the speak box on Control-Option-S (never hide it), so
        // Skydive pressing Control-Option-S while the box is already active never closes it.
        showPanel()
    }

    private func isIncrementalMode() -> Bool {
        incrementalCheckbox.state == .on
    }

    private func isVoiceBargeInEnabled() -> Bool {
        voiceBargeInCheckbox.state == .on
    }

    private func selectedEngine() -> String {
        enginePopup.indexOfSelectedItem == 0 ? "kokoro" : "macos-say"
    }

    private func selectedVoice() -> String {
        let idx = max(0, voicePopup.indexOfSelectedItem)
        if selectedEngine() == "kokoro" {
            return idx < kokoroVoices.count ? kokoroVoices[idx].id : "af_heart"
        }
        return idx < macosVoices.count ? macosVoices[idx].id : "Samantha"
    }

    private func selectedSpeed() -> Double {
        let idx = max(0, speedPopup.indexOfSelectedItem)
        return idx < speeds.count ? speeds[idx].value : 1.75
    }

    private func populateVoices() {
        voicePopup.removeAllItems()
        let items = selectedEngine() == "kokoro" ? kokoroVoices : macosVoices
        for item in items {
            voicePopup.addItem(withTitle: item.label)
        }
    }

    @objc private func engineChanged() {
        defaults.set(enginePopup.indexOfSelectedItem, forKey: PrefKey.engineIndex)
        populateVoices()
        defaults.set(0, forKey: PrefKey.voiceIndex)
    }

    @objc private func voiceChanged() {
        defaults.set(voicePopup.indexOfSelectedItem, forKey: PrefKey.voiceIndex)
    }

    @objc private func speedChanged() {
        defaults.set(speedPopup.indexOfSelectedItem, forKey: PrefKey.speedIndex)
    }

    @objc private func optionsChanged() {
        defaults.set(incrementalCheckbox.state == .on, forKey: PrefKey.incrementalQueue)
        defaults.set(cleanMarkdownCheckbox.state == .on, forKey: PrefKey.cleanMarkdown)
        defaults.set(clipboardHotkeyCheckbox.state == .on, forKey: PrefKey.clipboardHotkey)
    }

    @objc private func voiceBargeInToggled() {
        let wantOn = voiceBargeInCheckbox.state == .on
        defaults.set(wantOn, forKey: PrefKey.voiceBargeIn)
        if !wantOn {
            bargeInMonitor.stopMonitoring()
            feedbackLabel.stringValue = "Voice barge-in off. Use Ctrl-Opt-. or Stop to interrupt voice."
            return
        }
        let status = VoiceBargeInMonitor.authorizationStatus()
        switch status {
        case .authorized:
            feedbackLabel.stringValue = "Voice barge-in on: start talking anytime to stop voice (Skydive stays listening)."
        case .notDetermined:
            feedbackLabel.stringValue = "Review the macOS Microphone prompt to enable hands-free voice barge-in."
            VoiceBargeInMonitor.requestPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.feedbackLabel.stringValue = "Voice barge-in ready: start talking anytime to stop voice."
                    } else {
                        self.voiceBargeInCheckbox.state = .off
                        self.defaults.set(false, forKey: PrefKey.voiceBargeIn)
                        self.feedbackLabel.stringValue = "Mic access not granted. Use Ctrl-Opt-. to interrupt voice."
                    }
                }
            }
        default:
            feedbackLabel.stringValue = "Enable Microphone access for Skydive Voice Companion in System Settings -> Privacy & Security."
        }
    }

    @objc private func togglePanel() {
        if panel.isVisible && NSApp.isActive {
            panel.orderOut(nil)
        } else {
            showPanel()
        }
    }

    @objc private func openUsageDashboard() {
        let usageURL = apiClient.baseURL.appendingPathComponent("usage")
        NSWorkspace.shared.open(usageURL)
    }

    @objc private func moveToCurrentScreen() {
        let mouse = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        if let vf = targetScreen?.visibleFrame {
            let size = panel.frame.size
            let x = vf.midX - size.width / 2
            let y = vf.midY - size.height / 2
            panel.setFrameOrigin(NSPoint(x: x, y: y))
            savePanelFrame()
        }
        showPanel()
    }

    private func showPanel() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        panel.makeFirstResponder(textView)
        if !isIncrementalMode() {
            textView.selectAll(nil)
        }
    }

    @objc private func speakButtonPressed() {
        speakCurrentText()
    }

    @objc private func speakClipboardNow() {
        guard let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clip.isEmpty else {
            feedbackLabel.stringValue = "Clipboard is empty."
            showPanel()
            return
        }
        if !isIncrementalMode() {
            textView.string = clip
        }
        speakText(clip)
    }

    private func speakCurrentText() {
        let raw = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            feedbackLabel.stringValue = "Paste some text first."
            return
        }
        if isIncrementalMode() {
            textView.string = ""
        }
        speakText(raw)
    }

    private func speakText(_ text: String) {
        let engine = selectedEngine()
        let voice = selectedVoice()
        let speed = selectedSpeed()
        let cleanMD = cleanMarkdownCheckbox.state == .on
        let incremental = isIncrementalMode()

        if isVoiceBargeInEnabled() && VoiceBargeInMonitor.authorizationStatus() == .authorized {
            bargeInMonitor.startMonitoring()
        }
        scheduleHealthTimer(interval: 0.4)

        feedbackLabel.stringValue = incremental ? "Queueing part via \(engine)..." : "Speaking via \(engine)..."
        apiClient.speak(
            text: text,
            engine: engine,
            voice: voice,
            speed: speed,
            cleanMarkdown: cleanMD,
            incrementalQueue: incremental
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.feedbackLabel.stringValue = result.message
                if result.ok && result.mode == "replace" {
                    self.textView.selectAll(nil)
                }
                self.refreshHealth()
            }
        }
    }

    @objc private func stopSpeaking() {
        bargeInMonitor.stopMonitoring()
        apiClient.stop { [weak self] res in
            DispatchQueue.main.async {
                guard let self else { return }
                if !res.ok {
                    self.feedbackLabel.stringValue = res.errorMessage ?? "Stop failed."
                } else if res.cancelledChunks > 0 {
                    self.feedbackLabel.stringValue = "Stopped voice (cancelled \(res.cancelledChunks) queued; Skydive still listening)."
                } else {
                    self.feedbackLabel.stringValue = "Stopped voice (Skydive still listening)."
                }
                self.refreshHealth()
            }
        }
    }

    @objc private func refreshHealthAction() {
        refreshHealth()
    }

    private func refreshHealth() {
        apiClient.checkHealth { [weak self] health in
            DispatchQueue.main.async {
                guard let self else { return }
                if !health.apiReachable {
                    self.statusBadge.stringValue = "Local API offline"
                    self.statusBadge.textColor = .systemRed
                    self.bargeInMonitor.stopMonitoring()
                    self.scheduleHealthTimer(interval: 5.0)
                } else if health.kokoroReachable {
                    if health.queueActive && health.queueDepth > 0 {
                        self.statusBadge.stringValue = "Kokoro ready (queue: \(health.queueDepth))"
                    } else {
                        self.statusBadge.stringValue = "Kokoro ready"
                    }
                    self.statusBadge.textColor = .systemGreen

                    if health.playing || health.queueActive {
                        self.scheduleHealthTimer(interval: 0.4)
                        if self.isVoiceBargeInEnabled() && VoiceBargeInMonitor.authorizationStatus() == .authorized {
                            self.bargeInMonitor.startMonitoring()
                        }
                    } else {
                        self.bargeInMonitor.stopMonitoring()
                        self.scheduleHealthTimer(interval: 5.0)
                    }
                } else {
                    self.statusBadge.stringValue = "Kokoro offline (port 8880)"
                    self.statusBadge.textColor = .systemOrange
                    self.bargeInMonitor.stopMonitoring()
                    self.scheduleHealthTimer(interval: 5.0)
                }
                if let err = health.lastError, !err.isEmpty, err != self.lastReportedBackendError {
                    self.lastReportedBackendError = err
                    self.feedbackLabel.stringValue = err
                }
            }
        }
    }
}

// MARK: - Entry Point

func runSelfTest() -> Int32 {
    let hk = GlobalHotKey()
    let (sStatus, dotStatus) = hk.registerAll()
    hk.unregister()
    guard sStatus == noErr, dotStatus == noErr else {
        fputs("FAIL: RegisterEventHotKey returned s=\(sStatus) dot=\(dotStatus)\n", stderr)
        return 1
    }
    print("OK: Carbon global hotkeys Control-Option-S and Control-Option-. registered cleanly (no Accessibility prompt).")
    print("OK: Mic authorization status = \(VoiceBargeInMonitor.authorizationStatus().rawValue)")
    return 0
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTest())
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = CompanionAppDelegate()
    app.delegate = delegate
    app.run()
}
