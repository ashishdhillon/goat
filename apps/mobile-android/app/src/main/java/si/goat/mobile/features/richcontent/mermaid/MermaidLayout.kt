package si.goat.mobile.features.richcontent.mermaid

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

data class MermaidPoint(
    val x: Float,
    val y: Float,
)

data class MermaidRect(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
) {
    val width: Float get() = right - left
    val height: Float get() = bottom - top
    val centerX: Float get() = (left + right) / 2f
    val centerY: Float get() = (top + bottom) / 2f
}

data class PositionedNode(
    val node: MermaidNode,
    val rect: MermaidRect,
)

data class PositionedEdge(
    val edge: MermaidEdge,
    val start: MermaidPoint,
    val control: MermaidPoint,
    val end: MermaidPoint,
    val labelCenter: MermaidPoint?,
)

data class PositionedParticipant(
    val name: String,
    val topRect: MermaidRect,
    val bottomRect: MermaidRect,
    val lifelineX: Float,
)

data class PositionedSequenceMessage(
    val message: MermaidSequenceMessage,
    val fromX: Float,
    val toX: Float,
    val y: Float,
    val isSelf: Boolean,
)

data class PositionedXYBar(
    val rect: MermaidRect,
    val seriesIndex: Int,
)

data class PositionedXYLineSeries(
    val seriesIndex: Int,
    val points: List<MermaidPoint>,
)

data class PositionedXYTick(
    val label: String,
    val y: Float,
)

sealed interface MermaidLayout {
    val width: Float
    val height: Float

    data class GraphLayout(
        override val width: Float,
        override val height: Float,
        val direction: MermaidFlowDirection,
        val nodes: List<PositionedNode>,
        val edges: List<PositionedEdge>,
    ) : MermaidLayout

    data class SequenceLayout(
        override val width: Float,
        override val height: Float,
        val participants: List<PositionedParticipant>,
        val messages: List<PositionedSequenceMessage>,
    ) : MermaidLayout

    data class XYChartLayout(
        override val width: Float,
        override val height: Float,
        val title: String?,
        val titleY: Float,
        val plotRect: MermaidRect,
        val yTicks: List<PositionedXYTick>,
        val xLabels: List<Pair<String, Float>>,
        val bars: List<PositionedXYBar>,
        val lines: List<PositionedXYLineSeries>,
    ) : MermaidLayout
}

/**
 * Pure-Kotlin deterministic layout engine producing intrinsic coordinates in logical units for
 * all supported Mermaid diagram families. Both inline Compose Canvas and 3072px Bitmap export
 * scale this layout uniformly while keeping exact aspect ratio.
 */
object MermaidLayoutEngine {
    private const val CANVAS_PAD = 24f
    private const val CHAR_WIDTH_ESTIMATE = 7.6f
    private const val NODE_MIN_W = 86f
    private const val NODE_MAX_W = 210f
    private const val NODE_H = 42f
    private const val DIAMOND_H = 62f
    private const val CIRCLE_MIN_SIZE = 54f
    private const val LAYER_GAP = 64f
    private const val SIBLING_GAP = 28f

    fun layout(diagram: ParsedMermaidDiagram): MermaidLayout = when (diagram.diagramType) {
        MermaidDiagramType.SEQUENCE -> layoutSequence(diagram)
        MermaidDiagramType.XY_CHART -> layoutXYChart(diagram)
        else -> layoutGraph(diagram)
    }

    private fun layoutGraph(diagram: ParsedMermaidDiagram): MermaidLayout.GraphLayout {
        val nodes = diagram.nodes
        if (nodes.isEmpty()) {
            return MermaidLayout.GraphLayout(
                width = 200f,
                height = 80f,
                direction = diagram.direction,
                nodes = emptyList(),
                edges = emptyList(),
            )
        }

        val ranks = computeRanks(nodes, diagram.edges)
        val maxRank = ranks.values.maxOrNull() ?: 0
        val layerIndices = if (
            diagram.direction == MermaidFlowDirection.BOTTOM_TOP ||
            diagram.direction == MermaidFlowDirection.RIGHT_LEFT
        ) {
            (maxRank downTo 0).toList()
        } else {
            (0..maxRank).toList()
        }

        val grouped = layerIndices.map { rank ->
            nodes.filter { (ranks[it.id] ?: 0) == rank }
        }.filter { it.isNotEmpty() }

        val nodeSizes = nodes.associate { it.id to measureNode(it) }
        val isHorizontal = diagram.direction.isHorizontal

        val positionedById = LinkedHashMap<String, PositionedNode>()
        val totalWidth: Float
        val totalHeight: Float

        if (isHorizontal) {
            val layerWidths = grouped.map { layer -> layer.maxOf { nodeSizes.getValue(it.id).first } }
            val layerHeights = grouped.map { layer ->
                layer.sumOf { nodeSizes.getValue(it.id).second.toDouble() }.toFloat() +
                    SIBLING_GAP * max(0, layer.size - 1)
            }
            val contentH = layerHeights.maxOrNull() ?: NODE_H
            val contentW = layerWidths.sum() + LAYER_GAP * max(0, grouped.size - 1)
            totalWidth = contentW + CANVAS_PAD * 2f
            totalHeight = contentH + CANVAS_PAD * 2f

            var cursorX = CANVAS_PAD
            for (layerIdx in grouped.indices) {
                val layer = grouped[layerIdx]
                val colW = layerWidths[layerIdx]
                val colH = layerHeights[layerIdx]
                var cursorY = CANVAS_PAD + (contentH - colH) / 2f
                for (node in layer) {
                    val (w, h) = nodeSizes.getValue(node.id)
                    val left = cursorX + (colW - w) / 2f
                    positionedById[node.id] = PositionedNode(
                        node = node,
                        rect = MermaidRect(left, cursorY, left + w, cursorY + h),
                    )
                    cursorY += h + SIBLING_GAP
                }
                cursorX += colW + LAYER_GAP
            }
        } else {
            val layerHeights = grouped.map { layer -> layer.maxOf { nodeSizes.getValue(it.id).second } }
            val layerWidths = grouped.map { layer ->
                layer.sumOf { nodeSizes.getValue(it.id).first.toDouble() }.toFloat() +
                    SIBLING_GAP * max(0, layer.size - 1)
            }
            val contentW = layerWidths.maxOrNull() ?: NODE_MIN_W
            val contentH = layerHeights.sum() + LAYER_GAP * max(0, grouped.size - 1)
            totalWidth = contentW + CANVAS_PAD * 2f
            totalHeight = contentH + CANVAS_PAD * 2f

            var cursorY = CANVAS_PAD
            for (layerIdx in grouped.indices) {
                val layer = grouped[layerIdx]
                val rowH = layerHeights[layerIdx]
                val rowW = layerWidths[layerIdx]
                var cursorX = CANVAS_PAD + (contentW - rowW) / 2f
                for (node in layer) {
                    val (w, h) = nodeSizes.getValue(node.id)
                    val top = cursorY + (rowH - h) / 2f
                    positionedById[node.id] = PositionedNode(
                        node = node,
                        rect = MermaidRect(cursorX, top, cursorX + w, top + h),
                    )
                    cursorX += w + SIBLING_GAP
                }
                cursorY += rowH + LAYER_GAP
            }
        }

        val positionedEdges = diagram.edges.mapNotNull { edge ->
            val from = positionedById[edge.fromId]?.rect ?: return@mapNotNull null
            val to = positionedById[edge.toId]?.rect ?: return@mapNotNull null
            routeEdge(edge, from, to, diagram.direction)
        }

        return MermaidLayout.GraphLayout(
            width = max(totalWidth, 160f),
            height = max(totalHeight, 96f),
            direction = diagram.direction,
            nodes = positionedById.values.toList(),
            edges = positionedEdges,
        )
    }

    private fun computeRanks(nodes: List<MermaidNode>, edges: List<MermaidEdge>): Map<String, Int> {
        val rank = LinkedHashMap<String, Int>()
        val inDegree = LinkedHashMap<String, Int>()
        val outgoing = LinkedHashMap<String, MutableList<String>>()
        for (node in nodes) {
            rank[node.id] = 0
            inDegree[node.id] = 0
            outgoing[node.id] = mutableListOf()
        }
        for (edge in edges) {
            if (edge.fromId == edge.toId) continue
            if (edge.fromId in outgoing && edge.toId in inDegree) {
                outgoing.getValue(edge.fromId).add(edge.toId)
                inDegree[edge.toId] = inDegree.getValue(edge.toId) + 1
            }
        }

        val queue = ArrayDeque<String>()
        for ((id, deg) in inDegree) {
            if (deg == 0) queue.addLast(id)
        }
        if (queue.isEmpty() && nodes.isNotEmpty()) {
            queue.addLast(nodes.first().id)
        }

        val visitedCount = mutableMapOf<String, Int>()
        val maxRankAllowed = max(0, nodes.size - 1)
        while (queue.isNotEmpty()) {
            val current = queue.removeFirst()
            val curRank = rank.getValue(current)
            for (next in outgoing[current].orEmpty()) {
                val candidate = min(curRank + 1, maxRankAllowed)
                if (candidate > rank.getValue(next)) {
                    val visits = (visitedCount[next] ?: 0) + 1
                    if (visits <= nodes.size) {
                        visitedCount[next] = visits
                        rank[next] = candidate
                        queue.addLast(next)
                    }
                }
            }
        }
        return rank
    }

    private fun measureNode(node: MermaidNode): Pair<Float, Float> {
        val textW = node.label.length * CHAR_WIDTH_ESTIMATE
        return when (node.shape) {
            MermaidNodeShape.DIAMOND -> {
                val w = (textW + 52f).coerceIn(104f, NODE_MAX_W + 24f)
                w to DIAMOND_H
            }
            MermaidNodeShape.CIRCLE -> {
                val size = (textW + 24f).coerceIn(CIRCLE_MIN_SIZE, 96f)
                size to size
            }
            else -> {
                val w = (textW + 28f).coerceIn(NODE_MIN_W, NODE_MAX_W)
                w to NODE_H
            }
        }
    }

    private fun routeEdge(
        edge: MermaidEdge,
        from: MermaidRect,
        to: MermaidRect,
        direction: MermaidFlowDirection,
    ): PositionedEdge {
        if (edge.fromId == edge.toId) {
            val start = MermaidPoint(from.right, from.centerY - 8f)
            val end = MermaidPoint(from.right, from.centerY + 8f)
            val control = MermaidPoint(from.right + 44f, from.centerY)
            return PositionedEdge(
                edge = edge,
                start = start,
                control = control,
                end = end,
                labelCenter = edge.label?.let { MermaidPoint(from.right + 36f, from.centerY) },
            )
        }

        val isHorizontal = direction.isHorizontal
        val forward = when (direction) {
            MermaidFlowDirection.LEFT_RIGHT -> to.centerX >= from.centerX
            MermaidFlowDirection.RIGHT_LEFT -> to.centerX <= from.centerX
            MermaidFlowDirection.TOP_DOWN -> to.centerY >= from.centerY
            MermaidFlowDirection.BOTTOM_TOP -> to.centerY <= from.centerY
        }

        val start: MermaidPoint
        val end: MermaidPoint
        if (isHorizontal) {
            if (to.centerX >= from.centerX) {
                start = MermaidPoint(from.right, from.centerY)
                end = MermaidPoint(to.left, to.centerY)
            } else {
                start = MermaidPoint(from.left, from.centerY)
                end = MermaidPoint(to.right, to.centerY)
            }
        } else {
            if (to.centerY >= from.centerY) {
                start = MermaidPoint(from.centerX, from.bottom)
                end = MermaidPoint(to.centerX, to.top)
            } else {
                start = MermaidPoint(from.centerX, from.top)
                end = MermaidPoint(to.centerX, to.bottom)
            }
        }

        val midX = (start.x + end.x) / 2f
        val midY = (start.y + end.y) / 2f
        val bend = if (!forward) 28f else 0f
        val control = if (isHorizontal) {
            MermaidPoint(midX, midY - bend)
        } else {
            MermaidPoint(midX + bend, midY)
        }
        val labelPt = edge.label?.let {
            MermaidPoint(
                x = 0.25f * start.x + 0.5f * control.x + 0.25f * end.x,
                y = 0.25f * start.y + 0.5f * control.y + 0.25f * end.y,
            )
        }

        return PositionedEdge(
            edge = edge,
            start = start,
            control = control,
            end = end,
            labelCenter = labelPt,
        )
    }

    private fun layoutSequence(diagram: ParsedMermaidDiagram): MermaidLayout.SequenceLayout {
        val participants = diagram.participants.ifEmpty { listOf("Actor") }
        val boxW = participants.maxOf { (it.length * CHAR_WIDTH_ESTIMATE + 28f).coerceIn(88f, 150f) }
        val boxH = 38f
        val colGap = 36f
        val rowStep = 44f
        val topY = CANVAS_PAD
        val messagesStartY = topY + boxH + 30f
        val bottomBoxY = messagesStartY + max(1, diagram.sequenceMessages.size) * rowStep + 14f

        val positionedParticipants = participants.mapIndexed { idx, name ->
            val left = CANVAS_PAD + idx * (boxW + colGap)
            val topRect = MermaidRect(left, topY, left + boxW, topY + boxH)
            val bottomRect = MermaidRect(left, bottomBoxY, left + boxW, bottomBoxY + boxH)
            PositionedParticipant(
                name = name,
                topRect = topRect,
                bottomRect = bottomRect,
                lifelineX = topRect.centerX,
            )
        }

        val lifelineByName = positionedParticipants.associate { it.name to it.lifelineX }
        val positionedMessages = diagram.sequenceMessages.mapIndexed { idx, msg ->
            val fromX = lifelineByName[msg.sender] ?: positionedParticipants.first().lifelineX
            val toX = lifelineByName[msg.receiver] ?: positionedParticipants.last().lifelineX
            PositionedSequenceMessage(
                message = msg,
                fromX = fromX,
                toX = toX,
                y = messagesStartY + idx * rowStep,
                isSelf = msg.sender == msg.receiver,
            )
        }

        val width = CANVAS_PAD * 2f + participants.size * boxW + max(0, participants.size - 1) * colGap
        val height = bottomBoxY + boxH + CANVAS_PAD
        return MermaidLayout.SequenceLayout(
            width = max(width, 220f),
            height = max(height, 140f),
            participants = positionedParticipants,
            messages = positionedMessages,
        )
    }

    private fun layoutXYChart(diagram: ParsedMermaidDiagram): MermaidLayout.XYChartLayout {
        val pointCount = max(
            diagram.xyLabels.size,
            diagram.xySeries.maxOfOrNull { it.values.size } ?: 1,
        ).coerceAtLeast(1)

        val leftAxisW = 48f
        val rightPad = 24f
        val titleSpace = if (!diagram.title.isNullOrBlank()) 32f else 0f
        val topPad = CANVAS_PAD + titleSpace
        val bottomAxisH = 34f
        val plotW = max(240f, pointCount * 64f)
        val plotH = 160f
        val plotRect = MermaidRect(
            left = CANVAS_PAD + leftAxisW,
            top = topPad,
            right = CANVAS_PAD + leftAxisW + plotW,
            bottom = topPad + plotH,
        )

        val allValues = diagram.xySeries.flatMap { it.values }
        val rawMin = min(0.0, allValues.minOrNull() ?: 0.0)
        val rawMax = max(1.0, allValues.maxOrNull() ?: 1.0)
        val span = max(1e-6, rawMax - rawMin)

        fun valueToY(v: Double): Float {
            val norm = ((v - rawMin) / span).toFloat().coerceIn(0f, 1f)
            return plotRect.bottom - norm * plotRect.height
        }

        val tickCount = 4
        val yTicks = (0..tickCount).map { step ->
            val frac = step.toDouble() / tickCount
            val value = rawMin + frac * span
            val label = if (abs(value - value.toLong()) < 1e-6) {
                value.toLong().toString()
            } else {
                String.format(java.util.Locale.US, "%.1f", value)
            }
            PositionedXYTick(label = label, y = valueToY(value))
        }

        val stepX = plotRect.width / pointCount
        val xLabels = (0 until pointCount).map { idx ->
            val label = diagram.xyLabels.getOrElse(idx) { "#${idx + 1}" }
            label to (plotRect.left + (idx + 0.5f) * stepX)
        }

        val barSeries = diagram.xySeries.withIndex().filter { it.value.kind == MermaidXYSeriesKind.BAR }
        val lineSeries = diagram.xySeries.withIndex().filter { it.value.kind == MermaidXYSeriesKind.LINE }
        val zeroY = valueToY(0.0)
        val bars = mutableListOf<PositionedXYBar>()

        if (barSeries.isNotEmpty()) {
            val groupW = stepX * 0.68f
            val singleW = (groupW / barSeries.size).coerceAtLeast(6f)
            for ((slotIdx, indexedSeries) in barSeries.withIndex()) {
                for ((i, value) in indexedSeries.value.values.withIndex()) {
                    val groupLeft = plotRect.left + (i + 0.5f) * stepX - groupW / 2f
                    val barLeft = groupLeft + slotIdx * singleW
                    val barY = valueToY(value)
                    val top = min(zeroY, barY)
                    val bottom = max(zeroY, barY).coerceAtLeast(top + 3f)
                    bars.add(
                        PositionedXYBar(
                            rect = MermaidRect(barLeft + 1.5f, top, barLeft + singleW - 1.5f, bottom),
                            seriesIndex = indexedSeries.index,
                        ),
                    )
                }
            }
        }

        val lines = lineSeries.map { indexedSeries ->
            val pts = indexedSeries.value.values.mapIndexed { i, value ->
                MermaidPoint(
                    x = plotRect.left + (i + 0.5f) * stepX,
                    y = valueToY(value),
                )
            }
            PositionedXYLineSeries(seriesIndex = indexedSeries.index, points = pts)
        }

        return MermaidLayout.XYChartLayout(
            width = plotRect.right + rightPad,
            height = plotRect.bottom + bottomAxisH + CANVAS_PAD,
            title = diagram.title,
            titleY = CANVAS_PAD + 14f,
            plotRect = plotRect,
            yTicks = yTicks,
            xLabels = xLabels,
            bars = bars,
            lines = lines,
        )
    }
}
