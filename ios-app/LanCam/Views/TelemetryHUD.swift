import SwiftUI

struct TelemetryHUD: View {
    @ObservedObject var telemetry: TelemetryModel
    @ObservedObject var settings: AppSettings

    private var latencyColor: Color {
        let total = telemetry.estimatedTotalLatencyMs
        if !telemetry.connectionState.isConnected { return .gray }
        if total < 28 { return .green }
        if total < 55 { return .yellow }
        return .red
    }

    private var statusColor: Color {
        switch telemetry.connectionState {
        case .connected: return .red
        case .connecting: return .orange
        case .error: return .yellow
        case .disconnected: return .gray
        }
    }

    private var liveAudioKbps: Double {
        max(telemetry.txAudioKbps, telemetry.rxAudioKbps)
    }

    private var compactAudioRateText: String {
        if !telemetry.connectionState.isConnected { return "--M" }
        return String(format: "%.2fM", liveAudioKbps / 1000.0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Compact always-visible telemetry pill
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    settings.showDetailedHUD.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: statusColor.opacity(0.8), radius: 4)

                    Text(telemetry.connectionState.isConnected ? "LIVE" : "IDLE")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)

                    Divider().frame(height: 12).background(Color.white.opacity(0.25))

                    HStack(spacing: 3) {
                        Image(systemName: "video.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.cyan)
                        Text(String(format: "%.1fM", telemetry.txVideoMbps))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }

                    if settings.audioEnabled {
                        Divider().frame(height: 12).background(Color.white.opacity(0.25))
                        HStack(spacing: 3) {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 10))
                                .foregroundColor(.green)
                            Text(compactAudioRateText)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        }
                    }

                    Divider().frame(height: 12).background(Color.white.opacity(0.25))

                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10))
                            .foregroundColor(latencyColor)
                        Text(telemetry.connectionState.isConnected
                             ? String(format: "%.0fms", telemetry.estimatedTotalLatencyMs)
                             : "--ms")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(latencyColor)
                    }

                    Divider().frame(height: 12).background(Color.white.opacity(0.25))

                    Text(String(format: "%.0ffps", telemetry.txFps))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(0.9))

                    if settings.audioEnabled {
                        Divider().frame(height: 12).background(Color.white.opacity(0.25))
                        AudioVUMeter(levelDb: telemetry.audioLevelDb)
                    }

                    Image(systemName: settings.showDetailedHUD ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white.opacity(0.6))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundColor(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
            }
            .buttonStyle(.plain)

            // Expanded pro diagnostics drawer
            if settings.showDetailedHUD {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(telemetry.connectionState.label)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.9))
                        Spacer()
                        Text("\(telemetry.activeResolutionText) • \(settings.videoCodec.rawValue)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.cyan)
                    }

                    Divider().background(Color.white.opacity(0.15))

                    HStack(spacing: 14) {
                        StatCell(title: "RTT", value: String(format: "%.1f ms", telemetry.rttMs))
                        StatCell(title: "ENC", value: String(format: "%.1f ms", telemetry.encodeMs))
                        StatCell(title: "PC DEC", value: String(format: "%.1f ms", telemetry.decodeMs))
                        StatCell(title: "TOTAL", value: String(format: "%.0f ms", telemetry.estimatedTotalLatencyMs), tint: latencyColor)
                    }

                    HStack(spacing: 14) {
                        StatCell(title: "VIDEO", value: String(format: "%.2f Mbps", telemetry.txVideoMbps))
                        StatCell(title: "AUDIO", value: settings.audioEnabled
                                 ? String(format: "%.2fM (%.0fk)", liveAudioKbps / 1000.0, liveAudioKbps)
                                 : "MUTED")
                        StatCell(title: "PC FPS", value: String(format: "%.1f", telemetry.rxFps))
                        StatCell(title: "BATT", value: "\(Int((telemetry.batteryLevel * 100).rounded()))% \(telemetry.thermalLabel)")
                    }
                }
                .padding(11)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1)
                )
                .frame(maxWidth: 360)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

private struct StatCell: View {
    let title: String
    let value: String
    var tint: Color = .white

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(tint)
        }
    }
}

struct AudioVUMeter: View {
    let levelDb: Float // -60 .. 0

    private var normalized: CGFloat {
        CGFloat(max(0, min(1, (levelDb + 55.0) / 55.0)))
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { idx in
                let threshold = CGFloat(idx + 1) / 5.0
                let active = normalized >= threshold - 0.12
                let barColor: Color = idx == 4 ? .red : (idx == 3 ? .yellow : .green)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(active ? barColor : Color.white.opacity(0.2))
                    .frame(width: 3, height: CGFloat(5 + idx * 2))
            }
        }
        .frame(height: 13, alignment: .bottom)
    }
}
