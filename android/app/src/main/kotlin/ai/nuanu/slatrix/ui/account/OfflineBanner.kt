package ai.nuanu.slatrix.ui.account

import ai.nuanu.slatrix.core.ConnectionState
import ai.nuanu.slatrix.ui.designsystem.Motion
import ai.nuanu.slatrix.ui.designsystem.ShimmerText
import ai.nuanu.slatrix.ui.designsystem.SlackIcons
import ai.nuanu.slatrix.ui.designsystem.SlatrixTheme
import ai.nuanu.slatrix.ui.designsystem.UiMetrics
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ButtonDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.LineBreak
import androidx.compose.ui.text.style.TextOverflow
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow

val LocalConnection = compositionLocalOf { ConnectionState.Connecting }
val LocalConnectionRetry = compositionLocalOf<(() -> Unit)?> { null }

/** Signs in again once the session has expired; null while it hasn't. */
val LocalSignInAgain = compositionLocalOf<(() -> Unit)?> { null }

/** Collects the connection here, so a change recomposes only the banners. */
@Composable
fun ProvideConnection(connection: StateFlow<ConnectionState>?, onRetry: (() -> Unit)? = null, onSignInAgain: (() -> Unit)? = null,
    content: @Composable () -> Unit) {
    CompositionLocalProvider(LocalConnection provides (connection?.collectAsState()?.value ?: ConnectionState.Connecting),
        LocalConnectionRetry provides onRetry, LocalSignInAgain provides onSignInAgain, content = content)
}

/** The connection has been down a moment: long enough for the banner and your own hollow dot, never a blink. */
@Composable
fun connectionLost(): Boolean {
    val connection = LocalConnection.current
    val interrupted = connection != ConnectionState.Connected && connection != ConnectionState.Paused || LocalSignInAgain.current != null
    var lost by remember { mutableStateOf(false) }
    LaunchedEffect(interrupted) {
        if (interrupted) delay(UiMetrics.ConnectionNoticeMillis)
        lost = interrupted
    }
    return lost
}

/**
 * What a screen's header says in place of its title, or of the line under it, once a drop has lasted a moment: the app
 * is connecting, reconnecting or offline. Null while there is nothing to say or [OfflineBanner] says it.
 */
@Composable
fun connectionStatus(): ConnectionState? {
    val connection = LocalConnection.current
    val expired = LocalSignInAgain.current != null
    val lost = connectionLost()
    return connection.takeIf {
        lost && !expired && (it == ConnectionState.Connecting || it == ConnectionState.Reconnecting || it == ConnectionState.Offline)
    }
}

/** [connectionStatus] as a header's text. It shimmers while the app is working on it, and rests once it is offline. */
@Composable
fun ConnectionStatus(state: ConnectionState, style: TextStyle) {
    val color = SlatrixTheme.colors.textSecondary
    val said = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
    if (state == ConnectionState.Offline) Text(state.label, said, style = style, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis)
    else ShimmerText(state.label, said, style, color)
}

/**
 * Says what needs a button: connecting has taken long, with Try now, or the session expired, which stays until someone
 * signs in again. While the app connects by itself the header says so instead. It floats at the top of the box it is
 * in, under the screen's header, so nothing under it moves.
 */
@Composable
fun OfflineBanner() {
    val onRetry = LocalConnectionRetry.current
    val signInAgain = LocalSignInAgain.current
    val shown = signInAgain != null || LocalConnection.current == ConnectionState.Stalled
    Box(Modifier.fillMaxWidth().padding(horizontal = UiMetrics.GapLarge, vertical = UiMetrics.GapSmall), contentAlignment = Alignment.TopCenter) {
        AnimatedVisibility(shown,
            enter = fadeIn(Motion.spatial()) + scaleIn(Motion.spatial(), initialScale = 0.92f),
            exit = fadeOut(Motion.gentle()) + scaleOut(Motion.gentle(), targetScale = 0.92f)) {
            val colors = SlatrixTheme.colors
            Surface(Modifier.semantics { liveRegion = LiveRegionMode.Polite }, shape = MaterialTheme.shapes.extraLarge,
                color = colors.tooltip, contentColor = colors.onTooltip) {
                Row(Modifier.padding(horizontal = UiMetrics.GapLarge, vertical = UiMetrics.GapSmall),
                    horizontalArrangement = Arrangement.spacedBy(UiMetrics.GapSmall), verticalAlignment = Alignment.CenterVertically) {
                    Icon(if (signInAgain != null) Icons.Outlined.ErrorOutline else SlackIcons.Reconnect, null,
                        Modifier.size(UiMetrics.SmallIcon))
                    // On a narrow phone the longest notice takes two lines, and breaks between its sentences. It says
                    // the same as it fades out, whatever the connection has become by then.
                    Text(if (signInAgain != null) "Your session expired." else ConnectionState.Stalled.label, Modifier.weight(1f, fill = false),
                        style = MaterialTheme.typography.labelLarge.copy(lineBreak = LineBreak.Heading))
                    (signInAgain ?: onRetry)?.let { act ->
                        TextButton(onClick = act, colors = ButtonDefaults.textButtonColors(contentColor = colors.onTooltip)) {
                            Text(if (signInAgain != null) "Sign in again" else "Try now")
                        }
                    }
                }
            }
        }
    }
}
