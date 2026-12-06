import SwiftUI

/// A small panel over the bottom-left corner of the picture with the stream's resolution, frame rate,
/// bitrate, colour depth, whether it is high dynamic range, and frames dropped, the same on a Mac, an
/// iPhone and an iPad. When there is not room for every reading it leaves some out, in
/// `StreamReadings.dropOrder`. Its host lets touches and clicks through it to the picture.
struct StreamInfoPanel: View {
    var readings: StreamReadings

    var body: some View {
        // The widest that fits: every reading, then one fewer at a time.
        ViewThatFits(in: .horizontal) {
            ForEach(0...StreamReadings.dropOrder.count, id: \.self) { dropped in
                panel(leavingOut: Set(StreamReadings.dropOrder.prefix(dropped)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
    }

    private func panel(leavingOut hidden: Set<Int>) -> some View {
        let shown = readings.items.enumerated().filter { !hidden.contains($0.offset) }
        return HStack(spacing: 16) {
            ForEach(Array(shown.enumerated()), id: \.element.offset) { position, reading in
                if position > 0 {
                    Rectangle().fill(.white.opacity(0.12)).frame(width: 1, height: 30)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(reading.element.name.uppercased())
                        .font(.system(size: 9.5, weight: .semibold))
                        .kerning(0.9)
                        .foregroundStyle(.white.opacity(0.5))
                    Text(reading.element.value)
                        .font(.system(size: 16, weight: .semibold).monospacedDigit())
                        .foregroundStyle(
                            .white.opacity(reading.offset == StreamReadings.dynamicRangeIndex && !readings.highDynamicRange ? 0.5 : 1))
                        // Wide enough for any rate, so the panel does not change width as the number does.
                        .frame(minWidth: StreamInfoPanel.minimumWidths[reading.offset] ?? 0, alignment: .leading)
                }
                .fixedSize()
            }
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 18)
        .background(Color(white: 0.05, opacity: 0.72), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .fixedSize()
    }

    /// Frame rate and bitrate, by their place in `StreamReadings.items`.
    private static let minimumWidths: [Int: CGFloat] = [1: 62, 2: 96]
}
