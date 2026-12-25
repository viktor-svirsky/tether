import Accessibility
import SwiftUI

/// What a device used each day (#348), on its screen and the proxy's: the picked day's use, a bar for
/// each of the last 31 days, and the first day, the peak and today under them. A tap on a bar picks
/// its day, today at first. The days and the bars are in `UsageDays`.
struct UsageDaysSection: View {
    /// Nil while the history can't be read.
    let days: UsageDays?
    /// The chart's, and with ".empty" and ".problem" the words' in its place.
    let identifier: String

    var body: some View {
        Section {
            if let days, days.isEmpty {
                Text(days.emptyText)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifier).empty")
            } else if let days {
                UsageDaysChart(days: days, identifier: identifier)
                    .liveCard()
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            } else {
                WarningLabel(UsageDays.unreadable)
                    .accessibilityIdentifier("\(identifier).problem")
            }
        } header: {
            PaperHeader(title: UsageDays.title)
        }
        .paperRow()
    }
}

/// The chart in the card. Down is ink and up the secondary colour, as in the speeds, and the picked
/// day's line above shows which is which. VoiceOver reads it as one thing: the picked day, which a
/// swipe up or down moves, and the whole chart in its chart details.
private struct UsageDaysChart: View {
    let days: UsageDays
    let identifier: String
    @State private var picked: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    /// As the speed graph's.
    @ScaledMetric(relativeTo: .caption) private var scaledHeight: CGFloat = 104

    private var index: Int { days.index(of: picked) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            readout
            VStack(spacing: 2) {
                GeometryReader { geometry in
                    plot(geometry.size)
                        .contentShape(.rect)
                        .onTapGesture { picked = days.day(at: $0.x, width: geometry.size.width) }
                }
                .frame(height: min(scaledHeight, 160))
                mark
            }
            footer
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.accessibility, Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(UsageDays.label)
        .accessibilityValue(days.spoken(index, calendar: .current))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: picked = days.day(1, from: picked)
            case .decrement: picked = days.day(-1, from: picked)
            @unknown default: break
            }
        }
        .accessibilityChartDescriptor(UsageDaysDescriptor(days: days))
        .accessibilityIdentifier(identifier)
    }

    /// The picked day, what it used, and down and up. As many lines for a day with nothing, so the bars
    /// stay in place.
    private var readout: some View {
        let used = days.days[index].used
        let total = Format.bytes(used.total), down = Format.bytes(used.bytesDown), up = Format.bytes(used.bytesUp)
        return VStack(alignment: .leading, spacing: 6) {
            Text(days.title(index, calendar: .current)).monoCaps()
            Text(total)
                .font(.title2.weight(.medium))
                .foregroundStyle(Theme.ink)
                .deviceScreenChange(total, numbers: true, reduceMotion: reduceMotion)
            // With large text the line breaks between the two, never after an arrow.
            Text("\(Text(unbroken("↓ \(down)")).foregroundStyle(Theme.ink)) \(Text(unbroken("↑ \(up)")).foregroundStyle(Theme.secondary))")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .deviceScreenChange("\(down) \(up)", numbers: true, reduceMotion: reduceMotion)
        }
    }

    private func unbroken(_ text: String) -> String { text.replacingOccurrences(of: " ", with: "\u{A0}") }

    private func plot(_ size: CGSize) -> some View {
        let bars = days.bars(in: size)
        func path(_ part: KeyPath<UsageDays.Bar, CGRect>) -> Path {
            Path { path in
                for bar in bars where !bar[keyPath: part].isEmpty { path.addRect(bar[keyPath: part]) }
            }
        }
        return ZStack {
            path(\.up).fill(Theme.secondary)
            path(\.down).fill(Theme.ink)
        }
    }

    /// The line the bars stand on, thick and ink under the picked day.
    private var mark: some View {
        GeometryReader { geometry in
            let place = geometry.size.width / CGFloat(days.days.count)
            Rectangle().fill(Theme.track).frame(height: 1)
            Rectangle().fill(Theme.ink)
                .frame(width: place, height: 3)
                .offset(x: CGFloat(index) * place)
                .animation(PaperMotion.change(reduceMotion: reduceMotion), value: index)
        }
        .frame(height: 3)
    }

    /// The chart's ends and its scale, under one another at the accessibility sizes, as under the speed graph.
    private var footer: some View {
        let large = textSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return layout {
            Text(large ? String(localized: "From \(days.start(calendar: .current))", bundle: Copy.bundle) : days.start(calendar: .current))
            if !large { Spacer(minLength: 0) }
            Text("Peak \(Format.bytes(days.peak))")
            if !large {
                Spacer(minLength: 0)
                Text("Today")
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .tracking(large ? 0 : Copy.letterSpacing(1))
        .monoCaps()
    }
}

/// The chart for VoiceOver's chart details and its audio graph: each day's total.
private struct UsageDaysDescriptor: AXChartDescriptorRepresentable {
    let days: UsageDays

    func makeChartDescriptor() -> AXChartDescriptor {
        let names = days.days.indices.map { days.title($0, calendar: .current) }
        let points = zip(names, days.days).map { AXDataPoint(x: $0, y: Double($1.used.total)) }
        return AXChartDescriptor(title: UsageDays.label, summary: days.summary(calendar: .current),
                                 xAxis: AXCategoricalDataAxisDescriptor(title: String(localized: "Day", bundle: Copy.bundle), categoryOrder: names),
                                 yAxis: AXNumericDataAxisDescriptor(title: String(localized: "Data", bundle: Copy.bundle), range: 0...Double(max(days.peak, 1)), gridlinePositions: []) {
                                     Format.bytes(UInt64(min(max($0, 0), 1e18)))
                                 },
                                 additionalAxes: [], series: [AXDataSeriesDescriptor(name: UsageDays.title, isContinuous: false, dataPoints: points)])
    }

    func updateChartDescriptor(_ descriptor: AXChartDescriptor) {
        let new = makeChartDescriptor()
        descriptor.summary = new.summary
        descriptor.xAxis = new.xAxis
        descriptor.yAxis = new.yAxis
        descriptor.series = new.series
    }
}
