import Foundation
import TailgateCore

/// Remembers where staged windows came from so a crash never strands them on the Stage.
enum WindowJournal {
    struct Entry: Codable { var pid: Int32; var x, y, w, h: Double }

    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tailgate", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("staged-windows.json")
    }

    static func load() -> [String: Entry] {
        guard let d = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: d)) ?? [:]
    }

    static func save(_ e: [String: Entry]) {
        if let d = try? JSONEncoder().encode(e) { try? d.write(to: url, options: .atomic) }
    }

    static func record(windowID: UInt32, pid: Int32, frame: CGRect) {
        var all = load()
        if all[String(windowID)] != nil { return } // keep the first (true) original
        all[String(windowID)] = Entry(pid: pid, x: frame.minX, y: frame.minY, w: frame.width, h: frame.height)
        save(all)
    }

    static func remove(windowID: UInt32) {
        var all = load()
        all[String(windowID)] = nil
        save(all)
    }

    static func original(windowID: UInt32) -> CGRect? {
        guard let e = load()[String(windowID)] else { return nil }
        return CGRect(x: e.x, y: e.y, width: e.w, height: e.h)
    }

    /// Put back any windows a previous run left staged.
    static func restoreLeftovers() {
        let all = load()
        guard !all.isEmpty else { return }
        for (k, e) in all {
            guard let wid = UInt32(k), let ax = AXWindow.find(pid: e.pid, windowID: wid) else { continue }
            ax.setFrame(CGRect(x: e.x, y: e.y, width: e.w, height: e.h))
            Log.info("journal: restored window \(wid)")
        }
        save([:])
    }
}
