package org.opensource.openscribe.sync

fun note(id: String, body: String, title: String = "T", at: Long = 1_000) = Document(id, Document.NOTE, title, at, at, body)

/** [LibraryStore] in maps. A transaction that throws puts everything back. */
open class MemoryLibrary : LibraryStore {
    private data class Info(val point: SyncPoint = SyncPoint(), val uploads: Boolean = false, val syncedAt: Long? = null)
    private var documents = LinkedHashMap<Pair<String, String>, StoredDocument>()
    private var infos = HashMap<String, Info>()
    private var moved = HashMap<String, String>()
    private var active = LibraryStore.LOCAL
    private var depth = 0

    @Synchronized override fun <T> transaction(block: () -> T): T {
        val before = Triple(LinkedHashMap(documents), HashMap(infos), active)
        depth++
        try {
            return block()
        } catch (e: Throwable) {
            documents = before.first; infos = before.second; active = before.third
            throw e
        } finally {
            depth--
        }
    }

    private fun info(library: String) = infos[library] ?: Info()
    private fun of(library: String) = documents.filterKeys { it.first == library }.values

    @Synchronized override fun active() = active
    @Synchronized override fun activate(library: String, formerly: String?) {
        if (library != LibraryStore.LOCAL) moved.remove(library)
        if (formerly != null && formerly != LibraryStore.LOCAL && formerly != library) {
            if (exists(formerly)) moved[formerly] = library
            moved.replaceAll { _, now -> if (now == formerly) library else now }
            infos.remove(formerly)?.let { infos.putIfAbsent(library, it) }
            of(formerly).toList().forEach { old ->
                remove(formerly, old.document.id)
                if (get(library, old.document.id) == null) put(library, old)
                else if (old.dirty && !old.deleted) put(library, StoredDocument(old.document.copy(id = java.util.UUID.randomUUID().toString())))
            }
        }
        if (library != LibraryStore.LOCAL) {
            if (library !in infos) infos[library] = Info(uploads = uploads(LibraryStore.LOCAL))
            of(LibraryStore.LOCAL).toList().forEach { put(library, it); remove(LibraryStore.LOCAL, it.document.id) }
            infos.remove(LibraryStore.LOCAL)
            moved.putIfAbsent(LibraryStore.LOCAL, library)
        }
        active = library
    }
    private fun exists(library: String) = library in infos || of(library).isNotEmpty()
    @Synchronized override fun resolve(library: String): String? {
        val name = moved[library] ?: library
        return name.takeIf { it == LibraryStore.LOCAL || it == active || exists(it) }
    }
    @Synchronized override fun syncPoint(library: String) = info(library).point
    @Synchronized override fun saveSyncPoint(library: String, point: SyncPoint) { infos[library] = info(library).copy(point = point) }
    @Synchronized override fun startOver(library: String, cloudLibrary: String) {
        of(library).toList().forEach { put(library, it.copy(rev = 0, syncedHash = it.syncedHash.takeIf { _ -> it.deleted || it.document.isReadOnly }, sentHash = null, rejected = false)) }
        saveSyncPoint(library, SyncPoint(0, cloudLibrary))
    }
    @Synchronized override fun uploads(library: String) = info(library).uploads
    @Synchronized override fun setUploads(library: String, on: Boolean) { infos[library] = info(library).copy(uploads = on) }
    @Synchronized override fun lastSyncedAt(library: String) = info(library).syncedAt
    @Synchronized override fun setLastSyncedAt(library: String, at: Long) { infos[library] = info(library).copy(syncedAt = at) }
    @Synchronized override fun get(library: String, id: String) = documents[library to id]
    @Synchronized override fun put(library: String, stored: StoredDocument) { documents[library to stored.document.id] = stored }
    @Synchronized override fun remove(library: String, id: String) { documents.remove(library to id) }
    @Synchronized override fun toUpload(library: String) =
        of(library).filter { it.dirty && !it.rejected }.sortedBy { it.document.updatedAt }.map { it.document.id }
    @Synchronized override fun pending(library: String) =
        of(library).filter { it.dirty }.let { all -> PendingUploads(all.size, all.count { it.rejected }) }

    private fun shown(library: String, kind: String?) = of(library)
        .filter { !it.deleted && if (kind == null) it.document.kind in setOf("note", "meeting") else it.document.kind == kind }
        .map { it.document }.reversed().sortedByDescending { it.createdAt }
    private fun summary(library: String, d: Document) = DocumentSummary(
        d.id, d.kind, d.title, d.createdAt, d.updatedAt, d.durationSeconds, d.body.ifEmpty { d.summary.orEmpty() }.take(LibraryStore.PREVIEW),
        refused = get(library, d.id)!!.rejected,
    )

    @Synchronized override fun recent(library: String, kind: String?, limit: Int, offset: Int) =
        shown(library, kind).drop(offset).take(limit).map { summary(library, it) }
    @Synchronized override fun search(library: String, query: String, kind: String?, limit: Int): List<DocumentSummary> {
        val words = LibraryStore.words(query)
        if (words.isEmpty()) return emptyList()
        return shown(library, kind).filter { d ->
            val text = " " + (listOf(d.title, d.body, d.summary.orEmpty(), d.transcript.orEmpty()) + d.actionItems + d.tags).joinToString(" ")
            words.all { Regex("(?iu)[^\\p{L}\\p{N}]" + Regex.escape(it)).containsMatchIn(text) }
        }.take(limit).map { summary(library, it) }
    }
    @Synchronized override fun actionItems(library: String, limit: Int) = shown(library, Document.MEETING)
        .flatMap { d -> d.actionItems.map { ActionItem(it, d.id, d.title, d.createdAt) } }.take(limit)
}
