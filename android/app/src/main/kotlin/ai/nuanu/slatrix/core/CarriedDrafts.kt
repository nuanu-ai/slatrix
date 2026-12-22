package ai.nuanu.slatrix.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.matrix.rustcomponents.sdk.Client

/**
 * Drafts that outlive the session they were written in. The SDK keeps each with its device's store and can't list them,
 * so [threads] remembers which threads may hold one; [claim] hands over one carried here from a device that is gone.
 */
class CarriedDrafts(val threads: WrittenThreads,
    val claim: suspend (roomId: String, threadRoot: String?, save: suspend (KeptDraft) -> Unit) -> KeptDraft?) {
    companion object {
        const val THREADS = "draft-threads"
        /** Characters, which keeps the saved session they travel in well under its size limit. */
        private const val LIMIT = 200_000

        suspend fun read(client: Client, threads: WrittenThreads): List<KeptDraft> = withContext(Dispatchers.Default) {
            var size = 0
            client.rooms().flatMap { room ->
                room.use {
                    val id = room.id()
                    (listOf(null) + threads.of(id)).mapNotNull { root ->
                        quietly { room.loadComposerDraft(root) }?.takeIf { it.plainText.isNotEmpty() }
                            ?.let { KeptDraft(id, root, it.plainText, it.htmlText) }
                    }
                }
            }.filter {
                val next = size + it.text.length + it.html.orEmpty().length
                (next <= LIMIT).also { fits -> if (fits) size = next }
            }
        }
    }
}
