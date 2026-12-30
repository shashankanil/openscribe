package org.opensource.openscribe.ui

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.sync.AccountManager
import org.opensource.openscribe.sync.AccountState
import org.opensource.openscribe.sync.CloudError
import org.opensource.openscribe.sync.PendingUploads

/** Who is signed in, whether this phone uploads, and the way to Settings. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AccountSheet(onOpenSettings: () -> Unit, onDismiss: () -> Unit) {
    val state by LibraryHub.account.account.collectAsStateWithLifecycle()
    ModalBottomSheet(
        onDismissRequest = onDismiss, containerColor = MaterialTheme.colorScheme.surface,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    ) {
        Column(Modifier.verticalScroll(rememberScrollState()).navigationBarsPadding().padding(horizontal = Gutter).padding(bottom = 18.dp)) {
            when (val account = state) {
                is AccountState.SignedIn -> SignedIn(account)
                is AccountState.SignedOut -> SignedOut(account)
                AccountState.Loading -> {}
            }
            Spacer(Modifier.height(10.dp))
            SecondaryButton("Settings", onOpenSettings)
        }
    }
}

@Composable
private fun SignedIn(state: AccountState.SignedIn) {
    val library = LibraryHub.library
    val uploads by library.uploads.collectAsStateWithLifecycle(null)
    val synced by library.lastSyncedAt.collectAsStateWithLifecycle(null)
    val pending by library.pending.collectAsStateWithLifecycle(PendingUploads())
    val sync by LibraryHub.sync.collectAsStateWithLifecycle()
    val online by LibraryHub.online.collectAsStateWithLifecycle()

    Text("Account", Modifier.semantics { heading() }, style = FlowText.screen)
    Text(state.account.email, Modifier.padding(top = 2.dp), style = FlowText.body)
    Text(
        when {
            sync.error == CloudError.SignInAgain -> "Sign in again to get notes from your other devices."
            sync.running -> "Syncing…"
            !online -> "Offline. " + lastSynced(synced)
            sync.error == CloudError.Storage -> "This phone couldn't save everything. Free up some space. " + lastSynced(synced)
            sync.error != null -> "Couldn't reach OpenScribe Cloud. " + lastSynced(synced)
            else -> lastSynced(synced)
        },
        style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    if (pending.refused > 0) Text(
        if (pending.refused == 1) "1 note can't be uploaded. It is still on this phone." else "${pending.refused} notes can't be uploaded. They are still on this phone.",
        style = FlowText.small, color = problemColor,
    )
    Spacer(Modifier.height(18.dp))
    if (sync.error == CloudError.SignInAgain) UploadsAndSignIn(uploads)
    else FlowCard {
        SwitchRow(UPLOAD_TITLE, UPLOAD_DETAIL, uploads == true, { on -> LibraryHub.saves.launch { library.setUploads(on) } })
    }
    Spacer(Modifier.height(18.dp))
    SecondaryButton("Sign out", { LibraryHub.saves.launch { LibraryHub.account.signOut() } })
    Text(
        "Your notes and meetings stay on this phone.", Modifier.fillMaxWidth().padding(top = 6.dp, bottom = 8.dp),
        style = FlowText.small, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = androidx.compose.ui.text.style.TextAlign.Center,
    )
}

@Composable
private fun SignedOut(state: AccountState.SignedOut) {
    val uploads by LibraryHub.library.uploads.collectAsStateWithLifecycle(null)
    Text("Account", Modifier.semantics { heading() }, style = FlowText.screen)
    val last = state.last
    Text(
        when {
            last == null -> "Use the same Google account as on your computer."
            state.expired -> "You need to sign in again to keep syncing. The notes and meetings from ${last.email} are still on this phone."
            else -> "Signed out. The notes and meetings from ${last.email} are still on this phone."
        },
        Modifier.padding(top = 2.dp, bottom = 18.dp), style = FlowText.body, color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    if (last == null) SignInControls(switchGap = 14) else UploadsAndSignIn(uploads)
}

/**
 * Someone who turned uploads off before finds the switch as they left it. The controls are there before that is read: a
 * sheet that grows while it opens can stop halfway, with the button below the edge of the screen.
 */
@Composable
private fun UploadsAndSignIn(uploads: Boolean?) = key(uploads == null) {
    SignInControls(switchGap = 14, initialUploads = uploads ?: AccountManager.UPLOADS_BY_DEFAULT)
}

@Composable
private fun lastSynced(at: Long?): String {
    val now by produceState(System.currentTimeMillis(), at) {
        while (true) {
            value = System.currentTimeMillis()
            delay(30_000)
        }
    }
    if (at == null) return "Not synced yet."
    if (now - at < DateUtils.MINUTE_IN_MILLIS) return "Last synced just now."
    return "Last synced " + DateUtils.getRelativeTimeSpanString(at, now, DateUtils.MINUTE_IN_MILLIS).toString().replaceFirstChar { it.lowercase() } + "."
}
