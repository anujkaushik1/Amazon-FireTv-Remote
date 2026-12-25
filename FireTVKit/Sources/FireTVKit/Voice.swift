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
            let p = FireTVLink.parameters(tls: true, queue: self.q)
            p.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
            let c = NWConnection(to: .url(url), using: p)
            self.conn = c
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
                    c.stateUpdateHandler = nil
                    c.cancel()
                    self.conn = nil
                    self.ready = false
                    onState?(false)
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
