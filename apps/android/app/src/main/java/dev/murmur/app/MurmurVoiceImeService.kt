package dev.murmur.app

import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.inputmethodservice.InputMethodService
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import uniffi.murmur_ffi.FfiDictationContext
import uniffi.murmur_ffi.FfiDictationListener
import uniffi.murmur_ffi.FfiDictationOutput
import uniffi.murmur_ffi.FfiLiveSession

/**
 * Native Android Voice Keyboard ([InputMethodService]) requiring zero Accessibility permission.
 *
 * Streams live partial text directly inline via `currentInputConnection.setComposingText()`
 * and commits cleaned, context-biased final text via `commitText()`.
 */
class MurmurVoiceImeService : InputMethodService() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val recorder = AudioRecorderController()
    private var liveSession: FfiLiveSession? = null
    private var isListening = false

    private lateinit var statusView: TextView
    private lateinit var langBadge: TextView
    private lateinit var micButton: Button

    override fun onCreateInputView(): View {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#F6F5F1"))
            setPadding(32, 24, 32, 28)
        }

        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        statusView = TextView(this).apply {
            text = "Tap to dictate offline (75 languages)"
            setTextColor(Color.parseColor("#625F58"))
            textSize = 13f
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        langBadge = TextView(this).apply {
            text = "AUTO"
            setTextColor(Color.parseColor("#191816"))
            textSize = 11f
            setPadding(18, 6, 18, 6)
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#EEECE6"))
                cornerRadius = 16f
            }
        }
        header.addView(statusView)
        header.addView(langBadge)
        root.addView(header)

        val controls = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            setPadding(0, 22, 0, 12)
        }

        val globeBtn = makeKeyButton("🌐") { switchToNextInputMethod(false) }
        micButton = Button(this).apply {
            text = "Speak"
            setTextColor(Color.WHITE)
            textSize = 16f
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#191816"))
                cornerRadius = 48f
            }
            setPadding(64, 24, 64, 24)
            setOnClickListener { toggleDictation() }
        }
        val backspaceBtn = makeKeyButton("⌫") {
            currentInputConnection?.deleteSurroundingText(1, 0)
        }
        val enterBtn = makeKeyButton("↵") {
            currentInputConnection?.commitText("\n", 1)
        }

        controls.addView(globeBtn)
        controls.addView(micButton)
        controls.addView(backspaceBtn)
        controls.addView(enterBtn)
        root.addView(controls)

        return root
    }

    private fun makeKeyButton(label: String, onClick: () -> Unit): Button =
        Button(this).apply {
            text = label
            setTextColor(Color.parseColor("#191816"))
            setBackgroundColor(Color.TRANSPARENT)
            setOnClickListener { onClick() }
        }

    private fun toggleDictation() {
        if (isListening) stopDictation() else startDictation()
    }

    private fun startDictation() {
        val app = application as MurmurApp
        val ic = currentInputConnection
        val beforeText = ic?.getTextBeforeCursor(200, 0)?.toString()
        val selected = ic?.getSelectedText(0)?.toString()
        val pkg = currentInputEditorInfo?.packageName

        val ctx = FfiDictationContext(
            appId = pkg,
            windowTitle = currentInputEditorInfo?.label?.toString(),
            surroundingText = beforeText,
            selectedText = selected,
            rawMode = false,
        )

        val listener = object : FfiDictationListener {
            override fun onState(state: String, language: String?, packId: String?) {
                mainHandler.post {
                    language?.let { langBadge.text = it.uppercase() }
                    statusView.text = if (state == "listening") "Listening…" else state
                }
            }

            override fun onAudioLevel(normalized: Float, dbfs: Float) {}

            override fun onPartial(committed: String, open: String, tail: String) {
                val live = listOf(committed, open, tail).filter { it.isNotBlank() }.joinToString(" ")
                mainHandler.post {
                    if (live.isNotBlank()) {
                        currentInputConnection?.setComposingText(live, 1)
                        statusView.text = live.takeLast(48)
                    }
                }
            }

            override fun onLanguageSwitched(fromLang: String, toLang: String, confidence: Float) {
                mainHandler.post {
                    langBadge.text = toLang.uppercase()
                }
            }

            override fun onCompleted(output: FfiDictationOutput) {
                mainHandler.post {
                    val text = output.cleanText
                    if (text.isNotEmpty()) {
                        currentInputConnection?.commitText("$text ", 1)
                    } else {
                        currentInputConnection?.finishComposingText()
                    }
                    langBadge.text = output.language.uppercase()
                    statusView.text = "Done (${output.asrMs} ms)"
                }
            }

            override fun onError(message: String) {
                mainHandler.post { statusView.text = message }
            }
        }

        try {
            val session = app.engine.startSession(ctx, AudioRecorderController.SAMPLE_RATE.toUInt(), 1u, listener)
            liveSession = session
            isListening = true
            updateMicUi(true)
            recorder.start(session) { err -> mainHandler.post { statusView.text = err } }
        } catch (e: Exception) {
            statusView.text = e.message ?: "Failed to start dictation"
        }
    }

    private fun stopDictation() {
        isListening = false
        updateMicUi(false)
        statusView.text = "Polishing…"
        recorder.stop()
        val session = liveSession
        liveSession = null
        Thread {
            try {
                session?.finish()
            } catch (e: Exception) {
                mainHandler.post { statusView.text = e.message ?: "Finish error" }
            }
        }.start()
    }

    private fun updateMicUi(recording: Boolean) {
        micButton.text = if (recording) "Stop" else "Speak"
        micButton.background = GradientDrawable().apply {
            setColor(Color.parseColor(if (recording) "#C84630" else "#191816"))
            cornerRadius = 48f
        }
    }

    override fun onDestroy() {
        recorder.stop()
        liveSession?.cancel()
        super.onDestroy()
    }
}
