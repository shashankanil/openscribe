package org.opensource.openscribe.sync

import org.json.JSONArray
import org.json.JSONObject
import org.opensource.openscribe.link.LinkMessages.string
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.time.Instant
import java.time.OffsetDateTime

/** A note or meeting in the shape docs/CONTEXT-API.md describes. Times are epoch milliseconds. */
data class Document(
    val id: String,
    /** [NOTE], [MEETING], or something newer that this version stores but can't show. */
    val kind: String,
    val title: String,
    val createdAt: Long,
    val updatedAt: Long,
    val body: String,
    val summary: String? = null,
    val transcript: String? = null,
    val actionItems: List<String> = emptyList(),
    val durationSeconds: Double = 0.0,
    val tags: List<String> = emptyList(),
) {
    /** Only notes can change here: a Mac meeting has more in it than a document (docs/SYNC.md). */
    val isReadOnly: Boolean get() = kind != NOTE

    /**
     * SHA-256 of the content. Times are left out: clients stamp `updatedAt` when they upload, and it doesn't
     * decide anything. Fields are length-prefixed, so the stored hash never depends on a JSON library.
     */
    val contentHash: String by lazy(LazyThreadSafetyMode.PUBLICATION) {
        val digest = MessageDigest.getInstance("SHA-256")
        fun add(text: String) {
            val bytes = text.toByteArray(Charsets.UTF_8)
            digest.update(ByteBuffer.allocate(4).putInt(bytes.size).array())
            digest.update(bytes)
        }
        fun add(list: List<String>) {
            add(list.size.toString())
            list.forEach(::add)
        }
        listOf(kind, title, body, summary.orEmpty(), transcript.orEmpty(), durationSeconds.toString()).forEach(::add)
        add(actionItems)
        add(tags)
        digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    /** What people wrote stays out of logs. */
    override fun toString() = "Document(id=$id, kind=$kind)"

    companion object {
        const val NOTE = "note"
        const val MEETING = "meeting"
    }
}

/**
 * A document as it was read, and the library it was read from. The library goes along with every edit, so what someone
 * types never lands in the account that happens to be signed in by the time it is saved.
 */
data class LibraryDocument(val library: String, val document: Document) {
    val id: String get() = document.id
}

/** This text without halves of surrogate pairs, which neither the database nor UTF-8 can hold. */
fun String.wellFormed(): String {
    var i = 0
    while (i < length) {
        val pair = this[i].isHighSurrogate() && i + 1 < length && this[i + 1].isLowSurrogate()
        if (!pair && this[i].isSurrogate()) break
        i += if (pair) 2 else 1
    }
    if (i >= length) return this
    val out = StringBuilder(length).append(this, 0, i)
    while (i < length) {
        if (this[i].isHighSurrogate() && i + 1 < length && this[i + 1].isLowSurrogate()) out.append(this[i++]).append(this[i++])
        else out.append(if (this[i].isSurrogate()) '\uFFFD' else this[i]).also { i++ }
    }
    return out.toString()
}

/** One document from a download page. */
data class ServerDocument(val document: Document, val deleted: Boolean, val rev: Long)

/** A document on this phone with its sync state. */
data class StoredDocument(
    val document: Document,
    /** The server's `rev` this phone last saw, or 0 if the server doesn't have the document. */
    val rev: Long = 0,
    /** [Document.contentHash] as last synced, or null if it never was. */
    val syncedHash: String? = null,
    /** The hash in an upload whose reply hasn't been recorded. It recognizes our own write if the reply is lost. */
    val sentHash: String? = null,
    /** Deleted here, and kept without content until the server knows. */
    val deleted: Boolean = false,
    /** The server called this content invalid. It isn't sent again until it changes. */
    val rejected: Boolean = false,
) {
    val changedLocally: Boolean get() = deleted || document.contentHash != syncedHash

    /** Waiting to be uploaded. After the cloud library starts over ([rev] 0), notes count as created here again. */
    val dirty: Boolean
        get() = !document.isReadOnly && if (deleted) rev > 0 else rev == 0L || document.contentHash != syncedHash
}

/** JSON for the sync API. */
object DocumentJson {
    /** Returns null if there's no id or rev; every other field has a fallback. */
    fun parse(json: JSONObject): ServerDocument? {
        val id = json.string("id")?.takeIf { it.isNotEmpty() } ?: return null
        val rev = json.optLong("rev", 0).takeIf { it > 0 } ?: return null
        val updated = time(json.string("updatedAt"))
        val created = time(json.string("createdAt"))
        val document = Document(
            id = id,
            kind = json.string("kind") ?: "unknown",
            title = json.string("title").orEmpty().wellFormed(),
            createdAt = created ?: updated ?: 0,
            updatedAt = updated ?: created ?: 0,
            body = json.string("body").orEmpty().wellFormed(),
            summary = json.string("summary")?.wellFormed(),
            transcript = json.string("transcript")?.wellFormed(),
            actionItems = strings(json.optJSONArray("actionItems")),
            durationSeconds = json.optDouble("durationSeconds", 0.0).takeIf { it.isFinite() } ?: 0.0,
            tags = strings(json.optJSONArray("tags")),
        )
        return ServerDocument(document, json.optBoolean("deleted", false), rev)
    }

    /** One upload entry. A deletion carries no content. */
    fun upload(stored: StoredDocument): JSONObject {
        val d = stored.document
        val json = JSONObject()
            .put("id", d.id).put("kind", d.kind)
            .put("createdAt", Instant.ofEpochMilli(d.createdAt).toString())
            .put("updatedAt", Instant.ofEpochMilli(d.updatedAt).toString())
            .put("deleted", stored.deleted).put("baseRev", stored.rev)
        if (stored.deleted) return json.put("title", "").put("body", "")
        return json.put("title", d.title).put("body", d.body)
            .put("summary", d.summary ?: JSONObject.NULL).put("transcript", d.transcript ?: JSONObject.NULL)
            .put("actionItems", JSONArray(d.actionItems)).put("durationSeconds", d.durationSeconds)
            .put("tags", JSONArray(d.tags))
    }

    fun strings(array: JSONArray?): List<String> =
        if (array == null) emptyList() else (0 until array.length()).mapNotNull { (array.opt(it) as? String)?.wellFormed() }

    fun time(text: String?): Long? = try {
        text?.let { OffsetDateTime.parse(it).toInstant().toEpochMilli() }
    } catch (e: Exception) {
        null
    }
}
