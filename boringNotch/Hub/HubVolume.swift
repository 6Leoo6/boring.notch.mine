//
//  HubVolume.swift
//  boringNotch
//
//  The Mac half of the hub's `volume` module (hub docs/VOLUME.md): the system output's
//  volume and mute as the menu bar slider shows them (CoreAudio's virtual main volume), the
//  default input (`mic`), the output devices, and per-channel caps that this Mac enforces
//  even against its own volume keys. Other devices reach it through the embedded helper,
//  which forwards `volume.status`, `volume.set` and `volume.output` to this app's bridge.
//  Every change, wherever it came from, is pushed to the devices in `hubVolumeNotify` with
//  `volume.notify` (through the helper's `peer.call`), so their mixers update live.
//

import AudioToolbox
import CoreAudio
import Defaults
import Foundation

@MainActor
final class HubVolume: ObservableObject {
    static let shared = HubVolume()

    /// The macOS volume keys move 1/16 of the range.
    static let step = 1.0 / 16.0
    /// Channel ids (contract): the main output and the default input.
    static let mainID = "main"
    static let micID = "mic"

    struct Channel: Equatable {
        var id: String
        var kind: String
        var label: String
        var level: Double
        var muted: Bool
        var cap: Double
        /// False when the device has no software volume (some HDMI and USB outputs).
        var settable: Bool

        var wire: HubRPC.VolumeChannel {
            HubRPC.VolumeChannel(cap: cap, icon: id == HubVolume.micID ? "mic" : "speaker", id: id,
                                 kind: HubRPC.VolumeChannelKind(rawValue: kind) ?? .main, label: label,
                                 level: level, muted: muted)
        }
    }

    struct Output: Equatable {
        var id: String
        var label: String
        var kind: String
        var isDefault: Bool

        var wire: HubRPC.VolumeOutput {
            HubRPC.VolumeOutput(default: isDefault, id: id, kind: HubRPC.VolumeOutputKind(rawValue: kind) ?? .other, label: label)
        }
    }

    struct Failure: Error {
        let message: String
        let code: String
    }

    @Published private(set) var channels: [Channel] = []
    @Published private(set) var outputs: [Output] = []
    /// Grows with every change; restarts at 1 with the app (contract).
    private(set) var revision: Int64 = 1

    private var started = false
    private var refreshScheduled = false
    /// Devices whose volume/mute we listen to, by scope, so a new default re-registers.
    private var watched: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let notifier = HubVolumeNotifier()

    private init() {}

    // MARK: - Lifecycle

    /// Starts listening (idempotent). Called at launch when the helper is embedded, and by
    /// the first bridge call otherwise.
    func start() {
        guard !started else { return }
        started = true
        let queue = DispatchQueue.main
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice,
                         kAudioHardwarePropertyDevices] {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.devicesChanged() }
            }
        }
        rewatchDevices()
        channels = readChannels()
        outputs = readOutputs()
        enforceCaps()
    }

    private func devicesChanged() {
        rewatchDevices()
        scheduleRefresh()
    }

    /// Listens to the current default output and input: volume (virtual main and the
    /// per-element scalars, whichever the device has), mute and data source (headphones
    /// plugged into the jack).
    private func rewatchDevices() {
        for (device, address, block) in watched {
            var a = address
            AudioObjectRemovePropertyListenerBlock(device, &a, DispatchQueue.main, block)
        }
        watched.removeAll()
        let targets: [(AudioObjectID, AudioObjectPropertyScope)] = [
            (Self.defaultDevice(output: true), kAudioDevicePropertyScopeOutput),
            (Self.defaultDevice(output: false), kAudioDevicePropertyScopeInput),
        ]
        for (device, scope) in targets where device != kAudioObjectUnknown {
            var selectors: [(AudioObjectPropertySelector, AudioObjectPropertyElement)] = [
                (kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyElementMain),
                (kAudioDevicePropertyMute, kAudioObjectPropertyElementMain),
                (kAudioDevicePropertyDataSource, kAudioObjectPropertyElementMain),
                (kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyElementMain),
            ]
            for element in UInt32(1)...2 { selectors.append((kAudioDevicePropertyVolumeScalar, element)) }
            for (selector, element) in selectors {
                var address = Self.address(selector, scope: scope, element: element)
                guard AudioObjectHasProperty(device, &address) else { continue }
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.scheduleRefresh() }
                }
                if AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block) == noErr {
                    watched.append((device, address, block))
                }
            }
        }
    }

    /// Coalesces a burst of listener calls (one key press fires volume on every element).
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(40))
            refreshScheduled = false
            refresh()
        }
    }

    /// Re-reads everything; publishes the channels that changed.
    func refresh() {
        let newChannels = readChannels()
        let newOutputs = readOutputs()
        let old = Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0) })
        let changed = newChannels.filter { old[$0.id] != $0 }
        // Channels came or went, or the outputs (or the default) changed: a layout change.
        let layout = newOutputs != outputs || newChannels.map(\.id) != channels.map(\.id)
            || newChannels.contains { old[$0.id]?.label != $0.label && old[$0.id] != nil }
        if newChannels != channels { channels = newChannels }
        if newOutputs != outputs { outputs = newOutputs }
        if layout || !changed.isEmpty {
            revision += 1
            if layout {
                notifier.layoutChanged(statusValue)
            } else {
                notifier.changed(changed.map(\.wire), revision: revision)
            }
        }
        enforceCaps()
    }

    // MARK: - Contract

    var status: HubRPC.VolumeStatus {
        start()
        return statusValue
    }

    private var statusValue: HubRPC.VolumeStatus {
        HubRPC.VolumeStatus(channels: channels.map(\.wire), outputs: outputs.map(\.wire),
                            revision: revision, step: Self.step)
    }

    /// volume.set. `level` and `delta` are exclusive; a level above the cap lands on the cap.
    /// `fromBridge`: another device (or an agent) asked, so the HUD shows the change.
    func set(channel id: String, level: Double?, delta: Double?, mute: HubRPC.VolumeSetParamsMute?,
             cap: Double?, fromBridge: Bool = true) throws -> HubRPC.VolumeChannel {
        start()
        guard let current = channels.first(where: { $0.id == id }) ?? readChannels().first(where: { $0.id == id }) else {
            throw Failure(message: "No volume channel \(id) on this Mac (it has \(channels.map(\.id).joined(separator: ", ")))", code: "not_found")
        }
        if level != nil, delta != nil { throw Failure(message: "Give level or delta, not both", code: "invalid_params") }
        if level == nil, delta == nil, mute == nil, cap == nil {
            throw Failure(message: "Nothing to change: give level, delta, mute or cap", code: "invalid_params")
        }
        for (name, value) in [("level", level), ("cap", cap)] {
            if let value, !(0...1).contains(value) || value.isNaN {
                throw Failure(message: "\(name) must be between 0 and 1", code: "invalid_params")
            }
        }
        if let delta, !(-1...1).contains(delta) || delta.isNaN {
            throw Failure(message: "delta must be between -1 and 1", code: "invalid_params")
        }
        let output = id == Self.mainID
        let device = Self.defaultDevice(output: output)
        let scope = output ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput

        if let cap {
            var caps = Defaults[.hubVolumeCaps]
            if cap >= 1 { caps.removeValue(forKey: id) } else { caps[id] = cap }
            Defaults[.hubVolumeCaps] = caps
        }
        let effectiveCap = cap ?? current.cap
        var target: Double?
        if let level { target = level } else if let delta { target = current.level + delta }
        if target == nil, current.level > effectiveCap + 0.0005 { target = effectiveCap }
        if let t = target {
            guard current.settable else {
                throw Failure(message: "\(current.label) has no volume control on this Mac", code: "unavailable")
            }
            let clamped = min(max(t, 0), effectiveCap)
            guard Self.writeVolume(device, scope: scope, clamped) else {
                throw Failure(message: "macOS refused the new volume for \(current.label)", code: "internal")
            }
        }
        if let mute {
            let want: Bool
            switch mute {
            case .on: want = true
            case .off: want = false
            case .toggle: want = !current.muted
            }
            if want != current.muted, !Self.writeMute(device, scope: scope, want) {
                throw Failure(message: "\(current.label) can't be muted from software", code: "unavailable")
            }
        }
        refresh()
        guard let after = channels.first(where: { $0.id == id }) else {
            throw Failure(message: "The \(id) channel went away", code: "unavailable")
        }
        if output, fromBridge, target != nil || mute != nil {
            showHUD(after)
        }
        return after.wire
    }

    /// volume.output: make another device the default output.
    func setOutput(id: String) throws -> HubRPC.VolumeStatus {
        start()
        guard let device = Self.allDevices().first(where: { Self.uid($0) == id }),
              readOutputs().contains(where: { $0.id == id })
        else {
            throw Failure(message: "No output \(id) on this Mac", code: "not_found")
        }
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        var value = device
        let err = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                             UInt32(MemoryLayout<AudioObjectID>.size), &value)
        guard err == noErr else {
            throw Failure(message: "macOS refused to switch the output (\(err))", code: "internal")
        }
        rewatchDevices()
        refresh()
        return statusValue
    }

    // MARK: - Caps

    /// A level above its cap goes back to the cap, whatever moved it (keys, Control Center,
    /// another app). The write fires the listener again, which then finds nothing to do.
    private func enforceCaps() {
        for channel in channels where channel.settable && channel.level > channel.cap + 0.0005 {
            let output = channel.id == Self.mainID
            _ = Self.writeVolume(Self.defaultDevice(output: output),
                                 scope: output ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput,
                                 channel.cap)
        }
    }

    // MARK: - Remote changes in the notch

    /// A change that came over the bridge shows the notch's volume HUD, like a key press.
    /// Shown even when the HUD replacement is off: macOS draws nothing for a remote change.
    private func showHUD(_ channel: Channel) {
        guard Defaults[.showRemoteVolumeHUD] else { return }
        VolumeManager.shared.refresh()
        BoringViewCoordinator.shared.toggleSneakPeek(status: true, type: .volume,
                                                     value: CGFloat(channel.muted ? 0 : channel.level),
                                                     force: true)
    }

    // MARK: - Reading

    private func readChannels() -> [Channel] {
        let caps = Defaults[.hubVolumeCaps]
        var out: [Channel] = []
        for (id, output) in [(Self.mainID, true), (Self.micID, false)] {
            let device = Self.defaultDevice(output: output)
            guard device != kAudioObjectUnknown else { continue }
            let scope = output ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput
            let level = Self.readVolume(device, scope: scope)
            out.append(Channel(
                id: id, kind: output ? "main" : "input",
                label: Self.displayName(device, output: output),
                level: Self.round(level ?? 1), muted: Self.readMute(device, scope: scope) ?? false,
                cap: Self.round(min(max(caps[id] ?? 1, 0), 1)),
                settable: Self.volumeSettable(device, scope: scope)))
        }
        return out
    }

    private func readOutputs() -> [Output] {
        let current = Self.defaultDevice(output: true)
        return Self.allDevices().compactMap { device in
            guard Self.hasStreams(device, scope: kAudioDevicePropertyScopeOutput),
                  Self.uint32(device, kAudioDevicePropertyIsHidden) != 1,
                  Self.uint32(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: kAudioDevicePropertyScopeOutput) != 0,
                  let uid = Self.uid(device)
            else { return nil }
            return Output(id: uid, label: Self.displayName(device, output: true),
                          kind: Self.kind(device), isDefault: device == current)
        }
    }

    // MARK: - CoreAudio

    private static func round(_ v: Double) -> Double { (v * 10_000).rounded() / 10_000 }

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func defaultDevice(output: Bool) -> AudioObjectID {
        var address = address(output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr else {
            return AudioObjectID(kAudioObjectUnknown)
        }
        return id
    }

    private static func allDevices() -> [AudioObjectID] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func float32(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Float32? {
        var address = address(selector, scope: scope, element: element)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func uint32(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = address(selector, scope: scope)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func string(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var address = address(selector, scope: scope)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func uid(_ device: AudioObjectID) -> String? { string(device, kAudioDevicePropertyDeviceUID) }

    private static func hasStreams(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: scope)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    /// The level the menu bar slider shows: the virtual main volume, else the main element,
    /// else the average of the first two channels.
    private static func readVolume(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Double? {
        if let v = float32(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope) { return Double(v) }
        if let v = float32(device, kAudioDevicePropertyVolumeScalar, scope: scope) { return Double(v) }
        let per = (UInt32(1)...2).compactMap { float32(device, kAudioDevicePropertyVolumeScalar, scope: scope, element: $0) }
        return per.isEmpty ? nil : Double(per.reduce(0, +)) / Double(per.count)
    }

    private static func isSettable(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var address = address(selector, scope: scope, element: element)
        guard AudioObjectHasProperty(device, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    private static func volumeSettable(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool {
        isSettable(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope)
            || isSettable(device, kAudioDevicePropertyVolumeScalar, scope: scope)
            || isSettable(device, kAudioDevicePropertyVolumeScalar, scope: scope, element: 1)
    }

    private static func writeVolume(_ device: AudioObjectID, scope: AudioObjectPropertyScope, _ level: Double) -> Bool {
        var value = Float32(min(max(level, 0), 1))
        let size = UInt32(MemoryLayout<Float32>.size)
        if isSettable(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope) {
            var address = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope)
            if AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr { return true }
        }
        if isSettable(device, kAudioDevicePropertyVolumeScalar, scope: scope) {
            var address = address(kAudioDevicePropertyVolumeScalar, scope: scope)
            if AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr { return true }
        }
        var any = false
        for element in UInt32(1)...2 where isSettable(device, kAudioDevicePropertyVolumeScalar, scope: scope, element: element) {
            var address = address(kAudioDevicePropertyVolumeScalar, scope: scope, element: element)
            if AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr { any = true }
        }
        return any
    }

    private static func readMute(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool? {
        var address = address(kAudioDevicePropertyMute, scope: scope)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    private static func writeMute(_ device: AudioObjectID, scope: AudioObjectPropertyScope, _ muted: Bool) -> Bool {
        guard isSettable(device, kAudioDevicePropertyMute, scope: scope) else { return false }
        var address = address(kAudioDevicePropertyMute, scope: scope)
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    /// The device's name, or for the built-in output the selected data source ("MacBook Air
    /// Speakers" / "External Headphones") as the Sound settings show it.
    private static func displayName(_ device: AudioObjectID, output: Bool) -> String {
        let scope = output ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput
        if uint32(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn,
           let source = uint32(device, kAudioDevicePropertyDataSource, scope: scope),
           let name = dataSourceName(device, scope: scope, source: source) {
            return name
        }
        return string(device, kAudioObjectPropertyName) ?? (output ? "Output" : "Input")
    }

    private static func dataSourceName(_ device: AudioObjectID, scope: AudioObjectPropertyScope, source: UInt32) -> String? {
        var address = address(kAudioDevicePropertyDataSourceNameForIDCFString, scope: scope)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var input = source
        var name: Unmanaged<CFString>?
        let status: OSStatus = withUnsafeMutablePointer(to: &input) { inPtr in
            withUnsafeMutablePointer(to: &name) { outPtr in
                var translation = AudioValueTranslation(
                    mInputData: UnsafeMutableRawPointer(inPtr), mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                    mOutputData: UnsafeMutableRawPointer(outPtr), mOutputDataSize: UInt32(MemoryLayout<Unmanaged<CFString>?>.size))
                var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
                return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &translation)
            }
        }
        guard status == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    /// Contract kinds: speakers, headphones, bluetooth, hdmi, network, other.
    private static func kind(_ device: AudioObjectID) -> String {
        switch uint32(device, kAudioDevicePropertyTransportType) {
        case kAudioDeviceTransportTypeBuiltIn:
            // 'hdpn': the headphone jack is the selected data source.
            return uint32(device, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput) == 0x6864_706E
                ? "headphones" : "speakers"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "bluetooth"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "hdmi"
        case kAudioDeviceTransportTypeAirPlay:
            return "network"
        default:
            return "other"
        }
    }
}
