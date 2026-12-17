import AppKit
import TailgateCore

/// Watches the host's system cursor and reports shape changes, so the viewer's local
/// pointer can take the same shape (I-beam, hand, resize…) without drawing a laggy remote one.
@MainActor
final class CursorMonitor {
    private var timer: Timer?
    private var lastKey: String?
    var onChange: ((ControlMessage) -> Void)?

    func start() {
        guard timer == nil else { return }
        lastKey = nil
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func resend() { lastKey = nil }

    private func poll() {
        guard let cursor = NSCursor.currentSystem else { return }
        let img = cursor.image
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let hot = cursor.hotSpot
        // Cheap identity: size, hotspot and a sparse sample of the bitmap.
        let rep = NSBitmapImageRep(cgImage: cg)
        var key = "\(img.size.width)x\(img.size.height)@\(hot.x),\(hot.y)"
        if let data = rep.bitmapData {
            let n = rep.bytesPerRow * rep.pixelsHigh
            var acc: UInt64 = 1469598103934665603
            var i = 0
            while i < n { acc = (acc ^ UInt64(data[i])) &* 1099511628211; i += 7 }
            key += "#\(acc)"
        }
        guard key != lastKey else { return }
        lastKey = key
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        onChange?(.cursor(png: png, width: img.size.width, height: img.size.height, hotX: hot.x, hotY: hot.y))
    }
}
