import Foundation

/// Qué se oculta de un comando antes de guardarlo, escribirlo en un log o copiarlo: el valor de los flags
/// y variables `NOMBRE=valor` de token, secret, key, password, auth o cookie, las credenciales de una URL y
/// los `Bearer`. El nombre se conserva; el valor pasa a `***`.
enum PortRedaction {
    static let marker = "***"

    private static let sensitive = "(?:token|secret|key|pass|auth|cookie)"
    private static let value = "('[^']*'|\"[^\"]*\"|[^\\s'\"]+)"
    private static let rules: [(NSRegularExpression, String)] = {
        let patterns: [(String, String)] = [
            // `--api-key=x`, `--token x`, `-secret x`: el valor no empieza con guion (no se come otro flag).
            ("(?<![\\w-])(--?[\\w-]*" + sensitive + "[\\w-]*)(=|\\s+)(?!-)" + value, "$1$2***"),
            // `DB_PASSWORD=x`, `Token=x`.
            ("(?<![\\w-])([A-Za-z_][A-Za-z0-9_]*" + sensitive + "[A-Za-z0-9_]*)=" + value, "$1=***"),
            // `https://usuario:clave@host`.
            ("(://[^/\\s:@']+:)[^@\\s/']+(@)", "$1***$2"),
            ("(bearer\\s+)[^\\s'\"]+", "$1***")
        ]
        return patterns.map { (try! NSRegularExpression(pattern: $0.0, options: [.caseInsensitive]), $0.1) }
    }()

    static func redact(_ command: String) -> String {
        var result = command
        for (expression, template) in rules {
            result = expression.stringByReplacingMatches(
                in: result, options: [], range: NSRange(result.startIndex..., in: result), withTemplate: template
            )
        }
        return result
    }

    /// El comando ya perdió un secreto: relanzarlo tal cual fallaría.
    static func hasMarker(_ command: String) -> Bool {
        command.contains(marker)
    }
}
