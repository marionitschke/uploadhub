import SwiftUI

@main
struct UploadHubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    init() {
        Darcula.prepare()
    }

    var body: some Scene {
        Window("UploadHub", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 960, minHeight: 640)
                .darculaWindow()
        }
        .defaultSize(width: 1200, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Videos hinzufügen …") {
                    model.pane = .videos
                    model.chooseVideos()
                }
                .keyboardShortcut("o")
            }
            CommandMenu("Uploads") {
                Button("Google-Konto") { model.pane = .account }
                    .keyboardShortcut("1")
                Button("Vorlage") { model.pane = .template }
                    .keyboardShortcut("2")
                Button("Videos") { model.pane = .videos }
                    .keyboardShortcut("3")
                Button("Kanal-Videos") { model.pane = .channel }
                    .keyboardShortcut("4")
                Divider()
                Button("Alle hochladen") { model.startAll() }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                    .disabled(model.startable.isEmpty || model.targetAccount == nil)
                Button("Alle fortsetzen") { model.resumeAll() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!model.canResumeAll)
                Button("Alle anhalten") { model.pauseAll() }
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                    .disabled(!model.canPauseAll)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        Darcula.applyAppearance()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Without an Xcode project the app would not start as a regular foreground app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        #if SNAPSHOT
        // Snapshot build only (build.sh never sets SNAPSHOT): renders the windows to PNG.
        Snapshot.start()
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// An interrupted upload continues on the next launch, but ask anyway.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppModel.shared.isUploading else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Ein Upload läuft noch"
        alert.informativeText = "Beim Beenden wird er unterbrochen und beim nächsten Start an derselben Stelle fortgesetzt."
        alert.addButton(withTitle: "Weiterlaufen lassen")
        alert.addButton(withTitle: "Beenden")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.prepareForQuit()
    }
}
