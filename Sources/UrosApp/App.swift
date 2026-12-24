import AppKit
import UrosCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched with `swift run` (no bundle): get a Dock icon and focus.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
        AppModel.shared.watchForMeetings()
    }

    /// "Open With › Uros" in Finder, or files dropped on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in AppModel.shared.importFiles(urls) }
    }

    /// Finish and save an in-progress recording instead of leaving an orphaned file.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if AppModel.shared.isRecording { AppModel.shared.toggleRecording() }
            AppModel.shared.finishOpenEdit()
        }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct UrosApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = AppModel.shared

    var body: some Scene {
        Window("Uros", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.settings)
                .environmentObject(model.player)
                .frame(minWidth: 860, minHeight: 540)
        }
        .commands { AppCommands(model: model, player: model.player) }

        Settings {
            SettingsView()
                .environmentObject(model)
                .environmentObject(model.settings)
        }

        MenuBarExtra {
            MenuBarContent().environmentObject(model)
        } label: {
            Image(systemName: model.isRecording ? "record.circle.fill" : "waveform")
                .accessibilityLabel(model.isRecording ? "Uros, recording" : "Uros")
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(model.isRecording ? "Stop Recording" : "New Recording") { model.toggleRecording() }
        if let offer = model.meetingOffer, !model.isRecording {
            Button("Record \(offer.appName)") { model.recordMeetingOffer() }
            Button("Not Now") { model.dismissMeetingOffer() }
        }
        if model.settings.voiceShortcutEnabled {
            Text("Dictate anywhere: \(GlobalHotKey.displayString)")
        }
        if model.isProcessing {
            Text(model.progressText)
        }
        Divider()
        Button("Open Uros") {
            openWindow(id: "main")
            NSApplication.shared.activate()
        }
        Divider()
        Button("Quit Uros") { NSApplication.shared.terminate(nil) }
    }
}

struct AppCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject var player: AudioPlayer
    @AppStorage("textSize") private var textSize: Double = 14

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(model.isRecording ? "Stop Recording" : "New Recording") { model.toggleRecording() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("New Note") { model.newNote() }
                .keyboardShortcut("n")
            Button("Add Files…") { model.showImporter = true }
                .keyboardShortcut("o")
            Button("Add YouTube Link…") { model.showAddLink = true }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Divider()
            Button("Open Quickly…") { model.showQuickOpen = true }
                .keyboardShortcut("o", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .saveItem) {
            Button("Export as Markdown…") { model.exportSelected() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(model.selected?.summary == nil)
            Button("Rename…") { model.pendingRename = model.selection }
                .disabled(model.selection == nil)
            Button("Edit Text") { if let id = model.selection { model.beginEdit(id) } }
                .keyboardShortcut("e")
                .disabled(model.selected.map { $0.summary == nil || $0.deletedAt != nil || $0.status != .ready } ?? true)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy Summary") { model.copySummary() }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(model.selected?.summary == nil)
            Button(model.selected?.noteKind != nil ? "Show as Meeting Summary" : "Show as Note") {
                if let r = model.selected { model.setSummaryStyle(r.noteKind != nil ? .meeting : .note, for: r.id) }
            }
            .disabled(model.selected.map { $0.isDocument || $0.transcript?.text.isEmpty != false
                || !($0.status == .ready || $0.status == .failed) } ?? true)
            Button("Move to Recently Deleted") { if let id = model.selection { model.delete(id) } }
                .disabled(model.selected.map { $0.deletedAt != nil } ?? true)
        }
        CommandMenu("Playback") {
            Button(player.isPlaying ? "Pause" : "Play") { player.toggle() }
                .keyboardShortcut("k", modifiers: [.command])
                .disabled(!player.isAvailable)
            Button("Back 10 Seconds") { player.skip(-10) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(!player.isAvailable)
            Button("Forward 10 Seconds") { player.skip(10) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(!player.isAvailable)
        }
        CommandGroup(after: .toolbar) {
            Button("Make Text Bigger") { textSize = min(textSize + 1, 28) }
                .keyboardShortcut("+")
            Button("Make Text Smaller") { textSize = max(textSize - 1, 10) }
                .keyboardShortcut("-")
            Button("Actual Size") { textSize = 14 }
                .keyboardShortcut("0")
            Divider()
        }
    }
}
