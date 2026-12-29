package org.opensource.openscribe.ui

import android.app.Application
import android.content.ComponentName
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Looper
import android.provider.Settings
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.ui.node.RootForTest
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.text.AnnotatedString
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.SavedStateHandle
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.runBlocking
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.LinkHub
import org.opensource.openscribe.NoteRecorder
import org.opensource.openscribe.NoteTalk
import org.opensource.openscribe.link.LinkPhase
import org.opensource.openscribe.link.LinkState
import org.opensource.openscribe.link.PairingLink
import org.opensource.openscribe.speech.SpeechConfig
import org.opensource.openscribe.speech.SpeechException
import org.opensource.openscribe.speech.Transcriber
import org.opensource.openscribe.speech.TranscriberListener
import org.opensource.openscribe.sync.AccountManager
import org.opensource.openscribe.sync.AccountStore
import org.opensource.openscribe.sync.Document
import org.opensource.openscribe.sync.FakeCloud
import org.opensource.openscribe.sync.Library
import org.opensource.openscribe.sync.MemoryStrings
import org.opensource.openscribe.sync.SignInStart
import org.opensource.openscribe.sync.SqliteLibrary
import org.opensource.openscribe.sync.StoredDocument
import org.opensource.openscribe.sync.SyncEngine
import org.opensource.openscribe.sync.SyncResult
import org.opensource.openscribe.sync.SyncRunner
import org.opensource.openscribe.sync.TestBox
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ActivityController
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowChoreographer
import java.io.File
import java.time.Duration
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId

/**
 * Draws every phone screen on this computer, with made-up notes and a fake cloud, for looking at without a phone. These
 * aren't device captures: there is no status bar, keyboard or system font here. Skipped unless asked for:
 *
 *     OPENSCRIBE_SCREENS=/tmp/screens ./gradlew testDebugUnitTest --tests '*PhoneScreensTest*'
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PhoneScreensTest {
    private val out = System.getenv("OPENSCRIBE_SCREENS")?.let(::File)
    private val app: Application by lazy { ApplicationProvider.getApplicationContext() }

    @Before fun onlyWhenAsked() {
        assumeTrue(out != null)
        // Frames follow the clock. Otherwise the clock follows the frames, and an endless animation runs into every timeout.
        ShadowChoreographer.setPaused(true)
        ShadowChoreographer.setFrameDelay(Duration.ofMillis(16))
        LinkHub.init(app)
        shadowOf(app.packageManager).addActivityIfNotPresent(ComponentName(app, ComponentActivity::class.java))
        Settings.System.putString(app.contentResolver, Settings.System.TIME_12_24, "24")
    }

    // The approved screens

    @Test fun firstLaunch() = shot("01-first-launch", { signedIn = false; welcomed = false })
    @Test fun library() = shot("02-library")
    @Test fun meeting() = shot("03-meeting", then = { click("Atlas onboarding review") })
    @Test fun talk() = shot("04-talk", { mac() }, then = { dictate(); tab("Talk") })

    // What the mockup leaves open

    @Test fun signInUnderWay() = shot("10-first-launch-waiting", { signedIn = false; welcomed = false }, then = { beginSignIn() })
    @Test fun signInFailed() = shot("11-first-launch-error", { signedIn = false; welcomed = false }, then = { failSignIn() })
    @Test fun accountSheet() = shot("12-account", then = { sync(); click("Account") })
    @Test fun accountSheetExpired() = shot("13-account-expired", then = { expire(); click("Account") })
    @Test fun accountSheetWithoutAccount() = shot("14-account-signed-out", { signedIn = false; mac() }, then = { click("Account") })

    @Test fun emptyLibrary() = shot("20-library-empty", { sample = false })
    @Test fun emptyLibraryWithoutAccount() = shot("21-library-empty-signed-out", { sample = false; signedIn = false })
    @Test fun offline() = shot("22-library-offline", { online = false })
    @Test fun signInAgain() = shot("23-library-sign-in-again", then = { expire() })
    @Test fun refusedNotes() = shot("24-library-refused", { put("r", "Pasted server log", "GET /health 200 in 3 ms", LocalTime.of(12, 20), refused = true) })
    @Test fun conflictCopies() = shot("25-library-copies", {
        copies = 1
        put("c", "Ideas for the launch post (copy from Pixel 9)", "Lead with the demo clip", LocalTime.of(9, 12))
    })
    @Test fun databaseTrouble() = shot("26-library-storage-error", { broken = true })
    @Test fun search() = shot("27-library-search", then = { type("Search notes and meetings", "pilot") })
    @Test fun nothingFound() = shot("28-library-nothing-found", then = { type("Search notes and meetings", "zebra") })
    @Test fun toDo() = shot("29-library-to-do", then = { click("To do") })

    @Test fun transcript() = shot("30-meeting-transcript", then = { click("Atlas onboarding review"); click("Transcript") })
    @Test fun note() = shot("31-note", then = { click("Ideas for the launch post") })
    @Test fun newNote() = shot("32-note-new", then = { click("New note") })
    @Test fun noteThatBecameACopy() = shot("33-note-copy", then = {
        click("Ideas for the launch post")
        val open = model.open as OpenDocument.Note
        put("n1", "Ideas for the launch post", "Changed on the Mac", LocalTime.of(9, 12))
        open.body.edit { append(". Close with the waitlist") }
    })
    @Test fun noteTooLong() = shot("34-note-not-saved", then = {
        click("New note")
        (model.open as OpenDocument.Note).body.edit { append("One very long paste. ".repeat(30_000)) }
        settle()
        model.leaveDocument()
    })
    @Test fun noteDeleted() = shot("35-note-deleted", then = { click("Ideas for the launch post"); click("Delete note") })

    @Test fun recording() = shot("40-talk-recording", { mac() }, then = {
        tab("Talk"); at = System.currentTimeMillis() - 14_000
        LibraryHub.noteTalk.start(); LibraryHub.noteTalk.lock(); listener!!.onPartial("Lead with the pilot numbers, then")
    })
    @Test fun writingUp() = shot("41-talk-writing", { mac(); answer = null }, then = { tab("Talk"); dictate() })
    @Test fun transcriptionFailed() = shot("42-talk-failed", { mac(); answer = { throw SpeechException("offline") } }, then = { tab("Talk"); dictate() })
    @Test fun noSpeechSettings() = shot("43-talk-no-mac", then = { tab("Talk") })
    @Test fun speechNotShared() = shot("44-talk-not-shared", { mac(speech = false) }, then = { tab("Talk") })
    @Test fun askForMicrophone() = shot("45-talk-microphone", { mac() }, then = { tab("Talk"); click("Record a note. Hold to talk") })
    @Test fun deleteRecording() = shot("46-talk-delete-recording", { mac(); answer = { throw SpeechException("offline") } }, then = { tab("Talk"); dictate(); settle(); click("Delete") })
    @Test fun typeOnMac() = shot("47-talk-type-on-mac", { mac(); LinkHub.prefs.talkToMac = true }, then = { tab("Talk") })

    @Test fun clipboard() = shot("50-clipboard", { mac() }, then = { tab("Clipboard") })
    @Test fun clipboardWithoutMac() = shot("51-clipboard-no-mac", then = { tab("Clipboard") })

    @Test fun largeText() {
        shot("60-large-first-launch", { signedIn = false; welcomed = false }, font = 2f)
        shot("61-large-library", font = 2f)
        shot("62-large-meeting", font = 2f, then = { click("Atlas onboarding review") })
        shot("63-large-talk", { mac() }, font = 2f, then = { dictate(); tab("Talk") })
    }
    @Test fun largeTextMore() {
        shot("64-large-note", font = 2f, then = { click("Ideas for the launch post") })
        shot("65-large-account", font = 2f, then = { click("Account") })
    }
    @Test fun smallPhone() {
        shot("70-small-first-launch", { signedIn = false; welcomed = false }, small = true)
        shot("71-small-library", small = true)
        shot("72-small-meeting", small = true, then = { click("Atlas onboarding review") })
        shot("73-small-talk", { mac() }, small = true, then = { dictate(); tab("Talk") })
    }

    private fun shot(name: String, given: Stage.() -> Unit = {}, font: Float = 1f, small: Boolean = false, then: Stage.() -> Unit = {}) {
        for (dark in listOf(true, false)) {
            RuntimeEnvironment.setQualifiers((if (small) "w320dp-h568dp" else "w393dp-h851dp") + "-port-" + (if (dark) "night" else "notnight") + "-xhdpi")
            RuntimeEnvironment.setFontScale(font)
            Stage().use { stage ->
                stage.given()
                stage.open()
                stage.then()
                stage.settle()
                val bitmap = stage.draw()
                File(out!!.apply { mkdirs() }, "$name-${if (dark) "dark" else "light"}.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            }
        }
    }

    /** The app with everything behind the screens replaced: no Keystore, no microphone and no network but this computer's. */
    private inner class Stage : AutoCloseable {
        var signedIn = true
        var welcomed = true
        var sample = true
        var online = true
        var copies = 0
        /** The database can't be read. */
        var broken = false
        /** What the speech service hears, or null while it is still thinking. */
        var answer: (() -> String)? = { "Lead with the pilot numbers, then the demo clip." }
        var listener: TranscriberListener? = null
        /** The clock of the voice notes. */
        var at = time(LocalTime.of(9, 12))

        val cloud = FakeCloud().apply { email = "sam@example.com"; name = "Sam" }
        private val database = SqliteLibrary(app, null)
        private val store = object : org.opensource.openscribe.sync.LibraryStore by database {
            override fun recent(library: String, kind: String?, limit: Int, offset: Int) =
                if (broken) throw android.database.SQLException() else database.recent(library, kind, limit, offset)
        }
        private val library = Library(store, { "Pixel 9" })
        private val account = AccountManager(AccountStore(MemoryStrings(), TestBox), cloud.api()) { account, uploads ->
            store.activate(account.library, formerly = account.libraryByEmail)
            if (uploads != null) store.setUploads(account.library, uploads)
        }
        private val engine = SyncEngine(store, cloud.api(), account, { "Pixel 9" }, onChanged = library::changed)
        private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        private val main = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        private val voice = File(app.cacheDir, "voice-${System.nanoTime()}")
        val model by lazy { AppModel(SavedStateHandle()) }
        private lateinit var activity: ActivityController<ComponentActivity>

        init {
            LinkHub.prefs.talkToMac = null
            LinkHub.prefs.batteryPromptDismissed = true
            LinkHub.prefs.notificationRationaleDismissed = true
            link("_pairing", null); link("_pairings", emptyList<PairingLink>()); link("_speech", emptyMap<String, SpeechConfig>())
            link("_link", LinkState(LinkPhase.STOPPED, ""))
        }

        /** Pairs a made-up Mac that is connected and, with [speech], shares its speech service. */
        fun mac(speech: Boolean = true) {
            val mac = PairingLink("mac-1", "Studio Mac", "phone-1", ByteArray(32), listOf("127.0.0.1"), 9)
            link("_pairing", mac); link("_pairings", listOf(mac)); link("_link", LinkState(LinkPhase.CONNECTED, mac.macName))
            if (speech) link("_speech", mapOf(mac.macId to SpeechConfig(SpeechConfig.OPENAI, "https://speech.invalid/v1", "sample", "sample", null, emptyList())))
            LinkHub.prefs.talkToMac = false
        }

        private fun link(field: String, value: Any?) {
            @Suppress("UNCHECKED_CAST")
            (LinkHub::class.java.getDeclaredField(field).apply { isAccessible = true }.get(LinkHub) as MutableStateFlow<Any?>).value = value
        }

        private fun hub(field: String, value: Any) =
            LibraryHub::class.java.getDeclaredField(field).apply { isAccessible = true }.set(LibraryHub, value)

        fun put(id: String, title: String, body: String, time: LocalTime, daysAgo: Long = 0, refused: Boolean = false) =
            put(Document(id, Document.NOTE, title, time(time, daysAgo), time(time, daysAgo), body), refused)

        private fun put(document: Document, refused: Boolean = false) {
            // Synced already, unless it was refused.
            waiting += { store.put(store.active(), StoredDocument(document, if (refused) 0 else 1, document.contentHash.takeIf { !refused }, rejected = refused)) }
            if (::activity.isInitialized) flush()
        }
        private val waiting = mutableListOf<() -> Unit>()
        private fun flush() {
            waiting.forEach { it() }
            waiting.clear()
            library.changed()
        }

        fun open() {
            LinkHub.prefs.welcomed = welcomed
            runBlocking { account.load(); if (signedIn) signIn() }
            if (sample) samples().forEach(::put)
            flush()
            val online = MutableStateFlow(online)
            hub("app", app); hub("library", library); hub("account", account); hub("engine", engine); hub("online", online)
            hub("runner", SyncRunner(scope, online) { SyncResult.Done() })
            hub("home", runBlocking { library.active.stateIn(scope) })
            @Suppress("UNCHECKED_CAST")
            (LibraryHub::class.java.getDeclaredField("_copies").apply { isAccessible = true }.get(LibraryHub) as MutableStateFlow<Int>).value = copies
            hub("noteTalk", NoteTalk(
                voice, main, transcriber = { ::Heard },
                recorder = { onFrame, _ ->
                    object : NoteRecorder {
                        override fun start() = true.also { onFrame(ByteArray(3_200), 3_200) }
                        override fun stop() {}
                    }
                },
                save = { home, text, at -> library.saveAsNote(home, text, at = at) }, home = { LibraryHub.home.value }, now = { at }, paceMs = { 0 },
            ))
            activity = Robolectric.buildActivity(ComponentActivity::class.java).setup()
            activity.get().setContent { OpenScribeTheme { App(model) } }
            settle()
        }

        private inner class Heard(private val to: TranscriberListener) : Transcriber {
            init { listener = to }
            override fun start() {}
            override fun feed(pcm: ByteArray, offset: Int, length: Int) {}
            override fun finish() { answer?.let { try { to.onFinal(it()) } catch (e: Exception) { to.onError(e) } } }
            override fun cancel() {}
        }

        private suspend fun signIn(code: String = "sample") {
            val url = (account.beginSignIn(true) as SignInStart.OpenBrowser).url.toHttpUrl()
            cloud.codes[code] = url.queryParameter("code_challenge")!!
            account.handleRedirect("openscribe://auth?code=$code&state=${url.queryParameter("state")}")
        }
        fun beginSignIn() { runBlocking { account.beginSignIn(true) } }
        fun failSignIn() { cloud.before = { cloud.error(500) }; runBlocking { signIn() } }
        fun sync() { runBlocking { engine.sync() } }
        /** The server ends the session. */
        fun expire() { cloud.before = { cloud.error(401) }; sync(); settle() }

        fun dictate() { LibraryHub.noteTalk.start(); at += 4_000; LibraryHub.noteTalk.end(); settle() }

        // Acting on the screen

        fun settle() = repeat(14) {
            Thread.sleep(25) // For the reads on other threads.
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(100))
            // Compose lays out what changed when a frame is drawn, and nothing else asks for frames here.
            if (it % 3 == 0) windows().forEach { (view, _) -> view.draw(Canvas(Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888))) }
        }

        /** Every window, the activity's first, with how it is laid out. */
        private fun windows(): List<Pair<View, WindowManager.LayoutParams>> {
            val type = Class.forName("android.view.WindowManagerGlobal")
            val global = type.getMethod("getInstance").invoke(null)
            fun list(name: String) = type.getDeclaredField(name).apply { isAccessible = true }.get(global) as List<*>
            return list("mViews").map { it as View }.zip(list("mParams").map { it as WindowManager.LayoutParams }).filter { it.first.isAttachedToWindow }
        }
        private fun nodes(): List<SemanticsNode> = windows().asReversed().flatMap { (view, _) -> roots(view) }
            .flatMap { all(it.semanticsOwner.unmergedRootSemanticsNode) }
        private fun roots(view: View): List<RootForTest> =
            if (view is RootForTest) listOf(view) else (view as? ViewGroup)?.let { g -> (0 until g.childCount).flatMap { roots(g.getChildAt(it)) } }.orEmpty()
        private fun all(node: SemanticsNode): List<SemanticsNode> = listOf(node) + node.children.flatMap(::all)
        private fun SemanticsNode.says(label: String) = config.getOrNull(SemanticsProperties.Text)?.any { it.text == label } == true ||
            config.getOrNull(SemanticsProperties.ContentDescription)?.contains(label) == true

        fun click(label: String) {
            fun find() = nodes().filter { it.says(label) }
                .firstNotNullOfOrNull { node -> generateSequence(node) { it.parent }.firstOrNull { SemanticsActions.OnClick in it.config } }
            // A busy computer may need longer to load the list.
            val target = (0 until 5).firstNotNullOfOrNull { find() ?: null.also { settle() } }
                ?: error("Nothing to tap called $label among ${nodes().mapNotNull { it.config.getOrNull(SemanticsProperties.Text) }}")
            target.config[SemanticsActions.OnClick].action!!()
            settle()
        }
        fun tab(name: String) = click(name)
        fun type(label: String, text: String) {
            nodes().first { it.says(label) && SemanticsActions.SetText in it.config }.config[SemanticsActions.SetText].action!!(AnnotatedString(text))
            settle()
        }

        fun draw(): Bitmap {
            val screen = activity.get().window.decorView
            val bitmap = Bitmap.createBitmap(screen.width, screen.height, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bitmap)
            windows().forEach { (view, params) ->
                if (params.flags and WindowManager.LayoutParams.FLAG_DIM_BEHIND != 0) canvas.drawColor(android.graphics.Color.argb((params.dimAmount * 255).toInt(), 0, 0, 0))
                val left = if (view.width < screen.width) (screen.width - view.width) / 2f else 0f
                val top = if (view.height < screen.height) (screen.height - view.height) / 2f else 0f
                canvas.save()
                canvas.translate(left, top)
                view.draw(canvas)
                canvas.restore()
            }
            return bitmap
        }

        override fun close() {
            activity.pause().stop().destroy()
            settle()
            scope.coroutineContext[kotlinx.coroutines.Job]!!.cancel()
            main.coroutineContext[kotlinx.coroutines.Job]!!.cancel()
            cloud.server.close()
            voice.deleteRecursively()
        }
    }

    private companion object {
        fun time(time: LocalTime, daysAgo: Long = 0): Long =
            LocalDate.now().minusDays(daysAgo).atTime(time).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli()

        val SUMMARY = """
            ## Summary

            The team walked through onboarding and agreed the billing step loses people before they see any value.

            ## Decisions

            - Remove the billing step from onboarding
            - Start the pilot with 20 teams

            ## Action items

            - Send the invitations
              Mira, Friday
            - Share the revised flow
              Mira, with Jules
            - Finish the pilot checklist
              Jules
        """.trimIndent()

        val TRANSCRIPT = listOf(
            "You" to "Let us start with where people drop off in onboarding.",
            "Mira" to "Most of them leave on the billing step, before they have seen anything useful.",
            "Jules" to "Then we remove it, and ask for payment after the first week.",
            "Mira" to "I can send the invitations by Friday.",
            "You" to "Twenty teams is enough for the pilot. We can add more once the first week looks good.",
            "Jules" to "I will finish the checklist and share it in the channel.",
            "Mira" to "The revised flow needs one more look. Jules, can you go through it with me tomorrow?",
        ).mapIndexed { i, (who, text) -> "[%02d:%02d] %s\n%s".format(i, i * 17 % 60, who, text) }.joinToString("\n\n")

        fun meeting(id: String, title: String, at: Long, minutes: Int, summary: String, vararg items: String) =
            Document(id, Document.MEETING, title, at, at, "", summary, TRANSCRIPT, items.toList(), minutes * 60.0)
        fun note(id: String, title: String, at: Long, body: String) = Document(id, Document.NOTE, title, at, at, body)

        fun samples() = listOf(
            meeting("m3", "Design review", time(LocalTime.of(10, 15), 5), 25, "## Summary\n\nWalked through the open points."),
            note("n3", "Interview questions", time(LocalTime.of(15, 40), 5), "Keep it short and concrete"),
            note("n2", "Atlas success measures", time(LocalTime.of(14, 5), 1), "Activation target is 80%"),
            meeting("m2", "Weekly planning", time(LocalTime.of(16, 30), 1), 28, "## Summary\n\nMira owns the invitations, due Friday", "Book the room for the pilot kick-off"),
            note("n1", "Ideas for the launch post", time(LocalTime.of(9, 12)), "Lead with the pilot numbers, then the demo clip"),
            meeting("m1", "Atlas onboarding review", time(LocalTime.of(11, 0)), 42, SUMMARY, "Send the invitations", "Share the revised flow", "Finish the pilot checklist"),
        )
    }
}
