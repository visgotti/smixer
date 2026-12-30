import CoreAudio
import Foundation

// MARK: - Errors

struct CoreAudioError: LocalizedError {
    let status: OSStatus
    let operation: String

    var errorDescription: String? { "\(operation) failed with \(status.fourCharCode)" }
}

@discardableResult
func caTry(_ operation: @autoclosure () -> String, _ body: () -> OSStatus) throws -> OSStatus {
    let status = body()
    guard status == noErr else { throw CoreAudioError(status: status, operation: operation()) }
    return status
}

extension OSStatus {
    /// Core Audio reports most errors as packed four-char codes; render those readably.
    var fourCharCode: String {
        let bits = UInt32(bitPattern: self)
        let bytes = [UInt8(truncatingIfNeeded: bits >> 24),
                     UInt8(truncatingIfNeeded: bits >> 16),
                     UInt8(truncatingIfNeeded: bits >> 8),
                     UInt8(truncatingIfNeeded: bits)]
        if bytes.allSatisfy({ (0x20...0x7e).contains($0) }) {
            return "'\(String(decoding: bytes, as: UTF8.self))' (\(self))"
        }
        return "\(self)"
    }
}

extension AudioObjectPropertySelector {
    var fourCharCode: String { OSStatus(bitPattern: self).fourCharCode }
}

// MARK: - Property addressing

func caAddress(_ selector: AudioObjectPropertySelector,
               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
               element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)

    var isValid: Bool { self != .unknown }

    func has(_ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        return AudioObjectHasProperty(self, &address)
    }

    /// Reads a fixed-size, trivially-copyable property value (Int32, UInt32, AudioObjectID, ...).
    func read<T>(_ address: AudioObjectPropertyAddress, as type: T.Type = T.self) throws -> T {
        var address = address
        var size = UInt32(MemoryLayout<T>.size)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size,
                                                   alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        try caTry("read \(address.mSelector.fourCharCode)") {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, raw)
        }
        return raw.assumingMemoryBound(to: T.self).pointee
    }

    func readArray<T>(_ address: AudioObjectPropertyAddress, of type: T.Type) throws -> [T] {
        var address = address
        var size: UInt32 = 0
        try caTry("size of \(address.mSelector.fourCharCode)") {
            AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size)
        }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        let buffer = UnsafeMutableBufferPointer<T>.allocate(capacity: count)
        defer { buffer.deallocate() }
        try caTry("read \(address.mSelector.fourCharCode)") {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, buffer.baseAddress!)
        }
        return Array(UnsafeBufferPointer(start: buffer.baseAddress!,
                                         count: Int(size) / MemoryLayout<T>.stride))
    }

    /// CFString properties come back +1 retained, so take ownership rather than leaking one per poll.
    func readString(_ address: AudioObjectPropertyAddress) throws -> String? {
        var address = address
        var size = UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size)
        var pointer: UnsafeMutableRawPointer?
        try caTry("read \(address.mSelector.fourCharCode)") {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, &pointer)
        }
        guard let pointer else { return nil }
        return Unmanaged<CFString>.fromOpaque(pointer).takeRetainedValue() as String
    }

    func readBool(_ address: AudioObjectPropertyAddress) throws -> Bool {
        try read(address, as: UInt32.self) != 0
    }

    /// Channel count of each stream in the given scope, in HAL stream order.
    func streamChannelCounts(scope: AudioObjectPropertyScope) throws -> [Int] {
        var address = caAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        try caTry("size of stream configuration") {
            AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size)
        }
        guard size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        try caTry("read stream configuration") {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, raw)
        }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }
}

// MARK: - System helpers

enum CoreAudioSystem {
    static var defaultOutputDeviceID: AudioObjectID {
        (try? AudioObjectID.system.read(caAddress(kAudioHardwarePropertyDefaultOutputDevice),
                                        as: AudioObjectID.self)) ?? .unknown
    }

    static func device(uid: String) -> AudioObjectID? {
        var address = caAddress(kAudioHardwarePropertyTranslateUIDToDevice)
        var name = uid as CFString
        var device = AudioObjectID.unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(.system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device.isValid ? device : nil
    }

    static func uid(of device: AudioObjectID) -> String? {
        guard device.isValid else { return nil }
        return (try? device.readString(caAddress(kAudioDevicePropertyDeviceUID))) ?? nil
    }

    static func name(of device: AudioObjectID) -> String? {
        guard device.isValid else { return nil }
        return (try? device.readString(caAddress(kAudioObjectPropertyName))) ?? nil
    }

    static var audioProcessObjectIDs: [AudioObjectID] {
        (try? AudioObjectID.system.readArray(caAddress(kAudioHardwarePropertyProcessObjectList),
                                             of: AudioObjectID.self)) ?? []
    }
}
