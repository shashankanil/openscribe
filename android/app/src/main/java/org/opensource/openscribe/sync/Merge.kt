package org.opensource.openscribe.sync

/** What to do with a downloaded document: the "server changed" half of the table in docs/SYNC.md. */
enum class Merge {
    /** This phone already has this revision, or has nothing the deletion applies to. */
    NOTHING,
    /** Store the server's copy. */
    TAKE_SERVER,
    /** Keep what's here and note the server's `rev`; a local change is then uploaded on top of it. */
    RECORD_REV,
    /** The server's copy keeps the id, and the local text becomes a new note named as a copy. */
    KEEP_BOTH,
    /** Remove the document here. */
    DELETE_LOCAL,
    /** The server deleted it, and the local text becomes a new note. */
    KEEP_AS_NEW,
}

/**
 * Decides one downloaded document. Pure. Two cases the table leaves open:
 *
 * - Deleted here, changed on the server: the server's copy comes back, since nobody chose to lose that edit.
 * - The server's content is exactly what this phone last synced or last sent (a lost reply): there is nothing new
 *   in it, so the local edit or deletion stands and is uploaded with the new `rev`.
 */
fun merge(local: StoredDocument?, server: ServerDocument): Merge {
    if (local != null && server.rev <= local.rev) return Merge.NOTHING
    if (server.deleted) return when {
        local == null -> Merge.NOTHING
        local.deleted || !local.changedLocally -> Merge.DELETE_LOCAL
        else -> Merge.KEEP_AS_NEW
    }
    val hash = server.document.contentHash
    return when {
        local == null || !local.changedLocally -> Merge.TAKE_SERVER
        hash == local.syncedHash || hash == local.sentHash -> Merge.RECORD_REV
        local.deleted -> Merge.TAKE_SERVER
        hash == local.document.contentHash -> Merge.RECORD_REV
        else -> Merge.KEEP_BOTH
    }
}

/** Server limits on a note (cloud/src/documents.ts), with room to spare. */
object NoteLimits {
    const val TITLE = 2_000
    /** The server counts three bytes per UTF-16 unit against about 1.9 MB. */
    const val BODY = 600_000
    const val TAGS = 200
    const val TAG = 200
}

/** `<title> (copy from <device>)`, as SYNC.md names it, shortened to fit [NoteLimits.TITLE]. */
fun copyTitle(title: String, device: String): String {
    val suffix = "(copy from ${device.take(100)})"
    var kept = title.take(NoteLimits.TITLE - suffix.length - 1)
    if (kept.lastOrNull()?.isHighSurrogate() == true) kept = kept.dropLast(1)
    return "$kept $suffix".trim()
}
