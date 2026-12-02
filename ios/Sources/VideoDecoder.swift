import Foundation
import VideoToolbox
import CoreMedia
import QuartzCore

/// 把 Annex-B 帧交给硬件解码器，解出的画面通过回调交出去。
final class VideoDecoder {
    var onFrame: ((CVImageBuffer) -> Void)?
    private(set) var decodedFrames = 0
    private(set) var decodeErrors = 0
    private(set) var decodeMsTotal = 0.0
    private(set) var decodeMsMax = 0.0
    private var sps: Data?
    private var pps: Data?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    func resetStats() { decodedFrames = 0; decodeErrors = 0; decodeMsTotal = 0; decodeMsMax = 0 }

    /// 按起始码 00 00 01 / 00 00 00 01 切出 NAL 单元
    static func splitNALs(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(Int, Int)] = []   // (起始码位置, NAL 开始位置)
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 { starts.append((i, i + 3)); i += 3; continue }
                if i + 3 < bytes.count, bytes[i + 2] == 0, bytes[i + 3] == 1 { starts.append((i, i + 4)); i += 4; continue }
            }
            i += 1
        }
        var nals: [Data] = []
        for (k, s) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1].0 : bytes.count
            if end > s.1 { nals.append(Data(bytes[s.1..<end])) }
        }
        return nals
    }

    func decode(accessUnit: Data) {
        var slices: [Data] = []
        for nal in VideoDecoder.splitNALs(accessUnit) {
            switch nal[0] & 0x1F {
            case 7: if nal != sps { sps = nal; format = nil }
            case 8: if nal != pps { pps = nal; format = nil }
            case 1, 5: slices.append(nal)
            default: break
            }
        }
        if format == nil { rebuildSession() }
        guard let session = session, let format = format, !slices.isEmpty else { return }

        var avcc = Data()
        for s in slices {
            var len = UInt32(s.count).bigEndian
            avcc.append(Data(bytes: &len, count: 4)); avcc.append(s)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr, let bb = block else { decodeErrors += 1; return }
        _ = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: avcc.count) }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sb = sample else { decodeErrors += 1; return }

        let t0 = CACurrentMediaTime()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { [weak self] st, _, image, _, _ in
            guard let self = self else { return }
            if st == noErr, let image = image {
                let ms = (CACurrentMediaTime() - t0) * 1000
                self.decodedFrames += 1; self.decodeMsTotal += ms; self.decodeMsMax = max(self.decodeMsMax, ms)
                self.onFrame?(image)
            } else { self.decodeErrors += 1 }
        }
        if status != noErr { decodeErrors += 1 }
    }

    private func rebuildSession() {
        guard let sps = sps, let pps = pps else { return }
        if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
        var fmt: CMFormatDescription?
        let st = sps.withUnsafeBytes { s in pps.withUnsafeBytes { p -> OSStatus in
            let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
            let sizes = [sps.count, pps.count]
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                       parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                       nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
        } }
        guard st == noErr, let f = fmt else { decodeErrors += 1; return }
        format = f
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        var s: VTDecompressionSession?
        VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: f, decoderSpecification: nil,
                                     imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
        session = s
        if let s = s { VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
    }
}
