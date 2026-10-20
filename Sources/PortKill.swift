import Darwin
import Foundation

/// Lo que matar necesita saber de los procesos vivos y cómo señalarlos; inyectable para fixtures.
protocol ProcessTable {
    /// Identidad actual del pid, o nil si no existe.
    func identity(pid: Int32) -> ProcIdentity?
    func process(pid: Int32) -> PortProcess?
    func groupMembers(pgid: Int32) -> [PortProcess]
    func descendants(of pid: Int32) -> [PortProcess]
    /// 0 si salió bien; si no, el errno.
    func send(_ signal: Int32, to pid: Int32) -> Int32
    func sendGroup(_ signal: Int32, to pgid: Int32) -> Int32
    func isPortOpen(_ port: UInt16, hosts: [String]) -> Bool
}

/// La máquina real: libproc para leer, `kill`/`killpg` para señalar.
struct LiveProcessTable: ProcessTable {
    func identity(pid: Int32) -> ProcIdentity? {
        LivePortSource.bsdInfo(of: pid).map { LivePortSource.identity(from: $0, pid: pid) }
    }

    func process(pid: Int32) -> PortProcess? {
        LivePortSource.bsdInfo(of: pid).map { LivePortSource.process(pid: pid, info: $0) }
    }

    func groupMembers(pgid: Int32) -> [PortProcess] {
        LivePortSource.allPids().compactMap { pid in
            guard let info = LivePortSource.bsdInfo(of: pid), Int32(info.pbi_pgid) == pgid else {
                return nil
            }
            return LivePortSource.process(pid: pid, info: info)
        }
    }

    func descendants(of pid: Int32) -> [PortProcess] {
        var children: [Int32: [(Int32, proc_bsdinfo)]] = [:]
        for candidate in LivePortSource.allPids() {
            if let info = LivePortSource.bsdInfo(of: candidate) {
                children[Int32(info.pbi_ppid), default: []].append((candidate, info))
            }
        }
        var result: [PortProcess] = []
        var queue = [pid]
        var seen = Set<Int32>([pid])
        while let current = queue.first {
            queue.removeFirst()
            for (child, info) in children[current] ?? [] where !seen.contains(child) {
                seen.insert(child)
                queue.append(child)
                result.append(LivePortSource.process(pid: child, info: info))
            }
        }
        return result
    }

    func send(_ signal: Int32, to pid: Int32) -> Int32 {
        kill(pid, signal) == 0 ? 0 : errno
    }

    func sendGroup(_ signal: Int32, to pgid: Int32) -> Int32 {
        killpg(pgid, signal) == 0 ? 0 : errno
    }

    func isPortOpen(_ port: UInt16, hosts: [String]) -> Bool {
        PortNet.isOpen(port, hosts: hosts)
    }
}

/// Sockets mínimos a loopback para saber si un puerto sigue aceptando conexiones.
enum PortNet {
    /// Hosts donde buscar: loopback y las direcciones concretas de bind (no las comodín).
    static func hosts(for addresses: [String]) -> [String] {
        let specific = addresses.filter { $0 != "0.0.0.0" && $0 != "::" }
        return Array(Set(["127.0.0.1", "::1"] + specific)).sorted()
    }

    static func isOpen(_ port: UInt16, hosts: [String], timeoutMs: Int32 = 150) -> Bool {
        hosts.contains { connects(host: $0, port: port, timeoutMs: timeoutMs) }
    }

    private static func connects(host: String, port: UInt16, timeoutMs: Int32) -> Bool {
        var v4 = sockaddr_in()
        var v6 = sockaddr_in6()
        let family: Int32
        if inet_pton(AF_INET, host, &v4.sin_addr) == 1 {
            family = AF_INET
            v4.sin_family = sa_family_t(AF_INET)
            v4.sin_port = port.bigEndian
            v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        } else if inet_pton(AF_INET6, host, &v6.sin6_addr) == 1 {
            family = AF_INET6
            v6.sin6_family = sa_family_t(AF_INET6)
            v6.sin6_port = port.bigEndian
            v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        } else {
            return false
        }
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return false
        }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let result: Int32 = family == AF_INET
            ? withUnsafePointer(to: &v4) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            : withUnsafePointer(to: &v6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        if result == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }
        var pollFd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pollFd, 1, timeoutMs) > 0 else {
            return false
        }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
        return error == 0
    }
}

/// A quién llegaría una señal: el grupo del launcher si es seguro, si no el subárbol del listener.
struct KillPlan {
    enum Mode: String {
        case group, subtree, refused
    }

    var mode: Mode
    var port: UInt16
    var hosts: [String]
    var pgid: Int32?
    var leader: ProcIdentity?
    /// Quienes reciben señal, con la identidad guardada al armar el plan.
    var members: [PortProcess]
    /// Por qué se eligió ese modo, o por qué se rechazó.
    var reason: String
    /// Rechazado porque ningún dueño sigue vivo: no hay nada que señalar.
    var gone = false
}

struct SignalReport: Equatable {
    var sent: [String] = []
    var skipped: [String] = []
    var failed: [String] = []
}

enum PortKill {
    static let termGrace: TimeInterval = 5
    static let pollInterval: TimeInterval = 0.2

    static func signalName(_ signal: Int32) -> String {
        signal == SIGKILL ? "SIGKILL" : signal == SIGTERM ? "SIGTERM" : "SIG\(signal)"
    }

    /// Arma el plan verificando que cada dueño siga siendo el mismo proceso que vio el escaneo.
    static func plan(
        row: PortRow,
        table: ProcessTable,
        managed: Set<ProcIdentity> = [],
        selfPid: Int32 = getpid(),
        selfPgid: Int32 = getpgrp(),
        myUID: UInt32 = getuid()
    ) -> KillPlan {
        let hosts = PortNet.hosts(for: row.addresses)
        func refuse(_ reason: String) -> KillPlan {
            KillPlan(mode: .refused, port: row.primaryPort, hosts: hosts, pgid: nil, leader: nil, members: [], reason: reason)
        }
        if row.container != nil {
            return refuse("es un contenedor Docker: se gestiona con Docker, no con señales")
        }
        var owners: [PortProcess] = []
        for identity in row.identities {
            guard let live = table.process(pid: identity.pid) else {
                continue
            }
            guard live.identity == identity else {
                return refuse("el pid \(identity.pid) ya no es el mismo proceso (hora de inicio distinta): se reusó")
            }
            owners.append(live)
        }
        guard !owners.isEmpty else {
            var plan = refuse("el proceso ya no corre")
            plan.gone = true
            return plan
        }
        if owners.contains(where: { $0.identity.pid <= 1 || $0.identity.pid == selfPid }) {
            return refuse("no se señala a launchd ni a CuotaIA")
        }

        // Nunca se señala a quien nos lanzó: un agente o terminal ancestro de este proceso.
        var protected = Set<Int32>([selfPid])
        var cursor = table.process(pid: selfPid)?.ppid ?? 0
        while cursor > 1, !protected.contains(cursor) {
            protected.insert(cursor)
            cursor = table.process(pid: cursor)?.ppid ?? 0
        }

        if owners.contains(where: { protected.contains($0.identity.pid) }) {
            return refuse("el dueño del puerto es un ancestro de CuotaIA: no se señala a quien nos lanzó")
        }

        var fallback = "el launcher no tiene grupo propio"
        if let launcher = row.launcher, let liveLauncher = table.process(pid: launcher.identity.pid),
           liveLauncher.identity == launcher.identity {
            let pgid = liveLauncher.pgid
            if pgid <= 1 {
                fallback = "pgid \(pgid) no es un grupo seguro"
            } else if pgid != liveLauncher.identity.pid {
                fallback = "el launcher no lidera su grupo (\(pgid)): el grupo es de otro"
            } else if protected.contains(pgid) {
                fallback = "el launcher es un ancestro de CuotaIA"
            } else if pgid == selfPgid {
                fallback = "el grupo \(pgid) es el de CuotaIA"
            } else if liveLauncher.uid != myUID {
                fallback = "el launcher es de otro usuario"
            } else if let leader = table.process(pid: pgid) {
                let parent = table.process(pid: leader.ppid)
                if leader.uid != myUID {
                    fallback = "el líder del grupo \(pgid) es de otro usuario"
                } else if PortModel.isBoundary(leader) {
                    fallback = "el líder del grupo \(pgid) es \(leader.name) (shell, terminal, editor o agente): se cae al subárbol del listener"
                } else if !managed.contains(leader.identity), !(parent.map(PortModel.isInteractiveShell) ?? false) {
                    fallback = "el líder del grupo \(pgid) ni lo lanzó la app ni es hijo de una shell interactiva con TTY: se cae al subárbol del listener"
                } else {
                    let members = table.groupMembers(pgid: pgid)
                    if members.contains(where: { protected.contains($0.identity.pid) }) {
                        fallback = "el grupo \(pgid) contiene a CuotaIA o a uno de sus ancestros"
                    } else {
                        var all = members
                        for owner in owners where !all.contains(where: { $0.identity == owner.identity }) {
                            all.append(owner)
                        }
                        return KillPlan(
                            mode: .group, port: row.primaryPort, hosts: hosts, pgid: pgid, leader: leader.identity,
                            members: all.sorted { $0.identity.pid < $1.identity.pid },
                            reason: "grupo \(pgid), líder \(leader.name) \(managed.contains(leader.identity) ? "lanzado por la app" : "hijo de una shell interactiva")"
                        )
                    }
                }
            } else {
                fallback = "el líder del grupo \(pgid) ya no existe"
            }
        }

        var all = owners
        for owner in owners {
            for child in table.descendants(of: owner.identity.pid)
            where !protected.contains(child.identity.pid) && !all.contains(where: { $0.identity == child.identity }) {
                all.append(child)
            }
        }
        return KillPlan(
            mode: .subtree, port: row.primaryPort, hosts: hosts, pgid: nil, leader: nil,
            members: all.sorted { $0.identity.pid < $1.identity.pid },
            reason: "subárbol del listener: " + fallback
        )
    }

    /// Manda una señal reverificando la hora de inicio justo antes de cada envío.
    @discardableResult
    static func signal(_ signal: Int32, plan: KillPlan, table: ProcessTable, dryRun: Bool = false) -> SignalReport {
        var report = SignalReport()
        let name = signalName(signal)
        guard plan.mode != .refused else {
            report.skipped.append("plan rechazado: " + plan.reason)
            return report
        }
        var groupCovered = false
        if plan.mode == .group, let pgid = plan.pgid, let leader = plan.leader {
            if table.identity(pid: leader.pid) == leader {
                if dryRun {
                    report.sent.append("\(name) → killpg(\(pgid)) [líder \(leader.pid) verificado]")
                    groupCovered = true
                } else {
                    let error = table.sendGroup(signal, to: pgid)
                    if error == 0 {
                        report.sent.append("\(name) → killpg(\(pgid))")
                        groupCovered = true
                    } else {
                        report.failed.append("\(name) → killpg(\(pgid)): \(String(cString: strerror(error)))")
                    }
                }
            } else {
                report.skipped.append("\(name) → killpg(\(pgid)): el líder \(leader.pid) ya no es el mismo proceso")
            }
        }
        for member in plan.members {
            if groupCovered, member.pgid == plan.pgid {
                continue
            }
            let pid = member.identity.pid
            guard let current = table.identity(pid: pid) else {
                report.skipped.append("\(name) → pid \(pid) (\(member.name)): ya no existe")
                continue
            }
            guard current == member.identity else {
                report.skipped.append("\(name) → pid \(pid) (\(member.name)): pid reusado, no se señala")
                continue
            }
            if dryRun {
                report.sent.append("\(name) → pid \(pid) (\(member.name)) [identidad verificada]")
                continue
            }
            let error = table.send(signal, to: pid)
            if error == 0 {
                report.sent.append("\(name) → pid \(pid) (\(member.name))")
            } else {
                report.failed.append("\(name) → pid \(pid) (\(member.name)): \(String(cString: strerror(error)))")
            }
        }
        return report
    }

    /// Espera a que el puerto deje de aceptar conexiones; true si se cerró dentro del plazo.
    static func waitForClose(
        plan: KillPlan,
        table: ProcessTable,
        timeout: TimeInterval = PortKill.termGrace,
        interval: TimeInterval = PortKill.pollInterval,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) -> Bool {
        var waited: TimeInterval = 0
        while true {
            if !table.isPortOpen(plan.port, hosts: plan.hosts) {
                return true
            }
            if waited >= timeout {
                return false
            }
            sleep(interval)
            waited += interval
        }
    }

    /// Las líneas de `--dry-run`: modo, miembros y a quién llegaría cada señal.
    static func describe(_ plan: KillPlan, table: ProcessTable) -> [String] {
        var lines = ["modo: \(plan.mode.rawValue) · \(plan.reason)"]
        for member in plan.members {
            lines.append("  pid \(member.identity.pid) pgid \(member.pgid) inicio \(member.identity.startMicros) \(member.name)")
        }
        let term = signal(SIGTERM, plan: plan, table: table, dryRun: true)
        lines.append(contentsOf: (term.sent + term.skipped + term.failed).map { "  " + $0 })
        if plan.mode != .refused {
            lines.append("  si a los \(Int(termGrace)) s el puerto \(plan.port) sigue abierto: ofrecería Forzar (SIGKILL) a los mismos miembros")
        }
        return lines
    }
}

/// Cuándo hace falta confirmar antes de matar: todo menos un Dev propio, local y sin KeepAlive.
enum PortKillPolicy {
    static func confirmation(for row: PortRow, myUID: UInt32, keepAlivePaths: Set<String>) -> [String] {
        var reasons: [String] = []
        let uid = row.process?.uid ?? myUID
        if row.category == .system {
            reasons.append("es un proceso del sistema")
        }
        if uid == 0 {
            reasons.append("corre como root")
        } else if uid != myUID {
            reasons.append("es de otro usuario (uid \(uid))")
        }
        if let path = row.process?.path, keepAlivePaths.contains(path) {
            reasons.append("launchd lo relanza (KeepAlive)")
        }
        if row.category == .service {
            reasons.append("es un servicio")
        }
        if row.category == .app {
            reasons.append("es una app")
        }
        if row.exposure == .lan {
            reasons.append("está expuesto en la LAN")
        }
        return reasons
    }
}

/// Ejecutables de LaunchAgents y LaunchDaemons con KeepAlive: matarlos solo los relanza launchd.
enum LaunchdKeepAlive {
    static func load(home: String) -> Set<String> {
        var paths = Set<String>()
        for directory in [home + "/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            for name in names where name.hasSuffix(".plist") {
                guard let plist = NSDictionary(contentsOfFile: directory + "/" + name) else {
                    continue
                }
                let keepAlive: Bool
                switch plist["KeepAlive"] {
                case let flag as Bool:
                    keepAlive = flag
                case let dictionary as [String: Any]:
                    keepAlive = !dictionary.isEmpty
                default:
                    keepAlive = false
                }
                guard keepAlive else {
                    continue
                }
                if let program = plist["Program"] as? String {
                    paths.insert(program)
                } else if let first = (plist["ProgramArguments"] as? [String])?.first {
                    paths.insert(first)
                }
            }
        }
        return paths
    }
}

/// `brew services` con ruta absoluta: el PATH de un LaunchAgent no encuentra brew.
enum PortBrew {
    static func executable(exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: exists)
    }

    static func arguments(_ verb: String, formula: String) -> [String] {
        ["services", verb, formula]
    }
}
