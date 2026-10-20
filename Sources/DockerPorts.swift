import Darwin
import Foundation

/// Contenedores Docker por su socket Unix; sin CLI porque el PATH del LaunchAgent no lo encuentra.
enum DockerPorts {
    static var socketCandidates: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.docker/run/docker.sock", "/var/run/docker.sock", home + "/.orbstack/run/docker.sock"]
    }

    // MARK: Parser puro

    /// `GET /containers/json` a lista de contenedores con sus puertos TCP publicados en el host.
    static func parseContainers(_ json: Data) -> [DockerContainer]? {
        guard let items = (try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] else {
            return nil
        }
        return items.compactMap { item -> DockerContainer? in
            guard let id = item["Id"] as? String else {
                return nil
            }
            let names = (item["Names"] as? [String]) ?? []
            let labels = (item["Labels"] as? [String: String]) ?? [:]
            let published = ((item["Ports"] as? [[String: Any]]) ?? []).compactMap { port -> UInt16? in
                guard (port["Type"] as? String) == "tcp", let publicPort = port["PublicPort"] as? Int,
                      publicPort > 0, publicPort <= Int(UInt16.max) else {
                    return nil
                }
                return UInt16(publicPort)
            }
            return DockerContainer(
                id: String(id.prefix(12)),
                name: names.first.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 } ?? String(id.prefix(12)),
                image: (item["Image"] as? String) ?? "?",
                ports: Array(Set(published)).sorted(),
                composeProject: labels["com.docker.compose.project"],
                composeService: labels["com.docker.compose.service"],
                composeWorkingDir: labels["com.docker.compose.project.working_dir"]
            )
        }
    }

    /// Cuerpo de una respuesta HTTP cruda, con o sin `Transfer-Encoding: chunked`.
    static func httpBody(_ raw: Data) -> Data? {
        let bytes = [UInt8](raw)
        let separator = Array("\r\n\r\n".utf8)
        guard bytes.count >= separator.count else {
            return nil
        }
        var split: Int?
        for index in 0...(bytes.count - separator.count) where Array(bytes[index..<(index + separator.count)]) == separator {
            split = index
            break
        }
        guard let split = split else {
            return nil
        }
        let head = String(decoding: bytes[..<split], as: UTF8.self)
        let status = head.split(separator: " ", maxSplits: 2).dropFirst().first.flatMap { Int($0) }
        guard status == 200 else {
            return nil
        }
        let body = Array(bytes[(split + separator.count)...])
        guard head.lowercased().contains("transfer-encoding: chunked") else {
            return Data(body)
        }
        var output: [UInt8] = []
        var index = 0
        while index < body.count {
            var lineEnd = index
            while lineEnd + 1 < body.count, !(body[lineEnd] == 13 && body[lineEnd + 1] == 10) {
                lineEnd += 1
            }
            guard lineEnd + 1 < body.count,
                  let size = Int(String(decoding: body[index..<lineEnd], as: UTF8.self)
                      .split(separator: ";").first.map(String.init) ?? "", radix: 16) else {
                return nil
            }
            if size == 0 {
                break
            }
            let start = lineEnd + 2
            guard start + size <= body.count else {
                return nil
            }
            output.append(contentsOf: body[start..<(start + size)])
            index = start + size + 2
        }
        return Data(output)
    }

    // MARK: Socket

    /// Primer socket que existe; `override` es solo para la verificación con un servidor falso.
    static func socketPath(override: String? = nil) -> String? {
        if let override = override {
            return override
        }
        return socketCandidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// Pide `/containers/json` por el socket Unix; nil si Docker no está o no contesta.
    static func fetch(socket path: String, timeoutMs: Int32 = 1500) -> [DockerContainer]? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return nil
        }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else {
            return nil
        }
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { _ = strlcpy($0, path, capacity) }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            return nil
        }

        let request = "GET /containers/json HTTP/1.0\r\nHost: docker\r\nAccept: application/json\r\n\r\n"
        guard request.withCString({ send(fd, $0, strlen($0), 0) }) > 0 else {
            return nil
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline, data.count < 8_000_000 {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 200) > 0 else {
                continue
            }
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 {
                break
            }
            data.append(buffer, count: count)
        }
        return httpBody(data).flatMap(parseContainers)
    }
}

/// Escaneo en vivo completo: libproc más Docker si algún dueño es su backend, con cache de 10 s.
enum LivePorts {
    private static let lock = NSLock()
    private static var cached: (containers: [DockerContainer], at: Date)?

    /// Contenedores solo si hay un listener de Docker; el socket no se toca si Docker no escucha nada.
    static func containers(for snapshot: PortSnapshot, socket override: String? = nil) -> [DockerContainer] {
        guard snapshot.processes.contains(where: { PortModel.isDockerOwner($0) }) else {
            return []
        }
        lock.lock()
        defer { lock.unlock() }
        if override == nil, let hit = cached, Date().timeIntervalSince(hit.at) < 10 {
            return hit.containers
        }
        guard let path = DockerPorts.socketPath(override: override),
              let fresh = DockerPorts.fetch(socket: path) else {
            return []
        }
        if override == nil {
            cached = (fresh, Date())
        }
        return fresh
    }

    static func rows(env: PortEnvironment) throws -> [PortRow] {
        let snapshot = try LivePortSource().snapshot()
        return PortModel.rows(snapshot: snapshot, containers: containers(for: snapshot), env: env)
    }
}
