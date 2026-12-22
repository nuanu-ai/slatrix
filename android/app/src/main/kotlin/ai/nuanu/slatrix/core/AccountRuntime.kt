package ai.nuanu.slatrix.core

import android.app.Application
import ai.nuanu.slatrix.BuildConfig
import ai.nuanu.slatrix.push.LaterReminders
import ai.nuanu.slatrix.push.PushRegistration
import ai.nuanu.slatrix.push.PushRegistrationWorker
import ai.nuanu.slatrix.push.SendWorker
import android.app.NotificationManager
import android.content.Context
import androidx.core.content.edit
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ProcessLifecycleOwner
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.plus
import org.matrix.rustcomponents.sdk.Client
import org.matrix.rustcomponents.sdk.OAuthConfiguration

/**
 * The main thread, for everything that calls the SDK. Never `Main.immediate`: the bindings wake an awaiting call from
 * inside the SDK call in progress, so it would run there and wait on that call's locks forever.
 */
val MatrixMain: CoroutineDispatcher = Dispatchers.Main

/** Forgets what was searched for and which threads were written in; Later and the workspace layout hold no text and stay. */
internal fun forgetWords(context: Context) {
    for (name in listOf(RecentSearchStore.NAME, WrittenThreads.WRITTEN, CarriedDrafts.THREADS)) {
        context.getSharedPreferences(name, Context.MODE_PRIVATE).edit(commit = true) { clear() }
    }
}

class AccountRuntime private constructor(application: Application) {
    private val scope = CoroutineScope(SupervisorJob() + MatrixMain)
    private val callbackScheme = "com.github.nuanu-ai.slatrix" + if (application.packageName.endsWith(".dev")) ".dev" else ""
    val account = MatrixAccount(scope, SessionStore(application), File(application.noBackupFilesDir, "matrix"),
        OAuthConfiguration(clientName = "Slatrix", redirectUri = "$callbackScheme:/oauth/callback",
            clientUri = "https://github.com/nuanu-ai/slatrix", logoUri = null, tosUri = null, policyUri = null,
            staticRegistrations = emptyMap()),
        listOf("media", "camera", "attachments").map { File(application.cacheDir, it) } + Outbox.directory(application),
        clearTraces = {
            application.getSystemService(NotificationManager::class.java).cancelAll()
            LaterReminders(application).sync(null, SavedList()) { "" to "" }
            forgetWords(application)
        },
        onSignOut = { client -> PushRegistration(application).unregister(client, client.userId()) },
        readLeft = { client -> Left(CarriedDrafts.read(client, WrittenThreads.stored(application, CarriedDrafts.THREADS, client.userId())), unsentCount(client)) })
    /** What waits to reach the send queues; it outlives each session, and the process. */
    val outbox = Outbox(application)
    private val mutableIdentity = MutableStateFlow<IdentityVerification?>(null)
    val identity = mutableIdentity.asStateFlow()
    private val mutableRooms = MutableStateFlow<MatrixRooms?>(null)
    val rooms = mutableRooms.asStateFlow()
    private val mutableActivity = MutableStateFlow<MatrixActivity?>(null)
    val activity = mutableActivity.asStateFlow()

    // A push wakes the process without the UI; sync and push registration wait until the app is visible.
    private val foreground = ProcessLifecycleOwner.get().lifecycle.currentStateFlow
        .map { it.isAtLeast(Lifecycle.State.STARTED) }.stateIn(scope, SharingStarted.Eagerly, false)

    /** An expired session rests like a hidden app: the server turns down its sync and whatever it sends. */
    private val online = combine(foreground, account.state) { visible, state -> visible && (state as? AccountState.Connected)?.expiry == null }
        .stateIn(scope, SharingStarted.Eagerly, false)

    private val network = networkAvailability(application)

    init {
        scope.launch {
            var client: Client? = null
            var pushRegistration: Job? = null
            var sending: Job? = null
            account.state.collect { state ->
                val next = (state as? AccountState.Connected)?.client
                if (next !== client) {
                    pushRegistration?.cancel()
                    pushRegistration = null
                    sending?.cancel()
                    sending = null
                    val sends = outbox.session(next)
                    mutableIdentity.value?.close()
                    mutableRooms.value?.close()
                    mutableActivity.value?.close()
                    mutableIdentity.value = null
                    mutableRooms.value = null
                    client = next
                    // One sync service per client: a second would run a second encryption sync.
                    mutableRooms.value = next?.let {
                        val kept = application.getSharedPreferences("sending", Context.MODE_PRIVATE)
                        MatrixRooms(scope, it, online, network, refused = kept.getStringSet("refused", null).orEmpty(),
                            saveRefused = { refused -> kept.edit { putStringSet("refused", refused) } }, outgoing = outbox.waits).also { rooms ->
                            outbox.resume(scope + checkNotNull(sends), it, (state as AccountState.Connected).userId, rooms.state, rooms.connection)
                            sending = scope.launch { SendWorker.follow(application, foreground, rooms.unsent) }
                            if (BuildConfig.PUSH_GATEWAY.isNotEmpty()) pushRegistration = scope.launch {
                                PushRegistrationWorker.followConnection(application, rooms.connection)
                            }
                        }
                    }
                    mutableIdentity.value = next?.let { IdentityVerification(scope, it) }
                    mutableActivity.value = next?.let { client ->
                        MatrixActivity((state as AccountState.Connected).userId, scope, { roomId, ids -> client.memberNames(roomId, ids) },
                            { roomId, eventId -> reactedEvent(client, roomId, eventId) }).also {
                            scope.launch(Dispatchers.Default) {
                                try {
                                    client.registerNotificationHandler(it.listener)
                                } catch (cancelled: CancellationException) {
                                    throw cancelled
                                } catch (_: Exception) {
                                    // Activity then lists only what pushes deliver.
                                }
                            }
                        }
                    }
                }
            }
        }
        account.restore()
    }

    companion object {
        @Volatile private var instance: AccountRuntime? = null

        fun get(application: Application): AccountRuntime = instance ?: synchronized(this) {
            instance ?: AccountRuntime(application).also { instance = it }
        }
    }
}
