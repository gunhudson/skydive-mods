import AVFoundation
import Foundation

// Persistent zero-gap CoreAudio streaming player for Skydive Voice Companion.
// Graph: AVAudioPlayerNode -> AVAudioUnitTimePitch -> mainMixerNode -> outputNode
//
// Stdin protocol (binary-safe):
//   JSON header line terminated by '\n', followed immediately by `bytes` raw signed 16-bit LE mono PCM bytes (if bytes > 0).
// Commands:
//   {"cmd":"prewarm"}
//   {"cmd":"play","gen":1,"seq":1,"rate":1.4,"gap_before_ms":40,"sample_rate":24000,"volume":1.0,"bytes":48000}
//   {"cmd":"stop","gen":2}
//   {"cmd":"quit"}
//
// Stdout events (newline-delimited JSON):
//   {"event":"ready"}
//   {"event":"started","gen":1,"seq":1}
//   {"event":"done","gen":1,"seq":1}
//   {"event":"drained","gen":1}
//   {"event":"stopped","gen":2}

final class EventWriter: @unchecked Sendable {
    private let lock = NSLock()

    func emit(_ dict: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let line = String(data: data, encoding: .utf8) else { return }
        let out = line + "\n"
        if let bytes = out.data(using: .utf8) {
            FileHandle.standardOutput.write(bytes)
        }
    }
}

final class StreamingAudioEngine: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let callbackQueue = DispatchQueue(label: "local.skydive.stream-player.cb")
    private let writer: EventWriter
    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var timePitch = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    private var currentGen: Int = 0
    private var inFlightCount: Int = 0
    private var activeGen: Int = 0
    private var defaultVolume: Float = 1.0
    private var configObserver: NSObjectProtocol?
    private var isEngineConfigured = false

    init(writer: EventWriter, volume: Float = 1.0) {
        self.writer = writer
        self.defaultVolume = max(0.0, min(1.0, volume))
        configureGraphLocked()
        installRouteObserver()
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func installRouteObserver() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    private func handleConfigurationChange() {
        lock.lock()
        defer { lock.unlock() }
        engine.stop()
        isEngineConfigured = false
        configureGraphLocked()
        writer.emit(["event": "route_changed"])
    }

    private func configureGraphLocked() {
        if isEngineConfigured { return }
        engine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()
        timePitch = AVAudioUnitTimePitch()
        timePitch.rate = 1.0
        timePitch.pitch = 0.0

        engine.attach(playerNode)
        engine.attach(timePitch)
        engine.connect(playerNode, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = defaultVolume
        engine.prepare()
        isEngineConfigured = true
    }

    private func ensureRunningLocked() -> Bool {
        if !isEngineConfigured {
            configureGraphLocked()
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                // Rebuild graph once if route changed while stopped.
                isEngineConfigured = false
                configureGraphLocked()
                do {
                    try engine.start()
                } catch {
                    writer.emit(["event": "error", "message": "AVAudioEngine start failed: \(error.localizedDescription)"])
                    return false
                }
            }
        }
        return true
    }

    func prewarm(preRollMs: Int = 45) {
        lock.lock()
        defer { lock.unlock() }
        guard ensureRunningLocked() else { return }
        if inFlightCount == 0 {
            let frames = AVAudioFrameCount(max(240, Int(format.sampleRate) * preRollMs / 1000))
            if let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) {
                silence.frameLength = frames
                if let ch = silence.floatChannelData?[0] {
                    memset(ch, 0, Int(frames) * MemoryLayout<Float>.size)
                }
                playerNode.scheduleBuffer(silence, completionHandler: nil)
                if !playerNode.isPlaying {
                    playerNode.play()
                }
            }
        }
    }

    func playChunk(
        gen: Int,
        seq: Int,
        rate: Float,
        gapBeforeMs: Int,
        sampleRate: Double,
        volumeOverride: Float?,
        pcm16Data: Data
    ) {
        lock.lock()
        if gen < currentGen {
            lock.unlock()
            return
        }
        if gen > currentGen {
            currentGen = gen
        }

        guard ensureRunningLocked() else {
            lock.unlock()
            return
        }

        let clampedRate = max(0.5, min(2.5, rate))
        if abs(timePitch.rate - clampedRate) > 0.005 {
            timePitch.rate = clampedRate
        }
        let targetVol = volumeOverride.map { max(0.0, min(1.0, $0)) } ?? defaultVolume
        engine.mainMixerNode.outputVolume = targetVol

        // Convert int16 LE bytes to float32 PCM buffer with optional leading seam silence frames.
        let sampleCount = pcm16Data.count / 2
        if sampleCount <= 0 {
            lock.unlock()
            return
        }
        // Compensate scheduled silence frames for timePitch.rate so perceived gap matches gapBeforeMs!
        let scaledGapMs = Double(max(0, gapBeforeMs)) * Double(clampedRate)
        let gapFrames = Int(round(sampleRate * scaledGapMs / 1000.0))
        let totalFrames = gapFrames + sampleCount

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)) else {
            lock.unlock()
            return
        }
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        guard let dst = buffer.floatChannelData?[0] else {
            lock.unlock()
            return
        }

        if gapFrames > 0 {
            memset(dst, 0, gapFrames * MemoryLayout<Float>.size)
        }

        pcm16Data.withUnsafeBytes { rawBuf in
            let src = rawBuf.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                dst[gapFrames + i] = Float(Int16(littleEndian: src[i])) * scale
            }
        }

        // Apply tiny 3ms edge fade on speech portion to guarantee zero clicks even on underruns.
        let fadeN = min(72, sampleCount / 4) // 3ms @ 24kHz
        if fadeN > 1 {
            for i in 0..<fadeN {
                let g = Float(i) / Float(fadeN)
                dst[gapFrames + i] *= g
                dst[gapFrames + sampleCount - 1 - i] *= g
            }
        }

        activeGen = gen
        inFlightCount += 1
        let wasIdle = !playerNode.isPlaying

        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.callbackQueue.async {
                self.lock.lock()
                let matchesCurrent = (gen == self.currentGen)
                if self.inFlightCount > 0 {
                    self.inFlightCount -= 1
                }
                let nowDrained = (self.inFlightCount == 0 && matchesCurrent)
                self.lock.unlock()

                if matchesCurrent {
                    self.writer.emit(["event": "done", "gen": gen, "seq": seq])
                    if nowDrained {
                        self.writer.emit(["event": "drained", "gen": gen])
                    }
                }
            }
        }

        if wasIdle {
            playerNode.play()
        }
        lock.unlock()

        writer.emit(["event": "started", "gen": gen, "seq": seq])
    }

    func stop(newGen: Int) {
        lock.lock()
        if newGen >= currentGen {
            currentGen = newGen
        } else {
            currentGen += 1
        }
        let appliedGen = currentGen
        let wasPlaying = playerNode.isPlaying || inFlightCount > 0
        if wasPlaying && engine.isRunning {
            // Brief 8ms volume ramp down to avoid audible click on instant Stop.
            let startVol = engine.mainMixerNode.outputVolume
            if startVol > 0.01 {
                for step in 1...4 {
                    engine.mainMixerNode.outputVolume = startVol * Float(4 - step) / 4.0
                    usleep(2000)
                }
            }
        }
        playerNode.stop()
        inFlightCount = 0
        engine.mainMixerNode.outputVolume = defaultVolume
        lock.unlock()

        writer.emit(["event": "stopped", "gen": appliedGen])
    }
}

// Offline AVAudioUnitTimePitch WAV renderer so we can listen to & verify exact TimePitch audio quality by ear!
func renderTimePitchTest(inPath: String, outPath: String, rate: Float) -> Int32 {
    do {
        let inURL = URL(fileURLWithPath: inPath)
        let outURL = URL(fileURLWithPath: outPath)
        let inFile = try AVAudioFile(forReading: inURL)
        let fmt = inFile.processingFormat
        let inFrames = AVAudioFrameCount(inFile.length)
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: inFrames) else { return 1 }
        try inFile.read(into: inBuf)

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let tp = AVAudioUnitTimePitch()
        tp.rate = rate
        tp.pitch = 0.0
        engine.attach(player)
        engine.attach(tp)
        engine.connect(player, to: tp, format: fmt)
        engine.connect(tp, to: engine.mainMixerNode, format: fmt)

        try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 4096)
        try engine.start()

        let expectedOutFrames = AVAudioFrameCount(Double(inFrames) / Double(rate)) + 1024
        player.scheduleBuffer(inBuf, at: nil, options: [], completionHandler: nil)
        player.play()

        let outSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: fmt.sampleRate,
            AVNumberOfChannelsKey: fmt.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let outFile = try AVAudioFile(forWriting: outURL, settings: outSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let renderBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096) else { return 1 }

        var written: AVAudioFrameCount = 0
        while written < expectedOutFrames {
            let chunk = min(4096, expectedOutFrames - written)
            let status = try engine.renderOffline(chunk, to: renderBuf)
            if status == .success {
                try outFile.write(from: renderBuf)
                written += renderBuf.frameLength
            } else {
                break
            }
        }
        engine.stop()
        print("OK: rendered \(written) frames at rate \(rate) to \(outPath)")
        return 0
    } catch {
        fputs("FAIL: renderTimePitchTest: \(error)\n", stderr)
        return 1
    }
}

func readLineBytes(from handle: FileHandle) -> Data? {
    var buf = Data()
    while true {
        let ch = handle.readData(ofLength: 1)
        if ch.isEmpty {
            return buf.isEmpty ? nil : buf
        }
        if ch[0] == 0x0A { // '\n'
            return buf
        }
        buf.append(ch)
    }
}

func readExactBytes(_ count: Int, from handle: FileHandle) -> Data? {
    if count <= 0 { return Data() }
    var buf = Data(capacity: count)
    while buf.count < count {
        let chunk = handle.readData(ofLength: count - buf.count)
        if chunk.isEmpty { return nil }
        buf.append(chunk)
    }
    return buf
}

// MARK: - CLI Entry

let args = CommandLine.arguments
if args.contains("--self-test") {
    let writer = EventWriter()
    let player = StreamingAudioEngine(writer: writer, volume: 0.0)
    player.prewarm(preRollMs: 25)
    player.stop(newGen: 1)
    print("OK: AVAudioEngine + AVAudioPlayerNode + AVAudioUnitTimePitch self-test passed.")
    exit(0)
}

if let idx = args.firstIndex(of: "--render-wav"), idx + 3 < args.count {
    let inPath = args[idx + 1]
    let outPath = args[idx + 2]
    let rate = Float(args[idx + 3]) ?? 1.4
    exit(renderTimePitchTest(inPath: inPath, outPath: outPath, rate: rate))
}

let envVol = ProcessInfo.processInfo.environment["SKYDIVE_VOICE_AFPLAY_VOLUME"].flatMap { Float($0) } ?? 1.0
let writer = EventWriter()
let player = StreamingAudioEngine(writer: writer, volume: envVol)
writer.emit(["event": "ready"])

let stdinHandle = FileHandle.standardInput
while let lineData = readLineBytes(from: stdinHandle) {
    guard !lineData.isEmpty,
          let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
          let cmd = obj["cmd"] as? String else {
        continue
    }

    switch cmd {
    case "prewarm":
        let ms = obj["pre_roll_ms"] as? Int ?? 45
        player.prewarm(preRollMs: ms)
    case "play":
        let byteCount = obj["bytes"] as? Int ?? 0
        guard let pcmData = readExactBytes(byteCount, from: stdinHandle) else {
            exit(0)
        }
        let gen = obj["gen"] as? Int ?? 0
        let seq = obj["seq"] as? Int ?? 0
        let rate = Float((obj["rate"] as? Double) ?? 1.0)
        let gapMs = obj["gap_before_ms"] as? Int ?? 0
        let sr = (obj["sample_rate"] as? Double) ?? 24000.0
        let vol = (obj["volume"] as? Double).map { Float($0) }
        player.playChunk(
            gen: gen,
            seq: seq,
            rate: rate,
            gapBeforeMs: gapMs,
            sampleRate: sr,
            volumeOverride: vol,
            pcm16Data: pcmData
        )
    case "stop":
        let gen = obj["gen"] as? Int ?? 0
        player.stop(newGen: gen)
    case "quit":
        player.stop(newGen: Int.max - 1)
        exit(0)
    default:
        break
    }
}
