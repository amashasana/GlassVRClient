import Foundation
import CoreVideo
import CoreImage
import ImageIO
import UIKit
import Combine
import QuartzCore
import ARKit
import AVFoundation
import simd

public enum HandTrackingMode: String, CaseIterable, Identifiable {
    case lidar1x = "1x + LiDAR"
    case ultrawide05x = "0.5x Ultrawide"
    public var id: String { rawValue }
}

struct DebugHandOverlay: Identifiable {
    let id: Int
    let isLeft: Bool
    let points: [CGPoint]
    let depthZ: Float
    let curls: [Float]
    let pinch: Bool
    let fist: Bool
}

final class HandTracker: NSObject, ObservableObject {
    @Published var txCount: UInt64 = 0
    @Published var leftDetected: Bool = false
    @Published var rightDetected: Bool = false
    @Published var debugHands: [DebugHandOverlay] = []
    @Published var debugPreviewImage: UIImage?

    var debugEnabled: Bool = false
    var pitchOffsetDeg: Float = 0
    var yawOffsetDeg: Float = 0
    var rollOffsetDeg: Float = 0

    private let queue = DispatchQueue(label: "com.arkitvr.rgbdstream", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var isProcessing = false
    private var lastProcessTime: TimeInterval = 0
    private let minInterval: TimeInterval = 1.0 / 35.0 // 35 Hz RGB+LiDAR stream

    private var udpSock: Int32 = -1
    private var targetAddr = sockaddr_in()
    private var hasTarget = false
    private var frameSeq: UInt32 = 0
    private var mode: HandTrackingMode = .lidar1x
    private var mount: MountMode = .landscapeLeft

    private var ultraSession: AVCaptureMultiCamSession?
    private var latestUltraBuffer: CVPixelBuffer?
    private let ultraLock = NSLock()

    private let depthGridW = 64
    private let depthGridH = 48

    deinit {
        stop()
    }

    func start(host: String, port: UInt16 = 9947, mode: HandTrackingMode, mount: MountMode = .landscapeLeft) {
        self.mode = mode
        self.mount = mount
        if udpSock >= 0 { close(udpSock) }
        udpSock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if !host.isEmpty, inet_pton(AF_INET, host, &addr.sin_addr) == 1 {
            targetAddr = addr
            hasTarget = true
        } else {
            hasTarget = false
        }

        if mode == .ultrawide05x {
            startUltrawideCapture()
        } else {
            stopUltrawideCapture()
        }
    }

    func stop() {
        stopUltrawideCapture()
        hasTarget = false
        if udpSock >= 0 {
            close(udpSock)
            udpSock = -1
        }
        DispatchQueue.main.async {
            self.debugHands = []
            self.debugPreviewImage = nil
            self.leftDetected = false
            self.rightDetected = false
        }
    }

    private var uprightOrientation: CGImagePropertyOrientation {
        switch mount {
        case .landscapeLeft:
            return .down
        case .landscapeRight:
            return .up
        case .portrait:
            return .right
        }
    }

    func process(frame: ARFrame) {
        guard hasTarget || debugEnabled else { return }

        let now = CACurrentMediaTime()
        if isProcessing || (now - lastProcessTime) < minInterval { return }
        isProcessing = true
        lastProcessTime = now

        let camTransform = frame.camera.transform
        let intrinsics = frame.camera.intrinsics
        let imageRes = frame.camera.imageResolution
        let depthMap = frame.sceneDepth?.depthMap
        let confMap = frame.sceneDepth?.confidenceMap
        let orient = uprightOrientation
        let curMount = mount

        var pixelBufferToUse: CVPixelBuffer = frame.capturedImage
        var usingUltrawide = false
        if mode == .ultrawide05x {
            ultraLock.lock()
            if let ub = latestUltraBuffer {
                pixelBufferToUse = ub
                usingUltrawide = true
            }
            ultraLock.unlock()
        }

        queue.async { [weak self] in
            defer { self?.isProcessing = false }
            guard let self = self else { return }

            let ciRaw = CIImage(cvPixelBuffer: pixelBufferToUse).oriented(orient)
            let ext = ciRaw.extent
            let targetW: CGFloat = 480.0
            let scale = targetW / max(1.0, ext.width)
            let ciScaled = ciRaw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let cg = self.ciContext.createCGImage(ciScaled, from: ciScaled.extent) else { return }
            let uiImg = UIImage(cgImage: cg)

            if self.debugEnabled {
                DispatchQueue.main.async {
                    self.debugPreviewImage = uiImg
                }
            }

            guard self.hasTarget, let jpegData = uiImg.jpegData(compressionQuality: 0.52) else { return }

            let depthBytes = self.sampleUprightDepthGrid(
                depthMap: usingUltrawide ? nil : depthMap,
                confMap: usingUltrawide ? nil : confMap,
                mount: curMount
            )

            self.sendRGBDPacket(
                jpegData: jpegData,
                depthBytes: depthBytes,
                camTransform: camTransform,
                intrinsics: intrinsics,
                imageRes: imageRes,
                mount: curMount,
                usingUltrawide: usingUltrawide
            )
        }
    }

    private func sampleUprightDepthGrid(depthMap: CVPixelBuffer?, confMap: CVPixelBuffer?, mount: MountMode) -> Data {
        let count = depthGridW * depthGridH
        var grid = [UInt16](repeating: 0, count: count)
        guard let depthMap = depthMap else {
            return grid.withUnsafeBufferPointer { Data(buffer: $0) }
        }

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        if let cm = confMap { CVPixelBufferLockBaseAddress(cm, .readOnly) }
        defer { if let cm = confMap { CVPixelBufferUnlockBaseAddress(cm, .readOnly) } }

        let w = CVPixelBufferGetWidth(depthMap)
        let h = CVPixelBufferGetHeight(depthMap)
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else {
            return grid.withUnsafeBufferPointer { Data(buffer: $0) }
        }
        let stride = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float32>.stride
        let ptr = base.assumingMemoryBound(to: Float32.self)

        let confPtr: UnsafeMutablePointer<UInt8>?
        let confStride: Int
        if let cm = confMap, let cBase = CVPixelBufferGetBaseAddress(cm) {
            confPtr = cBase.assumingMemoryBound(to: UInt8.self)
            confStride = CVPixelBufferGetBytesPerRow(cm)
        } else {
            confPtr = nil
            confStride = 0
        }

        for gy in 0..<depthGridH {
            let uy = (Float(gy) + 0.5) / Float(depthGridH)
            for gx in 0..<depthGridW {
                let ux = (Float(gx) + 0.5) / Float(depthGridW)
                // Map upright top-left (ux, uy) -> raw sensor top-left (sx, sy)
                let sx: Float
                let sy: Float
                switch mount {
                case .landscapeLeft:
                    sx = 1.0 - ux
                    sy = 1.0 - uy
                case .landscapeRight:
                    sx = ux
                    sy = uy
                case .portrait:
                    sx = uy
                    sy = 1.0 - ux
                }

                let px = min(w - 1, max(0, Int(sx * Float(w))))
                let py = min(h - 1, max(0, Int(sy * Float(h))))
                let val = ptr[py * stride + px]
                if !val.isNaN && val > 0.12 && val <= 1.8 {
                    let ok: Bool
                    if let cp = confPtr {
                        ok = cp[py * confStride + px] >= 1
                    } else {
                        ok = true
                    }
                    if ok {
                        grid[gy * depthGridW + gx] = UInt16(min(65535.0, val * 1000.0))
                    }
                }
            }
        }
        return grid.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func sendRGBDPacket(
        jpegData: Data,
        depthBytes: Data,
        camTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageRes: CGSize,
        mount: MountMode,
        usingUltrawide: Bool
    ) {
        guard hasTarget, udpSock >= 0 else { return }
        frameSeq &+= 1
        let fid = frameSeq

        // Metadata header: camTransform (16 floats) + fx,fy,cx,cy,imgW,imgH (6 floats) + mount (u8), ultra (u8), dw (u16), dh (u16), jpegLen (u32)
        var body = Data(capacity: 100 + depthBytes.count + jpegData.count)
        let cols = [camTransform.columns.0, camTransform.columns.1, camTransform.columns.2, camTransform.columns.3]
        for c in cols {
            var arr: [Float] = [c.x, c.y, c.z, c.w]
            arr.withUnsafeBufferPointer { body.append($0) }
        }
        let fx = usingUltrawide ? intrinsics[0, 0] * 0.52 : intrinsics[0, 0]
        let fy = usingUltrawide ? intrinsics[1, 1] * 0.52 : intrinsics[1, 1]
        var intrArr: [Float] = [fx, fy, intrinsics[2, 0], intrinsics[2, 1], Float(imageRes.width), Float(imageRes.height)]
        intrArr.withUnsafeBufferPointer { body.append($0) }

        var mountU8 = UInt8(mount.rawValue)
        var ultraU8: UInt8 = usingUltrawide ? 1 : 0
        var dwU16 = UInt16(depthGridW)
        var dhU16 = UInt16(depthGridH)
        var jLenU32 = UInt32(jpegData.count)
        body.append(&mountU8, count: 1)
        body.append(&ultraU8, count: 1)
        withUnsafeBytes(of: &dwU16) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &dhU16) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &jLenU32) { body.append(contentsOf: $0) }
        body.append(depthBytes)
        body.append(jpegData)

        let maxPayload = 1180
        let totalChunks = max(1, (body.count + maxPayload - 1) / maxPayload)
        for idx in 0..<totalChunks {
            let start = idx * maxPayload
            let end = min(body.count, start + maxPayload)
            var pkt = Data(capacity: 12 + (end - start))
            var magic: UInt32 = 0x44424752 // "RGBD"
            var fidLe = fid
            var idxU16 = UInt16(idx)
            var totU16 = UInt16(totalChunks)
            withUnsafeBytes(of: &magic) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: &fidLe) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: &idxU16) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: &totU16) { pkt.append(contentsOf: $0) }
            pkt.append(body[start..<end])

            pkt.withUnsafeBytes { rawBuf in
                guard let ptr = rawBuf.baseAddress else { return }
                withUnsafePointer(to: &targetAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = sendto(udpSock, ptr, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        DispatchQueue.main.async {
            self.txCount &+= 1
        }
    }

    private func startUltrawideCapture() {
        guard AVCaptureMultiCamSession.isMultiCamSupported else { return }
        let session = AVCaptureMultiCamSession()
        guard let dev = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: dev),
              session.canAddInput(input) else { return }
        session.beginConfiguration()
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) {
            session.addOutput(output)
        }
        session.commitConfiguration()
        session.startRunning()
        ultraSession = session
    }

    private func stopUltrawideCapture() {
        ultraSession?.stopRunning()
        ultraSession = nil
        ultraLock.lock()
        latestUltraBuffer = nil
        ultraLock.unlock()
    }
}

extension HandTracker: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        ultraLock.lock()
        latestUltraBuffer = pb
        ultraLock.unlock()
    }
}
