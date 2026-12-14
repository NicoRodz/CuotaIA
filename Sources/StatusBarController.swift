import AppKit

/// Coordina proveedores, historial, notificaciones y barra de estado: un ítem y un panel por cuenta.
final class StatusBarController: NSObject {
    private let baseInterval: TimeInterval = 300
    private let maximumBackoff: TimeInterval = 1800
    private let panelRefreshAge: TimeInterval = 120

    private struct RefreshState {
        var consecutiveFailures = 0
        var retryAt: Date?
        var isFetching = false
    }

    /// Ítem de la barra y panel de una cuenta. El panel solo recibe lo de su cuenta (`AccountSlice`).
    private final class Slot {
        let provider: QuotaProvider
        let item: NSStatusItem
        let panel: PanelUI
        init(provider: QuotaProvider, item: NSStatusItem, panel: PanelUI) {
            self.provider = provider
            self.item = item
            self.panel = panel
        }
        var slice: AccountSlice { AccountSlice(provider: provider) }
    }

    private var slots: [Slot] = []
    private let providers: [QuotaProvider]
    private var snapshots: [String: Snapshot] = [:]
    private var histories: [String: UsageHistory] = [:]
    private var refreshStates: [String: RefreshState] = [:]
    private let notifier = Notifier.shared
    private let ancla = VentanaAncla()
    private var timer: Timer?
    /// Redibuja el panel abierto cada 30 s para que "hace N min" y la cuenta atrás no se queden quietos.
    private var clockTimer: Timer?
    private let cache = SnapshotCache.standard

    /// Configura los proveedores y agenda actualizaciones incluso con el panel abierto.
    init(providers: [QuotaProvider]) {
        self.providers = providers
        super.init()

        // macOS pone cada ítem nuevo a la izquierda de los anteriores: se crean al revés para que
        // la barra quede en el orden de `cuentas.json` (y Kiro, creado después, a su izquierda).
        var created: [Slot] = []
        for provider in providers.reversed() {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let panel = PanelUI(scanner: Accounts.detailScanner(for: provider))
            let slot = Slot(provider: provider, item: item, panel: panel)
            item.button?.target = self
            item.button?.action = #selector(clicked(_:))
            item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
            panel.onRefresh = { [weak self] in
                self?.requestRefresh(force: true, onlyIfStale: false)
            }
            created.append(slot)
        }
        slots = created.reversed()

        // Primero lo último que se supo, desde disco: el panel y la barra nunca arrancan en "--%".
        for provider in providers {
            if case .notInstalled = provider.availability { continue }
            if let cached = cache.load(id: provider.id) { snapshots[provider.id] = cached }
        }
        if !snapshots.isEmpty { update() }

        scheduledRefresh()
        let timer = Timer(
            timeInterval: baseInterval,
            target: self,
            selector: #selector(scheduledRefresh),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        let clock = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let context = self.panelContext()
            for slot in self.slots where slot.panel.isOpen {
                slot.panel.tick(context: slot.slice.context(context))
            }
        }
        RunLoop.main.add(clock, forMode: .common)
        clockTimer = clock
    }

    /// Corta el heartbeat de anclaje antes de que la app se cierre y lo deje huérfano.
    func prepareForTermination() {
        ancla.stop()
    }

    /// Solicita snapshots, respetando el backoff independiente de cada proveedor.
    @objc private func scheduledRefresh() {
        requestRefresh(force: false, onlyIfStale: false)
    }

    private func requestRefresh(force: Bool, onlyIfStale: Bool, only id: String? = nil) {
        for provider in providers where id == nil || provider.id == id {
            var state = refreshStates[provider.id] ?? RefreshState()
            if state.isFetching || state.retryAt.map({ $0 > Date() }) == true {
                continue
            }
            if !force,
               onlyIfStale,
               let fetchedAt = snapshots[provider.id]?.fetchedAt,
               Date().timeIntervalSince(fetchedAt) <= panelRefreshAge {
                continue
            }
            state.isFetching = true
            refreshStates[provider.id] = state
            provider.fetch { [weak self] result in
                DispatchQueue.main.async {
                    self?.received(provider, result)
                }
            }
        }
    }

    /// Guarda el resultado, registra muestras exitosas y atenúa snapshots con fallos.
    private func received(_ provider: QuotaProvider, _ result: Result<Snapshot, Error>) {
        switch result {
        case .success(let snapshot):
            var fresh = snapshot
            fresh.error = nil
            fresh.retryAt = nil
            snapshots[provider.id] = fresh
            refreshStates[provider.id] = RefreshState()
            let cache = self.cache
            let id = provider.id
            DispatchQueue.global(qos: .utility).async { cache.save(fresh, id: id) }
            if let short = snapshot.short, let week = snapshot.week {
                let history = history(for: provider)
                history.append(
                    short: short.percent,
                    week: week.percent,
                    shortReset: short.resetsAt,
                    weekReset: week.resetsAt
                )
                notifier.check(provider: provider, snapshot: snapshot, anomaly: history.result())
            }
            // El anclaje se alimenta de este snapshot: no dispara ninguna consulta extra al
            // endpoint, que tiene rate limit propio.
            if provider.id == "claude" {
                ancla.consider(snapshot: fresh)
            }
        case .failure(let error):
            let quotaError = error as? QuotaError ?? QuotaError(error.localizedDescription)
            var state = refreshStates[provider.id] ?? RefreshState()
            state.consecutiveFailures += 1
            state.isFetching = false
            let calculated = min(
                baseInterval * pow(2, Double(state.consecutiveFailures)),
                maximumBackoff
            )
            let delay = quotaError.retryAfter.map { $0 + 5 } ?? calculated
            state.retryAt = Date().addingTimeInterval(delay)
            refreshStates[provider.id] = state
            if var snapshot = snapshots[provider.id] {
                snapshot.error = quotaError
                snapshot.retryAt = state.retryAt
                snapshots[provider.id] = snapshot
            } else {
                snapshots[provider.id] = Snapshot(error: quotaError, retryAt: state.retryAt)
            }
        }

        update()
    }

    /// Obtiene la instancia persistente de historial para un proveedor.
    private func history(for provider: QuotaProvider) -> UsageHistory {
        if let history = histories[provider.id] {
            return history
        }

        let history = UsageHistory(id: provider.id)
        histories[provider.id] = history
        return history
    }

    /// Actualiza la barra y el contenido visible del panel.
    private func update() {
        let context = panelContext()
        // Una herramienta que no está en el Mac no ocupa lugar; si ninguna está, queda un ítem
        // con el nombre de la app para no dejar la barra sin forma de abrir el menú.
        let installed = slots.filter {
            if case .notInstalled = $0.provider.availability { return false }
            return true
        }
        for slot in slots {
            slot.item.isVisible = installed.isEmpty ? slot === slots.first : installed.contains { $0 === slot }
            slot.item.button?.attributedTitle = StatusBarController.title(
                provider: slot.provider, snapshot: snapshots[slot.provider.id])
            slot.panel.update(
                providers: [slot.provider],
                snapshots: slot.slice.snapshots(snapshots),
                context: slot.slice.context(context))
        }
    }

    /// Reloj, próxima lectura y ritmo reciente de cada cuenta para las líneas de proyección.
    private func panelContext() -> PanelUI.Context {
        let now = Date()
        var rates: [String: Double] = [:]
        var pulses: [String: UsageMath.Pulse] = [:]
        var series: [String: [TimedSample]] = [:]
        for provider in providers {
            let samples = history(for: provider).samples
            if let rate = UsageMath.recentRate(samples: samples, now: now) {
                rates[provider.id] = rate
            }
            if let pulse = UsageMath.pulse(samples: samples, now: now, fetchedAt: snapshots[provider.id]?.fetchedAt) {
                pulses[provider.id] = pulse
                series[provider.id] = UsageMath.pulseSeries(samples: samples, now: now)
            }
        }
        return PanelUI.Context(
            now: now, nextRead: timer?.fireDate, shortRates: rates, cycle: baseInterval,
            pulses: pulses, pulseSeries: series
        )
    }

    /// Representación compacta de la cuenta en la barra: ícono, porcentaje de 5 h y, desde 75 %,
    /// el de la semana. Cuenta no instalada → solo el nombre de la app.
    static func title(provider: QuotaProvider, snapshot: Snapshot?) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ]
        if case .notInstalled = provider.availability {
            return NSAttributedString(string: "CuotaIA", attributes: base)
        }
        result.append(icon(for: provider, base: base))
        result.append(NSAttributedString(string: " ", attributes: base))
        number(snapshot?.short?.percent ?? snapshot?.credits?.percent, snapshot: snapshot, into: result, base: base)
        if let week = snapshot?.week, week.percent >= 75 {
            result.append(NSAttributedString(string: "·", attributes: base))
            number(week.percent, snapshot: snapshot, into: result, base: base)
        }
        return result
    }

    /// Resuelve un símbolo disponible en esta versión de macOS o usa el badge textual.
    private static func icon(
        for provider: QuotaProvider,
        base: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        guard let image = ProviderIcon.image(for: provider.id, symbol: provider.symbol, pointSize: 11) else {
            return NSAttributedString(string: provider.badge, attributes: base)
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: -1, width: 12, height: 12)
        return NSAttributedString(attachment: attachment)
    }

    /// Añade un porcentaje con color de severidad o atenuado si falló el último fetch.
    private static func number(
        _ percent: Double?,
        snapshot: Snapshot?,
        into output: NSMutableAttributedString,
        base: [NSAttributedString.Key: Any]
    ) {
        guard let percent = percent else {
            output.append(NSAttributedString(string: "--%", attributes: base))
            return
        }

        var attributes = base
        if snapshot?.error != nil {
            attributes[.foregroundColor] = NSColor.tertiaryLabelColor
        } else {
            switch Severity(percent: percent) {
            case .normal:
                break
            case .warning:
                attributes[.foregroundColor] = NSColor.systemOrange
            case .critical:
                attributes[.foregroundColor] = NSColor.systemRed
            }
        }

        // Bajo 1 % (típico de un tope de miles de créditos) el entero diría "0%" para siempre.
        let text = percent > 0 && percent < 1
            ? CreditMath.percentText(percent)
            : String(format: "%.0f%%", percent)
        output.append(NSAttributedString(string: text, attributes: attributes))
    }

    /// Abre el panel de una cuenta (la primera, por defecto) sin pasar por el clic, para
    /// inspeccionarlo desde la línea de comandos.
    func openPanel(id: String? = nil) {
        guard let slot = slots.first(where: { id == nil || $0.provider.id == id }),
              let button = slot.item.button else { return }
        slot.panel.show(relativeTo: button, item: slot.item)
    }

    /// Muestra el menú contextual o abre el panel de la cuenta cuyo ítem se pulsó.
    @objc private func clicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent,
              let slot = slots.first(where: { $0.item.button === sender as? NSStatusBarButton }),
              let button = slot.item.button else {
            return
        }

        if event.type == .rightMouseUp {
            slot.panel.menu().popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: button)
            return
        }

        // El clic sobre la barra alterna: si el panel ya está abierto, este clic lo cierra.
        // `closedByCurrentClick` cubre el caso en que el propio clic ya lo cerró al quitarle el
        // foco, para que el mouseUp no lo vuelva a abrir de inmediato.
        if slot.panel.isOpen || slot.panel.closedByCurrentClick {
            slot.panel.dismiss()
            return
        }
        requestRefresh(force: false, onlyIfStale: true, only: slot.provider.id)
        slot.panel.show(relativeTo: button, item: slot.item)
    }
}
