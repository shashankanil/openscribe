package org.opensource.openscribe

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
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

/**
 * The person's own account and library, next to [LinkHub]'s link to a Mac. Neither needs the other: this works without a
 * Mac, and pairing works without an account. Everything here may be used from any thread.
 */
object LibraryHub {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private lateinit var app: Context
    private lateinit var engine: SyncEngine
    private lateinit var runner: SyncRunner

    /** Sign-in and sign-out. */
    lateinit var account: AccountManager
        private set

    /** Notes and meetings on this phone. */
    lateinit var library: Library
        private set

    val sync: StateFlow<SyncState> get() = engine.state

    @Synchronized fun init(context: Context) {
        if (::app.isInitialized) return
        val app = context.applicationContext
        val store = SqliteLibrary(app)
        val api = CloudApi(CloudBlobs.httpClient())
        library = Library(store, deviceName = { LinkHub.deviceName(app) }, onEdited = ::onEdited)
        account = AccountManager(PairingStore.account(app), api) { account, uploads ->
            store.transaction {
                store.activate(account.library)
                if (uploads != null) store.setUploads(account.library, uploads)
            }
            library.changed()
            // Here and not on AccountState, which stays the same when someone signs in again to replace their token.
            runner.now()
        }
        engine = SyncEngine(store, api, account, deviceName = { LinkHub.deviceName(app) }, onChanged = library::changed)
        runner = SyncRunner(scope, networkState(app)) { engine.sync() }
        this.app = app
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
    suspend fun syncNow(): SyncResult = engine.sync()

    private fun onEdited() = ifSignedIn {
        runner.edited()
        SyncWorker.afterEdit(app)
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
