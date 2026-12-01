import AppKit

/// Ítem propio de Kiro en la barra de menús: lee la cuota, guarda el historial y abre su panel.
/// Es independiente de `StatusBarController` (Claude y Codex): cada herramienta tiene su ítem.
final class KiroStatusController: NSObject {
    private let baseInterval: TimeInterval = 300
    private let maximumBackoff: TimeInterval = 1800
    private let panelRefreshAge: TimeInterval = 120

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let provider: QuotaProvider
    private let panel = KiroPanel()
    private let history = CreditHistory()
    private let store = KiroSessionStore.shared
    private let cache = SnapshotCache.standard
    private var snapshot: Snapshot?
    private var catalog = KiroCatalog.load()
    private var failures = 0
    private var retryAt: Date?
    private var isFetching = false
    private var timer: Timer?
    private var clockTimer: Timer?

    init(provider: QuotaProvider) {
        self.provider = provider
        super.init()
        item.button?.target = self
        item.button?.action = #selector(clicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panel.onRefresh = { [weak self] in self?.requestRefresh(force: true) }

        // Primero lo último que se supo, desde disco: la barra nunca arranca en "--%".
        snapshot = cache.load(id: provider.id)
        store.onChange = { [weak self] in self?.update() }
        KiroCatalog.refresh { [weak self] models in
            self?.catalog = models
            self?.update()
        }
        update()

        scheduledRefresh()
        let timer = Timer(timeInterval: baseInterval, target: self, selector: #selector(scheduledRefresh), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Redibuja el panel abierto cada 30 s para que "hace N min" y la cuenta atrás no se queden quietos.
        let clock = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            // Pasó el reset de 00:00 UTC: se pide la lectura del ciclo nuevo sin esperar los 5 min.
            if let credits = self.snapshot?.credits, CreditMath.isClosed(credits, now: Date()),
               Date().timeIntervalSince(self.snapshot?.fetchedAt ?? .distantPast) > 60 {
                self.requestRefresh(force: false)
            }
            guard self.panel.isOpen else { return }
            self.panel.tick()
        }
        RunLoop.main.add(clock, forMode: .common)
        clockTimer = clock
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.store.requestScan() }
    }

    @objc private func scheduledRefresh() {
        requestRefresh(force: false)
        store.requestScan(minAge: 240)
    }

    private func requestRefresh(force: Bool) {
        if isFetching || (!force && retryAt.map { $0 > Date() } == true) { return }
        isFetching = true
        provider.fetch { [weak self] result in
            DispatchQueue.main.async { self?.received(result) }
        }
    }

    private func received(_ result: Result<Snapshot, Error>) {
        isFetching = false
        switch result {
        case .success(let fresh):
            snapshot = fresh
            failures = 0
            retryAt = nil
            let id = provider.id
            let cache = self.cache
            DispatchQueue.global(qos: .utility).async { cache.save(fresh, id: id) }
            if let credits = fresh.credits {
                history.append(used: credits.used, reset: credits.resetsAt)
            }
        case .failure(let error):
            let quotaError = error as? QuotaError ?? QuotaError(error.localizedDescription)
            failures += 1
            let delay: TimeInterval
            if case .needsLogin = provider.availability {
                // Un token vencido lo renueva `kiro-cli` cuando se usa, en cualquier momento: se
                // vuelve a mirar cada ciclo en vez de espaciar los intentos.
                delay = baseInterval
            } else {
                delay = quotaError.retryAfter.map { $0 + 5 } ?? min(baseInterval * pow(2, Double(failures)), maximumBackoff)
            }
            retryAt = Date().addingTimeInterval(delay)
            var current = snapshot ?? Snapshot()
            current.error = quotaError
            current.retryAt = retryAt
            snapshot = current
        }
        update()
    }

    private func update() {
        if case .notInstalled = provider.availability {
            item.isVisible = false
        } else {
            item.isVisible = true
        }
        item.button?.attributedTitle = statusText()
        let stored = store.snapshot
        panel.update(
            KiroPanel.Model(
                snapshot: snapshot,
                availability: provider.availability,
                samples: history.samples,
                records: stored.records,
                scannedAt: stored.scannedAt,
                catalog: catalog,
                now: Date(),
                cycle: baseInterval,
                nextRead: timer?.fireDate
            )
        )
    }

    /// Icono y porcentaje del mes, con el color de severidad de las demás herramientas.
    private func statusText() -> NSAttributedString {
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ]
        let result = NSMutableAttributedString()
        if let image = ProviderIcon.image(for: provider.id, pointSize: 11) {
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: -1, width: 12, height: 12)
            result.append(NSAttributedString(attachment: attachment))
        } else {
            result.append(NSAttributedString(string: provider.badge, attributes: base))
        }
        result.append(NSAttributedString(string: " ", attributes: base))
        guard let credits = snapshot?.credits, !CreditMath.isClosed(credits, now: Date()) else {
            result.append(NSAttributedString(string: "--%", attributes: base))
            return result
        }
        let percent = credits.percent
        var attributes = base
        if snapshot?.error != nil {
            attributes[.foregroundColor] = NSColor.tertiaryLabelColor
        } else {
            switch Severity(percent: percent) {
            case .normal: break
            case .warning: attributes[.foregroundColor] = NSColor.systemOrange
            case .critical: attributes[.foregroundColor] = NSColor.systemRed
            }
        }
        result.append(NSAttributedString(string: CreditMath.percentText(percent), attributes: attributes))
        return result
    }

    /// Abre el panel sin pasar por el clic, para inspeccionarlo desde la línea de comandos.
    func openPanel() {
        guard let button = item.button else { return }
        store.requestScan()
        panel.show(relativeTo: button, item: item)
    }

    @objc private func clicked(_ sender: Any?) {
        guard let button = item.button, let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            panel.menu().popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: button)
            return
        }
        if panel.isOpen || panel.closedByCurrentClick {
            panel.dismiss()
            return
        }
        if let fetchedAt = snapshot?.fetchedAt, Date().timeIntervalSince(fetchedAt) > panelRefreshAge {
            requestRefresh(force: false)
        }
        store.requestScan(minAge: 60)
        panel.show(relativeTo: button, item: item)
    }
}
