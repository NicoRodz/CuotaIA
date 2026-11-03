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
}

/// Historial reciente para los sparklines: 150 muestras = 5 min a 2 s.
struct SystemHistory {
    static let capacity = 150
    private(set) var cpu = RingBuffer<Double>(capacity: capacity)
    private(set) var gpu = RingBuffer<Double>(capacity: capacity)

    mutating func record(_ snapshot: SystemSnapshot) {
        if let value = snapshot.cpuPercent { cpu.append(value) }
        if let value = snapshot.gpu?.devicePercent { gpu.append(value) }
    }
}
