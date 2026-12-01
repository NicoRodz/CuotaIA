import Foundation

/// Un turno de Kiro con su costo: instante del cierre, créditos y modelo.
struct KiroTurn: Codable, Equatable {
    let t: Double
    let c: Double
    let m: String
}

/// Lo que se sabe de una sesión de `~/.kiro/sessions`: su grupo de carpeta y sus turnos.
struct KiroSessionRecord: Codable, Equatable {
    var id: String
    var group: String
    var turns: [KiroTurn]
    /// Tamaño y fecha de `messages.jsonl` cuando se leyó: si no cambian, no se vuelve a leer.
    var size: Int
    var mtime: Double
}

/// Un modelo del catálogo de Kiro con su multiplicador de costo respecto de `auto`.
struct KiroModel: Codable, Equatable {
    let id: String
    let multiplier: Double
}

/// Detalle de uso de Kiro ya reducido a un rango, listo para dibujar.
struct KiroDetail {
    struct Origin {
        let group: DetailGroup
        let credits: Double
        let sessions: Int
        var title: String { group.title }
    }

    struct ModelRow {
        let name: String
        let credits: Double
        let turns: Int
        let multiplier: Double?
    }

    var origins: [Origin] = []
    /// Todos los modelos del catálogo más los usados que ya no figuran en él.
    var models: [ModelRow] = []
    var firstDay: Date?
    var lastScan: Date?

    /// Créditos medidos en las sesiones de este Mac.
    var measured: Double { origins.reduce(0) { $0 + $1.credits } }

    /// Modelos que siempre se ven y modelos que quedan tras el toggle. Se ven los de mayor gasto
    /// hasta cubrir `coverage` del gasto en modelos, con tope de `limit` filas; el resto (usados
    /// de menor gasto y sin uso) queda plegado.
    func modelSplit(coverage: Double = 0.9, limit: Int = 5) -> (top: [ModelRow], rest: [ModelRow]) {
        let used = models.filter { $0.credits > 0 }.sorted { $0.credits > $1.credits }
        let total = used.reduce(0) { $0 + $1.credits }
        var top: [ModelRow] = []
        var covered = 0.0
        for row in used where top.count < limit && covered < coverage * total {
            top.append(row)
            covered += row.credits
        }
        let shown = Set(top.map(\.name))
        return (top, models.filter { !shown.contains($0.name) })
    }
}

/// Lógica pura del detalle de uso de Kiro: lee los mensajes de una sesión y los reduce a un rango.
enum KiroSessions {
    private static let summaryNeedle = Data("\"usage_summary\"".utf8)
    private static let modelNeedle = Data("\"reasoningModelId\"".utf8)

    /// "qdev::auto" → "auto". El prefijo identifica al servicio, no al modelo.
    static func normalizeModel(_ raw: String) -> String {
        guard let range = raw.range(of: "::", options: .backwards) else { return raw }
        let name = String(raw[range.upperBound...])
        return name.isEmpty ? raw : name
    }

    /// Grupo de carpeta de una sesión, con la misma regla que el Detalle de Claude. Zebrands y
    /// Kavero ganan sobre Home: una sesión abierta en `~` que además tiene una carpeta de esos
    /// proyectos pertenece al proyecto.
    static func group(workspacePaths: [String]) -> DetailGroup {
        let groups = workspacePaths.map { path in
            UsageDetail.detailGroup(
                projectDir: path.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
            )
        }
        return groups.first { $0 == .zebrands || $0 == .kavero } ?? groups.first ?? .otros
    }

    /// Turnos con costo de una sesión. El costo sale de `usage_summary` (última lectura por turno)
    /// y el modelo, del `reasoningModelId` más frecuente entre los mensajes de ese turno; si el
    /// turno no lo trae, el modelo de la sesión.
    static func parseTurns(messages: Data, defaultModel: String) -> [KiroTurn] {
        var usage: [String: (t: Double, c: Double)] = [:]
        var models: [String: [String: Int]] = [:]
        var order: [String] = []
        for line in messages.split(separator: 0x0A) {
            let data = Data(line)
            let isSummary = data.range(of: summaryNeedle) != nil
            let hasModel = data.range(of: modelNeedle) != nil
            guard isSummary || hasModel,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let payload = object["payload"] as? [String: Any],
                  let turnId = payload["turnId"] as? String, !turnId.isEmpty
            else { continue }
            if payload["type"] as? String == "usage_summary" {
                let items = payload["promptTurnSummaries"] as? [[String: Any]] ?? []
                let credits = items.compactMap { ($0["usage"] as? NSNumber)?.doubleValue }.reduce(0, +)
                guard let stamp = object["timestamp"] as? String, let date = parseDate(stamp) else { continue }
                if usage[turnId] == nil { order.append(turnId) }
                usage[turnId] = (date.timeIntervalSince1970, credits)
            } else if let raw = payload["reasoningModelId"] as? String, !raw.isEmpty {
                models[turnId, default: [:]][normalizeModel(raw), default: 0] += 1
            }
        }
        return order.compactMap { turnId in
            guard let entry = usage[turnId], entry.c > 0 else { return nil }
            let model = models[turnId]?.max { $0.value < $1.value }?.key ?? defaultModel
            return KiroTurn(t: entry.t, c: entry.c, m: model)
        }
    }

    static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    /// Reduce las sesiones al rango `[from, to]`: créditos por carpeta y por modelo.
    static func summarize(
        records: [KiroSessionRecord],
        from: Date,
        to: Date,
        catalog: [KiroModel],
        lastScan: Date?
    ) -> KiroDetail {
        let start = from.timeIntervalSince1970
        let end = to.timeIntervalSince1970
        var perGroup: [DetailGroup: (credits: Double, sessions: Int)] = [:]
        var perModel: [String: (credits: Double, turns: Int)] = [:]
        var first: Double?
        for record in records {
            if let min = record.turns.map(\.t).min() { first = Swift.min(first ?? min, min) }
            let inRange = record.turns.filter { $0.t >= start && $0.t <= end }
            guard !inRange.isEmpty else { continue }
            let group = DetailGroup(rawValue: record.group) ?? .otros
            var slot = perGroup[group] ?? (0, 0)
            slot.credits += inRange.reduce(0) { $0 + $1.c }
            slot.sessions += 1
            perGroup[group] = slot
            for turn in inRange {
                var model = perModel[turn.m] ?? (0, 0)
                model.credits += turn.c
                model.turns += 1
                perModel[turn.m] = model
            }
        }
        let order = Dictionary(uniqueKeysWithValues: DetailGroup.allCases.enumerated().map { ($1, $0) })
        let origins = perGroup
            .map { KiroDetail.Origin(group: $0.key, credits: $0.value.credits, sessions: $0.value.sessions) }
            .sorted { $0.credits != $1.credits ? $0.credits > $1.credits : order[$0.group]! < order[$1.group]! }

        let multipliers = Dictionary(catalog.map { ($0.id, $0.multiplier) }, uniquingKeysWith: { first, _ in first })
        var names = catalog.map(\.id)
        for name in perModel.keys.sorted() where multipliers[name] == nil { names.append(name) }
        let models = names.map {
            KiroDetail.ModelRow(
                name: $0, credits: perModel[$0]?.credits ?? 0, turns: perModel[$0]?.turns ?? 0,
                multiplier: multipliers[$0]
            )
        }
        .sorted {
            if $0.credits != $1.credits { return $0.credits > $1.credits }
            return ($0.multiplier ?? .greatestFiniteMagnitude) < ($1.multiplier ?? .greatestFiniteMagnitude)
        }
        return KiroDetail(
            origins: origins, models: models, firstDay: first.map(Date.init(timeIntervalSince1970:)),
            lastScan: lastScan
        )
    }
}

/// Catálogo de modelos de Kiro (`kiro-cli chat --list-models`), con caché diaria en disco.
enum KiroCatalog {
    static let cache = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CuotaIA/kiro-modelos.json")

    /// Lee `{"models":[{"model_id":…,"rate_multiplier":…}]}`.
    static func parse(_ data: Data) -> [KiroModel] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = object["models"] as? [[String: Any]]
        else { return [] }
        return list.compactMap {
            guard let id = $0["model_id"] as? String, !id.isEmpty else { return nil }
            return KiroModel(id: id, multiplier: ($0["rate_multiplier"] as? NSNumber)?.doubleValue ?? 1)
        }
    }

    static func load() -> [KiroModel] {
        guard let data = try? Data(contentsOf: cache),
              let models = try? JSONDecoder().decode([KiroModel].self, from: data)
        else { return [] }
        return models
    }

    /// Ruta de `kiro-cli`: una app de barra de menús no hereda el PATH de la terminal.
    static func binary() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/kiro-cli", "/usr/local/bin/kiro-cli", home + "/.local/bin/kiro-cli"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Vuelve a pedir el catálogo si la caché tiene más de `maxAge`. Corre en segundo plano.
    static func refresh(maxAge: TimeInterval = 86_400, completion: @escaping ([KiroModel]) -> Void) {
        let age = (try? FileManager.default.attributesOfItem(atPath: cache.path)[.modificationDate] as? Date)
            .flatMap { $0 }.map { Date().timeIntervalSince($0) }
        if let age = age, age < maxAge, !load().isEmpty { return }
        guard let path = binary() else { return }
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["chat", "--list-models", "--format", "json"]
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            guard (try? process.run()) != nil else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) { if process.isRunning { process.terminate() } }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let models = parse(data)
            guard process.terminationStatus == 0, !models.isEmpty,
                  let encoded = try? JSONEncoder().encode(models)
            else { return }
            try? FileManager.default.createDirectory(
                at: cache.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? encoded.write(to: cache, options: .atomic)
            DispatchQueue.main.async { completion(models) }
        }
    }
}

/// Escáner de `~/.kiro/sessions`. Solo lee: relee una sesión únicamente si su `messages.jsonl`
/// cambió de tamaño o de fecha, y conserva en disco lo ya leído por si Kiro poda sesiones viejas.
final class KiroSessionStore {
    static let shared = KiroSessionStore()

    var onChange: (() -> Void)?
    private let root: URL
    private let file: URL
    private let queue = DispatchQueue(label: "cuotaia.kiro.sessions", qos: .utility)
    private let lock = NSLock()
    private var records: [String: KiroSessionRecord] = [:]
    private var scannedAt: Date?
    private var lastRequest = Date.distantPast
    private var scanning = false

    init(
        root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kiro/sessions"),
        file: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CuotaIA/kiro-sesiones.json")
    ) {
        self.root = root
        self.file = file
        if let data = try? Data(contentsOf: file),
           let stored = try? JSONDecoder().decode([KiroSessionRecord].self, from: data) {
            records = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        }
    }

    var snapshot: (records: [KiroSessionRecord], scannedAt: Date?) {
        lock.lock()
        defer { lock.unlock() }
        return (Array(records.values), scannedAt)
    }

    /// Pide un escaneo en segundo plano; se ignora si hay uno en curso o si el último es reciente.
    func requestScan(minAge: TimeInterval = 0) {
        lock.lock()
        if scanning || Date().timeIntervalSince(lastRequest) < minAge {
            lock.unlock()
            return
        }
        scanning = true
        lastRequest = Date()
        lock.unlock()
        queue.async { [weak self] in self?.scan() }
    }

    /// Recorre las sesiones y devuelve cuántas se releyeron. Público para el self-test.
    @discardableResult
    func scan() -> Int {
        var reread = 0
        let fm = FileManager.default
        let buckets = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for bucket in buckets {
            let sessions = (try? fm.contentsOfDirectory(at: bucket, includingPropertiesForKeys: nil)) ?? []
            for dir in sessions where dir.lastPathComponent.hasPrefix("sess_") {
                let messages = dir.appendingPathComponent("messages.jsonl")
                guard let attributes = try? fm.attributesOfItem(atPath: messages.path),
                      let size = (attributes[.size] as? NSNumber)?.intValue,
                      let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970
                else { continue }
                let id = dir.lastPathComponent
                lock.lock()
                let known = records[id]
                lock.unlock()
                if let known = known, known.size == size, known.mtime == mtime { continue }
                guard let data = try? Data(contentsOf: messages) else { continue }
                let meta = (try? Data(contentsOf: dir.appendingPathComponent("session.json")))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                let paths = (meta["workspacePaths"] as? [String]) ?? (meta["rootPaths"] as? [String]) ?? []
                let model = KiroSessions.normalizeModel((meta["modelId"] as? String) ?? "auto")
                let record = KiroSessionRecord(
                    id: id,
                    group: KiroSessions.group(workspacePaths: paths).rawValue,
                    turns: KiroSessions.parseTurns(messages: data, defaultModel: model),
                    size: size,
                    mtime: mtime
                )
                lock.lock()
                records[id] = record
                lock.unlock()
                reread += 1
            }
        }
        lock.lock()
        scannedAt = Date()
        scanning = false
        let stored = Array(records.values)
        lock.unlock()
        if let data = try? JSONEncoder().encode(stored) {
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        if reread > 0 { DispatchQueue.main.async { [weak self] in self?.onChange?() } }
        return reread
    }
}
