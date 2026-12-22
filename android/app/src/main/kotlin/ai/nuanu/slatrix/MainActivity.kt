package ai.nuanu.slatrix

import android.os.Bundle
import android.os.SystemClock
import android.content.Intent
import android.view.View
import android.view.ViewTreeObserver
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import ai.nuanu.slatrix.core.AccountState
import ai.nuanu.slatrix.core.RoomListState
import ai.nuanu.slatrix.ui.account.SlatrixApp
import ai.nuanu.slatrix.push.NotificationTarget
import ai.nuanu.slatrix.push.PushNotifications

private const val LAUNCH_HOLD_MILLIS = 600L

class MainActivity : ComponentActivity() {
    private val accountModel: AccountViewModel by viewModels()
    private var launchPreDraw: Pair<View, ViewTreeObserver.OnPreDrawListener>? = null
    @Volatile private var launchComposed = false
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            val identity by accountModel.identity.collectAsState()
            val rooms by accountModel.rooms.collectAsState()
            val workspace by accountModel.workspace.collectAsState()
            val threads by accountModel.threads.collectAsState()
            val activity by accountModel.activity.collectAsState()
            val search by accountModel.search.collectAsState()
            val people by accountModel.people.collectAsState()
            val notification by accountModel.notificationTarget.collectAsState()
            var waitingForFirstFrame by remember { mutableStateOf(true) }
            if (waitingForFirstFrame) {
                val accountState by accountModel.account.state.collectAsState()
                val roomListState = rooms?.state?.collectAsState()?.value
                val ready = isLaunchReady(accountState, roomListState)
                SideEffect {
                    if (ready) {
                        launchComposed = true
                        waitingForFirstFrame = false
                    }
                }
            }
            SlatrixApp(accountModel.account, identity, rooms, workspace, notification, threads, activity, search, people) { target ->
                accountModel.notificationHandled(target)
                if (intent.getStringExtra(PushNotifications.USER_ID) == target.userId &&
                    intent.getStringExtra(PushNotifications.ROOM_ID) == target.roomId) {
                    intent.removeExtra(PushNotifications.USER_ID)
                    intent.removeExtra(PushNotifications.ROOM_ID)
                    intent.removeExtra(PushNotifications.THREAD_ID)
                }
            }
        }
        // Hold the system splash briefly until Compose has composed the first populated Home frame.
        val content = findViewById<View>(android.R.id.content)
        val deadline = SystemClock.uptimeMillis() + LAUNCH_HOLD_MILLIS
        val listener = object : ViewTreeObserver.OnPreDrawListener {
            override fun onPreDraw(): Boolean {
                val ready = launchComposed || SystemClock.uptimeMillis() >= deadline
                if (ready) {
                    content.viewTreeObserver.removeOnPreDrawListener(this)
                    launchPreDraw = null
                }
                return ready
            }
        }
        content.viewTreeObserver.addOnPreDrawListener(listener)
        launchPreDraw = content to listener
        consumeCallback(intent)
    }
    override fun onDestroy() {
        launchPreDraw?.let { (view, listener) ->
            if (view.viewTreeObserver.isAlive) view.viewTreeObserver.removeOnPreDrawListener(listener)
        }
        launchPreDraw = null
        super.onDestroy()
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        consumeCallback(intent)
        setIntent(intent)
    }

    private fun consumeCallback(intent: Intent) {
        if (intent.action == Intent.ACTION_VIEW) intent.dataString?.let(accountModel.account::handleCallback)
        if (intent.action == "$packageName.OPEN_NOTIFICATION") {
            val userId = intent.getStringExtra(PushNotifications.USER_ID)
            val roomId = intent.getStringExtra(PushNotifications.ROOM_ID)
            val eventId = intent.getStringExtra(PushNotifications.EVENT_ID)
            // The launcher activity is exported, so only a notification this app posted may open a room.
            if (userId != null && roomId != null && eventId != null && PushNotifications(this).delivered(userId, roomId, eventId)) {
                val thread = intent.getStringExtra(PushNotifications.THREAD_ID)?.takeIf { it.startsWith('$') }
                accountModel.openNotification(NotificationTarget(userId, roomId, eventId, thread))
            }
        }
        intent.data = null
    }
}

/** Whether the first frame has enough state to drop the launch splash without flashing an empty Home shell. */
internal fun isLaunchReady(account: AccountState, rooms: RoomListState?): Boolean = when (account) {
    is AccountState.Connecting -> !account.restoring
    is AccountState.Connected -> rooms != null && !rooms.loading && rooms.spacesKnown
    else -> true
}
