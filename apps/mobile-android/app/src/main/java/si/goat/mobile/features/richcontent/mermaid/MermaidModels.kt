package si.goat.mobile.features.richcontent.mermaid

import androidx.compose.ui.graphics.Color
import si.goat.mobile.ui.theme.GoatColorTokens

/** Source character limit matching Pele's 50,000 character guard (`mermaidDiagrams.test.ts`). */
const val MAX_MERMAID_SOURCE_CHARACTERS: Int = 50_000

/** Fullscreen export longest side in pixels matching RN `EXPORT_LONGEST_SIDE = 3072` (`MermaidCodeBlock.tsx:22`). */
const val MERMAID_EXPORT_LONGEST_SIDE_PX: Int = 3072

/** Supported Mermaid diagram families matching iOS `MermaidDiagramView.swift` and DESIGN.md. */
enum class MermaidDiagramType(val displayName: String) {
    FLOWCHART("Flowchart"),
    SEQUENCE("Sequence"),
    STATE("State"),
    CLASS_DIAGRAM("Class"),
    ER_DIAGRAM("ER Diagram"),
    XY_CHART("XY Chart"),
    UNKNOWN("Diagram"),
}

/** Flow direction parsed from `flowchart TD|TB|LR|BT|RL` or `graph ...`. */
enum class MermaidFlowDirection(val code: String) {
    TOP_DOWN("TD"),
    LEFT_RIGHT("LR"),
    BOTTOM_TOP("BT"),
    RIGHT_LEFT("RL"),
    ;

    val isHorizontal: Boolean
        get() = this == LEFT_RIGHT || this == RIGHT_LEFT
}

/** Node shape hint parsed from Mermaid flowchart/state node syntax. */
enum class MermaidNodeShape {
    RECTANGLE,
    ROUNDED,
    DIAMOND,
    CIRCLE,
    STADIUM,
}

data class MermaidNode(
    val id: String,
    val label: String,
    val shape: MermaidNodeShape = MermaidNodeShape.RECTANGLE,
)

data class MermaidEdge(
    val id: String,
    val fromId: String,
    val toId: String,
    val label: String? = null,
    val isDashed: Boolean = false,
)

data class MermaidSequenceMessage(
    val id: String,
    val sender: String,
    val receiver: String,
    val label: String,
    val isDashed: Boolean = false,
)

enum class MermaidXYSeriesKind {
    BAR,
    LINE,
}

data class MermaidXYSeries(
    val id: String,
    val kind: MermaidXYSeriesKind,
    val values: List<Double>,
)

data class ParsedMermaidDiagram(
    val diagramType: MermaidDiagramType,
    val direction: MermaidFlowDirection = MermaidFlowDirection.TOP_DOWN,
    val title: String? = null,
    val nodes: List<MermaidNode> = emptyList(),
    val edges: List<MermaidEdge> = emptyList(),
    val participants: List<String> = emptyList(),
    val sequenceMessages: List<MermaidSequenceMessage> = emptyList(),
    val xyLabels: List<String> = emptyList(),
    val xySeries: List<MermaidXYSeries> = emptyList(),
    val rawSource: String,
) {
    val xyValues: List<Double>
        get() = xySeries.firstOrNull()?.values.orEmpty()
}

/** Parse outcome mirroring RN `mermaidDiagrams.ts` (`ready` vs `error` with message). */
sealed interface MermaidParseResult {
    data class Ready(val diagram: ParsedMermaidDiagram) : MermaidParseResult
    data class Error(val message: String) : MermaidParseResult
}

/**
 * Pele CSS theme variables mapped from [GoatColorTokens] matching RN `MermaidCodeBlock.tsx:67-75`:
 * - `--pele-bg` = code block background (`groupedCard`)
 * - `--pele-fg` = text (`foreground`)
 * - `--pele-muted` = foreground @ 0.65 alpha
 * - `--pele-line` = foreground @ 0.55 alpha
 * - `--pele-surface` = foreground @ 0.06 alpha
 * - `--pele-surface-alt` = foreground @ 0.12 alpha
 * - `--pele-border` = foreground @ 0.28 alpha
 * - `--pele-accent` = link color (`link`)
 */
data class MermaidThemePalette(
    val background: Color,
    val foreground: Color,
    val muted: Color,
    val line: Color,
    val surface: Color,
    val surfaceAlt: Color,
    val border: Color,
    val accent: Color,
    val secondarySeries: Color,
    val tertiarySeries: Color,
) {
    companion object {
        fun from(colors: GoatColorTokens): MermaidThemePalette = MermaidThemePalette(
            background = colors.groupedCard,
            foreground = colors.foreground,
            muted = colors.foreground.copy(alpha = 0.65f),
            line = colors.foreground.copy(alpha = 0.55f),
            surface = colors.foreground.copy(alpha = 0.06f),
            surfaceAlt = colors.foreground.copy(alpha = 0.12f),
            border = colors.foreground.copy(alpha = 0.28f),
            accent = colors.link,
            secondarySeries = colors.statusOnline,
            tertiarySeries = colors.attention,
        )
    }
}
