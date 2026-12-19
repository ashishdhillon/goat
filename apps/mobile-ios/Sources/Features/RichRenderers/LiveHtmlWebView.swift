import Foundation
import Security
import SwiftUI

#if canImport(WebKit)
import WebKit
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - LiveHtmlWebView (SwiftUI Container)

/// Hardened `WKWebView` container supporting `live-html`, `svg`, `html.render`, and `McpApp` fragments/URIs.
/// Enforces strict CSP, content-rule installation prior to load, isolated `.defaultClient` bridge world,
/// RN `htmlRenderTheme` CSS variables (reload-free Light/Dark sync), dynamic `goatHeight` sizing,
/// fullscreen expand, external `https://` link delegation, and bounded LRU pool reuse (`GoatWebViewLRUPolicy`).
public struct LiveHtmlWebView: View {
    @Environment(\.goatPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme

    public let fragment: String
    public let sourceURL: URL?
    public let mode: LiveHtmlRenderMode
    public let isFinal: Bool
    public let chromeStyle: LiveHtmlChromeStyle
    public let title: String?
    public let explicitSlotID: String?
    public let minHeight: CGFloat
    public let maxHeight: CGFloat
    public let fullscreen: Bool
    public let allowedFrameDomains: [String]
    public let mcpChannel: LiveHtmlMcpChannel?
    public let onOpenExternalURL: ((URL) -> Void)?
    public let onExpand: ((LiveHtmlExpandPayload) -> Void)?
    public let onMcpAppMessage: ((McpAppBridgeMessage) -> Void)?

    @ObservedObject private var pool: LiveHtmlWebViewPoolCoordinator
    @State private var generatedSlotID: String = UUID().uuidString
    @State private var measuredHeight: CGFloat
    @State private var isReady: Bool = false
    @State private var didCrash: Bool = false
    @State private var reloadGeneration: Int = 0
    @State private var bridgeSecret: String = LiveHtmlSecurityPolicy.generateBridgeSecret()

    public init(
        fragment: String = "",
        sourceURL: URL? = nil,
        mode: LiveHtmlRenderMode = .liveHtml,
        isFinal: Bool = true,
        chromeStyle: LiveHtmlChromeStyle = .card,
        title: String? = nil,
        slotID: String? = nil,
        minHeight: CGFloat = LiveHtmlSecurityPolicy.minContentHeight,
        maxHeight: CGFloat = LiveHtmlSecurityPolicy.defaultMaxContentHeight,
        fullscreen: Bool = false,
        allowedFrameDomains: [String] = [],
        pool: LiveHtmlWebViewPoolCoordinator = .shared,
        mcpChannel: LiveHtmlMcpChannel? = nil,
        onOpenExternalURL: ((URL) -> Void)? = nil,
        onExpand: ((LiveHtmlExpandPayload) -> Void)? = nil,
        onMcpAppMessage: ((McpAppBridgeMessage) -> Void)? = nil
    ) {
        self.fragment = fragment
        self.sourceURL = sourceURL
        self.mode = mode
        self.isFinal = isFinal
        self.chromeStyle = chromeStyle
        self.title = title
        self.explicitSlotID = slotID
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.fullscreen = fullscreen
        self.allowedFrameDomains = allowedFrameDomains
        self._pool = ObservedObject(wrappedValue: pool)
        self.mcpChannel = mcpChannel
        let cached = slotID.flatMap { pool.cachedHeight(for: $0) }
        let initial = cached ?? LiveHtmlSecurityPolicy.defaultInitialHeight
        self._measuredHeight = State(initialValue: LiveHtmlSecurityPolicy.clampContentHeight(initial, minHeight: minHeight, maxHeight: maxHeight))
        self.onOpenExternalURL = onOpenExternalURL
        self.onExpand = onExpand
        self.onMcpAppMessage = onMcpAppMessage
    }

    private var effectiveSlotID: String {
        if let explicitSlotID, !explicitSlotID.isEmpty {
            return explicitSlotID
        }
        return "\(mode.rawValue):\(generatedSlotID)"
    }

    public var body: some View {
        let slotKey = effectiveSlotID
        let isSlotActive = fullscreen || pool.isActive(slotID: slotKey)
        let displayTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? title!
            : mode.displayTitle
        let showCardChrome = !fullscreen && chromeStyle == .card

        let content = VStack(alignment: .leading, spacing: 0) {
            if showCardChrome {
                headerBar(displayTitle: displayTitle)
                Rectangle()
                    .fill(palette.hairlineColor)
                    .frame(height: GoatTokens.Layout.hairlineWidth)
            }

            ZStack {
                if didCrash {
                    crashFallbackView(displayTitle: displayTitle)
                } else if !isSlotActive {
                    evictedPlaceholderView(displayTitle: displayTitle, slotKey: slotKey)
                } else {
                    #if canImport(WebKit)
                    HardenedWebViewRepresentable(
                        fragment: fragment,
                        sourceURL: sourceURL,
                        palette: palette,
                        colorScheme: colorScheme,
                        mode: mode,
                        isFinal: isFinal,
                        fullscreen: fullscreen,
                        bridgeSecret: bridgeSecret,
                        reloadGeneration: reloadGeneration,
                        allowedFrameDomains: allowedFrameDomains,
                        mcpChannel: mcpChannel,
                        onHeightChange: { rawHeight in
                            let clamped = LiveHtmlSecurityPolicy.clampContentHeight(
                                rawHeight,
                                minHeight: minHeight,
                                maxHeight: maxHeight
                            )
                            if abs(clamped - measuredHeight) >= 1 {
                                measuredHeight = clamped
                                pool.recordHeight(clamped, for: slotKey)
                            }
                        },
                        onReady: {
                            isReady = true
                        },
                        onOpenExternalURL: onOpenExternalURL,
                        onMcpAppMessage: { msg in
                            if case .sizeChanged(let h) = msg {
                                let clamped = LiveHtmlSecurityPolicy.clampContentHeight(h, minHeight: minHeight, maxHeight: maxHeight)
                                if abs(clamped - measuredHeight) >= 1 {
                                    measuredHeight = clamped
                                    pool.recordHeight(clamped, for: slotKey)
                                }
                            } else if case .openLink(let url) = msg {
                                onOpenExternalURL?(url)
                            }
                            onMcpAppMessage?(msg)
                        },
                        onProcessTerminated: {
                            didCrash = true
                        }
                    )
                    // Recreate WKWebView + WKWebViewConfiguration whenever mode/sourceURL/reloadGeneration changes
                    // so construction-only rules (static SVG vs interactive vs asset URI vs MCP relay) always match.
                    .id("\(mode.rawValue):\(sourceURL?.absoluteString ?? "inline"):\(reloadGeneration)")
                    .opacity(isReady ? 1.0 : 0.0)
                    .animation(.easeOut(duration: 0.14), value: isReady)

                    if !isReady {
                        ProgressView()
                            .tint(palette.primary.color)
                    }
                    #else
                    Text("WebKit rendering is unavailable on this platform.")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(palette.foregroundMuted.color)
                        .padding(14)
                    #endif
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: fullscreen ? nil : measuredHeight)
            .frame(maxHeight: fullscreen ? .infinity : nil)
        }

        Group {
            if showCardChrome {
                content.goatCardStyle(palette, radius: GoatTokens.Radius.card)
            } else {
                content
            }
        }
        .onAppear {
            if !fullscreen {
                pool.acquire(slotID: slotKey)
            }
        }
        .onChange(of: slotKey) { _, newSlot in
            if !fullscreen {
                isReady = false
                pool.acquire(slotID: newSlot)
                if let cached = pool.cachedHeight(for: newSlot) {
                    measuredHeight = LiveHtmlSecurityPolicy.clampContentHeight(cached, minHeight: minHeight, maxHeight: maxHeight)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(displayTitle) sandboxed visual")
    }

    private func headerBar(displayTitle: String) -> some View {
        HStack(spacing: 8) {
            Text(displayTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.foreground.color)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let onExpand {
                Button {
                    onExpand(LiveHtmlExpandPayload(title: displayTitle, mode: mode, fragment: fragment, sourceURL: sourceURL))
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.icon.color)
                        .goatMinTouchTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand \(displayTitle) fullscreen")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: GoatTokens.Layout.minTouchTarget)
    }

    private func evictedPlaceholderView(displayTitle: String, slotKey: String) -> some View {
        Button {
            isReady = false
            pool.acquire(slotID: slotKey)
        } label: {
            VStack(spacing: 4) {
                Text(displayTitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.foreground.color)
                    .lineLimit(1)
                Text("Tap to restore visual")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Restore \(displayTitle)")
    }

    private func crashFallbackView(displayTitle: String) -> some View {
        VStack(spacing: 8) {
            Text("Unable to render \(displayTitle)")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.foregroundMuted.color)
            Button {
                didCrash = false
                isReady = false
                bridgeSecret = LiveHtmlSecurityPolicy.generateBridgeSecret()
                reloadGeneration += 1
            } label: {
                Text("Reload")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.foreground.color)
                    .padding(.horizontal, 12)
                    .frame(minHeight: GoatTokens.Layout.minTouchTarget)
                    .background(palette.groupedCard.color)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

