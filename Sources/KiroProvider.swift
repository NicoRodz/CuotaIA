import Foundation

/// Lectura de la respuesta de `GetUsageLimits` de Kiro. Sin red ni disco: recibe los bytes, de
/// modo que `--kiro-selftest` fija las respuestas y el resultado no depende del servidor.
enum KiroUsageParser {
    /// Estructura parcial de la respuesta. Los campos `WithPrecision` traen los decimales; los
    /// enteros son el respaldo si el servidor deja de enviarlos.
    private struct Response: Decodable {
        struct Breakdown: Decodable {
            let resourceType: String?
            let currentUsage: Double?
            let currentUsageWithPrecision: Double?
            let usageLimit: Double?
            let usageLimitWithPrecision: Double?
            let nextDateReset: Double?
        }

        struct Subscription: Decodable {
            let subscriptionTitle: String?
        }

        struct Overage: Decodable {
            let overageStatus: String?
        }

        let nextDateReset: Double?
        let subscriptionInfo: Subscription?
        let overageConfiguration: Overage?
        let usageBreakdownList: [Breakdown]?
    }

    /// Convierte la respuesta en un snapshot con el consumo mensual de créditos.
    static func snapshot(from data: Data, now: Date) throws -> Snapshot {
        let response = try JSONDecoder().decode(Response.self, from: data)
        let list = response.usageBreakdownList ?? []
        guard let item = list.first(where: { $0.resourceType == "CREDIT" }) ?? list.first,
              let used = item.currentUsageWithPrecision ?? item.currentUsage,
              let limit = item.usageLimitWithPrecision ?? item.usageLimit,
              limit > 0
        else {
            throw QuotaError("Kiro no devolvió el consumo de créditos")
        }
        let reset = (item.nextDateReset ?? response.nextDateReset).map(Date.init(timeIntervalSince1970:))
        var snapshot = Snapshot(
            plan: plan(response.subscriptionInfo?.subscriptionTitle),
            fetchedAt: now
        )
        snapshot.credits = CreditUsage(
            used: used,
            limit: limit,
            resetsAt: reset,
            overageEnabled: response.overageConfiguration?.overageStatus == "ENABLED"
        )
        return snapshot
    }

    /// "KIRO POWER" → "power".
    static func plan(_ title: String?) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { return nil }
        let lower = title.lowercased()
        return lower.hasPrefix("kiro ") ? String(lower.dropFirst(5)) : lower
    }
}

/// Credenciales de `kiro-cli` que la app necesita para preguntar la cuota. Solo lectura.
struct KiroAuth {
    let accessToken: String
    let expiresAt: Date?
    let profileArn: String

    /// Región del perfil (`arn:aws:codewhisperer:us-east-1:…`): decide el host del servicio.
    var region: String {
        let parts = profileArn.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count > 3 && !parts[3].isEmpty ? String(parts[3]) : "us-east-1"
    }

    var isExpired: Bool {
        expiresAt.map { $0 <= Date() } ?? false
    }

    enum Lookup {
        /// `kiro-cli` no está instalado o nunca inició sesión en este Mac.
        case missing
        /// Hay base de datos, pero el token o el perfil no se pudieron leer.
        case invalid
        case found(KiroAuth)
    }

    static let database = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/kiro-cli/data.sqlite3")

    /// Lee el token y el perfil con `sqlite3` en modo solo lectura: la app nunca escribe ni
    /// renueva credenciales, y `kiro-cli` puede seguir usando la base al mismo tiempo.
    static func read(database: URL = KiroAuth.database) -> Lookup {
        guard FileManager.default.fileExists(atPath: database.path) else { return .missing }
        guard let tokenText = query("select value from auth_kv where key='kirocli:odic:token'", database: database),
              let token = parseToken(tokenText),
              let profileText = query("select value from state where key='api.codewhisperer.profile'", database: database),
              let arn = parseProfileArn(profileText)
        else { return .invalid }
        return .found(KiroAuth(accessToken: token.accessToken, expiresAt: token.expiresAt, profileArn: arn))
    }

    static func parseToken(_ text: String) -> (accessToken: String, expiresAt: Date?)? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let token = object["access_token"] as? String, !token.isEmpty
        else { return nil }
        return (token, (object["expires_at"] as? String).flatMap(parseDate))
    }

    static func parseProfileArn(_ text: String) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let arn = object["arn"] as? String, !arn.isEmpty
        else { return nil }
        return arn
    }

    /// ISO-8601 con fracción de cualquier largo (`…41.817398Z`): el formateador del sistema solo
    /// acepta milisegundos, así que se recorta la fracción a tres dígitos.
    static func parseDate(_ string: String) -> Date? {
        var text = string
        if let dot = text.firstIndex(of: "."), let zone = text.lastIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }),
           dot < zone {
            let fraction = text[text.index(after: dot)..<zone]
            text.replaceSubrange(text.index(after: dot)..<zone, with: String(fraction.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0))
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func query(_ sql: String, database: URL) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", database.path, sql]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// Obtiene el consumo de créditos de Kiro con las credenciales locales de `kiro-cli`.
final class KiroProvider: QuotaProvider {
    let id = "kiro"
    let displayName = "Kiro"
    let badge = "K"
    private(set) var availability: Availability = .notInstalled

    /// Consulta el servicio y convierte la respuesta en un snapshot común.
    func fetch(completion: @escaping (Result<Snapshot, Error>) -> Void) {
        let auth: KiroAuth
        switch KiroAuth.read() {
        case .missing:
            availability = .notInstalled
            completion(.failure(QuotaError("Kiro no está instalado")))
            return
        case .invalid:
            availability = .needsLogin("Credenciales de Kiro inválidas")
            completion(.failure(QuotaError("Credenciales de Kiro inválidas")))
            return
        case .found(let found):
            auth = found
        }
        // `kiro-cli` renueva el token solo cuando se usa; esta app no lo toca. Un token vencido
        // no es un fallo de red: se avisa y se conserva el último valor.
        guard !auth.isExpired else {
            availability = .needsLogin("La sesión de Kiro venció")
            completion(.failure(QuotaError("La sesión de Kiro venció")))
            return
        }

        availability = .ready
        var components = URLComponents()
        components.scheme = "https"
        components.host = "q.\(auth.region).amazonaws.com"
        components.path = "/getUsageLimits"
        components.queryItems = [
            URLQueryItem(name: "origin", value: "KIRO_CLI"),
            URLQueryItem(name: "profileArn", value: auth.profileArn),
            URLQueryItem(name: "resourceType", value: "AGENTIC_REQUEST"),
            URLQueryItem(name: "isEmailRequired", value: "false")
        ]
        guard let url = components.url else {
            completion(.failure(QuotaError("URL de Kiro inválida")))
            return
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + auth.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(QuotaError("Kiro no devolvió una respuesta HTTP")))
                return
            }
            guard http.statusCode == 200 else {
                if http.statusCode == 401 || http.statusCode == 403 {
                    self.availability = .needsLogin("Inicia sesión en Kiro")
                    completion(.failure(QuotaError("Inicia sesión en Kiro", statusCode: http.statusCode)))
                    return
                }
                if http.statusCode == 429 {
                    completion(.failure(QuotaError(
                        "Rate limit",
                        statusCode: 429,
                        isRateLimited: true,
                        retryAfter: TimeInterval(http.value(forHTTPHeaderField: "Retry-After") ?? "")
                    )))
                    return
                }
                completion(.failure(QuotaError("HTTP \(http.statusCode)", statusCode: http.statusCode)))
                return
            }
            guard let data = data else {
                completion(.failure(QuotaError("Kiro no devolvió datos")))
                return
            }
            do {
                completion(.success(try KiroUsageParser.snapshot(from: data, now: Date())))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }
}
