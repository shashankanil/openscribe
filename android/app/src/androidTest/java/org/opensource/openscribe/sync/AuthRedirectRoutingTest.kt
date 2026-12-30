package org.opensource.openscribe.sync

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.LinkHub

/** `openscribe://auth` goes from the system through MainActivity to the account. A denial needs no server. */
@RunWith(AndroidJUnit4::class)
class AuthRedirectRoutingTest {
    @Test fun theSystemDeliversTheRedirectToTheAccount() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val start = LibraryHub.account.beginSignIn(uploads = false) as SignInStart.OpenBrowser
        val state = Uri.parse(start.url).getQueryParameter("state")
        assertEquals(SignInState.InBrowser, LibraryHub.account.signIn.value)
        val pairings = LinkHub.pairings.value

        // As a browser sends it: no component, only the link.
        val redirect = Intent(Intent.ACTION_VIEW, Uri.parse("openscribe://auth?error=access_denied&state=$state"))
            .addCategory(Intent.CATEGORY_BROWSABLE).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        assertTrue(redirect.resolveActivity(context.packageManager).packageName == context.packageName)
        context.startActivity(redirect)

        val end = withTimeout(20_000) { LibraryHub.account.signIn.first { it is SignInState.Failed } }
        assertEquals(SignInState.Failed(SignInError.DENIED), end)
        assertEquals("not taken for a pairing link", pairings, LinkHub.pairings.value)
        LibraryHub.account.cancelSignIn()
    }
}
