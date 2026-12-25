package com.diganto.liteagent

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.speech.RecognizerIntent
import android.view.Display
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * lite_agent/native channel (v1.2): phone control (Shizuku shell +
 * Accessibility), file pick/share/save, refresh rate, notification,
 * background foreground service, voice input, settings intents.
 * Contract: app/lib/lite/capabilities.dart NativeLite. Every route
 * fails honestly; no fake success when a capability is off.
 */
class NativeLiteHandler(private val activity: Activity) {

    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingPick: OnceResult? = null
    private var pendingPickMaxBytes: Long = DEFAULT_MAX_BYTES
    private var pendingVoice: OnceResult? = null
    private val notificationIds = AtomicInteger(4800)

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "lite_agent/native")
            .setMethodCallHandler { call, result -> handle(call, OnceResult(result)) }
    }

    /** True when the result belonged to this handler. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        return when (requestCode) {
            REQUEST_PICK_FILES -> {
                val pending = pendingPick ?: return true
                pendingPick = null
                if (resultCode != Activity.RESULT_OK || data == null) {
                    pending.success(emptyList<Map<String, Any?>>())
                } else {
                    val uris = mutableListOf<Uri>()
                    data.clipData?.let { clip ->
                        for (i in 0 until clip.itemCount) {
                            clip.getItemAt(i).uri?.let { uris.add(it) }
                        }
                    }
                    if (uris.isEmpty()) data.data?.let { uris.add(it) }
                    val maxBytes = pendingPickMaxBytes
                    runIo(pending, "pick_failed") {
                        uris.map { describePicked(it, maxBytes) }
                    }
                }
                true
            }
            REQUEST_VOICE -> {
                val pending = pendingVoice ?: return true
                pendingVoice = null
                val text = if (resultCode == Activity.RESULT_OK) {
                    data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                        ?.firstOrNull()
                } else {
                    null
                }
                pending.success(text)
                true
            }
            else -> false
        }
    }

    private fun handle(call: MethodCall, result: OnceResult) {
        when (call.method) {
            "phoneStatus" -> result.success(phoneStatus())
            "requestShizukuPermission" -> ShizukuBridge.requestPermission(
                REQUEST_SHIZUKU_PERMISSION
            ) { granted -> post { result.success(granted) } }
            "shizukuShell" -> {
                val command = call.argument<String>("command")
                if (command.isNullOrBlank()) {
                    result.error("bad_args", "Shell command missing", null)
                } else {
                    runIo(result, "shizuku_shell_failed") {
                        val r = ShizukuBridge.shell(command)
                        mapOf("exitCode" to r.exitCode, "output" to r.output)
                    }
                }
            }
            "accessibility" -> accessibility(call, result)
            "openSettings" -> result.success(
                openSettings(call.argument<String>("which") ?: "")
            )
            "pickFiles" -> pickFiles(call, result)
            "copyUriToCache" -> {
                val uri = call.argument<String>("uri") ?: ""
                val name = call.argument<String>("name") ?: "file.zip"
                val maxBytes = call.argument<Number>("maxBytes")?.toLong()
                    ?: (256L * 1024 * 1024)
                if (uri.isBlank()) {
                    result.error("bad_args", "URI missing", null)
                } else {
                    runIo(result, "copy_failed") {
                        copyUriToCache(Uri.parse(uri), name, maxBytes)
                    }
                }
            }
            "openFile" -> result.success(
                openFile(
                    call.argument<String>("target") ?: "",
                    call.argument<String>("mime") ?: "*/*"
                )
            )
            "shareFile" -> result.success(
                shareFile(
                    call.argument<String>("target") ?: "",
                    call.argument<String>("mime") ?: "*/*"
                )
            )
            "saveToDownloads" -> saveToDownloads(call, result)
            "setRefreshRate" -> result.success(
                setRefreshRate(call.argument<Number>("hz")?.toDouble() ?: 0.0)
            )
            "refreshRates" -> result.success(refreshRates())
            "notify" -> result.success(
                notify(
                    call.argument<String>("title") ?: "Lite Agent",
                    call.argument<String>("body") ?: ""
                )
            )
            "setBackgroundRunning" -> result.success(
                setBackgroundRunning(call.argument<Boolean>("on") ?: false)
            )
            "voiceInput" -> voiceInput(result)
            else -> result.notImplemented()
        }
    }

    // ------------------------------------------------------------ phone status

    private fun phoneStatus(): Map<String, Any?> {
        fun globalInt(name: String): Int = try {
            Settings.Global.getInt(activity.contentResolver, name, 0)
        } catch (e: Exception) { 0 }
        val shizukuInstalled = try {
            activity.packageManager.getPackageInfo(SHIZUKU_PACKAGE, 0); true
        } catch (e: Exception) { false }
        return mapOf(
            "shizukuInstalled" to shizukuInstalled,
            "shizukuRunning" to ShizukuBridge.isRunning(),
            "shizukuPermission" to ShizukuBridge.hasPermission(),
            "shizukuUid" to ShizukuBridge.uid(),
            "accessibilityEnabled" to accessibilityEnabled(),
            // Wireless debugging pairing audit fields.
            "developerOptions" to (globalInt(
                Settings.Global.DEVELOPMENT_SETTINGS_ENABLED) == 1),
            "adbEnabled" to (globalInt(Settings.Global.ADB_ENABLED) == 1),
            "wirelessDebugging" to (globalInt("adb_wifi_enabled") == 1)
        )
    }

    private fun accessibilityEnabled(): Boolean {
        if (LiteAccessibilityService.instance != null) return true
        val enabled = Settings.Secure.getString(
            activity.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
        ) ?: return false
        val mine = ComponentName(activity, LiteAccessibilityService::class.java)
        return enabled.split(':').any { entry ->
            ComponentName.unflattenFromString(entry) == mine
        }
    }

    // ------------------------------------------------------------- accessibility

    private fun accessibility(call: MethodCall, result: OnceResult) {
        val action = call.argument<String>("action") ?: ""
        val service = LiteAccessibilityService.instance
        if (service == null) {
            result.error(
                "accessibility_off",
                "Lite Agent Accessibility service is not enabled. Turn it on in " +
                    "Android Settings > Accessibility > Lite Agent.",
                null
            )
            return
        }
        fun num(key: String): Float =
            call.argument<Number>(key)?.toFloat() ?: 0f
        fun gesture(block: ((Boolean, String?) -> Unit) -> Unit) {
            block { ok, error ->
                post {
                    if (ok) result.success(mapOf("ok" to true, "action" to action))
                    else result.error("accessibility_failed", error ?: "Gesture failed", null)
                }
            }
        }
        when (action) {
            "tap" -> gesture { done -> service.tap(num("x"), num("y"), done) }
            "swipe" -> gesture { done ->
                val duration = call.argument<Number>("durationMs")?.toLong() ?: 300L
                service.swipe(
                    num("x1"), num("y1"), num("x2"), num("y2"), duration, done
                )
            }
            "scroll" -> gesture { done ->
                service.scroll(call.argument<String>("direction") != "up", done)
            }
            "type" -> {
                val error = service.typeText(call.argument<String>("text") ?: "")
                if (error == null) {
                    result.success(mapOf("ok" to true, "action" to action))
                } else {
                    result.error("accessibility_failed", error, null)
                }
            }
            "back", "home", "recents", "notifications", "quick_settings" -> {
                val error = service.globalAction(action)
                if (error == null) {
                    result.success(mapOf("ok" to true, "action" to action))
                } else {
                    result.error("accessibility_failed", error, null)
                }
            }
            "key" -> {
                val key = (call.argument<String>("key") ?: "KEYCODE_BACK")
                    .removePrefix("KEYCODE_").lowercase()
                val mapped = when (key) {
                    "back", "home", "recents", "notifications" -> key
                    else -> null
                }
                if (mapped == null) {
                    result.error(
                        "accessibility_failed",
                        "Accessibility cannot send key $key; use Shizuku for keyevents.",
                        null
                    )
                } else {
                    val error = service.globalAction(mapped)
                    if (error == null) {
                        result.success(mapOf("ok" to true, "action" to action))
                    } else {
                        result.error("accessibility_failed", error, null)
                    }
                }
            }
            "readScreen", "read_screen" -> runIo(result, "accessibility_failed") {
                service.readScreen()
            }
            "open_app" -> {
                val pkg = call.argument<String>("package") ?: ""
                val launch = activity.packageManager.getLaunchIntentForPackage(pkg)
                if (launch == null) {
                    result.error(
                        "accessibility_failed",
                        "App not found or not launchable: $pkg",
                        null
                    )
                } else {
                    launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    activity.startActivity(launch)
                    result.success(mapOf("ok" to true, "action" to action))
                }
            }
            "screenshot" -> service.screenshot { path, error ->
                post {
                    if (path != null) {
                        result.success(
                            mapOf(
                                "ok" to true, "action" to action, "path" to path,
                                "output" to "Screenshot saved at $path"
                            )
                        )
                    } else {
                        result.error(
                            "accessibility_failed", error ?: "Screenshot failed", null
                        )
                    }
                }
            }
            else -> result.error(
                "accessibility_failed",
                "Unknown accessibility action: $action",
                null
            )
        }
    }

    // ---------------------------------------------------------------- settings

    private fun openSettings(which: String): Boolean {
        val intent: Intent = when (which) {
            "accessibility" -> Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
            "shizuku" -> activity.packageManager
                .getLaunchIntentForPackage(SHIZUKU_PACKAGE)
                ?: Intent(
                    Intent.ACTION_VIEW,
                    Uri.parse("market://details?id=$SHIZUKU_PACKAGE")
                )
            "wireless_debugging", "wirelessDebugging", "developer",
            "development" -> Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)
            "app", "app_details", "appDetails" -> Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:${activity.packageName}")
            )
            "notifications", "notification" -> if (
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
            ) {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName)
                }
            } else {
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${activity.packageName}")
                )
            }
            else -> return false
        }
        return try {
            // Wireless debugging lives inside Developer options; try its
            // direct screen first, fall back to Developer options itself.
            if (which == "wireless_debugging" || which == "wirelessDebugging") {
                val direct = Intent().setComponent(
                    ComponentName(
                        "com.android.settings",
                        "com.android.settings.Settings\$WirelessDebuggingActivity"
                    )
                )
                try {
                    activity.startActivity(direct)
                    return true
                } catch (e: Exception) {
                    // Fall through to Developer options.
                }
            }
            activity.startActivity(intent)
            true
        } catch (e: Exception) {
            false
        }
    }

    // ------------------------------------------------------------------- files

    private fun pickFiles(call: MethodCall, result: OnceResult) {
        if (pendingPick != null) {
            result.error("busy", "File picker already open", null)
            return
        }
        pendingPick = result
        pendingPickMaxBytes =
            call.argument<Number>("maxBytes")?.toLong() ?: DEFAULT_MAX_BYTES
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            )
        }
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, REQUEST_PICK_FILES)
        } catch (e: Exception) {
            pendingPick = null
            result.error("picker_failed", e.message, null)
        }
    }

    /** Blocking; runs on the IO thread. */
    private fun describePicked(uri: Uri, maxBytes: Long): Map<String, Any?> {
        try {
            activity.contentResolver.takePersistableUriPermission(
                uri, Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
        } catch (e: SecurityException) {
            // Provider may not offer a persistable grant; the copy below
            // (small files) or the live grant still covers this session.
        }
        var name = uri.lastPathSegment?.substringAfterLast('/') ?: "file"
        var size = -1L
        activity.contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
            null, null, null
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (nameIdx >= 0) cursor.getString(nameIdx)?.let { name = it }
                if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                    size = cursor.getLong(sizeIdx)
                }
            }
        }
        val mime = activity.contentResolver.getType(uri) ?: "application/octet-stream"
        val entry = mutableMapOf<String, Any?>(
            "name" to name,
            "uri" to uri.toString(),
            "size" to size,
            "mime" to mime
        )
        if (size > maxBytes) {
            entry["error"] =
                "File is $size bytes, over the $maxBytes byte limit; not attached."
            return entry
        }
        // Small files are copied so Dart/Gemini can read a real path;
        // large files stay as SAF uris (share/export by uri).
        if (size in 0..COPY_LIMIT_BYTES) {
            try {
                val dir = File(activity.cacheDir, "attachments").apply { mkdirs() }
                val safeName = name.replace(Regex("[^A-Za-z0-9._-]"), "_")
                    .ifEmpty { "file" }
                var target = File(dir, safeName)
                if (target.exists()) {
                    target = File(dir, "${System.currentTimeMillis()}_$safeName")
                }
                val input = activity.contentResolver.openInputStream(uri)
                    ?: throw IllegalStateException("Could not open picked file")
                input.use { stream ->
                    FileOutputStream(target).use { out -> stream.copyTo(out) }
                }
                entry["path"] = target.absolutePath
                if (size < 0) entry["size"] = target.length()
            } catch (e: Exception) {
                entry["error"] = "Could not copy file into cache: ${e.message}"
            }
        } else if (size < 0) {
            entry["note"] =
                "Size unknown and over the copy limit check; kept as uri only."
        }
        return entry
    }

    /** Copies a SAF uri into cache so Dart can read it as a file
     *  (attached zip extraction). Hard cap: zip decode is in-memory. */
    private fun copyUriToCache(uri: Uri, name: String, maxBytes: Long): String {
        val dir = File(activity.cacheDir, "attachments").apply { mkdirs() }
        val safeName = name.replace(Regex("[^A-Za-z0-9._-]"), "_")
            .ifEmpty { "file.zip" }
        val target = File(dir, "${System.currentTimeMillis()}_$safeName")
        val input = activity.contentResolver.openInputStream(uri)
            ?: throw IllegalStateException("Could not open picked file")
        var total = 0L
        input.use { stream ->
            FileOutputStream(target).use { out ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = stream.read(buffer)
                    if (read < 0) break
                    total += read
                    if (total > maxBytes) {
                        target.delete()
                        throw IllegalStateException(
                            "File is over the ${maxBytes / (1024 * 1024)} MB " +
                                "zip extraction limit."
                        )
                    }
                    out.write(buffer, 0, read)
                }
            }
        }
        return target.absolutePath
    }

    private fun openFile(target: String, mime: String): Boolean {
        if (target.isBlank()) return false
        return try {
            val uri: Uri = if (target.startsWith("content://")) {
                Uri.parse(target)
            } else {
                val file = File(target.removePrefix("file://"))
                if (!file.exists()) return false
                FileProvider.getUriForFile(
                    activity, "${activity.packageName}.fileprovider", file
                )
            }
            val view = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime.ifBlank { "*/*" })
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivity(Intent.createChooser(view, "Open file"))
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun shareFile(target: String, mime: String): Boolean {
        if (target.isBlank()) return false
        return try {
            val uri: Uri = if (target.startsWith("content://")) {
                Uri.parse(target)
            } else {
                val file = File(target.removePrefix("file://"))
                if (!file.exists()) return false
                FileProvider.getUriForFile(
                    activity, "${activity.packageName}.fileprovider", file
                )
            }
            val send = Intent(Intent.ACTION_SEND).apply {
                type = mime.ifBlank { "*/*" }
                putExtra(Intent.EXTRA_STREAM, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivity(Intent.createChooser(send, "Share file"))
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun saveToDownloads(call: MethodCall, result: OnceResult) {
        val rawName = call.argument<String>("name") ?: ""
        val bytes = call.argument<ByteArray>("bytes")
        val mime = call.argument<String>("mime") ?: "application/octet-stream"
        if (rawName.isBlank() || bytes == null) {
            result.error("bad_args", "File name or bytes missing", null)
            return
        }
        val name = rawName.substringAfterLast('/').substringAfterLast('\\')
            .ifBlank { "lite-agent-file" }
        runIo(result, "save_failed") {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, name)
                    put(MediaStore.Downloads.MIME_TYPE, mime)
                    put(
                        MediaStore.Downloads.RELATIVE_PATH,
                        Environment.DIRECTORY_DOWNLOADS
                    )
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val resolver = activity.contentResolver
                val uri = resolver.insert(
                    MediaStore.Downloads.EXTERNAL_CONTENT_URI, values
                ) ?: throw IllegalStateException("Downloads insert was refused")
                try {
                    val out = resolver.openOutputStream(uri)
                        ?: throw IllegalStateException("Could not open Downloads file")
                    out.use { it.write(bytes) }
                    values.clear()
                    values.put(MediaStore.Downloads.IS_PENDING, 0)
                    resolver.update(uri, values, null, null)
                } catch (e: Exception) {
                    try { resolver.delete(uri, null, null) } catch (ignored: Exception) {
                    }
                    throw e
                }
                "Downloads/$name"
            } else {
                val dir = activity.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
                    ?: activity.filesDir
                dir.mkdirs()
                val file = File(dir, name)
                FileOutputStream(file).use { it.write(bytes) }
                file.absolutePath
            }
        }
    }

    // ------------------------------------------------------------ refresh rate

    private fun display(): Display? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            activity.display
        } else {
            @Suppress("DEPRECATION")
            activity.windowManager.defaultDisplay
        }

    private fun refreshRates(): List<Double> {
        val modes = display()?.supportedModes ?: return emptyList()
        return modes.map { it.refreshRate.toDouble() }
            .distinct()
            .sorted()
    }

    private fun setRefreshRate(hz: Double): Boolean {
        if (hz <= 0.0) return false
        val display = display() ?: return false
        val mode = display.supportedModes
            .minByOrNull { kotlin.math.abs(it.refreshRate - hz) }
            ?: return false
        if (kotlin.math.abs(mode.refreshRate - hz) > 1.0f) return false
        val params = activity.window.attributes
        params.preferredRefreshRate = mode.refreshRate
        params.preferredDisplayModeId = mode.modeId
        activity.window.attributes = params
        return true
    }

    // -------------------------------------------------------------- notification

    private fun notify(title: String, body: String): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            activity.requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQUEST_NOTIFICATIONS
            )
            // Not granted yet; caller can retry after the user answers.
            return false
        }
        val manager =
            activity.getSystemService(NotificationManager::class.java) ?: return false
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID, "Lite Agent", NotificationManager.IMPORTANCE_DEFAULT
                ).apply { description = "Messages from the Lite Agent." }
            )
        }
        val openIntent = Intent(activity, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val pending = PendingIntent.getActivity(
            activity, 0, openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notification = Notification.Builder(activity, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentIntent(pending)
            .setAutoCancel(true)
            .build()
        manager.notify(notificationIds.incrementAndGet(), notification)
        return true
    }

    // --------------------------------------------------------- background / voice

    private fun setBackgroundRunning(on: Boolean): Boolean {
        val intent = Intent(activity, LiteForegroundService::class.java)
        return try {
            if (on) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    activity.startForegroundService(intent)
                } else {
                    activity.startService(intent)
                }
            } else {
                activity.stopService(intent)
            }
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun voiceInput(result: OnceResult) {
        if (pendingVoice != null) {
            result.error("busy", "Voice input already open", null)
            return
        }
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM
            )
            putExtra(RecognizerIntent.EXTRA_PROMPT, "Speak now")
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, false)
        }
        if (intent.resolveActivity(activity.packageManager) == null) {
            result.error(
                "voice_unavailable",
                "No speech recognizer app is available on this phone.",
                null
            )
            return
        }
        pendingVoice = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, REQUEST_VOICE)
        } catch (e: Exception) {
            pendingVoice = null
            result.error("voice_failed", e.message, null)
        }
    }

    // ------------------------------------------------------------------ helpers

    private fun post(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) block()
        else mainHandler.post(block)
    }

    private fun runIo(result: OnceResult, errorCode: String, block: () -> Any?) {
        Thread {
            try {
                val value = block()
                post { result.success(value) }
            } catch (e: Exception) {
                post {
                    result.error(errorCode, e.message ?: "Operation failed", null)
                }
            }
        }.apply { isDaemon = true }.start()
    }

    /** MethodChannel.Result that can only be answered once, from any thread. */
    private class OnceResult(private val inner: MethodChannel.Result) {
        private val done = AtomicBoolean(false)
        fun success(value: Any?) {
            if (done.compareAndSet(false, true)) inner.success(value)
        }

        fun error(code: String, message: String?, details: Any?) {
            if (done.compareAndSet(false, true)) inner.error(code, message, details)
        }

        fun notImplemented() {
            if (done.compareAndSet(false, true)) inner.notImplemented()
        }
    }

    companion object {
        private const val SHIZUKU_PACKAGE = "moe.shizuku.privileged.api"
        private const val CHANNEL_ID = "lite_agent"
        private const val REQUEST_PICK_FILES = 4714
        private const val REQUEST_VOICE = 4715
        private const val REQUEST_NOTIFICATIONS = 4716
        private const val REQUEST_SHIZUKU_PERMISSION = 4717
        private const val DEFAULT_MAX_BYTES = 5L * 1024 * 1024 * 1024
        private const val COPY_LIMIT_BYTES = 20L * 1024 * 1024
    }
}
