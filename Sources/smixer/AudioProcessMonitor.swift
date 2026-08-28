import AppKit
import CoreAudio
import Darwin
import Foundation

/// How an app is identified in the mixer. `key` is stable across relaunches of that
/// app, so remembered volumes stick, and it is shared by every helper process the app
/// plays audio through.
struct AppIdentity: Equatable {
    let key: String
    let name: String
    let icon: NSImage?

    static func == (lhs: AppIdentity, rhs: AppIdentity) -> Bool {
        lhs.key == rhs.key && lhs.name == rhs.name
    }
}

/// One process that Core Audio knows about as an audio client.
struct AudioProcessInfo: Identifiable, Equatable {
    let objectID: AudioObjectID
    let pid: pid_t
    let owner: AppIdentity
    let isPlayingOutput: Bool

    var id: AudioObjectID { objectID }

    static func == (lhs: AudioProcessInfo, rhs: AudioProcessInfo) -> Bool {
        lhs.objectID == rhs.objectID
            && lhs.isPlayingOutput == rhs.isPlayingOutput
            && lhs.owner == rhs.owner
    }
}

enum AudioProcessMonitor {
    /// Helper processes that do the audio for a host app but have no `.app` ancestor to
    /// resolve; without this they show up as raw XPC service identifiers and never merge
    /// into the row for the app the user actually recognises.
    private static let helperHosts: [String: (key: String, name: String)] = [
        "com.apple.WebKit.GPU": ("com.apple.Safari", "Safari"),
        "com.apple.WebKit.WebContent": ("com.apple.Safari", "Safari"),
        "com.apple.audio.SystemSoundServer": ("com.apple.systemsounds", "System sounds"),
        "com.apple.avconferenced": ("com.apple.FaceTime", "FaceTime"),
        "com.apple.coreaudio.AUHostingService": ("com.apple.auhosting", "Audio Units")
    ]

    private static var identityCache: [pid_t: AppIdentity] = [:]

    /// Every app the user has open, whether or not it has ever played a sound. These are
    /// the rows you can pre-set a volume on before the app makes any noise.
    static func openApplications() -> [AppIdentity] {
        let ownBundleID = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var result: [AppIdentity] = []
        for app in NSWorkspace.shared.runningApplications {
            // `.regular` is the "has a Dock icon" policy, i.e. what a person calls an open app.
            guard app.activationPolicy == .regular,
                  let bundleID = app.bundleIdentifier,
                  bundleID != ownBundleID,
                  let name = app.localizedName,
                  seen.insert(bundleID).inserted else { continue }
            result.append(AppIdentity(key: bundleID, name: name, icon: app.icon))
        }
        return result
    }

    static func snapshot() throws -> [AudioProcessInfo] {
        let objectIDs = try AudioObjectID.system.readArray(
            caAddress(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self)

        var live = Set<pid_t>()
        var result: [AudioProcessInfo] = []

        for objectID in objectIDs {
            guard let pid = try? objectID.read(caAddress(kAudioProcessPropertyPID), as: pid_t.self),
                  pid > 0 else { continue }
            live.insert(pid)

            // The HAL lists our own process too; muting ourselves would be a feedback loop.
            guard pid != ProcessInfo.processInfo.processIdentifier else { continue }

            // The HAL reports an empty string, not nil, for processes with no bundle.
            // Left as-is that becomes a shared "" key and merges every such process
            // (afplay, CLI tools, some daemons) into a single bogus row.
            let rawBundleID = (try? objectID.readString(caAddress(kAudioProcessPropertyBundleID))) ?? nil
            let bundleID = (rawBundleID?.isEmpty ?? true) ? nil : rawBundleID
            let playing = (try? objectID.readBool(caAddress(kAudioProcessPropertyIsRunningOutput))) ?? false

            result.append(AudioProcessInfo(objectID: objectID,
                                           pid: pid,
                                           owner: identity(pid: pid, bundleID: bundleID),
                                           isPlayingOutput: playing))
        }

        identityCache = identityCache.filter { live.contains($0.key) }
        return result
    }

    // MARK: - Naming

    /// Resolves an audio process to the app a person would recognise, so a helper's
    /// audio lands on the host app's row rather than a row of its own.
    private static func identity(pid: pid_t, bundleID: String?) -> AppIdentity {
        if let cached = identityCache[pid] { return cached }

        let resolved: AppIdentity

        if let app = NSRunningApplication(processIdentifier: pid),
           let name = app.localizedName,
           let appBundleID = app.bundleIdentifier {
            resolved = AppIdentity(key: appBundleID, name: name, icon: app.icon)
        } else if let bundleID, let host = helperHosts[bundleID] {
            resolved = AppIdentity(key: host.key, name: host.name, icon: iconForBundleID(host.key))
        } else if let bundleURL = owningAppBundle(pid: pid) {
            // Prefer the bundle's own identifier so the row merges with the open app.
            let key = Bundle(url: bundleURL)?.bundleIdentifier ?? bundleURL.path
            resolved = AppIdentity(key: key,
                                   name: FileManager.default.displayName(atPath: bundleURL.path),
                                   icon: NSWorkspace.shared.icon(forFile: bundleURL.path))
        } else if let path = executablePath(pid: pid) {
            let name = (path as NSString).lastPathComponent
            resolved = AppIdentity(key: bundleID ?? "path:\(path)", name: name, icon: nil)
        } else {
            resolved = AppIdentity(key: bundleID ?? "pid:\(pid)", name: bundleID ?? "PID \(pid)", icon: nil)
        }

        identityCache[pid] = resolved
        return resolved
    }

    /// Best-effort icon for a stored app key, used for rows we remember but cannot
    /// currently see running. Path- and pid-based keys have no icon to find.
    static func icon(forKey key: String) -> NSImage? {
        guard !key.hasPrefix("path:"), !key.hasPrefix("pid:") else { return nil }
        return iconForBundleID(key)
    }

    private static func iconForBundleID(_ bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// Electron/Chromium put their audio in nested helper `.app`s; the outermost `.app`
    /// ancestor is the one a human recognises ("Google Chrome", not "Chrome Helper").
    private static func owningAppBundle(pid: pid_t) -> URL? {
        guard let path = executablePath(pid: pid) else { return nil }
        var url = URL(fileURLWithPath: path)
        var outermost: URL?
        while url.pathComponents.count > 1 {
            if url.pathExtension == "app" { outermost = url }
            url.deleteLastPathComponent()
        }
        return outermost
    }

    private static func executablePath(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}
