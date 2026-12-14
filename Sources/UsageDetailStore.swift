import Foundation

/// Escáner incremental de `<configDir>/projects` (`~/.claude/projects` por defecto) y persistencia atómica de los agregados.
/// Todo el IO corre en la cola de `DetailScanner`; el panel solo lee `DetailSnapshot`.
final class UsageDetailStore {
    struct ScanStats {
        var filesTotal = 0
        var filesScanned = 0
        var bytesRead = 0
        var events = 0
        var seconds: Double = 0
        var stateBytes = 0
    }

    static let chunkSize = 4 * 1024 * 1024
    /// Una línea sin `\n` más larga que esto se descarta: evita crecer sin tope con un archivo roto.
    static let maxLineBytes = 256 * 1024 * 1024

    static var defaultProjectsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects", isDirectory: true)
    }

    static var defaultStateURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CuotaIA/usage-detail-v1.json")
    }

    /// `<configDir>/projects` de una cuenta; sin `configDir`, el `~/.claude` por defecto.
    static func projectsDir(configDir: URL?) -> URL {
        guard let configDir = configDir else { return defaultProjectsDir }
        return configDir.appendingPathComponent("projects", isDirectory: true)
    }

    /// Un estado por cuenta. La cuenta por defecto conserva `usage-detail-v1.json` (no se reindexa);
    /// las demás llevan su id: `usage-detail-v1-<id>.json`.
    static func stateURL(id: String, configDir: URL?) -> URL {
        guard configDir != nil else { return defaultStateURL }
        return defaultStateURL.deletingLastPathComponent()
            .appendingPathComponent("usage-detail-v1-\(id).json")
    }

    /// Almacén de los transcripts de una cuenta, con su propio estado en disco.
    static func forAccount(id: String, configDir: URL?, stateURL: URL? = nil,
                           tz: TimeZone = .current) -> UsageDetailStore {
        UsageDetailStore(projectsDir: projectsDir(configDir: configDir),
                         stateURL: stateURL ?? UsageDetailStore.stateURL(id: id, configDir: configDir), tz: tz)
    }

    let projectsDir: URL
    let stateURL: URL
    let tz: TimeZone
    private(set) var state: DetailState
    private let clock = DetailClock()

    init(projectsDir: URL = UsageDetailStore.defaultProjectsDir,
         stateURL: URL = UsageDetailStore.defaultStateURL,
         tz: TimeZone = .current) {
        self.projectsDir = projectsDir
        self.stateURL = stateURL
        self.tz = tz
        self.state = UsageDetailStore.load(stateURL)
    }

    // MARK: Estado en disco

    /// Archivo ausente, ilegible, corrupto o de otra versión → estado vacío (se reindexa).
    static func load(_ url: URL) -> DetailState {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(DetailState.self, from: data),
              state.version == 1
        else { return DetailState() }
        return state
    }

    /// Escribe en un temporal y `rename`: el archivo nunca queda a medias. Devuelve los bytes.
    @discardableResult
    func save() -> Int {
        guard let data = try? JSONEncoder().encode(state) else { return 0 }
        let directory = stateURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(stateURL.lastPathComponent + ".tmp")
        do {
            try data.write(to: temporary)
            guard rename(temporary.path, stateURL.path) == 0 else { return 0 }
            return data.count
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return 0
        }
    }

    // MARK: Descubrimiento

    /// `projects/*/*.jsonl` y `projects/*/*/subagents/*.jsonl`; el grupo sale de la carpeta de
    /// primer nivel. Directorio ausente o ilegible → lista vacía.
    func discover() -> [(path: String, group: DetailGroup)] {
        let manager = FileManager.default
        var found: [(String, DetailGroup)] = []
        guard let top = try? manager.contentsOfDirectory(atPath: projectsDir.path) else { return [] }
        for name in top.sorted() where !name.hasPrefix(".") {
            let dir = projectsDir.appendingPathComponent(name).path
            var isDir: ObjCBool = false
            guard manager.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
            let group = UsageDetail.detailGroup(projectDir: name)
            for entry in (try? manager.contentsOfDirectory(atPath: dir)) ?? [] {
                let path = dir + "/" + entry
                if entry.hasSuffix(".jsonl") {
                    found.append((path, group))
                } else if !entry.hasPrefix(".") {
                    let subagents = path + "/subagents"
                    for sub in (try? manager.contentsOfDirectory(atPath: subagents)) ?? [] where sub.hasSuffix(".jsonl") {
                        found.append((subagents + "/" + sub, group))
                    }
                }
            }
        }
        return found
    }

    private func fileStat(_ path: String) -> (inode: UInt64, size: Int)? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (UInt64(info.st_ino), Int(info.st_size))
    }

    // MARK: Escaneo

    /// Escanea lo nuevo. `progress` recibe (hechos, por hacer) en la cola del llamador; con
    /// `checkpointEvery` archivos procesados persiste el estado. Nunca lanza: lo ilegible se salta.
    @discardableResult
    func scan(now: Date = Date(), checkpointEvery: Int = 200,
              progress: ((Int, Int) -> Void)? = nil) -> ScanStats {
        let started = Date()
        var stats = ScanStats()
        let files = discover()
        stats.filesTotal = files.count
        var dirty = false

        var work: [(path: String, group: DetailGroup, inode: UInt64, size: Int, start: Int)] = []
        for file in files {
            guard let info = fileStat(file.path) else { continue }
            switch UsageDetail.scanAction(entry: state.files[file.path], inode: info.inode, size: info.size) {
            case .skip: continue
            case .resume(let offset): work.append((file.path, file.group, info.inode, info.size, offset))
            case .restart: work.append((file.path, file.group, info.inode, info.size, 0))
            }
        }

        var done = 0
        for item in work {
            autoreleasepool {
                let result = readFile(path: item.path, from: item.start, group: item.group, now: now)
                if let result = result {
                    state.files[item.path] = DetailState.FileEntry(
                        inode: item.inode, size: item.start + result.bytes, offset: item.start + result.consumed)
                    stats.bytesRead += result.bytes
                    stats.events += result.added
                    dirty = true
                }
            }
            done += 1
            stats.filesScanned = done
            progress?(done, work.count)
            if checkpointEvery > 0, done % checkpointEvery == 0, dirty { save() }
        }

        // Archivos que ya no existen salen del índice; sus agregados se quedan.
        let existing = Set(files.map(\.path))
        let gone = state.files.keys.filter { !existing.contains($0) }
        for path in gone { state.files[path] = nil }
        if !gone.isEmpty { dirty = true }
        if UsageDetail.prune(&state, today: now, tz: tz) { dirty = true }
        state.lastScan = now.timeIntervalSince1970
        stats.stateBytes = dirty ? save() : 0
        stats.seconds = Date().timeIntervalSince(started)
        return stats
    }

    /// Lee desde `offset` por bloques de 4 MB con carry de línea parcial. nil si no se pudo abrir.
    private func readFile(path: String, from offset: Int, group: DetailGroup, now: Date)
        -> (bytes: Int, consumed: Int, added: Int)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        if offset > 0 { guard (try? handle.seek(toOffset: UInt64(offset))) != nil else { return nil } }
        var carry = Data()
        var bytes = 0
        var consumed = 0
        var added = 0
        while true {
            var finished = false
            autoreleasepool {
                guard let chunk = (try? handle.read(upToCount: UsageDetailStore.chunkSize)), !chunk.isEmpty else {
                    finished = true
                    return
                }
                bytes += chunk.count
                var buffer = carry
                buffer.append(chunk)
                let split = UsageDetail.splitCompleteLines(buffer)
                var events: [UsageEvent] = []
                for line in split.lines {
                    if let event = UsageDetail.parseUsageLine(line, clock: clock) { events.append(event) }
                }
                added += UsageDetail.ingest(events, group: group, into: &state, now: now, tz: tz)
                consumed += split.consumed
                carry = Data(buffer[(buffer.startIndex + split.consumed)...])
                if carry.count > UsageDetailStore.maxLineBytes {
                    consumed += carry.count
                    carry = Data()
                }
            }
            if finished { break }
        }
        return (bytes, consumed, added)
    }

    func snapshot(progress: Double? = nil, scanning: Bool = false, initial: Bool = false) -> DetailSnapshot {
        DetailSnapshot(
            daily: state.daily, firstDay: state.firstDay,
            lastScan: state.lastScan > 0 ? Date(timeIntervalSince1970: state.lastScan) : nil,
            scanning: scanning, progress: progress, initialScan: initial, tz: tz)
    }
}

/// Vista inmutable de lo escaneado, para el hilo principal. No contiene `seen` ni el índice.
struct DetailSnapshot {
    var daily: DetailState.Daily = [:]
    var firstDay: String?
    var lastScan: Date?
    var scanning = false
    /// 0...1 mientras corre el primer escaneo.
    var progress: Double?
    var initialScan = false
    var tz: TimeZone = .current

    static let empty = DetailSnapshot()
}

/// Dueño de la cola de fondo: coalesce las peticiones y entrega snapshots al hilo principal.
final class DetailScanner {
    private let queue = DispatchQueue(label: "cuotaia.detail", qos: .utility)
    private let makeStore: () -> UsageDetailStore
    /// Cómo se entrega un cierre al hilo de la UI; los tests lo reemplazan.
    private let deliver: (@escaping () -> Void) -> Void
    private let now: () -> Date
    private var store: UsageDetailStore?
    private var scanning = false
    private(set) var snapshot = DetailSnapshot.empty
    var onChange: (() -> Void)?
    /// Solo para tests: se llama en la cola de fondo al empezar a escanear.
    var onScanStart: (() -> Void)?

    init(makeStore: @escaping () -> UsageDetailStore,
         deliver: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         now: @escaping () -> Date = Date.init) {
        self.makeStore = makeStore
        self.now = now
        self.deliver = deliver
    }

    /// Pide un escaneo. No hace nada si ya hay uno corriendo o si el último es más nuevo que `minAge`.
    func requestScan(minAge: TimeInterval = 0) {
        if scanning { return }
        if minAge > 0, let last = snapshot.lastScan, now().timeIntervalSince(last) < minAge { return }
        scanning = true
        queue.async { [weak self] in
            guard let self = self else { return }
            self.onScanStart?()
            let store = self.store ?? self.makeStore()
            self.store = store
            let initial = store.state.lastScan == 0 && store.state.files.isEmpty
            var lastPublished = 0
            let first = store.snapshot(scanning: true, initial: initial)
            self.deliver { self.snapshot = first; self.onChange?() }
            store.scan(now: self.now(), progress: { done, total in
                guard initial, total > 0, done - lastPublished >= 100 else { return }
                lastPublished = done
                let partial = store.snapshot(progress: Double(done) / Double(total), scanning: true, initial: true)
                self.deliver { self.snapshot = partial; self.onChange?() }
            })
            let final = store.snapshot()
            self.deliver {
                self.snapshot = final
                self.scanning = false
                self.onChange?()
            }
        }
    }
}
