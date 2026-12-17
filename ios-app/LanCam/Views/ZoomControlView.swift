import SwiftUI

struct ZoomControlView: View {
    @ObservedObject var telemetry: TelemetryModel
    var compact: Bool = false
    let onSelectZoom: (CGFloat) -> Void

    private var presets: [CGFloat] {
        var list: [CGFloat] = []
        if telemetry.minZoom <= 0.55 { list.append(0.5) }
        list.append(1.0)
        if telemetry.maxZoom >= 2.0 { list.append(2.0) }
        if telemetry.maxZoom >= 3.0 { list.append(3.0) }
        if telemetry.maxZoom >= 5.0 { list.append(5.0) }
        return list
    }

    var body: some View {
        HStack(spacing: compact ? 5 : 8) {
            ForEach(presets, id: \.self) { factor in
                let selected = abs(telemetry.currentZoom - factor) < 0.12
                Button {
                    onSelectZoom(factor)
                } label: {
                    Text(formatZoom(factor))
                        .font(.system(size: compact ? 11 : 12, weight: selected ? .bold : .medium, design: .monospaced))
                        .foregroundColor(selected ? .black : .white)
                        .padding(.horizontal, compact ? 7 : 9)
                        .padding(.vertical, compact ? 4 : 5)
                        .background(
                            Capsule().fill(selected ? Color.yellow : Color.black.opacity(0.45))
                        )
                }
                .buttonStyle(.plain)
            }

            let sliderMin = Double(telemetry.minZoom)
            let sliderMax = Double(max(telemetry.minZoom + 0.1, telemetry.maxZoom))
            Slider(
                value: Binding(
                    get: { min(sliderMax, max(sliderMin, Double(telemetry.currentZoom))) },
                    set: { onSelectZoom(CGFloat($0)) }
                ),
                in: sliderMin...sliderMax
            )
            .tint(.yellow)
            .frame(maxWidth: compact ? 95 : 130)

            Text(String(format: "%.1fx", telemetry.currentZoom))
                .font(.system(size: compact ? 10.5 : 11, weight: .semibold, design: .monospaced))
                .foregroundColor(.yellow)
                .frame(width: compact ? 32 : 36, alignment: .trailing)
        }
        .padding(.horizontal, compact ? 9 : 12)
        .padding(.vertical, compact ? 4 : 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func formatZoom(_ z: CGFloat) -> String {
        if z < 1.0 { return String(format: ".%dx", Int((z * 10).rounded())) }
        return "\(Int(z.rounded()))x"
    }
}
