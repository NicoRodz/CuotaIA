import Darwin
import Foundation

/// Identidad de un proceso: el pid solo se reutiliza, la hora de inicio no.
struct ProcIdentity: Hashable, Codable {
    let pid: Int32
    let startMicros: UInt64
}

/// Un socket TCP en escucha tal como lo entrega el kernel, antes de deduplicar IPv4/IPv6.
struct RawListener: Codable, Equatable {
    var identity: ProcIdentity
    var port: UInt16
    /// Dirección de bind textual: `0.0.0.0`, `::`, `127.0.0.1`, `::1`…
    var address: String
}

/// Datos de un proceso que escucha, o de uno de sus ancestros hasta launchd.
struct PortProcess: Codable, Equatable {
    var identity: ProcIdentity
    var ppid: Int32
    var pgid: Int32
    var uid: UInt32
    var name: String
    var path: String?
    var argv: [String]
    var cwd: String?
    /// Solo las variables que pasan `PortEnvFilter`; el resto nunca sale del escáner.
    var env: [String: String]
}

/// Escaneo completo: sockets en escucha y los procesos que los explican.
struct PortSnapshot: Codable, Equatable {
    var takenAt: TimeInterval
    var listeners: [RawListener]
    var processes: [PortProcess]
}

/// Origen de un snapshot: la máquina real o un JSON de fixture.
protocol PortSource {
    func snapshot() throws -> PortSnapshot
}

/// Lee un snapshot guardado en disco, para verificar la lógica pura sin tocar la máquina.
struct FixturePortSource: PortSource {
    let url: URL

    func snapshot() throws -> PortSnapshot {
        try JSONDecoder().decode(PortSnapshot.self, from: Data(contentsOf: url))
    }
}

/// Filtro del entorno de un proceso: lista blanca ampliable y lista negra que siempre gana.
/// Vive junto a la lectura de `KERN_PROCARGS2` para que un secreto no salga del escáner.
enum PortEnvFilter {
    static let allowed: Set<String> = [
        "PORT", "HOST", "NODE_ENV", "RAILS_ENV", "DJANGO_SETTINGS_MODULE", "VIRTUAL_ENV"
    ]
    private static let denied = try! NSRegularExpression(
        pattern: "TOKEN|SECRET|KEY|PASS|AUTH|COOKIE",
        options: [.caseInsensitive]
    )

    static func isDenied(_ name: String) -> Bool {
        let range = NSRange(name.startIndex..., in: name)
        return denied.firstMatch(in: name, options: [], range: range) != nil
    }

    static func filter(_ env: [String: String]) -> [String: String] {
        env.filter { allowed.contains($0.key) && !isDenied($0.key) }
    }
}

/// Constantes de `sys/proc_info.h`: se fijan aquí porque Swift no importa todas las macros.
private enum ProcInfo {
    static let pidListFDs: Int32 = 1
    static let pidTBSDInfo: Int32 = 3
    static let pidVnodePathInfo: Int32 = 9
    static let pidFDSocketInfo: Int32 = 3
    static let fdTypeSocket: UInt32 = 2
    static let sockInfoTCP: Int32 = 2
    static let tcpStateListen: Int32 = 1
    static let inIPv4: UInt8 = 1
    static let inIPv6: UInt8 = 2
}

/// Escáner libproc: sin fork, una pasada por los pids visibles para el usuario actual.
struct LivePortSource: PortSource {
    func snapshot() throws -> PortSnapshot {
        var listeners: [RawListener] = []
        var identities: [Int32: ProcIdentity] = [:]
        var infos: [Int32: proc_bsdinfo] = [:]

        for pid in LivePortSource.allPids() {
            let found = LivePortSource.listeners(of: pid)
            guard !found.isEmpty, let bsd = LivePortSource.bsdInfo(of: pid) else {
                continue
            }
            let identity = LivePortSource.identity(from: bsd, pid: pid)
            identities[pid] = identity
            infos[pid] = bsd
            for socket in found {
                listeners.append(
                    RawListener(identity: identity, port: socket.port, address: socket.address)
                )
            }
        }

        // Los listeners y su cadena de ancestros: el launcher se busca subiendo por ppid.
        var processes: [PortProcess] = []
        var seen = Set<Int32>()
        for (pid, bsd) in infos {
            var currentPid = pid
            var currentInfo: proc_bsdinfo? = bsd
            while currentPid > 1, !seen.contains(currentPid) {
                seen.insert(currentPid)
                guard let info = currentInfo ?? LivePortSource.bsdInfo(of: currentPid) else {
                    break
                }
                processes.append(LivePortSource.process(pid: currentPid, info: info))
                currentPid = Int32(info.pbi_ppid)
                currentInfo = nil
            }
        }

        processes.sort { $0.identity.pid < $1.identity.pid }
        listeners.sort {
            ($0.port, $0.identity.pid, $0.address) < ($1.port, $1.identity.pid, $1.address)
        }
        return PortSnapshot(
            takenAt: Date().timeIntervalSince1970,
            listeners: listeners,
            processes: processes
        )
    }

    /// Todos los pids que el kernel lista; los de otros usuarios fallarán después con EPERM.
    static func allPids() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else {
            return []
        }
        var buffer = [Int32](repeating: 0, count: Int(count) + 64)
        let size = proc_listallpids(&buffer, Int32(buffer.count * MemoryLayout<Int32>.size))
        guard size > 0 else {
            return []
        }
        return buffer.prefix(Int(size)).filter { $0 > 0 }
    }

    /// Sockets TCP en LISTEN del proceso, o vacío si no es visible o no escucha.
    static func listeners(of pid: Int32) -> [(port: UInt16, address: String)] {
        let needed = proc_pidinfo(pid, ProcInfo.pidListFDs, 0, nil, 0)
        guard needed > 0 else {
            return []
        }
        let entrySize = MemoryLayout<proc_fdinfo>.size
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / entrySize + 16)
        let bytes = proc_pidinfo(
            pid, ProcInfo.pidListFDs, 0, &fds, Int32(fds.count * entrySize)
        )
        guard bytes > 0 else {
            return []
        }

        var result: [(port: UInt16, address: String)] = []
        for fd in fds.prefix(Int(bytes) / entrySize) where fd.proc_fdtype == ProcInfo.fdTypeSocket {
            var info = socket_fdinfo()
            let read = proc_pidfdinfo(
                pid,
                fd.proc_fd,
                ProcInfo.pidFDSocketInfo,
                &info,
                Int32(MemoryLayout<socket_fdinfo>.size)
            )
            guard read == Int32(MemoryLayout<socket_fdinfo>.size),
                  info.psi.soi_kind == ProcInfo.sockInfoTCP,
                  info.psi.soi_proto.pri_tcp.tcpsi_state == ProcInfo.tcpStateListen
            else {
                continue
            }
            let socket = info.psi.soi_proto.pri_tcp.tcpsi_ini
            // `insi_lport` viene en network byte order.
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: socket.insi_lport))
            guard port != 0 else {
                continue
            }
            result.append((port, address(of: socket)))
        }
        return result
    }

    /// Texto de la dirección de bind; un socket dual-stack se reporta como `::`.
    private static func address(of socket: in_sockinfo) -> String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if socket.insi_vflag & ProcInfo.inIPv6 != 0 {
            var address = socket.insi_laddr.ina_6
            inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count))
        } else {
            var address = socket.insi_laddr.ina_46.i46a_addr4
            inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count))
        }
        return String(cString: buffer)
    }

    static func bsdInfo(of pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, ProcInfo.pidTBSDInfo, 0, &info, size) == size else {
            return nil
        }
        return info
    }

    static func identity(from info: proc_bsdinfo, pid: Int32) -> ProcIdentity {
        ProcIdentity(
            pid: pid,
            startMicros: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
        )
    }

    /// Completa nombre, ruta, cwd, argv y entorno filtrado de un proceso ya identificado.
    static func process(pid: Int32, info: proc_bsdinfo) -> PortProcess {
        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        let path = pathLength > 0 ? String(cString: pathBuffer) : nil

        var nameBuffer = [CChar](repeating: 0, count: 256)
        var name = proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0
            ? String(cString: nameBuffer) : ""
        if name.isEmpty {
            name = path.map { ($0 as NSString).lastPathComponent } ?? "pid \(pid)"
        }

        let args = processArguments(pid: pid)
        return PortProcess(
            identity: identity(from: info, pid: pid),
            ppid: Int32(info.pbi_ppid),
            pgid: Int32(info.pbi_pgid),
            uid: info.pbi_uid,
            name: name,
            path: path,
            argv: args.argv,
            cwd: currentDirectory(of: pid),
            env: PortEnvFilter.filter(args.env)
        )
    }

    static func currentDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, ProcInfo.pidVnodePathInfo, 0, &info, size) == size else {
            return nil
        }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        return path.isEmpty ? nil : path
    }

    /// Lee `KERN_PROCARGS2`: argc, ruta ejecutable, argv y luego el entorno completo.
    static func processArguments(pid: Int32) -> (argv: [String], env: [String: String]) {
        var maxSize: Int32 = 0
        var maxLength = MemoryLayout<Int32>.size
        var maxMib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&maxMib, 2, &maxSize, &maxLength, nil, 0) == 0, maxSize > 0 else {
            return ([], [:])
        }
        var buffer = [UInt8](repeating: 0, count: Int(maxSize))
        var length = buffer.count
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buffer, &length, nil, 0) == 0, length > MemoryLayout<Int32>.size else {
            return ([], [:])
        }

        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var strings: [String] = []
        var index = MemoryLayout<Int32>.size
        // Ruta ejecutable, seguida de NULs de relleno.
        while index < length, buffer[index] != 0 {
            index += 1
        }
        while index < length, buffer[index] == 0 {
            index += 1
        }
        while index < length {
            var end = index
            while end < length, buffer[end] != 0 {
                end += 1
            }
            if end > index {
                strings.append(String(decoding: buffer[index..<end], as: UTF8.self))
            } else {
                break
            }
            index = end + 1
        }

        let argv = Array(strings.prefix(max(argc, 0)))
        var env: [String: String] = [:]
        for entry in strings.dropFirst(argv.count) {
            guard let equals = entry.firstIndex(of: "=") else {
                continue
            }
            env[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
        }
        return (argv, env)
    }
}
