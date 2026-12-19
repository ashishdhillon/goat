import Foundation

/// One persisted composer draft. RN keeps text and attachments per thread (use-composer-drafts.ts:342-352,403-417);
/// the caret is not persisted there either.
public struct ComposerDraftRecord: Codable, Sendable, Equatable {
    public struct Attachment: Codable, Sendable, Equatable {
        public let id: String
        public let fileName: String
        public let mimeType: String
        public let sizeLabel: String
        public let localURI: String

        init(_ item: ComposerAttachmentItem, localURI: String? = nil) {
            id = item.id
            fileName = item.fileName
            mimeType = item.mimeType
            sizeLabel = item.sizeLabel
            self.localURI = localURI ?? item.localURI
        }
    }

    public let text: String
    public let attachments: [Attachment]
    public let updatedAt: Date

    public var attachmentItems: [ComposerAttachmentItem] {
        attachments.map {
            ComposerAttachmentItem(id: $0.id, fileName: $0.fileName, mimeType: $0.mimeType, sizeLabel: $0.sizeLabel, localURI: $0.localURI)
        }
    }
}

/// File-backed composer draft store: `composer-drafts/drafts.json` (schema v1), loaded once at init so it is
/// hydrated before any write, writes debounced 200 ms, atomic and serialized, last value per key wins
/// (RN use-composer-drafts.ts:109-112,685-756). An unreadable existing file is never overwritten.
public final class ComposerDraftStore: @unchecked Sendable {
    public typealias Scheduler = @Sendable (_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> Void

    public static let debounceSeconds: TimeInterval = 0.2
    public static let schemaVersion = 1

    /// The app's store under Application Support.
    public static let live = ComposerDraftStore(
        fileURL: (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("composer-drafts/drafts.json")
    )

    private struct FileShape: Codable {
        var version: Int
        var drafts: [String: ComposerDraftRecord]
    }

    private var attachmentFiles: DraftAttachmentFiles { DraftAttachmentFiles(attachmentsRoot: fileURL.deletingLastPathComponent().appendingPathComponent("attachments", isDirectory: true)) }

    private let fileURL: URL
    private let scheduler: Scheduler
    private let lock = NSLock()
    private var drafts: [String: ComposerDraftRecord] = [:]
    private var writeScheduled = false
    private var _lastWriteError: String?
    private var _attachmentError: String?
    public let hydrationFailed: Bool

    public init(fileURL: URL, scheduler: @escaping Scheduler = ComposerDraftStore.dispatchScheduler) {
        self.fileURL = fileURL
        self.scheduler = scheduler
        var failed = false
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                drafts = try decoder.decode(FileShape.self, from: data).drafts
            } catch {
                failed = true
                _lastWriteError = "Composer drafts could not be read: \(error.localizedDescription)"
            }
        }
        hydrationFailed = failed
    }

    public static let dispatchScheduler: Scheduler = { delay, work in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Environment + thread scope, so the same thread id on another machine never shares a draft.
    public static func key(environmentID: String?, threadID: String) -> String {
        "\(environmentID ?? "default")::\(threadID)"
    }

    /// The latest read, write or attachment-copy failure; nil once saving works again.
    public var lastWriteError: String? { lock.withLock { _lastWriteError ?? _attachmentError } }

    /// Posted (object: the store) whenever lastWriteError may have changed, from any thread.
    public static let errorDidChangeNotification = Notification.Name("ComposerDraftStoreErrorDidChange")

    private func postErrorChange() {
        NotificationCenter.default.post(name: Self.errorDidChangeNotification, object: self)
    }

    public func draft(for key: String) -> ComposerDraftRecord? {
        lock.withLock { drafts[key] }
    }

    /// An empty draft removes the record (a sent message clears it, RN use-thread-composer-state.ts:847-877).
    public func setDraft(_ text: String, attachments: [ComposerAttachmentItem], for key: String, now: Date = Date()) {
        let shouldSchedule = lock.withLock { () -> Bool in
            if text.isEmpty && attachments.isEmpty {
                // Saved attachment bytes stay: a send clears the draft before dispatch or the outbox reads them.
                // They are pruned when this thread saves its next draft.
                guard drafts.removeValue(forKey: key) != nil else { return false }
            } else {
                let previous = drafts[key]?.attachments ?? []
                _attachmentError = nil
                drafts[key] = ComposerDraftRecord(
                    text: text,
                    attachments: attachments.map { attachmentFiles.durableAttachment($0, key: key, previous: previous) { _attachmentError = $0 } },
                    updatedAt: now
                )
                attachmentFiles.pruneAttachmentDirectories(key: key, keeping: Set(attachments.map(\.id)))
            }
            guard !writeScheduled else { return false }
            writeScheduled = true
            return true
        }
        if shouldSchedule {
            scheduler(Self.debounceSeconds) { [weak self] in self?.flush() }
        }
        postErrorChange()
    }

    /// Writes the current map now (debounce fire, app leaving the foreground, tests).
    public func flush() {
        lock.withLock {
            writeScheduled = false
            guard !hydrationFailed else {
                _lastWriteError = "Composer drafts were not saved because the existing drafts file could not be read."
                return
            }
            do {
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(FileShape(version: Self.schemaVersion, drafts: drafts)).write(to: fileURL, options: .atomic)
                _lastWriteError = nil
            } catch {
                _lastWriteError = "Composer drafts could not be saved: \(error.localizedDescription)"
            }
        }
        postErrorChange()
    }
}
