import Foundation
#if canImport(CoreGraphics) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

/// Typed error surface for Media Studio client operations.
public enum MediaStudioClientError: Error, Sendable, Equatable, LocalizedError {
    case itemNotFound(id: String)
    case providerNotFound(provider: String)
    case invalidInput(reason: String)
    case offline(reason: String)

    public var errorDescription: String? {
        switch self {
        case .itemNotFound(let id):
            return "Media item '\(id)' was not found."
        case .providerNotFound(let provider):
            return "Media provider '\(provider)' was not found."
        case .invalidInput(let reason):
            return reason
        case .offline(let reason):
            return reason
        }
    }
}

/// Async transport seam for Media Studio, mirroring `apps/mobile/src/features/media-gen/api.ts`.
public protocol MediaStudioClientProtocol: Sendable {
    func fetchMediaCapabilities(environmentId: String) async throws -> MediaCapabilitiesResponse
    func fetchMediaLibrary(environmentId: String, query: MediaLibraryQuery) async throws -> MediaLibraryPage
    func updateMediaLibraryItem(environmentId: String, itemId: String, saved: Bool) async throws -> MediaLibraryItem
    func deleteMediaLibraryItem(environmentId: String, itemId: String) async throws
    func generateMedia(environmentId: String, request: MediaGenerateRequest) async throws -> MediaGenerationResult
    func uploadMediaInput(environmentId: String, data: Data, mimeType: String) async throws -> MediaInputUploadResult
    func setMediaProviderEnabled(environmentId: String, provider: String, enabled: Bool) async throws -> MediaCapabilitiesResponse
    func saveMediaProviderKey(environmentId: String, provider: String, apiKey: String) async throws -> MediaCapabilitiesResponse
    func deleteMediaProviderKey(environmentId: String, provider: String) async throws -> MediaCapabilitiesResponse
}

/// Adapter connecting `GoatCoreClientProtocol` into `MediaStudioClientProtocol`.
public struct GoatCoreMediaStudioClient: MediaStudioClientProtocol {
    private let core: any GoatCoreClientProtocol

    public init(core: any GoatCoreClientProtocol) {
        self.core = core
    }

    public func fetchMediaCapabilities(environmentId: String) async throws -> MediaCapabilitiesResponse {
        try await core.fetchMediaCapabilities(environmentId: environmentId)
    }

    public func fetchMediaLibrary(environmentId: String, query: MediaLibraryQuery) async throws -> MediaLibraryPage {
        try await core.fetchMediaLibrary(environmentId: environmentId, query: query)
    }

    public func updateMediaLibraryItem(environmentId: String, itemId: String, saved: Bool) async throws -> MediaLibraryItem {
        try await core.updateMediaLibraryItem(environmentId: environmentId, itemId: itemId, saved: saved)
    }

    public func deleteMediaLibraryItem(environmentId: String, itemId: String) async throws {
        try await core.deleteMediaLibraryItem(environmentId: environmentId, itemId: itemId)
    }

    public func generateMedia(environmentId: String, request: MediaGenerateRequest) async throws -> MediaGenerationResult {
        try await core.generateMedia(environmentId: environmentId, request: request)
    }

    public func uploadMediaInput(environmentId: String, data: Data, mimeType: String) async throws -> MediaInputUploadResult {
        try await core.uploadMediaInput(environmentId: environmentId, data: data, mimeType: mimeType)
    }

    public func setMediaProviderEnabled(environmentId: String, provider: String, enabled: Bool) async throws -> MediaCapabilitiesResponse {
        try await core.setMediaProviderEnabled(environmentId: environmentId, provider: provider, enabled: enabled)
    }

    public func saveMediaProviderKey(environmentId: String, provider: String, apiKey: String) async throws -> MediaCapabilitiesResponse {
        try await core.saveMediaProviderKey(environmentId: environmentId, provider: provider, apiKey: apiKey)
    }

    public func deleteMediaProviderKey(environmentId: String, provider: String) async throws -> MediaCapabilitiesResponse {
        try await core.deleteMediaProviderKey(environmentId: environmentId, provider: provider)
    }
}

/// Deterministic in-memory Media Studio actor for Preview/Demo mode and unit tests.
public actor PreviewMediaStudioClient: MediaStudioClientProtocol {
    private var itemsById: [String: MediaLibraryItem]
    private var providers: [MediaProviderStatus]
    private var baseModels: [MediaModelCapability]
    private var isOffline: Bool
    private var nextSeq: Int = 1
    private var generatedByClientRequestId: [String: MediaGenerationResult] = [:]

    public init(
        items: [MediaLibraryItem] = MediaStudioPreviewFixtures.sampleItems,
        capabilities: MediaCapabilitiesResponse = MediaStudioPreviewFixtures.sampleCapabilities,
        isOffline: Bool = false
    ) {
        self.itemsById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        self.providers = capabilities.providers
        self.baseModels = capabilities.models
        self.isOffline = isOffline
    }

    public func setOffline(_ offline: Bool) {
        isOffline = offline
    }

    public func fetchMediaCapabilities(environmentId: String) async throws -> MediaCapabilitiesResponse {
        try requireOnline()
        return currentCapabilities()
    }

    public func fetchMediaLibrary(environmentId: String, query: MediaLibraryQuery) async throws -> MediaLibraryPage {
        try requireOnline()
        let sorted = itemsById.values
            .filter { MediaStudioLogic.itemMatchesFilter($0, filter: query.filter) }
            .sorted { lhs, rhs in
                if lhs.createdAtMs != rhs.createdAtMs { return lhs.createdAtMs > rhs.createdAtMs }
                return lhs.id > rhs.id
            }

        let startIndex: Int
        if let cursor = query.cursor, let parsed = Int(cursor), parsed >= 0 {
            startIndex = min(parsed, sorted.count)
        } else {
            startIndex = 0
        }
        let endIndex = min(startIndex + query.limit, sorted.count)
        let slice = Array(sorted[startIndex..<endIndex])
        let nextCursor = endIndex < sorted.count ? String(endIndex) : nil
        return MediaLibraryPage(items: slice, nextCursor: nextCursor, total: sorted.count)
    }

    public func updateMediaLibraryItem(environmentId: String, itemId: String, saved: Bool) async throws -> MediaLibraryItem {
        try requireOnline()
        guard var item = itemsById[itemId] else {
            throw MediaStudioClientError.itemNotFound(id: itemId)
        }
        item.saved = saved
        itemsById[itemId] = item
        return item
    }

    public func deleteMediaLibraryItem(environmentId: String, itemId: String) async throws {
        try requireOnline()
        guard itemsById.removeValue(forKey: itemId) != nil else {
            throw MediaStudioClientError.itemNotFound(id: itemId)
        }
    }

    public func generateMedia(environmentId: String, request: MediaGenerateRequest) async throws -> MediaGenerationResult {
        try requireOnline()
        let requestKey: String?
        let model: String
        let provider: String
        let aspect: String
        let sourceItemId: String?
        let durationMs: Int?

        switch request {
        case .generateImage(let args):
            requestKey = args.clientRequestId
            model = args.model
            provider = args.provider ?? "codex_cli"
            aspect = args.aspectRatio ?? "1:1"
            sourceItemId = nil
            durationMs = nil
        case .editImage(let args):
            requestKey = args.clientRequestId
            model = args.model
            provider = args.provider ?? "codex_cli"
            aspect = args.aspectRatio ?? "1:1"
            sourceItemId = itemsById.values.first(where: { args.referenceImages.contains($0.inputPath) })?.id
            durationMs = nil
        case .generateVideo(let args):
            requestKey = args.clientRequestId
            model = args.model
            provider = args.provider ?? "xai"
            aspect = args.aspectRatio ?? "16:9"
            sourceItemId = nil
            durationMs = (args.durationSeconds ?? 6) * 1000
        }

        if let requestKey, let cached = generatedByClientRequestId[requestKey] {
            return cached
        }

        let seq = nextSeq
        nextSeq += 1
        let itemId = String(format: "media-gen-%04d", seq)
        let isVideo = request.kind == .video
        let dims = MediaStudioPreviewFixtures.dimensions(for: aspect)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000) + Int64(seq)
        let ext = isVideo ? "mp4" : "png"
        let item = MediaLibraryItem(
            id: itemId,
            kind: request.kind,
            operation: request.operation,
            prompt: request.prompt,
            provider: provider,
            model: model,
            aspectRatio: aspect,
            width: dims.width,
            height: dims.height,
            durationMs: durationMs,
            saved: false,
            createdAtMs: nowMs,
            fileName: "\(itemId).\(ext)",
            inputPath: ".goat/media/\(itemId).\(ext)",
            url: "/api/media-gen/file/\(itemId)",
            thumbUrl: isVideo ? nil : "/api/media-gen/file/\(itemId)?thumb=1",
            urlsExpireAtMs: nowMs + 3_600_000,
            sourceItemId: sourceItemId,
            previewImageData: isVideo ? nil : MediaStudioPreviewFixtures.makeStudioArtworkPNG(seed: seq, aspectRatio: aspect)
        )
        itemsById[itemId] = item
        let result = MediaGenerationResult(libraryItemId: itemId, attachmentId: nil, url: item.url)
        if let requestKey {
            generatedByClientRequestId[requestKey] = result
        }
        return result
    }

    public func uploadMediaInput(environmentId: String, data: Data, mimeType: String) async throws -> MediaInputUploadResult {
        try requireOnline()
        guard !data.isEmpty else {
            throw MediaStudioClientError.invalidInput(reason: "Image data is empty.")
        }
        let seq = nextSeq
        nextSeq += 1
        let ext: String
        switch mimeType {
        case "image/jpeg": ext = "jpg"
        case "image/webp": ext = "webp"
        case "image/gif": ext = "gif"
        default: ext = "png"
        }
        return MediaInputUploadResult(
            path: ".goat/media/inputs/input-\(seq).\(ext)",
            mimeType: mimeType,
            sizeBytes: data.count
        )
    }

    public func setMediaProviderEnabled(environmentId: String, provider: String, enabled: Bool) async throws -> MediaCapabilitiesResponse {
        try requireOnline()
        guard let index = providers.firstIndex(where: { $0.provider == provider }) else {
            throw MediaStudioClientError.providerNotFound(provider: provider)
        }
        providers[index].enabled = enabled
        return currentCapabilities()
    }

    public func saveMediaProviderKey(environmentId: String, provider: String, apiKey: String) async throws -> MediaCapabilitiesResponse {
        try requireOnline()
        guard let index = providers.firstIndex(where: { $0.provider == provider }) else {
            throw MediaStudioClientError.providerNotFound(provider: provider)
        }
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MediaStudioClientError.invalidInput(reason: "API key cannot be empty.")
        }
        providers[index].hasStoredKey = true
        providers[index].detected = true
        providers[index].enabled = true
        return currentCapabilities()
    }

    public func deleteMediaProviderKey(environmentId: String, provider: String) async throws -> MediaCapabilitiesResponse {
        try requireOnline()
        guard let index = providers.firstIndex(where: { $0.provider == provider }) else {
            throw MediaStudioClientError.providerNotFound(provider: provider)
        }
        providers[index].hasStoredKey = false
        providers[index].detected = false
        return currentCapabilities()
    }

    private func requireOnline() throws {
        if isOffline {
            throw MediaStudioClientError.offline(reason: "Could not reach the host. Check your connection and try again.")
        }
    }

    private func currentCapabilities() -> MediaCapabilitiesResponse {
        let providerById = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider, $0) })
        let resolvedModels = baseModels.map { model -> MediaModelCapability in
            let configured: Bool
            if let status = providerById[model.provider] {
                let ready: Bool
                if status.routeKind == .byosCli {
                    ready = MediaStudioLogic.providerCliAuth(status) == .signedIn
                } else {
                    ready = status.hasStoredKey || status.detected
                }
                configured = status.enabled && ready
            } else {
                configured = model.configured
            }
            return MediaModelCapability(
                provider: model.provider,
                modelId: model.modelId,
                displayName: model.displayName,
                routeKind: model.routeKind,
                configured: configured,
                operations: model.operations,
                aspectRatios: model.aspectRatios,
                resolutions: model.resolutions,
                durationsSeconds: model.durationsSeconds,
                maxReferenceImages: model.maxReferenceImages,
                supportsFirstFrame: model.supportsFirstFrame,
                supportsMask: model.supportsMask,
                supportsAudio: model.supportsAudio,
                r2vMaxResolution: model.r2vMaxResolution
            )
        }
        return MediaCapabilitiesResponse(models: resolvedModels, providers: providers)
    }
}

/// Deterministic RN-matched preview fixtures for Media Studio.
public enum MediaStudioPreviewFixtures {
    public static let sampleCapabilities: MediaCapabilitiesResponse = MediaCapabilitiesResponse(
        models: [
            MediaModelCapability(
                provider: "codex_cli",
                modelId: "codex-cli-image",
                displayName: "Codex CLI Image",
                routeKind: .byosCli,
                configured: true,
                operations: [.generateImage, .editImage],
                aspectRatios: ["1:1", "16:9", "9:16", "4:5", "3:2"],
                resolutions: [],
                durationsSeconds: [],
                maxReferenceImages: 4,
                supportsMask: true
            ),
            MediaModelCapability(
                provider: "openai",
                modelId: "gpt-image-1",
                displayName: "GPT Image 1",
                routeKind: .byok,
                configured: true,
                operations: [.generateImage, .editImage],
                aspectRatios: ["1:1", "16:9", "9:16", "3:2"],
                resolutions: ["1024px", "1536px"],
                durationsSeconds: [],
                maxReferenceImages: 4,
                supportsMask: true
            ),
            MediaModelCapability(
                provider: "xai",
                modelId: "grok-imagine-video",
                displayName: "Grok Imagine Video",
                routeKind: .byok,
                configured: true,
                operations: [.generateVideo],
                aspectRatios: ["16:9", "9:16", "1:1"],
                resolutions: ["720p", "1080p"],
                durationsSeconds: [6, 10],
                maxReferenceImages: 2,
                supportsFirstFrame: true,
                supportsAudio: true,
                r2vMaxResolution: "720p"
            ),
            MediaModelCapability(
                provider: "google",
                modelId: "imagen-4",
                displayName: "Imagen 4",
                routeKind: .byok,
                configured: false,
                operations: [.generateImage],
                aspectRatios: ["1:1", "16:9", "9:16", "4:3", "3:4"],
                resolutions: ["1K", "2K"],
                durationsSeconds: [],
                maxReferenceImages: 4
            ),
        ],
        providers: [
            MediaProviderStatus(
                provider: "codex_cli",
                displayName: "Codex (ChatGPT)",
                routeKind: .byosCli,
                enabled: true,
                detected: true,
                hasStoredKey: false,
                cliAuth: .signedIn
            ),
            MediaProviderStatus(
                provider: "antigravity_cli",
                displayName: "Antigravity (Gemini)",
                routeKind: .byosCli,
                enabled: false,
                detected: false,
                hasStoredKey: false,
                cliAuth: .notSignedIn
            ),
            MediaProviderStatus(
                provider: "openai",
                displayName: "OpenAI",
                routeKind: .byok,
                enabled: true,
                detected: true,
                hasStoredKey: true
            ),
            MediaProviderStatus(
                provider: "xai",
                displayName: "xAI",
                routeKind: .byok,
                enabled: true,
                detected: true,
                hasStoredKey: false
            ),
            MediaProviderStatus(
                provider: "google",
                displayName: "Google Gemini",
                routeKind: .byok,
                enabled: true,
                detected: false,
                hasStoredKey: false
            ),
        ]
    )

    public static let sampleItems: [MediaLibraryItem] = [
        MediaLibraryItem(
            id: "media-01",
            kind: .image,
            operation: .generateImage,
            prompt: "Quiet landscape at dusk with low mist across basalt hills",
            provider: "codex_cli",
            model: "codex-cli-image",
            aspectRatio: "16:9",
            width: 1536,
            height: 864,
            saved: true,
            createdAtMs: 1_765_000_400_000,
            fileName: "quiet-landscape.png",
            inputPath: ".goat/media/media-01.png",
            url: "/api/media-gen/file/media-01",
            thumbUrl: "/api/media-gen/file/media-01?thumb=1",
            urlsExpireAtMs: 1_799_000_000_000,
            previewImageData: makeStudioArtworkPNG(seed: 1, aspectRatio: "16:9")
        ),
        MediaLibraryItem(
            id: "media-02",
            kind: .image,
            operation: .generateImage,
            prompt: "Paper sculpture lit from the left on a matte stone plinth",
            provider: "openai",
            model: "gpt-image-1",
            aspectRatio: "4:5",
            width: 1024,
            height: 1280,
            saved: false,
            createdAtMs: 1_765_000_300_000,
            fileName: "paper-sculpture.png",
            inputPath: ".goat/media/media-02.png",
            url: "/api/media-gen/file/media-02",
            thumbUrl: "/api/media-gen/file/media-02?thumb=1",
            urlsExpireAtMs: 1_799_000_000_000,
            previewImageData: makeStudioArtworkPNG(seed: 2, aspectRatio: "4:5")
        ),
        MediaLibraryItem(
            id: "media-03",
            kind: .image,
            operation: .editImage,
            prompt: "Soften the shadows and add warm tungsten rim light",
            provider: "openai",
            model: "gpt-image-1",
            aspectRatio: "4:5",
            width: 1024,
            height: 1280,
            saved: true,
            createdAtMs: 1_765_000_350_000,
            fileName: "paper-sculpture-edit.png",
            inputPath: ".goat/media/media-03.png",
            url: "/api/media-gen/file/media-03",
            thumbUrl: "/api/media-gen/file/media-03?thumb=1",
            urlsExpireAtMs: 1_799_000_000_000,
            sourceItemId: "media-02",
            previewImageData: makeStudioArtworkPNG(seed: 3, aspectRatio: "4:5")
        ),
        MediaLibraryItem(
            id: "media-04",
            kind: .video,
            operation: .generateVideo,
            prompt: "Night city street in rain with slow dolly forward",
            provider: "xai",
            model: "grok-imagine-video",
            aspectRatio: "9:16",
            width: 720,
            height: 1280,
            durationMs: 6_000,
            saved: false,
            createdAtMs: 1_765_000_200_000,
            fileName: "night-city.mp4",
            inputPath: ".goat/media/media-04.mp4",
            url: "/api/media-gen/file/media-04",
            thumbUrl: nil,
            urlsExpireAtMs: 1_799_000_000_000,
            previewImageData: nil
        ),
    ]

    static func dimensions(for aspectRatio: String) -> (width: Int, height: Int) {
        switch aspectRatio {
        case "16:9": return (1536, 864)
        case "9:16": return (864, 1536)
        case "4:5": return (1024, 1280)
        case "3:2": return (1536, 1024)
        case "4:3": return (1280, 960)
        case "3:4": return (960, 1280)
        default: return (1024, 1024)
        }
    }

    /// Generates a deterministic monochrome architectural PNG for offline preview and snapshot rendering.
    public static func makeStudioArtworkPNG(seed: Int, aspectRatio: String) -> Data? {
        #if canImport(CoreGraphics) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        let aspect = MediaStudioLogic.aspectRatio(ratio: aspectRatio, width: nil, height: nil)
        let width = 320
        let height = max(120, min(560, Int((Double(width) / aspect).rounded())))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let palettes: [(bg: (CGFloat, CGFloat, CGFloat), mid: (CGFloat, CGFloat, CGFloat), fg: (CGFloat, CGFloat, CGFloat))] = [
            ((0.83, 0.85, 0.88), (0.66, 0.70, 0.75), (0.28, 0.31, 0.36)),
            ((0.89, 0.87, 0.84), (0.74, 0.71, 0.67), (0.36, 0.34, 0.32)),
            ((0.20, 0.22, 0.26), (0.35, 0.38, 0.44), (0.78, 0.80, 0.84)),
            ((0.15, 0.17, 0.20), (0.28, 0.31, 0.36), (0.64, 0.68, 0.74)),
        ]
        let swatch = palettes[abs(seed) % palettes.count]
        ctx.setFillColor(red: swatch.bg.0, green: swatch.bg.1, blue: swatch.bg.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Horizon / architectural bands
        ctx.setFillColor(red: swatch.mid.0, green: swatch.mid.1, blue: swatch.mid.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: Int(Double(height) * 0.42)))

        // Geometric sculpture form
        ctx.setFillColor(red: swatch.fg.0, green: swatch.fg.1, blue: swatch.fg.2, alpha: 0.92)
        let circleDiameter = CGFloat(min(width, height)) * 0.36
        let cx = CGFloat(width) * (seed % 2 == 0 ? 0.52 : 0.44) - circleDiameter * 0.5
        let cy = CGFloat(height) * 0.48 - circleDiameter * 0.5
        ctx.fillEllipse(in: CGRect(x: cx, y: cy, width: circleDiameter, height: circleDiameter))

        guard let cgImage = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
        #else
        return nil
        #endif
    }
}
