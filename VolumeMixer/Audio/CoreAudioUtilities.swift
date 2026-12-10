import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import IOBluetooth

struct AudioProcess: Identifiable, Equatable {
    let id: String
    let objectIDs: [AudioObjectID]
    let bundleID: String
    let name: String
    let icon: NSImage?
    /// False for apps that have opened audio but aren't playing right now.
    let isPlaying: Bool

    var storageKey: String { id }

    /// Playing apps first, then idle ones, each alphabetical.
    static func listOrder(_ lhs: AudioProcess, _ rhs: AudioProcess) -> Bool {
        if lhs.isPlaying != rhs.isPlaying { return lhs.isPlaying }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    static func == (lhs: AudioProcess, rhs: AudioProcess) -> Bool {
        lhs.id == rhs.id && lhs.objectIDs == rhs.objectIDs && lhs.name == rhs.name
            && lhs.isPlaying == rhs.isPlaying
    }
}

struct AudioOutputDevice: Identifiable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let symbolName: String
    /// "70-F9-4A-BC-A7-19" for Bluetooth outputs (taken from the device UID), else nil.
    let bluetoothAddress: String?
}

enum AudioHardwareError: LocalizedError {
    case status(OSStatus, String)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case let .status(status, operation):
            let code = status.fourCharacterCode
            return "\(operation) failed (\(code), \(status))."
        case let .unavailable(message):
            return message
        }
    }
}

extension OSStatus {
    var fourCharacterCode: String {
        let value = UInt32(bitPattern: self)
        let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xff) }
        guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return "OSStatus" }
        return "'" + String(bytes: bytes, encoding: .ascii)! + "'"
    }
}

enum CoreAudioSystem {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    @MainActor private static var ownerCache: [pid_t: (bundleID: String, name: String, icon: NSImage?)] = [:]

    static func processObjectIDs() throws -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return try arrayProperty(object: system, address: &address)
    }

    @MainActor static func processes(objectIDs ids: [AudioObjectID]) throws -> [AudioProcess] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundleID = Bundle.main.bundleIdentifier

        let audioObjects: [(id: AudioObjectID, pid: pid_t, bundleID: String, name: String, icon: NSImage?,
                            isRunning: Bool, hasOwnerApp: Bool)] = ids.compactMap { objectID in
            guard let rawPID = try? uint32Property(
                object: objectID,
                selector: kAudioProcessPropertyPID
            ) else { return nil }
            let pid = pid_t(bitPattern: rawPID)
            guard pid != ownPID else { return nil }
            let isRunning = ((try? uint32Property(
                object: objectID,
                selector: kAudioProcessPropertyIsRunningOutput
            )) ?? 0) != 0

            let running = NSRunningApplication(processIdentifier: pid)
            let bundleID = (try? stringProperty(
                object: objectID,
                selector: kAudioProcessPropertyBundleID
            )) ?? running?.bundleIdentifier ?? ""
            // Skip other Volume Mixer instances too (e.g. an installed copy plus an Xcode build);
            // otherwise each one taps the other's feedback sound and its tap IO shows up as an app.
            if let ownBundleID, bundleID == ownBundleID { return nil }
            let owner = owningApp(for: pid, running: running)
            return (objectID, pid, owner?.bundleID ?? bundleID,
                    owner?.name ?? running?.localizedName ?? (bundleID.isEmpty ? "Process \(pid)" : bundleID),
                    owner?.icon ?? running?.icon, isRunning, owner != nil)
        }
        let groups = Dictionary(grouping: audioObjects) { object in
            object.bundleID.isEmpty ? "pid:\(object.pid)" : object.bundleID
        }
        return groups.compactMap { key, members in
            let first = members[0]
            let playing = members.filter(\.isRunning)
            if playing.isEmpty {
                // Idle: only keep apps the user would recognize (a regular, Dock-visible app or one
                // of its helpers), not background daemons that merely opened audio.
                guard first.hasOwnerApp,
                      NSRunningApplication.runningApplications(withBundleIdentifier: first.bundleID)
                        .contains(where: { $0.activationPolicy == .regular })
                else { return nil }
            }
            // Cover every audio object of the app, playing or not, so a tap is already in place
            // the moment an idle one starts playing.
            let objectIDs = members.map(\.id).sorted()
            return AudioProcess(id: key, objectIDs: objectIDs, bundleID: first.bundleID,
                                name: first.name, icon: first.icon, isPlaying: !playing.isEmpty)
        }
        .sorted(by: AudioProcess.listOrder)
    }

    @MainActor private static func owningApp(for pid: pid_t, running: NSRunningApplication?) -> (bundleID: String, name: String, icon: NSImage?)? {
        if let cached = ownerCache[pid] { return cached }
        // Ask macOS which app this process works for first. WebKit's media process
        // ("<App> Graphics and Media", bundle com.apple.WebKit.GPU) is launched by launchd, so
        // its parent chain never reaches Safari, but Safari is recorded as responsible for it.
        var owner: (bundleID: String, name: String, icon: NSImage?)?
        if let responsible = responsiblePID(for: pid), responsible != pid {
            owner = appOwner(startingAt: responsible, running: NSRunningApplication(processIdentifier: responsible))
        }
        if owner == nil {
            owner = appOwner(startingAt: pid, running: running)
        }
        if let owner {
            if ownerCache.count > 500 { ownerCache.removeAll() }
            ownerCache[pid] = owner
        }
        return owner
    }

    /// Walks up from `pid` through parent processes to the first enclosing `.app` bundle.
    private static func appOwner(startingAt pid: pid_t, running: NSRunningApplication?) -> (bundleID: String, name: String, icon: NSImage?)? {
        var ancestorPID = pid
        var candidate = running
        for _ in 0..<8 {
            if let url = candidate?.bundleURL {
                let components = url.standardizedFileURL.pathComponents
                if let appIndex = components.firstIndex(where: { $0.hasSuffix(".app") }) {
                    let appURL = URL(fileURLWithPath: NSString.path(withComponents: Array(components[0...appIndex])))
                    if let bundle = Bundle(url: appURL), let identifier = bundle.bundleIdentifier {
                        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                            ?? appURL.deletingPathExtension().lastPathComponent
                        return (bundleID: identifier, name: name,
                                icon: NSWorkspace.shared.icon(forFile: appURL.path))
                    }
                }
            }
            var info = proc_bsdinfo()
            guard proc_pidinfo(ancestorPID, PROC_PIDTBSDINFO, 0, &info,
                               Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
                  info.pbi_ppid > 1 else { break }
            ancestorPID = pid_t(info.pbi_ppid)
            candidate = NSRunningApplication(processIdentifier: ancestorPID)
        }
        return nil
    }

    private typealias ResponsiblePIDFunction = @convention(c) (pid_t) -> pid_t

    /// `responsibility_get_pid_responsible_for_pid` is private libSystem API (used by Activity
    /// Monitor-style tools); it is looked up at runtime so a missing symbol just disables it.
    private static let responsiblePIDFunction: ResponsiblePIDFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), // RTLD_DEFAULT
                                 "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsiblePIDFunction.self)
    }()

    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let function = responsiblePIDFunction else { return nil }
        let responsible = function(pid)
        return responsible > 0 ? responsible : nil
    }

    static func outputDevices() throws -> [AudioOutputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let ids: [AudioObjectID] = try arrayProperty(object: system, address: &address)

        return ids.compactMap { id in
            let transport = (try? uint32Property(object: id, selector: kAudioDevicePropertyTransportType)) ?? 0
            var streamsAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var size: UInt32 = 0
            let hasOutputStreams = AudioObjectGetPropertyDataSize(id, &streamsAddress, 0, nil, &size) == noErr && size > 0
            guard (hasOutputStreams || transport == kAudioDeviceTransportTypeAirPlay),
                  let uid = try? stringProperty(object: id, selector: kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix("com.example.VolumeMixer."),
                  let name = try? stringProperty(object: id, selector: kAudioObjectPropertyName)
            else { return nil }
            guard name != "Volume Mixer Private Device" else { return nil }
            let isBluetooth = transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE
            return AudioOutputDevice(id: id, uid: uid, name: name,
                                     symbolName: deviceSymbol(transport: transport, name: name),
                                     bluetoothAddress: isBluetooth ? bluetoothAddress(fromUID: uid) : nil)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The real devices that audio sent to `device` plays through. A multi-output or
    /// aggregate device is expanded into its active sub-devices, because Core Audio can't
    /// nest an aggregate device inside the private aggregate device used for a process tap.
    static func playbackSubDevices(for device: AudioOutputDevice) -> (mainUID: String, uids: [String])? {
        guard let transport = try? uint32Property(object: device.id, selector: kAudioDevicePropertyTransportType),
              transport == kAudioDeviceTransportTypeAggregate else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyActiveSubDeviceList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let subDeviceIDs: [AudioObjectID] = (try? arrayProperty(object: device.id, address: &address)) ?? []
        let uids = subDeviceIDs.compactMap { id -> String? in
            var streams = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr, size > 0 else { return nil }
            return try? stringProperty(object: id, selector: kAudioDevicePropertyDeviceUID)
        }
        guard let first = uids.first else { return nil }
        let main = (try? stringProperty(object: device.id, selector: kAudioAggregateDevicePropertyMainSubDevice))
            .flatMap { uids.contains($0) ? $0 : nil } ?? first
        return (main, uids)
    }

    /// Bluetooth audio device UIDs look like "70-F9-4A-BC-A7-19:output".
    private static func bluetoothAddress(fromUID uid: String) -> String? {
        let address = String(uid.prefix { $0 != ":" })
        return address.count == 17 && address.filter({ $0 == "-" }).count == 5 ? address : nil
    }

    private static func deviceSymbol(transport: UInt32, name: String) -> String {
        let lowerName = name.lowercased()
        // Older symbol names are used so they exist on macOS 14.
        if lowerName.contains("airpods max") { return "airpodsmax" }
        if lowerName.contains("airpods pro") { return "airpodspro" }
        if lowerName.contains("airpods") { return "airpods" }
        if lowerName.contains("earbuds") { return "earbuds" }
        if lowerName.contains("headphone") || lowerName.contains("headset") { return "headphones" }
        if lowerName.contains("macbook") || lowerName.contains("imac") { return "laptopcomputer" }
        if lowerName.contains("display") || lowerName.contains("monitor") { return "display" }
        if lowerName.contains("homepod") || lowerName == "home" { return "homepod.fill" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "headphones"
        case kAudioDeviceTransportTypeAirPlay: return "airplay.audio"
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt: return "hifispeaker.fill"
        case kAudioDeviceTransportTypeVirtual: return "speaker.wave.2.fill"
        default: return "speaker.wave.2.fill"
        }
    }

    static func defaultOutputDeviceID() throws -> AudioObjectID {
        try uint32Property(object: system, selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    static func setDefaultOutputDevice(_ id: AudioObjectID) throws {
        try setUInt32Property(
            object: system,
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            value: id
        )
        // Alert sounds use a separate default and should follow the user's selection too.
        try? setUInt32Property(
            object: system,
            selector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            value: id
        )
    }

    static func outputVolume(_ device: AudioObjectID) -> Float? {
        var address = outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var volume: Float = 0
        var size = UInt32(MemoryLayout<Float>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr else { return nil }
        return volume
    }

    static func canSetOutputVolume(_ device: AudioObjectID) -> Bool {
        var address = outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var settable = DarwinBoolean(false)
        return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &settable) == noErr
            && settable.boolValue
    }

    static func setOutputVolume(_ value: Float, device: AudioObjectID) throws {
        var address = outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var value = min(max(value, 0), 1)
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float>.size), &value)
        guard status == noErr else { throw AudioHardwareError.status(status, "Change output volume") }
    }

    static func outputMuted(_ device: AudioObjectID) -> Bool? {
        var address = outputAddress(kAudioDevicePropertyMute)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var mute: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &mute) == noErr else { return nil }
        return mute != 0
    }

    static func setOutputMuted(_ muted: Bool, device: AudioObjectID) throws {
        var address = outputAddress(kAudioDevicePropertyMute)
        var value: UInt32 = muted ? 1 : 0
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        guard status == noErr else { throw AudioHardwareError.status(status, "Change output mute") }
    }

    private static func outputAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32Property(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        guard status == noErr else { throw AudioHardwareError.status(status, "Read audio property") }
        return value
    }

    private static func setUInt32Property(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        value: UInt32
    ) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableValue = value
        let status = AudioObjectSetPropertyData(
            object,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &mutableValue
        )
        guard status == noErr else { throw AudioHardwareError.status(status, "Change output device") }
    }

    private static func arrayProperty<T>(
        object: AudioObjectID,
        address: inout AudioObjectPropertyAddress
    ) throws -> [T] {
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
        guard status == noErr else { throw AudioHardwareError.status(status, "Read audio list size") }
        precondition(MemoryLayout<T>.size == MemoryLayout<UInt32>.size)
        var values = [T](
            repeating: unsafeBitCast(UInt32(0), to: T.self),
            count: Int(size) / MemoryLayout<T>.size
        )
        guard !values.isEmpty else { return [] }
        status = values.withUnsafeMutableBufferPointer { buffer in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { throw AudioHardwareError.status(status, "Read audio list") }
        return values
    }

    private static func stringProperty(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr else { throw AudioHardwareError.status(status, "Read audio name") }
        return value as String
    }
}

// MARK: - Bluetooth headphones

/// Battery level of Bluetooth headphones, through IOBluetoothDevice properties that macOS
/// fills in for its own Bluetooth menu. They are not public API, so each is checked first and
/// a missing one just hides the level.
enum BluetoothAudio {
    /// A single battery level, or the lower of the two earbuds; nil when unknown.
    static func battery(address: String) -> Int? {
        guard let device = IOBluetoothDevice(addressString: address), device.isConnected() else { return nil }
        if let single = byte(device, "batteryPercentSingle"), single > 0 { return Int(single) }
        let buds = ["batteryPercentLeft", "batteryPercentRight"]
            .compactMap { byte(device, $0) }
            .filter { $0 > 0 }
        return buds.min().map(Int.init)
    }

    private static func byte(_ device: IOBluetoothDevice, _ name: String) -> UInt8? {
        let selector = NSSelectorFromString(name)
        guard device.responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> UInt8
        return unsafeBitCast(device.method(for: selector), to: Getter.self)(device, selector)
    }
}
