import SwiftUI

@available(macOS 15.4, *)
struct FineTuneEqualizer: View {
    let app: FineTuneAudioApp
    let onClose: () -> Void

    @ObservedObject private var audio = FineTuneConnection.shared
    @State private var chosenPresetID: String?
    @State private var presetAction: PresetAction?
    @State private var presetName = ""
    @FocusState private var nameFocused: Bool

    private enum PresetAction {
        case save, rename(FineTuneEQPreset), delete(FineTuneEQPreset)
    }

    private var currentApp: FineTuneAudioApp? { audio.apps.first { $0.id == app.id } }

    private func selectedPreset(for gains: [Double]) -> FineTuneEQPreset? {
        let matches = audio.eqPresets.filter { $0.bandGains == gains }
        return matches.first { $0.id == chosenPresetID } ?? matches.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: "slider.vertical.3")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(StrataColor.ink)
                    .frame(width: 34, height: 34)
                    .background(StrataColor.panel, in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("均衡器", "Equalizer")).font(.system(size: 15, weight: .semibold))
                    Text(currentApp?.name ?? app.name)
                        .font(.system(size: 11)).foregroundStyle(StrataColor.muted).lineLimit(1)
                }
                Spacer(minLength: 2)
                if let enabled = currentApp?.eqEnabled {
                    Toggle(isOn: Binding(get: { enabled }, set: {
                        audio.setEQEnabled(appID: app.id, enabled: $0)
                    })) {
                        Capsule()
                            .fill(enabled ? StrataColor.ink : StrataColor.panel)
                            .overlay(Capsule().strokeBorder(StrataColor.muted.opacity(0.65), lineWidth: 1))
                            .frame(width: 35, height: 20)
                            .overlay(alignment: enabled ? .trailing : .leading) {
                                Circle().fill(enabled ? StrataColor.rail : StrataColor.muted)
                                    .frame(width: 14, height: 14).padding(.horizontal, 3)
                            }
                    }
                    .toggleStyle(.button).buttonStyle(.plain)
                    .accessibilityLabel(tr("启用均衡器", "Enable equalizer"))
                    .help(tr("启用均衡器", "Enable equalizer"))
                }
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain).accessibilityLabel(tr("关闭均衡器", "Close equalizer"))
            }

            if let currentApp, audio.canEditEQ(currentApp), let gains = currentApp.eqBandGains, gains.count == 10 {
                EqualizerBands(gains: gains, enabled: currentApp.eqEnabled == true) { index, gain in
                    audio.setEQBand(appID: app.id, bandIndex: index, gain: gain)
                }
                .focusEffectDisabled()

                if let presetAction {
                    presetForm(presetAction)
                } else {
                    presetControls(selected: selectedPreset(for: gains))
                }
            } else {
                Text(tr("均衡器当前不可用", "Equalizer unavailable"))
                    .font(.system(size: 12)).foregroundStyle(StrataColor.muted)
            }
        }
        .padding(14)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(StrataColor.ink)
        .tint(StrataColor.muted)
        .background(StrataColor.rail)
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("menu-finetune-equalizer")
    }

    private func presetControls(selected: FineTuneEQPreset?) -> some View {
        HStack(spacing: 8) {
            Text(tr("预设", "Preset")).foregroundStyle(StrataColor.muted)
            Spacer()
            Menu {
                let userPresets = audio.eqPresets.filter(\.isUserPreset)
                if !userPresets.isEmpty {
                    Section(tr("我的预设", "My presets")) {
                        presetItems(userPresets, selected: selected)
                    }
                }
                Section(tr("内置预设", "Built-in presets")) {
                    presetItems(audio.eqPresets.filter { !$0.isUserPreset }, selected: selected)
                }
            } label: {
                Text(selected?.name ?? tr("自定义", "Custom")).lineLimit(1)
                    .frame(minWidth: 64, maxWidth: 160, alignment: .leading)
            }
            .menuStyle(.borderlessButton).menuIndicator(.visible)
            .padding(.horizontal, 9).frame(height: 24)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel(tr("均衡器预设", "Equalizer preset"))
            .accessibilityValue(selected?.name ?? tr("自定义", "Custom"))
            Menu {
                Button(tr("存为新预设…", "Save as New Preset…")) {
                    presetName = ""
                    presetAction = .save
                }
                if let selected, selected.isUserPreset {
                    Button(tr("重命名预设…", "Rename Preset…")) {
                        presetName = selected.name
                        presetAction = .rename(selected)
                    }
                    Button(tr("删除预设…", "Delete Preset…")) { presetAction = .delete(selected) }
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 14)).frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(tr("管理预设", "Manage presets")).help(tr("管理预设", "Manage presets"))
        }
        .font(.system(size: 11, weight: .medium))
    }

    private func presetItems(_ presets: [FineTuneEQPreset], selected: FineTuneEQPreset?) -> some View {
        ForEach(presets, id: \.id) { preset in
            Button {
                chosenPresetID = preset.id
                audio.setEQPreset(appID: app.id, presetID: preset.id)
            } label: {
                if selected?.id == preset.id {
                    Label(preset.name, systemImage: "checkmark")
                } else {
                    Text(preset.name)
                }
            }
        }
    }

    @ViewBuilder private func presetForm(_ action: PresetAction) -> some View {
        HStack(spacing: 6) {
            if case let .delete(preset) = action {
                Text(tr("删除「\(preset.name)」？", "Delete “\(preset.name)”?")).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(tr("删除", "Delete"), role: .destructive) {
                    audio.deleteEQPreset(appID: app.id, presetID: preset.id)
                    presetAction = nil
                }
                .foregroundStyle(StrataColor.ink)
            } else {
                TextField(tr("预设名称", "Preset name"), text: $presetName)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 6).frame(height: 21)
                    .background(StrataColor.panel, in: RoundedRectangle(cornerRadius: 5))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(nameFocused ? StrataColor.muted : StrataColor.border)
                            .allowsHitTesting(false)
                    }
                    .focused($nameFocused).onAppear { nameFocused = true }
                    .onSubmit { commitName(action) }
                Button(tr("保存", "Save")) { commitName(action) }
                    .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Button(tr("取消", "Cancel")) { presetAction = nil }
        }
        .controlSize(.small).font(.system(size: 11)).frame(height: 24)
        .onExitCommand { presetAction = nil }
    }

    private func commitName(_ action: PresetAction) {
        let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        switch action {
        case .save: audio.saveEQPreset(appID: app.id, name: name)
        case .rename(let preset): audio.renameEQPreset(appID: app.id, presetID: preset.id, name: name)
        case .delete: return
        }
        presetAction = nil
    }
}

private struct EqualizerBands: View {
    let gains: [Double]
    let enabled: Bool
    let change: (Int, Double) -> Void

    @State private var hoveredBand: Int?
    @FocusState private var focusedBand: Int?
    private let labels = ["32", "64", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    private let plotHeight: CGFloat = 100
    private let inset: CGFloat = 7
    private let axisWidth: CGFloat = 23

    var body: some View {
        VStack(spacing: 7) {
            HStack {
                Text(tr("频段增益", "Band gain"))
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                if enabled, let active = hoveredBand ?? focusedBand {
                    Text("\(labels[active]) Hz   \(formattedGain(gains[active])) dB")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(StrataColor.ink)
                } else {
                    Text("dB").font(.system(size: 10)).foregroundStyle(StrataColor.muted)
                }
            }
            HStack(alignment: .top, spacing: 2) {
                VStack(spacing: 0) {
                    ForEach(["+12", "0", "−12"], id: \.self) { label in
                        if label != "+12" { Spacer(minLength: 0) }
                        Text(label)
                    }
                }
                .frame(width: axisWidth, height: plotHeight, alignment: .trailing)
                .font(.system(size: 9).monospacedDigit()).foregroundStyle(StrataColor.muted)
                .accessibilityHidden(true)
                VStack(spacing: 2) {
                    GeometryReader { geo in
                        let width = geo.size.width / CGFloat(labels.count)
                        ZStack(alignment: .topLeading) {
                            grid(width: geo.size.width, column: width)
                            HStack(spacing: 0) {
                                ForEach(labels.indices, id: \.self) { index in
                                    fader(index, width: width)
                                }
                            }
                        }
                    }
                    .frame(height: plotHeight)
                    HStack(spacing: 0) {
                        ForEach(labels, id: \.self) { frequency in
                            Text(frequency).frame(maxWidth: .infinity)
                        }
                    }
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(StrataColor.muted).accessibilityHidden(true)
                }
            }
            .opacity(enabled ? 1 : 0.47)
            .disabled(!enabled)
        }
        .padding(10)
        .background(StrataColor.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(StrataColor.border, lineWidth: 0.75)
            .allowsHitTesting(false))
    }

    private func y(_ gain: Double) -> CGFloat {
        inset + CGFloat((12 - gain) / 24) * (plotHeight - 2 * inset)
    }

    private func grid(width: CGFloat, column: CGFloat) -> some View {
        Canvas { context, _ in
            for gain in [-12, -6, 0, 6, 12] {
                let level = y(Double(gain))
                var line = Path()
                line.move(to: CGPoint(x: 0, y: level))
                line.addLine(to: CGPoint(x: width, y: level))
                context.stroke(line, with: .color(.white.opacity(gain == 0 ? 0.20 : 0.09)), lineWidth: 0.75)
            }
            var curve = Path()
            for (index, gain) in gains.enumerated() {
                let point = CGPoint(x: (CGFloat(index) + 0.5) * column, y: y(gain))
                if index == 0 { curve.move(to: point) } else { curve.addLine(to: point) }
            }
            context.stroke(curve, with: .color(StrataColor.muted), lineWidth: 1.5)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func fader(_ index: Int, width: CGFloat) -> some View {
        let gain = gains[index]
        let active = enabled && (hoveredBand ?? focusedBand) == index
        let frequency = labels[index] + " Hz"
        return ZStack {
            Capsule().fill(Color.white.opacity(0.13))
                .frame(width: 2, height: plotHeight - 2 * inset)
            Circle().fill(active ? Color.white : StrataColor.muted)
                .background {
                    if focusedBand == index {
                        Circle().strokeBorder(.white.opacity(0.40), lineWidth: 1).padding(-3)
                    }
                }
                .frame(width: active ? 12 : 9, height: active ? 12 : 9)
                .position(x: width / 2, y: y(gain))
        }
        .frame(width: width, height: plotHeight)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
            focusedBand = index
            let rawGain = 12 - Double((drag.location.y - inset) / (plotHeight - 2 * inset)) * 24
            let newGain = min(12, max(-12, (rawGain * 2).rounded() / 2))
            if newGain != gain { change(index, newGain) }
        })
        .focusable().focused($focusedBand, equals: index)
        .onMoveCommand { direction in
            switch direction {
            case .up: change(index, min(12, gain + 0.5))
            case .down: change(index, max(-12, gain - 0.5))
            case .left: focusedBand = max(0, index - 1)
            case .right: focusedBand = min(labels.count - 1, index + 1)
            default: break
            }
        }
        .onHover { entered in
            if entered { hoveredBand = index } else if hoveredBand == index { hoveredBand = nil }
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { gain }, set: { change(index, $0) }), in: -12...12, step: 0.5)
                .accessibilityLabel(frequency)
                .accessibilityValue(formattedGain(gain) + " dB")
        }
        .help("\(frequency) · \(formattedGain(gain)) dB")
    }

    private func formattedGain(_ gain: Double) -> String {
        let value = gain.formatted(.number.locale(AppLanguage.current.locale).precision(.fractionLength(0...1)))
        return gain > 0 ? "+" + value : value
    }
}
