import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var settings: AppSettings
    @StateObject private var telemetry: TelemetryModel
    @StateObject private var bonjour: BonjourBrowser
    @StateObject private var engine: CameraEngine

    @State private var showSettings = false
    @State private var oledBlackout = false
    @State private var pinchStartZoom: CGFloat?
    @State private var focusPoint: CGPoint?
    @State private var showFocusReticle = false

    init() {
        let s = AppSettings()
        let t = TelemetryModel()
        let b = BonjourBrowser()
        let e = CameraEngine(settings: s, telemetry: t, bonjour: b)
        _settings = StateObject(wrappedValue: s)
        _telemetry = StateObject(wrappedValue: t)
        _bonjour = StateObject(wrappedValue: b)
        _engine = StateObject(wrappedValue: e)
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                // Live GPU-transformed Metal Preview (matches PC output 1:1)
                MetalPreviewView(renderer: engine.previewRenderer, device: engine.processor.mtlDevice)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                if pinchStartZoom == nil {
                                    pinchStartZoom = telemetry.currentZoom
                                }
                                let target = (pinchStartZoom ?? 1.0) * value
                                engine.setDisplayZoom(target)
                            }
                            .onEnded { _ in
                                pinchStartZoom = nil
                            }
                    )
                    .onTapGesture { location in
                        let norm = CGPoint(
                            x: max(0, min(1, location.x / max(1, geo.size.width))),
                            y: max(0, min(1, location.y / max(1, geo.size.height)))
                        )
                        engine.focusAndExpose(at: norm)
                        focusPoint = location
                        withAnimation(.easeOut(duration: 0.15)) {
                            showFocusReticle = true
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
                            withAnimation(.easeIn(duration: 0.25)) {
                                showFocusReticle = false
                            }
                        }
                    }

                if showFocusReticle, let pt = focusPoint {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.yellow, lineWidth: 2)
                        .frame(width: 68, height: 68)
                        .position(pt)
                        .transition(.scale.combined(with: .opacity))
                }

                // Permission Error Banner
                if let err = engine.permissionError {
                    VStack(spacing: 12) {
                        Image(systemName: "camera.badge.ellipsis")
                            .font(.system(size: 40))
                            .foregroundColor(.yellow)
                        Text(err)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.white)
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .padding()
                }

                // Studio HUD & Controls Overlay (respects safe area so notch never clips controls)
                if !oledBlackout {
                    if isLandscape {
                        landscapeOverlay
                    } else {
                        portraitOverlay
                    }
                } else {
                    // OLED Screen Saver Mode: pure #000000 black to save power & heat during long streams
                    Color.black
                        .ignoresSafeArea()
                        .overlay(
                            VStack(spacing: 6) {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(telemetry.connectionState.isConnected ? Color.red.opacity(0.6) : Color.gray.opacity(0.4))
                                        .frame(width: 7, height: 7)
                                    Text(telemetry.connectionState.isConnected
                                         ? String(format: "LIVE • %.1f Mbps • %.0f ms • %.0f fps",
                                                  telemetry.txVideoMbps,
                                                  telemetry.estimatedTotalLatencyMs,
                                                  telemetry.txFps)
                                         : "OLED DIM • TAP ANYWHERE TO WAKE")
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.28))
                                }
                                Text("Tap screen to restore preview")
                                    .font(.system(size: 10))
                                    .foregroundColor(.white.opacity(0.16))
                            }
                        )
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                oledBlackout = false
                            }
                        }
                }
            }
            .onChange(of: geo.size) { _ in
                engine.updateVideoOrientation()
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) {
            SettingsSheet(
                settings: settings,
                telemetry: telemetry,
                bonjour: bonjour,
                engine: engine
            )
        }
        .onAppear {
            engine.start()
            engine.updateVideoOrientation()
        }
        .onDisappear {
            engine.stop()
        }
        .onChange(of: oledBlackout) { dimmed in
            engine.setPreviewEnabled(!dimmed)
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                engine.handleSceneActive()
                engine.updateVideoOrientation()
            case .inactive:
                engine.handleSceneInactive(isBackground: false)
            case .background:
                engine.handleSceneInactive(isBackground: true)
            @unknown default:
                break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            engine.updateVideoOrientation()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                engine.updateVideoOrientation()
            }
        }
        .onReceive(bonjour.$servers) { servers in
            engine.tryAutoConnectIfNeeded(discovered: servers)
        }
    }

    // MARK: - Portrait Layout

    private var portraitOverlay: some View {
        VStack {
            HStack(alignment: .top) {
                TelemetryHUD(telemetry: telemetry, settings: settings)
                Spacer()
                quickConnectBadge
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            Spacer()

            VStack(spacing: 10) {
                if telemetry.maxZoom > telemetry.minZoom + 0.05 {
                    ZoomControlView(telemetry: telemetry) { zoom in
                        engine.setDisplayZoom(zoom)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    QuickControlsBar(
                        settings: settings,
                        telemetry: telemetry,
                        engine: engine,
                        compact: false,
                        onOpenSettings: { showSettings = true },
                        onToggleOLEDBlackout: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                oledBlackout = true
                            }
                        }
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
    }

    // MARK: - Landscape Layout (Clean, Unobstructed 16:9 Studio View)

    private var landscapeOverlay: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                TelemetryHUD(telemetry: telemetry, settings: settings)

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 6) {
                    quickConnectBadge

                    if telemetry.maxZoom > telemetry.minZoom + 0.05 {
                        ZoomControlView(telemetry: telemetry, compact: true) { zoom in
                            engine.setDisplayZoom(zoom)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            Spacer(minLength: 0)

            ViewThatFits(in: .horizontal) {
                landscapeControlsBar
                ScrollView(.horizontal, showsIndicators: false) {
                    landscapeControlsBar
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
    }

    private var landscapeControlsBar: some View {
        QuickControlsBar(
            settings: settings,
            telemetry: telemetry,
            engine: engine,
            compact: true,
            onOpenSettings: { showSettings = true },
            onToggleOLEDBlackout: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    oledBlackout = true
                }
            }
        )
    }

    @ViewBuilder
    private var quickConnectBadge: some View {
        if !telemetry.connectionState.isActive, let first = bonjour.servers.first {
            Button {
                engine.connectToServer(first)
            } label: {
                Label(first.name, systemImage: "bolt.horizontal.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.cyan, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }
}
