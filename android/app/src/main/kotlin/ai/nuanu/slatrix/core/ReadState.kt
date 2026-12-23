package ai.nuanu.slatrix.core

/** What reads a conversation the reader looks at; the cases are in spec/read-state.json. */
object ReadState {
    /** [opening] is true until this visit has read the conversation, which opening one does, as in Slack. */
    fun reads(opening: Boolean, seen: Boolean, encrypted: Boolean, markedUnread: Boolean) = !markedUnread && (opening || seen && !encrypted)

    /** Seen once any part of it is on screen, so a message taller than the screen reads as soon as it shows. */
    fun seen(top: Float, bottom: Float, screenTop: Float, screenBottom: Float) = top < screenBottom && bottom > screenTop
}
