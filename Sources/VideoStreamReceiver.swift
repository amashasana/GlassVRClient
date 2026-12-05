import CoreMedia
import Darwin
import Foundation
import VideoToolbox

final class VideoStreamReceiver: ObservableObject {
    @Published var decodedFrames: UInt64 = 0
    @Published var streamResolution: String = "Waiting..."

    var onPixelBuffer: ((CVPixelBuffer) -> Void)?

    private var sockFD: Int32 = -1
    private let stateLock = NSLock()
    private var running = false
    private let rxQueue = DispatchQueue(label: "arkit.video.rx", qos: .userInteractive)

    private struct FrameAssembly {
        var totalChunks: UInt16
        var chunks: [UInt16: Data]
    }
    private var currentFrameId: UInt32 = UInt32.max
    private var assembly = FrameAssembly(totalChunks: 0, chunks: [:])
    private var localDecodedCount: UInt64 = 0

    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?

    func start(port: UInt16 = 9945) {
        stop()
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var rcvBuf: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            return
        }

        stateLock.lock()
        sockFD = fd
        running = true
        localDecodedCount = 0
        stateLock.unlock()

        rxQueue.async { [weak self] in
            guard let self = self else { return }
            self.currentFrameId = UInt32.max
            self.assembly = FrameAssembly(totalChunks: 0, chunks: [:])
        }

        DispatchQueue.main.async {
            self.decodedFrames = 0
            self.streamResolution = "Waiting..."
        }

        rxQueue.async { [weak self] in
            self?.recvLoop()
        }
    }

    func stop() {
        stateLock.lock()
        running = false
        let fd = sockFD
        sockFD = -1
        stateLock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RD)
            Darwin.close(fd)
        }
        rxQueue.async { [weak self] in
            guard let self = self else { return }
            if let s = self.decompressionSession {
                VTDecompressionSessionInvalidate(s)
                self.decompressionSession = nil
            }
            self.formatDesc = nil
            self.sps = nil
            self.pps = nil
        }
    }

    private func recvLoop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            stateLock.lock()
            let active = running
            let fd = sockFD
            stateLock.unlock()
            if !active || fd < 0 { break }

            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 12 {
                handleChunk(Data(buf[0..<n]))
            } else if n < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    continue
                }
                break
            }
        }
    }

    private func handleChunk(_ data: Data) {
        let magic = data.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
        guard magic == 0x56494430 else { return }

        let frameId = data.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }
        let chunkIdx = data.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt16.self) }
        let totalChunks = data.withUnsafeBytes { $0.load(fromByteOffset: 10, as: UInt16.self) }
        guard totalChunks > 0, chunkIdx < totalChunks else { return }
        let payload = data.subdata(in: 12..<data.count)

        if currentFrameId != UInt32.max {
            let delta = Int32(bitPattern: frameId &- currentFrameId)
            let isRestart = (frameId <= 3 && currentFrameId > 30)
            if delta < 0 && !isRestart {
                return
            }
        }
        if frameId != currentFrameId {
            currentFrameId = frameId
            assembly = FrameAssembly(totalChunks: totalChunks, chunks: [:])
        }
        assembly.chunks[chunkIdx] = payload

        if assembly.chunks.count == Int(assembly.totalChunks) {
            var full = Data()
            for i in 0..<assembly.totalChunks {
                guard let part = assembly.chunks[i] else { return }
                full.append(part)
            }
            assembly.chunks.removeAll(keepingCapacity: true)
            decodeAnnexB(full)
        }
    }

    private func decodeAnnexB(_ annexB: Data) {
        let nalus = splitNALUs(annexB)
        var videoNalus: [Data] = []
        var paramsUpdated = false

        for nalu in nalus {
            guard let firstByte = nalu.first else { continue }
            let naluType = firstByte & 0x1F
            if naluType == 7 {
                if sps != nalu { sps = nalu; paramsUpdated = true }
            } else if naluType == 8 {
                if pps != nalu { pps = nalu; paramsUpdated = true }
            } else if naluType == 1 || naluType == 5 {
                videoNalus.append(nalu)
            }
        }

        if paramsUpdated, let sps = sps, let pps = pps {
            recreateDecoder(sps: sps, pps: pps)
        }
        guard let session = decompressionSession, let fmt = formatDesc, !videoNalus.isEmpty else { return }

        var avcc = Data()
        for nalu in videoNalus {
            var lenBE = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
            avcc.append(nalu)
        }

        var blockBuf: CMBlockBuffer?
        let count = avcc.count
        let status = avcc.withUnsafeMutableBytes { ptr -> OSStatus in
            guard let base = ptr.baseAddress else { return -1 }
            var buf: CMBlockBuffer?
            let s = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: count,
                flags: 0,
                blockBufferOut: &buf
            )
            if s == kCMBlockBufferNoErr, let b = buf {
                CMBlockBufferReplaceDataBytes(with: base, blockBuffer: b, offsetIntoDestination: 0, dataLength: count)
            }
            blockBuf = buf
            return s
        }
        guard status == kCMBlockBufferNoErr, let block = blockBuf else { return }

        var sampleBuf: CMSampleBuffer?
        var sampleSize = count
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuf
        )
        guard sampleStatus == noErr, let sample = sampleBuf else { return }

        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self = self, status == noErr, let pb = imageBuffer else { return }
            self.onPixelBuffer?(pb)
            self.stateLock.lock()
            self.localDecodedCount &+= 1
            let countSnap = self.localDecodedCount
            self.stateLock.unlock()

            if countSnap % 15 == 0 {
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                DispatchQueue.main.async {
                    self.decodedFrames = countSnap
                    self.streamResolution = "\(w)x\(h)"
                }
            }
        }
    }

    private func recreateDecoder(sps: Data, pps: Data) {
        if let old = decompressionSession {
            VTDecompressionSessionInvalidate(old)
            decompressionSession = nil
        }
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsPtr in
            pps.withUnsafeBytes { ppsPtr in
                let ptrs = [
                    spsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ppsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self)
                ]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }
        guard status == noErr, let validDesc = desc else { return }
        formatDesc = validDesc

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var session: VTDecompressionSession?
        VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: validDesc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        if let s = session {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        decompressionSession = session
    }

    private func splitNALUs(_ data: Data) -> [Data] {
        var result: [Data] = []
        let bytes = [UInt8](data)
        var i = 0
        var start = -1
        while i < bytes.count {
            let is4 = (i + 3 < bytes.count && bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 0 && bytes[i+3] == 1)
            let is3 = (!is4 && i + 2 < bytes.count && bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 1)
            if is4 || is3 {
                if start >= 0 && i > start {
                    result.append(Data(bytes[start..<i]))
                }
                i += (is4 ? 4 : 3)
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0 && start < bytes.count {
            result.append(Data(bytes[start..<bytes.count]))
        }
        return result
    }
}
