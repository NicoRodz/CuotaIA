import AppKit

/// Símbolo del sistema con el que se identifica cada herramienta.
///
/// Vive fuera de la barra y del panel porque los dos dibujan el mismo ícono: la barra como
/// adjunto de texto y el panel como vista, y deben coincidir.
enum ProviderIcon {
    /// Nombres candidatos, ordenados por preferencia, para cada proveedor.
    private static func names(for id: String) -> [String] {
        // Toda cuenta de Claude lleva un id con prefijo "claude" (ver `Accounts`).
        if id.hasPrefix("claude") {
            return ["sparkle", "sparkles", "asterisk.circle"]
        }
        switch id {
        case "kiro":
            return ["k.square", "k.circle", "k.square.fill"]
        case "codex":
            return [
                "chevron.left.forwardslash.chevron.right",
                "chevron.left.slash.chevron.right",
                "curlybraces"
            ]
        default:
            return []
        }
    }

    /// Glifo de texto (p. ej. "◆"): imagen dinámica que se dibuja con `labelColor` en cada pintado,
    /// o sea el mismo color que la cifra del porcentaje en claro y oscuro (una plantilla negra
    /// fuera de la barra real se ve negra). Fuerza presentación de texto (U+FE0E) para que no caiga a emoji.
    private static func glyph(_ text: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage {
        let font = NSFont.systemFont(ofSize: pointSize, weight: weight)
        let plain = text.unicodeScalars.contains("\u{FE0E}") ? text : text + "\u{FE0E}"
        let size = NSAttributedString(string: plain, attributes: [.font: font]).size()
        let image = NSImage(size: NSSize(width: ceil(size.width), height: ceil(size.height)), flipped: false) { rect in
            let string = NSAttributedString(string: plain, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
            string.draw(at: NSPoint(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2))
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Resuelve el primer símbolo que exista en esta versión de macOS.
    static func image(
        for id: String,
        symbol: String? = nil,
        pointSize: CGFloat,
        weight: NSFont.Weight = .regular
    ) -> NSImage? {
        if let symbol = symbol, !symbol.isEmpty { return glyph(symbol, pointSize: pointSize, weight: weight) }
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        for name in names(for: id) {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
                continue
            }
            image.isTemplate = true
            return image.withSymbolConfiguration(configuration)
        }
        return nil
    }
}
