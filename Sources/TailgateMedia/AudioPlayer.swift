import AVFoundation
import TailgateCore

/// Plays 48 kHz stereo Int16 PCM packets with a small jitter buffer.
public final class AudioPlayer {
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode!
    private var ring = [Float](repeating: 0, count: 48000 * 2) // 1 s stereo interleaved
    private var readIdx = 0
    private var writeIdx = 0
    private var buffered = 0 // frames
    private var started = false
    private var lock = os_unfair_lock()
    private let startThreshold = 1440   // 30 ms
    private let maxBuffered = 7200      // 150 ms
    public private(set) var isRunning = false

    public init() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        node = AVAudioSourceNode(format: format) { [unowned self] _, _, frameCount, abl -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(abl)
            let l = buffers[0].mData!.assumingMemoryBound(to: Float.self)
            let r = buffers.count > 1 ? buffers[1].mData!.assumingMemoryBound(to: Float.self) : l
            os_unfair_lock_lock(&self.lock)
            let n = Int(frameCount)
            if !self.started && self.buffered >= self.startThreshold { self.started = true }
            for i in 0..<n {
                if self.started && self.buffered > 0 {
                    l[i] = self.ring[self.readIdx * 2]
                    r[i] = self.ring[self.readIdx * 2 + 1]
                    self.readIdx = (self.readIdx + 1) % 48000
                    self.buffered -= 1
                } else {
                    l[i] = 0; r[i] = 0
                    if self.started { self.started = false } // underrun → re-buffer
                }
            }
            os_unfair_lock_unlock(&self.lock)
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    public func start() {
        guard !isRunning else { return }
        do { try engine.start(); isRunning = true } catch { Log.warn("audio: engine start failed \(error)") }
    }

    public func stop() {
        engine.stop()
        isRunning = false
        os_unfair_lock_lock(&lock); buffered = 0; started = false; os_unfair_lock_unlock(&lock)
    }

    public func push(_ bytes: UnsafeRawBufferPointer) {
        guard isRunning else { return }
        let samples = bytes.count / 2
        let frames = samples / 2
        os_unfair_lock_lock(&lock)
        for i in 0..<frames {
            let lv = bytes.loadUnaligned(fromByteOffset: i * 4, as: Int16.self)
            let rv = bytes.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self)
            ring[writeIdx * 2] = Float(lv) / 32768
            ring[writeIdx * 2 + 1] = Float(rv) / 32768
            writeIdx = (writeIdx + 1) % 48000
            buffered += 1
        }
        if buffered > maxBuffered {
            // Drift / burst: drop the oldest audio to keep latency bounded.
            let drop = buffered - startThreshold
            readIdx = (readIdx + drop) % 48000
            buffered -= drop
        }
        os_unfair_lock_unlock(&lock)
    }
}
