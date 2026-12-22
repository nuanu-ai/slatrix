package ai.nuanu.slatrix.core

import org.matrix.rustcomponents.sdk.MediaSource

/** A message's file, image, video or recording, and what its row needs to show it before anything downloads. */
data class MessageAttachment(
    val kind: Kind,
    val name: String,
    val mimeType: String?,
    val size: Long?,
    /** Pixels, from the event, so an image's box is reserved before it loads. */
    val width: Int?,
    val height: Int?,
    /** Where the file comes from: an opaque SDK handle that only the media loader reads. */
    val source: MediaSource,
    /** The sender's own small picture of it, when they attached one. */
    val thumbnail: MediaSource? = null,
    val thumbnailSize: Long? = null,
    /** A video's or audio clip's length. */
    val durationMillis: Long? = null,
    /** Sent by you, so the SDK's store may hold it from the upload. */
    val own: Boolean = false,
    /** Animated GIF or WebP, so inline and viewer play its frames unless Reduce Motion is on. */
    val animated: Boolean = false,
    /** Normalized 0..1024 amplitude samples for voice messages (MSC3245). */
    val waveform: List<Int> = emptyList(),
    /** Whether the sender marked this audio as a voice message (`org.matrix.msc3245.voice`). */
    val isVoice: Boolean = false,
    /** A Matrix m.sticker image shown compactly without cropping or caption chrome. */
    val isSticker: Boolean = false,
    /** An image's own small code for its blurred colors, as its sender wrote it. */
    val blurhash: String? = null,
) {
    /** Those colors, for its box while it loads; a conversation's mapping decodes them off the main thread, as it renders text. */
    val blur: BlurHash? by lazy(LazyThreadSafetyMode.PUBLICATION) { BlurHash.decode(blurhash) }

    enum class Kind { Image, Video, Audio, File }
}

/** The caption of a file or picture: its text, unless that is its name, which a captionless one carries instead. */
val ConversationMessage.caption: String? get() = body.takeIf { attachment != null && it != attachment.name }

/** What kind of file an attachment is, for its tile and card, by the rule in spec/file-kind.json. */
enum class FileKind(private val title: String, extensions: String) {
    Pdf("PDF", "pdf"),
    Document("Document", "doc docx pages odt rtf txt md"),
    Spreadsheet("Spreadsheet", "xls xlsx numbers ods csv tsv"),
    Presentation("Presentation", "ppt pptx key odp"),
    Archive("Archive", "zip gz tgz tar rar 7z bz2 xz dmg"),
    Code("Code", "swift js ts py rb go rs java kt c h cpp m json yaml yml xml html css sh sql"),
    Audio("Audio", "mp3 m4a wav aac ogg opus flac"),
    Video("Video", "mp4 mov m4v webm mkv avi"),
    Image("Image", "png jpg jpeg gif heic webp tiff bmp svg"),
    Generic("File", "");

    private val extensions = extensions.split(' ').toSet()

    /** Its color's name in design/tokens.json's fileColors. */
    val token: String get() = name.lowercase()

    /** "PDF", or the extension in capitals, as a file's card shows its type. */
    fun label(fileName: String): String = extension(fileName).let { if (this == Pdf || it.isEmpty()) title else it.uppercase() }

    companion object {
        /** In order: the first fragment the MIME type contains wins. */
        private val mimeTypes = listOf("pdf" to Pdf, "spreadsheet" to Spreadsheet, "ms-excel" to Spreadsheet,
            "csv" to Spreadsheet, "presentation" to Presentation, "ms-powerpoint" to Presentation,
            "wordprocessing" to Document, "msword" to Document, "rtf" to Document, "text/plain" to Document,
            "zip" to Archive, "tar" to Archive, "rar" to Archive, "7z" to Archive, "json" to Code, "javascript" to Code,
            "xml" to Code, "html" to Code, "text/x-" to Code, "audio/" to Audio, "video/" to Video, "image/" to Image)

        /** The extension decides, since senders often label files application/octet-stream; the MIME type is the fallback. */
        fun of(name: String, mimeType: String?): FileKind {
            val extension = extension(name).lowercase()
            entries.firstOrNull { extension.isNotEmpty() && extension in it.extensions }?.let { return it }
            val mime = mimeType?.lowercase().orEmpty()
            return mimeTypes.firstOrNull { mime.contains(it.first) }?.second ?: Generic
        }

        internal fun extension(name: String) = name.substringAfterLast('/').let { file ->
            file.substringAfterLast('.', "").takeIf { file.lastIndexOf('.') > 0 }.orEmpty()
        }
    }
}
