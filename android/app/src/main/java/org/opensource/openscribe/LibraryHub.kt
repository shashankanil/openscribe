package org.opensource.openscribe

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.updateAndGet
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.opensource.openscribe.audio.TalkRecorder
import org.opensource.openscribe.link.CloudBlobs
import org.opensource.openscribe.sync.AccountManager
import org.opensource.openscribe.sync.AccountState
import org.opensource.openscribe.sync.CloudApi
import org.opensource.openscribe.sync.Library
import org.opensource.openscribe.sync.SqliteLibrary
import org.opensource.openscribe.sync.SyncEngine
import org.opensource.openscribe.sync.SyncResult
import org.opensource.openscribe.sync.SyncRunner
import org.opensource.openscribe.sync.SyncState
import org.opensource.openscribe.sync.SyncWorker
import java.io.File

/**
 * The person's own account and library, next to [LinkHub]'s link to a Mac. Neither needs the other: this works without a
 * Mac, and pairing works without an account. Everything here may be used from any thread.
 */
object LibraryHub {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private lateinit var app: Context
    private lateinit var engine: SyncEngine
    private lateinit var runner: SyncRunner
    /** Learning an account's id moves its library, which must not happen under a running sync. */
    private val syncing = Mutex()

    /** Sign-in and sign-out. */
    lateinit var account: AccountManager
        private set

    /** Notes and meetings on this phone. */
    lateinit var library: Library
        private set

    /** [Library.active] without waiting. Null until it has been read, a moment after launch. */
    lateinit var home: StateFlow<String?>
        private set

    /** Speech to a note on this phone. Main thread only. */
    lateinit var noteTalk: NoteTalk
        private set

    private val _noteLevel = MutableStateFlow(0f)
    /** How loud the person is while [noteTalk] records, 0..1. */
    val noteLevel: StateFlow<Float> = _noteLevel.asStateFlow()

    val sync: StateFlow<SyncState> get() = engine.state

    /** Whether the phone has a network at all. */
    lateinit var online: StateFlow<Boolean>
        private set

    private val _copies = MutableStateFlow(0)
    /** Notes a sync kept twice since the person last said they saw that. */
    val copies: StateFlow<Int> = _copies.asStateFlow()

    /** For saves that have to finish even if the screen that started them is gone. */
    val saves: CoroutineScope get() = scope

    @Synchronized fun init(context: Context) {
        if (::app.isInitialized) return
        val app = context.applicationContext
        val store = SqliteLibrary(app)
        val api = CloudApi(CloudBlobs.httpClient())
        library = Library(store, deviceName = { LinkHub.deviceName(app) }, onEdited = ::onEdited)
        account = AccountManager(PairingStore.account(app), api) { account, uploads ->
            store.transaction {
                store.activate(account.library, formerly = account.libraryByEmail)
                if (uploads != null) store.setUploads(account.library, uploads)
            }
            library.changed()
            // Here and not on AccountState, which stays the same when someone signs in again to replace their token.
            runner.now()
        }
        val prefs = AppPrefs(app)
        _copies.value = prefs.unseenCopies
        engine = SyncEngine(
            store, api, account, deviceName = { LinkHub.deviceName(app) }, onChanged = library::changed,
            onCopies = { count -> prefs.unseenCopies = _copies.updateAndGet { it + count } },
        )
        home = library.active.stateIn(scope, SharingStarted.Eagerly, null)
        online = networkState(app)
        runner = SyncRunner(scope, online) { syncNow() }
        this.app = app
        noteTalk = NoteTalk(
            dir = File(app.filesDir, "voice-notes"),
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Main),
            transcriber = LinkHub::noteTranscriber,
            recorder = { onFrame, onLost ->
                val recorder = TalkRecorder(
                    whisperBoost = LinkHub.prefs.whisperBoost, onFrame = onFrame, onLevel = { _noteLevel.value = it }, onError = { onLost() },
                )
                object : NoteRecorder {
                    override fun start() = recorder.start()
                    override fun stop() = recorder.stop()
                }
            },
            save = { home, text, at -> library.saveAsNote(home, text, at = at) },
            home = { home.value },
            paceMs = LinkHub::notePaceMs,
        )
        scope.launch {
            account.account.collect { state ->
                when (state) {
                    AccountState.Loading -> {}
                    is AccountState.SignedOut -> SyncWorker.cancel(app)
                    is AccountState.SignedIn -> SyncWorker.schedule(app)
                }
            }
        }
        scope.launch { account.load() }
    }

    /** The app came to the front. */
    fun onForeground() = ifSignedIn { runner.now() }

    /** Handles `openscribe://auth?…` from the browser. The outcome shows in [AccountManager.signIn]. */
    fun onAuthRedirect(uri: String) {
        scope.launch { account.handleRedirect(uri) }
    }

    /** Syncs now and says how it went. Waits for a sync that is already running. */
    suspend fun syncNow(): SyncResult = syncing.withLock {
        account.learnId()
        engine.sync()
    }

    /** The person has read about the notes in [copies]. */
    fun copiesSeen() {
        _copies.value = 0
        AppPrefs(app).unseenCopies = 0
    }

    private fun onEdited() = ifSignedIn {
        runner.edited()
        scope.launch { SyncWorker.afterEdit(app) }
    }

    private fun ifSignedIn(block: () -> Unit) {
        if (account.account.value is AccountState.SignedIn) block()
    }

    private fun networkState(app: Context): StateFlow<Boolean> {
        val connectivity = app.getSystemService(ConnectivityManager::class.java)
        val online = MutableStateFlow(connectivity.activeNetwork != null)
        try {
            connectivity.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) { online.value = true }
                override fun onLost(network: Network) { online.value = false }
            })
        } catch (e: Exception) {
            // Without the callback, trying and failing is better than waiting forever.
            Log.w("OpenScribe", "network callback", e)
            online.value = true
        }
        return online
    }
}
