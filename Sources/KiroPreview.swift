import AppKit

/// Vista previa del panel de Kiro con el código real y datos sintéticos fijos: el historial sale de
/// lecturas inventadas y el detalle de sesiones inventadas, pasados por las mismas funciones que
/// usa la app. Solo el total del servidor (12,19 de 10.000) y el reset son cifras reales.
enum KiroPreview {
    static func fixtureModel(now: Date) -> KiroPanel.Model {
        let calendar = KiroRanges.utc
        let today = calendar.startOfDay(for: now)
        let reset = Date(timeIntervalSince1970: 1_796_083_200)
        let resetStamp = reset.timeIntervalSince1970

        // Consumo diario de los 25 días previos (suma 6,11) y de hoy (6,08), repartido en lecturas
        // cada 6 h; cada día aporta su total a la última lectura del día.
        let shape: [Double] = [0, 0.4, 0.9, 0.3, 0, 0, 0.5, 0.8, 0.6, 0.2, 0, 0, 0.3,
                               0.7, 0.5, 0.4, 0, 0, 0.2, 0.6, 0.1, 0, 0, 0.3, 0.31]
        let scale = 6.11 / shape.reduce(0, +)
        var samples: [CreditSample] = []
        var used = 0.0
        for (index, value) in shape.enumerated() {
            guard let day = calendar.date(byAdding: .day, value: -(shape.count - index), to: today) else { continue }
            samples.append(CreditSample(t: day.addingTimeInterval(3_600).timeIntervalSince1970, used: used, reset: resetStamp))
            used += value * scale
            samples.append(CreditSample(t: day.addingTimeInterval(20 * 3_600).timeIntervalSince1970, used: used, reset: resetStamp))
        }
        // Hoy: lecturas cada 10 min en las últimas 3 h, con el salto real de la sesión de este análisis.
        let morning = used
        for step in stride(from: 24, through: 0, by: -1) {
            let t = now.addingTimeInterval(-Double(step) * 450)
            let progress = Double(24 - step) / 24
            samples.append(CreditSample(t: t.timeIntervalSince1970, used: morning + 6.08 * progress * progress, reset: resetStamp))
        }

        // Sesiones: turnos sintéticos repartidos por carpeta y modelo.
        func turns(_ credits: [(daysAgo: Double, c: Double, m: String)]) -> [KiroTurn] {
            credits.map { KiroTurn(t: now.addingTimeInterval(-$0.daysAgo * 86_400).timeIntervalSince1970, c: $0.c, m: $0.m) }
        }
        let records = [
            KiroSessionRecord(id: "sess_a", group: DetailGroup.zebrands.rawValue, turns: turns([
                (0.4, 0.5, "auto"), (1.2, 0.7, "claude-sonnet-4.5"), (2.5, 0.4, "auto"),
                (9, 0.6, "claude-opus-4.7"), (14, 0.9, "auto"), (20, 0.5, "claude-sonnet-4.5")
            ]), size: 1, mtime: 1),
            KiroSessionRecord(id: "sess_b", group: DetailGroup.kavero.rawValue, turns: turns([
                (0.9, 0.3, "auto"), (3.1, 0.5, "claude-haiku-4.5"), (11, 0.8, "auto"), (18, 0.9, "deepseek-3.2")
            ]), size: 1, mtime: 1),
            KiroSessionRecord(id: "sess_c", group: DetailGroup.home.rawValue, turns: turns([
                (0.05, 0.07, "auto"), (0.04, 0.15, "auto"), (0.03, 1.6, "auto"), (0.02, 1.8, "auto"), (0.01, 1.5, "auto")
            ]), size: 1, mtime: 1)
        ]

        var catalog: [KiroModel] = []
        if let data = try? Data(contentsOf: URL(fileURLWithPath: "/tmp/kiro-models.json")) {
            catalog = KiroCatalog.parse(data)
        }
        if catalog.isEmpty {
            catalog = [("auto", 1.0), ("claude-opus-4.7", 2.2), ("claude-sonnet-4.5", 1.3), ("claude-haiku-4.5", 0.4),
                       ("deepseek-3.2", 0.25), ("qwen3-coder-next", 0.05)].map { KiroModel(id: $0.0, multiplier: $0.1) }
        }

        var snapshot = Snapshot(plan: "power", fetchedAt: now.addingTimeInterval(-120))
        snapshot.credits = CreditUsage(used: 12.19, limit: 10_000, resetsAt: reset, overageEnabled: false)
        return KiroPanel.Model(
            snapshot: snapshot, samples: samples, records: records, scannedAt: now.addingTimeInterval(-90),
            catalog: catalog, now: now, nextRead: now.addingTimeInterval(160)
        )
    }

    static func run(_ path: String) -> Int {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let now = Date()
        let model = fixtureModel(now: now)
        do {
            let variants: [(String?, KiroHistoryRange, KiroDetailRange, Bool, Bool)] = [
                (nil, .cycle, .cycle, true, false),
                ("semana", .week, .week, true, false),
                ("desplegado", .cycle, .cycle, true, true),
                ("cerrado", .cycle, .week, false, false)
            ]
            for (name, history, detail, open, expanded) in variants {
                var url = URL(fileURLWithPath: path)
                if let name = name {
                    url = url.deletingLastPathComponent()
                        .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-" + name)
                        .appendingPathExtension("png")
                }
                for output in try KiroPanel.render(model: model, historyRange: history, detailRange: detail, detailOpen: open, brandsOpen: expanded, moreModelsOpen: expanded, to: url) {
                    print("\(output.url.path) \(Int(output.size.width))x\(Int(output.size.height)) pt")
                }
            }
            let strip = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("barra.png")
            try renderMenuBar(kiroPercent: model.snapshot?.credits?.percent ?? 0, to: strip)
            print(strip.path)
            return 0
        } catch {
            fputs("render error: \(error)\n", stderr)
            return 1
        }
    }

    /// Tira de la barra de menús con los dos ítems: Claude y Codex juntos, y Kiro aparte.
    static func renderMenuBar(kiroPercent: Double, to url: URL) throws {
        let height: CGFloat = 24
        let width: CGFloat = 250
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return }
        rep.size = NSSize(width: width, height: height)
        let appearance = NSAppearance(named: .darkAqua)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        appearance.performAsCurrentDrawingAppearance {
            NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
            let base: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.white
            ]
            func item(_ parts: [(String, String)]) -> NSAttributedString {
                let result = NSMutableAttributedString()
                for (index, part) in parts.enumerated() {
                    if index > 0 { result.append(NSAttributedString(string: "   ", attributes: base)) }
                    if let image = ProviderIcon.image(for: part.0, pointSize: 11) {
                        let copy = image.copy() as! NSImage
                        copy.lockFocus()
                        NSColor.white.set()
                        NSRect(origin: .zero, size: copy.size).fill(using: .sourceAtop)
                        copy.unlockFocus()
                        copy.isTemplate = false
                        let attachment = NSTextAttachment()
                        attachment.image = copy
                        attachment.bounds = NSRect(x: 0, y: -1, width: 12, height: 12)
                        result.append(NSAttributedString(attachment: attachment))
                        result.append(NSAttributedString(string: " ", attributes: base))
                    }
                    result.append(NSAttributedString(string: part.1, attributes: base))
                }
                return result
            }
            item([("claude", "62%"), ("codex", "4%")]).draw(at: NSPoint(x: 10, y: 4))
            // Fondo de ítem presionado, como el de cualquier app de la barra al abrir su panel.
            NSColor(calibratedWhite: 1, alpha: 0.12).setFill()
            NSBezierPath(roundedRect: NSRect(x: 112, y: 3, width: 118, height: 18), xRadius: 5, yRadius: 5).fill()
            item([("kiro", CreditMath.percentText(kiroPercent))]).draw(at: NSPoint(x: 120, y: 4))
        }
        NSGraphicsContext.restoreGraphicsState()
        if let data = rep.representation(using: .png, properties: [:]) { try data.write(to: url) }
    }
}
