package org.opensource.openscribe.sync

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/**
 * Decides when to sync while the app is running: at once when asked, [editDelayMs] after an edit (so a burst of edits is
 * one upload), and again after a failure with a doubling delay. Waits for a network instead of failing without one.
 */
class SyncRunner(
    private val scope: CoroutineScope,
    private val online: StateFlow<Boolean>,
    private val editDelayMs: Long = 5_000,
    private val minBackoffMs: Long = 5_000,
    private val maxBackoffMs: Long = 15 * 60_000,
    private val sync: suspend () -> SyncResult,
) {
    private val due = Channel<Unit>(Channel.CONFLATED)
    private var timer: Job? = null
    private var backoff = minBackoffMs
    /** A retry is scheduled. Edits wait for it, so typing doesn't hammer a server that is in trouble. */
    private var retrying = false
    /** The network went away since the last sync started. */
    @Volatile private var lostNetwork = false

    init {
        scope.launch {
            for (ignored in due) {
                online.first { it }
                lostNetwork = false
                finished(sync())
            }
        }
        // Back online after a failure: no reason to wait out the delay.
        scope.launch { online.collect { if (!it) lostNetwork = true else if (lostNetwork && isRetrying()) now() } }
    }

    /** Sign-in, launch, return to the foreground, or the person asked. */
    @Synchronized fun now() {
        timer?.cancel()
        timer = null
        retrying = false
        due.trySend(Unit)
    }

    /** Something changed here. */
    @Synchronized fun edited() {
        if (timer?.isActive != true) startTimer(editDelayMs)
    }

    @Synchronized private fun isRetrying() = retrying

    @Synchronized private fun finished(result: SyncResult) {
        val error = (result as? SyncResult.Failed)?.error
        if (error == null || !error.retryable) {
            backoff = minBackoffMs
            retrying = false
            return
        }
        timer?.cancel()
        retrying = true
        startTimer(maxOf(backoff, (error as? CloudError.Busy)?.retryAfterMs ?: 0))
        backoff = (backoff * 2).coerceAtMost(maxBackoffMs)
    }

    private fun startTimer(delayMs: Long) {
        timer = scope.launch {
            delay(delayMs)
            due.trySend(Unit)
        }
    }
}
