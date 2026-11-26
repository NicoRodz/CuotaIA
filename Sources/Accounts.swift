import Foundation

/// Cuentas que muestra la app, leídas de `~/Library/Application Support/CuotaIA/cuentas.json`.
///
/// Apagar una cuenta es poner `"activa": false`: sigue declarada y volver a mostrarla no exige
/// recompilar. Sin archivo, se usan las cuentas de `defaults`, todas activas, y cada proveedor
/// se oculta solo si su herramienta no está en el Mac.
///
/// ```json
/// { "cuentas": [
///   { "id": "claude", "tipo": "claude", "nombre": "Zeb", "insignia": "Z", "activa": true },
///   { "id": "claude-kavero", "tipo": "claude", "nombre": "Kavero", "insignia": "K",
///     "configDir": "~/.claude-kavero", "activa": false },
///   { "id": "codex", "tipo": "codex", "nombre": "Codex", "insignia": "X", "activa": false },
///   { "id": "kiro", "tipo": "kiro", "nombre": "Kiro", "insignia": "K", "activa": true }
/// ] }
/// ```
///
/// `configDir` es el valor que tendría `CLAUDE_CONFIG_DIR` para esa cuenta; omitido, es la
/// cuenta por defecto (`~/.claude`). El `id` da nombre al historial local: cambiarlo empieza un
/// historial nuevo.
enum Accounts {
    struct Account: Codable {
        let id: String
        let tipo: String
        let nombre: String
        let insignia: String
        var configDir: String?
        var activa: Bool?
    }

    private struct File: Codable {
        let cuentas: [Account]
    }

    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CuotaIA/cuentas.json")

    /// Zeb vive en el config dir por defecto (`~/.claude`) y Kavero en `~/.claude-kavero`.
    static let defaults: [Account] = [
        Account(id: "claude", tipo: "claude", nombre: "Zeb", insignia: "Z"),
        Account(id: "claude-kavero", tipo: "claude", nombre: "Kavero", insignia: "K",
                configDir: "~/.claude-kavero"),
        Account(id: "codex", tipo: "codex", nombre: "Codex", insignia: "X"),
        Account(id: "kiro", tipo: "kiro", nombre: "Kiro", insignia: "K")
    ]

    /// Proveedores de las cuentas activas. Un archivo ilegible no deja la barra vacía: avisa por
    /// stderr y cae a `defaults`.
    static func providers() -> [QuotaProvider] {
        accounts().filter { $0.activa ?? true }.compactMap(provider(for:))
    }

    /// Cuentas de Claude y Codex: las que muestra el ítem principal de la barra. Kiro tiene el suyo.
    static func mainProviders() -> [QuotaProvider] {
        providers().filter { !($0 is KiroProvider) }
    }

    /// El proveedor de Kiro, si su cuenta está activa.
    static func kiroProvider() -> QuotaProvider? {
        providers().first { $0 is KiroProvider }
    }

    static func accounts() -> [Account] {
        guard let data = try? Data(contentsOf: file) else { return defaults }
        do {
            var accounts = try JSONDecoder().decode(File.self, from: data).cuentas
            // Kiro se agregó después de que muchos archivos ya existían: si no lo declaran, se
            // muestra igual (la app lo oculta sola si `kiro-cli` no está) y se apaga con
            // `"activa": false`.
            if !accounts.contains(where: { $0.tipo == "kiro" }),
               let kiro = defaults.first(where: { $0.tipo == "kiro" }) {
                accounts.append(kiro)
            }
            return accounts
        } catch {
            fputs("cuentas.json ilegible, uso las cuentas por defecto: \(error)\n", stderr)
            return defaults
        }
    }

    private static func provider(for account: Account) -> QuotaProvider? {
        switch account.tipo {
        case "claude":
            let dir = account.configDir.map {
                URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath)
            }
            return ClaudeProvider(
                id: account.id,
                displayName: account.nombre,
                badge: account.insignia,
                configDir: dir
            )
        case "codex":
            return CodexProvider()
        case "kiro":
            return KiroProvider()
        default:
            fputs("cuentas.json: tipo desconocido \"\(account.tipo)\" en \(account.id)\n", stderr)
            return nil
        }
    }
}
