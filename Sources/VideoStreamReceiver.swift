import Foundation
import Network
import VideoToolbox
import CoreMedia
import CoreVideo

final class VideoStreamReceiver: ObservableObject {
    @Published var statusText = "Disconnected"

    var onFrame: ((CVPixelBuffer) -> Void)?

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "vr.video.receiver", qos: .userInteractive)
    private var buffer = Data()

    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?

    func connect(host: String, port: UInt16 = 8554) {
        disconnect()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        connection = conn

        DispatchQueue.main.async { self.statusText = "Connecting..." }

        conn.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .ready: self?.statusText = "Connected"
                case .failed(let err): self?.statusText = "Failed: \(err.localizedDescription)"
                case .cancelled: self?.statusText = "Disconnected"
                default: break
                }
            }
        }

        conn.start(queue: queue)
        receiveLoop(conn)
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        formatDesc = nil
        sps = nil
        pps = nil
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.extractNALUnits()
            }
            if error == nil && !isComplete {
                self.receiveLoop(conn)
            }
        }
    }

    private func extractNALUnits() {
        while let firstStart = findStartCode(in: buffer, from: 0) {
            let nalStart = firstStart.end
            guard let nextStart = findStartCode(in: buffer, from: nalStart) else {
                if firstStart.start > 0 {
                    buffer.removeSubrange(0..<firstStart.start)
                }
                return
            }
            let nal = buffer.subdata(in: nalStart..<nextStart.start)
            buffer.removeSubrange(0..<nextStart.start)
            handleNAL(nal)
        }
    }

    private func findStartCode(in data: Data, from offset: Int) -> (start: Int, end: Int)? {
        let count = data.count
        guard count >= offset + 3 else { return nil }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = offset
            while i <= count - 3 {
                if bytes[i] == 0 && bytes[i + 1] == 0 {
                    if bytes[i + 2] == 1 {
                        return (i, i + 3)
                    }
                    if i <= count - 4 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                        return (i, i + 4)
                    }
                }
                i += 1
            }
            return nil
        }
    }

    private func handleNAL(_ nal: Data) {
        guard let firstByte = nal.first else { return }
        let nalType = firstByte & 0x1F

        switch nalType {
        case 7:
            sps = nal
            setupDecoderIfReady()
        case 8:
            pps = nal
            setupDecoderIfReady()
        case 1, 5:
            decodeFrame(nal)
        default:
            break
        }
    }

    private func setupDecoderIfReady() {
        guard let sps, let pps else { return }
        var newFormat: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsPtr in
            pps.withUnsafeBytes { ppsPtr in
                let ptrs = [
                    spsPtr.bindMemory(to: UInt8.self).baseAddress!,
                    ppsPtr.bindMemory(to: UInt8.self).baseAddress!
                ]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat
                )
            }
        }
        guard status == noErr, let format = newFormat else { return }
        formatDesc = format

        if let old = decompressionSession {
            VTDecompressionSessionInvalidate(old)
        }

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var session: VTDecompressionSession?
        var cb = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, _, _ in
                guard status == noErr, let refCon, let pixelBuffer = imageBuffer else { return }
                let receiver = Unmanaged<VideoStreamReceiver>.fromOpaque(refCon).takeUnretainedValue()
                receiver.onFrame?(pixelBuffer)
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &cb,
            decompressionSessionOut: &session
        )
        decompressionSession = session
    }

    private func decodeFrame(_ nal: Data) {
        guard let session = decompressionSession, let formatDesc else { return }
        var lengthBE = UInt32(nal.count).bigEndian
        var avcc = Data(bytes: &lengthBE, count: 4)
        avcc.append(nal)

        var blockBuffer: CMBlockBuffer?
        let totalLen = avcc.count
        avcc.withUnsafeMutableBytes { ptr in
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: totalLen,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: totalLen,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            if let blockBuffer, let base = ptr.baseAddress {
                CMBlockBufferReplaceDataBytes(
                    with: base,
<<<<<<< HEAD
                    destinationBuffer: blockBuffer,
=======
                    blockBuffer: blockBuffer,
>>>>>>> 13e4b4d (Initial GlassVRClient stereo receiver)
                    offsetIntoDestination: 0,
                    dataLength: totalLen
                )
            }
        }
        guard let blockBuffer else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = totalLen
        CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard let sampleBuffer else { return }

        var flagsOut: VTDecodeInfoFlags = []
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: nil,
            infoFlagsOut: &flagsOut
        )
    }
}
