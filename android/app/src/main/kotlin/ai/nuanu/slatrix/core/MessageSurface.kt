package ai.nuanu.slatrix.core

/** What a message lies on: a long one from someone else on a sheet, the rest in bubbles. Warm while new and naming the reader. */
enum class MessageSurface(val sheet: Boolean = false, val warm: Boolean = false) {
    Bubble, WarmBubble(warm = true), ReadSheet(sheet = true), NewSheet(sheet = true), WarmSheet(sheet = true, warm = true);

    val read get() = if (sheet) ReadSheet else Bubble

    companion object {
        /** Null while [message] has no words to go by. It keeps the shape it already has, if [sheet] gives one. */
        fun of(message: ConversationMessage, new: Boolean, me: String?, sheet: Boolean? = null): MessageSurface? {
            if (!message.hasWords) return null
            val long = sheet ?: (!message.own && isLong(message.runs))
            val names = new && !message.own && message.runs.any { it.mention != null && (it.mention == me || it.mention == "@room") }
            return when {
                names -> if (long) WarmSheet else WarmBubble
                long -> if (new) NewSheet else ReadSheet
                else -> Bubble
            }
        }

        private const val LINE = 100

        /** Goes by the text alone; the cases are in spec/message-sheets.json. */
        fun isLong(runs: List<MessageRun>): Boolean {
            var lines = 0
            var characters = 0
            var total = 0
            fun endLine(code: Boolean) {
                // Blank lines only set paragraphs apart, except in code.
                if (characters > 0 || code) lines += maxOf(1, (characters + LINE - 1) / LINE)
                characters = 0
            }
            for (run in runs) {
                for (character in run.text) {
                    if (character == '\n') endLine(run.block.code)
                    else if (!run.marker) { characters++; total++ }
                }
                if (lines >= 8) return true
            }
            endLine(code = false)
            return lines >= 8 || lines >= 4 && (total >= 150 || runs.any { it.block.heading > 0 || it.block.code })
        }
    }
}
