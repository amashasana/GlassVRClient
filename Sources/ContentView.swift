import SwiftUI

struct ContentView: View {
    @StateObject private var streamer = ARKitPoseStreamer()
    @StateObject private var videoRx = VideoStreamReceiver()

    @AppStorage("pcHost") private var pcHost: String = "192.168.8.137"
    @AppStorage("mountMode") private var mountModeRaw: Int = MountMode.landscapeLeft.rawValue
    @AppStorage("flip180") private var flip180: Bool = false
    @AppStorage("eyeOffsetEnabled") private var eyeOffsetEnabled: Bool = true
    @AppStorage("resPreset") private var resPresetRaw: Int = StreamResolutionPreset.med1024.rawValue
    @AppStorage("targetFps") private var targetFps: Int = 60
    @AppStorage("bitrateMbps") private var bitrateMbps: Double = 3.5
    @AppStorage("upscalerEnabled") private var upscalerEnabled: Bool = true
    @AppStorage("sharpness") private var sharpness: Double = 0.65
    @AppStorage("lensEnabled") private var lensEnabled: Bool = false
    @AppStorage("lensK1") private var lensK1: Double = 0.22
    @AppStorage("lensK2") private var lensK2: Double = 0.08
    @AppStorage("lensZoom") private var lensZoom: Double = 1.0

    @State private var showTunePanel: Bool = false

    var body: some View {
        let mountMode = MountMode(rawValue: mountModeRaw) ?? .landscapeLeft
        let resPreset = StreamResolutionPreset(rawValue: resPresetRaw) ?? .med1024

        if streamer.isStreaming {
            ZStack(alignment: .topLeading) {
                StereoMetalView(
                    receiver: videoRx,
                    flip180: flip180,
                    targetFps: targetFps,
                    lensEnabled: lensEnabled,
                    lensK1: Float(lensK1),
                    lensK2: Float(lensK2),
                    lensZoom: Float(lensZoom),
                    upscalerEnabled: upscalerEnabled,
                    sharpness: Float(sharpness)
                )
                .ignoresSafeArea()

                HStack(spacing: 8) {
                    Button("Exit VR") {
                        videoRx.stop()
                        streamer.stop()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.65))
                    .foregroundColor(.white)
                    .cornerRadius(8)

                    Button(flip180 ? "Flip: 180°" : "Flip: 0°") {
                        flip180.toggle()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(flip180 ? Color.blue.opacity(0.8) : Color.black.opacity(0.65))
                    .foregroundColor(.white)
                    .cornerRadius(8)

                    Button(showTunePanel ? "Hide Tune" : "Res/Lens/Upscale") {
                        showTunePanel.toggle()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(showTunePanel ? Color.green.opacity(0.75) : Color.black.opacity(0.65))
                    .foregroundColor(.white)
                    .cornerRadius(8)

                    Text("Tx:\(streamer.packetCount) Rx:\(videoRx.decodedFrames) \(videoRx.streamResolution) @\(targetFps)Hz [\(streamer.thermalLabel)]")
                        .font(.caption2.monospaced())
                        .padding(6)
                        .background(Color.black.opacity(0.55))
                        .foregroundColor(.white)
                        .cornerRadius(6)
                }
                .padding()

                if showTunePanel {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Stream Resolution (Live)")
                            .font(.caption.bold())
                        Picker("Resolution", selection: $resPresetRaw) {
                            ForEach(StreamResolutionPreset.allCases) { p in
                                Text(p.label).tag(p.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: resPresetRaw) { _ in pushStreamConfig() }

                        HStack {
                            Text(String(format: "Bitrate: %.1f Mbps", bitrateMbps))
                                .font(.caption2.monospaced())
                                .frame(width: 112, alignment: .leading)
                            Slider(value: $bitrateMbps, in: 1.5...8.0, step: 0.5)
                                .onChange(of: bitrateMbps) { _ in pushStreamConfig() }
                        }

                        Divider().background(Color.white.opacity(0.3))

                        HStack {
                            Toggle("Metal Upscaler", isOn: $upscalerEnabled).font(.caption.bold())
                        }
                        if upscalerEnabled {
                            HStack {
                                Text(String(format: "Sharp: %.2f", sharpness)).font(.caption2.monospaced()).frame(width: 72, alignment: .leading)
                                Slider(value: $sharpness, in: 0.0...1.0, step: 0.05)
                            }
                        }

                        Divider().background(Color.white.opacity(0.3))

                        HStack {
                            Toggle("VR Box Lens Warp", isOn: $lensEnabled).font(.caption.bold())
                            Spacer()
                            Button("Preset") {
                                lensEnabled = true
                                lensK1 = 0.22
                                lensK2 = 0.08
                                lensZoom = 1.0
                            }
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.8))
                            .cornerRadius(5)
                        }
                        if lensEnabled {
                            HStack {
                                Text(String(format: "K1: %.2f", lensK1)).font(.caption2.monospaced()).frame(width: 68, alignment: .leading)
                                Slider(value: $lensK1, in: -0.50...0.50, step: 0.01)
                            }
                            HStack {
                                Text(String(format: "K2: %.2f", lensK2)).font(.caption2.monospaced()).frame(width: 68, alignment: .leading)
                                Slider(value: $lensK2, in: -0.30...0.30, step: 0.01)
                            }
                            HStack {
                                Text(String(format: "Zoom: %.2fx", lensZoom)).font(.caption2.monospaced()).frame(width: 68, alignment: .leading)
                                Slider(value: $lensZoom, in: 0.70...1.30, step: 0.02)
                            }
                        }
                    }
                    .padding(10)
                    .frame(width: 340)
                    .background(Color.black.opacity(0.86))
                    .foregroundColor(.white)
                    .cornerRadius(10)
                    .padding(.top, 52)
                    .padding(.leading, 16)
                }
            }
            .statusBar(hidden: true)
        } else {
            ScrollView {
                VStack(spacing: 12) {
                    Text("ARKit 6DoF SteamVR")
                        .font(.title2.bold())

                    VStack(alignment: .leading, spacing: 4) {
                        Text("PC IPv4 Address")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("192.168.8.137", text: $pcHost)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.decimalPad)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Phone Mount Orientation")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Picker("Mount", selection: $mountModeRaw) {
                            ForEach(MountMode.allCases) { mode in
                                Text(mode.label).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Stream Resolution (Lower = Less Lag)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Picker("Resolution", selection: $resPresetRaw) {
                            ForEach(StreamResolutionPreset.allCases) { p in
                                Text(p.label).tag(p.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Display & Stream Refresh Rate")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Picker("Refresh Rate", selection: $targetFps) {
                            Text("30 Hz").tag(30)
                            Text("60 Hz").tag(60)
                            Text("90 Hz").tag(90)
                            Text("120 Hz").tag(120)
                        }
                        .pickerStyle(.segmented)
                    }

                    HStack {
                        Text(String(format: "Wi-Fi Bitrate: %.1f Mbps (10 Mbps max)", bitrateMbps))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    Slider(value: $bitrateMbps, in: 1.5...8.0, step: 0.5)

                    Toggle("Metal Sharpening Upscaler", isOn: $upscalerEnabled)
                    if upscalerEnabled {
                        HStack {
                            Text(String(format: "Sharpness: %.2f", sharpness)).font(.caption.monospaced()).frame(width: 110, alignment: .leading)
                            Slider(value: $sharpness, in: 0.0...1.0, step: 0.05)
                        }
                    }

                    Toggle("Camera-to-Eyes Pivot Offset (6 cm)", isOn: $eyeOffsetEnabled)
                        .onChange(of: eyeOffsetEnabled) { val in
                            streamer.setEyeOffsetEnabled(val)
                        }

                    Toggle("Flip View 180° (Upside Down)", isOn: $flip180)

                    Toggle("VR Box Lens Distortion Fix", isOn: $lensEnabled)
                    if lensEnabled {
                        HStack {
                            Text(String(format: "K1: %.2f", lensK1)).font(.caption.monospaced()).frame(width: 72, alignment: .leading)
                            Slider(value: $lensK1, in: -0.50...0.50, step: 0.01)
                        }
                        HStack {
                            Text(String(format: "K2: %.2f", lensK2)).font(.caption.monospaced()).frame(width: 72, alignment: .leading)
                            Slider(value: $lensK2, in: -0.30...0.30, step: 0.01)
                        }
                        HStack {
                            Text(String(format: "Zoom: %.2fx", lensZoom)).font(.caption.monospaced()).frame(width: 72, alignment: .leading)
                            Slider(value: $lensZoom, in: 0.70...1.30, step: 0.02)
                        }
                    }

                    Text(streamer.statusText)
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    Button(action: {
                        let bps = UInt32(bitrateMbps * 1_000_000.0)
                        videoRx.start(port: 9945)
                        streamer.start(pcHost: pcHost, pcPort: 9944, mount: mountMode, eyeOffset: eyeOffsetEnabled,
                                       streamWidth: resPreset.width, streamHeight: resPreset.height,
                                       targetFps: UInt32(targetFps), bitrateBps: bps)
                    }) {
                        Text("Start VR Stream")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.blue)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                    }
                }
                .padding()
            }
        }
    }

    private func pushStreamConfig() {
        let resPreset = StreamResolutionPreset(rawValue: resPresetRaw) ?? .med1024
        let bps = UInt32(bitrateMbps * 1_000_000.0)
        streamer.sendStreamConfig(width: resPreset.width, height: resPreset.height, fps: UInt32(targetFps), bitrateBps: bps)
    }
}
