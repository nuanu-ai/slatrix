package ai.nuanu.slatrix.core

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.graphics.drawable.AnimatedImageDrawable
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.graphics.scale
import java.io.File
import java.io.FileInputStream
import java.util.UUID
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** A picked file, copied where the SDK can read it, with what its event says about it. */
data class OutgoingAttachment(val path: String, val name: String, val mimeType: String, val size: Long,
    val width: Int?, val height: Int?, val durationMillis: Long? = null, val poster: VideoPoster? = null,
    val animated: Boolean = false)

/** A picked file's copy, with the [name] and type its provider gave. */
data class CopiedFile(val file: File, val name: String, val mimeType: String)

/** Copies what the system picker hands over into the app, since its permission ends with the picker, and reads what its event says. */
// The platform's ExifInterface reads a file's orientation correctly from API 24, the app's minimum.
@SuppressLint("ExifInterface")
class AttachmentImport(context: Context) {
    // Kept past the screen that picked, so the Activity isn't.
    private val context = context.applicationContext

    /**
     * Copies [uri] into [folder], its own, so the name stays the one people see and two picks of the same name don't
     * collide. A source that can't be opened any more takes the folder with it; a copy that fails, as on a full disk,
     * leaves it for another try.
     */
    suspend fun copy(uri: Uri, folder: File): CopiedFile = withContext(Dispatchers.IO) {
        val source = try { checkNotNull(context.contentResolver.openInputStream(uri)) } catch (failure: Exception) {
            folder.deleteRecursively()
            throw failure
        }
        source.use { input ->
            val (name, mimeType) = nameAndType(uri)
            val copy = target(folder, name)
            try { copy.outputStream().use { input.copyTo(it) } } catch (failure: Exception) {
                copy.delete()
                throw failure
            }
            CopiedFile(copy, name, mimeType)
        }
    }

    private fun nameAndType(uri: Uri): Pair<String, String> {
        val resolver = context.contentResolver
        val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        } ?: uri.lastPathSegment?.substringAfterLast('/') ?: "file"
        val rawMime = resolver.getType(uri)?.substringBefore(';')?.trim()?.lowercase()
        val ext = name.substringAfterLast('.', "").lowercase()
        val extensionMime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: when (ext) {
            "webm" -> "video/webm"
            "mkv" -> "video/x-matroska"
            "avi" -> "video/x-msvideo"
            "ogg", "opus" -> "audio/ogg"
            "flac" -> "audio/flac"
            "m4a" -> "audio/mp4"
            "mp3" -> "audio/mpeg"
            "wav" -> "audio/wav"
            "aac" -> "audio/aac"
            "svg" -> "image/svg+xml"
            else -> null
        }
        val mimeType = when {
            !rawMime.isNullOrBlank() && rawMime != "application/octet-stream" && rawMime != "*/*" -> rawMime
            !extensionMime.isNullOrBlank() -> extensionMime
            else -> rawMime ?: "application/octet-stream"
        }
        return name to mimeType
    }

    suspend fun describe(copied: CopiedFile): OutgoingAttachment = withContext(Dispatchers.IO) {
        val (copy, name, mimeType) = copied
        val folder = checkNotNull(copy.parentFile)
        if (mimeType.startsWith("video/")) return@withContext video(copy, name, mimeType)
        if (mimeType.startsWith("audio/")) return@withContext audio(copy, name, mimeType)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            .takeIf { mimeType.startsWith("image/") }?.also { BitmapFactory.decodeFile(copy.path, it) }
            ?.takeIf { it.outWidth > 0 && it.outHeight > 0 }
        // EXIF orientations 5 to 8 turn the picture a quarter, so its width and height swap.
        val turned = bounds != null && runCatching {
            android.media.ExifInterface(copy.path).getAttributeInt(android.media.ExifInterface.TAG_ORIENTATION, 1) in 5..8
        }.getOrDefault(false)
        val svgSize = if (bounds == null && (mimeType == "image/svg+xml" || name.endsWith(".svg", ignoreCase = true)) &&
            copy.length() <= 10L * 1024 * 1024) {
            runCatching { SvgDecoder.dimensions(copy.readBytes()) }.getOrNull()
        } else null
        val outWidth = bounds?.let { if (turned) it.outHeight else it.outWidth } ?: svgSize?.first
        val outHeight = bounds?.let { if (turned) it.outWidth else it.outHeight } ?: svgSize?.second
        val animated = mimeType == "image/gif" || (mimeType == "image/webp" && runCatching {
            // Decode at 1x1 solely to inspect whether the WebP container is animated without allocating a full bitmap.
            ImageDecoder.decodeDrawable(ImageDecoder.createSource(copy)) { decoder, _, _ ->
                decoder.setTargetSize(1, 1)
            } is AnimatedImageDrawable
        }.getOrDefault(false))
        val thumbnail = if (mimeType.startsWith("image/") && (copy.length() > 1_048_576L ||
            mimeType == "image/heic" || mimeType == "image/heif" || mimeType == "image/tiff")) {
            imageThumbnail(copy, folder)
        } else null
        OutgoingAttachment(copy.path, name, mimeType, copy.length(), outWidth, outHeight,
            poster = thumbnail, animated = animated)
    }

    /** Generates a small upright JPEG thumbnail for large or HEIC photos so previews never fail on >10 MiB uploads. */
    private fun imageThumbnail(source: File, folder: File): VideoPoster? = runCatching {
        val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(source)) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val w = info.size.width
            val h = info.size.height
            if (w > 0 && h > 0) {
                val scale = min(1f, 960f / max(w, h))
                decoder.setTargetSize(max(1, (w * scale).roundToInt()), max(1, (h * scale).roundToInt()))
            }
        }
        try {
            // Separate subdirectory so a user-picked file named "thumb.jpg" can never be overwritten.
            val thumbDir = File(folder, ".thumb").apply { mkdirs() }
            val file = File(thumbDir, "thumb.jpg")
            file.outputStream().use { out -> bitmap.compress(Bitmap.CompressFormat.JPEG, 75, out) }
            if (file.length() in 1..(512L * 1024L)) VideoPoster(file.path, bitmap.width, bitmap.height, file.length())
            else { file.delete(); null }
        } finally {
            bitmap.recycle()
        }
    }.getOrNull()

    private fun audio(copy: File, name: String, mimeType: String): OutgoingAttachment {
        val retriever = MediaMetadataRetriever()
        val duration = try {
            FileInputStream(copy).use { retriever.setDataSource(it.fd) }
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()?.takeIf { it > 0L }
        } catch (_: RuntimeException) {
            null
        } finally {
            retriever.release()
        }
        return OutgoingAttachment(copy.path, name, mimeType, copy.length(), null, null, durationMillis = duration)
    }

    /**
     * A video's shown size and length, and its poster from a frame near the start, as Slack's videos carry, so others can
     * reserve its box and show it before it plays. Read from the copy, which any picker's file can be, even one that
     * streams; the poster is written beside it, so it goes when the upload is done.
     */
    private fun video(copy: File, name: String, mimeType: String): OutgoingAttachment {
        val retriever = MediaMetadataRetriever()
        try {
            FileInputStream(copy).use { retriever.setDataSource(it.fd) }
            fun number(key: Int) = retriever.extractMetadata(key)?.toLongOrNull()
            val rotation = number(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toInt() ?: 0
            val shown = VideoUpload.shown(number(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toInt(),
                number(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toInt(), rotation)
            val duration = number(MediaMetadataRetriever.METADATA_KEY_DURATION)
            val poster = shown?.let { poster(retriever, copy, VideoUpload.posterAt(duration), rotation, it) }
            return OutgoingAttachment(copy.path, name, mimeType, copy.length(), shown?.first, shown?.second, duration, poster)
        } catch (_: RuntimeException) {
            return OutgoingAttachment(copy.path, name, mimeType, copy.length(), null, null)
        } finally {
            retriever.release()
        }
    }

    /**
     * The frame at [atMillis], or the first one, upright and drawn at the poster's size, as a JPEG beside [copy]. Null when
     * none can be read or drawn, even for want of memory, so the video still goes, without a poster.
     */
    private fun poster(retriever: MediaMetadataRetriever, copy: File, atMillis: Long, rotation: Int, shown: Pair<Int, Int>): VideoPoster? {
        val file = File(copy.parentFile, "poster-${UUID.randomUUID()}.jpg")
        return try {
            val frame = retriever.getFrameAtTime(atMillis * 1_000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC) ?: return null
            val (width, height) = VideoUpload.posterSize(shown.first, shown.second)
            // The platform turns the frame upright; a version that hands it over as stored shows it on its side.
            // shortcut: a square video, or one turned a half, can't be told apart that way; upgrade if one shows up wrong.
            val sideways = rotation % 180 != 0 && (frame.width > frame.height) != (shown.first > shown.second)
            val upright = if (sideways) Bitmap.createBitmap(frame, 0, 0, frame.width, frame.height,
                Matrix().apply { postRotate(rotation.toFloat()) }, true) else frame
            val drawn = upright.scale(width, height)
            try {
                file.outputStream().use { drawn.compress(Bitmap.CompressFormat.JPEG, POSTER_QUALITY, it) }
            } finally {
                setOf(frame, upright, drawn).forEach { it.recycle() }
            }
            VideoPoster(file.path, width, height, file.length())
        } catch (_: Exception) {
            file.delete()
            null
        } catch (_: OutOfMemoryError) {
            file.delete()
            null
        }
    }

    companion object {
        private const val POSTER_QUALITY = 80
        /** What [Outbox] keeps beside a picked file. */
        const val RECORD = ".pick"

        /** Only the last part of the provider's [name], so it can't point outside [folder]. */
        fun target(folder: File, name: String) = File(folder, File(name).name.takeUnless { it.isBlank() || it.startsWith(RECORD) } ?: "file")
    }
}
