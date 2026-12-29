package org.opensource.openscribe.sync

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class SyncRunnerTest {
    private val online = MutableStateFlow(true)
    private var result: SyncResult = SyncResult.Done()
    private var runs = 0

    private fun runner(scope: CoroutineScope) = SyncRunner(scope, online, 5_000, 1_000, 4_000) { runs++; result }

    @Test fun aBurstOfEditsIsOneSyncAndAskingIsImmediate() = runTest {
        val runner = runner(backgroundScope)
        repeat(3) { runner.edited(); advanceTimeBy(1_000) }
        assertEquals(0, runs)
        advanceTimeBy(2_001)
        assertEquals(1, runs)
        runner.now(); runCurrent()
        assertEquals(2, runs)
        advanceTimeBy(100_000)
        assertEquals(2, runs)
    }

    @Test fun failuresBackOffUntilOneWorks() = runTest {
        val runner = runner(backgroundScope)
        result = SyncResult.Failed(CloudError.Server(500))
        runner.now(); runCurrent()
        listOf(1_000L, 2_000L, 4_000L, 4_000L).forEachIndexed { i, wait ->
            runner.edited()
            advanceTimeBy(wait - 100); assertEquals(i + 1, runs)
            advanceTimeBy(101); assertEquals(i + 2, runs)
        }
        result = SyncResult.Failed(CloudError.Busy(60_000))
        advanceTimeBy(4_001)
        val before = runs
        advanceTimeBy(59_000); assertEquals(before, runs)
        result = SyncResult.Done()
        advanceTimeBy(100_000); assertEquals(before + 1, runs)
    }

    @Test fun signedOutIsNotRetried() = runTest {
        val runner = runner(backgroundScope)
        result = SyncResult.Failed(CloudError.Unauthorized)
        runner.now()
        advanceTimeBy(1_000_000)
        assertEquals(1, runs)
    }

    @Test fun waitsForANetworkAndRetriesWhenItReturns() = runTest {
        online.value = false
        val runner = runner(backgroundScope)
        runner.now()
        advanceTimeBy(1_000_000)
        assertEquals(0, runs)
        result = SyncResult.Failed(CloudError.Network)
        online.value = true; runCurrent()
        assertEquals(1, runs)
        online.value = false; runCurrent()
        result = SyncResult.Done()
        online.value = true; runCurrent()
        assertEquals("no waiting for the backoff", 2, runs)
    }
}
