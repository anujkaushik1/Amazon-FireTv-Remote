import Foundation
import Network

public enum DiscoveryEvent: Sendable, Equatable {
    case found(FireTVDevice)
    case problem(String)
}

/// Finds Fire TV devices with Bonjour (`_amzn-wplay._tcp`). No multicast entitlement is needed.
public enum FireTVDiscovery {
    public static let serviceType = "_amzn-wplay._tcp"

    public static func events() -> AsyncStream<DiscoveryEvent> {
        AsyncStream { continuation in
            let session = BrowseSession(continuation)
            continuation.onTermination = { _ in session.stop() }
            session.start()
        }
    }
}

private final class BrowseSession: @unchecked Sendable {
    private let q = DispatchQueue(label: "FireTVDiscovery", qos: .userInitiated)
    private let continuation: AsyncStream<DiscoveryEvent>.Continuation
    private let browser: NWBrowser
    private var resolving: [String: NWConnection] = [:]
    private var reported = Set<String>()
    private var stopped = false

    init(_ continuation: AsyncStream<DiscoveryEvent>.Continuation) {
        self.continuation = continuation
        let p = NWParameters()
        p.includePeerToPeer = false
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: FireTVDiscovery.serviceType, domain: "local."), using: p)
    }

    func start() {
        browser.stateUpdateHandler = { [weak self] s in self?.browserState(s) }
        browser.browseResultsChangedHandler = { [weak self] _, changes in
            guard let self else { return }
            for change in changes {
                switch change {
                case .added(let r): self.resolve(r)
                case .changed(_, let r, _): self.resolve(r)
                default: break
                }
            }
        }
        browser.start(queue: q)
    }

    func stop() {
        q.async {
            self.stopped = true
            self.browser.cancel()
            for c in self.resolving.values { c.cancel() }
            self.resolving.removeAll()
        }
    }

    private func browserState(_ s: NWBrowser.State) {
        switch s {
        case .waiting(let e): continuation.yield(.problem(Self.describe(e)))
        case .failed(let e): continuation.yield(.problem(Self.describe(e))); continuation.finish()
        default: break
        }
    }

    private func resolve(_ result: NWBrowser.Result) {
        guard !stopped, case .service(let serviceName, _, _, _) = result.endpoint else { return }
        var txt: [String: String] = [:]
        if case .bonjour(let record) = result.metadata { txt = record.dictionary }
        let id = (txt["u"].flatMap { $0.isEmpty ? nil : $0 }) ?? serviceName
        guard !reported.contains(id), resolving[id] == nil else { return }
        let name = (txt["n"].flatMap { $0.isEmpty ? nil : $0 }) ?? serviceName
        let securePort = txt["sp"].flatMap { UInt16($0) }.flatMap { $0 == 0 ? nil : $0 }

        // A UDP "connection" resolves the service to an address without sending any packet.
        let p = NWParameters.udp
        p.includePeerToPeer = false
        p.prohibitedInterfaceTypes = [.cellular]
        if let ip = p.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let c = NWConnection(to: result.endpoint, using: p)
        resolving[id] = c
        c.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready, .waiting, .failed:
                let endpoint = c.currentPath?.remoteEndpoint
                if let host = Self.address(endpoint), self.reported.insert(id).inserted {
                    self.continuation.yield(.found(FireTVDevice(id: id, name: name, host: host,
                                                                castPort: Self.port(endpoint), castSecurePort: securePort)))
                }
                self.finish(id)
            case .cancelled:
                c.stateUpdateHandler = nil
            default:
                break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 4) { [weak self] in self?.finish(id) }
    }

    private func finish(_ id: String) { resolving.removeValue(forKey: id)?.cancel() }

    static func port(_ endpoint: NWEndpoint?) -> UInt16? {
        guard case .hostPort(_, let port)? = endpoint, port.rawValue != 0 else { return nil }
        return port.rawValue
    }

    static func address(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return a.rawValue.map(String.init).joined(separator: ".")
        case .name(let n, _): return n
        default: return nil
        }
    }

    static func describe(_ e: NWError) -> String {
        if case .dns(let code) = e, code == -65570 {
            return "Allow Local Network access: Settings → Privacy & Security → Local Network."
        }
        return "Network search is not available (\(e.localizedDescription))."
    }
}
