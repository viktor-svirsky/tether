import CoreText
import SwiftUI
import UIKit

// The paper and ink pieces Settings, Diagnostics and the device and proxy screens share (#349).
// They could move into Theme.swift once the other screens settle on the same ones.

/// The dash in front of a row's title, drawn as a line the size and place of the body font's "–",
/// at the text size and with Bold Text as set. As a Text it stayed in the accessibility tree on iOS 27
/// despite `accessibilityHidden`: a switch put it in its label ("–, Only share through a VPN"), and
/// the contrast audit judged the thin line as text. `space` adds the space that followed it in "– iPad".
struct DashMark: View {
    var space = false
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.legibilityWeight) private var weight

    var body: some View {
        let dash = Dash(size: size, bold: weight == .bold)
        Rectangle()
            .fill(Theme.secondary)
            .frame(width: dash.glyph.width, height: dash.glyph.height)
            .padding(.leading, dash.glyph.minX)
            .frame(width: dash.advance + (space ? dash.space : 0), alignment: .leading)
            // The baseline is the line's bottom plus its height above it.
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + dash.glyph.minY }
            .accessibilityHidden(true)
    }

    /// The "–" of the body font, read from the font: where its line sits from the baseline, and the
    /// advances of it and of a space.
    private struct Dash {
        let glyph: CGRect
        let advance: CGFloat
        let space: CGFloat

        @MainActor init(size: DynamicTypeSize, bold: Bool) {
            let traits = UITraitCollection {
                $0.preferredContentSizeCategory = UIContentSizeCategory(size)
                $0.legibilityWeight = bold ? .bold : .regular
            }
            let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits) as CTFont
            func measure(_ character: String) -> (CGRect, CGFloat) {
                var unit = Array(character.utf16), glyph = CGGlyph(), rect = CGRect.zero, advance = CGSize.zero
                CTFontGetGlyphsForCharacters(font, &unit, &glyph, 1)
                CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, &rect, 1)
                CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
                return (rect, advance.width)
            }
            let dash = measure("–")
            glyph = dash.0
            advance = dash.1
            space = measure(" ").1
        }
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
            .tracking(Copy.letterSpacing(-1.2))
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

/// A setting picked from a menu, its name beside the choice. At accessibility text sizes the choice
/// goes under the name: beside it there's no room, and on a small iPhone the name was drawn over the
/// heading above.
struct SettingsMenu<Value: Hashable, Choices: View>: View {
    let title: String
    var note: String?
    @Binding var selection: Value
    /// The words of the choice, for the button at accessibility sizes.
    let value: String
    @ViewBuilder let choices: Choices
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            // The name is part of the button, so a tap anywhere in the row opens the menu.
            Menu {
                Picker(title, selection: $selection) { choices }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    DashLabel(title, note: note)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack {
                        Text(value)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.up.chevron.down").accessibilityHidden(true)
                    }
                    .foregroundStyle(Theme.secondary)
                    .frame(minHeight: 44)
                }
                .multilineTextAlignment(.leading) // a button's label centres its lines
                .contentShape(.rect)
            }
            .accessibilityLabel(note.map { "\(title), \($0)" } ?? title)
            .accessibilityValue(value)
        } else {
            Picker(selection: $selection) { choices } label: {
                DashLabel(title, note: note)
            }
            .pickerStyle(.menu)
            .tint(Theme.secondary)
        }
    }
}

/// What a row opens, shown by a quiet mark at its end (#411): another page, a sheet, a web page, the
/// share sheet or a menu. A row that only shows a value, or changes something in place, has none.
enum RowMark {
    case page, sheet, link, share, menu

    var symbol: String {
        switch self {
        case .page: "chevron.right"
        case .sheet: "chevron.up"
        case .link: "arrow.up.right"
        case .share: "square.and.arrow.up"
        case .menu: "chevron.up.chevron.down"
        }
    }
}

/// The mark itself: small, in the secondary colour, and skipped by VoiceOver, which says the row is
/// a button and its hint or the screen that opens says the rest.
struct RowMarkView: View {
    let mark: RowMark

    var body: some View {
        Image(systemName: mark.symbol)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Theme.secondary)
            .accessibilityHidden(true)
    }
}

extension View {
    /// The row's content across the row, with `mark` at its end.
    func rowMark(_ mark: RowMark) -> some View {
        HStack(spacing: 8) {
            self.frame(maxWidth: .infinity, alignment: .leading)
            RowMarkView(mark: mark)
        }
        .contentShape(.rect)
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
    /// The bar of a paper screen: no visible title (the list's `PaperTitle` shows it), on `paperBar`.
    /// `navigationTitle` still names the screen for VoiceOver and the UI tests.
    func paperNavigationBar(_ title: String) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                }
            }
            .paperBar()
    }

    /// A navigation bar of plain paper, without the dots, so what scrolls under it never shows through:
    /// a see-through bar showed what scrolled under it blurred behind the bar (#404, #415).
    func paperBar() -> some View {
        toolbarBackground(Theme.paper, for: .navigationBar)
            .toolbarBackgroundVisibility(.visible, for: .navigationBar)
    }
}
