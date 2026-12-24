import UrosCore
import SwiftUI

/// Paste a YouTube link to summarize the video from its captions.
struct AddLinkSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    private var videoID: String? { YouTubeLink.firstVideoID(in: text) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("youtube.com/watch?v=…", text: $text)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.go)
                        .onSubmit(add)
                    // Pastes without the "allow paste" prompt.
                    PasteButton(payloadType: String.self) { strings in
                        if let first = strings.first { text = first.trimmingCharacters(in: .whitespacesAndNewlines) }
                    }
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle("YouTube Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", action: add).disabled(videoID == nil)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium])
    }

    private var footer: String {
        if !text.isEmpty, videoID == nil { return "That isn't a link to a YouTube video." }
        return "Uros reads the video's captions and summarizes them on this iPhone. "
            + "Videos without captions can be added on a Mac with yt-dlp installed."
    }

    private func add() {
        guard videoID != nil else { return }
        model.addVideoLink(text)
        dismiss()
    }
}
