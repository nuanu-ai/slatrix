package ai.nuanu.slatrix.core

/**
 * The runs of pictures that show as one grid each, by the rule in spec/photo-groups.json. [restarts] says which message
 * something the list draws itself, such as the New line, sets apart from the one above.
 */
fun photoGrids(rows: List<ConversationRow>, restarts: (ConversationMessage) -> Boolean = { false }): List<List<ConversationMessage>> {
    val runs = mutableListOf<MutableList<ConversationMessage>>()
    var above: ConversationMessage? = null
    for (row in rows) {
        val picture = (row as? ConversationMessage)?.takeIf { it.standsInGrid }
        if (picture != null) {
            if (above != null && groupsUnder(above, picture) && !restarts(picture)) runs.last() += picture
            else runs += mutableListOf(picture)
        }
        above = picture
    }
    return runs.filter { it.size > 1 }
}

private val ConversationMessage.standsInGrid get() = kind == MessageKind.Attachment && attachment?.kind == MessageAttachment.Kind.Image &&
    !attachment.isSticker && !attachment.animated && caption == null && replyTo == null && sendState != MessageSendState.Failed

/** A run of [photos] in the list as one row, under its first photo's ID, so one that joins later leaves the row in place. */
data class PhotoRun(val photos: List<ConversationMessage>) : ConversationRow {
    override val id get() = photos.first().id

    /** The run as one message: where its first stands, when its last was sent, and still sending while any of them is. */
    val whole: ConversationMessage by lazy(LazyThreadSafetyMode.PUBLICATION) {
        val last = photos.last()
        photos.first().copy(timestamp = last.timestamp, seen = last.seen, reactions = emptyList(), thread = null, listedThread = null, uploadProgress = null,
            sendState = if (photos.any { it.sendState == MessageSendState.Sending }) MessageSendState.Sending else last.sendState)
    }
}

/** [rows] with each of its [photoGrids] as one row. */
fun withPhotoRuns(rows: List<ConversationRow>, restarts: (ConversationMessage) -> Boolean): List<ConversationRow> {
    val runs = photoGrids(rows, restarts).ifEmpty { return rows }.associateBy { it.first().id }
    val joined = runs.values.flatMapTo(HashSet()) { run -> run.drop(1).map { it.id } }
    return rows.mapNotNull { row -> if (row.id in joined) null else runs[row.id]?.let(::PhotoRun) ?: row }
}

/** The messages a row shows, first to last. */
val ConversationRow.messages: List<ConversationMessage> get() = when (this) {
    is PhotoRun -> photos
    is ConversationMessage -> listOf(this)
    else -> emptyList()
}

/** Whether this row is [target], or shows the message with that ID or event ID. */
fun ConversationRow.holds(target: String) = id == target || messages.any { it.id == target || it.eventId == target }
