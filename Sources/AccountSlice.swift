import Foundation

/// Lo que ve el ítem de UNA cuenta: su snapshot, su ritmo y su Pulso, y nada de las demás.
/// El panel de cada cuenta se arma solo con esto, así una cuenta no puede mostrar datos de otra.
struct AccountSlice {
    let provider: QuotaProvider

    func snapshots(_ all: [String: Snapshot]) -> [String: Snapshot] {
        all.filter { $0.key == provider.id }
    }

    func context(_ all: PanelUI.Context) -> PanelUI.Context {
        var context = all
        context.shortRates = all.shortRates.filter { $0.key == provider.id }
        context.pulses = all.pulses.filter { $0.key == provider.id }
        context.pulseSeries = all.pulseSeries.filter { $0.key == provider.id }
        return context
    }
}
