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
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONObject
import org.opensource.openscribe.SecretBox
import org.opensource.openscribe.StringStore
import org.opensource.openscribe.link.Base64Url
import org.opensource.openscribe.link.LinkMessages.string
import org.opensource.openscribe.link.LinkProtocol
import java.security.MessageDigest

/** Proof that the app that started a sign-in is the one finishing it (RFC 7636, S256). */
object Pkce {
    /** 43 characters of base64url. */
    fun verifier(): String = Base64Url.encode(LinkProtocol.randomBytes(32))
    fun state(): String = Base64Url.encode(LinkProtocol.randomBytes(24))
    fun challenge(verifier: String): String =
        Base64Url.encode(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(Charsets.US_ASCII)))
}

/** What came back from the browser. Exactly one of [code] and [error] is set. */
class AuthRedirect private constructor(val state: String, val code: String?, val error: String?) {
    /** The code is a secret until it's used. */
    override fun toString() = "AuthRedirect(error=$error)"

    companion object {
        const val URI = "openscribe://auth"

        /** Parses `openscribe://auth?…`. Null for anything else, including the old reply that carries a token. */
        fun parse(text: String): AuthRedirect? {
            if (!text.startsWith(URI, ignoreCase = true)) return null
            val rest = text.substring(URI.length).removePrefix("/")
            if (!rest.startsWith("?")) return null
            val url = "https://auth/$rest".toHttpUrlOrNull() ?: return null
            fun one(name: String) = url.queryParameterValues(name).singleOrNull()?.takeIf { it.isNotEmpty() }
            val state = one("state") ?: return null
            val code = one("code")
            val error = one("error")
            return if ((code == null) == (error == null)) null else AuthRedirect(state, code, error)
        }
    }
}

/** The person's own OpenScribe account, separate from any Mac's. [id] is the server's, and outlives a change of address. */
data class Account(val email: String, val name: String, val id: String? = null) {
    /** Which library in [LibraryStore] is theirs. A server that sends no id leaves only the address to go by. */
    val library: String get() = if (id == null) libraryByEmail else "id:$id"
    /** Where the library was kept before its account's id was known. */
    val libraryByEmail: String get() = email.trim().lowercase()
}

/** A signed-in account and its app token (`osk_…`). */
class Session(val account: Account, val token: String) {
    override fun toString() = "Session(signed in)"
}

/** Who the sync runs as. [AccountManager] in the app. */
interface SyncSessions {
    suspend fun current(): Session?
    fun isCurrent(session: Session): Boolean
    suspend fun unauthorized(session: Session)
}

sealed interface AccountState {
    /** Stored state hasn't been read yet, for a moment after launch. */
    data object Loading : AccountState
    /** [last] is whose library is still on the phone. [expired] is true if the server ended the session, not the person. */
    data class SignedOut(val last: Account? = null, val expired: Boolean = false) : AccountState
    data class SignedIn(val account: Account) : AccountState
}

enum class SignInError {
    /** The person or Google said no in the browser. */
    DENIED,
    /** The code was used or too old. Start again. */
    EXPIRED,
    /** Not the answer to a sign-in started here. Ignored: a real one can still finish. */
    WRONG_STATE,
    /** Not a sign-in link. Ignored too. */
    MALFORMED,
    /** The browser part worked. [AccountManager.retrySignIn] can finish without it. */
    NETWORK,
    /** Too many attempts for now. Like [NETWORK], the same sign-in can finish a little later. */
    BUSY,
    /** Like [NETWORK], but the server answered with an error. */
    SERVER,
    /** The Keystore or preferences failed. */
    STORAGE,
}

/** Where a sign-in is, for the sign-in screen. */
sealed interface SignInState {
    data object Idle : SignInState
    /** Waiting for the browser. Restored after process death. */
    data object InBrowser : SignInState
    data object Finishing : SignInState
    data class Failed(val error: SignInError) : SignInState {
        val canRetry: Boolean get() = error == SignInError.NETWORK || error == SignInError.BUSY || error == SignInError.SERVER
    }
}

sealed interface SignInStart {
    /** Open this in the system browser, not a WebView. */
    data class OpenBrowser(val url: String) : SignInStart
    data class Failed(val error: SignInError) : SignInStart
}

sealed interface SignInResult {
    data class SignedIn(val account: Account) : SignInResult
    data class Failed(val error: SignInError) : SignInResult
}

/** A sign-in in progress. Everything needed to finish it is stored, so Android may kill the app at any point. */
internal class PendingSignIn(
    val state: String,
    val verifier: String,
    /** The upload switch as it was on the sign-in screen. */
    val uploads: Boolean,
    val code: String? = null,
    /** Set once the code is spent, until we know whose account it is. */
    val token: String? = null,
) {
    fun with(code: String? = null, token: String? = null) = PendingSignIn(state, verifier, uploads, code, token)
    override fun toString() = "PendingSignIn"
}

/** The session and a sign-in in progress, encrypted with [box]. Kept apart from the cloud access a Mac handed over. */
class AccountStore(private val store: StringStore, private val box: SecretBox) {
    internal fun session(): Session? = load(SESSION) { json ->
        val account = account(json) ?: return@load null
        json.string("token")?.let { Session(account, it) }
    }

    /** Null signs out. */
    internal fun saveSession(session: Session?) =
        save(SESSION, session?.let { json(it.account).put("token", it.token) })

    internal fun last(): AccountState.SignedOut = load(LAST) { json ->
        AccountState.SignedOut(account(json), json.optBoolean("expired"))
    } ?: AccountState.SignedOut()

    internal fun saveLast(last: AccountState.SignedOut) =
        save(LAST, last.last?.let { json(it).put("expired", last.expired) })

    internal fun pending(): PendingSignIn? = load(PENDING) { json ->
        PendingSignIn(
            json.string("state") ?: return@load null, json.string("verifier") ?: return@load null,
            json.optBoolean("uploads"), json.string("code"), json.string("token"),
        )
    }

    internal fun savePending(pending: PendingSignIn?) = save(PENDING, pending?.let {
        JSONObject().put("state", it.state).put("verifier", it.verifier)
            .put("uploads", it.uploads).putOpt("code", it.code).putOpt("token", it.token)
    })

    private fun json(account: Account) =
        JSONObject().put("email", account.email).put("name", account.name).putOpt("id", account.id)
    private fun account(json: JSONObject) =
        json.string("email")?.let { Account(it, json.string("name").orEmpty(), json.string("id")) }

    private fun <T> load(key: String, parse: (JSONObject) -> T?): T? = try {
        store.get(key)?.let { parse(JSONObject(box.open(it))) }
    } catch (e: Exception) {
        // Never log the exception text: it could quote stored values.
        Log.w("OpenScribe", "Stored $key could not be read (${e.javaClass.simpleName})")
        null
    }

    private fun save(key: String, json: JSONObject?) = store.set(key, json?.let { box.seal(it.toString()) })

    private companion object {
        const val SESSION = "account_session"
        const val PENDING = "account_sign_in"
        const val LAST = "account_last"
    }
}

/**
 * Sign-in with the person's own OpenScribe account (docs/SYNC.md, "Sign-in with a one-time code").
 *
 * [onSignedIn] makes the account's library the active one. It runs again on every [load], in case the app died
 * between storing the session and switching. Signing out never touches a library.
 */
class AccountManager(
    private val store: AccountStore,
    private val api: CloudApi,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    private val onSignedIn: (Account, uploads: Boolean?) -> Unit,
) : SyncSessions {
    private val mutex = Mutex()
    private var loaded = false
    @Volatile private var session: Session? = null

    private val _account = MutableStateFlow<AccountState>(AccountState.Loading)
    val account: StateFlow<AccountState> = _account.asStateFlow()

    private val _signIn = MutableStateFlow<SignInState>(SignInState.Idle)
    val signIn: StateFlow<SignInState> = _signIn.asStateFlow()

    /** Reads stored state. Every other function does this first, so calling it is optional. */
    suspend fun load() = locked { }

    private suspend fun <T> locked(block: suspend () -> T): T = withContext(io) {
        mutex.withLock {
            if (!loaded) {
                session = store.session()
                var pending = store.pending()
                try {
                    session?.let {
                        // Stopped just before the end of a sign-in: carry its choice over too.
                        val unfinished = pending?.takeIf { p -> p.token == it.token }
                        onSignedIn(it.account, unfinished?.uploads)
                        if (unfinished != null) {
                            store.savePending(null)
                            pending = null
                        }
                    }
                } catch (e: Exception) {
                    Log.w("OpenScribe", "Library could not be opened (${e.javaClass.simpleName})")
                }
                _signIn.value = when {
                    pending == null -> SignInState.Idle
                    pending?.code != null || pending?.token != null -> SignInState.Failed(SignInError.NETWORK)
                    else -> SignInState.InBrowser
                }
                _account.value = session?.let { AccountState.SignedIn(it.account) } ?: store.last()
                loaded = true
            }
            block()
        }
    }

    /**
     * Starts a sign-in and returns the URL to open in the system browser. A new one replaces any unfinished one.
     * [uploads] is the switch as the sign-in screen showed it, which starts at [UPLOADS_BY_DEFAULT]. It is applied when the
     * sign-in finishes, and has no default here so that nothing is uploaded without the switch having been on screen.
     */
    suspend fun beginSignIn(uploads: Boolean): SignInStart = locked {
        val pending = PendingSignIn(Pkce.state(), Pkce.verifier(), uploads)
        try {
            store.savePending(pending)
            _signIn.value = SignInState.InBrowser
            SignInStart.OpenBrowser(api.loginUrl(pending.state, Pkce.challenge(pending.verifier)))
        } catch (e: Exception) {
            _signIn.value = SignInState.Failed(SignInError.STORAGE)
            SignInStart.Failed(SignInError.STORAGE)
        }
    }

    /** Forgets an unfinished sign-in, for example when the person goes back. */
    suspend fun cancelSignIn() = locked {
        store.savePending(null)
        _signIn.value = SignInState.Idle
    }

    /** Handles `openscribe://auth?…`. Any app can send one, so a redirect that isn't ours changes nothing. */
    suspend fun handleRedirect(uri: String): SignInResult = locked {
        val redirect = AuthRedirect.parse(uri) ?: return@locked SignInResult.Failed(SignInError.MALFORMED)
        val pending = store.pending()
        // A second copy of a redirect that is already being finished is not a new answer either.
        if (pending == null || pending.code != null || pending.token != null ||
            !MessageDigest.isEqual(pending.state.toByteArray(), redirect.state.toByteArray())
        ) return@locked SignInResult.Failed(SignInError.WRONG_STATE)
        if (redirect.code == null) return@locked giveUp(SignInError.DENIED)
        finish(pending.with(code = redirect.code))
    }

    /** Finishes a sign-in that failed with [SignInState.Failed.canRetry]. Null if there is none. */
    suspend fun retrySignIn(): SignInResult? = locked {
        store.pending()?.takeIf { it.code != null || it.token != null }?.let { finish(it) }
    }

    private suspend fun finish(start: PendingSignIn): SignInResult {
        _signIn.value = SignInState.Finishing
        var pending = start
        try {
            store.savePending(pending)
            val token = pending.token ?: api.exchange(pending.code!!, pending.verifier).also {
                pending = pending.with(token = it)
                store.savePending(pending)
            }
            val me = api.me(token)
            val previous = session
            val account = identified(me, previous?.account ?: store.last().last)
            val current = Session(account, token)
            // The session first: if the app dies before the library switches, load() finishes the job.
            store.saveSession(current)
            session = current
            try {
                onSignedIn(account, pending.uploads)
            } catch (e: Exception) {
                session = previous
                store.saveSession(previous)
                throw e
            }
            store.savePending(null)
            _account.value = AccountState.SignedIn(account)
            _signIn.value = SignInState.Idle
            if (previous != null && previous.token != token) revoke(previous)
            return SignInResult.SignedIn(account)
        } catch (e: CancellationException) {
            _signIn.value = SignInState.Failed(SignInError.NETWORK)
            throw e
        } catch (e: CloudApiException) {
            val error = e.error
            return when {
                error == CloudError.Unauthorized || error is CloudError.Server && error.status == 400 -> giveUp(SignInError.EXPIRED)
                else -> SignInResult.Failed(
                    when (error) {
                        CloudError.Network -> SignInError.NETWORK
                        is CloudError.Busy -> SignInError.BUSY
                        else -> SignInError.SERVER
                    }
                )
                    .also { _signIn.value = SignInState.Failed(it.error) }
            }
        } catch (e: Exception) {
            Log.w("OpenScribe", "Sign-in could not be stored (${e.javaClass.simpleName})")
            return giveUp(SignInError.STORAGE)
        }
    }

    /** [me], keeping the id already known for the same address if the server didn't send one this time. */
    private fun identified(me: CloudAccount, known: Account?): Account {
        val byEmail = Account(me.email, me.name)
        return byEmail.copy(id = me.id ?: known?.takeIf { it.libraryByEmail == byEmail.library }?.id)
    }

    /**
     * Asks for the id of an account that was stored by its address only, and moves its library over. Does nothing once the
     * id is known. Must not run during a sync, which works on the library it started with.
     */
    suspend fun learnId() {
        val before = current()?.takeIf { it.account.id == null } ?: return
        val me = try {
            api.me(before.token)
        } catch (e: CloudApiException) {
            return // The sync that follows runs into the same problem and reports it.
        }
        locked {
            if (me.id == null || !isCurrent(before)) return@locked
            val account = identified(me, before.account)
            val current = Session(account, before.token)
            try {
                // The session first, as in finish(): load() moves the library if the app dies in between.
                store.saveSession(current)
                session = current
                onSignedIn(account, null)
                _account.value = AccountState.SignedIn(account)
            } catch (e: Exception) {
                Log.w("OpenScribe", "Account id could not be stored (${e.javaClass.simpleName})")
                session = before
                store.saveSession(before)
            }
        }
    }

    private fun giveUp(error: SignInError): SignInResult {
        try { store.savePending(null) } catch (_: Exception) {}
        _signIn.value = SignInState.Failed(error)
        return SignInResult.Failed(error)
    }

    /**
     * Signs this phone out and keeps the library. Works offline; returns false if the server couldn't be told, in which
     * case the token stays valid there although no copy of it is left here.
     */
    suspend fun signOut(): Boolean {
        val ended = locked { session?.also { end(it, expired = false) } } ?: return true
        return revoke(ended)
    }

    private suspend fun revoke(old: Session): Boolean = try {
        api.logout(old.token)
        true
    } catch (e: CloudApiException) {
        // Unauthorized means it is already gone.
        e.error == CloudError.Unauthorized
    }

    private fun end(old: Session, expired: Boolean) {
        session = null
        val last = AccountState.SignedOut(old.account, expired)
        _account.value = last
        store.saveSession(null)
        try {
            store.saveLast(last)
        } catch (e: Exception) {
            Log.w("OpenScribe", "Last account could not be stored (${e.javaClass.simpleName})")
        }
    }

    /** The server answered 401 to [session]'s token. Drops it, unless a newer sign-in has replaced it already. */
    override suspend fun unauthorized(session: Session) = locked {
        this.session?.takeIf { it.token == session.token }?.let { end(it, expired = true) }
        Unit
    }

    /** What the server knows about the account: its address, and how much is stored there. */
    suspend fun cloudAccount(): CloudResult<CloudAccount> {
        val session = current() ?: return CloudResult.Failed(CloudError.SignedOut)
        return try {
            CloudResult.Ok(api.me(session.token))
        } catch (e: CloudApiException) {
            if (e.error == CloudError.Unauthorized) unauthorized(session)
            CloudResult.Failed(e.error)
        }
    }

    /** Never shown or logged. */
    override suspend fun current(): Session? {
        load()
        return session
    }

    /** False once [session] has been signed out or replaced, so a sync that is still running can stop. */
    override fun isCurrent(session: Session): Boolean = this.session?.token == session.token

    companion object {
        /** Where the sign-in screen's upload switch starts. The person can turn it off before continuing. */
        const val UPLOADS_BY_DEFAULT = true
    }
}
