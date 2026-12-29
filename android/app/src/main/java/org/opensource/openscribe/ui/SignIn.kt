package org.opensource.openscribe.ui

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.launch
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.sync.AccountManager
import org.opensource.openscribe.sync.SignInError
import org.opensource.openscribe.sync.SignInStart
import org.opensource.openscribe.sync.SignInState

const val UPLOAD_TITLE = "Sync notes from this phone"
const val UPLOAD_DETAIL = "Notes you write here are stored in OpenScribe Cloud and show up on your other devices."

/** The first screen of a new install. */
@Composable
fun WelcomeScreen(onPairOnly: () -> Unit) {
    Surface(Modifier.fillMaxSize()) {
        BoxWithConstraints(Modifier.fillMaxSize().safeDrawingPadding()) {
            Column(
                Modifier.fillMaxSize().verticalScroll(rememberScrollState()).heightIn(min = maxHeight)
                    .padding(start = Gutter, end = Gutter, top = 24.dp, bottom = 26.dp).widthIn(max = 520.dp),
                verticalArrangement = Arrangement.Bottom,
            ) {
                WhisperlightLogo(68.dp)
                Text(
                    "Your notes and meetings, on this phone",
                    Modifier.padding(top = 22.dp, bottom = 10.dp).semantics { heading() },
                    fontSize = 27.sp, lineHeight = 33.sp, fontWeight = FontWeight.SemiBold,
                )
                Text("Use the same Google account as on your computer.", style = FlowText.body, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.height(26.dp))
                SignInControls(switchGap = 18)
                Spacer(Modifier.height(10.dp))
                SecondaryButton("Pair with a Mac only", onPairOnly)
            }
        }
    }
}

/** The upload switch and Continue with Google, with how the sign-in is going. On the first screen and in the account sheet. */
@Composable
fun SignInControls(switchGap: Int, initialUploads: Boolean = AccountManager.UPLOADS_BY_DEFAULT) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val state by LibraryHub.account.signIn.collectAsStateWithLifecycle()
    var uploads by rememberSaveable { mutableStateOf(initialUploads) }
    var noBrowser by remember { mutableStateOf(false) }

    fun begin() {
        noBrowser = false
        scope.launch {
            val start = LibraryHub.account.beginSignIn(uploads)
            if (start is SignInStart.OpenBrowser && !context.openInBrowser(start.url)) {
                LibraryHub.account.cancelSignIn()
                noBrowser = true
            }
        }
    }

    FlowCard { SwitchRow(UPLOAD_TITLE, UPLOAD_DETAIL, uploads, { uploads = it }) }
    Spacer(Modifier.height(switchGap.dp))
    val current = state
    val status = when {
        noBrowser -> "This phone has no browser to sign in with. Install one, then try again."
        current is SignInState.InBrowser -> "Finish signing in in your browser."
        current is SignInState.Finishing -> "Signing in…"
        current is SignInState.Failed -> signInProblem(current.error)
        else -> null
    }
    if (status != null) Text(
        status, Modifier.padding(bottom = 12.dp).semantics { liveRegion = LiveRegionMode.Polite }, style = FlowText.small,
        color = if (noBrowser || current is SignInState.Failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
    )
    if (current is SignInState.Failed && current.canRetry) PrimaryButton("Try again", { LibraryHub.saves.launch { LibraryHub.account.retrySignIn() } })
    else PrimaryButton("Continue with Google", ::begin, enabled = current !is SignInState.Finishing)
}

private fun signInProblem(error: SignInError): String = when (error) {
    SignInError.DENIED -> "Google sign-in was canceled."
    SignInError.EXPIRED -> "That sign-in took too long. Start again."
    SignInError.NETWORK -> "Couldn't reach OpenScribe Cloud. Check your connection."
    SignInError.BUSY -> "OpenScribe Cloud is busy. Wait a minute, then try again."
    SignInError.STORAGE -> "The sign-in couldn't be saved on this phone. Free up some space, then try again."
    SignInError.SERVER, SignInError.WRONG_STATE, SignInError.MALFORMED -> "Something went wrong in OpenScribe Cloud."
}

/** Opens [url] in the person's browser. False if there is none. */
fun Context.openInBrowser(url: String): Boolean = try {
    startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addCategory(Intent.CATEGORY_BROWSABLE))
    true
} catch (e: ActivityNotFoundException) {
    false
}
