import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var telemetry: TelemetryModel
    @ObservedObject var bonjour: BonjourBrowser
    @ObservedObject var engine: CameraEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                // MARK: - Discovered PCs (Bonjour)
                Section {
                    if bonjour.servers.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Searching for LanCam PC on LAN…")
                                .foregroundColor(.secondary)
                        }
                    } else {
                        ForEach(bonjour.servers) { server in
                            Button {
                                engine.connectToServer(server)
                                dismiss()
                            } label: {
                                HStack {
                                    Image(systemName: "desktopcomputer")
                                        .foregroundColor(.cyan)
                                    VStack(alignment: .leading) {
                                        Text(server.name).foregroundColor(.primary)
                                        Text("Auto-discovered via Bonjour (_lancam._tcp)")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Text("Connect")
                                        .font(.caption.bold())
                                        .foregroundColor(.cyan)
                                }
                            }
                        }
                    }

                    HStack {
                        Text("Manual Host IP")
                        TextField("e.g. 192.168.0.131", text: $settings.hostIP)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                    }

                    HStack {
                        Text("Port")
                        TextField("5942", value: $settings.port, format: .number.grouping(.never))
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }

                    Toggle("Auto-Connect on Launch", isOn: $settings.autoConnect)

                    Button {
                        engine.connectManual()
                        dismiss()
                    } label: {
                        Label("Connect to Manual IP", systemImage: "bolt.horizontal.circle.fill")
                    }
                } header: {
                    Text("Linux PC Receiver")
                } footer: {
                    Text("Connect your iPhone to your Raspberry Pi 5 GHz Wi-Fi AP (Auto-Join enabled) for lowest latency and automatic discovery.")
                }

                // MARK: - Wi-Fi Helper
                Section("Wi-Fi Hotspot") {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("Open iOS Settings (Switch to Pi 5 GHz Wi-Fi)", systemImage: "wifi")
                    }
                }

                // MARK: - Video Settings
                Section("Video Stream") {
                    Picker("Resolution", selection: Binding(
                        get: { settings.resolution },
                        set: { settings.resolution = $0; engine.reconfigureCamera() }
                    )) {
                        ForEach(VideoResolutionPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }

                    Picker("Frame Rate", selection: Binding(
                        get: { settings.fps },
                        set: { settings.fps = $0; engine.reconfigureCamera() }
                    )) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    .pickerStyle(.segmented)

                    Picker("Codec", selection: Binding(
                        get: { settings.videoCodec },
                        set: { settings.videoCodec = $0; engine.applyEncoderSettings() }
                    )) {
                        ForEach(VideoCodecChoice.allCases) { codec in
                            Text(codec.rawValue).tag(codec)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Target Bitrate")
                            Spacer()
                            Text(String(format: "%.0f Mbps", settings.videoBitrateMbps))
                                .font(.body.monospacedDigit())
                                .foregroundColor(.cyan)
                        }
                        Slider(value: $settings.videoBitrateMbps, in: 4...30, step: 1) { editing in
                            if !editing {
                                engine.applyEncoderSettings()
                            }
                        }
                    }

                    Picker("Stabilization", selection: Binding(
                        get: { settings.stabilization },
                        set: { settings.stabilization = $0; engine.reconfigureCamera() }
                    )) {
                        ForEach(StabilizationChoice.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                }

                // MARK: - Audio Settings
                Section {
                    Toggle("Enable Microphone Stream", isOn: Binding(
                        get: { settings.audioEnabled },
                        set: { settings.audioEnabled = $0; engine.applyEncoderSettings() }
                    ))

                    Picker("Audio Mode", selection: Binding(
                        get: { settings.audioCodecMode },
                        set: { settings.audioCodecMode = $0; engine.applyEncoderSettings() }
                    )) {
                        ForEach(AudioCodecMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if settings.audioCodecMode.isPCM {
                        HStack {
                            Text("Audio Bitrate")
                            Spacer()
                            Text("0.77 Mbps (768 kbps • Uncompressed)")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    } else {
                        VStack(alignment: .leading) {
                            HStack {
                                Text("Audio Bitrate")
                                Spacer()
                                Text(String(format: "%.2f Mbps (%d kbps)",
                                            settings.audioBitrateKbps / 1000.0,
                                            Int(settings.audioBitrateKbps.rounded())))
                                    .font(.body.monospacedDigit())
                            }
                            Slider(value: $settings.audioBitrateKbps, in: 128...320, step: 16) { editing in
                                if !editing {
                                    engine.applyEncoderSettings()
                                }
                            }
                        }
                    }

                    Picker("Mic Processing", selection: Binding(
                        get: { settings.audioInputProfile },
                        set: { settings.audioInputProfile = $0; engine.applyAudioHardwareSettings() }
                    )) {
                        ForEach(AudioInputProfile.allCases) { profile in
                            Text(profile.rawValue).tag(profile)
                        }
                    }

                    Picker("Microphone Capsule", selection: Binding(
                        get: { settings.micCapsule },
                        set: { settings.micCapsule = $0; engine.applyAudioHardwareSettings() }
                    )) {
                        ForEach(MicCapsuleChoice.allCases) { capsule in
                            Text(capsule.rawValue).tag(capsule)
                        }
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Mic Gain")
                            Spacer()
                            Text(String(format: "%.1fx", settings.micGain))
                                .font(.body.monospacedDigit())
                        }
                        Slider(value: $settings.micGain, in: 0.5...3.0, step: 0.1) { editing in
                            if !editing {
                                engine.applyEncoderSettings()
                            }
                        }
                    }
                } header: {
                    Text("Audio Stream (48 kHz)")
                } footer: {
                    Text("Studio Raw (No DSP) disables iOS auto-gain/compression for natural 48 kHz studio audio; try Bottom (Main Voice) if the phone sits on a desk stand. Hardware capture is locked to 48 kHz with mastering-grade resampling fallback.")
                }

                // MARK: - Camera Optics & Transforms
                Section("Camera Optics & Transforms") {
                    Picker("Camera Lens", selection: Binding(
                        get: { settings.cameraLens },
                        set: { settings.cameraLens = $0; engine.reconfigureCamera() }
                    )) {
                        ForEach(CameraLensChoice.allCases) { lens in
                            Text(lens.displayName).tag(lens)
                        }
                    }

                    Toggle("Mirror Vertically (Flip V)", isOn: Binding(
                        get: { settings.flipVertical },
                        set: { settings.flipVertical = $0; engine.applyTransformSettings() }
                    ))

                    Toggle("Mirror Horizontally (Flip H)", isOn: Binding(
                        get: { settings.flipHorizontal },
                        set: { settings.flipHorizontal = $0; engine.applyTransformSettings() }
                    ))

                    Picker("Rotation", selection: Binding(
                        get: { settings.rotationQuarterTurns },
                        set: { settings.rotationQuarterTurns = $0; engine.applyTransformSettings() }
                    )) {
                        Text("0°").tag(0)
                        Text("90°").tag(1)
                        Text("180°").tag(2)
                        Text("270°").tag(3)
                    }
                    .pickerStyle(.segmented)

                    Toggle("Lock Focus & Exposure (AF/AE)", isOn: Binding(
                        get: { telemetry.focusExposureLocked },
                        set: { engine.setFocusExposureLock($0) }
                    ))

                    Toggle("Lock White Balance", isOn: Binding(
                        get: { telemetry.whiteBalanceLocked },
                        set: { engine.setWhiteBalanceLock($0) }
                    ))

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Exposure Compensation")
                            Spacer()
                            Text(String(format: "%+.1f EV", telemetry.exposureBias))
                                .font(.body.monospacedDigit())
                        }
                        Slider(
                            value: Binding(
                                get: { Double(telemetry.exposureBias) },
                                set: { engine.setExposureBias(Float($0)) }
                            ),
                            in: -2.0...2.0,
                            step: 0.1
                        )
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Torch Brightness")
                            Spacer()
                            Text("\(Int((telemetry.torchLevel * 100).rounded()))%")
                                .font(.body.monospacedDigit())
                        }
                        Slider(
                            value: Binding(
                                get: { Double(telemetry.torchLevel) },
                                set: { engine.setTorchLevel(Float($0)) }
                            ),
                            in: 0.0...1.0,
                            step: 0.05
                        )
                    }
                }
            }
            .navigationTitle("LanCam Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                        .bold()
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
