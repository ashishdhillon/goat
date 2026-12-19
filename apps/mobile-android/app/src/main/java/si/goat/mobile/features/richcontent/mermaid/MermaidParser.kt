package si.goat.mobile.features.richcontent.mermaid

/**
 * Pure-Kotlin offline Mermaid parser ported from iOS
 * `apps/mobile-ios/Sources/Features/RichRenderers/MermaidDiagramView.swift`.
 *
 * Supports flowchart/graph (delegated to [MermaidFlowchartParser]), sequence, state, class, ER,
 * and xychart diagrams. Reports a descriptive [MermaidParseResult.Error] for unknown types,
 * malformed syntax, unsupported block constructs, or sources over [MAX_MERMAID_SOURCE_CHARACTERS].
 */
object MermaidParser {
    private val SEQUENCE_MSG_REGEX =
        Regex("""^([^:\-\s]+)\s*(-->>|->>|-->|->)\s*([^:\-\s]+)\s*:\s*(.+)$""")

    private val STATE_EDGE_REGEX =
        Regex("""^(\[\*\]|[A-Za-z0-9_.-]+)\s*-->\s*(\[\*\]|[A-Za-z0-9_.-]+)(?:\s*:\s*(.+))?$""")

    private val CLASS_REL_REGEX =
        Regex("""^([A-Za-z0-9_]+)\s*(<\|--|\*--|o--|-->|\.\.>|--)\s*([A-Za-z0-9_]+)(?:\s*:\s*(.+))?$""")

    private val ER_REL_REGEX =
        Regex("""^([A-Za-z0-9_-]+)\s+([|o}\]{]+[\-.]+[|o}\]{]+)\s+([A-Za-z0-9_-]+)(?:\s*:\s*(.+))?$""")

    fun parse(rawSource: String): MermaidParseResult {
        val trimmed = rawSource.trim()
        if (trimmed.isEmpty()) {
            return MermaidParseResult.Error("Empty diagram source.")
        }
        if (trimmed.length > MAX_MERMAID_SOURCE_CHARACTERS) {
            return MermaidParseResult.Error(
                "Diagram exceeds source size limit ($MAX_MERMAID_SOURCE_CHARACTERS characters).",
            )
        }

        val cleanLines = strippedLines(trimmed)
        val rawFirstLine = cleanLines.firstOrNull()
            ?: return MermaidParseResult.Error("Empty diagram source.")

        val headerParts = MermaidFlowchartParser.splitTopLevelStatements(rawFirstLine, ';')
            .filter { it.isNotEmpty() }
        val firstLine = headerParts.firstOrNull()
            ?: return MermaidParseResult.Error("Empty diagram source.")
        val headerLower = firstLine.lowercase()
        val bodyLines = headerParts.drop(1) + cleanLines.drop(1)

        return when {
            headerLower.startsWith("flowchart") || headerLower.startsWith("graph") -> {
                val direction = parseDirection(firstLine)
                MermaidFlowchartParser.parse(bodyLines, direction, rawSource)
            }
            headerLower.startsWith("sequencediagram") -> parseSequence(bodyLines, rawSource)
            headerLower.startsWith("statediagram") -> parseStateDiagram(bodyLines, rawSource)
            headerLower.startsWith("classdiagram") -> parseClassDiagram(bodyLines, rawSource)
            headerLower.startsWith("erdiagram") -> parseERDiagram(bodyLines, rawSource)
            headerLower.startsWith("xychart") -> parseXYChart(bodyLines, rawSource)
            else -> {
                val token = firstLine.split(Regex("\\s+")).firstOrNull().orEmpty()
                MermaidParseResult.Error("Unsupported diagram type '$token'.")
            }
        }
    }

    private fun strippedLines(source: String): List<String> {
        val rawLines = source.replace("\r\n", "\n").replace('\r', '\n').split('\n')
        val result = mutableListOf<String>()
        var inFrontmatter = false
        var sawNonEmpty = false

        for (rawLine in rawLines) {
            val trimmed = rawLine.trim()
            if (trimmed.isEmpty()) continue
            if (!sawNonEmpty && trimmed == "---") {
                inFrontmatter = true
                sawNonEmpty = true
                continue
            }
            if (inFrontmatter) {
                if (trimmed == "---") inFrontmatter = false
                continue
            }
            sawNonEmpty = true
            if (trimmed.startsWith("%%")) continue
            result.add(trimmed)
        }
        return result
    }

    private fun parseDirection(header: String): MermaidFlowDirection {
        val tokens = header.split(Regex("\\s+")).map { it.uppercase() }
        if (tokens.size >= 2) {
            return when (tokens[1]) {
                "LR" -> MermaidFlowDirection.LEFT_RIGHT
                "RL" -> MermaidFlowDirection.RIGHT_LEFT
                "BT" -> MermaidFlowDirection.BOTTOM_TOP
                "TD", "TB" -> MermaidFlowDirection.TOP_DOWN
                else -> MermaidFlowDirection.TOP_DOWN
            }
        }
        return MermaidFlowDirection.TOP_DOWN
    }

    private fun parseSequence(lines: List<String>, rawSource: String): MermaidParseResult {
        val participants = mutableListOf<String>()
        val messages = mutableListOf<MermaidSequenceMessage>()

        fun addParticipant(name: String) {
            val cleaned = name.trim()
            if (cleaned.isNotEmpty() && cleaned !in participants) {
                participants.add(cleaned)
            }
        }

        for (line in lines) {
            val lower = line.lowercase()
            if (
                lower.startsWith("alt ") || lower.startsWith("opt ") ||
                lower.startsWith("loop ") || lower.startsWith("par ") ||
                lower.startsWith("rect ") || lower.startsWith("critical ")
            ) {
                return MermaidParseResult.Error("Unsupported sequence block in '$line'.")
            }
            if (lower.startsWith("participant ") || lower.startsWith("actor ")) {
                val rest = line.split(Regex("\\s+"), limit = 2).getOrNull(1).orEmpty()
                val aliasFirst = rest.split(" as ", ignoreCase = true).firstOrNull().orEmpty()
                addParticipant(aliasFirst.ifEmpty { rest })
                continue
            }
            val match = SEQUENCE_MSG_REGEX.matchEntire(line)
            if (match != null) {
                val sender = match.groupValues[1].trim()
                val op = match.groupValues[2]
                val receiver = match.groupValues[3].trim()
                val label = match.groupValues[4].trim()
                addParticipant(sender)
                addParticipant(receiver)
                messages.add(
                    MermaidSequenceMessage(
                        id = "seq-${messages.size}",
                        sender = sender,
                        receiver = receiver,
                        label = label,
                        isDashed = op.startsWith("--"),
                    ),
                )
            }
        }

        if (participants.isEmpty() && messages.isEmpty()) {
            return MermaidParseResult.Error("Parse error: sequence diagram has no participants or messages.")
        }
        return MermaidParseResult.Ready(
            ParsedMermaidDiagram(
                diagramType = MermaidDiagramType.SEQUENCE,
                participants = participants,
                sequenceMessages = messages,
                rawSource = rawSource,
            ),
        )
    }

    private fun parseStateDiagram(lines: List<String>, rawSource: String): MermaidParseResult {
        val nodesById = LinkedHashMap<String, MermaidNode>()
        val edges = mutableListOf<MermaidEdge>()

        fun registerState(raw: String): String {
            val id = if (raw == "[*]") "Start/End" else raw
            if (id !in nodesById) {
                nodesById[id] = MermaidNode(
                    id = id,
                    label = id,
                    shape = if (raw == "[*]") MermaidNodeShape.CIRCLE else MermaidNodeShape.ROUNDED,
                )
            }
            return id
        }

        for (line in lines) {
            if (line.contains('{')) {
                return MermaidParseResult.Error("Unsupported composite state block.")
            }
            val match = STATE_EDGE_REGEX.matchEntire(line) ?: continue
            val fromId = registerState(match.groupValues[1])
            val toId = registerState(match.groupValues[2])
            val label = match.groupValues[3].trim().takeIf { it.isNotEmpty() }
            edges.add(
                MermaidEdge(
                    id = "state-${edges.size}",
                    fromId = fromId,
                    toId = toId,
                    label = label,
                ),
            )
        }

        val nodes = nodesById.values.toList()
        if (nodes.isEmpty() && edges.isEmpty()) {
            return MermaidParseResult.Error("Parse error: state diagram has no transitions.")
        }
        return MermaidParseResult.Ready(
            ParsedMermaidDiagram(
                diagramType = MermaidDiagramType.STATE,
                nodes = nodes,
                edges = edges,
                rawSource = rawSource,
            ),
        )
    }

    private fun parseClassDiagram(lines: List<String>, rawSource: String): MermaidParseResult {
        val nodesById = LinkedHashMap<String, MermaidNode>()
        val edges = mutableListOf<MermaidEdge>()

        fun registerClass(name: String) {
            val cleaned = name.trim()
            if (cleaned.isNotEmpty() && cleaned !in nodesById) {
                nodesById[cleaned] = MermaidNode(
                    id = cleaned,
                    label = cleaned,
                    shape = MermaidNodeShape.RECTANGLE,
                )
            }
        }

        for (line in lines) {
            val match = CLASS_REL_REGEX.matchEntire(line)
            if (match != null) {
                val left = match.groupValues[1]
                val op = match.groupValues[2]
                val right = match.groupValues[3]
                val label = match.groupValues[4].trim().takeIf { it.isNotEmpty() }
                registerClass(left)
                registerClass(right)
                edges.add(
                    MermaidEdge(
                        id = "cls-${edges.size}",
                        fromId = left,
                        toId = right,
                        label = label ?: op,
                        isDashed = op.contains('.'),
                    ),
                )
            } else if (line.startsWith("class ")) {
                val name = line.drop(6).split(Regex("""[\s{]""")).firstOrNull().orEmpty()
                registerClass(name)
            } else if (line.contains(':')) {
                val name = line.substringBefore(':')
                registerClass(name)
            }
        }

        val nodes = nodesById.values.toList()
        if (nodes.isEmpty() && edges.isEmpty()) {
            return MermaidParseResult.Error("Parse error: class diagram has no classes.")
        }
        return MermaidParseResult.Ready(
            ParsedMermaidDiagram(
                diagramType = MermaidDiagramType.CLASS_DIAGRAM,
                nodes = nodes,
                edges = edges,
                rawSource = rawSource,
            ),
        )
    }

    private fun parseERDiagram(lines: List<String>, rawSource: String): MermaidParseResult {
        val nodesById = LinkedHashMap<String, MermaidNode>()
        val edges = mutableListOf<MermaidEdge>()

        fun registerEntity(name: String) {
            val cleaned = name.trim()
            if (cleaned.isNotEmpty() && cleaned !in nodesById) {
                nodesById[cleaned] = MermaidNode(
                    id = cleaned,
                    label = cleaned,
                    shape = MermaidNodeShape.RECTANGLE,
                )
            }
        }

        for (line in lines) {
            val match = ER_REL_REGEX.matchEntire(line) ?: continue
            val left = match.groupValues[1]
            val rel = match.groupValues[2]
            val right = match.groupValues[3]
            val label = match.groupValues[4].trim('"', '\'', ' ').takeIf { it.isNotEmpty() }
            registerEntity(left)
            registerEntity(right)
            edges.add(
                MermaidEdge(
                    id = "er-${edges.size}",
                    fromId = left,
                    toId = right,
                    label = label ?: rel,
                    isDashed = rel.contains('.'),
                ),
            )
        }

        val nodes = nodesById.values.toList()
        if (nodes.isEmpty() && edges.isEmpty()) {
            return MermaidParseResult.Error("Parse error: ER diagram has no entities.")
        }
        return MermaidParseResult.Ready(
            ParsedMermaidDiagram(
                diagramType = MermaidDiagramType.ER_DIAGRAM,
                nodes = nodes,
                edges = edges,
                rawSource = rawSource,
            ),
        )
    }

    private fun parseXYChart(lines: List<String>, rawSource: String): MermaidParseResult {
        var title: String? = null
        val labels = mutableListOf<String>()
        val series = mutableListOf<MermaidXYSeries>()

        for (line in lines) {
            val lower = line.lowercase()
            when {
                lower.startsWith("title ") -> {
                    title = line.drop(6).trim('"', '\'', ' ')
                }
                lower.startsWith("x-axis") -> {
                    extractBracketList(line)?.let { items ->
                        labels.clear()
                        labels.addAll(items.map { it.trim('"', '\'', ' ') })
                    }
                }
                lower.startsWith("bar") -> {
                    val values = extractBracketList(line)
                        ?.mapNotNull { it.trim().toDoubleOrNull() }
                        ?.filter { it.isFinite() }
                        .orEmpty()
                    if (values.isNotEmpty()) {
                        series.add(MermaidXYSeries("xy-${series.size}", MermaidXYSeriesKind.BAR, values))
                    }
                }
                lower.startsWith("line") -> {
                    val values = extractBracketList(line)
                        ?.mapNotNull { it.trim().toDoubleOrNull() }
                        ?.filter { it.isFinite() }
                        .orEmpty()
                    if (values.isNotEmpty()) {
                        series.add(MermaidXYSeries("xy-${series.size}", MermaidXYSeriesKind.LINE, values))
                    }
                }
            }
        }

        if (series.isEmpty()) {
            return MermaidParseResult.Error("Parse error: XY chart has no bar or line series.")
        }

        val maxCount = series.maxOf { it.values.size }
        while (labels.size < maxCount) {
            labels.add("#${labels.size + 1}")
        }

        return MermaidParseResult.Ready(
            ParsedMermaidDiagram(
                diagramType = MermaidDiagramType.XY_CHART,
                title = title,
                xyLabels = labels,
                xySeries = series,
                rawSource = rawSource,
            ),
        )
    }

    private fun extractBracketList(line: String): List<String>? {
        val open = line.indexOf('[')
        if (open == -1) return null
        val close = line.indexOf(']', open + 1)
        if (close <= open) return null
        return line.substring(open + 1, close).split(',').map { it.trim() }
    }
}
