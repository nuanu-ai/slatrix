package ai.nuanu.slatrix

import android.app.Application
import android.os.SystemClock
import ai.nuanu.slatrix.core.AccountRuntime
import ai.nuanu.slatrix.core.AccountState
import ai.nuanu.slatrix.core.CarriedDrafts
import ai.nuanu.slatrix.core.MatrixMain
import ai.nuanu.slatrix.core.MatrixSearch
import ai.nuanu.slatrix.core.MatrixPeople
import ai.nuanu.slatrix.core.MatrixWorkspace
import ai.nuanu.slatrix.core.Trip
import ai.nuanu.slatrix.core.WrittenThreads
import ai.nuanu.slatrix.push.NotificationTarget
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CompletableJob
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch
import kotlinx.coroutines.plus
import kotlinx.coroutines.withContext
import kotlin.time.Duration.Companion.milliseconds
import org.matrix.rustcomponents.sdk.Client

class AccountViewModel(application: Application) : AndroidViewModel(application) {
    private val runtime = AccountRuntime.get(application)
    val account = runtime.account
    val identity = runtime.identity
    val rooms = runtime.rooms
    val activity = runtime.activity
    private val mutableWorkspace = MutableStateFlow<MatrixWorkspace?>(null)
    val workspace = mutableWorkspace.asStateFlow()
    /** The thread pushed over whatever is open, with its own timeline and draft. */
    private val mutableThreads = MutableStateFlow<MatrixWorkspace?>(null)
    val threads = mutableThreads.asStateFlow()
    private val mutableSearch = MutableStateFlow<MatrixSearch?>(null)
    val search = mutableSearch.asStateFlow()
    private val mutablePeople = MutableStateFlow<MatrixPeople?>(null)
    val people = mutablePeople.asStateFlow()
    private val mutableNotificationTarget = MutableStateFlow<NotificationTarget?>(null)
    val notificationTarget = mutableNotificationTarget.asStateFlow()

    fun openNotification(target: NotificationTarget) { mutableNotificationTarget.value = target }

    fun notificationHandled(target: NotificationTarget) {
        if (mutableNotificationTarget.value == target) mutableNotificationTarget.value = null
    }

    private val scope = viewModelScope + MatrixMain

    init {
        scope.launch {
            var hidden = SystemClock.elapsedRealtime()
            runtime.foreground.collect { shows ->
                val now = SystemClock.elapsedRealtime()
                if (shows) listOf(workspace, threads).forEach { it.value?.returned((now - hidden).milliseconds) } else hidden = now
            }
        }
        scope.launch {
            var client: Client? = null
            var hold: CompletableJob? = null
            try {
                account.state.collect { state ->
                    val next = (state as? AccountState.Connected)?.client
                    if (next !== client) {
                        mutableThreads.value?.close()
                        mutableWorkspace.value?.close()
                        mutableSearch.value?.close()
                        hold?.complete()
                        client = next
                        hold = next?.let(account::hold)
                        if (next != null) {
                            val written = WrittenThreads.stored(application, WrittenThreads.WRITTEN, state.userId)
                            val drafts = CarriedDrafts(WrittenThreads.stored(application, CarriedDrafts.THREADS, state.userId), account::claimDraft)
                            val trip = Trip()
                            mutableWorkspace.value = MatrixWorkspace(scope, next, written = written, drafts = drafts, outbox = runtime.outbox, trip = trip)
                            mutableThreads.value = MatrixWorkspace(scope, next, written = written, drafts = drafts, outbox = runtime.outbox, trip = trip)
                        } else {
                            mutableWorkspace.value = null
                            mutableThreads.value = null
                        }
                        mutableSearch.value = next?.let { MatrixSearch(scope, it) }
                        mutablePeople.value?.close()
                        mutablePeople.value = next?.let { MatrixPeople(scope, it) }
                    }
                }
            } finally {
                withContext(NonCancellable) {
                    mutableSearch.value?.close()
                    mutablePeople.value?.close()
                    mutableThreads.value?.close()
                    mutableWorkspace.value?.close()
                    hold?.complete()
                }
            }
        }
    }
}
