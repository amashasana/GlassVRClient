import Foundation
import ARKit
import Network
import simd

final class ARKitPoseStreamer: NSObject, ObservableObject, ARSessionDelegate {
    @Published var arStatus = "ARKit Idle"

    private let session = ARSession()
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "vr.arkit.pose", qos: .userInteractive)

    func start(host: String, port: UInt16 = 9900) {
        stop()
        guard ARWorldTrackingConfiguration.isSupported else {
            DispatchQueue.main.async { self.arStatus = "ARKit Unsupported" }
            return
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        connection = conn
        conn.start(queue: queue)

        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        session.delegate = self
        session.run(config, options: [.resetTracking, .removeExistingAnchors])

        DispatchQueue.main.async { self.arStatus = "6DoF Streaming" }
    }

    func stop() {
        session.pause()
        connection?.cancel()
        connection = nil
        DispatchQueue.main.async { self.arStatus = "ARKit Idle" }
    }

    func recenter() {
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard let conn = connection else { return }
        let t = frame.camera.transform
        let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let q = simd_quatf(t)

        // 32-byte packet: "HMD6" + 7 Float32 (px, py, pz, qw, qx, qy, qz)
        var packet = Data("HMD6".utf8)
        var values: [Float] = [pos.x, pos.y, pos.z, q.real, q.imag.x, q.imag.y, q.imag.z]
        values.withUnsafeBytes { ptr in
            packet.append(contentsOf: ptr)
        }
        conn.send(content: packet, completion: .contentProcessed { _ in })
    }
}
