import AppKit

/// Punto de entrada de la aplicación de barra de estado.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var status: StatusBarController?
    var kiro: KiroStatusController?
    /// La app siempre se registra para abrir al iniciar sesión; `--demo` no debe tocar eso.
    var registersLogin = true

    /// Crea el controlador al terminar de iniciar la aplicación.
    func applicationDidFinishLaunching(_ notification: Notification) {
        if registersLogin { LoginItem().ensureRegistered() }
        status = StatusBarController(providers: Accounts.mainProviders())
        if let provider = Accounts.kiroProvider() { kiro = KiroStatusController(provider: provider) }
    }

    /// Cierra el heartbeat de anclaje: su techo de 90 s vive en el main queue y muere con la app.
    func applicationWillTerminate(_ notification: Notification) {
        status?.prepareForTermination()
    }
}

/// Formatea fechas de respuesta para la salida diagnóstica.
func format(_ date: Date?) -> String {
    guard let date = date else {
        return "-"
    }
    return ISO8601DateFormatter().string(from: date)
}

/// Consulta cada proveedor una vez sin modificar ningún historial local.
func cliOnce() {
    let providers = Accounts.providers()
    let group = DispatchGroup()

    for provider in providers {
        group.enter()
        provider.fetch { result in
            defer {
                group.leave()
            }

            switch result {
            case .success(let snapshot):
                let short = snapshot.short.map {
                    String(format: "%.0f%% %@", $0.percent, format($0.resetsAt))
                } ?? "-"
                let week = snapshot.week.map {
                    String(format: "%.0f%% %@", $0.percent, format($0.resetsAt))
                } ?? "-"
                if let credits = snapshot.credits {
                    print(
                        "\(provider.displayName): disponibilidad=ready plan=\(snapshot.plan ?? "-") " +
                            String(format: "creditos=%.2f/%.0f (%.3f%%)", credits.used, credits.limit, credits.percent) +
                            " reset=\(format(credits.resetsAt))"
                    )
                    return
                }
                print(
                    "\(provider.displayName): disponibilidad=ready plan=\(snapshot.plan ?? "-") " +
                        "corta=\(short) semanal=\(week)"
                )
            case .failure(let error):
                switch provider.availability {
                case .notInstalled:
                    print("\(provider.displayName): disponibilidad=notInstalled")
                case .needsLogin(let message):
                    print("\(provider.displayName): disponibilidad=needsLogin \(message)")
                case .noAccount(let message):
                    print("\(provider.displayName): disponibilidad=noAccount \(message)")
                case .ready:
                    if let quotaError = error as? QuotaError, quotaError.isRateLimited {
                        let retryAfter = quotaError.retryAfter.map { String(Int($0)) } ?? "-"
                        print(
                            "\(provider.displayName): disponibilidad=ready " +
                                "error=rate_limit retry_after=\(retryAfter)"
                        )
                        return
                    }
                    print(
                        "\(provider.displayName): disponibilidad=ready " +
                            "error=\(error.localizedDescription)"
                    )
                }
            }

            if case .notInstalled = provider.availability {
                return
            }

            let result = UsageHistory(id: provider.id, readOnly: true).result()
            print(
                "detector \(provider.id): muestras=\(result.sampleCount) " +
                    "mediana=\(result.median.map { String($0) } ?? "-") " +
                    "sigma=\(result.sigma.map { String($0) } ?? "-") " +
                    "umbral=\(result.threshold) " +
                    "actual=\(result.currentRate.map { String($0) } ?? "-")"
            )
        }
    }

    _ = group.wait(timeout: .now() + 30)
}

/// Ejecuta el detector sobre un fixture sin persistir su contenido.
func simulate(_ path: String) -> Int {
    let history = UsageHistory(id: "simulate", readOnly: true)

    do {
        try history.load(from: URL(fileURLWithPath: path))
        let result = history.result()
        print(
            "dispara=\(result.shouldTrigger) muestras=\(result.sampleCount) " +
                "mediana=\(result.median.map { String($0) } ?? "-") " +
                "sigma=\(result.sigma.map { String($0) } ?? "-") " +
                "umbral=\(result.threshold) " +
                "actual=\(result.currentRate.map { String($0) } ?? "-")"
        )

        if result.shouldTrigger,
           let rate = result.currentRate,
           let last = history.samples.last {
            let eta = Int((100 - last.w) / rate)
            let multiple = result.multiplier.map {
                String(format: ", %.0f× tu ritmo normal", $0)
            } ?? ""
            print(
                String(
                    format: "CuotaIA va rápido — %.1f%%/min%@. A este ritmo la cuota semanal " +
                        "se acaba en %d min.",
                    rate,
                    multiple,
                    eta
                )
            )
        }
        return 0
    } catch {
        fputs("simulate error: \(error)\n", stderr)
        return 1
    }
}

/// Proveedor inerte usado exclusivamente por el renderizador de verificación.
final class RenderProvider: QuotaProvider {
    let id: String
    let displayName: String
    let badge: String
    let availability: Availability
    let symbol: String?

    init(id: String, displayName: String, badge: String, availability: Availability = .ready, symbol: String? = nil) {
        self.symbol = symbol
        self.id = id
        self.displayName = displayName
        self.badge = badge
        self.availability = availability
    }

    func fetch(completion: @escaping (Result<Snapshot, Error>) -> Void) {
        completion(.failure(QuotaError("Renderizador sin fetch")))
    }
}

/// Escribe una vista determinista del panel para revisar su composición visual.
func render(_ path: String) -> Int {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let now = Date()
    let claude = RenderProvider(id: "claude", displayName: "Zeb", badge: "Z")
    // Muestra el caso "sin cuenta" del requisito 3: una cuenta sin item de llavero no debe
    // ocultarse ni romper el resto del panel, y su fila debe decir eso, no "?" ni "sin datos".
    let kavero = RenderProvider(
        id: "claude-kavero",
        displayName: "Kavero",
        badge: "K",
        availability: .noAccount("sin cuenta")
    )
    let codex = RenderProvider(id: "codex", displayName: "Codex", badge: "X")
    // Reloj fijo y ritmos fijados: la marca de ritmo y las líneas de proyección dependen de `now`.
    let hour: TimeInterval = 3_600
    let snapshots: [String: Snapshot] = [
        "claude": Snapshot(
            plan: "team",
            // 62 % a 2 h 20 min del reset con 33 pp/h: se agota antes del reset ("Se agota en ...").
            short: QuotaWindow(percent: 62, resetsAt: now.addingTimeInterval(2.33 * hour)),
            // 58 % con 64 % de la semana transcurrida: proyecta ~90 % (naranja).
            week: QuotaWindow(percent: 58, resetsAt: now.addingTimeInterval(2.5 * 86_400)),
            details: [QuotaDetail(label: "Fable", percent: 4)],
            fetchedAt: now.addingTimeInterval(-120)
        ),
        "claude-kavero": Snapshot(error: QuotaError("sin cuenta")),
        // Dato de hace 14 min (más de dos ciclos): reloj marcado. Semana a 9 h del reset con 30 %
        // usado: "úsalo o piérdelo". 5 h a 4 %: bajo el mínimo, sin proyección.
        "codex": Snapshot(
            plan: "plus",
            short: QuotaWindow(percent: 4, resetsAt: now.addingTimeInterval(5 * hour)),
            week: QuotaWindow(percent: 30, resetsAt: now.addingTimeInterval(9 * hour)),
            fetchedAt: now.addingTimeInterval(-14 * 60)
        )
    ]
    var context = PanelUI.Context(
        now: now,
        nextRead: now.addingTimeInterval(3 * 60 - 20),
        shortRates: ["claude": 33],
        cycle: 300
    )
    // Historial de 14 d de la cuenta principal, corrido para terminar en `now` (el reloj fijo de
    // los fixtures no coincide con el de esta captura). Codex queda sin historial a propósito.
    let shift = now.timeIntervalSince(UsageFixtures.now)
    let history = (UsageFixtures.scenarios().first { $0.name == "14d-normal" }?.samples ?? []).map {
        UsageSample(t: $0.t + shift, s: $0.s, w: $0.w, r: $0.r.map { $0 + shift }, wr: $0.wr.map { $0 + shift })
    }
    context.pulses["claude"] = UsageMath.pulse(
        samples: history, now: now, fetchedAt: snapshots["claude"]?.fetchedAt
    )
    context.pulseSeries["claude"] = UsageMath.pulseSeries(samples: history, now: now)
    context.pulses["codex"] = UsageMath.pulse(samples: [], now: now, fetchedAt: snapshots["codex"]?.fetchedAt)
    do {
        // Variantes: bloque Detalle de uso colapsado (por defecto), abierto, abierto en 30 d con
        // cifras al tope y en "Hoy", y el caso "indexando". Todas con el "hoy" fijo del fixture.
        let base = URL(fileURLWithPath: path)
        let variants: [(String?, DetailSnapshot, Bool, DetailRange)] = [
            (nil, UsageFixtures.detailSnapshot(), false, .week),
            ("detalle-abierto", UsageFixtures.detailSnapshot(), true, .week),
            ("detalle-ancho", UsageFixtures.detailSnapshot(wide: true), true, .month),
            ("detalle-hoy-vacio", DetailSnapshot(tz: UsageFixtures.detailTZ), true, .today),
            ("detalle-indexando", DetailSnapshot(scanning: true, progress: 0.41, initialScan: true, tz: UsageFixtures.detailTZ), false, .week)
        ]
        for (name, detail, open, range) in variants {
            var url = base
            if let name = name {
                url = base.deletingLastPathComponent()
                    .appendingPathComponent(base.deletingPathExtension().lastPathComponent + "-" + name)
                    .appendingPathExtension(base.pathExtension.isEmpty ? "png" : base.pathExtension)
            }
            let outputs = try PanelUI.render(
                providers: [claude, kavero, codex],
                snapshots: snapshots,
                context: context,
                history: history,
                historyRange: .week,
                detail: detail,
                detailOpen: open,
                detailRange: range,
                detailNow: UsageFixtures.detailNow,
                to: url
            )
            for output in outputs {
                print("\(output.url.path) \(Int(output.size.width))x\(Int(output.size.height)) pt")
            }
        }
        return 0
    } catch {
        fputs("render error: \(error)\n", stderr)
        return 1
    }
}

/// `--render <ruta> --cuenta <id> [--simbolo <glifo>]`: el panel de UNA cuenta de `cuentas.json`
/// con sus datos reales en disco (snapshot en caché, historial, transcripts de su configDir),
/// sin tocar nada: el estado del detalle va a un temporal. `--simbolo` solo prueba el glifo.
func renderAccount(_ path: String, id: String, symbol: String?) -> Int {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let account = Accounts.accounts().first(where: { $0.id == id && $0.tipo == "claude" }) else {
        fputs("render: no hay una cuenta de Claude \"\(id)\" en cuentas.json\n", stderr)
        return 1
    }
    let glyph = symbol ?? account.simbolo
    let provider = RenderProvider(id: account.id, displayName: account.nombre, badge: account.insignia, symbol: glyph)
    let now = Date()
    let snapshot = SnapshotCache.standard.load(id: id) ?? Snapshot(error: QuotaError("sin lectura en caché"))
    let samples = UsageHistory(id: id, readOnly: true).samples
    var context = PanelUI.Context(now: now, nextRead: now.addingTimeInterval(180), cycle: 300)
    if let rate = UsageMath.recentRate(samples: samples, now: now) { context.shortRates[id] = rate }
    context.pulses[id] = UsageMath.pulse(samples: samples, now: now, fetchedAt: snapshot.fetchedAt)
    context.pulseSeries[id] = UsageMath.pulseSeries(samples: samples, now: now)
    let configDir = account.configDir.map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
    let state = FileManager.default.temporaryDirectory.appendingPathComponent("cuotaia-render-\(getpid())-\(id).json")
    try? FileManager.default.removeItem(at: state)
    defer { try? FileManager.default.removeItem(at: state) }
    let store = UsageDetailStore.forAccount(id: id, configDir: configDir, stateURL: state)
    let stats = store.scan(now: now)
    print("detalle \(id): \(store.projectsDir.path) archivos=\(stats.filesTotal) eventos=\(stats.events)")
    do {
        let outputs = try PanelUI.render(
            providers: [provider], snapshots: [id: snapshot], context: context, history: samples,
            historyRange: .week, detail: store.snapshot(), detailOpen: true, detailRange: .week,
            detailNow: now, to: URL(fileURLWithPath: path))
        for output in outputs { print("\(output.url.path) \(Int(output.size.width))x\(Int(output.size.height)) pt") }
        return 0
    } catch {
        fputs("render error: \(error)\n", stderr)
        return 1
    }
}

/// `--render-bar <ruta>`: los ítems de las cuentas activas, con su caché real, uno al lado del otro
/// (orden de `cuentas.json`) y en claro y oscuro, para ver el ícono y el porcentaje de cada una.
func renderBar(_ path: String, symbols: [String: String]) -> Int {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let accounts = Accounts.accounts().filter { ($0.activa ?? true) && $0.tipo != "kiro" }
    let titles: [NSAttributedString] = accounts.map { account in
        let provider = RenderProvider(id: account.id, displayName: account.nombre, badge: account.insignia,
                                      symbol: symbols[account.id] ?? account.simbolo)
        return StatusBarController.title(provider: provider, snapshot: SnapshotCache.standard.load(id: account.id))
    }
    for (suffix, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        let appearance = NSAppearance(named: name)!
        let gap: CGFloat = 14, pad: CGFloat = 10
        let sizes = titles.map { $0.size() }
        let width = sizes.reduce(pad * 2) { $0 + ceil($1.width) + gap } - gap
        let scale: CGFloat = 3
        let rect = NSRect(x: 0, y: 0, width: width, height: 24)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(24 * scale), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0) else { return 1 }
        rep.size = rect.size
        appearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            (name == .aqua ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.16, alpha: 1)).setFill()
            rect.fill()
            var x = pad
            for (title, size) in zip(titles, sizes) {
                title.draw(at: NSPoint(x: x, y: (24 - size.height) / 2))
                x += ceil(size.width) + gap
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        let url = PanelChrome.renderURL(from: URL(fileURLWithPath: path), suffix: suffix)
        guard let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil else { return 1 }
        print("\(url.path) \(Int(width))x24 pt")
    }
    return 0
}

/// Matriz del historial: cada escenario de `UsageFixtures` en claro y oscuro, con reloj fijo.
func renderMatrix(_ directory: String) -> Int {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let claude = RenderProvider(id: "claude", displayName: "Zeb", badge: "Z")
    let folder = URL(fileURLWithPath: directory, isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do {
        for scenario in UsageFixtures.scenarios() {
            let outputs = try PanelUI.render(
                providers: [claude],
                snapshots: ["claude": scenario.snapshot],
                context: UsageFixtures.context(samples: scenario.samples, snapshot: scenario.snapshot),
                history: scenario.samples,
                historyRange: scenario.range,
                to: folder.appendingPathComponent("\(scenario.name).png")
            )
            for output in outputs {
                print("\(output.url.path) \(Int(output.size.width))x\(Int(output.size.height)) pt")
            }
        }
        return 0
    } catch {
        fputs("render-matrix error: \(error)\n", stderr)
        return 1
    }
}

/// Arranca la app y abre el panel de inmediato, para revisar el vidrio real en pantalla.
func demo() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    delegate.registersLogin = false
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        delegate.status?.openPanel()
        for window in NSApp.windows where window.isVisible {
            let content = window.contentView.map { String(describing: type(of: $0)) } ?? "-"
            print("ventana=\(type(of: window)) contenido=\(content) frame=\(window.frame)")
        }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main {
            print("visibleFrame.maxY=\(screen.visibleFrame.maxY)")
        }
        fflush(stdout)
    }
    app.run()
}

/// Solo el ítem de Kiro, con datos reales y su panel abierto: no toca nada de Claude ni de Codex.
func kiroDemo() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let provider = Accounts.kiroProvider() else {
        print("Kiro no está activo en cuentas.json")
        exit(1)
    }
    let controller = KiroStatusController(provider: provider)
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
        controller.openPanel()
        print("panel abierto")
        fflush(stdout)
    }
    withExtendedLifetime(controller) { app.run() }
}

let args = CommandLine.arguments
if args.count > 1 && args[1] == "--kiro-demo" {
    kiroDemo()
} else if args.count > 1 && args[1] == "--demo" {
    demo()
} else if args.count > 1 && args[1] == "--once" {
    cliOnce()
} else if args.count == 3 && args[1] == "--simulate" {
    exit(Int32(simulate(args[2])))
} else if args.count >= 5 && args[1] == "--render" && args[3] == "--cuenta" {
    exit(Int32(renderAccount(args[2], id: args[4], symbol: args.count >= 7 && args[5] == "--simbolo" ? args[6] : nil)))
} else if args.count >= 3 && args[1] == "--render-bar" {
    // Opcional: `--simbolo <id>=<glifo>` para probar un ícono sin editar cuentas.json.
    var symbols: [String: String] = [:]
    if args.count >= 5, args[3] == "--simbolo", let eq = args[4].firstIndex(of: "=") {
        symbols[String(args[4][..<eq])] = String(args[4][args[4].index(after: eq)...])
    }
    exit(Int32(renderBar(args[2], symbols: symbols)))
} else if args.count == 3 && args[1] == "--render" {
    exit(Int32(render(args[2])))
} else if args.count == 3 && args[1] == "--render-kiro" {
    exit(Int32(KiroPreview.run(args[2])))
} else if args.count == 3 && args[1] == "--render-matrix" {
    exit(Int32(renderMatrix(args[2])))
} else if args.count > 1 && args[1] == "--kiro-selftest" {
    exit(KiroSelfTest.run())
} else if args.count > 1 && args[1] == "--usage-selftest" {
    exit(UsageSelfTest.run())
} else if args.count > 1 && args[1] == "--detail-scan-dump" {
    exit(DetailScanCLI.run(Array(args.dropFirst(2))))
} else {
    let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.nicorodz.cuotaia"
    let otherInstances = NSRunningApplication.runningApplications(
        withBundleIdentifier: bundleIdentifier
    ).filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if !otherInstances.isEmpty {
        exit(0)
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
