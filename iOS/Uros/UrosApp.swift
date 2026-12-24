import AppIntents
import SwiftUI

@main
struct UrosApp: App {
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.player)
                .environmentObject(model.settings)
                // "Open in Uros" / share sheet from Files, Voice Memos, Mail…
                .onOpenURL { url in
                    if url.isFileURL { model.importFiles([url]) }
                    else if url.host() == "voice-note" { model.tab = .notes; model.startRecording(quick: true) }
                    // uros://youtube?url=<link>, e.g. from a Shortcut in the share sheet.
                    else if url.host() == "youtube",
                            let link = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                                .queryItems?.first(where: { $0.name == "url" })?.value {
                        if !model.addVideoLink(link) { model.errorMessage = "That isn't a link to a YouTube video." }
                    }
                }
                .task { model.applyLaunchArguments() }
        }
    }
}

// MARK: - Siri, Shortcuts, Spotlight and the Action button

struct NewVoiceNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "New Voice Note"
    static let description = IntentDescription("Starts recording a quick voice note. Tap stop when you're done and it becomes a clean written note.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.tab = .notes
        AppModel.shared.startRecording(quick: true)
        return .result()
    }
}

struct NewRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "New Recording"
    static let description = IntentDescription("Starts recording a meeting, lecture or conversation to transcribe and summarize.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.startRecording(quick: false)
        return .result()
    }
}

struct SummarizeVideoIntent: AppIntent {
    static let title: LocalizedStringResource = "Summarize YouTube Video"
    static let description = IntentDescription(
        "Adds a YouTube video to Uros and summarizes it from its captions. Use it in a Shortcut that runs from the share sheet to send videos straight from the YouTube app.")
    static let openAppWhenRun = true

    @Parameter(title: "Video Link")
    var link: URL

    @MainActor
    func perform() async throws -> some IntentResult {
        guard AppModel.shared.addVideoLink(link.absoluteString) else {
            throw $link.needsValueError("That isn't a link to a YouTube video. Which video?")
        }
        return .result()
    }
}

struct UrosShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: NewVoiceNoteIntent(),
            phrases: ["New voice note in \(.applicationName)", "Take a note with \(.applicationName)"],
            shortTitle: "Voice Note", systemImageName: "mic.badge.plus")
        AppShortcut(
            intent: NewRecordingIntent(),
            phrases: ["Start recording in \(.applicationName)", "Record a meeting with \(.applicationName)"],
            shortTitle: "Record Meeting", systemImageName: "waveform")
        AppShortcut(
            intent: SummarizeVideoIntent(),
            phrases: ["Summarize a YouTube video with \(.applicationName)"],
            shortTitle: "Summarize Video", systemImageName: "play.rectangle")
    }
}
