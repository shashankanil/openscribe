package org.opensource.openscribe

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.opensource.openscribe.NoteTalkState.Phase
import org.opensource.openscribe.NoteTalkState.Problem
import org.opensource.openscribe.NoteTalkState.Result
import org.opensource.openscribe.speech.SpeechException
import org.opensource.openscribe.speech.Transcriber
import org.opensource.openscribe.speech.TranscriberListener
import org.opensource.openscribe.sync.Document
import org.opensource.openscribe.sync.LibraryDocument
import org.opensource.openscribe.sync.WriteError
import org.opensource.openscribe.sync.WriteResult

@OptIn(ExperimentalCoroutinesApi::class)
class NoteTalkTest {
    @get:Rule val folder = TemporaryFolder()

    /** Answers with what [answer] says for the number of bytes it was fed. */
    private inner class FakeTranscriber(private val listener: TranscriberListener) : Transcriber {
        var bytes = 0
        override fun start() { transcribers += this }
        override fun feed(pcm: ByteArray, offset: Int, length: Int) { bytes += length; listener.onPartial("heard $bytes") }
        override fun finish() = answer(bytes).fold(listener::onFinal) { listener.onError(it as Exception) }
        override fun cancel() {}
        fun fail(e: Exception) = listener.onError(e)
    }

    private val transcribers = mutableListOf<FakeTranscriber>()
    private var answer: (Int) -> kotlin.Result<String> = { kotlin.Result.success("said $it") }
    private var hasSettings = true
    private var microphoneWorks = true
    private var saveError: WriteError? = null
    private val notes = mutableListOf<Pair<String, Long>>()
    private lateinit var speak: (Int) -> Unit
    private var time = 1_000L
    private var home: String? = "ann"
    private val homes = mutableListOf<String>()

    private fun TestScope.talk(): NoteTalk {
        val dispatcher = UnconfinedTestDispatcher(testScheduler)
        return NoteTalk(
            dir = folder.root, scope = CoroutineScope(dispatcher),
            transcriber = { if (hasSettings) ::FakeTranscriber else null },
            recorder = { onFrame, _ ->
                speak = { bytes -> onFrame(ByteArray(bytes), bytes); time += bytes / 32 }
                object : NoteRecorder {
                    override fun start() = microphoneWorks
                    override fun stop() {}
                }
            },
            save = { library, text, at ->
                saveError?.let { WriteResult.Failed(it) }
                    ?: WriteResult.Saved(LibraryDocument(library, Document("n", Document.NOTE, "", at, at, text))).also { notes += text to at; homes += library }
            },
            home = { home },
            now = { time }, io = dispatcher, paceMs = { 0 },
        )
    }

    private fun NoteTalk.say(bytes: Int = 32_000) { assertTrue(start()); speak(bytes); end() }
    private fun files() = folder.root.list()!!.filter { it.endsWith(".pcm") }

    @Test fun whatIsSaidBecomesANoteFromWhenItBegan() = runTest {
        val talk = talk()
        assertTrue(talk.start())
        speak(32_000)
        assertEquals("heard 32000", (talk.state.value.phase as Phase.Recording).heard)
        talk.lock()
        assertTrue((talk.state.value.phase as Phase.Recording).locked)
        talk.end()
        advanceUntilIdle()
        assertEquals(listOf("said 32000" to 1_000L), notes)
        assertEquals(1_000L, (talk.state.value.result as Result.Saved).at)
        assertEquals(Phase.Idle, talk.state.value.phase)
        assertEquals("only one pass", 1, transcribers.size)
        assertTrue(files().isEmpty())
    }

    @Test fun aLiveFailureIsMadeGoodFromTheRecording() = runTest {
        val talk = talk()
        talk.start()
        speak(32_000)
        transcribers.single().fail(SpeechException("dropped"))
        speak(32_000)
        talk.end()
        advanceUntilIdle()
        assertEquals("said 64000", notes.single().first)
        assertEquals(2, transcribers.size)
    }

    @Test fun aFailedRecordingIsKeptAndCanBeTriedAgain() = runTest {
        answer = { kotlin.Result.failure(SpeechException("no network")) }
        val talk = talk()
        talk.say()
        talk.say(64_000)
        advanceUntilIdle()
        assertEquals(Result.Failed(Problem.UNREACHABLE), talk.state.value.result)
        assertEquals(2, talk.state.value.waiting)
        assertTrue(notes.isEmpty())

        // Even by a new process.
        answer = { kotlin.Result.success("said $it") }
        val next = talk()
        assertEquals(2, next.state.value.waiting)
        next.retry()
        advanceUntilIdle()
        assertEquals(listOf("said 32000" to 1_000L, "said 64000" to 2_000L), notes)
        assertEquals(0, next.state.value.waiting)
        assertTrue(files().isEmpty())
    }

    @Test fun eachFailureHasItsReasonAndKeepsTheAudio() = runTest {
        fun expect(problem: Problem, waiting: Int = 1) {
            val talk = talk()
            talk.say()
            testScheduler.advanceUntilIdle()
            assertEquals(Result.Failed(problem), talk.state.value.result)
            assertEquals("$problem", waiting, talk.state.value.waiting)
            talk.discard()
            testScheduler.advanceUntilIdle()
            assertTrue(files().isEmpty())
        }
        answer = { kotlin.Result.failure(SpeechException("refused", 401)) }
        expect(Problem.KEY_REFUSED)
        assertEquals("a refused key isn't tried twice", 1, transcribers.size)
        answer = { kotlin.Result.failure(SpeechException("broken", 500)) }
        expect(Problem.SERVICE)
        answer = { kotlin.Result.success(" ") }
        expect(Problem.NOTHING_HEARD, waiting = 0)
        answer = { kotlin.Result.success("x") }
        saveError = WriteError.STORAGE
        expect(Problem.STORAGE)
        saveError = null
        hasSettings = false
        expect(Problem.NO_SPEECH_SETTINGS)
    }

    @Test fun silenceInALongRecordingIsNotThrownAway() = runTest {
        answer = { kotlin.Result.success("") }
        val talk = talk()
        talk.say(320_000)
        advanceUntilIdle()
        assertEquals(1, talk.state.value.waiting)
    }

    @Test fun cancelledAndTooShortRecordingsLeaveNothing() = runTest {
        val talk = talk()
        talk.start(); speak(32_000); talk.cancel()
        talk.say(3_200)
        advanceUntilIdle()
        assertEquals(NoteTalkState(), talk.state.value)
        assertTrue(files().isEmpty() && notes.isEmpty())
        microphoneWorks = false
        assertFalse(talk.start())
        assertEquals(Result.Failed(Problem.MICROPHONE), talk.state.value.result)
        assertFalse(talk.isRecording)
        assertTrue(files().isEmpty())
    }

    @Test fun aRecordingBelongsToTheAccountItWasMadeFor() = runTest {
        answer = { kotlin.Result.failure(SpeechException("offline")) }
        val talk = talk()
        talk.say()
        advanceUntilIdle()
        // Someone else signs in, and the app starts again, before it can be written up.
        home = "bob"
        answer = { kotlin.Result.success("Ann's words") }
        val later = talk()
        later.retry()
        advanceUntilIdle()
        assertEquals(listOf("ann"), homes)
        assertEquals("ann", (later.state.value.result as Result.Saved).note.library)
        assertEquals("nothing left behind", 0, folder.root.list()!!.size)

        later.say()
        advanceUntilIdle()
        assertEquals(listOf("ann", "bob"), homes)
        home = null
        assertFalse(later.start())
        home = "gone"
        saveError = WriteError.NO_LIBRARY
        later.say()
        advanceUntilIdle()
        assertEquals(Result.Failed(Problem.NO_LIBRARY), later.state.value.result)
        assertEquals("the recording is kept", 1, files().size)
    }
}
