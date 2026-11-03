import Foundation

/// Buffer circular de tamaño fijo: al llenarse descarta la muestra más antigua.
struct RingBuffer<T> {
    let capacity: Int
    private(set) var values: [T] = []

    init(capacity: Int) {
        self.capacity = capacity
        values.reserveCapacity(capacity)
    }

    mutating func append(_ value: T) {
        values.append(value)
        if values.count > capacity { values.removeFirst(values.count - capacity) }
    }

    /// Descarta desde el frente mientras se cumpla la condición.
    mutating func dropFirst(while condition: (T) -> Bool) {
        let count = values.prefix(while: condition).count
        if count > 0 { values.removeFirst(count) }
    }
}

/// Valor con su instante. El historial se indexa por tiempo, no por posición: con el panel cerrado
/// se muestrea cada 10 s y abierto cada 2 s, y por índice el eje X mezclaría ambas cadencias.
struct TimedSample: Equatable {
    var date: Date
    var value: Double
}

/// Historial de los últimos 5 minutos para los sparklines.
struct SystemHistory {
    static let window: TimeInterval = 300
    /// Tope de seguridad (5 min a 2 s son 150); el recorte real es por tiempo.
    static let capacity = 400
    private(set) var cpu = RingBuffer<TimedSample>(capacity: capacity)
    private(set) var gpu = RingBuffer<TimedSample>(capacity: capacity)

    mutating func record(_ snapshot: SystemSnapshot) {
        if let value = snapshot.cpuPercent { cpu.append(TimedSample(date: snapshot.date, value: value)) }
        if let value = snapshot.gpu?.devicePercent { gpu.append(TimedSample(date: snapshot.date, value: value)) }
        let cutoff = snapshot.date.addingTimeInterval(-SystemHistory.window)
        cpu.dropFirst { $0.date < cutoff }
        gpu.dropFirst { $0.date < cutoff }
    }
}

/// Geometría pura del sparkline: posición X por tiempo, no por índice.
enum TimeSeries {
    /// Un hueco mayor a esto (reposo del Mac, app detenida) corta la línea en vez de unir los extremos.
    static let maxGap: TimeInterval = 30

    /// Puntos (x, y) en 0…1, agrupados en tramos continuos. x = 1 en `end`, x = 0 en `end - window`.
    /// Las muestras fuera de la ventana se omiten.
    static func segments(_ samples: [TimedSample], end: Date, window: TimeInterval = SystemHistory.window,
                         maxGap: TimeInterval = TimeSeries.maxGap) -> [[(x: Double, y: Double)]] {
        var result: [[(x: Double, y: Double)]] = []
        var current: [(x: Double, y: Double)] = []
        var lastDate: Date?
        for sample in samples {
            let age = end.timeIntervalSince(sample.date)
            guard age >= 0, age <= window else { continue }
            if let last = lastDate, sample.date.timeIntervalSince(last) > maxGap {
                result.append(current)
                current = []
            }
            current.append((x: 1 - age / window, y: min(1, max(0, sample.value / 100))))
            lastDate = sample.date
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
