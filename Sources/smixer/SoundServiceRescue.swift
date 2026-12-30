import CoreAudio
import Darwin
import Foundation
import IOKit.pwr_mgt
import OSLog

/// Frees macOS's sound service when it is stuck on programs that have ended.
///
/// `coreaudiod` runs a sound thread for every playing program. When a tapped program ends,
/// that thread goes on for a moment and files an overload report on every audio cycle, and
/// taking it down waits until all reports have been handled. If a second tapped program ended
/// in the same instant, its thread keeps filing them while its own end waits in the same queue,
/// so neither ever finishes. From then on the service keeps the stream of every program that
/// ends, and grows until the Mac crawls. (macOS 26.3, read from samples of the stuck service.)
///
/// It comes loose when the output device stops for a moment, because then no reports arrive.
/// Removing the taps does not do it, so this is not something the engine could avoid.
@MainActor
final class SoundServiceRescue {
    private nonisolated static let log = Logger(subsystem: "com.visgotti.smixer", category: "rescue")

    private var policy = RescuePolicy()
    private var isPausing = false
    /// How often the output was paused, for the self-test.
    private(set) var pauses = 0

    /// Called once a second. Costs one question to the power manager while all is well.
    func look() {
        guard !isPausing else { return }

        let streams = SoundStream.held()
        let ended = streams.filter { hasEnded($0.pid) }
        let endedIDs = Set(ended.map(\.pid))
        // smixer's own stream only passes on what others play, so it is not somebody listening.
        let othersPlaying = streams.contains { !endedIDs.contains($0.pid) && $0.pid != getpid() }

        guard policy.shouldPause(ended: endedIDs,
                                 othersPlaying: othersPlaying,
                                 now: ProcessInfo.processInfo.systemUptime) else { return }

        // The device answers a rate change in its own time, so never wait for it on the main thread.
        isPausing = true
        pauses += 1
        let devices = Set(ended.map(\.deviceUID))
        Self.log.notice("the sound service still serves \(endedIDs.count, privacy: .public) ended program(s): pausing the output")
        Task.detached(priority: .userInitiated) {
            for device in devices {
                let paused = OutputPause.run(deviceUID: device)
                Self.log.notice("\(paused ? "paused" : "could not pause", privacy: .public) \(device, privacy: .public)")
            }
            await MainActor.run { self.isPausing = false }
        }
    }
}

// MARK: - What the service holds

/// A stream the sound service keeps open for a program.
struct SoundStream: Equatable {
    let pid: pid_t
    let deviceUID: String

    /// The service keeps the Mac awake once per stream and says on whose behalf. That is the
    /// only place an ended program still shows: the audio process list drops it at once.
    static func held() -> [SoundStream] {
        var assertions: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertions) == kIOReturnSuccess,
              let byProcess = assertions?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        return byProcess.values.joined().compactMap(SoundStream.init(assertion:))
    }

    init(pid: pid_t, deviceUID: String) {
        self.pid = pid
        self.deviceUID = deviceUID
    }

    /// The keys are what macOS 26.3 returns; `pmset -g assertions` prints the same ones.
    /// Without them there is nothing to act on, and sound-guard remains.
    init?(assertion: [String: Any]) {
        guard assertion["Process Name"] as? String == "coreaudiod",
              let pid = assertion["AssertionOnBehalfOfPID"] as? Int32,
              let resources = assertion["ResourcesUsed"] as? [String],
              resources.contains("audio-out"),
              let device = resources.first(where: { !$0.hasPrefix("audio-") }) else { return nil }
        self.init(pid: pid, deviceUID: device)
    }
}

/// A zombie counts as ended: it only waits for its parent to collect it.
func hasEnded(_ pid: pid_t) -> Bool {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&query, u_int(query.count), &info, &size, nil, 0) == 0 else { return false }
    return size == 0 || Int32(info.kp_proc.p_stat) == SZOMB
}

// MARK: - When to act

/// Decides when the output is worth pausing. Pure, so its timing can be tested without sound.
struct RescuePolicy {
    /// A healthy service lets go of an ended program within about a second.
    static let patience: TimeInterval = 5
    /// A pause cuts everybody's sound for a moment, so it waits this long for them to stop.
    static let courtesy: TimeInterval = 60

    /// Since when each ended program is known to hold its stream, or since the last pause for it.
    private var heldSince: [pid_t: TimeInterval] = [:]
    /// Those that a pause has not freed.
    private var tried: Set<pid_t> = []

    mutating func shouldPause(ended: Set<pid_t>, othersPlaying: Bool, now: TimeInterval) -> Bool {
        heldSince = heldSince.filter { ended.contains($0.key) }
        for pid in ended where heldSince[pid] == nil { heldSince[pid] = now }
        // A pause that freed some of them is worth another for the rest. One that freed none is not.
        if !tried.isSubset(of: ended) { tried = [] }

        let stuck = heldSince.filter { !tried.contains($0.key) && now - $0.value >= Self.patience }
        guard let oldest = stuck.values.min() else { return false }
        if othersPlaying && now - oldest < Self.courtesy { return false }

        for pid in stuck.keys { heldSince[pid] = now }
        tried.formUnion(stuck.keys)
        return true
    }
}

// MARK: - The pause

/// Stops an output device for a moment by changing its sample rate and changing it back.
/// Programs that play, and smixer's own taps, carry on by themselves afterwards.
enum OutputPause {
    /// False if the device was left alone, because it knows one rate only or did not take another.
    static func run(deviceUID: String) -> Bool {
        guard let device = CoreAudioSystem.device(uid: deviceUID),
              let rate = try? device.read(caAddress(kAudioDevicePropertyNominalSampleRate), as: Float64.self),
              let ranges = try? device.readArray(caAddress(kAudioDevicePropertyAvailableNominalSampleRates),
                                                 of: AudioValueRange.self),
              let other = otherRate(than: rate, in: ranges.map { $0.mMinimum...max($0.mMinimum, $0.mMaximum) })
        else { return false }

        return changeAndBack(from: rate, to: other, hold: 0.2) { setRate($0, of: device) }
    }

    /// One of the two everyday rates if the device has it, else the nearest it offers.
    static func otherRate(than rate: Float64, in ranges: [ClosedRange<Float64>]) -> Float64? {
        let everyday = [48_000, 44_100].first { common in
            common != rate && ranges.contains { $0.contains(common) }
        }
        return everyday ?? ranges.flatMap { [$0.lowerBound, $0.upperBound] }
            .filter { $0 != rate }
            .min { abs($0 - rate) < abs($1 - rate) }
    }

    /// `set` says whether the device is at that rate now. Whatever else goes wrong, the user's
    /// own rate comes back, so that is tried for as long as a device can take to settle.
    static func changeAndBack(from rate: Float64, to other: Float64, hold: TimeInterval,
                              set: (Float64) -> Bool) -> Bool {
        let changed = set(other)
        Thread.sleep(forTimeInterval: hold)
        for _ in 0..<10 {
            if set(rate) { break }
            Thread.sleep(forTimeInterval: hold)
        }
        return changed
    }

    /// The change happens behind the call, so wait until the device reports it.
    private static func setRate(_ rate: Float64, of device: AudioObjectID) -> Bool {
        var address = caAddress(kAudioDevicePropertyNominalSampleRate)
        var value = rate
        guard AudioObjectSetPropertyData(device, &address, 0, nil,
                                         UInt32(MemoryLayout<Float64>.size), &value) == noErr else { return false }
        for _ in 0..<50 {
            if (try? device.read(address, as: Float64.self)) == rate { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }
}
