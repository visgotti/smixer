import AppKit
import Combine
import CoreAudio
import Foundation

@MainActor
final class MixerModel: ObservableObject {

    struct Entry: Identifiable {
        let identity: AppIdentity
        /// The audio processes this app currently plays through. Empty until the app
        /// opens an audio stream, which is why a volume set now applies later.
        let processObjectIDs: [AudioObjectID]
        let isPlayingOutput: Bool
        var volume: Float
        var isMuted: Bool

        var id: String { identity.key }
        var name: String { identity.name }
        var icon: NSImage? { identity.icon }
        /// An app is only tapped once it differs from the system default, so untouched
        /// apps keep the native, zero-latency audio path.
        var isControlled: Bool { isMuted || abs(volume - 1) > 0.005 }
        var effectiveGain: Float { isMuted ? 0 : volume }
        /// Adjusted, but with no audio stream to tap yet: the setting is stored and will
        /// be applied the moment the app starts playing.
        var isPending: Bool { isControlled && processObjectIDs.isEmpty }
    }

    private struct StoredSetting: Codable {
        var volume: Float
        var isMuted: Bool
        /// Remembered so an adjusted app still gets a row after smixer restarts,
        /// even if that app is not running yet.
        var name: String?

        var isControlled: Bool { isMuted || abs(volume - 1) > 0.005 }
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var outputDeviceName = ""
    @Published private(set) var errorMessage: String?
    /// Live peak level per tapped app, only updated while the panel is on screen.
    @Published private(set) var levels: [String: Float] = [:]

    let maximumVolume = MixerEngine.maximumGain

    static let shared = MixerModel()

    private let engine = MixerEngine()
    private let rescue = SoundServiceRescue()
    private var settings: [String: StoredSetting] = [:]
    private var lastPlaying: [String: Date] = [:]
    /// Last identity seen for each key, so an adjusted app keeps its name and icon
    /// during the gaps when it has no audio process at all.
    private var knownIdentities: [String: AppIdentity] = [:]
    /// The tap set the engine last tried to build. If that attempt failed (no audio
    /// permission, say) the engine reports no taps, and without this the once-a-second
    /// refresh would retry the same doomed rebuild forever.
    private var lastAttemptedTapSet: [String: Set<AudioObjectID>] = [:]
    private var refreshTimer: Timer?
    private var meterTimer: Timer?
    private var rebuildTask: Task<Void, Never>?
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?

    /// Keeps a paused app on screen long enough to still adjust it.
    private let idleGracePeriod: TimeInterval = 120

    private static let settingsDefaultsKey = "AppVolumeSettings"

    init() {
        loadSettings()
        MixerEngine.sweepStrayDevices()
        observeDefaultOutputDevice()
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// Metering costs a 20 Hz timer, so it only runs while the panel is visible.
    func startMetering() {
        guard meterTimer == nil else { return }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleLevels() }
        }
    }

    func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
        levels = [:]
    }

    private func sampleLevels() {
        var next: [String: Float] = [:]
        for entry in entries where entry.isControlled {
            let peak = engine.drainPeak(forKey: entry.id)
            // Decay the old value so the meter falls smoothly instead of flickering.
            next[entry.id] = max(peak, (levels[entry.id] ?? 0) * 0.75)
        }
        levels = next
    }

    func shutDown() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        meterTimer?.invalidate()
        meterTimer = nil
        rebuildTask?.cancel()
        if let listener = defaultDeviceListener {
            var address = caAddress(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(.system, &address, DispatchQueue.main, listener)
        }
        // Destroying the taps is what un-mutes every controlled app; never skip it.
        engine.teardown()
    }

    // MARK: - User actions

    func setVolume(_ volume: Float, for entry: Entry) {
        update(entry) { $0.volume = max(0, min(volume, self.maximumVolume)) }
    }

    func toggleMute(_ entry: Entry) {
        update(entry) { $0.isMuted.toggle() }
    }

    func reset(_ entry: Entry) {
        update(entry) { $0.volume = 1; $0.isMuted = false }
    }

    func resetAll() {
        for index in entries.indices {
            entries[index].volume = 1
            entries[index].isMuted = false
            settings.removeValue(forKey: entries[index].id)
        }
        saveSettings()
        scheduleRebuild()
    }

    var hasAdjustments: Bool { entries.contains(where: \.isControlled) }

    /// Apps currently routed through the mixer, i.e. those with a live tap.
    var activeTapKeys: Set<String> { Set(engine.activeTapSets.keys) }

    private func update(_ entry: Entry, _ change: (inout Entry) -> Void) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        let wasControlled = entries[index].isControlled
        change(&entries[index])
        let updated = entries[index]

        settings[updated.id] = StoredSetting(volume: updated.volume,
                                             isMuted: updated.isMuted,
                                             name: updated.name)
        saveSettings()

        // A live gain write is glitch-free; only entering or leaving the tapped set
        // needs the aggregate device rebuilt.
        engine.setGain(updated.effectiveGain, forKey: updated.id)
        if wasControlled != updated.isControlled {
            scheduleRebuild()
        }
    }

    // MARK: - Refresh

    func refresh() {
        rescue.look()

        outputDeviceName = CoreAudioSystem.name(of: CoreAudioSystem.defaultOutputDeviceID) ?? "Unknown output"

        let processes: [AudioProcessInfo]
        do {
            processes = try AudioProcessMonitor.snapshot()
        } catch {
            errorMessage = "Could not read the audio process list: \(error.localizedDescription)"
            return
        }

        // Several processes can belong to one app (browser and Electron helpers), so
        // collapse them onto the app the user recognises.
        var processesByKey: [String: [AudioProcessInfo]] = [:]
        for process in processes {
            processesByKey[process.owner.key, default: []].append(process)
        }

        let now = Date()
        for (key, group) in processesByKey where group.contains(where: \.isPlayingOutput) {
            lastPlaying[key] = now
        }

        // Every open app gets a row so its volume can be set before it makes a sound.
        // Their names and icons win over anything inferred from a helper process.
        let openApps = AudioProcessMonitor.openApplications()
        let openKeys = Set(openApps.map(\.key))
        var identities: [String: AppIdentity] = [:]
        for app in openApps { identities[app.key] = app }
        for process in processes where identities[process.owner.key] == nil {
            identities[process.owner.key] = process.owner
        }
        knownIdentities.merge(identities) { _, new in new }

        // An adjusted app that is neither open nor currently playing would otherwise
        // lose its row, leaving the stored setting as invisible state with no way to
        // see or undo it. Fall back to the last identity seen, then to the stored name.
        for (key, stored) in settings where stored.isControlled && identities[key] == nil {
            if let known = knownIdentities[key] {
                identities[key] = known
            } else if let name = stored.name {
                identities[key] = AppIdentity(key: key,
                                              name: name,
                                              icon: AudioProcessMonitor.icon(forKey: key))
            }
        }

        var next: [Entry] = []
        for (key, identity) in identities {
            let group = processesByKey[key] ?? []
            let playing = group.contains(where: \.isPlayingOutput)
            let stored = settings[key]
            let controlled = stored?.isControlled ?? false
            let recentlyPlayed = lastPlaying[key].map { now.timeIntervalSince($0) < idleGracePeriod } ?? false

            // Background audio sources that are not open apps (daemons, XPC services)
            // only earn a row while they are audible or already adjusted.
            guard openKeys.contains(key) || playing || recentlyPlayed || controlled else { continue }

            next.append(Entry(identity: identity,
                              processObjectIDs: group.map(\.objectID),
                              isPlayingOutput: playing,
                              volume: stored?.volume ?? 1,
                              isMuted: stored?.isMuted ?? false))
        }

        entries = next.sorted { lhs, rhs in
            if lhs.isPlayingOutput != rhs.isPlayingOutput { return lhs.isPlayingOutput }
            if lhs.isControlled != rhs.isControlled { return lhs.isControlled }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        lastPlaying = lastPlaying.filter { key, _ in processesByKey[key] != nil }

        // Apps that came back after a restart need their remembered gain re-applied.
        for entry in entries where entry.isControlled {
            engine.setGain(entry.effectiveGain, forKey: entry.id)
        }

        // Rebuild when an app enters or leaves the mixer, and also when a controlled app
        // gains an audio process - that is how a pre-set volume takes effect on playback.
        var desired: [String: Set<AudioObjectID>] = [:]
        for entry in entries where entry.isControlled && !entry.processObjectIDs.isEmpty {
            desired[entry.id] = Set(entry.processObjectIDs)
        }
        if desired != engine.activeTapSets && desired != lastAttemptedTapSet {
            scheduleRebuild()
        }
        errorMessage = engine.lastError
    }

    // MARK: - Engine

    /// Coalesces rebuilds so dragging a slider through 100% does not thrash the device.
    private func scheduleRebuild() {
        rebuildTask?.cancel()
        rebuildTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self.rebuildNow()
        }
    }

    private func rebuildNow() {
        let requests = entries
            .filter { $0.isControlled && !$0.processObjectIDs.isEmpty }
            .map { MixerEngine.Request(key: $0.id,
                                       processObjectIDs: $0.processObjectIDs,
                                       gain: $0.effectiveGain) }
        lastAttemptedTapSet = Dictionary(uniqueKeysWithValues:
            requests.map { ($0.key, Set($0.processObjectIDs)) })
        engine.rebuild(requests: requests)
        errorMessage = engine.lastError
    }

    private func observeDefaultOutputDevice() {
        var address = caAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                // The aggregate device wraps a specific output; follow the system default.
                self?.rebuildNow()
                self?.refresh()
            }
        }
        defaultDeviceListener = listener
        AudioObjectAddPropertyListenerBlock(.system, &address, DispatchQueue.main, listener)
    }

    // MARK: - Persistence

    private func loadSettings() {
        guard let data = UserDefaults.standard.data(forKey: Self.settingsDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: StoredSetting].self, from: data) else { return }
        settings = decoded
    }

    private func saveSettings() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: Self.settingsDefaultsKey)
    }
}
