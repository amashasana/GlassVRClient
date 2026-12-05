import ARKit
import AVFoundation
import Foundation
import Network
import UIKit
import simd

enum MountMode: Int, CaseIterable, Identifiable {
    case landscapeLeft = 0   // 90 deg CCW (top/notch on left, charging port on right)
    case landscapeRight = 1  // 90 deg CW  (top/notch on right, charging port on left)
    case portrait = 2        // Upright 0 deg

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .landscapeLeft: return "Landscape L (-90°)"
        case .landscapeRight: return "Landscape R (+90°)"
        case .portrait: return "Portrait (0°)"
        }
    }

    var offsetQuat: simd_quatf {
        switch self {
        case .landscapeLeft:
            return simd_quatf(angle: -Float.pi / 2.0, axis: SIMD3<Float>(0, 0, 1))
        case .landscapeRight:
            return simd_quatf(angle: Float.pi / 2.0, axis: SIMD3<Float>(0, 0, 1))
        case .portrait:
            return simd_quatf(angle: 0, axis: SIMD3<Float>(0, 0, 1))
        }
    }
}

enum StreamResolutionPreset: Int, CaseIterable, Identifiable {
    case low960 = 0     // 960x480
    case med1024 = 1    // 1024x512 (default low-latency)
    case high1280 = 2   // 1280x640
    case native1600 = 3 // 1600x800

    var id: Int { rawValue }
    var width: UInt32 {
        switch self {
        case .low960: return 960
        case .med1024: return 1024
        case .high1280: return 1280
        case .native1600: return 1600
        }
    }
    var height: UInt32 { width / 2 }
    var label: String { "\(width)x\(height)" }
}

final class ARKitPoseStreamer: NSObject, ARSessionDelegate, ObservableObject {
    @Published var isStreaming = false
    @Published var packetCount: UInt32 = 0
    @Published var statusText: String = "Ready"
    @Published var thermalLabel: String = "Nominal"

    let handTracker = HandTracker()
    private let session = ARSession()
    private let arQueue = DispatchQueue(label: "arkit.session.delegate", qos: .userInteractive)
    private let networkQueue = DispatchQueue(label: "arkit.udp.streamer", qos: .userInteractive)

    // Guarded exclusively on arQueue
    private var connection: NWConnection?
    private var sequence: UInt32 = 0
    private var mountOffset = MountMode.landscapeLeft.offsetQuat
    private var eyeOffsetEnabled = true
    private let cameraToEyesHead = SIMD3<Float>(0.0, 0.0, 0.06)

    override init() {
        super.init()
        session.delegate = self
        session.delegateQueue = arQueue
        updateThermalLabel()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(thermalDidChange),
            name: ProcessInfo.thermalStateDidChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func thermalDidChange() {
        DispatchQueue.main.async { [weak self] in
            self?.updateThermalLabel()
        }
    }

    private func updateThermalLabel() {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermalLabel = "Nominal"
        case .fair: thermalLabel = "Fair"
        case .serious: thermalLabel = "Serious"
        case .critical: thermalLabel = "Critical"
        @unknown default: thermalLabel = "Unknown"
        }
    }

    func setEyeOffsetEnabled(_ enabled: Bool) {
        arQueue.async { [weak self] in
            self?.eyeOffsetEnabled = enabled
        }
    }

    func sendStreamConfig(width: UInt32, height: UInt32, fps: UInt32, bitrateBps: UInt32) {
        arQueue.async { [weak self] in
            guard let conn = self?.connection else { return }
            var pkt = Data(capacity: 20)
            self?.appendUInt32(&pkt, 0x41525643) // "ARVC"
            self?.appendUInt32(&pkt, width)
            self?.appendUInt32(&pkt, height)
            self?.appendUInt32(&pkt, fps)
            self?.appendUInt32(&pkt, bitrateBps)
            conn.send(content: pkt, completion: .idempotent)
        }
    }

    func start(pcHost: String, pcPort: UInt16 = 9944, mount: MountMode = .landscapeLeft, eyeOffset: Bool = true,
               streamWidth: UInt32 = 1024, streamHeight: UInt32 = 512, targetFps: UInt32 = 60, bitrateBps: UInt32 = 3500000) {
        guard ARWorldTrackingConfiguration.isSupported else {
            DispatchQueue.main.async { self.statusText = "ARKit 6DoF is not supported on this device." }
            return
        }

        let cleanHost = pcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, let port = NWEndpoint.Port(rawValue: pcPort) else {
            DispatchQueue.main.async { self.statusText = "Invalid PC IP address." }
            return
        }

        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self = self else { return }
            if !granted {
                DispatchQueue.main.async {
                    self.statusText = "Camera permission denied. Enable it in Settings."
                }
                return
            }
            self.beginSession(cleanHost: cleanHost, host: NWEndpoint.Host(cleanHost), port: port, mount: mount, eyeOffset: eyeOffset,
                              streamWidth: streamWidth, streamHeight: streamHeight, targetFps: targetFps, bitrateBps: bitrateBps)
        }
    }

    private func beginSession(cleanHost: String, host: NWEndpoint.Host, port: NWEndpoint.Port, mount: MountMode, eyeOffset: Bool,
                              streamWidth: UInt32, streamHeight: UInt32, targetFps: UInt32, bitrateBps: UInt32) {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = true
            self.packetCount = 0
            self.isStreaming = true
            self.statusText = "Starting ARKit 6DoF..."
        }

        arQueue.async { [weak self] in
            guard let self = self else { return }
            self.mountOffset = mount.offsetQuat
            self.eyeOffsetEnabled = eyeOffset
            self.sequence = 0

            self.connection?.cancel()
            let conn = NWConnection(host: host, port: port, using: .udp)
            conn.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.statusText = "Streaming 6DoF UDP to PC"
                        self?.sendStreamConfig(width: streamWidth, height: streamHeight, fps: targetFps, bitrateBps: bitrateBps)
                    case .failed(let err):
                        self?.statusText = "Network error: \(err.localizedDescription)"
                    default:
                        break
                    }
                }
            }
            conn.start(queue: self.networkQueue)
            self.connection = conn

            let config = ARWorldTrackingConfiguration()
            config.worldAlignment = .gravity
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
                config.frameSemantics.insert(.sceneDepth)
            }
            let formats60 = ARWorldTrackingConfiguration.supportedVideoFormats.filter { $0.framesPerSecond == 60 }
            if let lightest = formats60.min(by: {
                ($0.imageResolution.width * $0.imageResolution.height) < ($1.imageResolution.width * $1.imageResolution.height)
            }) {
                config.videoFormat = lightest
            }
            self.handTracker.start(host: cleanHost, port: 9947, mode: .lidar1x, mount: mount)
            self.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        }
    }

    func stop() {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
            self.isStreaming = false
            self.statusText = "Stopped"
        }
        arQueue.async { [weak self] in
            guard let self = self else { return }
            self.handTracker.stop()
        self.session.pause()
            self.connection?.cancel()
            self.connection = nil
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.statusText = "ARKit error: \(error.localizedDescription)"
            self.isStreaming = false
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        handTracker.process(frame: frame)
        guard let conn = connection else { return }

        let t = frame.camera.transform
        let camPos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let rawRot = simd_quatf(t)
        let headRot = rawRot * mountOffset
        let pos = eyeOffsetEnabled ? (camPos + headRot.act(cameraToEyesHead)) : camPos

        sequence &+= 1
        var payload = Data(capacity: 36)
        appendUInt32(&payload, 0x41525652) // "ARVR"
        appendUInt32(&payload, sequence)
        appendFloat(&payload, pos.x)
        appendFloat(&payload, pos.y)
        appendFloat(&payload, pos.z)
        appendFloat(&payload, headRot.real)
        appendFloat(&payload, headRot.imag.x)
        appendFloat(&payload, headRot.imag.y)
        appendFloat(&payload, headRot.imag.z)

        conn.send(content: payload, completion: .idempotent)

        if sequence % 30 == 0 {
            let count = sequence
            DispatchQueue.main.async { [weak self] in
                self?.packetCount = count
            }
        }
    }

    private func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendFloat(_ data: inout Data, _ value: Float) {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
}
