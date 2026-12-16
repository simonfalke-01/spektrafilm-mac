import SwiftUI

/// DIR couplers: as a layer develops it releases inhibitors that hold back development in
/// itself and in neighboring layers. Exposed as clean native sliders matching the rest of Film,
/// with per-cell matrix and physics controls inside Fine-tune.
struct CouplerInstrument: View {
    @Bindable var session: PhotoSession

    var body: some View {
        let couplers = $session.filmCouplers
        VStack(alignment: .leading, spacing: Compact.rowSpacing) {
            SliderRow(title: "Amount", value: couplers.amount, range: 0...2, defaultValue: 1,
                      format: .percent, step: 0.01,
                      help: "Overall strength of DIR coupler inhibition.")
            SliderRow(title: "Same layer", value: couplers.sameLayer, range: 0...2, defaultValue: 1,
                      format: .percent, step: 0.01,
                      help: "Inhibition within the same emulsion layer, controlling local edge acutance.")
            SliderRow(title: "Inter-layer", value: couplers.interLayer, range: 0...2, defaultValue: 1,
                      format: .percent, step: 0.01,
                      help: "Cross-layer inhibition between emulsion layers, controlling color separation.")
            SliderRow(title: "Diffusion", value: couplers.diffusionUM, range: 0...50, defaultValue: 20,
                      format: .with(0, "µm"), step: 1,
                      help: "Lateral diffusion radius of development inhibitors across edges.")
        }
    }
}

/// Native 3×3 inhibition matrix editor placed inside Couplers Fine-tune.
struct CouplerMatrixSliders: View {
    @Bindable var session: PhotoSession

    private var sourceIndex: Int {
        switch session.couplerChannel {
        case .green: 1
        case .blue: 2
        default: 0
        }
    }

    private var stock: StockDefaults? { session.film?.defaults }

    var body: some View {
        CardHeading(title: "Inhibition Matrix")
        ChannelSelector(title: "Source layer", selection: $session.couplerChannel, includesAll: false)
        SliderRow(title: "To red", value: binding(from: sourceIndex, to: 0),
                  range: 0...1, defaultValue: defaultValue(from: sourceIndex, to: 0),
                  format: .with(2), step: 0.01, style: .channel(ChannelChoice.red.color))
        SliderRow(title: "To green", value: binding(from: sourceIndex, to: 1),
                  range: 0...1, defaultValue: defaultValue(from: sourceIndex, to: 1),
                  format: .with(2), step: 0.01, style: .channel(ChannelChoice.green.color))
        SliderRow(title: "To blue", value: binding(from: sourceIndex, to: 2),
                  range: 0...1, defaultValue: defaultValue(from: sourceIndex, to: 2),
                  format: .with(2), step: 0.01, style: .channel(ChannelChoice.blue.color))
    }

    private func defaults(from: Int) -> [Double] {
        switch from {
        case 0: stock?.couplerRToGB ?? [0.35, 0.3]
        case 1: stock?.couplerGToRB ?? [0.15, 0.35]
        default: stock?.couplerBToRG ?? [0.17, 0.23]
        }
    }

    private func defaultValue(from: Int, to: Int) -> Double {
        if from == to { return (stock?.couplerGammaSame ?? [0.34, 0.32, 0.27])[from] }
        let others = [0, 1, 2].filter { $0 != from }
        return defaults(from: from)[others.firstIndex(of: to) ?? 0]
    }

    private func pair(from: Int) -> PairValue? {
        switch from {
        case 0: session.filmCouplers.redToGreenBlue
        case 1: session.filmCouplers.greenToRedBlue
        default: session.filmCouplers.blueToRedGreen
        }
    }

    private func binding(from: Int, to: Int) -> Binding<Double> {
        Binding {
            if from == to {
                return (session.filmCouplers.gammaSameLayer ?? RGBValue(stock?.couplerGammaSame ?? [0.34, 0.32, 0.27])).array[from]
            }
            let others = [0, 1, 2].filter { $0 != from }
            let values = pair(from: from) ?? PairValue(defaults(from: from))
            return others.firstIndex(of: to) == 0 ? values.first : values.second
        } set: { newValue in
            var look = session.filmCouplers
            if from == to {
                var same = look.gammaSameLayer ?? RGBValue(stock?.couplerGammaSame ?? [0.34, 0.32, 0.27])
                switch from {
                case 0: same.r = newValue
                case 1: same.g = newValue
                default: same.b = newValue
                }
                look.gammaSameLayer = same
            } else {
                let others = [0, 1, 2].filter { $0 != from }
                var values = pair(from: from) ?? PairValue(defaults(from: from))
                if others.firstIndex(of: to) == 0 { values.first = newValue } else { values.second = newValue }
                switch from {
                case 0: look.redToGreenBlue = values
                case 1: look.greenToRedBlue = values
                default: look.blueToRedGreen = values
                }
            }
            session.filmCouplers = look
        }
    }
}
