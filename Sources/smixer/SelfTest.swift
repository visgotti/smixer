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
    static func generateTone() -> URL {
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

/// `smixer.app/Contents/MacOS/smixer --rescuetest [rescues]`
///
/// Gets macOS's sound service stuck on purpose and shows that `SoundServiceRescue` frees it.
/// Three quiet players, tapped by the real engine, are ended in the same instant, round after
/// round, while the rescue looks once a second as it does in the app. Sound drops out for a
/// moment at each rescue. Needs quiet around it. Worth running after a macOS update.
enum RescueTest {
    private static let rounds = 100

    static func run() -> Never {
        setlinebuf(stdout) // it can take minutes, and into a file nothing would show until the end
        let wanted = CommandLine.arguments.compactMap(Int.init).first ?? 1
        print("smixer rescue test: until \(wanted) rescue(s), at most \(rounds) rounds")
        // The rescue waits for others to stop, so with music on this would only show that it waits.
        let others = SoundStream.held().filter { !hasEnded($0.pid) }
        guard others.isEmpty else {
            print("  stop what is playing first: \(others.map { "pid \($0.pid)" }.joined(separator: ", "))")
            exit(2)
        }
        let tone = PresetTest.generateTone()

        return MainActor.assumeIsolated {
            let engine = MixerEngine()
            let rescue = SoundServiceRescue()
            let output = CoreAudioSystem.defaultOutputDeviceID
            let rate = sampleRate(of: output)
            var rescued = 0

            for round in 1...rounds where rescued < wanted {
                let players = (0..<3).map { _ in startPlayer(tone) }
                let ids = Set(players.map(\.processIdentifier))
                func endPlayers() { ids.forEach { kill($0, SIGKILL) } }

                // Only a player that is heard through its tap can bring the service into trouble.
                var playing: [AudioProcessInfo] = []
                let started = wait(20) {
                    playing = ((try? AudioProcessMonitor.snapshot()) ?? [])
                        .filter { ids.contains($0.pid) && $0.isPlayingOutput }
                    return playing.count == ids.count
                }
                if started {
                    engine.rebuild(requests: playing.map {
                        .init(key: "\($0.pid)", processObjectIDs: [$0.objectID], gain: 0.5)
                    })
                }
                var heard = Set<pid_t>()
                let tapped = started && wait(20) {
                    for id in ids where engine.drainPeak(forKey: "\(id)") > 0 { heard.insert(id) }
                    return heard == ids
                }
                guard tapped else {
                    print("  round \(round) does not count: \(engine.lastError ?? "a player was not heard")")
                    endPlayers()
                    engine.teardown()
                    continue
                }

                let service = soundServiceID(), pausesBefore = rescue.pauses
                endPlayers()
                let ended = Date()
                var free = false
                while !free && Date().timeIntervalSince(ended) < RescuePolicy.courtesy + 30 {
                    rescue.look()
                    spin(1)
                    free = !SoundStream.held().contains { ids.contains($0.pid) }
                }
                let seconds = String(format: "%.0f", Date().timeIntervalSince(ended))
                engine.teardown()

                guard soundServiceID() == service else {
                    print("  round \(round) does not count: something else restarted the sound service")
                    continue
                }
                guard free else {
                    print("  FAIL: round \(round): still stuck after \(seconds) s and \(rescue.pauses - pausesBefore) pause(s)")
                    exit(1)
                }
                guard sampleRate(of: output) == rate else {
                    print("  FAIL: the output was left at \(sampleRate(of: output)) instead of \(rate)")
                    exit(1)
                }
                if rescue.pauses > pausesBefore {
                    rescued += 1
                    print("  OK: round \(round): the service was stuck, and free again \(seconds) s after the programs ended")
                }
            }

            guard rescued >= wanted else {
                print("  nothing proven: the service got stuck \(rescued) time(s) in \(rounds) rounds")
                exit(2)
            }
            print("  OK: \(rescued) of \(rescued) freed without restarting the service")
            exit(0)
        }
    }

    private static func startPlayer(_ tone: URL) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        process.arguments = ["-v", "0.001", tone.path]
        try? process.run()
        return process
    }

    private static func spin(_ seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static func wait(_ seconds: Double, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return false }
            spin(0.1)
        }
        return true
    }

    private static func sampleRate(of device: AudioObjectID) -> Float64 {
        (try? device.read(caAddress(kAudioDevicePropertyNominalSampleRate), as: Float64.self)) ?? 0
    }

    private static func soundServiceID() -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "coreaudiod"]
        process.standardOutput = pipe
        try? process.run()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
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
