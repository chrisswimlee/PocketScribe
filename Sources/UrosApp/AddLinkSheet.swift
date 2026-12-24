import AppKit
import UrosCore
import SwiftUI
import UniformTypeIdentifiers

/// Paste a YouTube link to summarize the video. Opens with the link already filled in
/// when one is on the clipboard.
struct AddLinkSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var videoID: String? { YouTubeLink.firstVideoID(in: text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Summarize a YouTube Video", systemImage: "play.rectangle").font(.headline)
            TextField("youtube.com/watch?v=…", text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 420)
                .onSubmit(add)
            Text(hint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(videoID == nil)
            }
        }
        .padding(20)
        .onAppear {
            if let copied = NSPasteboard.general.string(forType: .string), YouTubeLink.firstVideoID(in: copied) != nil {
                text = copied.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private var hint: String {
        if !text.isEmpty, videoID == nil { return "That isn't a link to a YouTube video." }
        var s = "Uros reads the video's captions and summarizes them on this Mac."
        if YouTubeAudio.isAvailable {
            s += " Videos without captions are downloaded with yt-dlp and transcribed here."
        } else {
            s += " For videos without captions, install yt-dlp (brew install yt-dlp)."
        }
        return s
    }

    private func add() {
        guard videoID != nil else { return }
        model.addVideoLink(text)
        dismiss()
    }

    /// The text or URL a paste carries.
    static func text(from provider: NSItemProvider) async -> String? {
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) {
            if let url = url as? URL { return url.absoluteString }
            if let data = url as? Data, let s = String(data: data, encoding: .utf8) { return s }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let item = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) {
            if let s = item as? String { return s }
            if let data = item as? Data { return String(data: data, encoding: .utf8) }
        }
        return nil
    }
}
