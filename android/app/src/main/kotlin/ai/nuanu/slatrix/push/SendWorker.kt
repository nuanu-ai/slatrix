package ai.nuanu.slatrix.push

import ai.nuanu.slatrix.core.AccountRuntime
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
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.dropWhile
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first

/** Android freezes the app soon after it's hidden, so what you sent just before, or offline, goes out from here. */
class SendWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result = try {
        val runtime = AccountRuntime.get(applicationContext as Application)
        val account = runtime.account.backgroundSession()
        if (account == null || runtime.rooms.filterNotNull().first { it.client === account.client }.finishSending()) Result.success()
        else Result.retry()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        Result.retry()
    }

    companion object {
        private const val NAME = "send"

        internal suspend fun follow(context: Context, foreground: Flow<Boolean>, unsent: Flow<Boolean>) {
            // Work scheduled before the process ended is still scheduled.
            combine(foreground.dropWhile { !it }, unsent) { visible, waits -> !visible && waits }.distinctUntilChanged().collect { if (it) enqueue(context) }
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
