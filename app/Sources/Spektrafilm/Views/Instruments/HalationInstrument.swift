import SwiftUI

extension RGBValue {
    var array: [Double] { [r, g, b] }
}

/// Halation as it physically happens: light passes through the emulsion, reflects off the film
/// base and comes back mostly into the red-sensitive layer, which lies closest to the base. So the
/// controls are the two physical facts, how much light the base sends back (set by the film's
/// antihalation layer) and how far it travels (set by the base's thickness), and the loupe shows
/// the result around the photo's own brightest highlight, re-rendered while either moves.
struct HalationInstrument: View {
    @Bindable var session: PhotoSession


    var body: some View {
        let stock = session.film?.defaults
        let stockStrength = RGBValue(stock?.halationStrength ?? [0.015, 0.005, 0])
        let stockSigma = RGBValue(stock?.halationFirstSigma ?? [65, 65, 65])
        let halation = session.filmHalation
        let red = (halation.strength ?? stockStrength).r
        VStack(alignment: .leading, spacing: Space.xs) {
            HalationLoupe(session: session)
                .frame(height: 116)
            // least to most halation; nothing is selected when the strength is set by hand
            SegmentRow(title: "Antihalation", selection: Binding<Antihalation?> {
                Antihalation.allCases.first { abs($0.red(stock: stockStrength.r) - red) < 0.0005 }
            } set: { choice in
                guard let choice else { return }
                if choice == .filmsOwn { session.filmHalation.strength = nil } else { setRed(choice.red(stock: stockStrength.r), stock: stockStrength) }
            }, options: Antihalation.allCases.map(Optional.some), label: { $0?.label ?? "" })
            .help("The layer behind the emulsion that absorbs light before the film base can reflect it back. "
                  + "Stock: this film's own layer (\(UnitFormat(decimals: 1, unit: "%", scale: 100).string(stockStrength.r)) of light reflected). "
                  + "Weak: a faint red glow. None: strong red halos, like motion picture film without its remjet backing (CineStill).")
            SliderRow(title: "Strength", value: Binding { red } set: { setRed($0, stock: stockStrength) },
                      range: 0...0.3, defaultValue: stockStrength.r, format: UnitFormat(decimals: 1, unit: "%", scale: 100),
                      step: 0.001, style: .channel(.layerRed),
                      help: "Light the film base reflects back into the red-sensitive layer.")
            SliderRow(title: "Spread", value: Binding { (halation.firstSigmaUM ?? stockSigma).r } set: { value in
                session.filmHalation.firstSigmaUM = RGBValue(value, value, value)
            }, range: 10...200, defaultValue: stockSigma.r, format: .with(0, "µm"), step: 1,
                      help: "How far the reflected light travels before it comes back, set by the thickness of the film base.")
        }
        .onChange(of: session.filmHalation) { session.refreshLoupes() }
    }

    /// Red sets the halation; green follows at the stock's own ratio, blue stays as the stock has it.
    private func setRed(_ value: Double, stock: RGBValue) {
        let ratio = stock.r > 0 ? stock.g / stock.r : 1.0 / 3
        session.filmHalation.strength = RGBValue(value, value * ratio, stock.b)
    }
}

/// The antihalation layer, from as made to removed: each lets more light reflect back.
/// Reflection ranges follow spektrafilm's priors: weak layers 2 to 8%, none 8 to 25%.
enum Antihalation: CaseIterable, Hashable {
    case filmsOwn, weak, removed
    var label: String {
        switch self {
        case .filmsOwn: "Stock"
        case .weak: "Weak"
        case .removed: "None"
        }
    }
    func red(stock: Double) -> Double {
        switch self {
        case .filmsOwn: stock
        case .weak: 0.05
        case .removed: 0.18
        }
    }
}

/// The photo's brightest highlight, rendered by the engine at full resolution with every effect.
private struct HalationLoupe: View {
    @Bindable var session: PhotoSession

    var body: some View {
        ScopeSurface {
            GeometryReader { geometry in
                let size = geometry.size
                ZStack(alignment: .topLeading) {
                    if let loupe = session.halationLoupe {
                        // 1:1: one image pixel per screen pixel
                        Image(decorative: loupe.image, scale: 2)
                            .interpolation(.high)
                            .frame(width: size.width, height: size.height)
                            .clipped()
                    } else {
                        HStack(spacing: Space.xs) {
                            ProgressView().controlSize(.small)
                            Text("Developing the full-resolution image")
                                .font(TypeStyle.caption).foregroundStyle(Color.scopeLabel)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    header
                }
            }
        }
        .onAppear { session.wantsHalationLoupe = true }
        .onDisappear { session.wantsHalationLoupe = false }
        .accessibilityElement()
        .accessibilityLabel("Halation around the photo's brightest highlight")
    }

    private var header: some View {
        HStack(spacing: Space.xxs) {
            chip(session.highlights.count > 1
                 ? "Highlight \(session.highlightIndex % session.highlights.count + 1) of \(session.highlights.count)"
                 : "Brightest highlight")
            if session.highlights.count > 1 {
                Button {
                    session.highlightIndex = (session.highlightIndex + 1) % session.highlights.count
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .frame(width: 18, height: 18)
                        .background(.black.opacity(0.6), in: Circle())
                        .foregroundStyle(Color.scopeText)
                }
                .buttonStyle(.plain)
                .help("Show the next brightest highlight")
            }
            Spacer()
            if session.isRenderingHalationLoupe {
                ProgressView().controlSize(.mini)
                    .padding(3)
                    .background(.black.opacity(0.6), in: Circle())
            }
        }
        .padding(6)
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(Color.scopeText)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.black.opacity(0.6), in: Capsule())
            .fixedSize()
    }
}
