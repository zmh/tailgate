import AVFoundation
import CoreMedia
import TailgateCore

/// Turns frame payloads from the host into CMSampleBuffers for AVSampleBufferDisplayLayer.
public final class VideoSink {
    public let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private let sizeLock = NSLock()
    private var _videoSize = CGSize(width: 16, height: 10)
    public var onNeedKeyframe: (() -> Void)?
    public var onSizeChange: ((CGSize) -> Void)?

    // Stats (written on the media thread).
    public var framesShown = 0
    public var bytesIn = 0
    public var decodeFailures = 0

    public init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 0)
        layer.preventsDisplaySleepDuringVideoPlayback = false
    }

    public var videoSize: CGSize { sizeLock.lock(); defer { sizeLock.unlock() }; return _videoSize }

    public func handle(_ data: Data) {
        bytesIn += data.count
        data.withUnsafeBytes { raw in
            guard raw.count > 7 else { return }
            let codec = raw[0]
            let nalLen = Int32(raw[1])
            let w = Int(raw.loadUnaligned(fromByteOffset: 2, as: UInt16.self).littleEndian)
            let h = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self).littleEndian)
            let nParams = Int(raw[6])
            guard w > 0, h > 0 else { return } // a zero size would make the layout divide by zero
            var off = 7
            var params: [Data] = []
            for _ in 0..<nParams {
                guard off + 2 <= raw.count else { return }
                let l = Int(raw.loadUnaligned(fromByteOffset: off, as: UInt16.self).littleEndian)
                off += 2
                guard off + l <= raw.count else { return }
                params.append(Data(raw[off..<(off + l)]))
                off += l
            }
            if !params.isEmpty { makeFormat(codec: codec, params: params, nalLen: nalLen) }
            let size = CGSize(width: w, height: h)
            sizeLock.lock()
            let changed = size != _videoSize
            _videoSize = size
            sizeLock.unlock()
            if changed { onSizeChange?(size) }
            guard let format, off < raw.count else { return }
            enqueue(UnsafeRawBufferPointer(rebasing: raw[off...]), format: format)
        }
    }

    private func makeFormat(codec: UInt8, params: [Data], nalLen: Int32) {
        let ptrs = params.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { ptrs.forEach { $0.deallocate() } }
        let cptrs = ptrs.map { UnsafePointer($0) }
        let sizes = params.map(\.count)
        var fmt: CMFormatDescription?
        let st: OSStatus = cptrs.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { ss in
                codec == 2
                    ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: params.count,
                        parameterSetPointers: pp.baseAddress!, parameterSetSizes: ss.baseAddress!,
                        nalUnitHeaderLength: nalLen, extensions: nil, formatDescriptionOut: &fmt)
                    : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: params.count,
                        parameterSetPointers: pp.baseAddress!, parameterSetSizes: ss.baseAddress!,
                        nalUnitHeaderLength: nalLen, formatDescriptionOut: &fmt)
            }
        }
        if st == noErr, let fmt {
            if let old = format, CMFormatDescriptionEqual(old, otherFormatDescription: fmt) { return }
            format = fmt
        } else {
            Log.warn("viewer: format description failed \(st)")
        }
    }

    private func enqueue(_ bytes: UnsafeRawBufferPointer, format: CMVideoFormatDescription) {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block,
              CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                            dataLength: bytes.count) == noErr else { return }
        var sample: CMSampleBuffer?
        var size = bytes.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            decodeFailures += 1
            Log.warn("viewer: renderer failed (\(String(describing: renderer.error))); flushing")
            renderer.flush()
            onNeedKeyframe?()
            return
        }
        renderer.enqueue(sample)
        framesShown += 1
    }
}
