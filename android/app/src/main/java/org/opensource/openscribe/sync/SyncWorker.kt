package org.opensource.openscribe.sync

import android.content.Context
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import org.opensource.openscribe.LibraryHub
import java.util.concurrent.TimeUnit

/** Syncs when the app isn't running: every hour, and soon after an edit in case Android closes the app first. */
class SyncWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        LibraryHub.init(applicationContext)
        val error = (LibraryHub.syncNow() as? SyncResult.Failed)?.error
        return if (error?.retryable == true) Result.retry() else Result.success()
    }

    companion object {
        private const val PERIODIC = "library-sync"
        private const val AFTER_EDIT = "library-sync-edit"
        private val online = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

        fun schedule(context: Context) {
            val work = PeriodicWorkRequestBuilder<SyncWorker>(1, TimeUnit.HOURS).setConstraints(online).build()
            WorkManager.getInstance(context).enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.KEEP, work)
        }

        fun afterEdit(context: Context) {
            val work = OneTimeWorkRequestBuilder<SyncWorker>().setConstraints(online).setInitialDelay(1, TimeUnit.MINUTES).build()
            WorkManager.getInstance(context).enqueueUniqueWork(AFTER_EDIT, ExistingWorkPolicy.KEEP, work)
        }

        fun cancel(context: Context) {
            WorkManager.getInstance(context).cancelUniqueWork(PERIODIC)
            WorkManager.getInstance(context).cancelUniqueWork(AFTER_EDIT)
        }
    }
}
