import Foundation

/// A voice the user has named, so the next recording can start with that name
/// instead of "Speaker 2". The embedding stays on this device.
public struct VoiceProfile: Codable, Sendable, Equatable {
    public var name: String
    public var embedding: [Float]
    public var updatedAt: Date

    public init(name: String, embedding: [Float], updatedAt: Date = Date()) {
        self.name = name
        self.embedding = embedding
        self.updatedAt = updatedAt
    }
}

public enum VoiceMemory {
    /// Cosine similarity at or above this is treated as the same person.
    public static let matchThreshold: Float = 0.72
    /// Closer than this, a new sample updates the saved voice instead of adding another.
    static let updateThreshold: Float = 0.85
    static let maxProfiles = 40

    public static func normalize(_ embedding: [Float]) -> [Float] {
        var sum: Float = 0
        for v in embedding { sum += v * v }
        let mag = sqrt(sum)
        guard mag > 1e-6 else { return [] }
        return embedding.map { $0 / mag }
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = sqrt(na) * sqrt(nb)
        guard denom > 1e-6 else { return 0 }
        return dot / denom
    }

    /// Best saved name for each speaker, best match first, with no name used twice.
    public static func assign(embeddings: [Int: [Float]], profiles: [VoiceProfile], threshold: Float = matchThreshold) -> [Int: String] {
        var pairs: [(speaker: Int, name: String, score: Float)] = []
        for (speaker, embedding) in embeddings {
            for profile in profiles {
                let score = cosine(embedding, profile.embedding)
                if score >= threshold { pairs.append((speaker, profile.name, score)) }
            }
        }
        pairs.sort { $0.score != $1.score ? $0.score > $1.score : $0.speaker < $1.speaker }
        var usedSpeakers = Set<Int>()
        var usedNames = Set<String>()
        var result: [Int: String] = [:]
        for pair in pairs where !usedSpeakers.contains(pair.speaker) && usedNames.insert(pair.name.lowercased()).inserted {
            usedSpeakers.insert(pair.speaker)
            result[pair.speaker] = pair.name
        }
        return result
    }

    /// Saves `name` for this voice. A very close embedding updates that profile's name.
    /// The same name updates its embedding. Anything else is a new profile.
    public static func remember(name: String, embedding: [Float], in profiles: inout [VoiceProfile], now: Date = Date()) {
        let norm = normalize(embedding)
        guard !norm.isEmpty else { return }
        if let i = closest(to: norm, in: profiles), cosine(profiles[i].embedding, norm) >= updateThreshold {
            profiles[i].name = name
            profiles[i].embedding = blend(profiles[i].embedding, norm)
            profiles[i].updatedAt = now
            return
        }
        profiles.append(VoiceProfile(name: name, embedding: norm, updatedAt: now))
        if profiles.count > maxProfiles {
            profiles.sort { $0.updatedAt < $1.updatedAt }
            profiles.removeFirst(profiles.count - maxProfiles)
        }
    }

    private static func closest(to embedding: [Float], in profiles: [VoiceProfile]) -> Int? {
        profiles.indices.max { cosine(profiles[$0].embedding, embedding) < cosine(profiles[$1].embedding, embedding) }
    }

    /// Drops a saved voice that matches this embedding, so clearing a name in one recording
    /// doesn't put that name back on the next one.
    public static func forget(embedding: [Float], in profiles: inout [VoiceProfile]) {
        let norm = normalize(embedding)
        guard !norm.isEmpty else { return }
        profiles.removeAll { cosine($0.embedding, norm) >= updateThreshold }
    }

    private static func blend(_ saved: [Float], _ new: [Float]) -> [Float] {
        guard saved.count == new.count else { return new }
        return normalize(zip(saved, new).map { ($0 + $1) / 2 })
    }
}

/// The voice list on disk, next to the library. Both apps call this when a speaker is renamed.
public enum VoiceMemoryStore {
    public static var fileURL: URL { SupportFolder.directory.appending(path: "voices.json") }

    public static func load(from url: URL = fileURL) -> [VoiceProfile] {
        guard let data = try? Data(contentsOf: url),
              let profiles = try? JSONDecoder().decode([VoiceProfile].self, from: data) else { return [] }
        return profiles
    }

    public static func save(_ profiles: [VoiceProfile], to url: URL = fileURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public static func names(matching embeddings: [Int: [Float]], from url: URL = fileURL) -> [Int: String] {
        guard !embeddings.isEmpty else { return [:] }
        return VoiceMemory.assign(embeddings: embeddings, profiles: load(from: url))
    }

    /// Remembers each named speaker whose embedding we still have. "Speaker 2" and a cleared name are skipped.
    public static func remember(_ names: [Int: String], embeddings: [Int: [Float]]?, to url: URL = fileURL) {
        guard let embeddings, !embeddings.isEmpty else { return }
        var profiles = load(from: url)
        var changed = false
        for (n, raw) in names {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != Speakers.defaultName(n), let embedding = embeddings[n] else { continue }
            VoiceMemory.remember(name: name, embedding: embedding, in: &profiles)
            changed = true
        }
        if changed { save(profiles, to: url) }
    }

    public static func forget(embedding: [Float], to url: URL = fileURL) {
        var profiles = load(from: url)
        let before = profiles.count
        VoiceMemory.forget(embedding: embedding, in: &profiles)
        if profiles.count != before { save(profiles, to: url) }
    }
}
