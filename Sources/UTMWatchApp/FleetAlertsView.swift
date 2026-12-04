import AppKit
import SwiftUI
import UTMWatchFleet
import UTMWatchModel
import UTMWatchStore

/// "Macs" or "Alerts", in the fleet window's toolbar. The Alerts side counts what is open now.
struct FleetTabPicker: View {
    @ObservedObject var fleet: FleetController

    var body: some View {
        Picker("Show", selection: $fleet.tab) {
            Text("Macs").tag(FleetController.Tab.macs)
            Text(fleet.openAlertCount > 0 ? "Alerts · \(fleet.openAlertCount) open" : "Alerts").tag(FleetController.Tab.alerts)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }
}

/// Every alert the fleet's Macs raised, and the hub's own, kept on the hub for 90 days: searchable, with one alert's
/// whole story beside the list.
struct FleetAlertsView: View {
    @ObservedObject var fleet: FleetController
    var onSettings: () -> Void

    private enum Col { static let level: CGFloat = 84, began: CGFloat = 128, lasted: CGFloat = 120, phone: CGFloat = 150 }

    private var selected: FleetAlert? { fleet.alertList.first { $0.id == fleet.selectedAlert } }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            filters
            Divider()
            HStack(spacing: 0) {
                list.frame(maxWidth: .infinity)
                Divider()
                details.frame(width: 380)
            }
            .background(Color(nsColor: .textBackgroundColor))
            Divider()
            footer
        }
        .frame(minWidth: 1340, minHeight: 720)
    }

    // MARK: Chrome

    private var toolbar: some View {
        HStack(spacing: 12) {
            Text("Fleet").font(.system(size: 15, weight: .semibold))
            FleetTabPicker(fleet: fleet)
            Spacer(minLength: 8)
            if let error = fleet.alertsError, fleet.alertsLoaded {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(1)
            }
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $fleet.alertSearch.text, prompt: Text("Search title, Mac, VM, finding"))
                    .textFieldStyle(.plain).accessibilityLabel("Search alerts")
                if !fleet.alertSearch.text.isEmpty {
                    Button { fleet.alertSearch.text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel("Clear the search")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.35)))
            .frame(width: 280)
            Button { onSettings() } label: { Image(systemName: "slider.horizontal.3") }
                .help("Settings").accessibilityLabel("Settings")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var filters: some View {
        HStack(spacing: 12) {
            Picker("Level", selection: $fleet.alertSearch.level) {
                Text("All").tag(String?.none); Text("Issues").tag(String?.some("issue")); Text("Risks").tag(String?.some("risk"))
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Picker("Mac", selection: $fleet.alertSearch.host) {
                Text("All Macs").tag(String?.none)
                ForEach(fleet.hosts, id: \.uuid) { Text($0.name).tag(String?.some($0.uuid)) }
            }
            .labelsHidden().fixedSize()
            Picker("Period", selection: $fleet.alertSearch.days) {
                Text("Last 24 hours").tag(1); Text("Last 7 days").tag(7); Text("Last 30 days").tag(30); Text("Last 90 days").tag(90)
            }
            .labelsHidden().fixedSize()
            Spacer()
            if fleet.alertsLoaded { Text(countText).font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit() }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var countText: String {
        let open = fleet.alertList.filter { $0.closed == nil }.count
        let n = fleet.alertList.count
        let more = n >= FleetController.alertListLimit ? " (the newest \(n); narrow the search for older ones)" : ""
        return "\(open) open · \(n) shown" + more
    }

    private var footer: some View {
        HStack {
            Text("The hub keeps ended alerts for 90 days. Click an alert to see what happened and what the phone was told.")
            Spacer()
        }
        .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
        .padding(.horizontal, 20).padding(.vertical, 8)
    }

    // MARK: The list

    private struct Group: Identifiable {
        var id: String
        var alerts: [FleetAlert]
    }

    /// Open alerts first, then one group per day the alert began, newest first.
    private var groups: [Group] {
        var out: [Group] = []
        let open = fleet.alertList.filter { $0.closed == nil }
        if !open.isEmpty { out.append(Group(id: "Open now", alerts: open)) }
        for a in fleet.alertList where a.closed != nil {
            let day = FleetAlertsView.dayName(a.opened)
            if out.last?.id == day { out[out.count - 1].alerts.append(a) } else { out.append(Group(id: day, alerts: [a])) }
        }
        return out
    }

    @ViewBuilder private var list: some View {
        if !fleet.alertsLoaded {
            VStack(spacing: 10) { ProgressView(); Text("Asking the hub…").foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if fleet.alertList.isEmpty {
            Text(emptyText).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(groups) { group in
                            Text(group.id.uppercased()).font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary).kerning(0.4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 5)
                            ForEach(group.alerts, id: \.id) { row($0, inOpenGroup: group.id == "Open now") }
                        }
                    } header: { columnHeads }
                }
                .padding(.bottom, 12)
            }
        }
    }

    private var emptyText: String {
        let s = fleet.alertSearch
        if !s.text.isEmpty || s.level != nil || s.host != nil { return "No alerts match." }
        return "No alerts in this period. Every Mac's alerts are collected here once it runs this version of UTM Watch."
    }

    private var columnHeads: some View {
        HStack(spacing: 0) {
            Text("Level").frame(width: Col.level, alignment: .leading)
            Text("Alert").frame(maxWidth: .infinity, alignment: .leading)
            Text("Began").frame(width: Col.began, alignment: .leading)
            Text("Lasted").frame(width: Col.lasted, alignment: .leading)
            Text("Phone").frame(width: Col.phone, alignment: .leading)
        }
        .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
        .padding(.horizontal, 20).padding(.vertical, 7)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func row(_ a: FleetAlert, inOpenGroup: Bool) -> some View {
        let level = FleetAlertsView.level(a)
        let picked = a.id == fleet.selectedAlert
        return Button { fleet.selectedAlert = a.id } label: {
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    Circle().fill(AlertStyle.color(level)).frame(width: 9, height: 9)
                    Text(level.title)
                }
                .frame(width: Col.level, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(a.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(FleetAlertsView.place(a)).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(inOpenGroup ? FleetAlertsView.dayAndTime(a.opened) : FleetAlertsView.time(a.opened))
                    .frame(width: Col.began, alignment: .leading).monospacedDigit()
                Text(FleetAlertsView.lasted(a)).fontWeight(a.closed == nil ? .semibold : .regular)
                    .foregroundStyle(a.closed == nil ? AlertStyle.color(level) : Color.primary)
                    .frame(width: Col.lasted, alignment: .leading).monospacedDigit()
                Text(FleetAlertsView.phone(a)).foregroundStyle(.secondary).lineLimit(1)
                    .frame(width: Col.phone, alignment: .leading)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 20).padding(.vertical, 8)
            .background(picked ? Color.accentColor.opacity(0.14) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Divider().opacity(0.5) }
        .accessibilityLabel("\(level.title): \(a.title), \(FleetAlertsView.place(a))")
    }

    // MARK: One alert

    @ViewBuilder private var details: some View {
        if let a = selected {
            let level = FleetAlertsView.level(a)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 7) {
                        Circle().fill(AlertStyle.color(level)).frame(width: 10, height: 10)
                        Text("\(level.title) · \(a.closed == nil ? "Open" : "Ended")").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    Text(a.title).font(.system(size: 17, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                        fact("Mac", a.hostName)
                        if let vm = a.vmName ?? a.vmKey { fact("VM", vm) }
                        fact("Began", FleetAlertsView.dayAndTime(a.opened))
                        if let closed = a.closed { fact("Ended", FleetAlertsView.dayAndTime(closed)) }
                        fact(a.closed == nil ? "So far" : "Lasted", AlertStyle.length(max(60_000, (a.closed ?? Date().msSince1970) - a.opened)))
                        fact("Phone", FleetAlertsView.phone(a))
                        if a.origin == "hub" { fact("Raised by", "The hub: only it can tell that a Mac went silent") }
                    }
                    .font(.system(size: 12))
                    block("What happened", a.what)
                    if !a.todo.isEmpty { block("What to do", a.todo) }
                    if let finding = a.finding {
                        block("What the AI agent found", finding)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
                    }
                    let known = fleet.hosts.contains { $0.uuid == a.hostUUID }
                    HStack(spacing: 8) {
                        Button("Show this moment") { fleet.showMoment(of: a) }.buttonStyle(.borderedProminent)
                        Button("Open \(a.hostName)") { fleet.select(a.hostUUID) }
                    }
                    .disabled(!known)
                    .padding(.top, 2)
                    Text("Opens \(a.hostName)'s history at the moment the alert began.").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.5))
        } else {
            Text(fleet.alertList.isEmpty ? "" : "Click an alert to see it here.").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func block(_ heading: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading.uppercased()).font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary).kerning(0.4)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).lineSpacing(2)
        }
    }

    // MARK: Wording

    static func level(_ a: FleetAlert) -> AlertLevel { a.level == "issue" ? .issue : .risk }

    static func place(_ a: FleetAlert) -> String {
        guard let vm = a.vmName ?? (a.subject == "host" ? nil : a.vmKey.map { ($0 as NSString).lastPathComponent }) else { return a.hostName }
        return "\(a.hostName) · \(vm)"
    }

    static func lasted(_ a: FleetAlert) -> String {
        guard let closed = a.closed else { return "Open · \(AlertStyle.length(max(60_000, Date().msSince1970 - a.opened)))" }
        return AlertStyle.length(max(60_000, closed - a.opened))
    }

    /// What reached the phone about it.
    static func phone(_ a: FleetAlert) -> String {
        switch a.pushState {
        case "sent": return "Pushed"
        case "ended": return "Pushed, and its end"
        case "summary": return "In a summary push"
        case "local": return "Pushed by the Mac"
        case "skipped": return "Not pushed"
        default: return "—"
        }
    }

    private static let timeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
    private static let dayFormat: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEEdMMMM"); return f }()
    private static let shortDayFormat: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEdMMM"); return f }()

    static func time(_ ms: Int64) -> String { timeFormat.string(from: Date(ms: ms)) }

    static func dayName(_ ms: Int64) -> String {
        let d = Date(ms: ms), cal = Calendar.current
        if cal.isDateInToday(d) { return "Today" }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        return dayFormat.string(from: d)
    }

    static func dayAndTime(_ ms: Int64) -> String {
        let d = Date(ms: ms), cal = Calendar.current
        let day = cal.isDateInToday(d) ? "Today" : cal.isDateInYesterday(d) ? "Yesterday" : shortDayFormat.string(from: d)
        return "\(day) \(time(ms))"
    }
}
