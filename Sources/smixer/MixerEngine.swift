import AudioToolbox
import CoreAudio
import Foundation
import OSLog

/// Applies a per-process gain to macOS audio using public Core Audio APIs.
///
/// How it works, since macOS exposes no per-app volume control directly:
///
///  1. Each app we control gets a *process tap* (`AudioHardwareCreateProcessTap`) created with
///     `CATapMutedWhenTapped`. That silences the app on the real output device and hands us its
///     audio instead.
///  2. All those taps plus the real output device are gathered into one *private aggregate device*,
///     so a single IOProc sees every tapped app as an input stream and the speakers as the output.
///  3. The IOProc multiplies each tap by its gain and sums the result into the output.
///
/// Apps left at 100% are never tapped, so they keep the untouched, zero-latency system path.
final class MixerEngine {
    private static let log = Logger(subsystem: "com.visgotti.smixer", category: "engine")

    /// Aggregate device UIDs use this prefix so strays from a crashed run can be swept up.
    static let aggregateUIDPrefix = "com.visgotti.smixer.aggregate."
    static let tapNamePrefix = "smixer Tap "

    struct Request {
        /// Stable per-app key (usually a bundle ID), shared by all of that app's processes.
        let key: String
        /// Every audio process the app plays through. Chromium and Safari use helpers,
        /// so one app row can cover several processes in a single tap.
        let processObjectIDs: [AudioObjectID]
        let gain: Float
    }

    private struct Tap {
        let objectID: AudioObjectID
        let uid: String
        let key: String
        let processObjectIDs: Set<AudioObjectID>
    }

    private var taps: [Tap] = []
    private var aggregateID = AudioObjectID.unknown
    private var ioProcID: AudioDeviceIOProcID?
    private var running = false

    /// Target gains, one slot per active tap. Written by the UI thread, read by the IOProc.
    /// A `Float` store is atomic on arm64, and the IOProc ramps toward the value it reads,
    /// so a torn-free update mid-buffer is simply a slightly earlier or later ramp.
    private var gains: UnsafeMutablePointer<Float>?
    private var smoothedGains: UnsafeMutablePointer<Float>?

    /// Peak level per tap, plus the mixed output level in the last slot. Written by the
    /// IOProc, drained by the UI for meters and by the self-test for verification.
    private var peaks: UnsafeMutablePointer<Float>?

    /// Maps an app key to its slot in `gains`.
    private(set) var slots: [String: Int] = [:]
    private(set) var lastError: String?

    /// What is currently tapped, per app. The model compares this against what it wants
    /// so a rebuild happens when an app gains or loses an audio process, not just when
    /// the set of controlled apps changes.
    var activeTapSets: [String: Set<AudioObjectID>] {
        Dictionary(uniqueKeysWithValues: taps.map { ($0.key, $0.processObjectIDs) })
    }
    var isActive: Bool { running }

    /// Reads and resets the peak level seen since the last call.
    func drainPeak(forKey key: String) -> Float {
        guard let slot = slots[key], let peaks else { return 0 }
        let value = peaks[slot]
        peaks[slot] = 0
        return value
    }

    func drainOutputPeak() -> Float {
        guard let peaks, !taps.isEmpty else { return 0 }
        let value = peaks[taps.count]
        peaks[taps.count] = 0
        return value
    }

    deinit { teardown() }

    // MARK: - Public control

    /// Live gain update. Cheap: no device rebuild, no glitch.
    func setGain(_ gain: Float, forKey key: String) {
        guard let slot = slots[key], let gains else { return }
        gains[slot] = max(0, min(gain, Self.maximumGain))
    }

    /// Rebuilds the tap set. Only call when the *set of controlled apps* changes,
    /// not when a volume changes.
    func rebuild(requests: [Request]) {
        teardown()
        lastError = nil
        guard !requests.isEmpty else { return }

        do {
            try build(requests: requests)
        } catch {
            lastError = error.localizedDescription
            Self.log.error("rebuild failed: \(error.localizedDescription, privacy: .public)")
            teardown()
        }
    }

    func teardown() {
        if let ioProcID, aggregateID.isValid {
            if running { AudioDeviceStop(aggregateID, ioProcID) }
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        running = false

        if aggregateID.isValid {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = .unknown
        }
        for tap in taps { AudioHardwareDestroyProcessTap(tap.objectID) }
        taps.removeAll()
        slots.removeAll()

        gains?.deallocate()
        gains = nil
        smoothedGains?.deallocate()
        smoothedGains = nil
        peaks?.deallocate()
        peaks = nil
    }

    /// Destroys aggregate devices left behind by a previous run that exited abnormally.
    /// Without this a crash could leave apps muted with no visible cause.
    static func sweepStrayDevices() {
        let devices = (try? AudioObjectID.system.readArray(caAddress(kAudioHardwarePropertyDevices),
                                                          of: AudioObjectID.self)) ?? []
        for device in devices {
            guard let uid = CoreAudioSystem.uid(of: device), uid.hasPrefix(aggregateUIDPrefix) else { continue }
            log.notice("destroying stray aggregate \(uid, privacy: .public)")
            AudioHardwareDestroyAggregateDevice(device)
        }

        let taps = (try? AudioObjectID.system.readArray(caAddress(kAudioHardwarePropertyTapList),
                                                       of: AudioObjectID.self)) ?? []
        for tap in taps {
            guard let description = try? tap.read(caAddress(kAudioTapPropertyDescription),
                                                  as: Unmanaged<CATapDescription>.self) else { continue }
            let name = description.takeRetainedValue().name
            guard name.hasPrefix(tapNamePrefix) else { continue }
            log.notice("destroying stray tap \(name, privacy: .public)")
            AudioHardwareDestroyProcessTap(tap)
        }
    }

    // MARK: - Build

    static let maximumGain: Float = 1.5

    private func build(requests: [Request]) throws {
        let outputDevice = CoreAudioSystem.defaultOutputDeviceID
        guard outputDevice.isValid, let outputUID = CoreAudioSystem.uid(of: outputDevice) else {
            throw CoreAudioError(status: kAudioHardwareBadDeviceError, operation: "locate default output device")
        }

        // 1. A muted-when-tapped stereo tap per controlled process.
        for request in requests where !request.processObjectIDs.isEmpty {
            let description = CATapDescription(stereoMixdownOfProcesses: request.processObjectIDs)
            description.name = Self.tapNamePrefix + UUID().uuidString
            description.uuid = UUID()
            description.muteBehavior = .mutedWhenTapped
            description.isPrivate = true
            description.isExclusive = false

            var tapID = AudioObjectID.unknown
            let status = AudioHardwareCreateProcessTap(description, &tapID)
            guard status == noErr, tapID.isValid else {
                throw CoreAudioError(status: status, operation: "create process tap")
            }
            taps.append(Tap(objectID: tapID,
                            uid: description.uuid.uuidString,
                            key: request.key,
                            processObjectIDs: Set(request.processObjectIDs)))
        }
        guard !taps.isEmpty else { return }

        // 2. One private aggregate device: real output as the clock master, taps as inputs.
        let aggregateUID = Self.aggregateUIDPrefix + UUID().uuidString
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "smixer Output",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: taps.map {
                [kAudioSubTapUIDKey: $0.uid, kAudioSubTapDriftCompensationKey: true]
            }
        ]

        var aggregate = AudioObjectID.unknown
        try caTry("create aggregate device") {
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate)
        }
        aggregateID = aggregate

        // 3. Taps land after any input streams the output device itself owns, so measure
        //    the offset rather than assuming the taps start at buffer zero.
        let inputStreams = try aggregateID.streamChannelCounts(scope: kAudioObjectPropertyScopeInput)
        let outputStreams = try aggregateID.streamChannelCounts(scope: kAudioObjectPropertyScopeOutput)
        guard !outputStreams.isEmpty else {
            throw CoreAudioError(status: kAudioHardwareBadDeviceError, operation: "aggregate has no output stream")
        }
        let tapStreamOffset = max(0, inputStreams.count - taps.count)
        guard inputStreams.count - tapStreamOffset >= taps.count else {
            throw CoreAudioError(status: kAudioHardwareUnspecifiedError, operation: "aggregate is missing tap streams")
        }

        // 4. Gain storage, read from the realtime thread.
        let count = taps.count
        let targets = UnsafeMutablePointer<Float>.allocate(capacity: count)
        let smoothed = UnsafeMutablePointer<Float>.allocate(capacity: count)
        for (index, tap) in taps.enumerated() {
            let gain = max(0, min(requests.first { $0.key == tap.key }?.gain ?? 1, Self.maximumGain))
            targets[index] = gain
            smoothed[index] = gain // start settled: no fade-in on rebuild
            slots[tap.key] = index
        }
        let levels = UnsafeMutablePointer<Float>.allocate(capacity: count + 1)
        levels.initialize(repeating: 0, count: count + 1)
        gains = targets
        smoothedGains = smoothed
        peaks = levels

        // Capture only plain values so the IOProc never touches Swift object memory.
        var procID: AudioDeviceIOProcID?
        try caTry("create IOProc") {
            AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, inputData, _, outputData, _ in
                mixTapsIntoOutput(input: inputData,
                                  output: outputData,
                                  tapCount: count,
                                  streamOffset: tapStreamOffset,
                                  targetGains: targets,
                                  smoothedGains: smoothed,
                                  peaks: levels)
            }
        }
        guard let procID else {
            throw CoreAudioError(status: kAudioHardwareUnspecifiedError, operation: "create IOProc")
        }
        ioProcID = procID

        try caTry("start aggregate device") { AudioDeviceStart(aggregateID, procID) }
        running = true
        Self.log.notice("engine running with \(count, privacy: .public) tap(s)")
    }
}

// MARK: - Realtime render

/// Sums every tap into the output buffer at its current gain.
///
/// Runs on a Core Audio realtime thread: no allocation, no locks, no ARC traffic.
private func mixTapsIntoOutput(input: UnsafePointer<AudioBufferList>,
                               output: UnsafeMutablePointer<AudioBufferList>,
                               tapCount: Int,
                               streamOffset: Int,
                               targetGains: UnsafeMutablePointer<Float>,
                               smoothedGains: UnsafeMutablePointer<Float>,
                               peaks: UnsafeMutablePointer<Float>) {
    let outputList = UnsafeMutableAudioBufferListPointer(output)
    guard outputList.count > 0 else { return }

    // Anything we do not fill must be silence, not the previous cycle's leftovers.
    for index in 0..<outputList.count {
        if let data = outputList[index].mData {
            memset(data, 0, Int(outputList[index].mDataByteSize))
        }
    }

    let outputBuffer = outputList[0]
    guard let outputData = outputBuffer.mData, outputBuffer.mNumberChannels > 0 else { return }
    let outputChannels = Int(outputBuffer.mNumberChannels)
    let outputFrames = Int(outputBuffer.mDataByteSize) / (MemoryLayout<Float>.size * outputChannels)
    guard outputFrames > 0 else { return }
    let out = outputData.assumingMemoryBound(to: Float.self)

    let inputList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))

    for tap in 0..<tapCount {
        let bufferIndex = streamOffset + tap
        guard bufferIndex < inputList.count else { break }
        let buffer = inputList[bufferIndex]
        guard let data = buffer.mData, buffer.mNumberChannels > 0 else { continue }

        let inputChannels = Int(buffer.mNumberChannels)
        let inputFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * inputChannels)
        let frames = min(outputFrames, inputFrames)
        guard frames > 0 else { continue }
        let source = data.assumingMemoryBound(to: Float.self)

        // Ramp across the buffer so slider drags do not produce zipper noise.
        let target = targetGains[tap]
        var gain = smoothedGains[tap]
        let step = (target - gain) / Float(frames)
        let fanOut = min(outputChannels, 2)
        let copyChannels = min(outputChannels, inputChannels)

        var tapPeak: Float = 0
        for frame in 0..<frames {
            gain += step
            let outBase = frame * outputChannels
            if inputChannels == 1 {
                let raw = source[frame]
                tapPeak = max(tapPeak, abs(raw))
                let sample = raw * gain
                for channel in 0..<fanOut { out[outBase + channel] += sample }
            } else {
                let inBase = frame * inputChannels
                for channel in 0..<copyChannels {
                    let raw = source[inBase + channel]
                    tapPeak = max(tapPeak, abs(raw))
                    out[outBase + channel] += raw * gain
                }
            }
        }
        smoothedGains[tap] = target
        peaks[tap] = max(peaks[tap], tapPeak)
    }

    // Gains above 100% and summed taps can exceed full scale; clamp rather than let the
    // hardware wrap into harsh distortion.
    let totalSamples = outputFrames * outputChannels
    var outputPeak: Float = 0
    for index in 0..<totalSamples {
        var sample = out[index]
        if sample > 1 { sample = 1 } else if sample < -1 { sample = -1 }
        out[index] = sample
        outputPeak = max(outputPeak, abs(sample))
    }
    peaks[tapCount] = max(peaks[tapCount], outputPeak)
}
