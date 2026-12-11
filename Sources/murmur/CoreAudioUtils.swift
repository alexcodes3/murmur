import CoreAudio
import Foundation

enum CoreAudioError: Error, CustomStringConvertible {
    case status(String, OSStatus)

    var description: String {
        switch self {
        case let .status(what, code): return "\(what) failed: OSStatus \(code) (\(fourCC(code)))"
        }
    }
}

func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw CoreAudioError.status(what, status) }
}

private func fourCC(_ code: OSStatus) -> String {
    let n = UInt32(bitPattern: code)
    let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((n >> $0) & 0xFF))) }
    return String(chars)
}

func address(_ selector: AudioObjectPropertySelector,
             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func readValue<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, default value: T) throws -> T {
    var addr = address(selector)
    var size = UInt32(MemoryLayout<T>.size)
    var result = value
    try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &result), "get \(fourCC(OSStatus(bitPattern: selector)))")
    return result
}

func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var size = UInt32(MemoryLayout<CFString?>.size)
    var value: Unmanaged<CFString>?
    let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
    guard status == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

func readArray(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
    var addr = address(selector, scope: scope)
    var size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size), "size")
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: 0, count: count)
    try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids), "array")
    // The list may have shrunk between the two calls: keep only what was filled in.
    return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

struct AudioProcessInfo {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String
    let isRunningInput: Bool
}

enum AudioProcesses {
    static func all() -> [AudioProcessInfo] {
        guard let ids = try? readArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else {
            return []
        }
        return ids.compactMap { id in
            guard let pid: pid_t = try? readValue(id, kAudioProcessPropertyPID, default: pid_t(0)) else { return nil }
            let running: UInt32 = (try? readValue(id, kAudioProcessPropertyIsRunningInput, default: UInt32(0))) ?? 0
            let bundle = bundleID(reported: readString(id, kAudioProcessPropertyBundleID), path: executablePath(pid))
                ?? "pid\(pid)"
            return AudioProcessInfo(objectID: id, pid: pid, bundleID: bundle, isRunningInput: running != 0)
        }
    }

    /// Processes other than ourselves that currently capture audio input.
    static func inputUsers(ignoring ignored: [String]) -> [AudioProcessInfo] {
        inputUsers(in: all(), ignoring: ignored)
    }

    static func inputUsers(in processes: [AudioProcessInfo], ignoring ignored: [String]) -> [AudioProcessInfo] {
        let me = getpid()
        return processes.filter { p in
            p.isRunningInput && p.pid != me && p.bundleID != ownBundleID && !ignored.contains(where: { p.bundleID.localizedCaseInsensitiveContains($0) })
        }
    }

    /// Is any other process playing audio right now?
    static func anyOutputRunning() -> Bool {
        guard let ids = try? readArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else {
            return false
        }
        let me = getpid()
        return ids.contains { id in
            let pid: pid_t = (try? readValue(id, kAudioProcessPropertyPID, default: pid_t(0))) ?? 0
            let running: UInt32 = (try? readValue(id, kAudioProcessPropertyIsRunningOutput, default: UInt32(0))) ?? 0
            return running != 0 && pid != me
        }
    }

    static let ownBundleID = Bundle.main.bundleIdentifier ?? "com.dreamx.murmur"

    /// For the log: the devices a process captures input from (empty if Core Audio doesn't say).
    static func inputDevices(_ process: AudioProcessInfo) -> [AudioObjectID] {
        (try? readArray(process.objectID, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)) ?? []
    }

    /// The reported bundle ID, else the executable's file name. The Claude Code CLI is
    /// installed as `…/claude/versions/<version>`, so it showed up under a name like "2.1.309"
    /// that changes with every version; report it under its real ID instead.
    static func bundleID(reported: String?, path: String?) -> String? {
        if let path, path.contains("/claude/versions/") { return "com.anthropic.claude-code" }
        if let reported, !reported.isEmpty { return reported }
        return path.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
    }
}

enum AudioDevices {
    /// For the log: a device's name, or its ID if it has none.
    static func name(_ id: AudioObjectID) -> String {
        readString(id, kAudioObjectPropertyName) ?? "device \(id)"
    }

    /// The current default input or output device (0 if none or unknown).
    static func defaultID(input: Bool) -> AudioDeviceID {
        let selector = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        return (try? readValue(AudioObjectID(kAudioObjectSystemObject), selector, default: AudioDeviceID(0))) ?? 0
    }

    /// For the log: the name of the current default input or output device.
    static func defaultName(input: Bool) -> String {
        let id = defaultID(input: input)
        return id == kAudioObjectUnknown ? "none" : name(id)
    }

    static func defaultOutputUID() throws -> String {
        let id: AudioDeviceID = try readValue(AudioObjectID(kAudioObjectSystemObject),
                                              kAudioHardwarePropertyDefaultSystemOutputDevice,
                                              default: AudioDeviceID(0))
        guard let uid = readString(id, kAudioDevicePropertyDeviceUID) else {
            throw CoreAudioError.status("read output device UID", -1)
        }
        return uid
    }
}
