import Foundation
import Network

/// Length-prefixed JSON control channel over TCP (Nagle disabled for low-latency input).
public final class MessageChannel: @unchecked Sendable {
    public let connection: NWConnection
    public let queue: DispatchQueue
    public var onMessage: ((ControlMessage) -> Void)?
    public var onReady: (() -> Void)?
    public var onClose: ((Error?) -> Void)?

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var closed = false
    /// The message being received. Only touched on `queue`.
    private var body = Data()
    /// Largest message accepted. The biggest real ones are a clipboard image (10 MB, base64) and a
    /// window list with thumbnails.
    private static let maxMessageBytes = 16 * 1024 * 1024

    public static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 6
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        return params
    }

    public init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public static func connect(host: String, port: UInt16 = TailgateConfig.controlPort, queue: DispatchQueue) -> MessageChannel {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: tcpParameters())
        return MessageChannel(connection: conn, queue: queue)
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onReady?()
                self.readHeader()
            case .failed(let err):
                self.finish(err)
            case .cancelled:
                self.finish(nil)
            case .waiting(let err):
                Log.warn("connection waiting: \(err)")
                self.finish(err)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    public var remoteIP: String? {
        if case .hostPort(let host, _) = connection.endpoint {
            var s: String
            switch host {
            case .ipv4(let a): s = "\(a)"
            case .ipv6(let a): s = "\(a)"
            case .name(let n, _): s = n
            @unknown default: return nil
            }
            if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
            return s
        }
        return nil
    }

    public var remotePort: UInt16? {
        if case .hostPort(_, let port) = connection.endpoint { return port.rawValue }
        return nil
    }

    public func send(_ message: ControlMessage) {
        guard !closed else { return }
        do {
            let body = try encoder.encode(message)
            var len = UInt32(body.count).littleEndian
            var frame = Data(bytes: &len, count: 4)
            frame.append(body)
            connection.send(content: frame, completion: .contentProcessed { [weak self] err in
                if let err { Log.warn("send failed: \(err)"); self?.finish(err) }
            })
        } catch {
            Log.error("encode failed: \(error)")
        }
    }

    public func close() {
        connection.cancel()
    }

    private func finish(_ error: Error?) {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?(error)
        onClose = nil
        onMessage = nil
    }

    private func readHeader() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error { self.finish(error); return }
            guard let data, data.count == 4 else {
                if isComplete { self.finish(nil) }
                return
            }
            let len = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
            guard len > 0, len <= Self.maxMessageBytes else {
                Log.warn("message of \(len) bytes refused")
                self.finish(nil)
                return
            }
            self.readBody(Int(len))
        }
    }

    /// Read a message body in pieces into one buffer. Asking the connection for a whole large body at once
    /// (a window list with thumbnails is over a megabyte) handed back data that would not decode.
    private func readBody(_ len: Int) {
        let want = min(len - body.count, 256 * 1024)
        connection.receive(minimumIncompleteLength: 1, maximumLength: want) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error { self.finish(error); return }
            if let data { self.body.append(data) }
            guard self.body.count >= len else {
                if isComplete || (data?.isEmpty ?? true) { self.finish(nil) } else { self.readBody(len) }
                return
            }
            let buffer = self.body
            self.body = Data()
            do {
                let msg = try self.decoder.decode(ControlMessage.self, from: buffer)
                self.onMessage?(msg)
            } catch {
                Log.warn("decode failed (\(len) bytes): \(error)")
            }
            self.readHeader()
        }
    }
}
