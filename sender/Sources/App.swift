import AppIntents
import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Engine.shared.start()
        return true
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        Engine.shared.backgroundCompletion[identifier] = completionHandler
    }
}

@main struct PhotoBridgeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup { MainScreen().environmentObject(Engine.shared).onOpenURL { Engine.shared.pair($0) } }
            .onChange(of: phase) { _, now in
                if now == .active { Task { await Engine.shared.run("app opened") } }
                if now == .background { Engine.shared.schedule() }
            }
    }
}

struct MainScreen: View {
    @EnvironmentObject private var engine: Engine

    var body: some View {
        NavigationStack {
            List {
                if engine.pairing == nil {
                    if let problem = engine.problem, problem != "Not paired with the Pixel yet." { Section { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) } }
                    if engine.joining { Section { HStack { Text("Connecting"); Spacer(); ProgressView() } } }
                    Section("Connect") { Text("Open the invitation you were sent. If this is the owner's iPhone, scan the code on the Pixel with the Camera app instead.") }
                } else if engine.pairing?.family == true {
                    FamilyStatus()
                } else {
                    if let problem = engine.problem { Section { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) } }
                    Section {
                        LabeledContent("Last item on the Pixel") { if let date = engine.lastReceived { Text(date, format: .relative(presentation: .named)) } else { Text("None yet") } }
                        LabeledContent("Waiting", value: engine.waiting, format: .number)
                        if engine.older > 0 { LabeledContent("Older photos and videos", value: engine.older, format: .number) }
                        NavigationLink { FailedScreen() } label: { LabeledContent("Failed", value: engine.failed.count, format: .number) }.disabled(engine.failed.isEmpty)
                    } footer: { Text("Items on the Pixel are backed up by Google Photos next. Photo Bridge cannot see when that is done.") }
                    Section("Pixel") {
                        Text(pixelState)
                        if let s = engine.status {
                            if let warning = s.warning { Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                            if let hold = s.batchHold, engine.older > 0 { Text("Older photos are waiting. \(hold).") }
                            if let missing = s.missing, missing > 0 { LabeledContent("Removed another way", value: missing, format: .number) }
                            LabeledContent("Free space", value: Int64(s.free).formatted(.byteCount(style: .file)))
                            LabeledContent("Battery", value: "\(s.battery)%, \(Int(s.celsius.rounded())) °C")
                        }
                    }
                    Section {
                        Button { Task { await engine.run("Back up now") } } label: { HStack { Text("Back up now"); Spacer(); if engine.working { ProgressView() } } }.disabled(engine.working)
                    }
                }
            }
            .navigationTitle("Photo Bridge")
            .toolbar { if engine.pairing?.family != true { NavigationLink { SettingsScreen() } label: { Label("Settings", systemImage: "gearshape") } } }
            .refreshable { await engine.run("pulled to refresh") }
        }
    }

    private var pixelState: String {
        switch engine.reachable {
        case nil: "Checking"
        case false?: "Cannot be reached"
        case true?: engine.status.map { $0.accepting ? "Ready to receive" : "Paused. \($0.reason ?? "")" } ?? "Connected"
        }
    }
}

/// All that a phone of the family shows: whether everything is set up, and that nothing needs doing.
struct FamilyStatus: View {
    @EnvironmentObject private var engine: Engine
    private var checks: [(String, Bool, String)] {
        [("Connected to the Pixel", engine.reachable == true || engine.lastReceived != nil, "Needs Wi-Fi"),
         ("May see all photos", engine.photosAllowed, "Settings > Apps > Photo Bridge > Photos > Full Access"),
         ("May work in the background", UIApplication.shared.backgroundRefreshStatus == .available, "Settings > General > Background App Refresh"),
         ("Starts with the charger", engine.automated, "Set up the charger step in Shortcuts, then connect the charger"),
         ("First photo has arrived", engine.lastReceived != nil, engine.waiting + engine.older > 0 ? "On its way" : "Take a photo")]
    }
    var body: some View {
        let done = checks.allSatisfy(\.1)
        Section {
            Label(done ? "All done" : "Almost ready", systemImage: done ? "checkmark.circle.fill" : "circle.dotted").font(.title2.bold()).foregroundStyle(done ? .green : .primary)
            Text(done ? "Your photos are sent by themselves while the iPhone charges on Wi-Fi. You can close this app." : "Go through the steps below.")
        }
        Section {
            ForEach(checks, id: \.0) { name, ok, hint in
                VStack(alignment: .leading, spacing: 4) {
                    Label(name, systemImage: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? .green : .primary)
                    if !ok { Text(hint).font(.subheadline).foregroundStyle(.secondary) }
                }
            }
        }
        if let problem = engine.problem { Section { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) } }
        Section {
            LabeledContent("Last photo sent") { if let date = engine.lastReceived { Text(date, format: .relative(presentation: .named)) } else { Text("None yet") } }
            LabeledContent("Still to send", value: engine.waiting + engine.older, format: .number)
        } footer: { Text("Sent photos go on to Google Photos from the Pixel. Nothing is ever deleted from this iPhone.") }
        Section { Button { Task { await engine.run("Back up now") } } label: { HStack { Text("Send now"); Spacer(); if engine.working { ProgressView() } } }.disabled(engine.working) }
    }
}

/// The owner's overview of everyone's phones, and the way to add one.
struct FamilyScreen: View {
    @EnvironmentObject private var engine: Engine
    @State private var all: [Engine.Relative]?
    @State private var failed = false
    @State private var name = ""
    @State private var person = ""
    @State private var refused = false
    @State private var link: URL?
    @State private var leaving: Engine.Relative?

    var body: some View {
        List { phones; if !(engine.people.isEmpty) { adding } }
        .navigationTitle("Family")
        .onChange(of: name) { link = nil; refused = false }.onChange(of: person) { link = nil; refused = false }
        .task { await load() }.refreshable { await load() }
        .confirmationDialog("Remove \(leaving?.name ?? "")?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }), titleVisibility: .visible, presenting: leaving) { r in
            Button("Remove", role: .destructive) { Task { await engine.removeRelative(r.id); await load() } }
        } message: { _ in Text("It can no longer send anything. What it sent stays in Google Photos.") }
    }
    @ViewBuilder private var phones: some View {
        if let all {
            Section {
                if all.isEmpty { Text("No other phones yet") }
                ForEach(all) { r in row(r).swipeActions { Button("Remove") { leaving = r }.tint(.red) } }
            }
        } else if failed { Text("The Pixel did not answer. Pull down to try again.") } else { ProgressView() }
    }
    private func row(_ r: Engine.Relative) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(r.name) (\(r.person))").font(.headline)
            if r.joined {
                Text("Last contact \(Date(timeIntervalSince1970: r.seen / 1000), format: .relative(presentation: .named))")
                Text("\(r.arrived) arrived, \(r.waiting) waiting, \(r.failed) failed")
            } else { Text("Invited, not connected yet") }
            if !r.problem.isEmpty { Label(r.problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        }
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    private var adding: some View {
        Section {
            TextField("Name, such as Anna's iPhone", text: $name)
            Picker("Person", selection: $person) { Text("Choose").tag(""); ForEach(engine.people, id: \.self) { Text($0).tag($0) } }
            if let link { ShareLink("Send the invitation", item: link) } else { Button("Make an invitation") { Task { await invite() } }.disabled(trimmed.isEmpty || person.isEmpty) }
            if refused { Text("The Pixel did not make an invitation. Try again.").foregroundStyle(.orange) }
        } header: { Text("Add a phone") } footer: { Text("The invitation works once and runs out after a day. Send it only to the person it is for.") }
    }
    private func invite() async { link = await engine.invite(trimmed, person); refused = link == nil; await load() }
    private func load() async { let now = await engine.relatives(); if let now { all = now }; failed = now == nil && all == nil }
}

struct FailedScreen: View {
    @EnvironmentObject private var engine: Engine
    var body: some View {
        List(engine.failed, id: \.key) { row in
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name).font(.headline)
                Text(row.created, format: .dateTime.day().month().year().hour().minute()).font(.subheadline).foregroundStyle(.secondary)
                Text(row.reason)
                Button("Retry") { engine.retry(row) }.buttonStyle(.bordered)
            }
        }
        .navigationTitle("Failed")
    }
}

struct SettingsScreen: View {
    @EnvironmentObject private var engine: Engine
    @State private var start = Engine.shared.startDate

    var body: some View {
        Form {
            Section {
                DatePicker("Back up from", selection: $start, in: ...Date.now, displayedComponents: .date)
                if start != engine.startDate { Button("Use this date") { engine.startDate = Calendar.current.startOfDay(for: start); start = engine.startDate; Task { await engine.run("new start date") } } }
            } footer: { Text("Photos and videos taken from this day on are sent, and anything added to the library later.") }
            Section("Limits on this iPhone") {
                Stepper("Prepare up to \(engine.stagingGB) GB", value: Binding(get: { engine.stagingGB }, set: { engine.stagingGB = $0 }), in: 1...20)
                Stepper("Always keep \(engine.keepFreeGB) GB free", value: Binding(get: { engine.keepFreeGB }, set: { engine.keepFreeGB = $0 }), in: 2...50)
            }
            if engine.pairing != nil { Section { NavigationLink("Family") { FamilyScreen() } } }
            Section { LabeledContent("Paired", value: engine.pairing == nil ? "No" : "Yes") } header: { Text("Pixel") } footer: { Text("To pair again, scan the code on the Pixel with the Camera app.") }
            Section { NavigationLink("Log") { ScrollView { Text(engine.readLog()).font(.caption2.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }.navigationTitle("Log") } }
        }
        .navigationTitle("Settings")
    }
}

/// Attach this to a "Charger is connected" automation in Shortcuts.
struct BackUpNow: AppIntent {
    static let title: LocalizedStringResource = "Back up now"
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor func perform() async throws -> some IntentResult {
        let work = Task { await Engine.shared.run("Shortcuts") }
        // iOS gives an action about 30 seconds. What is queued by then keeps sending without the app.
        let limit = Task { try? await Task.sleep(for: .seconds(22)); work.cancel() }
        await work.value
        limit.cancel()
        return .result()
    }
}

struct Shortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: BackUpNow(), phrases: ["Back up now with \(.applicationName)"], shortTitle: "Back up now", systemImageName: "arrow.up.circle")
    }
}
