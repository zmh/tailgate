import AVFoundation
import CoreMedia
import ScreenCaptureKit
import TailgateCore

/// One ScreenCaptureKit stream for a single window (video), optionally plus an
/// app-scoped audio stream.
final class WindowCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "tailgate.capture", qos: .userInteractive)
    let audioQueue = DispatchQueue(label: "tailgate.audio", qos: .userInteractive)
    private var stream: SCStream?
    private var audioStream: SCStream?
    private var config = SCStreamConfiguration()

    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// Called (throttled) when the captured content no longer fills the frame (window size drifted).
    var onAspectMismatch: (() -> Void)?
    private var lastMismatch: CFAbsoluteTime = 0
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onStop: ((Error?) -> Void)?

    private let coverLock = NSLock()
    private var _cover: CGRect?
    /// Part of the picture (as fractions of its width and height, from the top-left) to paint over with the
    /// colour beside it. Used for a window's close…zoom buttons: the viewer shows its own buttons there, and
    /// macOS draws a "being shared" capsule behind them that would otherwise show through.
    var cover: CGRect? {
        get { coverLock.lock(); defer { coverLock.unlock() }; return _cover }
        set { coverLock.lock(); _cover = newValue; coverLock.unlock() }
    }

    /// Fill `r` in a bi-planar YCbCr buffer, each row with the pixel just right of it.
    static func paintOver(_ pb: CVPixelBuffer, fraction r: CGRect) {
        guard CVPixelBufferGetPlaneCount(pb) == 2, CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else { continue }
            let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let bytes = plane == 0 ? 1 : 2
            let x0 = max(0, Int(r.minX * Double(w))), x1 = Int((r.maxX * Double(w)).rounded(.up))
            let y0 = max(0, Int(r.minY * Double(h))), y1 = min(h, Int((r.maxY * Double(h)).rounded(.up)))
            guard x0 < x1, x1 + 1 < w, y0 < y1 else { continue }
            for y in y0..<y1 {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                for x in x0..<x1 {
                    for b in 0..<bytes { row[x * bytes + b] = row[(x1 + 1) * bytes + b] }
                }
            }
        }
    }

    static func makeConfig(width: Int, height: Int) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = width
        c.height = height
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorSpaceName = CGColorSpace.sRGB
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        c.queueDepth = 5
        c.showsCursor = false
        c.scalesToFit = true
        c.ignoreShadowsSingleWindow = true
        c.capturesAudio = false
        return c
    }

    func start(window: SCWindow, width: Int, height: Int) async throws {
        try await start(filter: SCContentFilter(desktopIndependentWindow: window), width: width, height: height, showsCursor: false)
        Log.info("capture: started window \(window.windowID) at \(width)x\(height)")
    }

    func start(filter: SCContentFilter, width: Int, height: Int, showsCursor: Bool) async throws {
        config = Self.makeConfig(width: width, height: height)
        config.showsCursor = showsCursor
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func update(width: Int, height: Int) async {
        guard let stream, width != config.width || height != config.height else { return }
        config.width = width
        config.height = height
        do {
            try await stream.updateConfiguration(config)
            Log.info("capture: resized to \(width)x\(height)")
        } catch {
            Log.warn("capture: updateConfiguration failed: \(error)")
        }
    }

    func startAudio(pid: pid_t) async {
        guard audioStream == nil else { return }
        do {
            let content = try await WindowCatalog.shareable()
            guard let app = content.applications.first(where: { $0.processID == pid }),
                  let display = content.displays.first else { return }
            let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
            let c = SCStreamConfiguration()
            c.capturesAudio = true
            c.sampleRate = 48000
            c.channelCount = 2
            c.excludesCurrentProcessAudio = true
            c.width = 2
            c.height = 2
            c.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let s = SCStream(filter: filter, configuration: c, delegate: self)
            try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            try await s.startCapture()
            audioStream = s
            Log.info("capture: audio started for pid \(pid)")
        } catch {
            Log.warn("capture: audio failed: \(error)")
        }
    }

    func stopAudio() {
        audioStream?.stopCapture { _ in }
        audioStream = nil
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
        stopAudio()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: raw) == .complete,
                  let pb = CMSampleBufferGetImageBuffer(sb) else { return }
            if let info = attachments.first, let rectDict = info[.contentRect] {
                let rect = CGRect(dictionaryRepresentation: rectDict as! CFDictionary) ?? .zero
                let outW = Double(CVPixelBufferGetWidth(pb)), outH = Double(CVPixelBufferGetHeight(pb))
                if rect.width > 0, rect.height > 0, outW > 0, outH > 0 {
                    let a = Double(rect.width / rect.height), b = outW / outH
                    let now = CFAbsoluteTimeGetCurrent()
                    if abs(a - b) / b > 0.015, now - lastMismatch > 0.4 {
                        lastMismatch = now
                        onAspectMismatch?()
                    }
                }
            }
            if let cover { Self.paintOver(pb, fraction: cover) }
            onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(sb))
        case .audio:
            onAudio?(sb)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.warn("capture: stream stopped: \(error)")
        if stream === self.stream {
            self.stream = nil
            onStop?(error)
        }
    }
}

/// Converts SCK audio buffers to interleaved Int16 48 kHz stereo and chunks them into 5 ms packets.
final class AudioPacketizer {
    static let framesPerPacket = 240
    private var pending = [Int16]()

    func process(_ sb: CMSampleBuffer, emit: (Data) -> Void) {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else { return }
        var blockBuffer: CMBlockBuffer?
        var ablSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &ablSize, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let ablPtr = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablPtr.deallocate() }
        let abl = ablPtr.assumingMemoryBound(to: AudioBufferList.self)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl,
            bufferListSize: ablSize, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &blockBuffer) == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = Int(asbd.mChannelsPerFrame)
        guard isFloat, channels > 0 else { return }
        let frames = CMSampleBufferGetNumSamples(sb)

        func sample(_ ch: Int, _ i: Int) -> Float {
            let c = min(ch, channels - 1)
            if nonInterleaved {
                guard c < buffers.count, let d = buffers[c].mData else { return 0 }
                return d.assumingMemoryBound(to: Float.self)[i]
            } else {
                guard let d = buffers[0].mData else { return 0 }
                return d.assumingMemoryBound(to: Float.self)[i * channels + c]
            }
        }
        pending.reserveCapacity(pending.count + frames * 2)
        for i in 0..<frames {
            for ch in 0..<2 {
                let v = max(-1, min(1, sample(ch, i)))
                pending.append(Int16(v * 32767))
            }
        }
        let chunk = Self.framesPerPacket * 2
        var offset = 0
        while pending.count - offset >= chunk {
            let data = pending[offset..<(offset + chunk)].withUnsafeBytes { Data($0) }
            emit(data)
            offset += chunk
        }
        pending.removeFirst(offset)
    }
}
