//
//  HubVolumeMixer.swift
//  boringNotch
//
//  The other devices' volume in the notch (hub docs/VOLUME.md), and this Mac's changes
//  pushed to them.
//
//  In: the Volume tab asks `peer.list` for the paired devices and `volume.status` on each
//  (through the helper's sealed `peer.call`) when it opens, then follows `volume.notify`
//  calls the helper forwards here (`source` = the device that sent them). While the tab is on
//  screen it also re-asks every 15 s, so a lost notify heals.
//
//  Out: `HubVolumeNotifier` calls `volume.notify` on each device in `hubVolumeNotify` when
//  this Mac's volume changes, one sender per device, at most every 150 ms, the whole status
//  first and after any failure.
//

import Defaults
import Foundation
import SwiftUI

// MARK: - Out

@MainActor
final class HubVolumeNotifier {
    private struct Target {
        var pending: [String: HubRPC.VolumeChannel] = [:]
        var order: [String] = []
        var full: HubRPC.VolumeStatus?
        var needsFull = true
        var revision: Int64 = 0
        var task: Task<Void, Never>?
    }

    private var targets: [String: Target] = [:]

    private var targetIDs: [String] {
        guard HubHelper.isEmbedded else { return [] }
        return Defaults[.hubVolumeNotify].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    func changed(_ channels: [HubRPC.VolumeChannel], revision: Int64) {
        for id in targetIDs {
            var t = targets[id] ?? Target()
            for c in channels {
                if t.pending[c.id] == nil { t.order.append(c.id) }
                t.pending[c.id] = c
            }
            t.revision = revision
            targets[id] = t
            kick(id)
        }
    }

    func layoutChanged(_ status: HubRPC.VolumeStatus) {
        for id in targetIDs {
            var t = targets[id] ?? Target()
            t.full = status
            t.needsFull = true
            t.pending.removeAll()
            t.order.removeAll()
            t.revision = status.revision
            targets[id] = t
            kick(id)
        }
    }

    private func kick(_ id: String) {
        guard targets[id]?.task == nil else { return }
        targets[id]?.task = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard var t = self.targets[id] else { return }
                var params = HubRPC.VolumeNotifyParams(revision: t.revision)
                if t.needsFull {
                    params.status = t.full ?? HubVolume.shared.status
                } else if !t.pending.isEmpty {
                    params.channels = t.order.compactMap { t.pending[$0] }
                } else {
                    t.task = nil
                    self.targets[id] = t
                    return
                }
                t.pending.removeAll()
                t.order.removeAll()
                t.needsFull = false
                t.full = nil
                self.targets[id] = t
                do {
                    _ = try await HubHelperClient.peerCall(device: id, method: "volume.notify",
                                                           params: HubVolumeJSON.object(params), timeoutMs: 5000)
                } catch {
                    // Asleep, offline or an older app: the next send carries the whole status.
                    self.targets[id]?.needsFull = true
                    self.targets[id]?.full = nil
                    self.targets[id]?.task = nil
                    return
                }
            }
        }
    }
}

enum HubVolumeJSON {
    static func object<T: Encodable>(_ value: T) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    static func decode<T: Decodable>(_ type: T.Type, _ object: Any) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

// MARK: - In

@MainActor
final class HubVolumeMixer: ObservableObject {
    static let shared = HubVolumeMixer()

    struct Remote: Identifiable, Equatable {
        let id: String
        var name: String
        var kind: HubRPC.HubDeviceKind
        var online: Bool
        var status: HubRPC.VolumeStatus?
        /// Why there is no status: offline, no volume module yet, no answer.
        var problem: String?
        var loading = false

        var main: HubRPC.VolumeChannel? { status?.channels.first { $0.id == "main" } }
    }

    enum Problem: Equatable {
        case noHelper(String)
        case notPaired
        case unreachable(String)
    }

    @Published private(set) var remotes: [Remote] = []
    @Published private(set) var problem: Problem?

    private var viewers = 0
    private var pollTask: Task<Void, Never>?
    /// Level a drag asked for, per device, while a send is in flight.
    private var pendingLevel: [String: Double] = [:]
    private var sending: Set<String> = []
    /// Ignore notifies older than what a local action already showed.
    private var heldUntil: [String: Date] = [:]

    private init() {}

    static var tabEnabled: Bool { HubHelper.isEmbedded && Defaults[.showVolumeTab] }

    // MARK: Viewing

    func appeared() {
        viewers += 1
        if pollTask == nil { startPolling() }
    }

    func disappeared() {
        viewers = max(0, viewers - 1)
    }

    func refreshSoon() {
        Task { await refresh() }
    }

    private func startPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.viewers > 0 else { break }
                await self.refresh()
                try? await Task.sleep(for: .seconds(15))
            }
            self?.pollTask = nil
        }
    }

    private func refresh() async {
        #if DEBUG
        if faking { return }
        #endif
        let list: HubRPC.HubDevicesResult
        do {
            let data = try await HubHelperClient.call("peer.list", timeout: 8)
            list = try JSONDecoder().decode(HubRPC.HubDevicesResult.self, from: data)
            problem = nil
        } catch {
            problem = Self.classify(error)
            return
        }
        let wanted = list.devices
            .filter { $0.kind == .tower || $0.kind == .phone }
            .sorted { Self.rank($0.kind) < Self.rank($1.kind) || (Self.rank($0.kind) == Self.rank($1.kind) && $0.name < $1.name) }
        let old = Dictionary(uniqueKeysWithValues: remotes.map { ($0.id, $0) })
        remotes = wanted.map { d in
            var r = old[d.id] ?? Remote(id: d.id, name: d.name, kind: d.kind, online: d.online)
            r.name = d.name
            r.online = d.online
            if r.status == nil, r.problem == nil { r.loading = true }
            return r
        }
        await withTaskGroup(of: Void.self) { group in
            for r in remotes {
                group.addTask { await self.fetch(r.id) }
            }
        }
    }

    private func fetch(_ id: String) async {
        do {
            let data = try await HubHelperClient.peerCall(device: id, method: "volume.status", timeoutMs: 6000)
            let status = try JSONDecoder().decode(HubRPC.VolumeStatus.self, from: data)
            update(id) { r in
                if let old = r.status, old.revision > status.revision, !Self.restarted(old, status) { return }
                r.status = status
                r.problem = nil
                r.loading = false
            }
        } catch {
            update(id) { r in
                r.loading = false
                r.problem = Self.remoteProblem(error, device: r)
                if !r.online { r.status = nil }
            }
        }
    }

    private func update(_ id: String, _ change: (inout Remote) -> Void) {
        guard let i = remotes.firstIndex(where: { $0.id == id }) else { return }
        var r = remotes[i]
        change(&r)
        if r != remotes[i] { remotes[i] = r }
    }

    /// The app restarted (revision starts over at 1): take its numbers.
    private static func restarted(_ old: HubRPC.VolumeStatus, _ new: HubRPC.VolumeStatus) -> Bool {
        new.revision <= 2 && old.revision > 2
    }

    // MARK: Notify from other devices

    /// `volume.notify` forwarded by the helper; `source` is the device that sent it.
    /// Answers how many events it applied.
    func notify(_ params: HubRPC.VolumeNotifyParams, source: String) -> Int {
        guard let i = remotes.firstIndex(where: { $0.id == source }) else { return 0 }
        var r = remotes[i]
        var applied = 0
        let held = (heldUntil[source] ?? .distantPast) > Date()
        if let status = params.status {
            if held, var s = r.status, let main = s.channels.first(where: { $0.id == "main" }) {
                // A drag is going on here: keep its level, take the rest.
                s = status
                if let j = s.channels.firstIndex(where: { $0.id == "main" }) { s.channels[j].level = main.level }
                r.status = s
            } else {
                r.status = status
            }
            r.problem = nil
            r.online = true
            applied += 1
        }
        if let channels = params.channels, var s = r.status {
            if let rev = params.revision, rev < s.revision, !(rev <= 2 && s.revision > 2) { return 0 }
            for c in channels {
                if held, c.id == "main" { continue }
                if let j = s.channels.firstIndex(where: { $0.id == c.id }) { s.channels[j] = c } else { s.channels.append(c) }
                applied += 1
            }
            if let rev = params.revision { s.revision = rev }
            r.status = s
        } else if params.channels != nil {
            // Changes without a status to apply them to: ask for the whole thing.
            Task { await fetch(source) }
        }
        if r != remotes[i] { remotes[i] = r }
        return applied
    }

    // MARK: Actions

    func setLevel(_ id: String, _ level: Double) {
        update(id) { r in
            guard var s = r.status, let j = s.channels.firstIndex(where: { $0.id == "main" }) else { return }
            s.channels[j].level = min(level, s.channels[j].cap)
            r.status = s
        }
        heldUntil[id] = Date().addingTimeInterval(1)
        pendingLevel[id] = level
        guard !sending.contains(id) else { return }
        sending.insert(id)
        Task {
            while let next = pendingLevel.removeValue(forKey: id) {
                let muted = remotes.first { $0.id == id }?.main?.muted == true
                var params = HubRPC.VolumeSetParams(channel: "main", level: next)
                if muted, next > 0 { params.mute = .off } // dragging up means "I want to hear it"
                await send(id, params)
                try? await Task.sleep(for: .milliseconds(60))
            }
            sending.remove(id)
            heldUntil[id] = Date().addingTimeInterval(0.6)
        }
    }

    func toggleMute(_ id: String) {
        update(id) { r in
            guard var s = r.status, let j = s.channels.firstIndex(where: { $0.id == "main" }) else { return }
            s.channels[j].muted.toggle()
            r.status = s
        }
        Task { await send(id, HubRPC.VolumeSetParams(channel: "main", mute: .toggle)) }
    }

    func step(_ id: String, up: Bool) {
        guard let r = remotes.first(where: { $0.id == id }), let main = r.main else { return }
        let step = r.status?.step ?? 0.05
        setLevel(id, min(max(main.level + (up ? step : -step), 0), 1))
    }

    func setOutput(_ id: String, output: String) {
        update(id) { r in
            guard var s = r.status else { return }
            for j in s.outputs.indices { s.outputs[j].default = s.outputs[j].id == output }
            r.status = s
        }
        #if DEBUG
        if faking { return }
        #endif
        Task {
            do {
                let data = try await HubHelperClient.peerCall(device: id, method: "volume.output",
                                                              params: ["id": output], timeoutMs: 6000)
                let status = try JSONDecoder().decode(HubRPC.VolumeStatus.self, from: data)
                update(id) { $0.status = status; $0.problem = nil }
            } catch {
                await fetch(id)
                update(id) { $0.problem = Self.remoteProblem(error, device: $0) }
            }
        }
    }

    private func send(_ id: String, _ params: HubRPC.VolumeSetParams) async {
        #if DEBUG
        if faking { return }
        #endif
        do {
            let data = try await HubHelperClient.peerCall(device: id, method: "volume.set",
                                                          params: HubVolumeJSON.object(params), timeoutMs: 5000)
            let channel = try JSONDecoder().decode(HubRPC.VolumeChannel.self, from: data)
            update(id) { r in
                guard var s = r.status, let j = s.channels.firstIndex(where: { $0.id == channel.id }) else { return }
                // A drag still running keeps showing the finger's level.
                if pendingLevel[id] != nil { s.channels[j].muted = channel.muted; s.channels[j].cap = channel.cap } else { s.channels[j] = channel }
                r.status = s
                r.problem = nil
            }
        } catch {
            pendingLevel[id] = nil
            update(id) { $0.problem = Self.remoteProblem(error, device: $0) }
            await fetch(id)
        }
    }

    #if DEBUG
    private var faking = false

    /// Agent tests: a pretend tower and phone (no network), so the tab and volume.notify can be
    /// checked without touching real devices. Their actions only change this copy.
    func useFakes() {
        faking = true
        pollTask?.cancel()
        pollTask = nil
        viewers = 0
        problem = nil
        let tower = HubRPC.VolumeStatus(
            channels: [HubRPC.VolumeChannel(cap: 1, icon: "speaker", id: "main", kind: .main, label: "Built-in Audio Analog Stereo", level: 0.42, muted: false),
                       HubRPC.VolumeChannel(cap: 1, id: "app:firefox", kind: .app, label: "Firefox", level: 0.8, muted: false)],
            outputs: [HubRPC.VolumeOutput(default: true, id: "alsa_output.analog", kind: .speakers, label: "Built-in Audio Analog Stereo"),
                      HubRPC.VolumeOutput(default: false, id: "bluez_output.headphones", kind: .bluetooth, label: "WH-1000XM4")],
            revision: 7, step: 0.05)
        let phone = HubRPC.VolumeStatus(
            channels: [HubRPC.VolumeChannel(cap: 0.8, id: "main", kind: .main, label: "Media", level: 0.6, muted: true, steps: 15)],
            outputs: [], revision: 3, step: 0.0667)
        remotes = [Remote(id: "tower", name: "Tower", kind: .tower, online: true, status: tower),
                   Remote(id: "phone", name: "Galaxy S23", kind: .phone, online: true, status: phone),
                   Remote(id: "tablet", name: "Old phone", kind: .phone, online: false, problem: "Old phone is offline")]
    }
    #endif

    // MARK: Words (docs/BRAND.md voice)

    private static func rank(_ kind: HubRPC.HubDeviceKind) -> Int {
        switch kind {
        case .tower: return 0
        case .phone: return 1
        case .mac: return 2
        case .server: return 3
        }
    }

    static func classify(_ error: Error) -> Problem {
        guard let failure = error as? HubHelperClient.Failure else { return .unreachable(error.localizedDescription) }
        switch failure.kind {
        case .noHelper, .helperDown: return .noHelper(failure.message)
        case .rpc(let code):
            let text = failure.message.lowercased()
            if text.contains("not paired") || (code == "module_disabled" && text.contains("peer")) { return .notPaired }
            return .unreachable(failure.message)
        }
    }

    static func remoteProblem(_ error: Error, device: Remote) -> String {
        guard let failure = error as? HubHelperClient.Failure else { return "No answer" }
        if case .rpc(let code) = failure.kind {
            let text = failure.message.lowercased()
            if code == "unknown_method" || code == "module_disabled" || (code == "unavailable" && text.contains("not implemented")) {
                return "No volume control on the \(device.name) app yet"
            }
            if code == "unauthorized" { return "\(device.name) doesn't let this Mac change its volume" }
            if code == "unavailable" && text.contains("windows") { return "Volume isn't available on Windows yet" }
        }
        return device.online ? "\(device.name) didn't answer" : "\(device.name) is offline"
    }
}
