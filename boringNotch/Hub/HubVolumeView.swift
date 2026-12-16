//
//  HubVolumeView.swift
//  boringNotch
//
//  The open notch's Volume tab (hub docs/VOLUME.md): this Mac, the tower and the phone, one
//  row each with mute, a slider, the level and, where the device has a choice, its output.
//  Every column has a fixed width, so the rows line up whatever a device reports.
//

import SwiftUI

struct HubVolumeView: View {
    @ObservedObject var mixer = HubVolumeMixer.shared
    @ObservedObject var local = HubVolume.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            macRow
            if let problem = mixer.problem {
                problemRow(problem)
            } else {
                ForEach(mixer.remotes) { remote in
                    remoteRow(remote)
                }
                if mixer.remotes.isEmpty {
                    HubVolumeRow(glyph: "hub.mesh", name: "No other devices", caption: "Asking the hub…",
                                 level: nil, muted: false, cap: 1, dimmed: true)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.smooth(duration: 0.25), value: mixer.remotes.map(\.id))
        .onAppear {
            local.start()
            mixer.appeared()
        }
        .onDisappear { mixer.disappeared() }
    }

    // MARK: - Rows

    private var macRow: some View {
        let main = local.channels.first { $0.id == HubVolume.mainID }
        return HubVolumeRow(
            glyph: "hub.mac", name: "This Mac", caption: main?.label ?? "No output",
            level: main?.settable == true ? main?.level : nil, muted: main?.muted ?? false, cap: main?.cap ?? 1,
            outputs: local.outputs.map { HubVolumeOutputChoice(id: $0.id, label: $0.label, isDefault: $0.isDefault) },
            onLevel: { level in
                _ = try? local.set(channel: HubVolume.mainID, level: level, delta: nil,
                                   mute: main?.muted == true && level > 0 ? .off : nil, cap: nil, fromBridge: false)
            },
            onMute: {
                _ = try? local.set(channel: HubVolume.mainID, level: nil, delta: nil, mute: .toggle, cap: nil, fromBridge: false)
            },
            onOutput: { id in _ = try? local.setOutput(id: id) })
    }

    private func remoteRow(_ remote: HubVolumeMixer.Remote) -> some View {
        let main = remote.main
        let caption: String
        if let problem = remote.problem, main == nil || !remote.online {
            caption = problem
        } else if main == nil {
            caption = remote.online ? "Asking…" : "Offline"
        } else {
            caption = main?.label ?? ""
        }
        return HubVolumeRow(
            glyph: remote.kind == .phone ? "hub.phone" : "hub.tower", name: remote.name, caption: caption,
            level: main?.level, muted: main?.muted ?? false, cap: main?.cap ?? 1,
            steps: main?.steps.map { Int($0) },
            outputs: (remote.status?.outputs ?? []).map { HubVolumeOutputChoice(id: $0.id, label: $0.label, isDefault: $0.default) },
            dimmed: main == nil,
            onLevel: { mixer.setLevel(remote.id, $0) },
            onMute: { mixer.toggleMute(remote.id) },
            onOutput: { mixer.setOutput(remote.id, output: $0) })
    }

    @ViewBuilder
    private func problemRow(_ problem: HubVolumeMixer.Problem) -> some View {
        switch problem {
        case .noHelper:
            HubVolumeRow(glyph: "hub.offline", name: "The hub helper isn't running",
                         caption: "Restarting boring.notch starts it again.", level: nil, muted: false, cap: 1, dimmed: true)
        case .notPaired:
            HubVolumeRow(glyph: "hub.pair", name: "This Mac isn't on the hub yet",
                         caption: "Pair the hub helper, then your devices show up here.", level: nil, muted: false, cap: 1, dimmed: true)
        case .unreachable(let reason):
            HubVolumeRow(glyph: "hub.offline", name: "Can't reach the hub", caption: reason,
                         level: nil, muted: false, cap: 1, dimmed: true)
        }
    }
}

struct HubVolumeOutputChoice: Identifiable, Equatable {
    let id: String
    let label: String
    let isDefault: Bool
}

/// One device: glyph, name over its output, mute, slider, level, output picker.
struct HubVolumeRow: View {
    let glyph: String
    let name: String
    let caption: String
    /// nil: no volume to show (offline, not set up, an output without volume control).
    let level: Double?
    let muted: Bool
    let cap: Double
    var steps: Int?
    var outputs: [HubVolumeOutputChoice] = []
    var dimmed = false
    var onLevel: (Double) -> Void = { _ in }
    var onMute: () -> Void = {}
    var onOutput: (String) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 10) {
            Image(glyph)
                .renderingMode(.template).resizable().aspectRatio(contentMode: .fit)
                .frame(width: 18, height: 18)
                .foregroundStyle(.white.opacity(dimmed ? 0.4 : 0.9))
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.08)))
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(dimmed ? 0.6 : 1))
                Text(caption)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .lineLimit(1)
            .frame(width: 150, alignment: .leading)

            HubVolumeIconButton(glyph: muted ? "hub.mute" : "hub.speaker", active: muted, help: muted ? "Unmute" : "Mute", action: onMute)
                .disabled(level == nil)
                .opacity(level == nil ? 0.3 : 1)

            HubVolumeSlider(level: level ?? 0, cap: cap, muted: muted, steps: steps, enabled: level != nil, onChange: onLevel)
                .frame(height: 20)

            Text(level.map { muted ? "Muted" : "\(Int(($0 * 100).rounded()))%" } ?? "–")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(level == nil ? 0.3 : 0.75))
                .frame(width: 40, alignment: .trailing)

            Group {
                if outputs.count > 1 {
                    Menu {
                        ForEach(outputs) { output in
                            Button {
                                onOutput(output.id)
                            } label: {
                                if output.isDefault {
                                    Label(output.label, image: "hub.check")
                                } else {
                                    Text(output.label)
                                }
                            }
                        }
                    } label: {
                        Image("hub.chevron").renderingMode(.template).resizable()
                            .frame(width: 12, height: 12)
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(.white.opacity(0.08)))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Output")
                } else {
                    Color.clear
                }
            }
            .frame(width: 24, height: 24)
        }
        .frame(height: 34)
    }
}

struct HubVolumeIconButton: View {
    let glyph: String
    let active: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(glyph).renderingMode(.template).resizable().aspectRatio(contentMode: .fit)
                .frame(width: 14, height: 14)
                .foregroundStyle(active ? .black : .white.opacity(0.85))
                .frame(width: 26, height: 26)
                .background(Circle().fill(active ? Color.white.opacity(0.9) : Color.white.opacity(hovering ? 0.18 : 0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// A capsule slider: drag or click anywhere on it; the part above the cap is hatched off.
struct HubVolumeSlider: View {
    let level: Double
    let cap: Double
    let muted: Bool
    var steps: Int?
    let enabled: Bool
    let onChange: (Double) -> Void

    @State private var dragLevel: Double?
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let shown = dragLevel ?? level
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.12)).frame(height: hovering || dragLevel != nil ? 8 : 6)
                if cap < 0.999 {
                    Capsule().fill(.white.opacity(0.05))
                        .frame(width: width * (1 - cap), height: hovering || dragLevel != nil ? 8 : 6)
                        .offset(x: width * cap)
                }
                Capsule().fill(.white.opacity(muted ? 0.3 : 0.9))
                    .frame(width: max(width * min(shown, 1), 0), height: hovering || dragLevel != nil ? 8 : 6)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard enabled else { return }
                        let v = snap(min(max(g.location.x / width, 0), cap))
                        if v != dragLevel {
                            dragLevel = v
                            onChange(v)
                        }
                    }
                    .onEnded { _ in dragLevel = nil }
            )
            .onHover { hovering = $0 && enabled }
            .animation(.smooth(duration: 0.15), value: hovering)
        }
        .opacity(enabled ? 1 : 0.35)
    }

    private func snap(_ v: Double) -> Double {
        if let steps, steps > 0 { return (v * Double(steps)).rounded() / Double(steps) }
        return (v * 100).rounded() / 100
    }
}
