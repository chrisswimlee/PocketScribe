import Foundation

/// Which frontmost app is a call Uros can offer to record.
/// The offer is the whole behavior: nothing here starts a recording.
public enum MeetingApps {
    /// Bundle ids of browsers, where the window title has to say it's a call.
    public static let browsers: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "company.thebrowser.Browser",
        "company.thebrowser.dia",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "com.brave.Browser",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
    ]

    /// A short name for the offer ("Zoom"), or nil when this app isn't a call.
    public static func offer(bundleID: String, windowTitle: String) -> String? {
        let id = bundleID.lowercased()
        if browsers.contains(bundleID) { return browserCall(windowTitle) }
        if id == "us.zoom.xos" || id.contains("zoom") { return "Zoom" }
        if id.contains("teams") { return "Teams" }
        if id.contains("webex") { return "Webex" }
        if id == "com.apple.facetime" { return "FaceTime" }
        return nil
    }

    /// Google Meet titles look like "Meet - abc-defg-hij". A page called "Meet the team" is not a call.
    private static func browserCall(_ windowTitle: String) -> String? {
        let title = windowTitle.lowercased()
        if title.contains("meet -") || title.contains("google meet") || title.contains("zoom meeting") {
            return "a browser call"
        }
        return nil
    }
}
