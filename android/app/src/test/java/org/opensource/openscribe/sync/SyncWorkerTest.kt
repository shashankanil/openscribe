package org.opensource.openscribe.sync

import android.app.Application
import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.CoroutineWorker
import androidx.work.ListenableWorker
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkerFactory
import androidx.work.WorkerParameters
import androidx.work.testing.WorkManagerTestInitHelper
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.UUID
import java.util.concurrent.Executors

/** The run after an edit, on the real WorkManager with a stand-in for the sync. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class SyncWorkerTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val manager get() = WorkManager.getInstance(context)
    private val started = java.util.concurrent.LinkedBlockingQueue<CompletableDeferred<ListenableWorker.Result>>()

    @Before fun setUp() {
        val factory = object : WorkerFactory() {
            override fun createWorker(appContext: Context, workerClassName: String, workerParameters: WorkerParameters) =
                object : CoroutineWorker(appContext, workerParameters) {
                    override suspend fun doWork() = CompletableDeferred<Result>().also { started += it }.await()
                }
        }
        WorkManagerTestInitHelper.initializeTestWorkManager(
            context, Configuration.Builder().setWorkerFactory(factory).setExecutor(Executors.newCachedThreadPool()).build(),
        )
    }

    private fun works() = manager.getWorkInfosForUniqueWork(SyncWorker.AFTER_EDIT).get()
    private fun states() = works().map { it.state }.filter { !it.isFinished }.sorted()
    private fun edit() = runBlocking { SyncWorker.afterEdit(context) }
    /** The network is there and the delay is over. */
    private fun run(id: UUID): CompletableDeferred<ListenableWorker.Result> {
        WorkManagerTestInitHelper.getTestDriver(context)!!.run { setAllConstraintsMet(id); setInitialDelayMet(id) }
        return started.poll(20, java.util.concurrent.TimeUnit.SECONDS)!!
    }
    private fun waitFor(vararg expected: WorkInfo.State) = runBlocking {
        try { withTimeout(20_000) { while (states() != expected.toList()) kotlinx.coroutines.delay(20) } } catch (_: Exception) {}
        assertEquals(expected.toList(), states())
    }

    @Test fun anEditDuringARunGetsAnotherRunAndTypingMakesNoChain() {
        repeat(20) { edit() }
        assertEquals(listOf(WorkInfo.State.ENQUEUED), states())
        val first = works().single()
        val running = run(first.id)
        waitFor(WorkInfo.State.RUNNING)

        runBlocking { List(20) { async { SyncWorker.afterEdit(context) } }.awaitAll() }
        assertEquals("one more run, however much is typed", listOf(WorkInfo.State.RUNNING, WorkInfo.State.BLOCKED), states())

        running.complete(ListenableWorker.Result.success())
        waitFor(WorkInfo.State.ENQUEUED)
        run(works().single { it.state == WorkInfo.State.ENQUEUED }.id).complete(ListenableWorker.Result.success())
        waitFor()
        edit()
        waitFor(WorkInfo.State.ENQUEUED)
    }

    @Test fun anEditWhileWaitingToTryAgainIsInThatRun() {
        edit()
        run(works().single().id).complete(ListenableWorker.Result.retry())
        waitFor(WorkInfo.State.ENQUEUED)
        repeat(5) { edit() }
        assertEquals("the retry starts after the edit, so it reads it", listOf(WorkInfo.State.ENQUEUED), states())
    }

    @Test fun anEditAfterSigningInAgainGetsARun() {
        edit()
        SyncWorker.cancel(context)
        waitFor()
        edit()
        waitFor(WorkInfo.State.ENQUEUED)
    }
}
