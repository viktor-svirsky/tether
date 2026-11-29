import SwiftUI

// The paper and ink pieces Settings, Diagnostics and the device and proxy screens share (#349).
// They could move into Theme.swift once the other screens settle on the same ones.

/// The dash in front of a row's title, drawn as a line the size and place of SF Pro's "–". As a
/// Text it stayed in the accessibility tree on iOS 27 despite `accessibilityHidden`: a switch put
/// it in its label ("–, Only share through a VPN"), and the contrast audit judged the thin line as
/// text. `space` adds the width of the space that followed it in "– iPad".
struct DashMark: View {
    var space = false
    /// The body text size, as Dynamic Type scales it. The measures are fractions of it, taken from
    /// the "–" at 17 points: 8.7 wide in a 9.7 advance, 1.5 thick, its middle 4.7 above the baseline.
    @ScaledMetric(relativeTo: .body) private var em: CGFloat = 17

    var body: some View {
        Rectangle()
            .fill(Theme.secondary)
            .frame(width: em * 0.51, height: em * 0.088)
            .frame(width: em * 0.57, alignment: .center)
            .padding(.trailing, space ? em * 0.25 : 0)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + em * 0.23 }
            .accessibilityHidden(true)
    }
}

/// A screen's large light title, the first row of its list. The navigation bar keeps the same title
/// for VoiceOver's screen change and the UI tests, but doesn't show it (see `paperNavigationBar`).
struct PaperTitle: View {
    let title: String
    /// 52 points at the default text size, and larger with Dynamic Type.
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 52

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(size: size, weight: .light))
            .tracking(-1.2)
            .foregroundStyle(Theme.ink)
            // One word: at the largest text sizes it shrinks to fit, rather than break inside the word.
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            .accessibilityAddTraits(.isHeader)
            .listRowInsets(EdgeInsets(top: 12, leading: 20, bottom: 8, trailing: 20))
            .paperRow()
    }
}

/// A row's title after a dash in the secondary colour, and with `note`, a short line under the title
/// that says what the setting does. VoiceOver and the UI tests read the title, then the note.
struct DashLabel: View {
    let title: String
    var note: String?

    init(_ title: String, note: String? = nil) {
        self.title = title
        self.note = note
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            DashMark()
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(Theme.ink)
                if let note {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A section's title in ink, as text the UI tests find as written, with an (i) when the section
/// has help behind it.
struct PaperHeader: View {
    let title: String
    var help: Binding<Bool>?
    /// For the (i): `<id>.info`.
    var id: String = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let help {
                Button {
                    withAnimation(PaperMotion.change(reduceMotion: reduceMotion)) { help.wrappedValue.toggle() }
                } label: {
                    Image(systemName: help.wrappedValue ? "info.circle.fill" : "info.circle")
                        .font(.body)
                        .foregroundStyle(Theme.ink)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("About \(title)")
                .accessibilityValue(help.wrappedValue ? "Shown" : "Hidden")
                .accessibilityIdentifier("\(id).info")
            }
        }
        .textCase(nil)
        .padding(.top, 8)
    }
}

/// Help text in the secondary colour, shown under a section's title once its (i) is tapped.
struct PaperHelp: View {
    let text: String
    let id: String

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
            .paperRow()
    }
}

/// The one ease every change on these screens uses. A List animates its own rows coming and going
/// and ignores a row's `.transition`, so with Reduce Motion rows come and go at once instead.
enum PaperMotion {
    static let change: Animation = .easeInOut(duration: 0.25)

    static func change(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : change
    }
}

extension View {
    /// The bar of a paper screen: no visible title (the list's `PaperTitle` shows it) and no bar
    /// background, so the paper and its dots run up to the top. `navigationTitle` still names the
    /// screen for VoiceOver and the UI tests.
    func paperNavigationBar(_ title: String) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
    }
}
