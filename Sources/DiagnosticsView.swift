import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Settings > Diagnostics (#256): the server's counters, read each second, see `Diagnostics`. A tap
/// on a row, or Copy in its menu, copies its value, and Copy all copies every row with what this
/// build, iOS and iPhone are (L5), with addresses shortened as in the shared log (#425). Each copy
/// says so the same way as the other screens (L4).
struct DiagnosticsView: View {
    @ObservedObject var model: Model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied: Date?
    /// The Copied capsule's line of text, which grows with the text size. The room under the list
    /// for the capsule is that line plus its padding, 52 points, which stays the same.
    @ScaledMetric(relativeTo: .subheadline) private var copiedLine: CGFloat = 20

    var body: some View {
        // The counters change at most once a second, here. Each value animates only when it changed.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let sections = Diagnostics.sections(model.serverDiagnostics, sharing: model.sharing)
            // What's copied is English, whatever the screen says.
            let english = Diagnostics.english(model.serverDiagnostics, sharing: model.sharing)
            let rows = english.flatMap(\.rows)
            List {
                PaperTitle(String(localized: "Diagnostics", bundle: Copy.bundle))
                Section {
                    Button { copy(Diagnostics.all(english, header: Model.logHeader)) } label: {
                        DashLabel(String(localized: "Copy all", bundle: Copy.bundle))
                    }
                    .foregroundStyle(Theme.ink)
                    .accessibilityHint("Copies every row, for a bug report")
                    .accessibilityIdentifier("diagnostics.copyAll")
                }
                .paperRow()
                ForEach(sections) { section in
                    Section {
                        ForEach(section.rows) { shown in row(shown, copies: rows.first { $0.id == shown.id }?.value ?? shown.value) }
                    } header: {
                        PaperHeader(title: section.title)
                    } footer: {
                        // Not behind an (i): when not sharing, this says why every count is 0.
                        if !section.footer.isEmpty {
                            Text(section.footer)
                                .font(.footnote)
                                .foregroundStyle(Theme.secondary)
                                .accessibilityIdentifier("diagnostics.\(section.id)Footer")
                        }
                    }
                    .paperRow()
                }
            }
            .listStyle(.grouped)
            .listSectionSpacing(.compact)
            .copiedToast($copied, id: "diagnostics.copied")
            .paperList()
            // Room under the last row, so "Copied" doesn't cover it.
            .contentMargins(.bottom, 52 + copiedLine, for: .scrollContent)
        }
        .paperNavigationBar(String(localized: "Diagnostics", bundle: Copy.bundle))
    }

    /// Redacted, on this iPhone only, and gone after `Diagnostics.copyLasts` (#425).
    private func copy(_ text: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: Diagnostics.forCopy(text)]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(Diagnostics.copyLasts)])
        // The toast announces each copy, and a copy while it shows starts its time again.
        withAnimation(PaperMotion.change) { copied = Date() }
    }

    private func row(_ row: Diagnostics.Row, copies value: String) -> some View {
        Button { copy(value) } label: {
            if row.wide {
                VStack(alignment: .leading, spacing: 2) {
                    DashLabel(row.title)
                    // Breaks after each ":", so the largest text doesn't split an address mid-number.
                    AddressText(row.value)
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondary)
                }
            } else {
                LabeledContent {
                    // The digits roll to the new count, and only when it changed: the animation adds
                    // no redraw of its own. With Reduce Motion they fade.
                    Text(row.value)
                        .foregroundStyle(Theme.secondary)
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .opacity : .numericText())
                        .animation(PaperMotion.change, value: row.value)
                } label: {
                    DashLabel(row.title)
                }
            }
        }
        // A row, not a link: the title in ink.
        .foregroundStyle(Theme.ink)
        // A long press has Copy too, the way iOS copies elsewhere.
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { copy(value) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Copies the value")
        .accessibilityIdentifier("diagnostics.\(row.id)")
    }
}
