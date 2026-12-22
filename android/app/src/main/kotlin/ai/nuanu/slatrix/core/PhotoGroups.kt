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
    !attachment.isSticker && caption == null && replyTo == null && sendState != MessageSendState.Failed
