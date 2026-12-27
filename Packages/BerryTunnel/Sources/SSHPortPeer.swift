import Darwin
import NIOCore

/// A connection to a port of the tunnel on 127.0.0.1, as its other end has it.
/// TCP has no option that names the process there, as `LOCAL_PEERPID` does for
/// a Unix socket, so it is looked for among the sockets of the processes that
/// may connect.
struct SSHPortPeer: Equatable {
    let port: Int
    let tunnelPort: Int

    init(port: Int, tunnelPort: Int) {
        self.port = port
        self.tunnelPort = tunnelPort
    }

    /// The other end of an accepted connection, nil once that is closed.
    init?(of accepted: Channel) {
        guard let port = accepted.remoteAddress?.port, let tunnelPort = accepted.localAddress?.port else { return nil }
        self.init(port: port, tunnelPort: tunnelPort)
    }

    /// Whether `pid` holds that end now. False also where macOS does not say.
    ///
    /// The app may always list its own sockets. The App Sandbox keeps those of
    /// other processes from it (`process-info-pidfdinfo` with `target self` in
    /// appsandbox-common.sb of macOS 27.3), and there the kernel's list of all
    /// connections answers for a tool the app started, where it shows one
    /// (`SSHToolRecognition`). That list is asked first: each refusal of the
    /// sandbox is a line in the log of macOS.
    func isHeld(by pid: pid_t) -> Bool {
        if pid != getpid(), holderInKernelList() == pid { return true }
        return Self.sockets(of: pid).contains(self)
    }

    /// The connections of `pid` between two ports of 127.0.0.1, without those
    /// that this process may not read.
    private static func sockets(of pid: pid_t) -> [SSHPortPeer] {
        let entry = MemoryLayout<proc_fdinfo>.stride
        // Room for the ones that are opened meanwhile.
        let count = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)) / entry + 32
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(count * entry))
        guard size > 0 else { return [] }
        return descriptors.prefix(Int(size) / entry).compactMap { descriptor in
            guard descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return nil }
            var info = socket_fdinfo()
            let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return nil }
            let ends = info.psi.soi_proto.pri_tcp.tcpsi_ini
            let loopback = inet_addr("127.0.0.1")
            guard ends.insi_laddr.ina_46.i46a_addr4.s_addr == loopback,
                  ends.insi_faddr.ina_46.i46a_addr4.s_addr == loopback else { return nil }
            return SSHPortPeer(
                port: Int(UInt16(truncatingIfNeeded: ends.insi_lport).byteSwapped),
                tunnelPort: Int(UInt16(truncatingIfNeeded: ends.insi_fport).byteSwapped))
        }
    }

    /// The process the kernel's list of TCP connections names for that end.
    ///
    /// The list is the one netstat prints. Its records (`xinpcb_n`,
    /// `xsocket_n`) are not in the SDK, so their layout is checked at each
    /// call: the list must name this process for the end that it has itself.
    /// nil where it does not, and where it leaves the other end out, as macOS
    /// 27.3 did for a program outside the sandbox.
    private func holderInKernelList() -> pid_t? {
        let name = "net.inet.tcp.pcblist_n"
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        // Room for the connections that are made meanwhile.
        size += size / 4 + 4096
        var list = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &list, &size, nil, 0) == 0 else { return nil }
        let holders = Self.holders(in: Array(list.prefix(size)))
        let ownEnd = SSHPortPeer(port: tunnelPort, tunnelPort: port)
        guard holders[ownEnd.key] == getpid() else { return nil }
        return holders[key]
    }

    /// The ends of a connection as one number, for a dictionary.
    private var key: UInt32 { UInt32(port) << 16 | UInt32(tunnelPort) }

    /// Each record begins with its length and its kind, and is padded to eight
    /// bytes. The record of a connection comes before the one of its socket.
    static func holders(in list: [UInt8]) -> [UInt32: pid_t] {
        let connection: UInt32 = 0x10, socket: UInt32 = 0x01
        // The fields read end here. The record after the last one has 24 bytes.
        let used = 80, last = 24
        let loopback = inet_addr("127.0.0.1")
        return list.withUnsafeBytes { bytes in
            func word(_ offset: Int) -> UInt32 { bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            func port(_ offset: Int) -> UInt32 {
                UInt32(UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
            }
            var holders: [UInt32: pid_t] = [:]
            var ends: UInt32?
            guard bytes.count >= 8 else { return holders }
            var offset = (Int(word(0)) + 7) & ~7
            while offset + 8 <= bytes.count {
                let length = Int(word(offset))
                guard length > last, offset + length <= bytes.count else { break }
                switch word(offset + 4) {
                case connection where length < used, socket where length < used: return [:]
                case connection:
                    let isLocal = word(offset + 60) == loopback && word(offset + 76) == loopback
                    ends = isLocal ? port(offset + 18) << 16 | port(offset + 16) : nil
                case socket:
                    if let ends { holders[ends] = pid_t(bitPattern: word(offset + 68)) }
                    ends = nil
                default: break
                }
                offset += (length + 7) & ~7
            }
            return holders
        }
    }
}
