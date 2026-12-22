package ai.nuanu.slatrix.core

import kotlinx.coroutines.Job

/**
 * The one jump on its way in an account: looking up where a message is, then loading what is around it. Whatever the
 * reader opens or sends next ends it, at the tap. Used on the main thread.
 */
class Trip {
    /** What is still on its way, and the conversation that shows it. */
    private val steps = mutableListOf<Pair<Job, MatrixConversation?>>()
    private var going = false

    /** Starts [step], a lazy job, in place of what was on its way; [from] shows it looks for [eventId] before that can end. */
    fun start(step: Job, from: MatrixConversation? = null, eventId: String? = null) {
        end()
        steps += step to from
        from?.looksFor(eventId)
        step.start()
    }

    fun end() {
        if (going) return
        for ((step, from) in steps) {
            step.cancel()
            from?.looksFor(null)
        }
        steps.clear()
    }

    /** Goes where a jump leads. The channel and the thread over it open together, so neither ends the other. */
    fun go(open: () -> Unit) {
        end()
        going = true
        try { open() } finally { going = false }
    }
}
