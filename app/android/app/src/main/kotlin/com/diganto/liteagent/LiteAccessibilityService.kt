package com.diganto.liteagent

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ClipData
import android.content.ClipboardManager
import android.graphics.Bitmap
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.io.File
import java.io.FileOutputStream

/**
 * Accessibility fallback for phone control when Shizuku is off.
 * Gestures, typing into the focused field, global actions and a
 * capped text dump of the active window. Secure/lock/banking
 * screens stay out of reach, as Android intends.
 */
class LiteAccessibilityService : AccessibilityService() {

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // Actions are driven on demand over the method channel;
        // no event stream is consumed.
    }

    override fun onInterrupt() {
        // Nothing long-running to interrupt.
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        if (instance === this) instance = null
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    // ------------------------------------------------------------ gestures

    fun tap(x: Float, y: Float, onDone: (Boolean, String?) -> Unit) {
        val path = Path().apply { moveTo(x, y) }
        dispatch(path, 0L, 80L, onDone)
    }

    fun swipe(
        x1: Float, y1: Float, x2: Float, y2: Float,
        durationMs: Long, onDone: (Boolean, String?) -> Unit
    ) {
        val path = Path().apply {
            moveTo(x1, y1)
            lineTo(x2, y2)
        }
        dispatch(path, 0L, durationMs.coerceIn(50L, 5_000L), onDone)
    }

    fun scroll(down: Boolean, onDone: (Boolean, String?) -> Unit) {
        val metrics = resources.displayMetrics
        val cx = metrics.widthPixels / 2f
        val high = metrics.heightPixels * 0.75f
        val low = metrics.heightPixels * 0.35f
        if (down) swipe(cx, high, cx, low, 300L, onDone)
        else swipe(cx, low, cx, high, 300L, onDone)
    }

    private fun dispatch(
        path: Path, startMs: Long, durationMs: Long,
        onDone: (Boolean, String?) -> Unit
    ) {
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, startMs, durationMs))
            .build()
        var delivered = false
        fun deliver(ok: Boolean, error: String?) {
            synchronized(this) {
                if (delivered) return
                delivered = true
            }
            onDone(ok, error)
        }
        val accepted = dispatchGesture(
            gesture,
            object : GestureResultCallback() {
                override fun onCompleted(gestureDescription: GestureDescription?) {
                    deliver(true, null)
                }

                override fun onCancelled(gestureDescription: GestureDescription?) {
                    deliver(false, "Gesture was cancelled by the system.")
                }
            },
            null
        )
        if (!accepted) {
            deliver(false, "System refused the gesture (screen off or locked?).")
        }
    }

    // --------------------------------------------------------------- typing

    /** Type into the focused editable node; returns null on success. */
    fun typeText(text: String): String? {
        val target = findEditableTarget()
            ?: return "No focused text field found. Tap a text field first."
        val args = Bundle().apply {
            putCharSequence(
                AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text
            )
        }
        if (target.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) {
            return null
        }
        // Fallback: clipboard + paste, for fields that reject SET_TEXT.
        return try {
            val clipboard =
                getSystemService(CLIPBOARD_SERVICE) as? ClipboardManager
                    ?: return "Clipboard unavailable and SET_TEXT was rejected."
            clipboard.setPrimaryClip(ClipData.newPlainText("Lite Agent", text))
            if (target.performAction(AccessibilityNodeInfo.ACTION_PASTE)) null
            else "The focused field rejected both SET_TEXT and paste."
        } catch (e: Exception) {
            "Typing failed: ${e.message}"
        }
    }

    private fun findEditableTarget(): AccessibilityNodeInfo? {
        findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.let { focused ->
            if (focused.isEditable) return focused
        }
        val root = rootInActiveWindow ?: return null
        return findEditable(root, 0)
    }

    private fun findEditable(node: AccessibilityNodeInfo, depth: Int): AccessibilityNodeInfo? {
        if (depth > 25) return null
        if (node.isEditable && node.isFocused) return node
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val found = findEditable(child, depth + 1)
            if (found != null) return found
        }
        return null
    }

    // --------------------------------------------------------- global actions

    /** Returns null on success, else an honest reason. */
    fun globalAction(name: String): String? {
        val action = when (name) {
            "back" -> GLOBAL_ACTION_BACK
            "home" -> GLOBAL_ACTION_HOME
            "recents" -> GLOBAL_ACTION_RECENTS
            "notifications" -> GLOBAL_ACTION_NOTIFICATIONS
            "quick_settings" -> GLOBAL_ACTION_QUICK_SETTINGS
            else -> return "Unknown global action: $name"
        }
        return if (performGlobalAction(action)) null
        else "System refused global action: $name"
    }

    // ------------------------------------------------------------- read screen

    fun readScreen(): Map<String, Any?> {
        val root = rootInActiveWindow
            ?: throw IllegalStateException(
                "No active window to read (screen off, locked, or a secure screen)."
            )
        val lines = mutableListOf<String>()
        var nodes = 0
        fun walk(node: AccessibilityNodeInfo, depth: Int) {
            if (depth > 25 || nodes >= MAX_NODES) return
            nodes++
            val text = node.text?.toString()?.trim().orEmpty()
            val desc = node.contentDescription?.toString()?.trim().orEmpty()
            if (text.isNotEmpty() || desc.isNotEmpty() || node.isClickable || node.isEditable) {
                val bounds = Rect()
                node.getBoundsInScreen(bounds)
                val flags = buildList {
                    if (node.isClickable) add("clickable")
                    if (node.isEditable) add("editable")
                    if (node.isFocused) add("focused")
                    if (node.isScrollable) add("scrollable")
                }.joinToString(",")
                val label = when {
                    text.isNotEmpty() && desc.isNotEmpty() && text != desc ->
                        "\"$text\" ($desc)"
                    text.isNotEmpty() -> "\"$text\""
                    else -> "($desc)"
                }
                lines.add(
                    "${"  ".repeat(depth)}- ${node.className?.toString()?.substringAfterLast('.') ?: "node"}" +
                        " $label [${bounds.left},${bounds.top},${bounds.right},${bounds.bottom}]" +
                        if (flags.isEmpty()) "" else " {$flags}"
                )
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                walk(child, depth + 1)
            }
        }
        walk(root, 0)
        var dump = lines.joinToString("\n")
        var truncated = nodes >= MAX_NODES
        if (dump.length > MAX_DUMP_CHARS) {
            dump = dump.substring(0, MAX_DUMP_CHARS)
            truncated = true
        }
        if (dump.isEmpty()) {
            dump = "(no readable text on screen; the app may draw its own UI)"
        }
        return mapOf(
            "ok" to true,
            "package" to (root.packageName?.toString() ?: ""),
            "text" to dump,
            "output" to dump,
            "nodes" to nodes,
            "truncated" to truncated
        )
    }

    // -------------------------------------------------------------- screenshot

    fun screenshot(onDone: (String?, String?) -> Unit) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            onDone(null, "Accessibility screenshot needs Android 11 or newer.")
            return
        }
        takeScreenshot(
            Display.DEFAULT_DISPLAY,
            mainExecutor,
            object : TakeScreenshotCallback {
                override fun onSuccess(result: ScreenshotResult) {
                    try {
                        val buffer = result.hardwareBuffer
                        val bitmap = Bitmap.wrapHardwareBuffer(
                            buffer, result.colorSpace
                        )?.copy(Bitmap.Config.ARGB_8888, false)
                        buffer.close()
                        if (bitmap == null) {
                            onDone(null, "Screenshot buffer could not be read.")
                            return
                        }
                        val file = File(cacheDir, "lite_screenshot.png")
                        FileOutputStream(file).use { out ->
                            bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
                        }
                        bitmap.recycle()
                        onDone(file.absolutePath, null)
                    } catch (e: Exception) {
                        onDone(null, "Screenshot failed: ${e.message}")
                    }
                }

                override fun onFailure(errorCode: Int) {
                    onDone(
                        null,
                        "Screenshot refused by the system (code $errorCode; " +
                            "secure screens cannot be captured)."
                    )
                }
            }
        )
    }

    companion object {
        @Volatile
        var instance: LiteAccessibilityService? = null
            private set

        private const val MAX_NODES = 400
        private const val MAX_DUMP_CHARS = 20_000
    }
}
