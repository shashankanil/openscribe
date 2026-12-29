package org.opensource.openscribe.sync

import android.content.Context
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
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
        internal const val AFTER_EDIT = "library-sync-edit"
        private val online = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

        fun schedule(context: Context) {
            val work = PeriodicWorkRequestBuilder<SyncWorker>(1, TimeUnit.HOURS).setConstraints(online).build()
            WorkManager.getInstance(context).enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.KEEP, work)
        }

        private val enqueuing = Mutex()

        /**
         * Makes sure a run starts after this edit. One that hasn't started yet, or waits to try again, will read the edit and
         * is enough. One that is running may be past it, so a single other run is lined up behind it. Typing for a while
         * therefore never makes more than two.
         */
        suspend fun afterEdit(context: Context) = withContext(Dispatchers.IO) {
            // One at a time, and until it is stored, so that the next edit sees what this one lined up.
            enqueuing.withLock {
                val manager = WorkManager.getInstance(context)
                val states = manager.getWorkInfosForUniqueWork(AFTER_EDIT).get().map { it.state }
                if (states.any { it == WorkInfo.State.ENQUEUED || it == WorkInfo.State.BLOCKED }) return@withLock
                val work = OneTimeWorkRequestBuilder<SyncWorker>().setConstraints(online).setInitialDelay(1, TimeUnit.MINUTES).build()
                manager.enqueueUniqueWork(AFTER_EDIT, ExistingWorkPolicy.APPEND_OR_REPLACE, work).result.get()
                Unit
            }
        }

        fun cancel(context: Context) {
            WorkManager.getInstance(context).cancelUniqueWork(PERIODIC)
            WorkManager.getInstance(context).cancelUniqueWork(AFTER_EDIT)
        }
    }
}
