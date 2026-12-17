import SwiftUI

struct QuickControlsBar: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var telemetry: TelemetryModel
    @ObservedObject var engine: CameraEngine
    var compact: Bool = false
    let onOpenSettings: () -> Void
    let onToggleOLEDBlackout: () -> Void

    var body: some View {
        HStack(spacing: compact ? 6 : 8) {
            ControlChip(
                icon: "arrow.up.and.down.righttriangle.up.righttriangle.down",
                label: "Flip V",
                active: settings.flipVertical,
                compact: compact
            ) {
                settings.flipVertical.toggle()
                engine.applyTransformSettings()
            }

            ControlChip(
                icon: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                label: "Flip H",
                active: settings.flipHorizontal,
                compact: compact
            ) {
                settings.flipHorizontal.toggle()
                engine.applyTransformSettings()
            }

            ControlChip(
                icon: "rotate.right",
                label: "\(settings.rotationDegrees)°",
                active: settings.rotationDegrees != 0,
                compact: compact
            ) {
                settings.rotationQuarterTurns = (settings.rotationQuarterTurns + 1) % 4
                engine.applyTransformSettings()
            }

            ControlChip(
                icon: "arrow.triangle.2.circlepath.camera",
                label: settings.cameraLens.shortLabel,
                active: settings.cameraLens == .front,
                compact: compact
            ) {
                engine.cycleCamera()
            }

            // Central Stream / Stop Button
            Button {
                engine.toggleStream()
            } label: {
                let outerSize: CGFloat = compact ? 44 : 54
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: compact ? 2.5 : 3)
                        .frame(width: outerSize, height: outerSize)
                    if telemetry.connectionState.isActive {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.red)
                            .frame(width: compact ? 18 : 22, height: compact ? 18 : 22)
                            .shadow(color: Color.red.opacity(0.6), radius: 5)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: compact ? 34 : 42, height: compact ? 34 : 42)
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, compact ? 4 : 4)

            ControlChip(
                icon: settings.audioEnabled ? "mic.fill" : "mic.slash.fill",
                label: settings.audioEnabled ? "Mic" : "Muted",
                active: true,
                activeTint: settings.audioEnabled ? .green : .red,
                emphasizedBorder: !settings.audioEnabled,
                compact: compact
            ) {
                settings.audioEnabled.toggle()
                engine.applyEncoderSettings()
            }

            ControlChip(
                icon: telemetry.torchLevel > 0.05 ? "flashlight.on.fill" : "flashlight.off.fill",
                label: "Light",
                active: telemetry.torchLevel > 0.05,
                activeTint: .yellow,
                compact: compact
            ) {
                engine.toggleTorch()
            }

            ControlChip(
                icon: "moon.fill",
                label: "Dim",
                active: false,
                compact: compact
            ) {
                onToggleOLEDBlackout()
            }

            ControlChip(
                icon: "slider.horizontal.3",
                label: "Setup",
                active: false,
                compact: compact
            ) {
                onOpenSettings()
            }
        }
        .padding(.horizontal, compact ? 12 : 12)
        .padding(.vertical, compact ? 6 : 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: compact ? 20 : 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 20 : 24, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
    }
}

private struct ControlChip: View {
    let icon: String
    let label: String
    let active: Bool
    var activeTint: Color = .cyan
    var emphasizedBorder: Bool = false
    var compact: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: compact ? 2 : 3) {
                Image(systemName: icon)
                    .font(.system(size: compact ? 14 : 16, weight: .semibold))
                    .foregroundColor(active ? activeTint : .white)
                    .frame(width: compact ? 32 : 34, height: compact ? 25 : 28)
                    .background(
                        RoundedRectangle(cornerRadius: compact ? 8 : 9, style: .continuous)
                            .fill(active ? activeTint.opacity(emphasizedBorder ? 0.28 : 0.22) : Color.white.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: compact ? 8 : 9, style: .continuous)
                            .stroke(emphasizedBorder ? activeTint.opacity(0.75) : Color.clear, lineWidth: 1)
                    )
                Text(label)
                    .font(.system(size: compact ? 8.5 : 9, weight: emphasizedBorder ? .bold : .medium))
                    .foregroundColor(active ? activeTint : .white.opacity(0.8))
                    .lineLimit(1)
            }
            .frame(minWidth: compact ? 34 : 36)
        }
        .buttonStyle(.plain)
    }
}
