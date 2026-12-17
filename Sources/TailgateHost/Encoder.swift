import CoreMedia
import VideoToolbox
import TailgateCore

/// Frame payload layout (little-endian):
///   u8 codec (1 = H.264, 2 = HEVC)
///   u8 nalLengthSize
///   u16 width, u16 height
///   u8 paramSetCount (keyframes only, else 0), then per set: u16 len + bytes
///   rest: AVCC (length-prefixed NALU) sample data
public enum VideoCodec: UInt8 { case h264 = 1, hevc = 2 }

/// Low-latency hardware encoder (VideoToolbox) for one portal.
final class VideoEncoder {
    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private let lock = NSLock()
    private var forceKey = true
    private var inFlightCount = 0
    private(set) var codec: VideoCodec
    private var targetBitrate: Int
    /// Applied to the session on the capture queue, at the next frame.
    private var bitrateChanged = false
    var bitrate: Int { lock.lock(); defer { lock.unlock() }; return targetBitrate }
    let maxBitrate: Int
    let minBitrate = 3_000_000

    var onEncoded: ((Data, Bool) -> Void)?

    init() {
        let env = ProcessInfo.processInfo.environment
        codec = env["TAILGATE_CODEC"]?.lowercased() == "h264" ? .h264 : .hevc
        let mbps = Double(env["TAILGATE_BITRATE_MBPS"] ?? "") ?? (UserDefaults.standard.object(forKey: "bitrateMbps") as? Double ?? 24)
        targetBitrate = Int(mbps * 1_000_000)
        maxBitrate = Int(mbps * 2 * 1_000_000)
    }

    deinit { invalidate() }

    var inFlight: Int { lock.lock(); defer { lock.unlock() }; return inFlightCount }

    func invalidate() {
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
        session = nil
    }

    func requestKeyframe() { lock.lock(); forceKey = true; lock.unlock() }

    var wantsKeyframe: Bool { lock.lock(); defer { lock.unlock() }; return forceKey }

    /// Safe from any thread; the session itself is only touched on the capture queue.
    func setBitrate(_ bps: Int) {
        lock.lock()
        targetBitrate = max(minBitrate, min(maxBitrate, bps))
        bitrateChanged = true
        lock.unlock()
    }

    private func applyBitrate(_ s: VTCompressionSession) {
        // The setting is for a picture of up to 9 megapixels; a bigger one gets proportionally more.
        let bitrate = Int(Double(self.bitrate) * max(1, Double(width) * Double(height) / 9_000_000))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        // Cap bursts at ~1.5x average over 1 s.
        let limits = [Double(bitrate) * 1.5 / 8, 1.0] as CFArray
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    private func makeSession(w: Int32, h: Int32) -> Bool {
        invalidate()
        let codecs: [VideoCodec] = codec == .hevc ? [.hevc, .h264] : [.h264]
        for c in codecs {
            // The low-latency rate control holds the bitrate tighter, but the hardware encoder runs at
            // about half speed in it (on an M4: ~400 megapixels a second against ~900), and takes
            // longer over each frame. Above ~5 megapixels that is too slow for 60 fps.
            let big = Int(w) * Int(h) > 5_500_000
            for lowLatency in (big ? [false, true] : [true, false]) {
                var spec: [CFString: Any] = [:]
                if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
                var s: VTCompressionSession?
                let st = VTCompressionSessionCreate(
                    allocator: nil, width: w, height: h,
                    codecType: c == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                    encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                    compressionSessionOut: &s)
                guard st == noErr, let s else { continue }
                let set = { (k: CFString, v: CFTypeRef) in _ = VTSessionSetProperty(s, key: k, value: v) }
                set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
                set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
                set(kVTCompressionPropertyKey_ProfileLevel,
                    c == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
                set(kVTCompressionPropertyKey_ExpectedFrameRate, 60 as CFNumber)
                set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 100_000 as CFNumber)
                set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 3600 as CFNumber)
                set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
                set(kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanFalse)
                set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
                set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
                set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
                width = w; height = h
                applyBitrate(s)
                VTCompressionSessionPrepareToEncodeFrames(s)
                session = s
                codec = c
                Log.info("encoder: \(c == .hevc ? "HEVC" : "H.264") \(w)x\(h) lowLatency=\(lowLatency) \(bitrate / 1_000_000) Mbps")
                return true
            }
        }
        Log.error("encoder: could not create a session for \(w)x\(h)")
        return false
    }

    func encode(_ pb: CVPixelBuffer, pts: CMTime) {
        let w = Int32(CVPixelBufferGetWidth(pb)), h = Int32(CVPixelBufferGetHeight(pb))
        if session == nil || w != width || h != height {
            guard makeSession(w: w, h: h) else { return }
            requestKeyframe()
        }
        guard let session else { return }
        lock.lock()
        let rate = bitrateChanged
        bitrateChanged = false
        lock.unlock()
        if rate { applyBitrate(session) }
        lock.lock()
        let key = forceKey
        forceKey = false
        inFlightCount += 1
        lock.unlock()
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let codec = self.codec
        let st = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts,
                                                 duration: .invalid, frameProperties: props, infoFlagsOut: nil) {
            [weak self] status, _, sample in
            guard let self else { return }
            self.lock.lock(); self.inFlightCount -= 1; self.lock.unlock()
            guard status == noErr, let sample, CMSampleBufferDataIsReady(sample) else {
                if status != noErr { Log.warn("encoder: frame error \(status)") }
                return
            }
            if let payload = Self.payload(sample, codec: codec, width: w, height: h) {
                self.onEncoded?(payload.0, payload.1)
            }
        }
        if st != noErr {
            lock.lock(); inFlightCount -= 1; forceKey = forceKey || key; lock.unlock()
            Log.warn("encoder: encode failed \(st); recreating")
            invalidate()
        }
    }

    private static func payload(_ sb: CMSampleBuffer, codec: VideoCodec, width: Int32, height: Int32) -> (Data, Bool)? {
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let bb = CMSampleBufferGetDataBuffer(sb) else { return nil }

        var paramSets: [Data] = []
        var nalLen: Int32 = 4
        var count = 0
        let getter: (Int, UnsafeMutablePointer<UnsafePointer<UInt8>?>, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Int>?, UnsafeMutablePointer<Int32>?) -> OSStatus = { idx, ptr, size, cnt, nl in
            codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: ptr, parameterSetSizeOut: size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nl)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: ptr, parameterSetSizeOut: size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nl)
        }
        var p0: UnsafePointer<UInt8>?
        var s0 = 0
        if getter(0, &p0, &s0, &count, &nalLen) != noErr { return nil }
        if isKey {
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?
                var s = 0
                if getter(i, &p, &s, nil, nil) == noErr, let p { paramSets.append(Data(bytes: p, count: s)) }
            }
        }

        let len = CMBlockBufferGetDataLength(bb)
        var out = Data(capacity: len + 64)
        out.append(codec.rawValue)
        out.append(UInt8(nalLen))
        var w16 = UInt16(width).littleEndian, h16 = UInt16(height).littleEndian
        out.append(Data(bytes: &w16, count: 2))
        out.append(Data(bytes: &h16, count: 2))
        out.append(UInt8(paramSets.count))
        for ps in paramSets {
            var l = UInt16(ps.count).littleEndian
            out.append(Data(bytes: &l, count: 2))
            out.append(ps)
        }
        let start = out.count
        out.count += len
        let st = out.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: $0.baseAddress! + start) }
        guard st == noErr else { return nil }
        return (out, isKey)
    }
}
