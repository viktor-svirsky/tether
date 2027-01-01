import SwiftUI

// The pieces a device's screen and the proxy's screen share in the paper and ink look (#349).

/// The big light name on top of the screen, with the live dot while something is connected. The
/// status itself is a text under it, so the dot is never the only sign.
struct DeviceScreenTitle: View {
    let name: String
    let live: Bool
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 52
    @ScaledMetric(relativeTo: .largeTitle) private var dot: CGFloat = 10

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name)
                .font(.system(size: size, weight: .light))
                .tracking(Copy.letterSpacing(-1.2))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if live {
                Circle()
                    .fill(Theme.live)
                    .frame(width: dot, height: dot)
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// A problem, drawn the same on every screen (#412): the triangle in ink on the first line of the
/// words, the words in the subheadline size. Problems use words, not a second colour: red is the live
/// dot's. `secondary` draws the words in the secondary colour, for a line under a row's own state.
struct WarningLabel: View {
    let text: String
    var secondary = false

    init(_ text: String, secondary: Bool = false) {
        self.text = text
        self.secondary = secondary
    }

    var body: some View {
        Label {
            Text(text)
                .foregroundStyle(secondary ? Theme.secondary : Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.ink)
                .accessibilityHidden(true) // the words say it, and iOS 26 would read the symbol
        }
        .labelStyle(.firstLine)
        .font(.subheadline)
    }
}

/// The paper look's outlined button, like Pause on the board: ink edge, ink text.
struct InkOutline: View {
    let title: String

    var body: some View {
        Text(title)
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.ink, lineWidth: 1) }
            .contentShape(.rect)
    }
}

/// The motion of these two screens, on top of `PaperMotion`: a state change eases in 0.25 s, and only
/// when a value changes. With Reduce Motion nothing moves: rows appear in place, and words only fade.
enum DeviceScreenMotion {
    /// A line that comes and goes inside a row. List animates whole rows itself. With Reduce Motion
    /// the animation is nil, so the line appears in place.
    @MainActor static let appear = AnyTransition.opacity.combined(with: .move(edge: .top))
}

extension View {
    /// A text that changes: numbers roll, words cross-fade. With Reduce Motion only a fade.
    func deviceScreenChange<Value: Equatable>(_ value: Value, numbers: Bool = false, reduceMotion: Bool) -> some View {
        contentTransition(numbers && !reduceMotion ? .numericText() : .opacity)
            .animation(PaperMotion.change, value: value)
    }
}

// MARK: Shared by a device's screen and the proxy's (M4)

/// What it used this period in the floating card, counted the way the main screen counts (#75): the
/// period as a small label, the use as a big number, and with a limit a meter against it and when
/// the count resets. Down and up under it once there's any. Nothing used says so in words (M4).
/// VoiceOver reads the card as one line. The caller gives it its identifier.
struct UsageCard: View {
    let month: TrafficTotals
    let limit: UInt64?
    /// See `Model.usagePeriod`.
    let period: Format.Period
    /// "November 1", see `Model.nextResetDay`.
    let resets: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let used = month.total
        Group {
            if let limit {
                VStack(alignment: .leading, spacing: 10) {
                    Text(period.label).monoCaps()
                    bigNumber(Format.bytes(used), of: String(localized: " of \(Format.bytes(limit))", bundle: Copy.bundle))
                    if used > 0 { downAndUp }
                    let fraction = limit == 0 ? 1 : min(1, Double(used) / Double(limit))
                    // Keyed on whole percents, so a traffic sample that doesn't move the line doesn't animate.
                    LimitMeter(fraction: fraction)
                        .animation(PaperMotion.change(reduceMotion: reduceMotion), value: Int(fraction * 100))
                    Text("Resets on \(resets)")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken([Format.amount(used, of: limit, period),
                                            used > 0 ? downAndUpSpoken : nil, String(localized: "Resets on \(resets)", bundle: Copy.bundle)]))
            } else if used == 0 {
                Text(Format.used(0, period))
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(period.label).monoCaps()
                    bigNumber(Format.bytes(used), of: nil)
                    downAndUp
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken([Format.amount(used, period), downAndUpSpoken]))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .liveCard()
    }

    /// "3.12 GB" big, with " of 10 GB" after it in the second colour. The number rolls as it grows.
    private func bigNumber(_ number: String, of rest: String?) -> some View {
        // One text, so it wraps with large text instead of squeezing the number.
        Text("\(Text(number).font(.largeTitle.weight(.medium)).foregroundStyle(Theme.ink))\(Text(rest ?? "").font(.subheadline).foregroundStyle(Theme.secondary))")
            .fixedSize(horizontal: false, vertical: true)
            .deviceScreenChange(number + (rest ?? ""), numbers: true, reduceMotion: reduceMotion)
    }

    /// "↓ 3 GB ↑ 120 MB", which VoiceOver reads as "3 GB down, 120 MB up" rather than the arrows.
    private var downAndUp: some View {
        let down = Format.bytes(month.bytesDown), up = Format.bytes(month.bytesUp)
        return Text("↓ \(down) ↑ \(up)")
            .font(.subheadline)
            .foregroundStyle(Theme.secondary)
            .deviceScreenChange("\(down) \(up)", numbers: true, reduceMotion: reduceMotion)
            .accessibilityLabel(downAndUpSpoken)
    }

    private var downAndUpSpoken: String {
        String(localized: "\(Format.bytes(month.bytesDown)) down, \(Format.bytes(month.bytesUp)) up", bundle: Copy.bundle)
    }

    /// The card's lines as VoiceOver reads them, the way a combined element joins its texts.
    private func spoken(_ lines: [String?]) -> String {
        lines.compactMap { $0 }.joined(separator: ", ")
    }
}

/// This month's data against the limit: a thin ink line on a faint track, like the board, the track
/// showing on the card in both modes (#410). At the limit the line is full, and the words under the
/// card say what that means.
private struct LimitMeter: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.track)
                Rectangle()
                    .fill(Theme.ink)
                    .frame(width: max(3, geometry.size.width * fraction))
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

/// How long the device stays (#525): what's saved under the title, and a menu of the choices, since a
/// saved time isn't one of them. A picked time is saved at once.
struct KeepMenu: View {
    let expires: Date?
    let now: Date
    let id: String
    /// In a box of its own, all of which opens the menu, as in Add a device. A list's row does without.
    var boxed = false
    let keep: (WireGuardSetup.KeepLength) -> Void

    var body: some View {
        Menu {
            ForEach(WireGuardSetup.KeepLength.allCases, id: \.self) { length in
                if length == .always {
                    // A toggle for the checkmark: the only choice that can be told to be the one saved.
                    Toggle(length.title, isOn: Binding(get: { expires == nil }, set: { _ in keep(length) }))
                } else {
                    Button(length.menuTitle(from: now, calendar: .current)) { keep(length) }
                }
            }
        } label: {
            if boxed {
                row
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Theme.box)
                    .contentShape(.rect)
            } else {
                row
            }
        }
        .foregroundStyle(Theme.ink)
        .accessibilityIdentifier(id)
    }

    private var row: some View {
        DashLabel(Copy.keepDevice, note: expires.map { String(localized: "Until \(Format.until($0, now: now, calendar: .current))", bundle: Copy.bundle) }
                  ?? WireGuardSetup.KeepLength.always.title)
            // A menu's label centres its wrapped lines.
            .multilineTextAlignment(.leading)
            .rowMark(.menu)
    }
}

/// Under the status: Pause, outlined in ink, which asks how long as Do Not Disturb does (#312), or
/// Resume once it's paused, filled in ink since it's the main action then. Both sit in the same place.
/// `id` is "device" or "proxy": `<id>.pause` and `<id>.resume`.
struct PauseSection: View {
    let paused: Bool
    let id: String
    let footer: String
    let pause: (WireGuardSetup.PauseLength) -> Void
    let resume: () -> Void

    var body: some View {
        if paused {
            Section {
                Button(action: resume) {
                    Text("Resume")
                        .font(.headline)
                        .foregroundStyle(Theme.paper)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Theme.ink, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(id).resume")
            }
            .paperRow()
            .listRowInsets(EdgeInsets())
        } else {
            Section {
                Menu {
                    // The last one is the pause it always was.
                    ForEach(WireGuardSetup.PauseLength.allCases, id: \.self) { length in
                        Button(length.title) { pause(length) }
                    }
                } label: {
                    // The whole row opens it, as the button it replaced did.
                    InkOutline(title: String(localized: "Pause", bundle: Copy.bundle))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("\(id).pause")
            } footer: {
                Text(footer)
                    .foregroundStyle(Theme.secondary)
            }
            .paperRow()
        }
    }
}

/// A choice in a device's Data limit menu, and the proxy's.
enum LimitPick: Hashable {
    case preset(UInt64?)
    case other

    /// The menu's choices, with a typed amount `limit` is, then Other amount.
    static func picks(_ limit: UInt64?) -> [LimitPick] {
        var picks = DataLimit.choices.map(LimitPick.preset)
        if let limit, !DataLimit.choices.contains(limit) { picks.append(.preset(limit)) }
        return picks + [.other]
    }
}

/// The questions around a Data limit: the amount typed under Other, and before a limit that pauses
/// it at once, whether to (L1). One per screen, kept by the screen and shown by `dataLimitQuestions`.
struct LimitQuestions {
    /// Other amount was picked: the alert asks for GB.
    var typing = false
    var typed = ""
    /// A limit that would pause it now, until it's confirmed or cancelled.
    var confirming: UInt64?
}

/// A device's or the proxy's Data limit, as one: the menu, and what it asks before a limit counts.
struct DataLimitChoice {
    let name: String
    let limit: UInt64?
    let paused: WireGuardSetup.Pause?
    let used: UInt64
    let resets: String
    /// The limit on everything through Tether (#512), with no name and nothing to pause.
    var total = false
    let set: (UInt64?) -> Void

    var title: String { total ? Copy.totalLimit : Copy.dataLimit }

    /// What to ask before a limit that lets nothing more through at once.
    func question(_ new: UInt64) -> (title: String, message: String, confirm: String) {
        if total {
            let question = LimitRules.TotalQuestion(used: used, limit: new, resets: resets)
            return (question.title, question.message, LimitRules.TotalQuestion.confirm)
        }
        let question = LimitRules.PausesNowQuestion(name: name, used: used, limit: new, resets: resets)
        return (question.title, question.message, LimitRules.PausesNowQuestion.confirm)
    }

    /// A picked or typed limit: set at once, or asked about first when it would pause it now (L1).
    func choose(_ new: UInt64?, _ questions: inout LimitQuestions) {
        if let new, LimitRules.pausesNow(new, current: limit, used: used, paused: paused) {
            questions.confirming = new
        } else {
            set(new)
        }
    }
}

/// The Data limit menu: None, 5, 10, 20, 50 GB, a typed amount it has, and Other amount.
struct DataLimitPicker: View {
    let choice: DataLimitChoice
    @Binding var questions: LimitQuestions
    let id: String

    var body: some View {
        Picker(selection: Binding(get: { LimitPick.preset(choice.limit) }, set: { pick in
            switch pick {
            case let .preset(limit): choice.choose(limit, &questions)
            case .other:
                questions.typed = ""
                questions.typing = true
            }
        })) {
            ForEach(LimitPick.picks(choice.limit), id: \.self) { pick in
                switch pick {
                case let .preset(limit): Text(DataLimit.label(limit)).tag(pick)
                case .other: Text("Other amount").tag(pick)
                }
            }
        } label: {
            DashLabel(choice.title)
        }
        .pickerStyle(.menu)
        .tint(Theme.secondary)
        .accessibilityIdentifier(id)
    }
}

extension View {
    /// The alert that asks for a typed amount, and the one before a limit that pauses it at once
    /// (L1). On the list, not on the menu's row, where a List can drop them.
    func dataLimitQuestions(_ questions: Binding<LimitQuestions>, _ choice: DataLimitChoice) -> some View {
        alert(choice.title, isPresented: questions.typing) {
            TextField("GB", text: questions.typed)
                .keyboardType(.decimalPad)
            Button("Set") {
                if let bytes = DataLimit.bytes(typedGB: questions.wrappedValue.typed) { choice.choose(bytes, &questions.wrappedValue) }
            }
            // Nothing to set until it's an amount, rather than closing as if it were.
            .disabled(DataLimit.bytes(typedGB: questions.wrappedValue.typed) == nil)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Per month, both ways, in GB.")
        }
        .alert(questions.wrappedValue.confirming.map { choice.question($0).title } ?? "", isPresented: Binding(get: { questions.wrappedValue.confirming != nil },
                                      set: { if !$0 { questions.wrappedValue.confirming = nil } }),
        presenting: questions.wrappedValue.confirming) { limit in
            Button(choice.question(limit).confirm, role: .destructive) { choice.set(limit) }
            Button("Cancel", role: .cancel) {}
        } message: { limit in
            Text(choice.question(limit).message)
        }
    }
}
