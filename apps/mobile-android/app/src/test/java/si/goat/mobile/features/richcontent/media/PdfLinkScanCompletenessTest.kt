package si.goat.mobile.features.richcontent.media

import android.graphics.Bitmap
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Every cap of the link reader that can cut a document short makes the scan incomplete, so the notice shows. */
@OptIn(ExperimentalCoroutinesApi::class)
class PdfLinkScanCompletenessTest {

    private fun pdf(objects: List<Pair<Int, String>>, extra: String = ""): ByteArray {
        val sb = StringBuilder("%PDF-1.4\n")
        for ((num, body) in objects) sb.append("$num 0 obj\n$body\nendobj\n")
        sb.append(extra)
        sb.append("trailer\n<< /Root 1 0 R >>\n%%EOF\n")
        return sb.toString().toByteArray(Charsets.ISO_8859_1)
    }

    private fun pages(count: Int): ByteArray {
        val kids = (0 until count).joinToString(" ") { "${it + 3} 0 R" }
        val pageObjects = (0 until count).map { (it + 3) to "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] >>" }
        return pdf(listOf(1 to "<< /Type /Catalog /Pages 2 0 R >>", 2 to "<< /Type /Pages /Kids [$kids] /Count $count >>") + pageObjects)
    }

    private fun onePage(pageExtra: String, extraObjects: List<Pair<Int, String>> = emptyList(), extra: String = ""): ByteArray = pdf(
        listOf(
            1 to "<< /Type /Catalog /Pages 2 0 R >>",
            2 to "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            3 to "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] $pageExtra >>",
        ) + extraObjects,
        extra,
    )

    private fun links(count: Int): String = (0 until count).joinToString(" ", prefix = "/Annots [", postfix = "]") {
        "<< /Type /Annot /Subtype /Link /Rect [10 10 20 20] /A << /S /URI /URI (https://e.example/$it) >> >>"
    }

    @Test
    fun pagesPastThePageCapMakeTheScanIncomplete() {
        assertTrue(scanPdfPageLinks(pages(PDF_LINK_MAX_PAGES)).complete)
        assertFalse(scanPdfPageLinks(pages(PDF_LINK_MAX_PAGES + 1)).complete)
    }

    @Test
    fun linksPastThePerPageCapMakeTheScanIncomplete() {
        val atCap = scanPdfPageLinks(onePage(links(PDF_LINK_MAX_LINKS_PER_PAGE)))
        assertTrue(atCap.complete)
        assertEquals(PDF_LINK_MAX_LINKS_PER_PAGE, atCap.linksByPage[0]?.size)
        assertFalse(scanPdfPageLinks(onePage(links(PDF_LINK_MAX_LINKS_PER_PAGE + 1))).complete)
    }

    @Test
    fun objectsPastTheObjectCapMakeTheScanIncomplete() {
        val filler = (0 until PDF_LINK_MAX_OBJECTS).map { (it + 10) to "<< >>" }
        assertFalse(scanPdfPageLinks(onePage("", filler)).complete)
    }

    @Test
    fun objectStreamsPastTheStreamCapMakeTheScanIncomplete() {
        val stream = StringBuilder()
        repeat(PDF_LINK_MAX_OBJECT_STREAMS + 1) { index ->
            val num = 100 + index
            stream.append("$num 0 obj\n<< /Type /ObjStm /N 1 /First 6 /Length 11 >>\nstream\n${num + 1000} 0 << >>\nendstream\nendobj\n")
        }
        assertFalse(scanPdfPageLinks(onePage("", extra = stream.toString())).complete)
    }

    @Test
    fun anArrayCutAtTheCollectionCapOrAnUnresolvablePageMakesTheScanIncomplete() {
        val longArray = (0..PDF_LINK_MAX_COLLECTION_ITEMS).joinToString(" ", prefix = "/Junk [", postfix = "]") { "0" }
        assertFalse(scanPdfPageLinks(onePage(longArray)).complete)
        val missingKid = pdf(listOf(1 to "<< /Type /Catalog /Pages 2 0 R >>", 2 to "<< /Type /Pages /Kids [3 0 R 9 0 R] /Count 2 >>", 3 to "<< /Type /Page /MediaBox [0 0 600 800] >>"))
        assertFalse(scanPdfPageLinks(missingKid).complete)
    }

    @Test
    fun anIncompleteScanReachesTheSessionSoThePreviewShowsTheNotice() = runTest {
        val holder = PdfSessionHolder(
            createTempFile = {
                object : PdfTempFile {
                    override fun writeBytes(bytes: ByteArray) = Unit
                    override fun delete() = Unit
                }
            },
            openDescriptor = {
                object : PdfDescriptor {
                    override fun close() = Unit
                }
            },
            openEngine = {
                object : PdfEngine {
                    override val pageCount: Int = 1
                    override fun openPage(index: Int): PdfPageResource = object : PdfPageResource {
                        override val width: Int = 600
                        override val height: Int = 800
                        override fun renderToBitmap(bitmap: Bitmap) = Unit
                        override fun extractLinks(): List<PdfPageLink> = emptyList()
                        override fun close() = Unit
                    }
                    override fun close() = Unit
                }
            },
            ioDispatcher = StandardTestDispatcher(testScheduler),
            extractFallbackLinks = { PdfLinkScan(emptyMap(), complete = false) },
        )
        var incomplete = false
        holder.runWithSession(byteArrayOf(1)) { session -> incomplete = session.linksIncomplete }
        assertTrue(incomplete)
        assertEquals("Links in this PDF can't be opened here. Use Save or share to open it in another app.", PDF_LINKS_UNAVAILABLE_COPY)
    }

    private fun objectStream(data: ByteArray, n: Int, first: Int, filter: String): String =
        "6 0 obj\n<< /Type /ObjStm /N $n /First $first$filter /Length ${data.size} >>\nstream\n" +
            String(data, Charsets.ISO_8859_1) + "\nendstream\nendobj\n"

    @Test
    fun aTruncatedCompressedObjectStreamMakesTheScanIncomplete() {
        val raw = ("10 0 " + "<< /Type /Annot /Subtype /Link /Rect [10 10 20 20] /A << /S /URI /URI (https://e.example/x) >> >>")
            .toByteArray(Charsets.ISO_8859_1)
        val deflater = java.util.zip.Deflater()
        deflater.setInput(raw)
        deflater.finish()
        val buffer = ByteArray(4096)
        val compressed = buffer.copyOf(deflater.deflate(buffer))
        deflater.end()
        val whole = scanPdfPageLinks(onePage("/Annots [10 0 R]", extra = objectStream(compressed, 1, 5, " /Filter /FlateDecode")))
        assertTrue(whole.complete)
        assertEquals("https://e.example/x", whole.linksByPage[0]?.single()?.uri)
        val cut = compressed.copyOf(compressed.size / 2)
        assertFalse(scanPdfPageLinks(onePage("/Annots [10 0 R]", extra = objectStream(cut, 1, 5, " /Filter /FlateDecode"))).complete)
    }

    @Test
    fun anObjectStreamHeaderShorterThanItsCountMakesTheScanIncomplete() {
        val raw = "10 0 << >>".toByteArray(Charsets.ISO_8859_1)
        assertTrue(scanPdfPageLinks(onePage("", extra = objectStream(raw, 1, 5, ""))).complete)
        assertFalse(scanPdfPageLinks(onePage("", extra = objectStream(raw, 2, 5, ""))).complete)
    }
}

