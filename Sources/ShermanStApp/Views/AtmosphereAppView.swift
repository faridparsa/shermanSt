import SwiftUI

struct AtmosphereAppView: View {
    @ObservedObject var store: BackdropStudioStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                previewHeaderStrip

                glyphPresetSection
                colorPresetSection
                dynamicsSection
                actionsFooter
            }
            .padding(14)
        }
        .background(ObsidianPalette.canvas.opacity(0.65))
    }

    private var previewHeaderStrip: some View {
        let palette = store.config.colorPreset
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.baseColor)
                    .frame(width: 56, height: 44)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(palette.primaryAccent.opacity(0.45), lineWidth: 1)
                    )
                Text(String(store.config.effectiveGlyphRamp.suffix(4)))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.primaryAccent)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("// ATMOSPHERE FIELD ENGINE")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(palette.primaryAccent)
                Text("120 Hz pre-resolved glyph field with pointer trail, click shockwaves & optional CPU reactivity.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                atmosphereActionButton(
                    title: store.config.isPaused ? "Resume" : "Pause",
                    icon: store.config.isPaused ? "play.fill" : "pause.fill",
                    tint: store.config.isPaused ? ObsidianPalette.emerald : ObsidianPalette.amber
                ) {
                    store.config.isPaused.toggle()
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.primaryAccent.opacity(0.22), lineWidth: 1)
        )
    }

    private var glyphPresetSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionTitle("// GLYPH RAMP PRESET")

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 8)], spacing: 8) {
                ForEach(BackdropGlyphPreset.allCases) { preset in
                    let isSelected = store.config.glyphPreset == preset
                    Button {
                        store.config.glyphPreset = preset
                    } label: {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.displayName)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(isSelected ? .white : .primary.opacity(0.85))
                                Text(preset == .custom ? store.config.customGlyphRamp : preset.defaultRamp)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(isSelected ? store.config.colorPreset.primaryAccent : .secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(store.config.colorPreset.primaryAccent)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? store.config.colorPreset.primaryAccent.opacity(0.14) : Color.white.opacity(0.03))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(isSelected ? store.config.colorPreset.primaryAccent.opacity(0.55) : Color.white.opacity(0.08), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if store.config.glyphPreset == .custom {
                HStack(spacing: 8) {
                    Text("Custom Sequence:")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    TextField(" ·∘∙+×*#▓█", text: $store.config.customGlyphRamp)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(ObsidianPalette.terminalBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(ObsidianPalette.cyan.opacity(0.28), lineWidth: 1)
                        )
                }
            }
        }
        .padding(12)
        .obsidianAtmosphereCard()
    }

    private var colorPresetSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionTitle("// COLOR SPECTRUM")

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 8)], spacing: 8) {
                ForEach(BackdropColorPreset.allCases) { preset in
                    let isSelected = store.config.colorPreset == preset
                    Button {
                        store.config.colorPreset = preset
                    } label: {
                        HStack(spacing: 8) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(preset.baseColor)
                                    .frame(width: 22, height: 22)
                                Circle()
                                    .fill(preset.primaryAccent)
                                    .frame(width: 9, height: 9)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(preset.primaryAccent.opacity(0.6), lineWidth: 1)
                            )

                            Text(preset.displayName)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isSelected ? .white : .primary.opacity(0.85))
                                .lineLimit(1)

                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? preset.primaryAccent.opacity(0.16) : Color.white.opacity(0.03))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(isSelected ? preset.primaryAccent.opacity(0.60) : Color.white.opacity(0.08), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .obsidianAtmosphereCard()
    }

    private var dynamicsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("// WAVE, POINTER & SHOCKWAVE DYNAMICS")

            sliderRow(
                label: "Ambient Wave Speed",
                valueText: String(format: "%.2fx", store.config.waveSpeed),
                value: $store.config.waveSpeed,
                range: 0.2...3.0
            )
            sliderRow(
                label: "Resting Glyph Opacity",
                valueText: "\(Int(round(store.config.restingOpacity * 100)))%",
                value: $store.config.restingOpacity,
                range: 0.05...0.25
            )
            sliderRow(
                label: "Pointer Trail Decay",
                valueText: String(format: "%.2fs", store.config.trailDecaySeconds),
                value: $store.config.trailDecaySeconds,
                range: 0.3...2.5
            )
            sliderRow(
                label: "Pointer Brush Radius",
                valueText: "\(Int(round(store.config.brushRadius))) pt",
                value: $store.config.brushRadius,
                range: 60...260
            )
            sliderRow(
                label: "Shockwave Intensity",
                valueText: String(format: "%.2fx", store.config.shockwaveIntensity),
                value: $store.config.shockwaveIntensity,
                range: 0.2...2.0
            )
            sliderRow(
                label: "Shockwave Speed",
                valueText: "\(Int(round(store.config.shockwaveSpeed))) pt/s",
                value: $store.config.shockwaveSpeed,
                range: 160...720
            )
            sliderRow(
                label: "Grid Cell Spacing",
                valueText: "\(Int(round(store.config.cellSpacing))) pt",
                value: $store.config.cellSpacing,
                range: 14...32
            )

            Divider().overlay(Color.white.opacity(0.08))

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Telemetry Reactive Modulation")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Modulate ambient wave velocity with live Host CPU % & active MCP calls")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $store.config.telemetryReactive)
                    .toggleStyle(.obsidian(tint: store.config.colorPreset.primaryAccent))
                    .labelsHidden()
            }
        }
        .padding(12)
        .obsidianAtmosphereCard()
    }

    private var actionsFooter: some View {
        HStack(spacing: 8) {
            atmosphereActionButton(
                title: "Emit Pulse",
                icon: "waveform.path.ecg",
                tint: store.config.colorPreset.primaryAccent
            ) {
                store.emitCenterPulse()
            }

            atmosphereActionButton(
                title: "Burst Ripple (3x)",
                icon: "sparkles",
                tint: ObsidianPalette.teal
            ) {
                store.emitBurstRipple()
            }

            Spacer(minLength: 8)

            atmosphereActionButton(
                title: "Reset",
                icon: "arrow.counterclockwise",
                tint: .white.opacity(0.65)
            ) {
                store.resetDefaults()
            }
        }
        .padding(12)
        .obsidianAtmosphereCard()
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(store.config.colorPreset.primaryAccent)
    }

    private func sliderRow(
        label: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                Spacer()
                Text(valueText)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(store.config.colorPreset.primaryAccent)
            }
            Slider(value: value, in: range)
                .controlSize(.small)
                .tint(store.config.colorPreset.primaryAccent)
        }
    }

    private func atmosphereActionButton(
        title: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.opacity(0.14))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(tint.opacity(0.42), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

private extension View {
    func obsidianAtmosphereCard() -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.white.opacity(0.09), lineWidth: 1)
            )
    }
}
