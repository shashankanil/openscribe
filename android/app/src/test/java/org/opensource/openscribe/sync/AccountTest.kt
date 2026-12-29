package org.opensource.openscribe.sync

import kotlinx.coroutines.runBlocking
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.opensource.openscribe.MacSecrets
import org.opensource.openscribe.link.CloudConfig
import org.opensource.openscribe.link.PairingLink

class AccountTest {
    private val cloud = FakeCloud()
    private val strings = MemoryStrings()
    private val signedIn = mutableListOf<Pair<Account, Boolean?>>()

    /** A new one over the same storage is the app after process death. */
    private fun manager() = AccountManager(AccountStore(strings, TestBox), cloud.api()) { account, uploads -> signedIn += account to uploads }

    @After fun tearDown() = cloud.server.close()

    /** Plays the browser: checks the URL and returns the redirect. */
    private fun browser(start: SignInStart, code: String = "code-1"): String {
        val url = (start as SignInStart.OpenBrowser).url.toHttpUrl()
        cloud.codes[code] = url.queryParameter("code_challenge")!!
        return "openscribe://auth?code=$code&state=${url.queryParameter("state")}"
    }

    @Test fun pkceMatchesTheRfcVector() {
        assertEquals("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", Pkce.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"))
        assertTrue(Pkce.verifier().matches(Regex("[A-Za-z0-9._~-]{43,128}")))
        assertTrue(Pkce.state().matches(Regex("[A-Za-z0-9_-]{8,512}")))
        assertNotEquals(Pkce.verifier(), Pkce.verifier())
    }

    @Test fun theLoginUrlFollowsTheContract() = runBlocking {
        val url = (manager().beginSignIn(uploads = true) as SignInStart.OpenBrowser).url.toHttpUrl()
        assertEquals("/app/login", url.encodedPath)
        assertEquals("openscribe://auth", url.queryParameter("redirect_uri"))
        assertEquals("S256", url.queryParameter("code_challenge_method"))
        assertEquals(43, url.queryParameter("code_challenge")!!.length)
        assertEquals(CloudApi.DEFAULT_SERVER.toHttpUrl().scheme, "https")
    }

    @Test fun signInSurvivesProcessDeathWhileTheBrowserIsOpen() = runBlocking {
        val redirect = browser(manager().beginSignIn(uploads = true))
        val after = manager()
        after.load()
        assertEquals(SignInState.InBrowser, after.signIn.value)
        assertEquals(SignInResult.SignedIn(Account("ann@example.com", "Ann", "a1b2")), after.handleRedirect(redirect))
        assertEquals(AccountState.SignedIn(Account("ann@example.com", "Ann", "a1b2")), after.account.value)
        assertEquals(SignInState.Idle, after.signIn.value)
        assertEquals(listOf<Pair<Account, Boolean?>>(Account("ann@example.com", "Ann", "a1b2") to true), signedIn)

        val restarted = manager()
        assertEquals("osk_test", restarted.current()!!.token)
        assertTrue(restarted.account.value is AccountState.SignedIn)
        assertEquals("a restart leaves the upload choice alone", null, signedIn.last().second)
    }

    @Test fun aRedirectWithTheWrongStateChangesNothing() = runBlocking {
        val manager = manager()
        assertEquals(SignInResult.Failed(SignInError.WRONG_STATE), manager.handleRedirect("openscribe://auth?code=x&state=nobody"))
        val redirect = browser(manager.beginSignIn(uploads = true))
        val forged = "openscribe://auth?code=evil&state=AAAAAAAAAAAAAAAA"
        assertEquals(SignInResult.Failed(SignInError.WRONG_STATE), manager.handleRedirect(forged))
        assertEquals(SignInResult.Failed(SignInError.WRONG_STATE), manager.handleRedirect("openscribe://auth?error=access_denied&state=AAAAAAAAAAAAAAAA"))
        assertEquals(SignInState.InBrowser, manager.signIn.value)
        assertTrue("no code left the phone", cloud.requests.isEmpty())
        assertTrue("the real one still works", manager.handleRedirect(redirect) is SignInResult.SignedIn)
        assertEquals("and only once", SignInResult.Failed(SignInError.WRONG_STATE), manager.handleRedirect(redirect))
    }

    @Test fun aNewSignInReplacesTheOldOne() = runBlocking {
        val manager = manager()
        val old = browser(manager.beginSignIn(uploads = true), "old")
        val new = browser(manager.beginSignIn(uploads = true), "new")
        assertEquals(SignInResult.Failed(SignInError.WRONG_STATE), manager.handleRedirect(old))
        assertTrue(manager.handleRedirect(new) is SignInResult.SignedIn)
    }

    @Test fun redirectsAreParsedStrictly() {
        fun parse(text: String) = AuthRedirect.parse(text)
        assertEquals("a b", parse("openscribe://auth/?code=a%20b&state=s")!!.code)
        assertEquals("access_denied", parse("openscribe://auth?error=access_denied&state=s")!!.error)
        listOf(
            "openscribe://auth", "openscribe://auth?code=c", "openscribe://auth?state=s", "openscribe://auth?code=c&error=e&state=s",
            "openscribe://auth?token=osk_x&state=s", "openscribe://auth?token=osk_x&code=&state=s", "openscribe://auth?code=a&code=b&state=s", "openscribe://auth?code=a&state=s&state=t",
            "openscribe://authx?code=c&state=s", "openscribe://link?code=c&state=s", "https://auth?code=c&state=s",
        ).forEach { assertNull(it, parse(it)) }
        assertNull("not a pairing link either", PairingLink.parse("openscribe://auth?code=c&state=s"))
    }

    @Test fun denialAndASpentCodeStartOver() = runBlocking {
        val manager = manager()
        val state = browser(manager.beginSignIn(uploads = true)).substringAfter("state=")
        assertEquals(SignInResult.Failed(SignInError.DENIED), manager.handleRedirect("openscribe://auth?error=access_denied&state=$state"))
        assertEquals(SignInState.Failed(SignInError.DENIED), manager.signIn.value)
        assertNull(manager.retrySignIn())

        val redirect = browser(manager.beginSignIn(uploads = true))
        cloud.codes.clear()
        assertEquals(SignInResult.Failed(SignInError.EXPIRED), manager.handleRedirect(redirect))
        assertFalse((manager.signIn.value as SignInState.Failed).canRetry)
        assertNull(manager.retrySignIn())
        assertEquals(AccountState.SignedOut(), manager.account.value)
    }

    @Test fun aSignInInterruptedAfterTheCodeWasSpentCanFinish() = runBlocking {
        val redirect = browser(manager().beginSignIn(uploads = false))
        cloud.before = { if (it == "GET /api/v1/me") cloud.error(500) else null }
        assertEquals(SignInResult.Failed(SignInError.SERVER), manager().handleRedirect(redirect))
        cloud.before = { null }
        val after = manager()
        after.load()
        assertTrue((after.signIn.value as SignInState.Failed).canRetry)
        assertTrue(after.retrySignIn() is SignInResult.SignedIn)
        assertEquals("the code was used once", 1, cloud.requests.count { it == "POST /app/token" })
        assertEquals(false, signedIn.single().second)
    }

    @Test fun aBusyOrUnreachableServerKeepsTheVerifierForARetry() = runBlocking {
        val redirect = browser(manager().beginSignIn(uploads = false))
        cloud.before = { mockwebserver3.MockResponse(code = 429, body = "Too many requests") }
        val busy = manager()
        assertEquals(SignInResult.Failed(SignInError.BUSY), busy.handleRedirect(redirect))
        assertTrue((busy.signIn.value as SignInState.Failed).canRetry)
        cloud.before = { mockwebserver3.MockResponse.Builder().onResponseStart(mockwebserver3.SocketEffect.CloseSocket()).build() }
        assertEquals(SignInResult.Failed(SignInError.NETWORK), busy.retrySignIn())
        cloud.before = { null }
        assertTrue("even after process death", manager().retrySignIn() is SignInResult.SignedIn)
        assertEquals(false, signedIn.single().second)
    }

    @Test fun aCodeThatExpiresBeforeTheRetryNeedsAFreshSignIn() = runBlocking {
        val manager = manager()
        val redirect = browser(manager.beginSignIn(uploads = true))
        cloud.before = { cloud.error(429) }
        manager.handleRedirect(redirect)
        cloud.before = { null }
        cloud.codes.clear()
        assertEquals(SignInResult.Failed(SignInError.EXPIRED), manager.retrySignIn())
        assertNull(manager.retrySignIn())
    }

    @Test fun aCrashAtTheVeryEndKeepsTheUploadChoice() = runBlocking {
        signIn(manager())
        val store = AccountStore(strings, TestBox)
        store.savePending(PendingSignIn("s", "v", uploads = true, token = "osk_test"))
        val manager = manager()
        manager.load()
        assertEquals(true, signedIn.last().second)
        assertEquals(SignInState.Idle, manager.signIn.value)
        assertNull(store.pending())
    }

    private fun signIn(manager: AccountManager) = runBlocking { manager.handleRedirect(browser(manager.beginSignIn(uploads = true))) }

    @Test fun signOutRevokesOnlyThisDeviceAndWorksOffline() = runBlocking {
        val manager = manager()
        signIn(manager)
        assertTrue(manager.signOut())
        assertEquals("POST /api/v1/logout", cloud.requests.last())
        assertEquals(AccountState.SignedOut(Account("ann@example.com", "Ann", "a1b2")), manager.account.value)
        assertNull(manager().current())

        signIn(manager)
        cloud.before = { cloud.error(500) }
        assertFalse(manager.signOut())
        assertNull("signed out here all the same", manager().current())
    }

    @Test fun a401DropsTheTokenAndIsRememberedAsExpired() = runBlocking {
        val manager = manager()
        signIn(manager)
        val old = manager.current()!!
        cloud.token = "osk_new"
        assertEquals(CloudResult.Failed(CloudError.Unauthorized), manager.cloudAccount())
        val expired = AccountState.SignedOut(Account("ann@example.com", "Ann", "a1b2"), expired = true)
        assertEquals(expired, manager.account.value)
        manager().let { it.load(); assertEquals(expired, it.account.value) }

        // A late 401 for the old token must not end the new session.
        signIn(manager)
        manager.unauthorized(old)
        assertEquals("osk_new", manager.current()!!.token)
        assertFalse(manager.isCurrent(old))
    }

    @Test fun switchingAccountsRevokesTheOldToken() = runBlocking {
        val manager = manager()
        signIn(manager)
        var revoked: String? = null
        cloud.token = "osk_bob"
        cloud.email = "Bob@Example.com"
        cloud.before = { if (it == "POST /api/v1/logout") { revoked = it; null } else null }
        signIn(manager)
        assertEquals("POST /api/v1/logout", revoked)
        assertEquals("bob@example.com", (manager.account.value as AccountState.SignedIn).account.libraryByEmail)
    }

    @Test fun theServersIdOutlivesAChangeOfAddress() = runBlocking {
        cloud.accountId = "a1b2"
        val manager = manager()
        signIn(manager)
        assertEquals("id:a1b2", signedIn.last().first.library)
        assertEquals("ann@example.com", signedIn.last().first.libraryByEmail)
        assertEquals("a restart knows it", "id:a1b2", manager().current()!!.account.library)

        cloud.email = "ann@new.example"
        signIn(manager)
        assertEquals(Account("ann@new.example", "Ann", "a1b2"), signedIn.last().first)
        assertEquals("id:a1b2", signedIn.last().first.library)

        // A server that has forgotten about ids, and an unrelated account on it.
        cloud.accountId = null
        manager.signOut()
        signIn(manager)
        assertEquals("id:a1b2", signedIn.last().first.library)
        cloud.email = "bob@example.com"
        signIn(manager)
        assertEquals("bob@example.com", signedIn.last().first.library)
    }

    @Test fun anAccountStoredByAddressLearnsItsId() = runBlocking {
        cloud.accountId = null
        signIn(manager())
        val manager = manager()
        cloud.before = { cloud.error(500) }
        manager.learnId()
        cloud.before = { null }
        manager.learnId()
        assertEquals("nothing to learn yet", "ann@example.com", manager.current()!!.account.library)
        cloud.accountId = "a1b2"
        signedIn.clear()
        manager.learnId()
        assertEquals(Account("ann@example.com", "Ann", "a1b2") to null, signedIn.single())
        assertEquals("osk_test", manager.current()!!.token)
        val asked = cloud.requests.size
        manager.learnId()
        assertEquals("asked once", asked, cloud.requests.size)
        assertEquals("id:a1b2", manager().current()!!.account.library)
    }

    /** Signs in and syncs the way the app does. */
    private inner class Phone {
        val store = MemoryLibrary()
        val library = Library(store, { "Pixel" })
        val manager = AccountManager(AccountStore(strings, TestBox), cloud.api()) { account, uploads ->
            store.activate(account.library, formerly = account.libraryByEmail)
            if (uploads != null) store.setUploads(account.library, uploads)
        }
        suspend fun signInAndSync(): SyncResult { signIn(manager); return sync() }
        suspend fun sync() = SyncEngine(store, cloud.api(), manager, { "Pixel" }).sync()
        fun bodies() = store.recent(store.active(), null, 10, 0).map { it.preview }.sorted()
    }

    @Test fun unsyncedEditsSurviveAChangeOfAddress() = runBlocking {
        cloud.accountId = "a1b2"
        val phone = Phone()
        cloud.write(note("a", "one"))
        phone.signInAndSync()
        phone.library.editNote(phone.library.get("a")!!, body = "edited")
        cloud.email = "ann@new.example"
        assertEquals(SyncResult.Done(downloaded = 0, uploaded = 1), phone.signInAndSync())
        assertEquals(listOf("edited"), phone.bodies())
        assertEquals(listOf("edited"), cloud.live().map { it.getString("body") })
    }

    @Test fun aReusedAddressNeverOpensTheFirstPersonsLibrary() = runBlocking {
        cloud.accountId = "a1b2"; cloud.email = "info@corp.example"
        val phone = Phone()
        cloud.write(note("a", "first person's"))
        phone.signInAndSync()
        phone.library.createNote("", "first person's, not uploaded")

        cloud.accountId = "c3d4"; cloud.startOver("lib-2"); cloud.uploads.clear()
        assertEquals(SyncResult.Done(), phone.signInAndSync())
        assertEquals(emptyList<String>(), phone.bodies())
        assertTrue("nothing uploaded", cloud.uploads.isEmpty())
        assertEquals("still on the phone", 2, phone.store.recent("id:a1b2", null, 10, 0).size)
    }

    @Test fun aLibraryKeptByAddressMovesToTheId() = runBlocking {
        cloud.accountId = null
        val phone = Phone()
        cloud.write(note("a", "one"))
        phone.signInAndSync()
        phone.library.createNote("", "not uploaded yet")
        assertEquals("ann@example.com", phone.store.active())
        cloud.accountId = "a1b2"
        phone.manager.learnId()
        assertEquals("id:a1b2", phone.store.active())
        assertEquals(SyncResult.Done(uploaded = 1), phone.sync())
        assertEquals(listOf("not uploaded yet", "one"), phone.bodies())
        assertTrue(phone.store.recent("ann@example.com", null, 10, 0).isEmpty())
    }

    @Test fun secretsAreSealedAndNeverPrinted() = runBlocking {
        val macs = MacSecrets(strings, TestBox)
        macs.saveCloud(mapOf("MAC" to CloudConfig("https://cloud.example", "oslp_mac")))
        val manager = manager()
        val start = manager.beginSignIn(uploads = true)
        val pending = AccountStore(strings, TestBox).pending()!!
        val redirect = browser(start, "the-code")
        assertFalse(pending.verifier in "$pending ${strings.values}")
        assertFalse("the-code" in AuthRedirect.parse(redirect).toString())
        manager.handleRedirect(redirect)
        val session = manager.current()!!
        assertFalse("osk_" in "$session ${manager.account.value} ${manager.signIn.value} ${strings.values}")
        assertFalse("osk_" in CloudApiException(CloudError.Server(500)).toString())
        manager.signOut()
        assertEquals("the Mac's phone token is its own thing", "oslp_mac", macs.cloud()["MAC"]!!.token)
        macs.forget("MAC")
        assertEquals("only who was signed in is left", setOf("account_last"), strings.values.keys)
    }

    @Test fun storageThatCannotBeReadMeansSignedOut() = runBlocking {
        signIn(manager())
        strings.values.keys.toList().forEach { strings.values[it] = "garbage" }
        val manager = manager()
        assertNull(manager.current())
        assertEquals(AccountState.SignedOut(), manager.account.value)
    }
}
