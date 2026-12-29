package org.opensource.openscribe.sync

/** Where a library's next download starts. [cloudLibrary] is the server's opaque `library` id. */
data class SyncPoint(val cursor: Long = 0, val cloudLibrary: String? = null)

/** A document in a list, without its full text. */
data class DocumentSummary(
    val id: String,
    val kind: String,
    val title: String,
    val createdAt: Long,
    val updatedAt: Long,
    val durationSeconds: Double,
    /** The start of the text, or the matching part in search results. */
    val preview: String,
    /** The server refused it, so it is only on this phone until it changes. */
    val refused: Boolean = false,
) {
    override fun toString() = "DocumentSummary(id=$id, kind=$kind)"
}

/** An action item and the meeting it came from. */
data class ActionItem(val text: String, val meetingId: String, val meetingTitle: String, val meetingAt: Long) {
    override fun toString() = "ActionItem(meetingId=$meetingId)"
}

/** Notes not uploaded yet, and how many of those the server refused as invalid. */
data class PendingUploads(val waiting: Int = 0, val refused: Int = 0)

/**
 * The libraries on this phone: SQLite in the app, a map in tests. Each account's documents are kept apart under its
 * key, and every call names the library it means, so a sync can only touch the library of the account it signed in
 * with. Notes made before the first sign-in belong to [LOCAL]. Blocking and thread-safe: call off the main thread.
 */
interface LibraryStore {
    /** All or nothing, and exclusive of other writers. May be nested. */
    fun <T> transaction(block: () -> T): T

    /** The library the app shows. It stays the same after signing out. */
    fun active(): String

    /**
     * Shows [library] from now on. Notes in [LOCAL] move into it, with [LOCAL]'s upload choice if the library is new
     * here. Any other account's library is left alone.
     *
     * [formerly] is the name the same account's library may still have on this phone. It becomes [library], or joins it if
     * both exist, so an account never has two.
     */
    fun activate(library: String, formerly: String? = null)

    /**
     * What the library that was called [library] is called now, or null if it isn't on this phone. [activate] renames
     * libraries, also under an open editor or a recording that isn't a note yet, and this remembers where each one went.
     */
    fun resolve(library: String): String?

    fun syncPoint(library: String): SyncPoint
    fun saveSyncPoint(library: String, point: SyncPoint)

    /**
     * The cloud library started over: forget the cursor, every `rev` and what notes were last synced as, and keep every
     * document. A note counts as changed here again, so an older version from another device can't replace it unnoticed.
     */
    fun startOver(library: String, cloudLibrary: String)

    /** Off until a sign-in or the person sets it. */
    fun uploads(library: String): Boolean
    fun setUploads(library: String, on: Boolean)

    fun lastSyncedAt(library: String): Long?
    fun setLastSyncedAt(library: String, at: Long)

    /** Any stored document, including ones waiting for their deletion to be uploaded. */
    fun get(library: String, id: String): StoredDocument?
    fun put(library: String, stored: StoredDocument)
    fun remove(library: String, id: String)

    /** Ids to upload: [StoredDocument.dirty] and not refused. */
    fun toUpload(library: String): List<String>
    fun pending(library: String): PendingUploads

    /** Notes and meetings, or only [kind], newest first. */
    fun recent(library: String, kind: String?, limit: Int, offset: Int): List<DocumentSummary>
    /** Documents containing every word of [query], matching from the start of words, newest first. */
    fun search(library: String, query: String, kind: String?, limit: Int): List<DocumentSummary>
    /** Newest meeting first. */
    fun actionItems(library: String, limit: Int): List<ActionItem>

    companion object {
        /** The library before anyone signs in. */
        const val LOCAL = ""
        const val PREVIEW = 300

        /** The searchable words in what someone typed. */
        fun words(query: String): List<String> = query.map { if (it.isISOControl()) ' ' else it }.joinToString("").split(Regex("\\s+"))
            .map { word -> word.replace("\"", " ").trim { !it.isLetterOrDigit() } }
            .filter { it.isNotEmpty() }
    }
}
