package org.opensource.openscribe.ui

import android.app.Application
import android.graphics.Bitmap
import androidx.test.core.app.ApplicationProvider
import java.io.File
import java.time.LocalTime
import kotlinx.coroutines.flow.first
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.LinkHub
import org.opensource.openscribe.speech.SpeechException
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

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

    @Before fun onlyWhenAsked() = assumeTrue(out != null)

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
            Stage(app).use { stage ->
                stage.given()
                stage.open()
                stage.then()
                stage.settle()
                val bitmap = stage.draw()
                File(out!!.apply { mkdirs() }, "$name-${if (dark) "dark" else "light"}.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            }
        }
    }
}
