import CoreAudio
import Foundation

/// `smixer.app/Contents/MacOS/smixer --selftest [gain] [seconds]`
///
/// Exercises the whole audio path headlessly: process enumeration, tap creation
/// (which is what triggers the system-audio permission prompt), aggregate device
/// construction and the realtime mix. Play something first to hear it work.
enum SelfTest {
    static func run() {
        let arguments = CommandLine.arguments
        let gain = arguments.dropFirst().compactMap(Float.init).first ?? 0.25
        let seconds = arguments.dropFirst().compactMap(Double.init).dropFirst().first ?? 6

        print("smixer self-test")
        print("  macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

        let outputDevice = CoreAudioSystem.defaultOutputDeviceID
        print("  output device: \(CoreAudioSystem.name(of: outputDevice) ?? "none") "
              + "[\(CoreAudioSystem.uid(of: outputDevice) ?? "no uid")]")

        let processes: [AudioProcessInfo]
        do {
            processes = try AudioProcessMonitor.snapshot()
        } catch {
            print("  FAIL: could not read the audio process list: \(error.localizedDescription)")
            exit(1)
        }
        print("  \(processes.count) audio process(es) known to the HAL")

        let openApps = AudioProcessMonitor.openApplications()
        print("  \(openApps.count) open app(s) that can be pre-set:")
        for app in openApps.sorted(by: { $0.name < $1.name }) {
            let live = processes.contains { $0.owner.key == app.key }
            let audible = processes.contains { $0.owner.key == app.key && $0.isPlayingOutput }
            let state = audible ? "playing" : (live ? "has audio stream" : "idle")
            print("    \(app.name)  [\(app.key)]  \(state)")
        }

        let playing = processes.filter(\.isPlayingOutput)
        for process in playing {
            print("    audible process: \(process.owner.name)  pid=\(process.pid)  key=\(process.owner.key)")
        }

        guard let target = playing.first ?? processes.first else {
            print("  FAIL: no audio processes at all")
            exit(1)
        }
        if playing.isEmpty {
            print("  note: nothing is playing; tapping \(target.owner.name) only proves permissions")
        }

        // Tap every process the app plays through, exactly as the app itself does.
        let siblings = processes.filter { $0.owner.key == target.owner.key }.map(\.objectID)
        let engine = MixerEngine()
        print("  tapping \(target.owner.name) (\(siblings.count) process(es)) at \(Int(gain * 100))% for \(seconds)s...")
        engine.rebuild(requests: [.init(key: target.owner.key, processObjectIDs: siblings, gain: gain)])

        if let error = engine.lastError {
            print("  FAIL: \(error)")
            print("  If this mentions permissions, grant smixer access under")
            print("  System Settings > Privacy & Security > Screen & System Audio Recording.")
            engine.teardown()
            exit(1)
        }
        guard engine.isActive else {
            print("  FAIL: engine did not start")
            engine.teardown()
            exit(1)
        }

        print("  OK: engine running (tap + aggregate device live)")

        // Levels prove audio is genuinely flowing through the mix rather than the
        // tap muting the app and our IOProc emitting silence.
        var inputPeak: Float = 0
        var outputPeak: Float = 0
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            inputPeak = max(inputPeak, engine.drainPeak(forKey: target.owner.key))
            outputPeak = max(outputPeak, engine.drainOutputPeak())
        }

        engine.teardown()
        print("  peak in:  \(String(format: "%.4f", inputPeak))")
        print("  peak out: \(String(format: "%.4f", outputPeak)) (expected ~ in x \(gain))")

        if inputPeak <= 0.0001 {
            print("  WARN: the tapped app produced no signal - was it actually playing?")
        } else if gain == 0 {
            if outputPeak < 0.0001 {
                print("  OK: muted app is silent")
            } else {
                print("  FAIL: muted app still produced output")
                exit(1)
            }
        } else {
            let ratio = outputPeak / (inputPeak * gain)
            if ratio > 0.7 && ratio < 1.4 {
                print("  OK: output tracks input at the requested gain")
            } else {
                print("  FAIL: output level does not match the requested gain")
                exit(1)
            }
        }

        print("  OK: torn down cleanly")
        exit(0)
    }
}

/// `smixer.app/Contents/MacOS/smixer --presettest`
///
/// Drives the real `MixerModel` to prove the "set it now, it applies later" path:
/// an app is adjusted, stops making sound entirely, and is then re-tapped at the
/// remembered volume the moment it plays again, with no further user action.
enum PresetTest {
    static func run() -> Never {
        print("smixer pre-set test")
        let tone = generateTone()
        var player: Process?

        func startTone() {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            process.arguments = [tone.path]
            try? process.run()
            player = process
        }
        func stopTone() {
            player?.terminate()
            player = nil
        }
        defer { stopTone() }

        return MainActor.assumeIsolated {
            let model = MixerModel.shared
            model.startMetering()

            @MainActor func entry(named fragment: String) -> MixerModel.Entry? {
                model.entries.first { $0.id.localizedCaseInsensitiveContains(fragment) }
            }
            @MainActor func wait(_ label: String, seconds: Double = 12, until condition: @MainActor () -> Bool) {
                let deadline = Date().addingTimeInterval(seconds)
                while Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                    if condition() { print("  OK: \(label)"); return }
                }
                print("  FAIL: timed out waiting for \(label)")
                stopTone()
                exit(1)
            }

            // 1. A fresh audio source shows up once it makes a sound.
            startTone()
            wait("afplay appeared as an audio source") { entry(named: "afplay") != nil }
            guard let discovered = entry(named: "afplay") else { exit(1) }
            print("  key: \(discovered.id)")

            // 2. Adjusting it routes it through the mixer.
            model.setVolume(0.3, for: discovered)
            wait("tapped after adjustment") { model.activeTapKeys.contains(discovered.id) }
            wait("audio flowing through the mixer") { (model.levels[discovered.id] ?? 0) > 0.001 }

            // 3. It goes silent and loses its audio process, so the setting is pending.
            stopTone()
            wait("became pending once it stopped playing") {
                entry(named: "afplay").map(\.isPending) ?? false
            }
            print("  volume still remembered: \(Int((entry(named: "afplay")?.volume ?? 0) * 100))%")

            // 4. The whole point: it plays again and is re-tapped automatically.
            startTone()
            wait("re-tapped automatically on playback") { model.activeTapKeys.contains(discovered.id) }
            wait("audio flowing again at the remembered volume") {
                (model.levels[discovered.id] ?? 0) > 0.001
            }
            guard let final = entry(named: "afplay"), abs(final.volume - 0.3) < 0.01 else {
                print("  FAIL: remembered volume was lost")
                stopTone()
                exit(1)
            }

            stopTone()
            model.reset(final)
            model.shutDown()
            print("  OK: pre-set volume survived silence and re-applied on playback")
            exit(0)
        }
    }

    /// A plain 30s 440 Hz WAV, so the test has a deterministic signal to measure.
    private static func generateTone() -> URL {
        let sampleRate = 44_100, seconds = 30, channels = 1, bitsPerSample = 16
        let frames = sampleRate * seconds
        let dataBytes = frames * channels * bitsPerSample / 8

        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }

        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1))
        append(UInt16(channels)); append(UInt32(sampleRate))
        append(UInt32(sampleRate * channels * bitsPerSample / 8))
        append(UInt16(channels * bitsPerSample / 8)); append(UInt16(bitsPerSample))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(dataBytes))

        for frame in 0..<frames {
            let value = sin(2 * .pi * 440 * Double(frame) / Double(sampleRate)) * 0.5
            append(Int16(value * Double(Int16.max)))
        }

        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("smixer-tone.wav")
        try? data.write(to: url)
        return url
    }
}

/// `smixer.app/Contents/MacOS/smixer --dump`
/// Lists every audio process the HAL reports, with the app key it resolves to and
/// whether its process is still alive.
enum ProcessDump {
    static func run() -> Never {
        guard let processes = try? AudioProcessMonitor.snapshot() else { exit(1) }
        func pad(_ text: String, _ width: Int) -> String {
            text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
        }
        for process in processes.sorted(by: { $0.owner.name < $1.owner.name }) {
            let alive = kill(process.pid, 0) == 0 || errno == EPERM
            print(pad(process.owner.name, 28)
                  + pad("pid=\(process.pid)", 12)
                  + pad(process.isPlayingOutput ? "playing" : "silent", 9)
                  + pad(alive ? "alive" : "DEAD", 6)
                  + "key=\(process.owner.key)")
        }
        exit(0)
    }
}
