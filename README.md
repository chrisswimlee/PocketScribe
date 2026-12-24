# Uros

**Private meeting notes, on your Mac and iPhone.** (Formerly Pocket Scribe.)

Record or drop in an audio file, or paste a YouTube link, and get a transcript and a structured summary. Everything runs on your Mac. No audio or text leaves the machine. (YouTube links are the one time the app goes online for content: it downloads the video's public captions, and sends nothing up.)

## How it works

```
audio (record / upload / drag & drop: m4a, mp3, wav, mov…)
   │
   ▼
FluidAudio · Parakeet TDT (CoreML on the Neural Engine)    ← same engine as FluidVoice
   │   transcript + word timings → timestamped sentences
   ▼
Summarizer (long recordings are read in parts; every part's tasks and decisions are kept)
   ├─ Apple Intelligence on-device model (default, nothing to install)
   └─ any local OpenAI-compatible server: Ollama, LM Studio, llama.cpp, mlx_lm.server
   │
   ▼
Markdown: TL;DR · Key points · Decisions · Action items · Notable moments [mm:ss]
```

FluidVoice itself is a dictation app with no API for transcribing files, so this project uses
[FluidAudio](https://github.com/FluidInference/FluidAudio), the Swift SDK FluidVoice is built on, directly.
The Parakeet model (~500 MB) downloads once on first run to `~/Library/Application Support/FluidAudio`, then works offline.

## Recording meetings

- **Call audio** (Mac): with Screen Recording allowed, the call's audio is mixed with your microphone, so
  Zoom, Teams, FaceTime, Webex or Meet in a browser land in one recording. No bot joins the call.
- When a call app comes to the front, Uros **offers** to record; it never starts on its own.
- A **live transcript** shows while recording once the speech model is downloaded. The saved transcript
  is still made from the whole file afterwards.
- The **calendar event** you're in names the note and tells the summary who was invited.
- **Notes you type** while recording become the summary's outline.
- If the microphone changes mid-recording (AirPods connect, a USB mic is unplugged), recording carries on
  with the new input.

## Speaker labels and action items

- Recordings over 30 seconds get **speaker labels** (Speaker 1, Speaker 2…) from FluidAudio's offline
  diarizer (pyannote + WeSpeaker + VBx on Core ML, ~30 MB of models downloaded once). Click or tap a
  name in the transcript to rename it; the new name is used in the transcript, the summary and exports.
  Turn it off in Settings, or `--no-speakers` in the CLI. Older recordings show a "Label speakers" button.
- Named voices are **remembered** on this device, so the next recording starts with "Maria" instead of "Speaker 2".
- **Action items** can be sent to Reminders (one at a time or all at once) or Calendar. Deadlines like
  "by Friday" or "Thursday at 3pm" become due dates. On iPhone, Calendar opens the system event sheet so
  you pick the time; on the Mac the event is added at the said time, or 9:00 that day / tomorrow.
- `swift test` runs the unit tests for both.

## YouTube videos

Paste a YouTube link (**Add YouTube Link…**, ⇧⌘L, ⌘V in the library, or drag a link from the browser) and
Uros summarizes the video like a recording:

- The transcript comes from the video's captions: the creator's in a language you read if there are any,
  else YouTube's automatic ones. Nothing is transcribed, so a long video is ready in seconds.
- The video's title, channel and chapters fill in the note, and the summary is told what the video is.
- Timestamps open the video at that moment on YouTube.
- **Videos without captions:** on the Mac, install [yt-dlp](https://github.com/yt-dlp/yt-dlp)
  (`brew install yt-dlp`) and the audio is downloaded and transcribed locally, with speaker labels.
  A sandboxed (`SANDBOX=1`) build can't run yt-dlp, and the iPhone app reads captions only.
- On iPhone: **+ → YouTube video**, the "Summarize YouTube Video" Shortcuts action (add it to a Shortcut that
  shows in the share sheet to send videos from the YouTube app), or `uros://youtube?url=<link>`.

YouTube has no public API for reading another channel's captions, so this reads them the way the video page
does. If YouTube changes that page, adding a link fails with a message saying so until the app is updated.
To check it against real videos: `UROS_LIVE_YOUTUBE=1 swift test --filter YouTubeLiveTests`.

## Requirements

- Apple Silicon Mac, macOS 15+ (macOS 26+ for the Apple Intelligence summarizer)
- Xcode 16.3+ / Swift 6.1+

## Run

```sh
# Command line
swift run -c release uros ~/Desktop/meeting.m4a
swift run -c release uros talk.mp3 --engine server --model qwen3:8b   # via Ollama

# Desktop app (built as a proper .app so the mic permission prompt works)
./scripts/make-app.sh && open build/Uros.app
```

You can also open `Package.swift` in Xcode and run the `UrosApp` scheme.

## Using a bigger local model (optional)

The Apple on-device model is small (~4k token context), so long recordings get chunked heavily.
For better summaries of long meetings, run a larger model locally:

```sh
brew install ollama && ollama serve &
ollama pull qwen3:8b        # or gemma3:12b, llama3.1:8b …
```

Then pick **Local model server** in the app's Settings (⌘,) or pass `--engine server` on the CLI.
LM Studio works too: start its server and use `http://localhost:1234/v1`.

## Layout

| Path | What |
|---|---|
| `Sources/UrosCore/Transcriber.swift` | FluidAudio ASR wrapper, sentence segmentation |
| `Sources/UrosCore/Summarizer.swift` | Prompts, chunking, and tidying of what the model wrote |
| `Sources/UrosCore/LongRecording.swift` | Long recordings: notes per part, tasks and decisions kept whole |
| `Sources/UrosCore/CaptureEngine.swift` | Microphone recording, mixed with call audio on the Mac |
| `Sources/UrosCore/SupportFolder.swift` | Where the library lives, and moving it from earlier app names |
| `Sources/UrosCore/Engines.swift` | Apple Intelligence + OpenAI-compatible local server engines |
| `Sources/UrosCore/Pipeline.swift` | audio → transcript → summary |
| `Sources/uros/` | CLI |
| `Sources/UrosApp/` | SwiftUI app: record (with level meter + menu bar icon), upload / drag & drop / Open With, queue with progress and cancel, audio player with clickable timestamps, search, rename, export |

## Where your data lives

Everything is in `~/Library/Application Support/Uros` on the Mac (`Library/` for notes, `Audio/` for
recordings, `voices.json` for remembered voices), and in the app's own storage on iPhone. A library from
an earlier name (Hushpad, Pocket Scribe, PocketPad, LocalSummary) is moved here on first launch, and the Mac app
copies over its settings.

## Ideas / next steps

- Embedded MLX model so long meetings summarize well without installing Ollama
- Save each note as Markdown in a folder you choose (for example an Obsidian vault)
- A first-run welcome: what stays private, which permissions are needed, the one-time model download

## iPhone and iPad app (`iOS/`)

A SwiftUI app (Uros, bundle id `dev.chrisswimlee.Uros`, iOS 26+) built on the same
`UrosCore` library: record, import audio or video, transcript with tap-to-play timestamps, summaries
with checkable action items, and quick voice notes (tap or hold the mic button, or use the "New Voice Note"
shortcut from Siri, Shortcuts, Spotlight or the Action button).

```sh
brew install xcodegen          # once
cd iOS && xcodegen && open Uros.xcodeproj
```

`project.yml` is the source of truth for the Xcode project; edit it and re-run `xcodegen`.
Summaries need Apple Intelligence (iPhone 15 Pro or newer), or a Mac on the same network running Ollama / LM Studio.

Simulator testing (Debug builds only): `xcrun simctl launch booted dev.chrisswimlee.Uros -importPath /path/to/audio.m4a`
imports a file on launch; `-openFirst YES` opens the newest item; `-openSettings YES` opens Settings.
