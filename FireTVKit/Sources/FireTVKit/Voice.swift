import Foundation
import Network

/// Streams 16 kHz mono 16-bit PCM to the TV's voice socket (`wss://<tv>:9090`).
/// Audio sent before the socket is open is buffered (up to 10 s) and flushed in order.
public final class VoiceStream: @unchecked Sendable {
    public static let port: UInt16 = 9090
    private let q = DispatchQueue(label: "FireTVVoice", qos: .userInteractive)
    private var conn: NWConnection?
    private var ready = false
    private var closed = false
    private var buffered: [Data] = []
    private var onState: (@Sendable (Bool) -> Void)?
    private var bufferedBytes = 0
    private let maxBuffered = 16_000 * 2 * 10

    public init() {}

    public func open(host: String, token: String?, port: UInt16 = VoiceStream.port, onState: (@Sendable (Bool) -> Void)? = nil) {
        q.async {
            guard !self.closed, self.conn == nil, let url = URL(string: "wss://\(host):\(port)") else { return }
            let ws = NWProtocolWebSocket.Options()
            ws.autoReplyPing = true
            var headers = [("x-api-key", FireTVLink.apiKey)]
            if let token { headers.append(("x-client-token", token)) }
            ws.setAdditionalHeaders(headers)
            let p = FireTVLink.parameters(tls: true, queue: self.q, host: host)
            p.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
            let c = NWConnection(to: .url(url), using: p)
            self.conn = c
            self.onState = onState
            // Covers a TLS or WebSocket handshake that never completes.
            self.q.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.conn === c, !self.ready else { return }
                self.fail(c)
            }
            c.stateUpdateHandler = { [weak self] s in
                guard let self else { return }
                switch s {
                case .ready:
                    self.ready = true
                    for chunk in self.buffered { self.write(chunk, c) }
                    self.buffered.removeAll()
                    self.bufferedBytes = 0
                    self.drain(c)
                    onState?(true)
                    if self.closed { self.finish(c) }
                case .failed, .waiting:
                    self.fail(c)
                default:
                    break
                }
            }
            c.start(queue: self.q)
        }
    }

    public func send(_ pcm: Data) {
        q.async {
            guard !self.closed else { return }
            if self.ready, let c = self.conn {
                self.write(pcm, c)
            } else if self.bufferedBytes + pcm.count <= self.maxBuffered {
                self.buffered.append(pcm)
                self.bufferedBytes += pcm.count
            }
        }
    }

    public func close() {
        q.async {
            self.closed = true
            if self.ready, let c = self.conn { self.finish(c) }
            else if self.conn == nil { self.buffered.removeAll() }
            // A socket still opening flushes its buffer, then closes in the .ready handler.
        }
    }

    /// Ends a socket that failed to open or broke: drops buffered audio and refuses more.
    private func fail(_ c: NWConnection) {
        guard conn === c else { return }
        c.stateUpdateHandler = nil
        c.cancel()
        conn = nil
        ready = false
        closed = true
        buffered.removeAll()
        bufferedBytes = 0
        onState?(false)
        onState = nil
    }

    private func write(_ data: Data, _ c: NWConnection) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        c.send(content: data, contentContext: NWConnection.ContentContext(identifier: "pcm", metadata: [meta]), isComplete: true, completion: .idempotent)
    }

    private func finish(_ c: NWConnection) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = .protocolCode(.normalClosure)
        c.send(content: nil, contentContext: NWConnection.ContentContext(identifier: "close", metadata: [meta]), isComplete: true, completion: .contentProcessed { _ in
            c.cancel()
        })
        q.asyncAfter(deadline: .now() + 1) { c.cancel() }
    }

    private func drain(_ c: NWConnection) {
        c.receiveMessage { [weak self] _, _, _, error in
            guard let self, error == nil, self.conn === c else { return }
            self.drain(c)
        }
    }
}
