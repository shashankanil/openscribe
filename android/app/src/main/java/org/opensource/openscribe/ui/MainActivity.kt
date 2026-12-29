package org.opensource.openscribe.ui

import android.content.ClipboardManager
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import org.opensource.openscribe.ClipSource
import org.opensource.openscribe.LibraryHub
import org.opensource.openscribe.LinkHub
import org.opensource.openscribe.LinkService
import org.opensource.openscribe.link.PairingLink

class MainActivity : ComponentActivity() {
    private val model: AppModel by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        LinkHub.init(this)
        enableEdgeToEdge()
        handleDeepLink(intent)
        setContent {
            OpenScribeTheme {
                App(model)
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleDeepLink(intent)
    }

    override fun onStart() {
        super.onStart()
        LinkHub.uiVisible.value = true
        LinkService.start(this)
        LibraryHub.onForeground()
    }

    override fun onStop() {
        model.saveNow()
        // Without a link to a Mac there is no service, and Android silences the microphone of an app that isn't on screen.
        if (!isChangingConfigurations) LibraryHub.noteTalk.end()
        LinkHub.uiVisible.value = false
        super.onStop()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        // Android only lets the focused foreground app read the clipboard, so auto-send happens here.
        if (!hasFocus || LinkHub.pairing.value == null || !LinkHub.prefs.autoSendOnOpen) return
        val clip = getSystemService(ClipboardManager::class.java).primaryClip?.takeIf { it.itemCount > 0 } ?: return
        // Text OpenScribe put there came from a Mac; sending it on would echo it, or leak it to another Mac.
        if (clip.description.label == org.opensource.openscribe.CLIP_LABEL) return
        // Images are sent only on request: they go through OpenScribe Cloud.
        if (!clip.description.hasMimeType("text/*")) return
        val text = clip.getItemAt(0)?.coerceToText(this)?.toString().orEmpty()
        if (text.isNotEmpty() && !LinkHub.isEcho(text)) LinkHub.sendClip(text, ClipSource.AUTO)
    }

    private fun handleDeepLink(intent: Intent?) {
        val data = intent?.data ?: return
        if (data.scheme != "openscribe") return
        if (data.host == "auth") {
            LibraryHub.onAuthRedirect(data.toString())
            // The code works once; don't leave it on the intent.
            setIntent(Intent(intent).setData(null))
            return
        }
        val link = PairingLink.parse(data.toString())
        if (link == null) {
            LinkHub.toast("That pairing link isn't valid. Make a new one on your Mac.")
        } else {
            LinkHub.pair(link)
            LinkHub.toast("Paired with ${link.macName}")
        }
        setIntent(Intent(intent).setData(null))
    }
}
