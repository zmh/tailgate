#if os(macOS)
import Darwin
import Foundation

/// Finds out who is behind a TCP connection that comes from this Mac itself.
///
/// The address of such a connection (loopback, or this Mac's own Tailscale address) is the same for
/// every account logged in here, so it can't tell the user who is sharing from anyone else.
public enum LocalPeer {
    /// Whether a process of the current user holds the client end of the connection: a TCP socket bound
    /// to `ip`:`port` and connected to `serverPort`. Sockets of other users are not visible to this
    /// lookup, so a connection of theirs is never matched.
    public static func isCurrentUser(ip: String, port: UInt16, serverPort: UInt16) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        let isV4 = inet_pton(AF_INET, ip, &v4) == 1
        guard isV4 || inet_pton(AF_INET6, ip, &v6) == 1 else { return false }

        let pidSize = MemoryLayout<pid_t>.size
        let need = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard need > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(need) / pidSize + 64)
        let used = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * pidSize))
        guard used > 0 else { return false }

        let fdSize = MemoryLayout<proc_fdinfo>.size
        let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
        for pid in pids.prefix(Int(used) / pidSize) where pid > 0 {
            let want = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard want > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(want) / fdSize + 8)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * fdSize))
            guard got > 0 else { continue }
            for fd in fds.prefix(Int(got) / fdSize) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize,
                      info.psi.soi_kind == SOCKINFO_TCP else { continue }
                // Ports are kept in network byte order.
                let tcp = info.psi.soi_proto.pri_tcp.tcpsi_ini
                guard UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_lport)) == port,
                      UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_fport)) == serverPort else { continue }
                if isV4 {
                    if tcp.insi_laddr.ina_46.i46a_addr4.s_addr == v4.s_addr { return true }
                } else {
                    var local = tcp.insi_laddr.ina_6, wanted = v6
                    if memcmp(&local, &wanted, MemoryLayout<in6_addr>.size) == 0 { return true }
                }
            }
        }
        return false
    }
}
#endif
