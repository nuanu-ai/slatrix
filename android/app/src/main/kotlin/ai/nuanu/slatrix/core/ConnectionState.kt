package ai.nuanu.slatrix.core

import java.util.logging.Logger

internal val connectionLog: Logger = Logger.getLogger("SlatrixConnection")

enum class ConnectionState(val label: String) {
    Connecting("Connecting…"), Connected("Connected"), Offline("You’re offline"), Reconnecting("Reconnecting…"),
    Stalled("Can’t connect. Still trying…"), Paused("Paused");

    companion object {
        /** [stalled]: a full wait has passed without an answer from the server. */
        fun resolve(network: Boolean?, foreground: Boolean, running: Boolean, responded: Boolean,
            interrupted: Boolean, previouslyConnected: Boolean, stalled: Boolean): ConnectionState = when {
            !foreground -> Paused
            network == false -> Offline
            running && responded -> Connected
            stalled -> Stalled
            interrupted || previouslyConnected -> Reconnecting
            else -> Connecting
        }
    }
}
