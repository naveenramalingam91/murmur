package dev.murmur.app

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import uniffi.murmur_ffi.FfiLiveSession
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Captures 16 kHz mono 16-bit PCM via [AudioRecord] using `VOICE_RECOGNITION`
 * and streams 40 ms chunks directly into Rust [FfiLiveSession.pushI16].
 */
class AudioRecorderController {
    companion object {
        const val SAMPLE_RATE = 16_000
        private const val CHUNK_SAMPLES = 640 // 40 ms @ 16 kHz
    }

    private val running = AtomicBoolean(false)
    private var thread: Thread? = null

    @SuppressLint("MissingPermission")
    fun start(session: FfiLiveSession, onError: (String) -> Unit) {
        if (!running.compareAndSet(false, true)) return

        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        ).coerceAtLeast(CHUNK_SAMPLES * 4)

        val recorder = try {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_RECOGNITION,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                minBuf,
            )
        } catch (e: Exception) {
            running.set(false)
            onError("Microphone open failed: ${e.message}")
            return
        }

        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder.release()
            running.set(false)
            onError("AudioRecord failed to initialize (check microphone permission)")
            return
        }

        thread = Thread({
            val buf = ShortArray(CHUNK_SAMPLES)
            try {
                recorder.startRecording()
                while (running.get()) {
                    val n = recorder.read(buf, 0, buf.size)
                    if (n > 0) {
                        val slice = if (n == buf.size) buf.toList() else buf.copyOf(n).toList()
                        session.pushI16(slice)
                    }
                }
            } catch (e: Exception) {
                onError("Capture error: ${e.message}")
            } finally {
                try {
                    recorder.stop()
                } catch (_: Exception) {
                }
                recorder.release()
            }
        }, "murmur-android-mic").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
    }

    fun stop() {
        if (running.compareAndSet(true, false)) {
            thread?.join(500)
            thread = null
        }
    }
}
