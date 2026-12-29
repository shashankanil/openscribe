package org.opensource.openscribe.sync

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.opensource.openscribe.PairingStore

/** The parts that depend on the phone itself: its SQLite and its Keystore. Doesn't use the network. */
@RunWith(AndroidJUnit4::class)
class DeviceStorageTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()

    @After fun tearDown() {
        context.deleteDatabase(DATABASE)
    }

    @Test fun thePhonesSqliteSearchesAndReadsLongMeetings() {
        val store = SqliteLibrary(context, DATABASE)
        val long = Document("m", Document.MEETING, "Standup", 1, 1, "", transcript = "नमस्ते Zürich ".repeat(100_000), actionItems = listOf("Ship it"))
        store.put("me", StoredDocument(long, 3, long.contentHash))
        store.put("me", StoredDocument(Document("n", Document.NOTE, "Groceries", 2, 2, "oat-milk")))
        assertEquals(long, store.get("me", "m")!!.document)
        assertEquals(listOf("m"), store.search("me", "zür", null, 10).map { it.id })
        assertEquals(listOf("n"), store.search("me", "groc oat-milk", null, 10).map { it.id })
        assertEquals("Ship it", store.actionItems("me", 10).single().text)
        store.startOver("me", "lib-2")
        assertEquals(listOf("n"), store.toUpload("me"))
        store.remove("me", "n")
        assertTrue(store.search("me", "groc", null, 10).isEmpty())
        store.close()
    }

    @Test fun anUnfinishedSignInIsSealedByTheKeystoreAndReadBack() = runBlocking {
        fun manager() = AccountManager(PairingStore.account(context), CloudApi(OkHttpClient(), "https://cloud.invalid")) { _, _ -> }
        assertTrue(manager().beginSignIn(uploads = true) is SignInStart.OpenBrowser)
        val pending = PairingStore.account(context).pending()!!
        assertEquals(43, pending.verifier.length)
        assertEquals(true, pending.uploads)
        val stored = context.getSharedPreferences("pairing", Context.MODE_PRIVATE).all.values.joinToString()
        assertFalse(pending.verifier in stored || pending.state in stored)

        val restarted = manager()
        restarted.load()
        assertEquals(SignInState.InBrowser, restarted.signIn.value)
        restarted.cancelSignIn()
        assertNull(PairingStore.account(context).pending())
    }

    private companion object {
        const val DATABASE = "device-storage-test.db"
    }
}
