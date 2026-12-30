package org.opensource.openscribe.sync

import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.UUID

sealed interface SyncResult {
    /** [copies] counts notes kept twice because both sides had changed. */
    data class Done(val downloaded: Int = 0, val uploaded: Int = 0, val copies: Int = 0) : SyncResult
    data class Failed(val error: CloudError) : SyncResult
}

data class SyncState(
    val running: Boolean = false,
    /** Null after a sync that worked. */
    val error: CloudError? = null,
)

/**
 * Two-way sync as docs/SYNC.md describes it: download until there is no more, apply, then upload.
 *
 * Every page is applied in one transaction with its cursor, so stopping at any point loses nothing and repeats at most a
 * page. The sync works on the library of the account it started with, whatever is signed in or shown meanwhile. One runs
 * at a time; a second call waits and then runs.
 */
class SyncEngine(
    private val store: LibraryStore,
    private val api: CloudApi,
    private val sessions: SyncSessions,
    private val deviceName: () -> String,
    private val onChanged: () -> Unit = {},
    /** Notes were kept twice, because this phone and another device had both changed them. */
    private val onCopies: (Int) -> Unit = {},
    private val now: () -> Long = System::currentTimeMillis,
    private val newId: () -> String = { UUID.randomUUID().toString() },
    private val io: CoroutineDispatcher = Dispatchers.IO,
    private val maxBatchBytes: Int = MAX_BATCH_BYTES,
) {
    private val mutex = Mutex()
    private val _state = MutableStateFlow(SyncState())
    val state: StateFlow<SyncState> = _state.asStateFlow()

    suspend fun sync(): SyncResult = withContext(io) {
        mutex.withLock {
            _state.value = _state.value.copy(running = true)
            var error = _state.value.error
            try {
                val result = attempt()
                error = (result as? SyncResult.Failed)?.error
                result
            } finally {
                _state.value = SyncState(running = false, error = error)
                onChanged()
            }
        }
    }

    private suspend fun attempt(): SyncResult {
        var session: Session? = null
        return try {
            session = sessions.current() ?: return SyncResult.Failed(CloudError.SignedOut)
            Run(session).run()
        } catch (e: CancellationException) {
            throw e
        } catch (e: CloudApiException) {
            if (e.error == CloudError.Unauthorized) session?.let { sessions.unauthorized(it) }
            SyncResult.Failed(e.error)
        } catch (e: Exception) {
            // Without the message, which could quote a document.
            Log.w("OpenScribe", "Sync stopped on ${e.javaClass.simpleName}")
            SyncResult.Failed(CloudError.Storage)
        }
    }

    private inner class Run(private val session: Session) {
        private val library = session.account.library
        private var downloaded = 0
        private var uploaded = 0
        private var copies = 0

        suspend fun run(): SyncResult {
            repeat(MAX_ROUNDS) {
                download()
                if (!upload()) {
                    store.transaction {
                        checkSession()
                        store.setLastSyncedAt(library, now())
                    }
                    return SyncResult.Done(downloaded, uploaded, copies)
                }
                // Something changed on the server since the download: get it and apply the table again.
            }
            return SyncResult.Failed(CloudError.StillConflicting)
        }

        private fun checkSession() {
            if (!sessions.isCurrent(session)) throw CloudApiException(CloudError.SignedOut)
        }

        private suspend fun download() {
            var restarts = 0
            while (true) {
                checkSession()
                val point = store.syncPoint(library)
                val page = api.documents(session.token, point.cursor)
                if (page.library != null && point.cloudLibrary != null && page.library != point.cloudLibrary) {
                    // The cloud library was deleted and its revisions began again. This page is only the part after a
                    // cursor that no longer means anything.
                    if (++restarts > MAX_ROUNDS) throw CloudApiException(CloudError.BadReply)
                    store.startOver(library, page.library)
                    continue
                }
                val copiesBefore = copies
                store.transaction {
                    // In here too: a sign-in may have moved this library to its account's id during the request.
                    checkSession()
                    page.documents.forEach(::apply)
                    store.saveSyncPoint(library, SyncPoint(page.cursor, page.library ?: point.cloudLibrary))
                }
                if (page.documents.isNotEmpty()) onChanged()
                if (copies > copiesBefore) onCopies(copies - copiesBefore)
                if (!page.hasMore) return
            }
        }

        private fun apply(server: ServerDocument) {
            val local = store.get(library, server.document.id)
            val hash = server.document.contentHash
            fun takeServer() = store.put(library, StoredDocument(server.document, server.rev, syncedHash = hash))
            /** The local text as a note of its own, which the next upload creates on the server. */
            fun keepLocal(title: String) {
                val time = now()
                store.put(library, StoredDocument(local!!.document.copy(id = newId(), title = title, updatedAt = time)))
                copies++
            }
            when (merge(local, server)) {
                Merge.NOTHING -> return
                Merge.TAKE_SERVER -> takeServer()
                Merge.RECORD_REV -> store.put(library, local!!.copy(rev = server.rev, syncedHash = hash, sentHash = null))
                Merge.KEEP_BOTH -> {
                    takeServer()
                    keepLocal(copyTitle(local!!.document.title, deviceName()))
                }
                Merge.DELETE_LOCAL -> store.remove(library, server.document.id)
                Merge.KEEP_AS_NEW -> {
                    store.remove(library, server.document.id)
                    keepLocal(local!!.document.title)
                }
            }
            downloaded++
        }

        /** Returns true if the server refused something because it has a newer revision. */
        private suspend fun upload(): Boolean {
            var conflict = false
            val ids = ArrayDeque(store.toUpload(library))
            while (ids.isNotEmpty()) {
                // Checked each time, so turning uploads off or signing out stops a long upload.
                checkSession()
                if (!store.uploads(library)) return false
                val batch = nextBatch(ids)
                if (batch.isNotEmpty() && send(batch)) conflict = true
            }
            return conflict
        }

        private inner class Upload(val stored: StoredDocument, val json: JSONObject)

        /**
         * Takes documents off [ids] up to the server's limits, as they are now, and notes what is about to be sent: if the
         * reply is lost, that is how the next download recognizes our own write.
         */
        private fun nextBatch(ids: ArrayDeque<String>): List<Upload> = store.transaction {
            val batch = mutableListOf<Upload>()
            var bytes = 0
            while (ids.isNotEmpty() && batch.size < MAX_BATCH) {
                val stored = store.get(library, ids.first())
                if (stored != null && stored.dirty && !stored.rejected) {
                    val json = DocumentJson.upload(stored)
                    val size = json.toString().toByteArray(Charsets.UTF_8).size + 1
                    if (batch.isNotEmpty() && bytes + size > maxBatchBytes) break
                    bytes += size
                    if (!stored.deleted) store.put(library, stored.copy(sentHash = stored.document.contentHash))
                    batch += Upload(stored, json)
                }
                ids.removeFirst()
            }
            batch
        }

        private suspend fun send(batch: List<Upload>): Boolean {
            val results = try {
                api.upload(session.token, batch.map { it.json })
            } catch (e: CloudApiException) {
                if (e.error != CloudError.TooLarge) throw e
                if (batch.size > 1) {
                    val half = batch.size / 2
                    val first = send(batch.take(half))
                    return send(batch.drop(half)) || first
                }
                listOf(UploadResult(UploadStatus.INVALID, 0))
            }
            store.transaction {
                checkSession()
                batch.zip(results).forEach { (sent, result) -> record(sent.stored, result) }
            }
            return results.any { it.status == UploadStatus.CONFLICT }
        }

        /** Notes the outcome on the document as it is now: it may have been edited or deleted during the upload. */
        private fun record(sent: StoredDocument, result: UploadResult) {
            val current = store.get(library, sent.document.id) ?: return
            val hash = sent.document.contentHash
            when (result.status) {
                UploadStatus.CONFLICT -> return
                UploadStatus.INVALID -> {
                    val same = current.deleted == sent.deleted && current.document.contentHash == hash
                    // The server never had it, so it mustn't be recognized as ours later.
                    store.put(library, current.copy(rejected = current.rejected || same, sentHash = if (sent.deleted) current.sentHash else null))
                }
                UploadStatus.ACCEPTED -> {
                    uploaded++
                    if (sent.deleted) {
                        if (current.deleted) store.remove(library, sent.document.id)
                        // The person undid it meanwhile: the note goes up again on top of its own deletion.
                        else store.put(library, current.copy(rev = result.rev, syncedHash = null, sentHash = null))
                    }
                    else store.put(library, current.copy(rev = result.rev, syncedHash = hash, sentHash = null))
                }
            }
        }
    }

    private companion object {
        const val MAX_ROUNDS = 4
        /** The server takes 200 documents and 5 MB per request. */
        const val MAX_BATCH = 100
        const val MAX_BATCH_BYTES = 4_000_000
    }
}
