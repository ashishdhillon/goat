package si.goat.mobile.features.richcontent

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import java.io.File
import java.util.UUID

/**
 * Share, copy and save for rich content, the Android form of RN `Share.share`, `Clipboard.setStringAsync`
 * and `Sharing.shareAsync(file)` (ArtifactsBrowser.tsx:110-120, MessageAttachments.tsx:94-104). A shared
 * file is written to one cache folder served by the app FileProvider; the folder is emptied before each
 * new file, since Android returns from the share sheet before the receiving app has read the file.
 */
object RichContentSharing {
    private const val FOLDER = "rich-content-shares"

    fun authority(context: Context): String = context.packageName + ".richcontent.files"

    /** RN `Share.share({ message })`. False when no app can take the text. */
    fun shareText(context: Context, text: String): Boolean = launch(
        context,
        Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
        },
    )

    /** RN `Clipboard.setStringAsync`. */
    fun copyText(context: Context, text: String, label: String = "GOAT"): Boolean = runCatching {
        val clipboard = context.getSystemService(ClipboardManager::class.java) ?: return false
        clipboard.setPrimaryClip(ClipData.newPlainText(label, text))
        true
    }.getOrDefault(false)

    /** RN `Sharing.shareAsync(file.uri)`: writes [bytes] under [fileName] and opens the share sheet. */
    fun shareBytes(context: Context, fileName: String, mimeType: String, bytes: ByteArray): Boolean = runCatching {
        val folder = File(context.cacheDir, FOLDER)
        folder.listFiles()?.forEach { it.deleteRecursively() }
        val dir = File(folder, UUID.randomUUID().toString()).apply { mkdirs() }
        val file = File(dir, safeFileName(fileName))
        file.writeBytes(bytes)
        val uri = FileProvider.getUriForFile(context, authority(context), file)
        launch(
            context,
            Intent(Intent.ACTION_SEND).apply {
                type = mimeType.ifBlank { "application/octet-stream" }
                putExtra(Intent.EXTRA_STREAM, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            },
        )
    }.getOrDefault(false)

    /** RN keeps letters, digits, dot, underscore and dash, at most 100 characters (ArtifactsBrowser.tsx:113). */
    fun safeFileName(name: String): String {
        val dot = name.lastIndexOf('.')
        val (stem, extension) = if (dot > 0) name.substring(0, dot) to name.substring(dot) else name to ""
        val cleaned = stem.replace(Regex("[^\\p{L}\\p{N}._-]+"), "_").take(100).ifEmpty { "file" }
        return cleaned + extension.replace(Regex("[^\\p{L}\\p{N}.]+"), "")
    }

    private fun launch(context: Context, intent: Intent): Boolean = runCatching {
        val chooser = Intent.createChooser(intent, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(chooser)
        true
    }.getOrDefault(false)
}
