package org.opensource.openscribe

import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.opensource.openscribe.speech.SpeechException
import org.opensource.openscribe.speech.Transcriber
import org.opensource.openscribe.speech.TranscriberListener
import org.opensource.openscribe.sync.LibraryDocument
import org.opensource.openscribe.sync.WriteError
import org.opensource.openscribe.sync.WriteResult
import java.io.File
import java.io.FileOutputStream
import java.io.IOException

typealias TranscriberFactory = (TranscriberListener) -> Transcriber

/** The microphone, as [NoteTalk] sees it. */
interface NoteRecorder {
    /** False if it couldn't start. */
    fun start(): Boolean
    /** Returns once the last audio has been delivered. */
    fun stop()
}

data class NoteTalkState(
    val phase: Phase = Phase.Idle,
    val result: Result? = null,
    /** Recordings on this phone that aren't notes yet. */
    val waiting: Int = 0,
) {
    sealed interface Phase {
        data object Idle : Phase
        /** [heard] is the text so far. */
        data class Recording(val locked: Boolean, val startedAt: Long, val heard: String = "") : Phase
        data object WritingUp : Phase
    }

    sealed interface Result {
        /** What the person said is this note, begun at [at]. */
        data class Saved(val note: LibraryDocument, val at: Long) : Result
        data class Failed(val problem: Problem) : Result
    }

    enum class Problem {
        MICROPHONE, STORAGE, NOTHING_HEARD, NO_SPEECH_SETTINGS, KEY_REFUSED, UNREACHABLE, SERVICE, TOO_LONG, NO_LIBRARY;
        /** Trying the same recording again might work. */
        val keepsRecording: Boolean get() = this != MICROPHONE && this != NOTHING_HEARD
    }
}

/**
 * Speech to a note, without a Mac. The audio goes to a file in [dir] as it is recorded and stays there until its text is
 * in the library, so a failed transcription, a full phone or a closed app loses nothing: [retry] works through whatever is
 * left. It is transcribed live, and once more from the file if that fails.
 *
 * Everything runs on [scope]'s dispatcher, the main thread in the app, except the microphone's own thread.
 */
class NoteTalk(
    private val dir: File,
    private val scope: CoroutineScope,
    /** Built from the speech settings the phone has, or null if it has none it can use. */
    private val transcriber: () -> TranscriberFactory?,
    /** Gets the audio callback and a callback for a microphone that stops by itself. */
    private val recorder: (onFrame: (ByteArray, Int) -> Unit, onLost: () -> Unit) -> NoteRecorder,
    private val save: suspend (library: String, text: String, at: Long) -> WriteResult,
    /** The library shown now, or null if the database can't be read. A recording belongs to it however late it becomes a note. */
    private val home: () -> String?,
    private val now: () -> Long = System::currentTimeMillis,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    /** Pause between the 100 ms pieces of a recording sent again. Live services can't take it all at once. */
    private val paceMs: () -> Long = { 20 },
) {
    private val _state = MutableStateFlow(NoteTalkState())
    val state: StateFlow<NoteTalkState> = _state.asStateFlow()

    private inner class Recording(val file: File, val startedAt: Long) {
        val out = FileOutputStream(file)
        lateinit var microphone: NoteRecorder
        /** Null when there's no live transcription, or no longer. */
        @Volatile var live: Transcriber? = null
        val text = CompletableDeferred<String>()
        @Volatile var full = false

        fun feed(bytes: ByteArray, length: Int) {
            if (!full) try {
                out.write(bytes, 0, length)
            } catch (e: IOException) {
                full = true
                scope.launch { if (recording === this@Recording) end() }
            }
            live?.feed(bytes, 0, length)
        }
    }

    private var recording: Recording? = null

    val isRecording: Boolean get() = recording != null

    init {
        scope.launch { count() }
    }

    /** The caller has the microphone permission. False if it didn't start. */
    fun start(): Boolean {
        when (_state.value.phase) {
            is NoteTalkState.Phase.Recording -> return true
            NoteTalkState.Phase.WritingUp -> return false
            NoteTalkState.Phase.Idle -> {}
        }
        val startedAt = now()
        val home = home() ?: return false.also { failed(NoteTalkState.Problem.STORAGE) }
        val current = try {
            dir.mkdirs()
            // Before the audio, so there is never a recording without its owner.
            homeOf(File(dir, "$startedAt$SUFFIX")).writeText(home)
            Recording(File(dir, "$startedAt$SUFFIX"), startedAt)
        } catch (e: IOException) {
            return false.also { failed(NoteTalkState.Problem.STORAGE) }
        }
        recording = current
        try {
            transcriber()?.invoke(object : TranscriberListener {
                override fun onPartial(text: String) = onMain(current) { heard(text) }
                override fun onFinal(text: String) { current.text.complete(text) }
                override fun onError(error: Exception) {
                    current.live = null
                    current.text.completeExceptionally(error)
                }
            })?.let {
                current.live = it
                it.start()
            }
        } catch (e: Exception) {
            current.live = null
        }
        current.microphone = recorder({ bytes, length -> current.feed(bytes, length) }, { onMain(current) { end() } })
        if (!current.microphone.start()) {
            drop(current)
            failed(NoteTalkState.Problem.MICROPHONE)
            return false
        }
        _state.update { it.copy(phase = NoteTalkState.Phase.Recording(locked = false, startedAt), result = null) }
        return true
    }

    private fun onMain(current: Recording, block: () -> Unit) {
        scope.launch { if (recording === current) block() }
    }

    private fun heard(text: String) = _state.update {
        val phase = it.phase
        if (phase is NoteTalkState.Phase.Recording) it.copy(phase = phase.copy(heard = text)) else it
    }

    /** Keeps recording without a finger on the button. */
    fun lock() = _state.update {
        val phase = it.phase
        if (phase is NoteTalkState.Phase.Recording) it.copy(phase = phase.copy(locked = true)) else it
    }

    fun cancel() {
        recording?.let(::drop)
        _state.update { if (it.phase is NoteTalkState.Phase.Recording) it.copy(phase = NoteTalkState.Phase.Idle) else it }
    }

    private fun drop(current: Recording) {
        recording = null
        try { current.microphone.stop() } catch (_: Exception) {}
        current.live?.cancel()
        try { current.out.close() } catch (_: IOException) {}
        delete(current.file)
    }

    /** Stops recording and turns it into a note. A press too short to say anything is dropped. */
    fun end() {
        val current = recording ?: return
        current.microphone.stop()
        if (now() - current.startedAt < MIN_MS) return cancel()
        recording = null
        _state.update { it.copy(phase = NoteTalkState.Phase.WritingUp) }
        scope.launch {
            val problem = try {
                withContext(io) { current.out.close() }
                // Without a live transcription, or if it never started, the file is all there is.
                val live = current.live != null || current.text.isCompleted
                current.live?.finish()
                writeUp(current.file, if (live) suspend { withTimeout(FINISH_MS) { current.text.await() } } else null)
            } catch (e: IOException) {
                NoteTalkState.Problem.STORAGE
            }
            finish(problem)
        }
    }

    /** Tries every waiting recording again, oldest first, and stops at the first that fails. */
    fun retry() {
        if (_state.value.phase != NoteTalkState.Phase.Idle) return
        _state.update { it.copy(phase = NoteTalkState.Phase.WritingUp, result = null) }
        scope.launch {
            var problem: NoteTalkState.Problem? = null
            for (file in withContext(io) { files() }) {
                problem = writeUp(file, live = null)
                if (problem != null) break
            }
            finish(problem)
        }
    }

    /** Deletes the waiting recordings. */
    fun discard() {
        if (_state.value.phase != NoteTalkState.Phase.Idle) return
        scope.launch {
            withContext(io) { files().forEach(::delete) }
            _state.update { it.copy(result = null) }
            count()
        }
    }

    fun dismiss() = _state.update { it.copy(result = null) }

    private fun failed(problem: NoteTalkState.Problem) = _state.update { it.copy(result = NoteTalkState.Result.Failed(problem)) }

    private suspend fun finish(problem: NoteTalkState.Problem?) {
        if (problem != null) failed(problem)
        count()
        _state.update { it.copy(phase = NoteTalkState.Phase.Idle) }
    }

    private suspend fun count() {
        val waiting = withContext(io) { files().size }
        _state.update { it.copy(waiting = waiting) }
    }

    private fun files(): List<File> =
        dir.listFiles().orEmpty().filter { it.name.endsWith(SUFFIX) && it != recording?.file }.sortedBy { startOf(it) }

    /** Which library [recording] belongs to, in a file next to it. */
    private fun homeOf(recording: File) = File(recording.path.removeSuffix(SUFFIX) + HOME_SUFFIX)

    private fun delete(recording: File) {
        // The owner last: a recording without one can't be saved.
        if (recording.delete() || !recording.exists()) homeOf(recording).delete()
    }

    private fun startOf(file: File): Long = file.name.removeSuffix(SUFFIX).toLongOrNull() ?: file.lastModified()

    private class NoSettings : Exception()

    /** Turns [file] into a note and deletes it, or says why not. [live] is the transcription made while recording. */
    private suspend fun writeUp(file: File, live: (suspend () -> String)?): NoteTalkState.Problem? {
        val text = try {
            try {
                live?.invoke() ?: again(file)
            } catch (e: SpeechException) {
                if (live == null || e.refused) throw e
                again(file)
            }
        } catch (e: NoSettings) {
            return NoteTalkState.Problem.NO_SPEECH_SETTINGS
        } catch (e: SpeechException) {
            Log.w("OpenScribe", "Voice note: ${e.message}")
            return when {
                e.refused -> NoteTalkState.Problem.KEY_REFUSED
                e.status == null -> NoteTalkState.Problem.UNREACHABLE
                else -> NoteTalkState.Problem.SERVICE
            }
        } catch (e: TimeoutCancellationException) {
            return NoteTalkState.Problem.UNREACHABLE
        } catch (e: CancellationException) {
            throw e
        } catch (e: IOException) {
            return NoteTalkState.Problem.STORAGE
        } catch (e: Exception) {
            Log.w("OpenScribe", "Voice note stopped on ${e.javaClass.simpleName}")
            return NoteTalkState.Problem.SERVICE
        }
        if (text.isBlank()) {
            // Nothing in a few seconds is a slip. Nothing in a long recording may be the service's mistake.
            if (withContext(io) { file.length() } > KEEP_SILENT_BYTES) return NoteTalkState.Problem.SERVICE
            withContext(io) { delete(file) }
            return NoteTalkState.Problem.NOTHING_HEARD
        }
        val at = startOf(file)
        val home = withContext(io) { try { homeOf(file).readText() } catch (e: IOException) { null } } ?: return NoteTalkState.Problem.NO_LIBRARY
        return when (val result = save(home, text, at)) {
            is WriteResult.Saved -> {
                withContext(io) { delete(file) }
                _state.update { it.copy(result = NoteTalkState.Result.Saved(result.saved, at)) }
                null
            }
            is WriteResult.Failed -> when (result.error) {
                WriteError.TOO_LONG -> NoteTalkState.Problem.TOO_LONG
                WriteError.NO_LIBRARY -> NoteTalkState.Problem.NO_LIBRARY
                else -> NoteTalkState.Problem.STORAGE
            }
        }
    }

    private val SpeechException.refused get() = status == 401 || status == 403

    /** Plays [file] to a new transcriber. */
    private suspend fun again(file: File): String = withContext(io) {
        val factory = transcriber() ?: throw NoSettings()
        val heard = CompletableDeferred<String>()
        val transcriber = factory(object : TranscriberListener {
            override fun onPartial(text: String) {}
            override fun onFinal(text: String) { heard.complete(text) }
            override fun onError(error: Exception) { heard.completeExceptionally(error) }
        })
        try {
            transcriber.start()
            val pace = paceMs()
            file.inputStream().use { input ->
                val piece = ByteArray(PIECE_BYTES)
                while (!heard.isCompleted) {
                    // Whole pieces, so a sample is never cut in two. (readNBytes needs Android 13.)
                    var read = 0
                    while (read < piece.size) {
                        val more = input.read(piece, read, piece.size - read)
                        if (more < 0) break
                        read += more
                    }
                    if (read == 0) break
                    transcriber.feed(piece, 0, read)
                    if (pace > 0) delay(pace)
                }
            }
            transcriber.finish()
            withTimeout(FINISH_MS) { heard.await() }
        } finally {
            transcriber.cancel()
        }
    }

    private companion object {
        const val SUFFIX = ".pcm"
        const val HOME_SUFFIX = ".library"
        const val MIN_MS = 300L
        /** 100 ms of 16 kHz PCM16. */
        const val PIECE_BYTES = 3_200
        /** 5 seconds. */
        const val KEEP_SILENT_BYTES = 160_000L
        /** Longer than any transcriber's own limits. */
        const val FINISH_MS = 180_000L
    }
}
