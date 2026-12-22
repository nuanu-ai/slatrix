package ai.nuanu.slatrix.push

import ai.nuanu.slatrix.core.AccountRuntime
import ai.nuanu.slatrix.core.AccountState
import ai.nuanu.slatrix.core.MatrixRooms
import ai.nuanu.slatrix.core.quietly
import android.app.Application
import android.content.Context
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit
import org.matrix.rustcomponents.sdk.Client
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.dropWhile
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.mapLatest
import kotlinx.coroutines.withTimeoutOrNull

/** Android freezes the app soon after it's hidden, so what you sent just before, or offline, goes out from here. */
class SendWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result {
        val runtime = AccountRuntime.get(applicationContext as Application)
        val finished = quietly {
            finish(RUN_MILLIS, { runtime.account.backgroundSession()?.takeIf { it.expiry == null }?.client },
                runtime.account.state.map { (it as? AccountState.Connected)?.client }, runtime.rooms)
        }
        return when {
            finished == true -> Result.success()
            // About an hour of tries; what's left then waits for the app to open.
            runAttemptCount < 7 -> Result.retry()
            else -> Result.failure()
        }
    }

    companion object {
        private const val NAME = "send"
        private const val SETTLE_MILLIS = 1_000L
        /** Under the ten minutes Android gives a worker. */
        private const val RUN_MILLIS = 540_000L

        /** Whether nothing that can go is left; when the account goes, what waited went with it. */
        @OptIn(ExperimentalCoroutinesApi::class)
        internal suspend fun finish(limitMillis: Long, session: suspend () -> Client?, clients: Flow<Client?>, rooms: Flow<MatrixRooms?>): Boolean =
            withTimeoutOrNull(limitMillis) {
                val client = session() ?: return@withTimeoutOrNull true
                combine(clients, rooms) { current, list -> current to list }.distinctUntilChanged().mapLatest { (current, list) ->
                    if (current !== client) true else list?.takeIf { it.client === client }?.finishSending()
                }.filterNotNull().first()
            } == true

        internal suspend fun follow(context: Context, foreground: Flow<Boolean>, unsent: Flow<Boolean>) {
            // Work scheduled before the process ended is still scheduled.
            combine(foreground.dropWhile { !it }, unsent) { visible, waits -> visible to waits }.distinctUntilChanged().collectLatest { (visible, waits) ->
                if (!waits) return@collectLatest
                // An app can be swiped away or crash while it's open; most messages are gone before this runs.
                if (visible) delay(SETTLE_MILLIS)
                enqueue(context)
            }
        }

        private fun enqueue(context: Context) {
            val request = OneTimeWorkRequestBuilder<SendWorker>()
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                .build()
            // Replaced, so leaving the app again doesn't wait out an earlier failure's pause.
            WorkManager.getInstance(context).enqueueUniqueWork(NAME, ExistingWorkPolicy.REPLACE, request)
        }
    }
}
