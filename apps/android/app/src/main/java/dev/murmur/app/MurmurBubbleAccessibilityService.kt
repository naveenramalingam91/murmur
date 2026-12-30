package dev.murmur.app

import android.accessibilityservice.AccessibilityService
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.TextView
import uniffi.murmur_ffi.FfiDictationContext
import uniffi.murmur_ffi.FfiDictationListener
import uniffi.murmur_ffi.FfiDictationOutput
import uniffi.murmur_ffi.FfiLiveSession

/**
 * Wispr Flow-style Floating Bubble allowing dictation alongside Gboard / Samsung Keyboard.
 *
 * Privacy safeguards:
 * - Automatically hides over password inputs and sensitive payment/banking apps.
 * - Never filters or logs keystrokes; only activates when the user explicitly taps the bubble.
 */
class MurmurBubbleAccessibilityService : AccessibilityService() {
    companion object {
        private val EXCLUDED_PACKAGES = setOf(
            "com.google.android.apps.nbu.paisa.user", // Google Pay
            "com.phonepe.app",
            "net.one97.paytm",
            "in.org.npci.upiapp", // BHIM
        )
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val recorder = AudioRecorderController()
    private var liveSession: FfiLiveSession? = null
    private var listening = false
    private var bubbleView: TextView? = null
    private var focusedNode: AccessibilityNodeInfo? = null

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val pkg = event?.packageName?.toString()
        if (pkg != null && pkg in EXCLUDED_PACKAGES) {
            hideBubble()
            return
        }
        val node = rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        if (node != null && node.isEditable && !node.isPassword) {
            focusedNode = node
            showBubble()
        } else if (!listening) {
            hideBubble()
        }
    }

    override fun onInterrupt() {
        stopAndCancel()
    }

    private fun showBubble() {
        if (bubbleView != null || !Settings.canDrawOverlays(this)) return
        val wm = getSystemService(WindowManager::class.java)
        val view = TextView(this).apply {
            text = "●"
            textSize = 18f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.parseColor("#191816"))
            }
            setOnClickListener { toggleDictation() }
        }
        val params = WindowManager.LayoutParams(
            136,
            136,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.END or Gravity.CENTER_VERTICAL
            x = 24
        }
        wm.addView(view, params)
        bubbleView = view
    }

    private fun hideBubble() {
        bubbleView?.let { v ->
            try {
                getSystemService(WindowManager::class.java).removeView(v)
            } catch (_: Exception) {
            }
            bubbleView = null
        }
    }

    private fun toggleDictation() {
        if (listening) finishDictation() else beginDictation()
    }

    private fun beginDictation() {
        val app = application as MurmurApp
        val node = focusedNode
        val ctx = FfiDictationContext(
            appId = node?.packageName?.toString(),
            windowTitle = null,
            surroundingText = node?.text?.toString()?.takeLast(240),
            selectedText = null,
            rawMode = false,
        )

        startForegroundService(Intent(this, MicForegroundService::class.java))

        val listener = object : FfiDictationListener {
            override fun onState(state: String, language: String?, packId: String?) {}
            override fun onAudioLevel(normalized: Float, dbfs: Float) {}
            override fun onPartial(committed: String, open: String, tail: String) {}
            override fun onLanguageSwitched(fromLang: String, toLang: String, confidence: Float) {}
            override fun onCompleted(output: FfiDictationOutput) {
                mainHandler.post { insertIntoFocusedField(output.cleanText) }
            }
            override fun onError(message: String) {}
        }

        try {
            val session = app.engine.startSession(ctx, AudioRecorderController.SAMPLE_RATE.toUInt(), 1u, listener)
            liveSession = session
            listening = true
            setBubbleColor("#C84630")
            recorder.start(session) { stopAndCancel() }
        } catch (_: Exception) {
            stopAndCancel()
        }
    }

    private fun finishDictation() {
        listening = false
        setBubbleColor("#191816")
        recorder.stop()
        stopService(Intent(this, MicForegroundService::class.java))
        val session = liveSession
        liveSession = null
        Thread {
            try {
                session?.finish()
            } catch (_: Exception) {
            }
        }.start()
    }

    private fun stopAndCancel() {
        listening = false
        setBubbleColor("#191816")
        recorder.stop()
        stopService(Intent(this, MicForegroundService::class.java))
        liveSession?.cancel()
        liveSession = null
    }

    private fun setBubbleColor(hex: String) {
        mainHandler.post {
            bubbleView?.background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.parseColor(hex))
            }
        }
    }

    private fun insertIntoFocusedField(text: String) {
        if (text.isBlank()) return
        val target = rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: focusedNode ?: return
        val cm = getSystemService(ClipboardManager::class.java)
        val previous = cm.primaryClip

        // Prefer clipboard-preserving ACTION_PASTE so cursor position & WebViews work reliably.
        cm.setPrimaryClip(ClipData.newPlainText("Murmur", text))
        val pasted = target.performAction(AccessibilityNodeInfo.ACTION_PASTE)
        if (!pasted) {
            val existing = target.text?.toString().orEmpty()
            val merged = if (existing.isBlank()) text else "$existing $text"
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, merged)
            }
            target.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        }
        if (previous != null) {
            mainHandler.postDelayed({ cm.setPrimaryClip(previous) }, 250)
        }
    }

    override fun onDestroy() {
        stopAndCancel()
        hideBubble()
        super.onDestroy()
    }
}
