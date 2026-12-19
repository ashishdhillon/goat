package si.goat.mobile.features.richcontent.markdown

/**
 * Block structure of assistant and artifact Markdown, the subset RN's native renderer draws
 * (`SelectableMarkdownText` / `EnrichedMarkdownText.tsx`): headings, paragraphs, bullet and ordered
 * lists, quotes, rules, GFM tables and fenced code. Fences keep their info string, whether they closed
 * and their source offset, which the rich fence renderers need (`splitLiveVisualBlocks`,
 * liveVisualBlocks.ts:58-180; `codeFenceRenderer`, codeBlockMarkdown.ts:80-91).
 */
sealed interface RichBlock {
    val sourceOffset: Int

    data class Heading(val level: Int, val text: String, override val sourceOffset: Int) : RichBlock
    data class Paragraph(val text: String, override val sourceOffset: Int) : RichBlock
    data class ListBlock(val ordered: Boolean, val start: Int, val items: List<String>, override val sourceOffset: Int) : RichBlock
    data class Quote(val text: String, override val sourceOffset: Int) : RichBlock
    data class Rule(override val sourceOffset: Int) : RichBlock
    data class Table(val header: List<String>, val rows: List<List<String>>, override val sourceOffset: Int) : RichBlock
    data class Fence(
        val info: String,
        val code: String,
        val closed: Boolean,
        override val sourceOffset: Int,
    ) : RichBlock {
        /** The first word of the info string, lower case (CommonMark language). */
        val language: String get() = info.trim().substringBefore(' ').substringBefore('\t').lowercase()

        /** The info string after the language (live-html and chart-json meta). */
        val meta: String get() = info.trim().let { t -> t.indexOfFirst { it == ' ' || it == '\t' }.let { if (it < 0) "" else t.substring(it + 1).trim() } }
    }
}

private val FENCE_OPEN = Regex("""^ {0,3}(`{3,}|~{3,})([^\r\n]*)$""")
private val HEADING = Regex("""^ {0,3}(#{1,6})(?:[ \t]+(.*?))?[ \t]*#*[ \t]*$""")
private val BULLET = Regex("""^ {0,3}([-*+])[ \t]+(.*)$""")
private val ORDERED = Regex("""^ {0,3}(\d{1,9})[.)][ \t]+(.*)$""")
private val RULE = Regex("""^ {0,3}((?:\*[ \t]*){3,}|(?:-[ \t]*){3,}|(?:_[ \t]*){3,})$""")
private val QUOTE = Regex("""^ {0,3}>[ ]?(.*)$""")
private val TABLE_DIVIDER = Regex("""^ {0,3}\|?[ \t]*:?-{1,}:?[ \t]*(\|[ \t]*:?-{1,}:?[ \t]*)*\|?[ \t]*$""")

/** CommonMark closing fence: 0-3 spaces, at least [minLength] of [fenceChar], then only spaces or tabs. */
internal fun isClosingFence(line: String, fenceChar: Char, minLength: Int): Boolean {
    var index = 0
    while (index < line.length && index < 3 && line[index] == ' ') index++
    var count = 0
    while (index < line.length && line[index] == fenceChar) {
        count++
        index++
    }
    if (count < minLength) return false
    return line.substring(index).all { it == ' ' || it == '\t' }
}

/** Splits [markdown] into blocks. An unclosed fence runs to the end, as RN draws a streaming fence. */
fun parseRichBlocks(markdown: String): List<RichBlock> {
    if (markdown.isEmpty()) return emptyList()
    val lines = mutableListOf<Pair<String, Int>>()
    var offset = 0
    for (raw in markdown.split('\n')) {
        lines += raw.removeSuffix("\r") to offset
        offset += raw.length + 1
    }
    val blocks = mutableListOf<RichBlock>()
    var i = 0
    while (i < lines.size) {
        val (line, start) = lines[i]
        val fence = FENCE_OPEN.matchEntire(line)
        val fenceMarker = fence?.groupValues?.get(1)
        if (fence != null && fenceMarker != null && !(fenceMarker[0] == '`' && fence.groupValues[2].contains('`'))) {
            val fenceChar = fenceMarker[0]
            val body = mutableListOf<String>()
            var closed = false
            i++
            while (i < lines.size) {
                if (isClosingFence(lines[i].first, fenceChar, fenceMarker.length)) {
                    closed = true
                    i++
                    break
                }
                body += lines[i].first
                i++
            }
            blocks += RichBlock.Fence(fence.groupValues[2].trim(), body.joinToString("\n"), closed, start)
            continue
        }
        if (line.isBlank()) {
            i++
            continue
        }
        val heading = HEADING.matchEntire(line)
        if (heading != null) {
            blocks += RichBlock.Heading(heading.groupValues[1].length, heading.groupValues[2].trim(), start)
            i++
            continue
        }
        if (RULE.matches(line)) {
            blocks += RichBlock.Rule(start)
            i++
            continue
        }
        if (QUOTE.matches(line)) {
            val quoted = mutableListOf<String>()
            while (i < lines.size && QUOTE.matches(lines[i].first)) {
                quoted += QUOTE.matchEntire(lines[i].first)!!.groupValues[1]
                i++
            }
            blocks += RichBlock.Quote(quoted.joinToString("\n").trim(), start)
            continue
        }
        if (BULLET.matches(line) || ORDERED.matches(line)) {
            val ordered = ORDERED.matches(line)
            val pattern = if (ordered) ORDERED else BULLET
            val first = if (ordered) ORDERED.matchEntire(line)!!.groupValues[1].toInt() else 1
            val items = mutableListOf<String>()
            while (i < lines.size) {
                val current = lines[i].first
                val item = pattern.matchEntire(current)
                when {
                    item != null -> items += item.groupValues[2]
                    current.isNotBlank() && current.startsWith("  ") && items.isNotEmpty() ->
                        items[items.lastIndex] = items.last() + "\n" + current.trim()
                    else -> break
                }
                i++
            }
            blocks += RichBlock.ListBlock(ordered, first, items, start)
            continue
        }
        if (line.contains('|') && i + 1 < lines.size && TABLE_DIVIDER.matches(lines[i + 1].first)) {
            val header = tableCells(line)
            i += 2
            val rows = mutableListOf<List<String>>()
            while (i < lines.size && lines[i].first.contains('|') && lines[i].first.isNotBlank()) {
                rows += tableCells(lines[i].first)
                i++
            }
            blocks += RichBlock.Table(header, rows, start)
            continue
        }
        val paragraph = mutableListOf(line)
        i++
        while (i < lines.size) {
            val next = lines[i].first
            if (next.isBlank() || FENCE_OPEN.matches(next) || HEADING.matches(next) || RULE.matches(next) ||
                QUOTE.matches(next) || BULLET.matches(next) || ORDERED.matches(next)
            ) {
                break
            }
            paragraph += next
            i++
        }
        blocks += RichBlock.Paragraph(paragraph.joinToString("\n"), start)
    }
    return blocks
}

internal fun tableCells(line: String): List<String> {
    val trimmed = line.trim().removePrefix("|").removeSuffix("|")
    val cells = mutableListOf<String>()
    val current = StringBuilder()
    var escaped = false
    for (char in trimmed) {
        when {
            escaped -> {
                current.append(char)
                escaped = false
            }
            char == '\\' -> escaped = true
            char == '|' -> {
                cells += current.toString().trim()
                current.clear()
            }
            else -> current.append(char)
        }
    }
    cells += current.toString().trim()
    return cells
}
