package org.opensource.openscribe.ui

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import java.time.LocalTime
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** What the screens did wrong on an emulator, with the app drawn as in [PhoneScreensTest]. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w393dp-h851dp-port-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ScreensTest {
    private fun stage(test: Stage.() -> Unit) = Stage(ApplicationProvider.getApplicationContext<Application>()).use(test)

    @Test fun aNoticeShowsAboveAListLongerThanTheScreen() = stage {
        repeat(30) { put("long$it", "Note $it", "Text", LocalTime.of(12, it)) }
        open()
        expire()
        assertTrue(shows("Sign in again to keep your notes in sync."))
    }

    @Test fun rotationKeepsTheKeyboardInTheNote() = stage {
        open()
        click("New note")
        assertTrue("a new note is ready to type in", typingIn("Write something"))
        rotate()
        assertTrue(typingIn("Write something"))
        click("Title")
        rotate()
        assertTrue(typingIn("Title"))
    }

    @Test fun theAccountSheetIsWholeBeforeItsSettingsAreRead() = stage {
        settingsUnread = true
        open()
        expire()
        click("Account")
        assertTrue(shows("Continue with Google"))
    }
}
