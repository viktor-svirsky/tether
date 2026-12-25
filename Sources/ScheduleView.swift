import SwiftUI

/// Under Pause on a device's screen and the proxy's: when it pauses itself (#347), or Off. The row
/// opens its sheet.
struct ScheduleSection: View {
    @ObservedObject var model: Model
    let schedule: WireGuardSetup.Schedule?
    /// "device" or "proxy": `<id>.schedule`.
    let id: String
    let save: (WireGuardSetup.Schedule?) -> Void
    @State private var editing = false

    var body: some View {
        Section {
            Button { editing = true } label: {
                DashLabel(Copy.scheduleTitle, note: schedule?.summary() ?? String(localized: "Off", bundle: Copy.bundle))
                    .rowMark(.sheet)
            }
            .foregroundStyle(Theme.ink)
            .accessibilityIdentifier("\(id).schedule")
            .sheet(isPresented: $editing) { ScheduleSheet(schedule: schedule, save: save) }
        }
        .paperRow()
        // A backup tapped in Files or Mail opens Settings from Home (#383), as Add a device closes.
        .onChange(of: model.openedBackup?.id) { if model.openedBackup != nil { editing = false } }
    }
}

/// Picks a schedule: on or off, the two times and the days, saved together by the checkmark, so
/// nothing pauses or resumes while a wheel still turns. A new one starts as every night, 10 PM to 7.
struct ScheduleSheet: View {
    let save: (WireGuardSetup.Schedule?) -> Void
    @State private var on: Bool
    @State private var days: Set<Int>
    @State private var from: Date
    @State private var to: Date
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let calendar = Calendar.current

    init(schedule: WireGuardSetup.Schedule?, save: @escaping (WireGuardSetup.Schedule?) -> Void) {
        self.save = save
        _on = State(initialValue: schedule != nil)
        _days = State(initialValue: schedule?.days ?? Set(1...7))
        _from = State(initialValue: WireGuardSetup.Schedule.date(schedule?.start ?? 22 * 60, calendar: .current))
        _to = State(initialValue: WireGuardSetup.Schedule.date(schedule?.end ?? 7 * 60, calendar: .current))
    }

    private var picked: WireGuardSetup.Schedule {
        WireGuardSetup.Schedule(days: days, start: WireGuardSetup.Schedule.minutes(from, calendar: calendar),
                                end: WireGuardSetup.Schedule.minutes(to, calendar: calendar))
    }

    /// Why what's picked can't be saved, nil when it can.
    private var problem: String? {
        guard on, !picked.isValid else { return nil }
        return days.isEmpty ? String(localized: "Pick at least one day.", bundle: Copy.bundle)
            : String(localized: "The start and end times can't be the same.", bundle: Copy.bundle)
    }

    var body: some View {
        NavigationStack {
            List {
                PaperTitle(Copy.scheduleTitle)
                Section {
                    Toggle(isOn: $on) { DashLabel(String(localized: "Pause on a schedule", bundle: Copy.bundle)) }
                        .toggleStyle(.ink)
                        .accessibilityIdentifier("schedule.on")
                }
                .paperRow()
                if on {
                    Section {
                        time(String(localized: "From", bundle: Copy.bundle), $from, id: "schedule.from")
                        time(String(localized: "To", bundle: Copy.bundle), $to, id: "schedule.to")
                    } footer: {
                        // Under the times when they're the trouble, else under the days.
                        if !days.isEmpty { warning }
                    }
                    .paperRow()
                    Section {
                        ForEach(WireGuardSetup.Schedule.weekOrder(calendar), id: \.self) { day in
                            Toggle(isOn: Binding { days.contains(day) } set: { picked in
                                if picked { days.insert(day) } else { days.remove(day) }
                            }) {
                                DashLabel(WireGuardSetup.Schedule.name(of: day, calendar: calendar))
                            }
                            .toggleStyle(.ink)
                            .accessibilityIdentifier("schedule.day.\(day)")
                        }
                    } header: {
                        PaperHeader(title: String(localized: "Days", bundle: Copy.bundle))
                    } footer: {
                        if days.isEmpty { warning }
                    }
                    .paperRow()
                }
                // Last, so the times come right under the switch at large text sizes too.
                Section {} footer: {
                    Text("Tether pauses it between these times on the days you pick. If the end is earlier than the start, it ends the next day. If you resume it, it stays on until the next time. Times follow the iPhone's clock and time zone. The schedule takes effect within about 15 seconds, only while Tether is running.")
                        .foregroundStyle(Theme.secondary)
                        .accessibilityIdentifier("schedule.help")
                }
            }
            .listStyle(.grouped)
            .listSectionSpacing(.compact)
            .paperList()
            .tint(Theme.ink)
            .animation(PaperMotion.change(reduceMotion: reduceMotion), value: on)
            .paperNavigationBar(Copy.scheduleTitle)
            // The system's buttons: a tinted text button fails contrast on the glass.
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                        .accessibilityIdentifier("schedule.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) {
                        save(on ? picked : nil)
                        dismiss()
                    }
                    .disabled(problem != nil)
                    .accessibilityIdentifier("schedule.save")
                }
            }
        }
    }

    private func time(_ title: String, _ date: Binding<Date>, id: String) -> some View {
        DatePicker(selection: date, displayedComponents: .hourAndMinute) { DashLabel(title) }
            .accessibilityIdentifier(id)
    }

    @ViewBuilder private var warning: some View {
        if let problem {
            WarningLabel(problem)
                .accessibilityIdentifier("schedule.problem")
        }
    }
}
