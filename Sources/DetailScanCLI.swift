import Foundation

/// `--detail-scan-dump [--days N] [--state PATH] [--projects DIR]`: escanea en primer plano y
/// emite TSV `día grupo modelo in out cw cr`, más totales por grupo y el costo del escaneo.
/// Sin `--state` usa un archivo temporal nuevo (no toca el estado de la app instalada).
enum DetailScanCLI {
    static func run(_ args: [String]) -> Int32 {
        var days = 30
        var statePath: String?
        var projects = UsageDetailStore.defaultProjectsDir
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--days": index += 1; days = index < args.count ? (Int(args[index]) ?? 30) : 30
            case "--state": index += 1; statePath = index < args.count ? args[index] : nil
            case "--projects": index += 1; if index < args.count { projects = URL(fileURLWithPath: args[index], isDirectory: true) }
            default: break
            }
            index += 1
        }
        let stateURL: URL
        if let statePath = statePath {
            stateURL = URL(fileURLWithPath: statePath)
        } else {
            stateURL = FileManager.default.temporaryDirectory.appendingPathComponent("cuotaia-detail-dump-\(getpid()).json")
            try? FileManager.default.removeItem(at: stateURL)
        }
        let tz = TimeZone.current
        let store = UsageDetailStore(projectsDir: projects, stateURL: stateURL, tz: tz)
        let stats = store.scan()
        let keys = UsageDetail.daysBack(today: Date(), count: days, tz: tz)
        for day in keys {
            for (group, models) in (store.state.daily[day] ?? [:]).sorted(by: { $0.key < $1.key }) {
                for (model, t) in models.sorted(by: { $0.key < $1.key }) where t.count >= 4 {
                    print("\(day)\t\(group)\t\(model)\t\(t[0])\t\(t[1])\t\(t[2])\t\(t[3])")
                }
            }
        }
        let summary = UsageDetail.summarize(state: store.state, days: keys)
        for row in summary.rows {
            print(String(format: "# %@\tin=%@ out=%@ cw=%@ cr=%@ ponderado=%.1fM %d%%", row.group.title,
                         UsageDetail.formatTokens(row.tokens[0]), UsageDetail.formatTokens(row.tokens[1]),
                         UsageDetail.formatTokens(row.tokens[2]), UsageDetail.formatTokens(row.tokens[3]),
                         row.weighted / 1e6, row.percent))
        }
        print("# modelos: " + summary.models.map { "\($0.family.rawValue) \($0.percent)%" }.joined(separator: " · "))
        print(String(format: "# archivos=%d escaneados=%d bytes=%d eventos=%d segundos=%.2f estado_bytes=%d seen=%d primer_dia=%@",
                     stats.filesTotal, stats.filesScanned, stats.bytesRead, stats.events, stats.seconds,
                     stats.stateBytes, store.state.seen.count, store.state.firstDay ?? "-"))
        return 0
    }
}
