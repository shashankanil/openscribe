package org.opensource.openscribe.sync

import android.content.ContentValues
import android.content.Context
import android.database.AbstractWindowedCursor
import android.database.Cursor
import android.database.CursorWindow
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import org.json.JSONArray

/**
 * [LibraryStore] in the app's private database, with an FTS4 index kept up to date by triggers. (FTS4 because
 * Android documents it for every version; FTS5 isn't promised.) Excluded from backups with everything else.
 */
class SqliteLibrary(context: Context, name: String? = "library.db") : LibraryStore {
    private val helper = object : SQLiteOpenHelper(context.applicationContext, name, null, VERSION) {
        // Readers don't wait while a page of downloads is written.
        init { setWriteAheadLoggingEnabled(true) }

        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL("CREATE TABLE active (one INTEGER PRIMARY KEY CHECK (one = 1), library TEXT NOT NULL)")
            db.execSQL(
                "CREATE TABLE libraries (library TEXT PRIMARY KEY, cursor INTEGER NOT NULL DEFAULT 0, cloud_library TEXT, " +
                    "uploads INTEGER NOT NULL DEFAULT 0, synced_at INTEGER)"
            )
            db.execSQL(
                "CREATE TABLE documents (pk INTEGER PRIMARY KEY, library TEXT NOT NULL, id TEXT NOT NULL, kind TEXT NOT NULL, " +
                    "title TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, body TEXT NOT NULL, " +
                    "summary TEXT, transcript TEXT, action_items TEXT NOT NULL, duration REAL NOT NULL, tags TEXT NOT NULL, " +
                    "rev INTEGER NOT NULL, synced_hash TEXT, sent_hash TEXT, deleted INTEGER NOT NULL, " +
                    "rejected INTEGER NOT NULL, dirty INTEGER NOT NULL, UNIQUE (library, id))"
            )
            upgrade(db, 1, VERSION)
            db.execSQL("CREATE INDEX documents_recent ON documents (library, deleted, created_at)")
            db.execSQL("CREATE INDEX documents_dirty ON documents (library) WHERE dirty = 1")
            db.execSQL("CREATE VIRTUAL TABLE documents_fts USING fts4(content=\"documents\", $INDEXED, tokenize=unicode61)")
            val add = "INSERT INTO documents_fts (docid, $INDEXED) VALUES (${"new.pk, " + INDEXED.split(", ").joinToString { "new.$it" }}); END"
            val drop = "DELETE FROM documents_fts WHERE docid = old.pk; END"
            db.execSQL("CREATE TRIGGER documents_ai AFTER INSERT ON documents BEGIN $add")
            db.execSQL("CREATE TRIGGER documents_bd BEFORE DELETE ON documents BEGIN $drop")
            db.execSQL("CREATE TRIGGER documents_bu BEFORE UPDATE OF $INDEXED ON documents BEGIN $drop")
            db.execSQL("CREATE TRIGGER documents_au AFTER UPDATE OF $INDEXED ON documents BEGIN $add")
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = upgrade(db, oldVersion, newVersion)
    }

    private val db: SQLiteDatabase get() = helper.writableDatabase

    fun close() = helper.close()

    override fun <T> transaction(block: () -> T): T {
        val db = db
        db.beginTransaction()
        try {
            return block().also { db.setTransactionSuccessful() }
        } finally {
            db.endTransaction()
        }
    }

    override fun active(): String =
        query("SELECT library FROM active") { it.getString(0) }.firstOrNull() ?: LibraryStore.LOCAL

    override fun activate(library: String, formerly: String?) = transaction {
        val local = LibraryStore.LOCAL
        if (library != local) db.execSQL("DELETE FROM moved WHERE library = ?", arrayOf(library))
        if (formerly != null && formerly != local && formerly != library) {
            val names = arrayOf(library, formerly)
            if (exists(formerly)) db.execSQL("INSERT OR REPLACE INTO moved (now, library) VALUES (?, ?)", names)
            db.execSQL("UPDATE moved SET now = ? WHERE now = ?", names)
            db.execSQL("UPDATE OR IGNORE libraries SET library = ? WHERE library = ?", names)
            db.execSQL("UPDATE OR IGNORE documents SET library = ? WHERE library = ?", names)
            // What is left was in both. An edit that was never uploaded stays, as a note of its own.
            db.execSQL(
                "UPDATE documents SET library = ?, id = lower(hex(randomblob(16))), rev = 0, synced_hash = NULL, sent_hash = NULL " +
                    "WHERE library = ? AND dirty = 1 AND deleted = 0",
                names,
            )
            db.delete("documents", "library = ?", arrayOf(formerly))
            db.delete("libraries", "library = ?", arrayOf(formerly))
        }
        if (library != local) {
            db.execSQL(
                "INSERT OR IGNORE INTO libraries (library, uploads) VALUES (?, COALESCE((SELECT uploads FROM libraries WHERE library = ?), 0))",
                arrayOf(library, local),
            )
            db.execSQL("UPDATE OR IGNORE documents SET library = ? WHERE library = ?", arrayOf(library, local))
            // The first account to sign in got them. What is still being written from before belongs there too.
            db.execSQL("INSERT OR IGNORE INTO moved (now, library) VALUES (?, ?)", arrayOf(library, local))
            db.delete("libraries", "library = ?", arrayOf(local))
        }
        db.execSQL("INSERT OR REPLACE INTO active (one, library) VALUES (1, ?)", arrayOf(library))
    }

    private fun exists(library: String) =
        query("SELECT 1 FROM libraries WHERE library = ? UNION SELECT 1 FROM documents WHERE library = ?", library, library) { true }.isNotEmpty()

    override fun resolve(library: String): String? {
        val name = query("SELECT now FROM moved WHERE library = ?", library) { it.getString(0) }.firstOrNull() ?: library
        return name.takeIf { it == LibraryStore.LOCAL || it == active() || exists(it) }
    }

    override fun syncPoint(library: String): SyncPoint =
        query("SELECT cursor, cloud_library FROM libraries WHERE library = ?", library) { SyncPoint(it.getLong(0), it.text(1)) }
            .firstOrNull() ?: SyncPoint()

    override fun saveSyncPoint(library: String, point: SyncPoint) =
        setLibrary(library, ContentValues().apply { put("cursor", point.cursor); put("cloud_library", point.cloudLibrary) })

    override fun startOver(library: String, cloudLibrary: String) = transaction {
        // `dirty` follows StoredDocument.dirty with rev 0.
        db.execSQL(
            // What a deleted note was last synced as stays: it only decides whether the deletion still stands. Other kinds
            // can't have changed here.
            "UPDATE documents SET rev = 0, sent_hash = NULL, rejected = 0, dirty = (kind = 'note' AND deleted = 0), " +
                "synced_hash = CASE WHEN kind = 'note' AND deleted = 0 THEN NULL ELSE synced_hash END WHERE library = ?",
            arrayOf(library),
        )
        saveSyncPoint(library, SyncPoint(0, cloudLibrary))
    }

    override fun uploads(library: String): Boolean =
        query("SELECT uploads FROM libraries WHERE library = ?", library) { it.getInt(0) != 0 }.firstOrNull() ?: false

    override fun setUploads(library: String, on: Boolean) =
        setLibrary(library, ContentValues().apply { put("uploads", if (on) 1 else 0) })

    override fun lastSyncedAt(library: String): Long? =
        query("SELECT synced_at FROM libraries WHERE library = ? AND synced_at IS NOT NULL", library) { it.getLong(0) }.firstOrNull()

    override fun setLastSyncedAt(library: String, at: Long) =
        setLibrary(library, ContentValues().apply { put("synced_at", at) })

    private fun setLibrary(library: String, values: ContentValues) = transaction {
        db.execSQL("INSERT OR IGNORE INTO libraries (library) VALUES (?)", arrayOf(library))
        db.update("libraries", values, "library = ?", arrayOf(library))
        Unit
    }

    override fun get(library: String, id: String): StoredDocument? = query(
        "SELECT id, kind, title, created_at, updated_at, body, summary, transcript, action_items, duration, tags, " +
            "rev, synced_hash, sent_hash, deleted, rejected FROM documents WHERE library = ? AND id = ?",
        library, id,
        // A long meeting doesn't fit the default 2 MB window.
        window = MAX_ROW,
    ) {
        StoredDocument(
            Document(
                id = it.getString(0), kind = it.getString(1), title = it.getString(2),
                createdAt = it.getLong(3), updatedAt = it.getLong(4), body = it.getString(5),
                summary = it.text(6), transcript = it.text(7), actionItems = strings(it.getString(8)),
                durationSeconds = it.getDouble(9), tags = strings(it.getString(10)),
            ),
            rev = it.getLong(11), syncedHash = it.text(12), sentHash = it.text(13),
            deleted = it.getInt(14) != 0, rejected = it.getInt(15) != 0,
        )
    }.firstOrNull()

    override fun put(library: String, stored: StoredDocument) = transaction {
        val d = stored.document
        val values = ContentValues().apply {
            put("library", library); put("id", d.id); put("kind", d.kind); put("title", d.title)
            put("created_at", d.createdAt); put("updated_at", d.updatedAt); put("body", d.body)
            put("summary", d.summary); put("transcript", d.transcript)
            put("action_items", JSONArray(d.actionItems).toString()); put("duration", d.durationSeconds)
            put("tags", JSONArray(d.tags).toString()); put("rev", stored.rev)
            put("synced_hash", stored.syncedHash); put("sent_hash", stored.sentHash)
            put("deleted", if (stored.deleted) 1 else 0); put("rejected", if (stored.rejected) 1 else 0)
            put("dirty", if (stored.dirty) 1 else 0)
        }
        if (db.update("documents", values, "library = ? AND id = ?", arrayOf(library, d.id)) == 0) {
            db.insertOrThrow("documents", null, values)
        }
        Unit
    }

    override fun remove(library: String, id: String) {
        db.delete("documents", "library = ? AND id = ?", arrayOf(library, id))
    }

    override fun toUpload(library: String): List<String> =
        query("SELECT id FROM documents WHERE library = ? AND dirty = 1 AND rejected = 0 ORDER BY updated_at, pk", library) { it.getString(0) }

    override fun pending(library: String): PendingUploads =
        query("SELECT COUNT(*), COALESCE(SUM(rejected), 0) FROM documents WHERE library = ? AND dirty = 1", library) {
            PendingUploads(it.getInt(0), it.getInt(1))
        }.first()

    override fun recent(library: String, kind: String?, limit: Int, offset: Int): List<DocumentSummary> = query(
        "SELECT $SUMMARY, substr(COALESCE(NULLIF(d.body, ''), d.summary, ''), 1, ${LibraryStore.PREVIEW}) FROM documents d " +
            "WHERE d.library = ? AND ${shown(kind)} ORDER BY d.created_at DESC, d.pk DESC LIMIT $limit OFFSET $offset",
        *listOfNotNull(library, kind).toTypedArray(), read = ::summary,
    )

    override fun search(library: String, query: String, kind: String?, limit: Int): List<DocumentSummary> {
        val words = LibraryStore.words(query)
        if (words.isEmpty()) return emptyList()
        // Quoted, so nothing typed is taken for FTS syntax. Each word matches as a prefix.
        val match = words.joinToString(" ") { "\"$it*\"" }
        // Few words around the match, so that it is within the one line a list has for it.
        return query(
            "SELECT $SUMMARY, snippet(documents_fts, '', '', '…', -1, 8) FROM documents_fts JOIN documents d ON d.pk = documents_fts.docid " +
                "WHERE documents_fts MATCH ? AND d.library = ? AND ${shown(kind)} ORDER BY d.created_at DESC, d.pk DESC LIMIT $limit",
            *listOfNotNull(match, library, kind).toTypedArray(), read = ::summary,
        )
    }

    override fun actionItems(library: String, limit: Int): List<ActionItem> = query(
        "SELECT id, title, created_at, action_items FROM documents WHERE library = ? AND deleted = 0 AND kind = 'meeting' " +
            "AND action_items <> '[]' ORDER BY created_at DESC, pk DESC LIMIT $limit",
        library,
    ) { row -> strings(row.getString(3)).map { ActionItem(it, row.getString(0), row.getString(1), row.getLong(2)) } }
        .flatten().take(limit)

    private fun shown(kind: String?) = "d.deleted = 0 AND " + if (kind == null) "d.kind IN ('note', 'meeting')" else "d.kind = ?"

    private fun summary(it: Cursor) =
        DocumentSummary(it.getString(0), it.getString(1), it.getString(2), it.getLong(3), it.getLong(4), it.getDouble(5), it.getString(7), it.getInt(6) != 0)

    private fun <T> query(sql: String, vararg args: String, window: Long? = null, read: (Cursor) -> T): List<T> =
        db.rawQuery(sql, args).use { cursor ->
            if (window != null) (cursor as? AbstractWindowedCursor)?.window = CursorWindow("document", window)
            buildList { while (cursor.moveToNext()) add(read(cursor)) }
        }

    private fun Cursor.text(column: Int): String? = if (isNull(column)) null else getString(column)

    private fun strings(json: String): List<String> = DocumentJson.strings(JSONArray(json))

    internal companion object {
        const val VERSION = 2

        /** Every version from [from] to [to] has its step. A missing one must stop here, not surface later as odd data. */
        fun upgrade(db: SQLiteDatabase, from: Int, to: Int) {
            for (version in from until to) when (version) {
                1 -> db.execSQL("CREATE TABLE moved (library TEXT PRIMARY KEY, now TEXT NOT NULL)")
                else -> throw IllegalStateException("No upgrade of the library from version $version")
            }
        }

        private const val INDEXED = "title, body, summary, transcript, action_items, tags"
        private const val SUMMARY = "d.id, d.kind, d.title, d.created_at, d.updated_at, d.duration, d.rejected"
        private const val MAX_ROW = 16L * 1024 * 1024
    }
}
