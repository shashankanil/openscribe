package org.opensource.openscribe.sync

import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import mockwebserver3.SocketEffect
import org.json.JSONArray
import org.json.JSONObject
import org.opensource.openscribe.SecretBox
import org.opensource.openscribe.StringStore
import org.opensource.openscribe.link.Base64Url
import org.opensource.openscribe.link.BlobCipher

class MemoryStrings : StringStore {
    val values = HashMap<String, String>()
    override fun get(key: String) = values[key]
    override fun set(key: String, value: String?) { if (value == null) values.remove(key) else values[key] = value }
}

/** AES-GCM with a fixed key, standing in for the Keystore. */
object TestBox : SecretBox {
    private val key = ByteArray(32) { 7 }
    override fun seal(plain: String) = Base64Url.encode(BlobCipher.seal(key, plain.toByteArray()))
    override fun open(sealed: String) = String(BlobCipher.open(key, Base64Url.decode(sealed)!!))
}

/** The Worker as docs/SYNC.md describes it, for one account, behind MockWebServer. */
class FakeCloud {
    val server = MockWebServer()
    val documents = LinkedHashMap<String, JSONObject>()
    var library = "lib-1"
    var rev = 0L
    var token = "osk_test"
    var email = "ann@example.com"
    var name = "Ann"
    /** The account's stable id. Null plays a server from before it had one. */
    var accountId: String? = "a1b2"
    /** Documents per page. */
    var pageSize = 100
    val requests = mutableListOf<String>()
    val uploads = mutableListOf<JSONObject>()
    /** Runs before a request ("GET /api/v1/documents") is handled; a non-null reply replaces the real one. */
    var before: (String) -> MockResponse? = { null }
    /** Runs after an upload was applied; true loses the reply. */
    var loseReply: () -> Boolean = { false }
    /** Somebody else always gets there first. */
    var alwaysConflict = false
    val codes = HashMap<String, String>()

    init {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = synchronized(this@FakeCloud) { handle(request) }
        }
        server.start()
    }

    fun api(http: okhttp3.OkHttpClient = okhttp3.OkHttpClient()) = CloudApi(http, server.url("/").toString())

    private fun reply(json: JSONObject, code: Int = 200) = MockResponse(code = code, body = json.toString())
    fun error(code: Int, name: String = "error") = reply(JSONObject().put("error", name), code)

    /** Another device writes. */
    fun write(document: Document, deleted: Boolean = false): Long {
        val json = DocumentJson.upload(StoredDocument(document)).put("deleted", deleted)
        if (deleted) json.put("title", "").put("body", "")
        documents.remove(document.id)
        documents[document.id] = json.put("rev", ++rev)
        return rev
    }

    fun live() = documents.values.filter { !it.getBoolean("deleted") }

    /** "Delete cloud data", then a first upload from somewhere. */
    fun startOver(name: String) { documents.clear(); rev = 0; library = name }

    private fun handle(request: RecordedRequest): MockResponse {
        val path = "${request.method} ${request.url.encodedPath}"
        requests += path
        before(path)?.let { return it }
        if (path == "POST /app/token") {
            val body = JSONObject(request.body!!.utf8())
            val challenge = codes.remove(body.getString("code"))
            return if (challenge != null && challenge == Pkce.challenge(body.getString("verifier"))) reply(JSONObject().put("token", token))
            else error(400, "invalid_grant")
        }
        if (request.headers["Authorization"] != "Bearer $token") return error(401, "unauthorized")
        return when (path) {
            "GET /api/v1/me" -> reply(JSONObject().put("email", email).put("name", name).put("documentCount", live().size).put("lastSyncAt", JSONObject.NULL).putOpt("id", accountId))
            "POST /api/v1/logout" -> reply(JSONObject().put("revoked", true))
            "GET /api/v1/documents" -> {
                val since = request.url.queryParameter("since")!!.toLong()
                val newer = documents.values.filter { it.getLong("rev") > since }.sortedBy { it.getLong("rev") }
                val page = newer.take(pageSize)
                reply(
                    JSONObject().put("documents", JSONArray(page)).put("cursor", page.lastOrNull()?.getLong("rev") ?: since)
                        .put("hasMore", newer.size > page.size).put("library", library)
                )
            }
            "POST /api/v1/documents/batch" -> {
                val sent = JSONObject(request.body!!.utf8()).getJSONArray("documents")
                val results = JSONArray()
                for (i in 0 until sent.length()) {
                    val document = sent.getJSONObject(i)
                    uploads += JSONObject(document.toString())
                    val id = document.getString("id")
                    val current = documents[id]?.getLong("rev") ?: 0
                    val result = JSONObject().put("index", i).put("id", id)
                    if (document.getString("title") == "INVALID") result.put("status", "invalid")
                    else if (alwaysConflict || document.getLong("baseRev") != current) result.put("status", "conflict").put("rev", current)
                    else {
                        document.remove("baseRev")
                        documents[id] = document.put("rev", ++rev)
                        result.put("status", "accepted").put("rev", rev)
                    }
                    results.put(result)
                }
                if (loseReply()) MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build()
                else reply(JSONObject().put("results", results))
            }
            else -> error(404)
        }
    }
}

class FakeSessions(var session: Session?) : SyncSessions {
    val refused = mutableListOf<Session>()
    override suspend fun current() = session
    override fun isCurrent(session: Session) = this.session === session
    override suspend fun unauthorized(session: Session) { refused += session; if (this.session === session) this.session = null }
}
