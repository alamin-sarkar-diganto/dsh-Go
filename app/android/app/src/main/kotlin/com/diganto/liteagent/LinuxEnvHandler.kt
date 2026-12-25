package com.diganto.liteagent

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.StatFs
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Optional Linux module (Phase 1): PRoot + Ubuntu rootfs, clean-room
 * concept. PRoot binaries are unmodified Termux builds (GPL-2.0) shipped
 * as jniLibs so Android extracts them executable into nativeLibraryDir;
 * see LINUX_MODULE.md for sources and license notices. The Gemini chat
 * never depends on this handler.
 */
class LinuxEnvHandler(private val activity: Activity) {

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "lite_agent/linux").setMethodCallHandler { call, result ->
            when (call.method) {
                "info" -> result.success(info())
                "requestBatteryExemption" -> result.success(requestBatteryExemption())
                "setForeground" -> {
                    setForeground(call.argument<Boolean>("on") == true)
                    result.success(true)
                }
                "extract", "run", "deleteTree", "dirSize" -> io(result) {
                    when (call.method) {
                        "extract" -> extract(
                            call.argument<String>("tarPath") ?: error("tarPath missing"),
                            call.argument<String>("dest") ?: error("dest missing"),
                        )
                        "run" -> runGuest(
                            call.argument<String>("rootfs") ?: error("rootfs missing"),
                            call.argument<String>("command") ?: error("command missing"),
                            (call.argument<Int>("timeoutSec") ?: 120).toLong(),
                        )
                        "deleteTree" -> deleteTree(
                            call.argument<String>("path") ?: error("path missing")
                        )
                        else -> dirSize(call.argument<String>("path") ?: error("path missing"))
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun io(result: MethodChannel.Result, block: () -> Any?) {
        Thread {
            try {
                val value = block()
                activity.runOnUiThread { result.success(value) }
            } catch (e: Exception) {
                activity.runOnUiThread {
                    result.error("linux_error", e.message ?: "Linux operation failed", null)
                }
            }
        }.start()
    }

    private fun info(): Map<String, Any?> {
        val stat = StatFs(activity.filesDir.absolutePath)
        val nativeDir = activity.applicationInfo.nativeLibraryDir
        val pm = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
        return mapOf(
            "abis" to Build.SUPPORTED_ABIS.toList(),
            "freeBytes" to stat.availableBytes,
            "totalBytes" to stat.totalBytes,
            "filesDir" to activity.filesDir.absolutePath,
            "nativeLibDir" to nativeDir,
            "prootPresent" to File(nativeDir, "libproot.so").exists(),
            "batteryExempt" to pm.isIgnoringBatteryOptimizations(activity.packageName),
        )
    }

    private fun requestBatteryExemption(): Boolean {
        val pm = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
        if (pm.isIgnoringBatteryOptimizations(activity.packageName)) return true
        val intent = Intent(
            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Uri.parse("package:${activity.packageName}"),
        )
        activity.startActivity(intent)
        return false
    }

    private fun setForeground(on: Boolean) {
        val intent = Intent(activity, LiteForegroundService::class.java)
        if (on) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                activity.startForegroundService(intent)
            } else {
                activity.startService(intent)
            }
        } else {
            activity.stopService(intent)
        }
    }

    /** Path-traversal guard first (list), then toybox tar extract. */
    private fun extract(tarPath: String, destPath: String): Map<String, Any?> {
        val tar = File(tarPath)
        val dest = File(destPath)
        require(tar.exists()) { "Rootfs archive missing" }
        dest.mkdirs()
        val listing = exec(listOf("/system/bin/tar", "-tzf", tar.absolutePath), 600)
        require(listing.first == 0) { "Cannot read rootfs archive: ${listing.second.take(400)}" }
        for (line in listing.second.lineSequence()) {
            val entry = line.trim()
            require(
                entry.isNotEmpty() && !entry.startsWith("/") &&
                    entry.split('/').none { it == ".." }
            ) { "Unsafe path in rootfs archive: $entry" }
        }
        val done = exec(
            listOf("/system/bin/tar", "-xzf", tar.absolutePath, "-C", dest.absolutePath),
            1800,
        )
        require(done.first == 0) { "Extract failed: ${done.second.take(400)}" }
        return mapOf("ok" to true)
    }

    private fun runGuest(rootfs: String, command: String, timeoutSec: Long): Map<String, Any?> {
        val nativeDir = activity.applicationInfo.nativeLibraryDir
        val proot = File(nativeDir, "libproot.so")
        require(proot.exists()) { "PRoot binary missing (arm64 build required)" }
        val tmp = File(activity.filesDir, "linux/proot-tmp").apply { mkdirs() }
        val workspace = File(activity.filesDir, "linux/workspace").apply { mkdirs() }
        val procStubs = File(activity.filesDir, "linux/proc-stubs")
        val args = mutableListOf(
            proot.absolutePath, "--kill-on-exit", "-0",
            "-r", rootfs,
            "-b", "/dev", "-b", "/sys",
            "-b", "${workspace.absolutePath}:/root/workspace",
        )
        // Fake /proc stubs (written by Dart configure stage) hide the
        // host /proc entries Android blocks from guest tools.
        args += listOf("-b", "/proc")
        if (procStubs.isDirectory) {
            for (name in listOf("stat", "loadavg", "uptime", "vmstat")) {
                val stub = File(procStubs, name)
                if (stub.exists()) args += listOf("-b", "${stub.absolutePath}:/proc/$name")
            }
        }
        args += listOf("-w", "/root", "/bin/bash", "-lc", command)
        val pb = ProcessBuilder(args)
        pb.environment().apply {
            put("PROOT_LOADER", File(nativeDir, "libproot-loader.so").absolutePath)
            put("PROOT_LOADER_32", File(nativeDir, "libproot-loader32.so").absolutePath)
            put("PROOT_TMP_DIR", tmp.absolutePath)
            put("LD_LIBRARY_PATH", nativeDir)
            put("HOME", "/root")
            put("TERM", "xterm-256color")
            put("LANG", "C.UTF-8")
            put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
        }
        pb.redirectErrorStream(true)
        val process = pb.start()
        val output = StringBuilder()
        val reader = Thread {
            process.inputStream.bufferedReader().forEachLine {
                synchronized(output) {
                    if (output.length < 200_000) output.append(it).append('\n')
                }
            }
        }
        reader.isDaemon = true
        reader.start()
        val finished = process.waitFor(timeoutSec, TimeUnit.SECONDS)
        if (!finished) {
            process.destroyForcibly()
            return mapOf(
                "exitCode" to -1,
                "output" to synchronized(output) { output.toString() },
                "timedOut" to true,
            )
        }
        reader.join(2000)
        return mapOf(
            "exitCode" to process.exitValue(),
            "output" to synchronized(output) { output.toString() },
            "timedOut" to false,
        )
    }

    private fun deleteTree(path: String): Map<String, Any?> {
        val target = File(path)
        // Only ever delete inside our own files dir. Compare both
        // canonical and absolute-normalized forms: Android exposes
        // the same dir as /data/user/0/<pkg>/files and
        // /data/data/<pkg>/files, and canonicalization of a
        // not-yet-existing path may keep the symlinked prefix.
        // The one legacy exception is v1.4.0's <data>/linux tree,
        // so Delete/Reset can clean it up after migration.
        val filesDir = activity.filesDir
        val allowedRoots = listOfNotNull(
            filesDir.canonicalPath,
            filesDir.absolutePath,
            filesDir.parentFile?.let { File(it, "linux").canonicalPath },
            filesDir.parentFile?.let { File(it, "linux").absolutePath },
        ).distinct()
        val candidates = listOf(target.canonicalPath, target.absolutePath).distinct()
        val inside = candidates.any { candidate ->
            allowedRoots.any { root ->
                // Strictly below a root, or exactly the linux/ tree
                // itself (Delete/Reset) — never filesDir itself.
                candidate.startsWith("$root/") ||
                    (candidate == root && root.endsWith("/linux"))
            }
        }
        require(inside) { "Refusing to delete outside app storage" }
        if (target.exists()) target.deleteRecursively()
        return mapOf("ok" to true)
    }

    private fun dirSize(path: String): Long {
        val root = File(path)
        if (!root.exists()) return 0L
        var total = 0L
        root.walkTopDown().forEach { if (it.isFile) total += it.length() }
        return total
    }

    private fun exec(args: List<String>, timeoutSec: Long): Pair<Int, String> {
        val process = ProcessBuilder(args).redirectErrorStream(true).start()
        val out = StringBuilder()
        val reader = Thread {
            process.inputStream.bufferedReader().forEachLine {
                synchronized(out) { if (out.length < 4_000_000) out.append(it).append('\n') }
            }
        }
        reader.isDaemon = true
        reader.start()
        if (!process.waitFor(timeoutSec, TimeUnit.SECONDS)) {
            process.destroyForcibly()
            return -1 to "Timed out: ${args.first()}"
        }
        reader.join(2000)
        return process.exitValue() to synchronized(out) { out.toString() }
    }
}
