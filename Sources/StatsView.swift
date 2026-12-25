import SwiftUI
import UIKit

/// The Stats screen (#431): the switch, what's waiting to be sent in words and, behind a switch, the
/// exact JSON of the request under way or the next one, when the last batch went, what's never sent and where it goes.
/// From Settings' What's sent, and from Home's note.
struct StatsView: View {
    @ObservedObject var model: Model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var helpShown = false
    @State private var showData = false
    @State private var copied: Date?
    @ScaledMetric(relativeTo: .subheadline) private var copiedLine: CGFloat = 20

    /// At most this many rows in words, then "and N more".
    static let listed = 20

    var body: some View {
        let stats = model.stats
        let rows = stats.newestFirst
        List {
            PaperTitle(Copy.statsTitle)
            Section {
                Toggle(isOn: Binding { model.statsOn } set: { model.setStatsOn($0) }) {
                    DashLabel(Copy.statsSetting, note: Copy.statsSettingNote)
                }
                .toggleStyle(.ink)
                .accessibilityIdentifier("stats.toggle")
            }
            .paperRow()
            Section {
                if helpShown {
                    PaperHelp(text: Copy.statsWaitingHelp, id: "stats.waitingHelp")
                }
                if !stats.isOn {
                    note(stats.deletePending ? Copy.statsOffDeletePending : Copy.statsOffQueue).accessibilityIdentifier("stats.off")
                } else if rows.isEmpty {
                    note(Copy.statsEmpty).accessibilityIdentifier("stats.empty")
                } else {
                    ForEach(Array(rows.prefix(Self.listed).enumerated()), id: \.offset) { index, row in
                        DashLabel(row.title(now: model.screenNow), note: row.summary)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("stats.row.\(index)")
                    }
                    if rows.count > Self.listed {
                        note(String(localized: "and \(rows.count - Self.listed) more", bundle: Copy.bundle)).accessibilityIdentifier("stats.more")
                    }
                    Toggle(isOn: $showData) { DashLabel(Copy.statsShowData) }
                        .toggleStyle(.ink)
                        .accessibilityIdentifier("stats.showData")
                    if showData {
                        data(stats.nextBody)
                    }
                }
            } header: {
                PaperHeader(title: Copy.statsWaiting, help: $helpShown, id: "stats.waiting")
            }
            .paperRow()
            Section {
                LabeledContent {
                    Text(stats.isOn && stats.lastSent != nil ? String(localized: "\(stats.lastSentRows) rows", bundle: Copy.bundle) : "")
                        .foregroundStyle(Theme.secondary)
                } label: {
                    DashLabel(model.statsLastSent)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("stats.lastSent")
            } header: {
                PaperHeader(title: Copy.statsLastSent)
            }
            .paperRow()
            Section {
                note(Copy.statsNever).accessibilityIdentifier("stats.never")
            } header: {
                PaperHeader(title: Copy.statsNeverSent)
            }
            .paperRow()
            Section {
                note(Copy.statsWhere).accessibilityIdentifier("stats.where")
                if stats.config == nil {
                    note(Copy.statsNowhere).accessibilityIdentifier("stats.nowhere")
                }
            } header: {
                PaperHeader(title: Copy.statsWhereTitle)
            }
            .paperRow()
        }
        .listStyle(.grouped)
        .listSectionSpacing(.compact)
        .paperList()
        .tint(Theme.ink)
        .animation(PaperMotion.change(reduceMotion: reduceMotion), value: showData)
        .animation(PaperMotion.change(reduceMotion: reduceMotion), value: stats.isOn)
        .contentMargins(.bottom, 52 + copiedLine, for: .scrollContent)
        .copiedToast($copied, id: "stats.copied")
        .paperNavigationBar(Copy.statsTitle)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Theme.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The request's body, as sent: selectable, and Copy in its menu.
    private func data(_ json: String) -> some View {
        Text(json)
            .font(Copy.monospaces() ? .footnote.monospaced() : .footnote)
            .foregroundStyle(Theme.ink)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { Theme.box }
            .contextMenu {
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = json
                    withAnimation(PaperMotion.change) { copied = Date() }
                }
            }
            .accessibilityLabel("The data as sent")
            .accessibilityValue(json)
            .accessibilityIdentifier("stats.data")
    }
}

/// The Stats screen as a sheet of its own, from Home's note, with the system's close button.
struct StatsSheet: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            StatsView(model: model)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .close) { dismiss() }
                            .accessibilityIdentifier("stats.done")
                    }
                }
        }
    }
}
