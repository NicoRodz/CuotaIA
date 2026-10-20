import Foundation

/// Qué se oculta de un comando antes de guardarlo, escribirlo en un log o copiarlo: el valor de los flags
/// y variables `NOMBRE=valor` de token, secret, key, password, auth o cookie, las credenciales de una URL y
/// los `Bearer`. El nombre se conserva; el valor pasa a `***`.
enum PortRedaction {
    static let marker = "***"

    private static let sensitive = "(?:token|secret|key|pass|auth|cookie)"
    private static let value = "('[^']*'|\"[^\"]*\"|[^\\s'\"]+)"
    /// Nombres que apuntan a un archivo o carpeta con la clave, no a la clave: `--ssl-keyfile`, `--key-path`.
    private static let locationSuffixes = ["file", "path", "dir", "directory"]
    /// Valores que son un certificado o una llave en un archivo: `key.pem`, `server.key`, `cert.crt`.
    private static let keyExtensions = [".pem", ".key", ".crt", ".cer", ".p12", ".pfx"]

    private struct Rule {
        var expression: NSRegularExpression
        /// Grupos: nombre, valor; nil si la regla no los tiene y se aplica la plantilla.
        var name: Int?
        var value: Int?
        var template: String
    }

    private static let rules: [Rule] = {
        func make(_ pattern: String, name: Int? = nil, value: Int? = nil, template: String) -> Rule {
            Rule(expression: try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive]), name: name, value: value, template: template)
        }
        return [
            // `--api-key=x`, `--token x`, `--NotebookApp.token=x`: el valor no empieza con guion (no se come otro flag).
            make("(?<![\\w.-])(--?[\\w.-]*" + sensitive + "[\\w.-]*)(=|\\s+)(?!-)" + value, name: 1, value: 3, template: "$1$2***"),
            // `TOKEN=x`, `DB_PASSWORD=x`.
            make("(?<![\\w.-])([A-Za-z0-9_]*" + sensitive + "[A-Za-z0-9_]*)=" + value, name: 1, value: 2, template: "$1=***"),
            // `https://usuario:clave@host`.
            make("(://[^/\\s:@']+:)[^@\\s/']+(@)", template: "$1***$2"),
            make("(bearer\\s+)[^\\s'\"]+", template: "$1***")
        ]
    }()

    private static func isLocation(name: String, value: String) -> Bool {
        let lowered = name.lowercased()
        if locationSuffixes.contains(where: { lowered.hasSuffix($0) }) {
            return true
        }
        let bare = value.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")).lowercased()
        return keyExtensions.contains { bare.hasSuffix($0) }
    }

    static func redact(_ command: String) -> String {
        var result = command
        for rule in rules {
            var output = ""
            var cursor = result.startIndex
            for match in rule.expression.matches(in: result, options: [], range: NSRange(result.startIndex..., in: result)) {
                guard let range = Range(match.range, in: result) else {
                    continue
                }
                output += result[cursor..<range.lowerBound]
                let original = String(result[range])
                if let nameGroup = rule.name, let valueGroup = rule.value,
                   let nameRange = Range(match.range(at: nameGroup), in: result),
                   let valueRange = Range(match.range(at: valueGroup), in: result),
                   isLocation(name: String(result[nameRange]), value: String(result[valueRange])) {
                    output += original
                } else {
                    output += rule.expression.replacementString(for: match, in: result, offset: 0, template: rule.template)
                }
                cursor = range.upperBound
            }
            output += result[cursor...]
            result = output
        }
        return result
    }

    /// El comando ya perdió un secreto: relanzarlo tal cual fallaría.
    static func hasMarker(_ command: String) -> Bool {
        command.contains(marker)
    }
}
