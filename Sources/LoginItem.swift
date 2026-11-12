import Foundation

/// Mantiene el LaunchAgent que abre CuotaIA al iniciar sesión. Ya no hay interruptor: la app se
/// registra sola al arrancar.
///
/// Se eligió el LaunchAgent y no `SMAppService.mainApp`: el agente ya es el que usa esta
/// instalación (aparece activo en Ajustes > Elementos de inicio), no depende de macOS 13 ni de la
/// firma, y registrar además un login item de SMAppService lanzaría la app dos veces.
final class LoginItem {
    private let label = "com.nicorodz.cuotaia"
    private let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/LaunchAgents/com.nicorodz.cuotaia.plist"
    )

    /// Registra el agente si falta. No lo carga en la sesión actual (lanzaría una segunda
    /// instancia que sale al instante): launchd lo toma en el próximo inicio de sesión. Solo desde
    /// un bundle `.app`; con `--render`, `--once` o un binario suelto no toca nada.
    @discardableResult
    func ensureRegistered(bundleURL: URL = Bundle.main.bundleURL, executable: URL? = Bundle.main.executableURL) -> Bool {
        guard bundleURL.pathExtension == "app", let executable = executable else { return false }
        let existing = try? String(contentsOf: path, encoding: .utf8)
        guard LoginItem.needsWrite(
            existing: existing,
            executable: executable.path,
            executableExists: { FileManager.default.isExecutableFile(atPath: $0) }
        ) else { return false }
        try? FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil
        )
        let plist = LoginItem.plistText(label: label, executable: executable.path)
        return (try? plist.write(to: path, atomically: true, encoding: .utf8)) != nil
    }

    /// Decide si hay que (re)escribir el plist. Falta → sí. Apunta a este ejecutable → no. Apunta a
    /// otro que sigue existiendo → no: otra copia de la app es la registrada y esta (una compilación
    /// de prueba, por ejemplo) no debe quitarle el lugar. Apunta a uno que ya no existe → sí.
    static func needsWrite(existing: String?, executable: String, executableExists: (String) -> Bool) -> Bool {
        guard let existing = existing else { return true }
        guard let registered = programPath(in: existing) else { return true }
        if registered == executable { return false }
        return !executableExists(registered)
    }

    /// Primer argumento de `ProgramArguments` del plist.
    static func programPath(in plist: String) -> String? {
        guard let key = plist.range(of: "<key>ProgramArguments</key>"),
              let open = plist.range(of: "<string>", range: key.upperBound..<plist.endIndex),
              let close = plist.range(of: "</string>", range: open.upperBound..<plist.endIndex)
        else { return nil }
        return String(plist[open.upperBound..<close.lowerBound])
    }

    /// `AbandonProcessGroup`: al reiniciar el agente launchd no mata lo que la app lanzó.
    static func plistText(label: String, executable: String) -> String {
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" +
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" " +
            "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">" +
            "<plist version=\"1.0\"><dict><key>Label</key><string>\(label)</string>" +
            "<key>ProgramArguments</key><array><string>\(executable)</string></array>" +
            "<key>RunAtLoad</key><true/><key>AbandonProcessGroup</key><true/></dict></plist>"
    }
}
