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
                    Section("Pair with your Pixel") { Text("Open Photo Bridge on the Pixel, then scan the code on its screen with this iPhone's Camera app.") }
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
            .toolbar { NavigationLink { SettingsScreen() } label: { Label("Settings", systemImage: "gearshape") } }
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
