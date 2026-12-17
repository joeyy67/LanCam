import SwiftUI

struct QuickControlsBar: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var telemetry: TelemetryModel
    @ObservedObject var engine: CameraEngine
    let onOpenSettings: () -> Void
    let onToggleOLEDBlackout: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ControlChip(
                icon: "arrow.up.and.down.righttriangle.up.righttriangle.down",
                label: "Flip V",
                active: settings.flipVertical
            ) {
                settings.flipVertical.toggle()
                engine.applyTransformSettings()
            }

            ControlChip(
                icon: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                label: "Flip H",
                active: settings.flipHorizontal
            ) {
                settings.flipHorizontal.toggle()
                engine.applyTransformSettings()
            }

            ControlChip(
                icon: "rotate.right",
                label: "\(settings.rotationDegrees)°",
                active: settings.rotationDegrees != 0
            ) {
                settings.rotationQuarterTurns = (settings.rotationQuarterTurns + 1) % 4
                engine.applyTransformSettings()
            }

            ControlChip(
                icon: "arrow.triangle.2.circlepath.camera",
                label: settings.cameraLens.shortLabel,
                active: settings.cameraLens == .front
            ) {
                engine.cycleCamera()
            }

            // Central Stream / Stop Button
            Button {
                engine.toggleStream()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 3)
                        .frame(width: 54, height: 54)
                    if telemetry.connectionState.isActive {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.red)
                            .frame(width: 22, height: 22)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 42, height: 42)
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4)

            ControlChip(
                icon: settings.audioEnabled ? "mic.fill" : "mic.slash.fill",
                label: settings.audioEnabled ? "Mic" : "Muted",
                active: settings.audioEnabled,
                activeTint: .green
            ) {
                settings.audioEnabled.toggle()
                engine.applyEncoderSettings()
            }

            ControlChip(
                icon: telemetry.torchLevel > 0.05 ? "flashlight.on.fill" : "flashlight.off.fill",
                label: "Light",
                active: telemetry.torchLevel > 0.05,
                activeTint: .yellow
            ) {
                engine.toggleTorch()
            }

            ControlChip(
                icon: "moon.fill",
                label: "Dim",
                active: false
            ) {
                onToggleOLEDBlackout()
            }

            ControlChip(
                icon: "slider.horizontal.3",
                label: "Setup",
                active: false
            ) {
                onOpenSettings()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
    }
}

private struct ControlChip: View {
    let icon: String
    let label: String
    let active: Bool
    var activeTint: Color = .cyan
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(active ? activeTint : .white)
                    .frame(width: 34, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(active ? activeTint.opacity(0.22) : Color.white.opacity(0.08))
                    )
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(active ? activeTint : .white.opacity(0.8))
                    .lineLimit(1)
            }
            .frame(minWidth: 36)
        }
        .buttonStyle(.plain)
    }
}
