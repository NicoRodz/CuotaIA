import AppKit

/// Casos de `--usage-selftest` para el ítem por cuenta: el panel de una cuenta no puede traer
/// datos de otra (snapshot, ritmo, Pulso ni Detalle de uso leído de su `configDir`).
extension UsageSelfTest {
    private static let accountNow = Date(timeIntervalSince1970: 1_795_100_400)  // 2026-11-19 15:00 UTC
    private static let accountTZ = TimeZone(identifier: "America/Santiago")!

    private static func transcript(id: String, input: Int) -> String {
        "{\"type\":\"assistant\",\"requestId\":\"r-\(id)\",\"timestamp\":\"2026-11-18T12:00:00.000Z\"," +
            "\"message\":{\"id\":\"\(id)\",\"model\":\"claude-opus-4-8\",\"usage\":{\"input_tokens\":\(input)," +
            "\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}}}\n"
    }

    static func perAccount() {
        _ = NSApplication.shared
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("cuotaia-cuentas-\(getpid())", isDirectory: true)
        try? manager.removeItem(at: root)
        defer { try? manager.removeItem(at: root) }
        let zebDir = root.appendingPathComponent("zeb", isDirectory: true)
        let kavDir = root.appendingPathComponent("kavero", isDirectory: true)
        func write(_ text: String, dir: URL, project: String) {
            let folder = dir.appendingPathComponent("projects/\(project)", isDirectory: true)
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try? text.write(to: folder.appendingPathComponent("s.jsonl"), atomically: true, encoding: .utf8)
        }
        // Mismo grupo de carpeta en las dos cuentas: solo el configDir las distingue.
        write(transcript(id: "z1", input: 3_000_000), dir: zebDir, project: "-Users-nicorodz-Work-Zeb-x")
        write(transcript(id: "k1", input: 7_000), dir: kavDir, project: "-Users-nicorodz-Work-Zeb-x")

        let zeb = ClaudeProvider(id: "claude", displayName: "Zeb", badge: "Z", configDir: zebDir)
        let kavero = ClaudeProvider(id: "claude-kavero", displayName: "Kavero", badge: "K", configDir: kavDir, symbol: "◆")
        func snapshot(_ provider: ClaudeProvider) -> DetailSnapshot {
            let store = UsageDetailStore.forAccount(
                id: provider.id, configDir: provider.configDir,
                stateURL: root.appendingPathComponent("estado-\(provider.id).json"), tz: accountTZ)
            store.scan(now: accountNow)
            return store.snapshot()
        }
        func tokens(_ detail: DetailSnapshot) -> Int {
            detail.daily.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1[0] } } }
        }
        let zebDetail = snapshot(zeb)
        let kavDetail = snapshot(kavero)
        check("cuentas: el detalle de cada cuenta sale de los transcripts de SU configDir",
              tokens(zebDetail) == 3_000_000 && tokens(kavDetail) == 7_000, "zeb=\(tokens(zebDetail)) kavero=\(tokens(kavDetail))")

        let home = FileManager.default.homeDirectoryForCurrentUser
        check("cuentas: projects sale del configDir (nil = ~/.claude)",
              UsageDetailStore.projectsDir(configDir: kavDir).path == kavDir.path + "/projects"
                && UsageDetailStore.projectsDir(configDir: nil).path == home.path + "/.claude/projects")
        let zebState = UsageDetailStore.stateURL(id: "claude", configDir: nil).lastPathComponent
        let kavState = UsageDetailStore.stateURL(id: "claude-kavero", configDir: kavDir).lastPathComponent
        check("cuentas: cada cuenta guarda su propio estado (la por defecto conserva el archivo histórico)",
              zebState == "usage-detail-v1.json" && kavState == "usage-detail-v1-claude-kavero.json", "\(zebState) \(kavState)")
        check("cuentas: solo Claude tiene escáner de detalle",
              Accounts.detailScanner(for: kavero) != nil
                && Accounts.detailScanner(for: RenderProvider(id: "codex", displayName: "Codex", badge: "X")) == nil)

        // Datos de las dos cuentas mezclados, como los entrega el coordinador antes de repartir.
        let hour: TimeInterval = 3_600
        let snapshots: [String: Snapshot] = [
            "claude": Snapshot(plan: "team", short: QuotaWindow(percent: 62, resetsAt: accountNow.addingTimeInterval(2 * hour)),
                               week: QuotaWindow(percent: 58, resetsAt: accountNow.addingTimeInterval(2 * 86_400)),
                               details: [QuotaDetail(label: "ModeloDeZeb", percent: 11)], fetchedAt: accountNow),
            "claude-kavero": Snapshot(plan: "max", short: QuotaWindow(percent: 9, resetsAt: accountNow.addingTimeInterval(4 * hour)),
                                      week: QuotaWindow(percent: 21, resetsAt: accountNow.addingTimeInterval(5 * 86_400)),
                                      details: [QuotaDetail(label: "ModeloDeKavero", percent: 33)], fetchedAt: accountNow)
        ]
        var context = PanelUI.Context(now: accountNow, shortRates: ["claude": 33, "claude-kavero": 2])
        context.pulses["claude"] = UsageMath.pulse(samples: [], now: accountNow, fetchedAt: accountNow)
        context.pulseSeries["claude"] = [TimedSample(date: accountNow, value: 62)]

        for (own, other, ownDetail, ownTokens, otherTokens) in [
            (zeb, kavero, zebDetail, 3_000_000, 7_000),
            (kavero, zeb, kavDetail, 7_000, 3_000_000)
        ] as [(ClaudeProvider, ClaudeProvider, DetailSnapshot, Int, Int)] {
            // El panel exige `.ready`; un ClaudeProvider sin red arranca en `.notInstalled`.
            let shown = RenderProvider(id: own.id, displayName: own.displayName, badge: own.badge, symbol: own.symbol)
            let slice = AccountSlice(provider: shown)
            let ownSnapshots = slice.snapshots(snapshots)
            let ownContext = slice.context(context)
            check("cuentas: \(own.displayName) solo recibe su snapshot, su ritmo y su Pulso",
                  Set(ownSnapshots.keys) == [own.id]
                    && Set(ownContext.shortRates.keys).isSubset(of: [own.id])
                    && Set(ownContext.pulses.keys).isSubset(of: [own.id])
                    && Set(ownContext.pulseSeries.keys).isSubset(of: [own.id]),
                  "\(ownSnapshots.keys) \(ownContext.shortRates.keys) \(ownContext.pulses.keys)")
            let text = PanelUI.renderedText(
                providers: [shown], snapshots: ownSnapshots, context: ownContext,
                detail: ownDetail, detailOpen: true, detailRange: .week, detailNow: accountNow)
            // Líneas completas: el grupo de proyecto "Zebrands" no es la cuenta "Zeb".
            let lines = Set(text.components(separatedBy: "\n"))
            let ownLabel = own === zeb ? "ModeloDeZeb" : "ModeloDeKavero"
            let otherLabel = own === zeb ? "ModeloDeKavero" : "ModeloDeZeb"
            check("cuentas: el panel de \(own.displayName) muestra lo suyo y nada de \(other.displayName)",
                  lines.contains(own.displayName) && text.contains(ownLabel)
                    && !lines.contains(other.displayName) && !text.contains(otherLabel),
                  text.replacingOccurrences(of: "\n", with: " | "))
            check("cuentas: el detalle de uso de \(own.displayName) trae sus tokens y no los de \(other.displayName)",
                  text.contains(UsageDetail.formatTokens(ownTokens)) && !text.contains(UsageDetail.formatTokens(otherTokens)),
                  text.replacingOccurrences(of: "\n", with: " | "))
        }
    }
}
