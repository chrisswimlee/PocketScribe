import Foundation

/// Where the library, audio and remembered voices are kept:
/// ~/Library/Application Support/Uros on the Mac, the app's own container on iPhone.
/// Every part of the app asks here, so the folder from an earlier name is carried over
/// before anything writes to the new one.
public enum SupportFolder {
    public static let directory: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return prepare(in: appSupport)
    }()

    /// Names the app had before, newest first.
    static let oldNames = ["Hushpad", "PocketScribe", "PocketPad", "LocalSummary"]

    /// The Uros folder inside `parent`, with Library and Audio in it. If it doesn't exist yet
    /// and a folder with an earlier name does, that folder is moved here, so nothing is lost.
    static func prepare(in parent: URL, fileManager fm: FileManager = .default) -> URL {
        let base = parent.appending(path: "Uros", directoryHint: .isDirectory)
        if !fm.fileExists(atPath: base.path) {
            for name in oldNames {
                let old = parent.appending(path: name, directoryHint: .isDirectory)
                if fm.fileExists(atPath: old.path), (try? fm.moveItem(at: old, to: base)) != nil { break }
            }
        }
        for sub in ["Library", "Audio"] {
            try? fm.createDirectory(at: base.appending(path: sub), withIntermediateDirectories: true)
        }
        return base
    }

    /// Bundle IDs the app had before, newest first.
    static let oldBundleIDs = ["dev.chrisswimlee.Hushpad", "dev.chrisswimlee.PocketScribe"]

    /// Settings saved under the app's earlier bundle IDs, copied into `defaults` once; the newest
    /// one that has a setting wins. Only the Mac app can do this; on iPhone a new bundle ID is a
    /// new app with its own storage.
    public static func copyOldSettings(into defaults: UserDefaults = .standard) {
        for id in oldBundleIDs { copyOldSettings(from: id, into: defaults) }
    }

    static func copyOldSettings(from oldDomain: String, into defaults: UserDefaults) {
        let doneKey = "copiedSettingsFrom." + oldDomain
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)
        guard let old = defaults.persistentDomain(forName: oldDomain) else { return }
        for (key, value) in old where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
    }
}
