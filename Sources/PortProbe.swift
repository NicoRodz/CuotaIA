import Darwin
import Foundation

/// Lo que se pudo saber de un puerto al hablarle.
struct ProbeResult: Codable, Equatable {
    enum Kind: String, Codable {
        /// Respondió HTTP.
        case http
        /// Respondió como TLS (alert `0x15 0x03` o handshake `0x16 0x03`): la URL pasa a https.
        case tls
        /// Habló primero: SSH, MySQL, SMTP…
        case banner
        /// Respondió algo que no se reconoce.
        case unknown
        /// Aceptó la conexión pero no dijo nada.
        case silent
        /// No se sondeó a propósito (base de datos por nombre).
        case skipped
        /// No se pudo conectar a loopback.
        case unreachable
    }

    var kind: Kind
    var status: Int?
    var statusText: String?
    var title: String?
    var server: String?
    var poweredBy: String?
    var framework: String?
    var banner: String?
    var note: String?

    var scheme: String {
        kind == .tls ? "https" : "http"
    }

    /// Un puerto que se puede abrir en el navegador.
    var speaksWeb: Bool {
        kind == .http || kind == .tls
    }
}

/// Parser puro de la respuesta cruda; no toca la red.
enum ProbeParser {
    static func parse(_ data: Data) -> ProbeResult {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else {
            return ProbeResult(kind: .silent)
        }
        if bytes.count >= 2, bytes[1] == 0x03, bytes[0] == 0x15 || bytes[0] == 0x16 {
            return ProbeResult(kind: .tls)
        }
        if bytes.starts(with: Array("HTTP/".utf8)) {
            return parseHTTP(bytes)
        }
        if let banner = parseBanner(bytes) {
            return ProbeResult(kind: .banner, banner: banner)
        }
        return ProbeResult(kind: .unknown)
    }

    // MARK: HTTP

    private static func parseHTTP(_ bytes: [UInt8]) -> ProbeResult {
        let separator = Array("\r\n\r\n".utf8)
        let split = indexOf(separator, in: bytes)
        let headBytes = split.map { Array(bytes[..<$0]) } ?? bytes
        let bodyBytes = split.map { Array(bytes[($0 + separator.count)...]) } ?? []
        let head = String(decoding: headBytes, as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst()

        var result = ProbeResult(kind: .http)
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        if parts.count >= 2, let code = Int(parts[1]) {
            result.status = code
            result.statusText = parts.count > 2 ? String(parts[2]) : nil
        }

        var headers: [String: String] = [:]
        var cookies: [String] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else {
                continue
            }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "set-cookie" {
                cookies.append(value)
            } else if headers[name] == nil {
                headers[name] = value
            }
        }
        result.server = headers["server"]
        result.poweredBy = headers["x-powered-by"]

        let body = String(decoding: bodyBytes, as: UTF8.self)
        result.title = title(in: body)
        result.framework = framework(server: result.server, poweredBy: result.poweredBy, cookies: cookies, body: body)
        return result
    }

    /// Firmas del diseño: las del cuerpo son más específicas que las de cabeceras.
    private static func framework(server: String?, poweredBy: String?, cookies: [String], body: String) -> String? {
        if body.contains("/@vite/client") {
            return "Vite"
        }
        if body.contains("/_next/") {
            return "Next.js"
        }
        if body.contains("/assets/frappe/") {
            return "Frappe"
        }
        if cookies.contains(where: { $0.lowercased().hasPrefix("csrftoken=") }) {
            return "Django"
        }
        let serverLower = (server ?? "").lowercased()
        if serverLower.contains("werkzeug") {
            return "Flask"
        }
        if serverLower.contains("uvicorn") {
            return "FastAPI"
        }
        if serverLower.contains("puma") {
            return "Rails"
        }
        if serverLower.contains("tornadoserver") {
            return "Jupyter"
        }
        if serverLower.contains("simplehttp") {
            return "Python http.server"
        }
        if (poweredBy ?? "").lowercased().contains("express") {
            return "Express"
        }
        return nil
    }

    private static func title(in body: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: "<title[^>]*>(.*?)</title>",
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ), let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
        let range = Range(match.range(at: 1), in: body) else {
            return nil
        }
        let collapsed = decodeEntities(String(body[range]))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : PortFormat.truncate(collapsed, to: 120)
    }

    private static func decodeEntities(_ text: String) -> String {
        var result = text
        for (entity, value) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        return result
    }

    // MARK: Banners

    /// SSH, MySQL/MariaDB (paquete de handshake v10) y los saludos de texto de correo/FTP.
    private static func parseBanner(_ bytes: [UInt8]) -> String? {
        let text = String(decoding: bytes.prefix(200), as: UTF8.self)
        if text.hasPrefix("SSH-") {
            return (text.components(separatedBy: "\n").first ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for prefix in ["220 ", "+OK", "* OK"] where text.hasPrefix(prefix) {
            return (text.components(separatedBy: "\n").first ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // MySQL: 3 bytes de largo, 1 de secuencia (0), protocolo 10 y la versión terminada en NUL.
        if bytes.count > 6, bytes[3] == 0, bytes[4] == 0x0a {
            let version = bytes[5...].prefix { $0 != 0 }
            if !version.isEmpty, version.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) {
                return "MySQL: " + String(decoding: version, as: UTF8.self)
            }
        }
        return nil
    }

    private static func indexOf(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else {
            return nil
        }
        for index in 0...(haystack.count - needle.count)
        where haystack[index] == needle[0] && Array(haystack[index..<(index + needle.count)]) == needle {
            return index
        }
        return nil
    }
}

/// Sonda en vivo: socket crudo a loopback, sin URLSession (ATS, proxies y redirecciones).
enum PortProbe {
    static let connectTimeoutMs: Int32 = 300
    static let bannerWaitMs: Int32 = 150
    static let readTimeoutMs = 500
    static let maxBytes = 65_536

    /// Loopback a donde conectar: `::1` solo si todo lo que escucha es IPv6 loopback.
    static func host(for addresses: [String]) -> String {
        !addresses.isEmpty && addresses.allSatisfy({ $0 == "::1" }) ? "::1" : "127.0.0.1"
    }

    static func probe(host: String, port: UInt16) -> ProbeResult {
        guard let fd = connect(host: host, port: port) else {
            return ProbeResult(kind: .unreachable)
        }

        // Algunos servidores hablan primero (SSH, MySQL): se les da un instante antes del GET.
        var data = read(fd, waitMs: bannerWaitMs, until: bannerWaitMs, limit: maxBytes)
        if data.isEmpty {
            let request = "GET / HTTP/1.0\r\nHost: localhost:\(port)\r\nUser-Agent: CuotaIA-probe\r\n" +
                "Accept: */*\r\nConnection: close\r\n\r\n"
            _ = request.withCString { send(fd, $0, strlen($0), 0) }
            data = read(fd, waitMs: Int32(readTimeoutMs), until: Int32(readTimeoutMs), limit: maxBytes)
        }
        // Se cierra antes del ClientHello: un servidor TLS serial (openssl s_server) sigue
        // esperando bytes de esta conexión y no atendería la siguiente.
        close(fd)
        if data.isEmpty, probeTLS(host: host, port: port) {
            return ProbeResult(kind: .tls)
        }
        return ProbeParser.parse(data)
    }

    /// Un servidor TLS no contesta un GET en claro (ni siquiera con alert): se confirma con un
    /// ClientHello mínimo, cuya respuesta empieza con `0x16 0x03` (ServerHello) o `0x15 0x03` (alert).
    private static func probeTLS(host: String, port: UInt16) -> Bool {
        guard let fd = connect(host: host, port: port) else {
            return false
        }
        defer { close(fd) }
        _ = clientHello.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        let reply = read(fd, waitMs: Int32(readTimeoutMs), until: Int32(readTimeoutMs), limit: 16)
        return ProbeParser.parse(reply).kind == .tls
    }

    /// ClientHello TLS 1.3 sin key_share: basta para que el servidor responda con handshake o alert.
    private static let clientHello: [UInt8] = {
        var hello: [UInt8] = [0x03, 0x03] + [UInt8](repeating: 0x42, count: 32) + [0x00]
        hello += [0x00, 0x04, 0x13, 0x01, 0xc0, 0x2f, 0x01, 0x00]
        let extensions: [UInt8] = [
            0x00, 0x2b, 0x00, 0x03, 0x02, 0x03, 0x04,
            0x00, 0x0a, 0x00, 0x04, 0x00, 0x02, 0x00, 0x1d,
            0x00, 0x0d, 0x00, 0x04, 0x00, 0x02, 0x04, 0x03
        ]
        hello += [UInt8(extensions.count >> 8), UInt8(extensions.count & 0xff)] + extensions
        let handshake: [UInt8] = [0x01, 0x00, UInt8(hello.count >> 8), UInt8(hello.count & 0xff)] + hello
        return [0x16, 0x03, 0x01, UInt8(handshake.count >> 8), UInt8(handshake.count & 0xff)] + handshake
    }()

    private static func connect(host: String, port: UInt16) -> Int32? {
        let isV6 = host.contains(":")
        let fd = socket(isV6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return nil
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        var result: Int32
        if isV6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            inet_pton(AF_INET6, host, &address.sin6_addr)
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            inet_pton(AF_INET, host, &address.sin_addr)
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        if result != 0 {
            guard errno == EINPROGRESS else {
                close(fd)
                return nil
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard poll(&descriptor, 1, connectTimeoutMs) > 0,
                  getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0,
                  error == 0 else {
                close(fd)
                return nil
            }
        }
        return fd
    }

    /// Lee hasta `limit` bytes, EOF o `until` ms desde el inicio; `waitMs` es la espera por cada poll.
    private static func read(_ fd: Int32, waitMs: Int32, until: Int32, limit: Int) -> Data {
        var data = Data()
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(until) * 1_000_000
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count < limit {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                break
            }
            let remaining = Int32((deadline - now) / 1_000_000)
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, min(waitMs, max(remaining, 1))) > 0 else {
                if data.isEmpty {
                    break
                }
                continue
            }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count <= 0 {
                break
            }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Cache por identidad + puerto con vencimiento, para no repetir el GET en cada escaneo.
final class ProbeCache {
    private struct Key: Hashable {
        var identity: ProcIdentity
        var port: UInt16
    }

    private let lifetime: TimeInterval
    private let lock = NSLock()
    private var entries: [Key: (result: ProbeResult, at: Date)] = [:]

    init(lifetime: TimeInterval = 120) {
        self.lifetime = lifetime
    }

    func result(identity: ProcIdentity, port: UInt16) -> ProbeResult? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[Key(identity: identity, port: port)],
              Date().timeIntervalSince(entry.at) < lifetime else {
            return nil
        }
        return entry.result
    }

    func store(_ result: ProbeResult, identity: ProcIdentity, port: UInt16) {
        lock.lock()
        entries[Key(identity: identity, port: port)] = (result, Date())
        lock.unlock()
    }
}

extension PortProbe {
    /// Filas que vale la pena sondear: Dev y Servicios. Apps y Sistema hablan protocolos propios.
    static func shouldProbe(_ row: PortRow) -> Bool {
        row.category == .dev || row.category == .service
    }

    /// Resultado para una fila: `skipped` si es una DB, o la sonda real a loopback.
    static func probe(row: PortRow) -> ProbeResult {
        if PortMenuBuilder.isDatabase(row) {
            return skippedDatabase
        }
        return probe(host: host(for: row.addresses), port: row.primaryPort)
    }

    /// Redis trata un request HTTP como ataque: a las bases de datos por nombre no se les habla.
    static let skippedDatabase = ProbeResult(kind: .skipped, note: "base de datos por nombre: no se sondea")

    /// Lo ya sondeado y vigente, sin tocar la red: sirve para pintar el menú de inmediato.
    static func cached(_ rows: [PortRow], cache: ProbeCache) -> [String: ProbeResult] {
        var results: [String: ProbeResult] = [:]
        for row in rows {
            if PortMenuBuilder.isDatabase(row) && shouldProbe(row) {
                results[row.id] = skippedDatabase
            } else if let identity = row.identities.first,
                      let hit = cache.result(identity: identity, port: row.primaryPort) {
                results[row.id] = hit
            }
        }
        return results
    }

    /// Sondea las filas indicadas con un máximo de 4 conexiones a la vez.
    static func probeAll(_ rows: [PortRow], cache: ProbeCache) -> [String: ProbeResult] {
        let semaphore = DispatchSemaphore(value: 4)
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [String: ProbeResult] = [:]
        for row in rows {
            guard let identity = row.identities.first else {
                continue
            }
            if let cached = cache.result(identity: identity, port: row.primaryPort) {
                lock.lock()
                results[row.id] = cached
                lock.unlock()
                continue
            }
            guard shouldProbe(row) else {
                continue
            }
            if PortMenuBuilder.isDatabase(row) {
                lock.lock()
                results[row.id] = skippedDatabase
                lock.unlock()
                continue
            }
            semaphore.wait()
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let result = probe(row: row)
                cache.store(result, identity: identity, port: row.primaryPort)
                lock.lock()
                results[row.id] = result
                lock.unlock()
                semaphore.signal()
                group.leave()
            }
        }
        group.wait()
        return results
    }
}
