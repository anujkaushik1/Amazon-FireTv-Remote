import Foundation
import Network

/// Local-network routing facts, read from the interface table (`getifaddrs`, a few microseconds).
public enum LAN {
    /// The interface whose own IPv4 subnet holds a peer, and this device's address on it.
    public struct Route: Sendable, Equatable {
        public let interface: String
        public let localIP: String
    }

    /// The most specific non-loopback interface whose subnet holds `peer`. Nil for a name, IPv6 or a routed peer.
    public static func route(to peer: String) -> Route? { scan(peer).best }

    /// The interface to bind a connection to `peer` to, so that a VPN which also routes the LAN subnet
    /// into its tunnel does not carry it away. Nil (normal routing) when no interface subnet holds the peer,
    /// or when the peer is this device.
    public static func interface(for peer: String) -> NWInterface? {
        guard let r = route(to: peer), r.localIP != peer else { return nil }
        return IPv4Address(peer + "%" + r.interface)?.interface
    }

    /// This device's IPv4 address that `peer` can reach (same subnet), else the Wi-Fi (en0) address, else nil.
    public static func localIPv4(reaching peer: String) -> String? {
        let s = scan(peer)
        return s.best?.localIP ?? s.wifi
    }

    private static func scan(_ peer: String) -> (best: Route?, wifi: String?) {
        var target = in_addr()
        let havePeer = inet_pton(AF_INET, peer, &target) == 1
        let peerHost = UInt32(bigEndian: target.s_addr)
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return (nil, nil) }
        defer { freeifaddrs(list) }
        var best: (route: Route, mask: UInt32)?
        var wifi: String?
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            p = cur.pointee.ifa_next
            let flags = Int32(bitPattern: cur.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let name = String(cString: cur.pointee.ifa_name)
            if wifi == nil, name == "en0" { wifi = ipString(addr) }
            guard havePeer, let nm = cur.pointee.ifa_netmask else { continue }
            let mask = UInt32(bigEndian: nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
            let host = UInt32(bigEndian: addr.s_addr)
            guard mask != 0, host & mask == peerHost & mask, mask > (best?.mask ?? 0), let ip = ipString(addr) else { continue }
            best = (Route(interface: name, localIP: ip), mask)
        }
        return (best?.route, wifi)
    }

    private static func ipString(_ addr: in_addr) -> String? {
        var a = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let ok = buf.withUnsafeMutableBufferPointer { inet_ntop(AF_INET, &a, $0.baseAddress, socklen_t(INET_ADDRSTRLEN)) != nil }
        guard ok else { return nil }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}
