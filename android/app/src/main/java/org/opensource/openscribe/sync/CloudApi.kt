package org.opensource.openscribe.sync

import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.opensource.openscribe.link.LinkMessages.string
import java.io.IOException
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/** Why a request or a sync failed. The UI chooses the words. */
sealed interface CloudError {
    /** No connection, or it dropped. */
    data object Network : CloudError
    /** Nobody is signed in. */
    data object SignedOut : CloudError
    /** The token was revoked or expired. It has been dropped; the person has to sign in again. */
    data object Unauthorized : CloudError
    /**
     * The token works, but it didn't come from a one-time code sign-in, so it can't download the library. The person is
     * still signed in; [AccountManager.beginSignIn] replaces the token.
     */
    data object SignInAgain : CloudError
    data class Busy(val retryAfterMs: Long?) : CloudError
    data object TooLarge : CloudError
    data class Server(val status: Int) : CloudError
    /** An answer that doesn't follow docs/SYNC.md. */
    data object BadReply : CloudError
    /** Documents kept changing on the server while they were uploaded. */
    data object StillConflicting : CloudError
    /** The phone's own storage failed, for example because it is full. */
    data object Storage : CloudError

    /** Whether trying again later can help without the person doing something. */
    val retryable: Boolean get() = this != SignedOut && this != Unauthorized && this != SignInAgain
}

/** Carries only the kind of failure, never a token or a document. */
class CloudApiException(val error: CloudError) : IOException(error.toString())

/** A call's result with a typed error. */
sealed interface CloudResult<out T> {
    data class Ok<T>(val value: T) : CloudResult<T>
    data class Failed(val error: CloudError) : CloudResult<Nothing>
}

/** `GET /api/v1/me`. */
data class CloudAccount(val email: String, val name: String, val documentCount: Int, val lastSyncAt: Long?, val id: String? = null)

data class DocumentPage(val documents: List<ServerDocument>, val cursor: Long, val hasMore: Boolean, val library: String?)

enum class UploadStatus { ACCEPTED, CONFLICT, INVALID }

data class UploadResult(val status: UploadStatus, val rev: Long)

/**
 * OpenScribe Cloud's sign-in and sync endpoints (docs/SYNC.md). Tokens here are app tokens (`osk_…`), never the
 * `oslp_…` phone token a Mac hands over. Every call throws [CloudApiException].
 */
class CloudApi(http: OkHttpClient, server: String = DEFAULT_SERVER) {
    // Nothing here redirects, and following one could take a token or a code elsewhere.
    private val http = http.newBuilder().followRedirects(false).build()
    private val base = server.toHttpUrl()

    private fun url(path: String): HttpUrl.Builder = base.newBuilder().addPathSegments(path)

    fun loginUrl(state: String, challenge: String): String = url("app/login")
        .addQueryParameter("redirect_uri", AuthRedirect.URI)
        .addQueryParameter("state", state)
        .addQueryParameter("code_challenge", challenge)
        .addQueryParameter("code_challenge_method", "S256")
        .build().toString()

    /** Trades a one-time code for an app token. `Server(400)` means the code is no good any more. */
    suspend fun exchange(code: String, verifier: String): String {
        val body = JSONObject().put("code", code).put("verifier", verifier).toString().toRequestBody(JSON)
        val token = send(Request.Builder().url(url("app/token").build()).post(body)).string("token")
        return token?.takeIf(TOKEN::matches) ?: throw CloudApiException(CloudError.BadReply)
    }

    suspend fun me(token: String): CloudAccount {
        val json = send(authorized("api/v1/me", token))
        val email = json.string("email")?.trim()?.takeIf { it.isNotEmpty() } ?: throw CloudApiException(CloudError.BadReply)
        return CloudAccount(email, json.string("name").orEmpty(), json.optInt("documentCount"), DocumentJson.time(json.string("lastSyncAt")),
            json.string("id")?.trim()?.takeIf { it.isNotEmpty() })
    }

    suspend fun logout(token: String) {
        send(authorized("api/v1/logout", token).post(ByteArray(0).toRequestBody()))
    }

    suspend fun documents(token: String, since: Long, limit: Int = 100): DocumentPage {
        val url = url("api/v1/documents").addQueryParameter("since", "$since").addQueryParameter("limit", "$limit").build()
        val json = send(authorized(url, token))
        val list = json.optJSONArray("documents")
        val cursor = json.optLong("cursor", -1)
        if (list == null || cursor < since || !json.has("hasMore")) throw CloudApiException(CloudError.BadReply)
        // One unreadable entry fails the page: passing the cursor over it would lose the document for good.
        val documents = (0 until list.length()).map { i ->
            list.optJSONObject(i)?.let(DocumentJson::parse) ?: throw CloudApiException(CloudError.BadReply)
        }
        val hasMore = json.optBoolean("hasMore")
        if (hasMore && cursor == since) throw CloudApiException(CloudError.BadReply)
        return DocumentPage(documents, cursor, hasMore, json.string("library")?.takeIf { it.isNotEmpty() })
    }

    /** Uploads [documents] (see [DocumentJson.upload]) and returns one result for each, in order. */
    suspend fun upload(token: String, documents: List<JSONObject>): List<UploadResult> {
        val body = JSONObject().put("documents", JSONArray(documents)).toString().toRequestBody(JSON)
        val results = send(authorized("api/v1/documents/batch", token).post(body)).optJSONArray("results")
        if (results == null || results.length() != documents.size) throw CloudApiException(CloudError.BadReply)
        return documents.mapIndexed { i, sent ->
            val result = results.optJSONObject(i)
            val rev = result?.optLong("rev") ?: 0
            val status = when (result?.string("status")) {
                "accepted" -> UploadStatus.ACCEPTED
                // `stale` only answers uploads without baseRev, which we never send; downloading again settles it too.
                "conflict", "stale" -> UploadStatus.CONFLICT
                "invalid" -> UploadStatus.INVALID
                else -> null
            }
            val matches = result?.string("id").let { it == null && status == UploadStatus.INVALID || it == sent.getString("id") }
            if (status == null || !matches || (status == UploadStatus.ACCEPTED && rev <= 0)) throw CloudApiException(CloudError.BadReply)
            UploadResult(status, rev)
        }
    }

    private fun authorized(path: String, token: String) = authorized(url(path).build(), token)
    private fun authorized(url: HttpUrl, token: String) = Request.Builder().url(url).header("Authorization", "Bearer $token")

    private suspend fun send(request: Request.Builder): JSONObject = suspendCancellableCoroutine { continuation ->
        val call = http.newCall(request.header("Accept", "application/json").build())
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) =
                continuation.resumeWithException(CloudApiException(CloudError.Network))

            override fun onResponse(call: Call, response: Response) {
                val json = try {
                    response.use(::read)
                } catch (e: CloudApiException) {
                    return continuation.resumeWithException(e)
                } catch (e: IOException) {
                    return continuation.resumeWithException(CloudApiException(CloudError.Network))
                } catch (e: Exception) {
                    // Without the original: a parser's message can quote the reply.
                    return continuation.resumeWithException(CloudApiException(CloudError.BadReply))
                }
                continuation.resume(json)
            }
        })
    }

    private fun read(response: Response): JSONObject {
        if (!response.isSuccessful) throw CloudApiException(
            when (response.code) {
                401 -> CloudError.Unauthorized
                403 -> if (errorName(response) == "sign_in_again") CloudError.SignInAgain else CloudError.Server(403)
                413 -> CloudError.TooLarge
                429, 503 -> CloudError.Busy(response.header("Retry-After")?.toLongOrNull()?.takeIf { it >= 0 }?.coerceAtMost(3600)?.times(1000))
                else -> CloudError.Server(response.code)
            }
        )
        val buffer = Buffer()
        val source = response.body.source()
        while (source.read(buffer, 64 * 1024) != -1L) {
            if (buffer.size > MAX_REPLY) throw CloudApiException(CloudError.BadReply)
        }
        return JSONObject(buffer.readUtf8())
    }

    /** The `error` in a refusal, or null. Refusals can also be plain text. */
    private fun errorName(response: Response): String? = try {
        JSONObject(response.peekBody(4_096).string()).string("error")
    } catch (e: org.json.JSONException) {
        null
    }

    companion object {
        /** The same Worker as the Mac's CloudSync.defaultServer. */
        const val DEFAULT_SERVER = "https://openscribe-cloud.shashankmay6.workers.dev"
        /** Pages are capped at about 4 MB, and one document at about 2 MB. */
        private const val MAX_REPLY = 32L * 1024 * 1024
        private val JSON = "application/json".toMediaType()
        private val TOKEN = Regex("^osk_[\\x21-\\x7e]{1,500}$")
    }
}
