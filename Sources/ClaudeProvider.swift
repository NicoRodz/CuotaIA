import CryptoKit
import Foundation

/// Obtiene el consumo de Claude Code usando sus credenciales locales.
///
/// Parametrizado por cuenta: cada cuenta de Claude Code vive en su propio config dir
/// (`CLAUDE_CONFIG_DIR`) y guarda sus credenciales en un item de llavero distinto. Verificado en
/// el binario de Claude Code 2.1.259: sin `CLAUDE_CONFIG_DIR` el item se llama
/// `Claude Code-credentials`; con la variable definida, el item lleva el sufijo
/// `-<hash8>`, los primeros 8 hex del sha256 de la ruta absoluta del config dir.
final class ClaudeProvider: QuotaProvider {
    let id: String
    let displayName: String
    let badge: String
    /// `CLAUDE_CONFIG_DIR` de la cuenta (nil = `~/.claude`): de aquí salen también sus transcripts.
    let configDir: URL?
    let symbol: String?
    private let keychainServices: [String]
    private(set) var availability: Availability = .notInstalled

    /// Cuenta por defecto (`~/.claude`), la que usa Claude Code cuando no hay
    /// `CLAUDE_CONFIG_DIR`. Se buscan sus dos nombres posibles de item: ver
    /// `keychainServiceNames`.
    convenience init(id: String, displayName: String, badge: String) {
        self.init(id: id, displayName: displayName, badge: badge, configDir: nil)
    }

    /// Cuenta con un config dir explícito (`configDir` == el valor que tomaría
    /// `CLAUDE_CONFIG_DIR`): el item de llavero lleva el sufijo sha256 de esa ruta.
    /// `configDir == nil` es la cuenta por defecto, sin sufijo.
    init(id: String, displayName: String, badge: String, configDir: URL?, symbol: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.badge = badge
        self.configDir = configDir
        self.symbol = symbol
        self.keychainServices = ClaudeProvider.keychainServiceNames(configDir: configDir)
    }

    /// Nombres de item de llavero donde puede estar la credencial de un config dir, en orden
    /// de preferencia.
    ///
    /// Una misma cuenta deja DOS items distintos según cómo se la haya lanzado: Claude Code
    /// agrega el sufijo `-<hash8>` solo cuando `CLAUDE_CONFIG_DIR` está definido en el entorno,
    /// aunque su valor sea justo el directorio por defecto. Un envoltorio de shell que exporte
    /// la variable siempre (el caso de `claude`/`kavero` en el `.zshrc`) hace que la CLI empiece
    /// a renovar el item con sufijo y abandone el de sin sufijo, que se queda congelado con su
    /// último token y termina venciendo. Mirar uno solo muestra la cuenta como vencida con la
    /// sesión viva.
    ///
    /// El nombre sin sufijo se agrega SOLO para el directorio por defecto, que es el único al
    /// que puede pertenecer: sumarlo a otra cuenta mostraría el consumo de la cuenta por
    /// defecto bajo la etiqueta ajena.
    static func keychainServiceNames(configDir: URL?) -> [String] {
        let base = "Claude Code-credentials"
        let defaultDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude")
            .standardizedFileURL
        let dir = (configDir ?? defaultDir).standardizedFileURL
        let digest = SHA256.hash(data: Data(dir.path.utf8))
        let hex = digest.compactMap { String(format: "%02x", $0) }.joined()
        var names = ["\(base)-\(hex.prefix(8))"]
        if dir.path == defaultDir.path {
            names.append(base)
        }
        return names
    }

    /// Estructura de las credenciales OAuth almacenadas por Claude Code.
    private struct Credentials: Decodable {
        /// Tokens necesarios para consultar la API de uso.
        struct OAuth: Decodable {
            let accessToken: String
            let expiresAt: Double?
            let subscriptionType: String?
        }

        let claudeAiOauth: OAuth
    }

    /// Credenciales encontradas en un item concreto del llavero.
    private struct StoredCredentials {
        let service: String
        let oauth: Credentials.OAuth

        /// Vencimiento en milisegundos epoch. Un item que no lo declara se trata como el más
        /// fresco posible, igual que hacía la comprobación anterior al no poder afirmar que
        /// estuviera vencido.
        var expiresAt: Double { oauth.expiresAt ?? .greatestFiniteMagnitude }

        var isExpired: Bool {
            guard let expiry = oauth.expiresAt else { return false }
            return Date().timeIntervalSince1970 * 1000 >= expiry
        }
    }

    /// Resultado de recorrer los items candidatos de la cuenta.
    private enum CredentialsLookup {
        /// Ningún item en el llavero: la cuenta no existe en este Mac.
        case none
        /// Había item, pero ninguno se pudo decodificar.
        case invalid
        /// Items utilizables, del vencimiento más lejano al más cercano.
        case found([StoredCredentials])
    }

    /// Estructura parcial de la respuesta de uso de Anthropic.
    private struct Response: Decodable {
        /// Una ventana principal de consumo.
        struct Window: Decodable {
            let utilization: Double
            let resets_at: String?
        }

        /// Un límite adicional desglosado por alcance.
        struct Limit: Decodable {
            /// Alcance asociado a un límite semanal.
            struct Scope: Decodable {
                /// Modelo usado para etiquetar el límite.
                struct Model: Decodable {
                    let display_name: String?
                }

                let model: Model?
            }

            let kind: String
            let percent: Double
            let resets_at: String?
            let scope: Scope?
        }

        let five_hour: Window?
        let seven_day: Window?
        let limits: [Limit]?
        /// Verdadero si la respuesta traía la clave `five_hour`, aunque su valor fuera `null`.
        ///
        /// `decodeIfPresent` colapsa "clave ausente" y "clave en null" en el mismo `nil`, y esa
        /// diferencia importa: la ausencia no autoriza a concluir que no hay ventana activa.
        let reportsFiveHour: Bool

        enum CodingKeys: String, CodingKey {
            case five_hour
            case seven_day
            case limits
        }

        /// Decodifica la respuesta conservando si la clave de la ventana corta venía o no.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            five_hour = try container.decodeIfPresent(Window.self, forKey: .five_hour)
            seven_day = try container.decodeIfPresent(Window.self, forKey: .seven_day)
            limits = try container.decodeIfPresent([Limit].self, forKey: .limits)
            reportsFiveHour = container.contains(.five_hour)
        }
    }

    /// Estructura de error común que devuelven las APIs HTTP.
    private struct ErrorResponse: Decodable {
        struct APIError: Decodable {
            let message: String?
        }

        let error: APIError?
    }

    /// Consulta la API de uso y convierte la respuesta en un snapshot común.
    func fetch(completion: @escaping (Result<Snapshot, Error>) -> Void) {
        let oauth: Credentials.OAuth
        switch lookupCredentials() {
        case .none:
            availability = .noAccount("sin cuenta")
            completion(.failure(QuotaError("sin cuenta")))
            return
        case .invalid:
            availability = .needsLogin("Credenciales de Claude inválidas")
            completion(.failure(QuotaError("Credenciales de Claude inválidas")))
            return
        case .found(let candidates):
            // El primero no vencido, no el primero a secas: el item abandonado puede seguir
            // en el llavero años, y solo el que la CLI renueva tiene un token que sirve.
            guard let live = candidates.first(where: { !$0.isExpired }) else {
                availability = .needsLogin("La sesión de Claude venció")
                completion(.failure(QuotaError("La sesión de Claude venció")))
                return
            }
            oauth = live.oauth
        }

        availability = .ready
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.setValue("Bearer " + oauth.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(QuotaError("Claude no devolvió una respuesta HTTP")))
                return
            }
            guard http.statusCode == 200 else {
                if http.statusCode == 401 || http.statusCode == 403 {
                    self.availability = .needsLogin("Inicia sesión en Claude Code")
                    completion(.failure(QuotaError("Inicia sesión en Claude Code", statusCode: http.statusCode)))
                    return
                }
                completion(.failure(self.httpError(http, data: data)))
                return
            }
            guard let data = data else {
                completion(.failure(QuotaError("Claude no devolvió datos")))
                return
            }

            do {
                let value = try JSONDecoder().decode(Response.self, from: data)
                let details = (value.limits ?? []).compactMap { item -> QuotaDetail? in
                    guard item.kind == "weekly_scoped",
                          let name = item.scope?.model?.display_name
                    else {
                        return nil
                    }
                    return QuotaDetail(label: name, percent: item.percent)
                }
                completion(
                    .success(
                        Snapshot(
                            plan: oauth.subscriptionType,
                            short: self.window(value.five_hour),
                            week: self.window(value.seven_day),
                            details: details,
                            fetchedAt: Date(),
                            error: nil,
                            reportsShortWindow: value.reportsFiveHour
                        )
                    )
                )
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    /// Convierte una respuesta HTTP fallida en un error que conserva su contexto útil.
    private func httpError(_ response: HTTPURLResponse, data: Data?) -> QuotaError {
        let body = data.flatMap { try? JSONDecoder().decode(ErrorResponse.self, from: $0) }
        let detail = body?.error?.message
        if response.statusCode == 429 {
            return QuotaError(
                detail ?? "Rate limit",
                statusCode: response.statusCode,
                isRateLimited: true,
                retryAfter: TimeInterval(response.value(forHTTPHeaderField: "Retry-After") ?? "")
            )
        }
        let message = detail.map { "HTTP \(response.statusCode): \($0)" }
            ?? "HTTP \(response.statusCode)"
        return QuotaError(message, statusCode: response.statusCode)
    }

    /// Recorre los items candidatos de esta cuenta y devuelve los utilizables, ordenados del
    /// vencimiento más lejano al más cercano — es decir, el que la CLI está renovando primero.
    private func lookupCredentials() -> CredentialsLookup {
        var sawItem = false
        var found: [StoredCredentials] = []
        for service in keychainServices {
            guard let data = keychainData(service: service) else { continue }
            sawItem = true
            guard let decoded = try? JSONDecoder().decode(Credentials.self, from: data) else {
                continue
            }
            found.append(StoredCredentials(service: service, oauth: decoded.claudeAiOauth))
        }
        if found.isEmpty {
            return sawItem ? .invalid : .none
        }
        return .found(found.sorted { $0.expiresAt > $1.expiresAt })
    }

    /// Lee un item del llavero de los que mantiene Claude Code.
    private func keychainData(service: String) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }

        guard process.terminationStatus == 0 else {
            return nil
        }
        return pipe.fileHandleForReading.readDataToEndOfFile()
    }

    /// Convierte una ventana remota al modelo de interfaz.
    private func window(_ value: Response.Window?) -> QuotaWindow? {
        guard let value = value else {
            return nil
        }
        return QuotaWindow(percent: value.utilization, resetsAt: parseDate(value.resets_at))
    }

    /// Interpreta fechas ISO-8601 con o sin milisegundos.
    private func parseDate(_ string: String?) -> Date? {
        guard let string = string else {
            return nil
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}
