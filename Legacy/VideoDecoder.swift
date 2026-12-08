//
//  VideoDecoder.swift
//  CarPlayBridge
//
//  CarWithin 发来的是 H.264/H.265 的 AVCC 裸流（4 字节长度前缀 NAL）。
//  这里用 VideoToolbox 硬解：avcC / hvcC 参数集 → CMVideoFormatDescription
//  → VTDecompressionSession → CVPixelBuffer，交给 FrameConverter 裁成 848×304。
//
//  只依赖公开 API（VideoToolbox / CoreMedia），不碰 CarWithin 的私有接口。
//

import Foundation
import VideoToolbox
import CoreMedia

final class VideoDecoder {

    /// 解出一帧（在解码队列上回调，不是主线程）
    var onPixelBuffer: ((CVPixelBuffer) -> Void)?
    /// 需要关键帧（丢失参考帧 / 解码器重建）
    var onNeedKeyframe: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    private let queue = DispatchQueue(label: "bridge.decoder", qos: .userInitiated)
    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var consecutiveErrors = 0
    private(set) var decodedFrames = 0

    // MARK: - 配置

    @discardableResult
    func configure(_ fmt: CWFormat) -> Bool {
        queue.sync {
            teardownLocked()

            guard let desc = Self.makeFormatDescription(fmt) else {
                onLog?("参数集解析失败：\(fmt.codec) desc=\(fmt.description.count)B")
                return false
            }
            formatDesc = desc

            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]

            var s: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                      formatDescription: desc,
                                                      decoderSpecification: nil,
                                                      imageBufferAttributes: attrs as CFDictionary,
                                                      outputCallback: nil,
                                                      decompressionSessionOut: &s)
            guard status == noErr, let created = s else {
                onLog?("VTDecompressionSessionCreate 失败 status=\(status)")
                return false
            }
            session = created
            consecutiveErrors = 0
            onLog?("解码器就绪 \(fmt.name) \(fmt.codec) \(dims.width)×\(dims.height)")
            return true
        }
    }

    func invalidate() {
        queue.sync { teardownLocked() }
    }

    private func teardownLocked() {
        if let s = session {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
        }
        session = nil
        formatDesc = nil
    }

    // MARK: - 解码

    func decode(_ packet: CWProtocol.Packet) {
        queue.async { [weak self] in
            guard let self = self,
                  let session = self.session,
                  let fd = self.formatDesc else { return }

            guard let sample = Self.makeSampleBuffer(packet: packet, format: fd) else {
                self.noteError("构造 CMSampleBuffer 失败（\(packet.payload.count)B）")
                return
            }

            let flags = VTDecodeFrameFlags(rawValue: 1 << 0)   // EnableAsynchronousDecompression
            let status = VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sample,
                flags: flags,
                infoFlagsOut: nil
            ) { [weak self] status, infoFlags, imageBuffer, _, _ in
                guard let self = self else { return }
                _ = infoFlags
                guard status == noErr, let pb = imageBuffer else {
                    // 输出回调在 VideoToolbox 自己的线程上，状态变更回解码队列做
                    self.queue.async { self.noteError("解码返回 status=\(status)") }
                    return
                }
                self.queue.async { self.consecutiveErrors = 0; self.decodedFrames += 1 }
                self.onPixelBuffer?(pb)
            }

            if status != noErr {
                self.noteError("提交解码失败 status=\(status)")
            }
        }
    }

    private func noteError(_ msg: String) {
        consecutiveErrors += 1
        if consecutiveErrors == 1 || consecutiveErrors % 30 == 0 {
            onLog?("\(msg)（连续 \(consecutiveErrors) 次）")
        }
        if consecutiveErrors == 20 {
            // 参考帧链断了：重建会话并要一个关键帧
            let fd = formatDesc
            teardownLocked()
            if let fd = fd {
                formatDesc = fd
                var s: VTDecompressionSession?
                let attrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:]
                ]
                VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
                                             formatDescription: fd,
                                             decoderSpecification: nil,
                                             imageBufferAttributes: attrs as CFDictionary,
                                             outputCallback: nil,
                                             decompressionSessionOut: &s)
                session = s
            }
            consecutiveErrors = 0
            onNeedKeyframe?("解码连续失败，请求关键帧")
        }
    }

    // MARK: - CMSampleBuffer

    private static func makeSampleBuffer(packet: CWProtocol.Packet,
                                        format: CMVideoFormatDescription) -> CMSampleBuffer? {
        let length = packet.payload.count
        guard length > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let memStatus = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                           memoryBlock: nil,
                                                           blockLength: length,
                                                           blockAllocator: kCFAllocatorDefault,
                                                           customBlockSource: nil,
                                                           offsetToData: 0,
                                                           dataLength: length,
                                                           flags: 0,
                                                           blockBufferOut: &blockBuffer)
        guard memStatus == kCMBlockBufferNoErr, let bb = blockBuffer else { return nil }

        let copyStatus = packet.payload.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base,
                                                 blockBuffer: bb,
                                                 offsetIntoDestination: 0,
                                                 dataLength: length)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(packet.timestampUS), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = length
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                               dataBuffer: bb,
                                               formatDescription: format,
                                               sampleCount: 1,
                                               sampleTimingEntryCount: 1,
                                               sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1,
                                               sampleSizeArray: &sampleSize,
                                               sampleBufferOut: &sampleBuffer)
        guard status == noErr else { return nil }
        return sampleBuffer
    }

    // MARK: - 参数集 → CMVideoFormatDescription

    private static func makeFormatDescription(_ fmt: CWFormat) -> CMVideoFormatDescription? {
        let sets = fmt.isHEVC ? parameterSetsFromHEVC(fmt.description)
                              : parameterSetsFromAVC(fmt.description)
        guard !sets.isEmpty else { return nil }

        var ptrs: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        var allocated: [UnsafeMutablePointer<UInt8>] = []
        defer { allocated.forEach { $0.deallocate() } }

        for set in sets {
            guard !set.isEmpty else { continue }
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    memcpy(p, base, set.count)
                }
            }
            allocated.append(p)
            ptrs.append(UnsafePointer(p))
            sizes.append(set.count)
        }
        guard !ptrs.isEmpty else { return nil }

        var desc: CMVideoFormatDescription?
        let status: OSStatus
        if fmt.isHEVC {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: ptrs.count,
                parameterSetPointers: &ptrs,
                parameterSetSizes: &sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &desc)
        } else {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: ptrs.count,
                parameterSetPointers: &ptrs,
                parameterSetSizes: &sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &desc)
        }
        guard status == noErr else { return nil }
        return desc
    }

    /// avcC: [0]=version [1..3]=profile/compat/level [4]=lengthSize [5]=numSPS …
    private static func parameterSetsFromAVC(_ avcC: Data) -> [[UInt8]] {
        let b = [UInt8](avcC)
        guard b.count > 6 else { return [] }
        var i = 5
        var sets: [[UInt8]] = []

        let numSPS = Int(b[i] & 0x1F); i += 1
        for _ in 0..<numSPS {
            guard i + 2 <= b.count else { return sets }
            let n = Int(b[i]) << 8 | Int(b[i + 1]); i += 2
            guard n > 0, i + n <= b.count else { return sets }
            sets.append(Array(b[i..<(i + n)])); i += n
        }
        guard i < b.count else { return sets }
        let numPPS = Int(b[i]); i += 1
        for _ in 0..<numPPS {
            guard i + 2 <= b.count else { return sets }
            let n = Int(b[i]) << 8 | Int(b[i + 1]); i += 2
            guard n > 0, i + n <= b.count else { return sets }
            sets.append(Array(b[i..<(i + n)])); i += n
        }
        return sets
    }

    /// hvcC: [22]=numOfArrays，之后每个 array = u8 类型 + u16 数量 + N 个 (u16 长度 + 数据)
    private static func parameterSetsFromHEVC(_ hvcC: Data) -> [[UInt8]] {
        let b = [UInt8](hvcC)
        guard b.count > 23 else { return [] }
        var i = 22
        let numArrays = Int(b[i]); i += 1
        var sets: [[UInt8]] = []

        for _ in 0..<numArrays {
            guard i + 3 <= b.count else { return sets }
            i += 1                                   // array_completeness + nal_unit_type
            var numNalus = Int(b[i]) << 8 | Int(b[i + 1]); i += 2
            while numNalus > 0 {
                guard i + 2 <= b.count else { return sets }
                let n = Int(b[i]) << 8 | Int(b[i + 1]); i += 2
                guard n > 0, i + n <= b.count else { return sets }
                sets.append(Array(b[i..<(i + n)])); i += n
                numNalus -= 1
            }
        }
        return sets
    }
}
