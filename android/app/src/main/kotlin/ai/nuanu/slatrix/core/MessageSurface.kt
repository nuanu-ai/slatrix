package ai.nuanu.slatrix.core

/** What a message lies on: a long one from someone else on a sheet, the rest in bubbles. Warm while new and naming the reader. */
enum class MessageSurface(val sheet: Boolean = false, val warm: Boolean = false) {
    Bubble, WarmBubble(warm = true), ReadSheet(sheet = true), NewSheet(sheet = true), WarmSheet(sheet = true, warm = true);

    companion object {
        /** Null while [message] has no words to go by. */
        fun of(message: ConversationMessage, new: Boolean, me: String?): MessageSurface? {
            if (!message.hasWords) return null
            val long = !message.own && isLong(message.runs)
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
            // A heading, or a first line that is bold throughout: some agents write the title of a report that way.
            var titled = false
            var bold = true
            fun endLine(code: Boolean) {
                if (lines == 0 && characters > 0 && bold) titled = true
                // Blank lines only set paragraphs apart, except in code.
                if (characters > 0 || code) lines += maxOf(1, (characters + LINE - 1) / LINE)
                characters = 0
            }
            for (run in runs) {
                titled = titled || run.block.heading > 0
                val isBold = MessageTextStyle.Bold in run.styles
                for (character in run.text) {
                    if (character == '\n') endLine(run.block.code)
                    else if (!run.marker && character != '\r') {
                        characters++
                        bold = bold && (isBold || character == ' ')
                    }
                }
                if (lines >= 8) return true
            }
            endLine(code = false)
            return lines >= 8 || lines >= 4 && titled
        }
    }
}
