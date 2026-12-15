import Foundation

public struct HistoryEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let targetLabel: String
    public let clipPath: String
    public var transcript: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        targetLabel: String,
        clipPath: String,
        transcript: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.targetLabel = targetLabel
        self.clipPath = clipPath
        self.transcript = transcript
    }
}

public final class HistoryStore: @unchecked Sendable {
    public static let defaultURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/vox/history.json")
    }()

    private let url: URL
    private let maxEntries: Int
    private let lock = NSLock()
    private var entries: [HistoryEntry] = []

    public init(url: URL = defaultURL, maxEntries: Int = 20) {
        self.url = url
        self.maxEntries = maxEntries
        self.entries = Self.load(from: url)
    }

    public func all() -> [HistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func latest() -> HistoryEntry? {
        lock.lock()
        defer { lock.unlock() }
        return entries.first
    }

    @discardableResult
    public func add(targetLabel: String, clipPath: String, transcript: String?) -> HistoryEntry {
        let trimmed = transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = HistoryEntry(
            targetLabel: targetLabel,
            clipPath: clipPath,
            transcript: (trimmed?.isEmpty == false) ? trimmed : nil
        )
        lock.lock()
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
        let snapshot = entries
        lock.unlock()
        save(snapshot)
        return entry
    }

    public func updateTranscript(id: UUID, transcript: String) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].transcript = trimmed
        }
        let snapshot = entries
        lock.unlock()
        save(snapshot)
    }

    private static func load(from url: URL) -> [HistoryEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([HistoryEntry].self, from: data)) ?? []
    }

    private func save(_ snapshot: [HistoryEntry]) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            VoxLog.info("Failed to save history: \(error)")
        }
    }
}
