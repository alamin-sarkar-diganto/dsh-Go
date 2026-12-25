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
import android.system.Os
import java.io.BufferedInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.util.zip.GZIPInputStream
import java.util.concurrent.TimeUnit

/**
 * Optional Linux module (Phase 1): PRoot + Ubuntu rootfs, clean-room
 * concept. PRoot binaries are unmodified Termux builds (GPL-2.0) shipped
 * as jniLibs so Android extracts them executable into nativeLibraryDir;
 * see LINUX_MODULE.md for sources and license notices. The Gemini chat
 * never depends on this handler.
 */
class LinuxEnvHandler(private val activity: Activity) {

    // Running guest jobs by id (package pack downloads) so the UI
    // Stop button can kill exactly that process.
    private val jobs = java.util.concurrent.ConcurrentHashMap<String, Process>()

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "lite_agent/linux").setMethodCallHandler { call, result ->
            when (call.method) {
                "info" -> result.success(info())
                "requestBatteryExemption" -> result.success(requestBatteryExemption())
                "setForeground" -> {
                    setForeground(call.argument<Boolean>("on") == true)
                    result.success(true)
                }
                "stopRun" -> {
                    val id = call.argument<String>("jobId") ?: ""
                    val proc = jobs.remove(id)
                    if (proc != null) {
                        proc.destroy()
                        Thread {
                            if (!proc.waitFor(3, TimeUnit.SECONDS)) {
                                proc.destroyForcibly()
                            }
                        }.start()
                    }
                    result.success(proc != null)
                }
                "extract", "run", "deleteTree", "dirSize", "startServer", "stopServer", "serverStatus" -> io(result) {
                    when (call.method) {
                        "extract" -> extract(
                            call.argument<String>("tarPath") ?: error("tarPath missing"),
                            call.argument<String>("dest") ?: error("dest missing"),
                        )
                        "run" -> runGuest(
                            call.argument<String>("rootfs") ?: error("rootfs missing"),
                            call.argument<String>("command") ?: error("command missing"),
                            (call.argument<Int>("timeoutSec") ?: 120).toLong(),
                            call.argument<String>("cwd") ?: "/root/workspace",
                            call.argument<String>("jobId"),
                        )
                        "startServer" -> startServer(
                            call.argument<String>("rootfs") ?: error("rootfs missing"),
                            call.argument<String>("command") ?: error("command missing"),
                            call.argument<Map<String, String>>("env") ?: emptyMap(),
                        )
                        "stopServer" -> stopServer()
                        "serverStatus" -> serverStatus()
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

    /**
     * Pure-Kotlin tar.gz extractor. Toybox tar + a listing guard
     * failed in the field twice (trailing empty listing line was
     * rejected as an "unsafe path"), and its ownership/device-node
     * behaviour as app uid is unpredictable. This extractor is
     * deterministic and was simulated entry-for-entry against the
     * pinned Ubuntu rootfs (3413 entries, 0 false rejects):
     * empty/./ entries skipped, traversal/absolute entry names
     * skipped+logged (never abort the whole install for one benign
     * entry), absolute symlink targets kept verbatim (they resolve
     * inside the guest under PRoot), hardlinks linked/copied,
     * device/fifo nodes skipped+logged, setuid/setgid stripped,
     * ownership ignored. Idempotent: re-running overwrites, so a
     * killed extract resumes by simply extracting again.
     */
    private fun extract(tarPath: String, destPath: String): Map<String, Any?> {
        val tar = File(tarPath)
        val dest = File(destPath)
        require(tar.exists()) { "Rootfs archive missing" }
        dest.mkdirs()
        var entries = 0; var files = 0; var dirs = 0
        var symlinks = 0; var hardlinks = 0; var bytes = 0L
        val skipped = mutableListOf<String>()
        val deferredHard = mutableListOf<Pair<File, File>>()
        var longName: String? = null
        var longLink: String? = null
        val pax = mutableMapOf<String, String>()

        fun readFully(input: InputStream, buf: ByteArray): Int {
            var got = 0
            while (got < buf.size) {
                val n = input.read(buf, got, buf.size - got)
                if (n < 0) break
                got += n
            }
            return got
        }
        fun text(buf: ByteArray, off: Int, len: Int): String {
            var end = off
            while (end < off + len && buf[end].toInt() != 0) end++
            return String(buf, off, end - off, Charsets.UTF_8)
        }
        fun octal(buf: ByteArray, off: Int, len: Int): Long {
            if (buf[off].toInt() and 0x80 != 0) { // base-256
                var v = (buf[off].toInt() and 0x7f).toLong()
                for (i in off + 1 until off + len) {
                    v = (v shl 8) or (buf[i].toInt() and 0xff).toLong()
                }
                return v
            }
            val t = text(buf, off, len).trim()
            return if (t.isEmpty()) 0 else t.toLongOrNull(8) ?: 0
        }
        fun removeExisting(target: File) {
            // lstat semantics: File.exists() is false for a dangling
            // symlink, and isDirectory follows links — a symlink to
            // a dir must be unlinked, never recursed into.
            val st = try {
                Os.lstat(target.absolutePath)
            } catch (_: Exception) { null } ?: return
            val isLink = st.st_mode and 0xF000 == 0xA000
            val isDir = st.st_mode and 0xF000 == 0x4000
            if (isDir && !isLink) target.deleteRecursively() else target.delete()
        }

        GZIPInputStream(BufferedInputStream(FileInputStream(tar))).use { input ->
            val header = ByteArray(512)
            while (true) {
                val got = readFully(input, header)
                if (got < 512) break
                if (header.all { it.toInt() == 0 }) break
                var name = text(header, 0, 100)
                val prefix = text(header, 345, 155)
                if (prefix.isNotEmpty()) name = "$prefix/$name"
                val mode = octal(header, 100, 8).toInt()
                val size = octal(header, 124, 12)
                val type = header[156].toInt().toChar()
                var link = text(header, 157, 100)
                val padded = ((size + 511) / 512) * 512
                try {
                    when (type) {
                        'L', 'K' -> {
                            val data = ByteArray(size.toInt())
                            readFully(input, data)
                            skipFully(input, padded - size)
                            val v = String(data, Charsets.UTF_8).trimEnd('\u0000')
                            if (type == 'L') longName = v else longLink = v
                            continue
                        }
                        'x', 'g' -> {
                            val data = ByteArray(size.toInt())
                            readFully(input, data)
                            skipFully(input, padded - size)
                            var i = 0
                            while (i < data.size) {
                                var sp = i
                                while (sp < data.size && data[sp] != ' '.code.toByte()) sp++
                                if (sp >= data.size) break
                                val recLen = String(data, i, sp - i, Charsets.UTF_8)
                                    .toIntOrNull() ?: break
                                if (recLen <= 0 || i + recLen > data.size) break
                                val rec = String(
                                    data, sp + 1, recLen - (sp - i) - 2, Charsets.UTF_8
                                )
                                val eq = rec.indexOf('=')
                                if (eq > 0) pax[rec.substring(0, eq)] = rec.substring(eq + 1)
                                i += recLen
                            }
                            continue
                        }
                    }
                    longName?.let { name = it }; longName = null
                    longLink?.let { link = it }; longLink = null
                    pax.remove("path")?.let { name = it }
                    pax.remove("linkpath")?.let { link = it }
                    pax.clear()
                    entries++
                    var n = name.trim()
                    while (n.startsWith("./")) n = n.substring(2)
                    if (n.isEmpty() || n == "." || n == "./") {
                        skipped += "$name (empty/dot)"
                        skipFully(input, padded)
                        continue
                    }
                    if (n.startsWith("/") || n.split('/').any { it == ".." }) {
                        skipped += "$name (unsafe path)"
                        skipFully(input, padded)
                        continue
                    }
                    val target = File(dest, n)
                    target.parentFile?.mkdirs()
                    when (type) {
                        '5' -> {
                            skipFully(input, padded)
                            if (!target.isDirectory) {
                                removeExisting(target)
                                target.mkdirs()
                            }
                            // mkdirs() mode is umask-masked (often 0700)
                            // and tar dir modes were dropped entirely;
                            // guest dirs must stay owner-writable or
                            // dpkg/apt cannot create files under them.
                            try {
                                Os.chmod(target.absolutePath, (mode and 0x1FF) or 0x1C0)
                            } catch (_: Exception) {}
                            dirs++
                        }
                        '0', '\u0000', '7' -> {
                            removeExisting(target)
                            FileOutputStream(target).use { out ->
                                var left = size
                                val buf = ByteArray(64 * 1024)
                                while (left > 0) {
                                    val r = input.read(
                                        buf, 0, minOf(buf.size.toLong(), left).toInt()
                                    )
                                    if (r < 0) break
                                    out.write(buf, 0, r)
                                    left -= r
                                }
                            }
                            skipFully(input, padded - size)
                            try {
                                Os.chmod(target.absolutePath, (mode and 0x1FF) or 0x180)
                            } catch (_: Exception) {
                                target.setReadable(true, false)
                                target.setWritable(true, true)
                                if (mode and 0x49 != 0) target.setExecutable(true, false)
                            }
                            files++; bytes += size
                        }
                        '2' -> {
                            skipFully(input, padded)
                            removeExisting(target)
                            Os.symlink(link, target.absolutePath)
                            symlinks++
                        }
                        '1' -> {
                            skipFully(input, padded)
                            deferredHard += target to File(dest, link.removePrefix("./"))
                        }
                        else -> {
                            skipFully(input, padded)
                            skipped += "$name (type $type)"
                        }
                    }
                } catch (e: Exception) {
                    throw IllegalStateException(
                        "Extract failed at entry #$entries '$name' (type $type): ${e.message}",
                        e,
                    )
                }
            }
        }
        for ((target, source) in deferredHard) {
            try {
                removeExisting(target)
                try {
                    Os.link(source.absolutePath, target.absolutePath)
                } catch (_: Exception) {
                    source.copyTo(target, overwrite = true)
                    target.setExecutable(true, false)
                }
                hardlinks++
            } catch (e: Exception) {
                skipped += "${target.name} (hardlink: ${e.message})"
            }
        }
        require(File(dest, "usr/bin/bash").exists()) {
            "Extract finished ($entries entries) but usr/bin/bash missing; skipped=${skipped.take(10)}"
        }
        return mapOf(
            "ok" to true, "entries" to entries, "files" to files,
            "dirs" to dirs, "symlinks" to symlinks,
            "hardlinks" to hardlinks, "bytes" to bytes,
            "skipped" to skipped.take(20),
        )
    }

    private fun skipFully(input: InputStream, count: Long) {
        var left = count
        val buf = ByteArray(8192)
        while (left > 0) {
            val r = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
            if (r < 0) break
            left -= r
        }
    }

    @Volatile private var permissionsRepaired = false

    /**
     * One-time (per process) permission repair of an existing
     * install, so a rootfs extracted by an older build fixes
     * itself on the next command — no delete/reinstall. Dirs get
     * owner rwx, files owner rw (exec bits preserved); symlinks
     * are never followed or chmodded.
     */
    private fun repairPermissions(rootfs: String) {
        if (permissionsRepaired) return
        synchronized(this) {
            if (permissionsRepaired) return
            val root = File(rootfs)
            if (root.isDirectory) {
                java.nio.file.Files.walkFileTree(
                    root.toPath(),
                    object : java.nio.file.SimpleFileVisitor<java.nio.file.Path>() {
                        override fun preVisitDirectory(
                            dir: java.nio.file.Path,
                            attrs: java.nio.file.attribute.BasicFileAttributes,
                        ): java.nio.file.FileVisitResult {
                            chmodAdd(dir.toFile(), 0x1C0)
                            return java.nio.file.FileVisitResult.CONTINUE
                        }
                        override fun visitFile(
                            file: java.nio.file.Path,
                            attrs: java.nio.file.attribute.BasicFileAttributes,
                        ): java.nio.file.FileVisitResult {
                            if (!attrs.isSymbolicLink) chmodAdd(file.toFile(), 0x180)
                            return java.nio.file.FileVisitResult.CONTINUE
                        }
                        override fun visitFileFailed(
                            file: java.nio.file.Path, exc: java.io.IOException,
                        ) = java.nio.file.FileVisitResult.CONTINUE
                    },
                )
            }
            permissionsRepaired = true
        }
    }

    private fun chmodAdd(file: File, add: Int) {
        try {
            val mode = Os.lstat(file.absolutePath).st_mode and 0xFFF
            val want = mode or add
            if (want != mode) Os.chmod(file.absolutePath, want)
        } catch (_: Exception) {}
    }

    private fun runGuest(
        rootfs: String,
        command: String,
        timeoutSec: Long,
        cwd: String = "/root/workspace",
        jobId: String? = null,
    ): Map<String, Any?> {
        val nativeDir = activity.applicationInfo.nativeLibraryDir
        val proot = File(nativeDir, "libproot.so")
        require(proot.exists()) { "PRoot binary missing (arm64 build required)" }
        repairPermissions(rootfs)
        val tmp = File(activity.filesDir, "linux/proot-tmp").apply { mkdirs() }
        val workspace = File(activity.filesDir, "linux/workspace").apply { mkdirs() }
        val procStubs = File(activity.filesDir, "linux/proc-stubs")
        val args = mutableListOf(
            proot.absolutePath, "--kill-on-exit", "--link2symlink", "-0",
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
        // Start in the always-existing workspace; the Dart wrapper
        // cds to the requested cwd (with fallback) inside the shell,
        // because proot -w to a missing guest dir fails the run.
        @Suppress("UNUSED_VARIABLE") val requestedCwd = cwd
        args += listOf("-w", "/root/workspace", "/bin/bash", "-lc", command)
        val pb = ProcessBuilder(args)
        pb.environment().apply {
            put("PROOT_LOADER", File(nativeDir, "libproot-loader.so").absolutePath)
            put("PROOT_LOADER_32", File(nativeDir, "libproot-loader32.so").absolutePath)
            put("PROOT_TMP_DIR", tmp.absolutePath)
            put("LD_LIBRARY_PATH", nativeDir)
            put("HOME", "/root")
            put("USER", "root")
            put("LOGNAME", "root")
            put("TERM", "xterm-256color")
            put("LANG", "C.UTF-8")
            put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
        }
        pb.redirectErrorStream(true)
        val process = pb.start()
        if (jobId != null) jobs[jobId] = process
        val output = StringBuilder()
        val truncatedFlag = java.util.concurrent.atomic.AtomicBoolean(false)
        val reader = Thread {
            process.inputStream.bufferedReader().forEachLine {
                synchronized(output) {
                    if (output.length < 200_000) {
                        output.append(it).append('\n')
                    } else {
                        truncatedFlag.set(true)
                    }
                }
            }
        }
        reader.isDaemon = true
        reader.start()
        val finished = process.waitFor(timeoutSec, TimeUnit.SECONDS)
        if (jobId != null) jobs.remove(jobId, process)
        if (!finished) {
            process.destroyForcibly()
            return mapOf(
                "exitCode" to -1,
                "output" to synchronized(output) { output.toString() },
                "timedOut" to true,
                "truncated" to truncatedFlag.get(),
            )
        }
        reader.join(2000)
        return mapOf(
            "exitCode" to process.exitValue(),
            "output" to synchronized(output) { output.toString() },
            "timedOut" to false,
            "truncated" to truncatedFlag.get(),
        )
    }

    @Volatile private var serverProcess: Process? = null

    /** Long-running guest server (OpenCode): same PRoot invocation
     * as runGuest, loopback bind is the guest command's job. */
    private fun startServer(
        rootfs: String,
        command: String,
        env: Map<String, String>,
    ): Map<String, Any?> {
        stopServer()
        repairPermissions(rootfs)
        val nativeDir = activity.applicationInfo.nativeLibraryDir
        val proot = File(nativeDir, "libproot.so")
        require(proot.exists()) { "PRoot binary missing (arm64 build required)" }
        val tmp = File(activity.filesDir, "linux/proot-tmp").apply { mkdirs() }
        val workspace = File(activity.filesDir, "linux/workspace").apply { mkdirs() }
        val procStubs = File(activity.filesDir, "linux/proc-stubs")
        val args = mutableListOf(
            proot.absolutePath, "--kill-on-exit", "--link2symlink", "-0",
            "-r", rootfs,
            "-b", "/dev", "-b", "/sys",
            "-b", "${workspace.absolutePath}:/root/workspace",
            "-b", "/proc",
        )
        if (procStubs.isDirectory) {
            for (name in listOf("stat", "loadavg", "uptime", "vmstat")) {
                val stub = File(procStubs, name)
                if (stub.exists()) args += listOf("-b", "${stub.absolutePath}:/proc/$name")
            }
        }
        args += listOf("-w", "/root/workspace", "/bin/bash", "-lc", command)
        val pb = ProcessBuilder(args)
        pb.environment().apply {
            put("PROOT_LOADER", File(nativeDir, "libproot-loader.so").absolutePath)
            put("PROOT_LOADER_32", File(nativeDir, "libproot-loader32.so").absolutePath)
            put("PROOT_TMP_DIR", tmp.absolutePath)
            put("LD_LIBRARY_PATH", nativeDir)
            put("HOME", "/root")
            put("USER", "root")
            put("LOGNAME", "root")
            put("TERM", "xterm-256color")
            put("LANG", "C.UTF-8")
            put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
            putAll(env)
        }
        pb.redirectErrorStream(true)
        val process = pb.start()
        serverProcess = process
        Thread {
            try {
                process.inputStream.bufferedReader().forEachLine { }
            } catch (_: Exception) {}
        }.apply { isDaemon = true }.start()
        return mapOf("ok" to true, "alive" to process.isAlive)
    }

    /** Lets Dart bail out of the health poll the moment the server
     * dies (OOM kill shows as exit 137) instead of timing out. */
    private fun serverStatus(): Map<String, Any?> {
        val process = serverProcess
            ?: return mapOf("alive" to false, "exitCode" to null)
        return if (process.isAlive) {
            mapOf("alive" to true, "exitCode" to null)
        } else {
            mapOf("alive" to false, "exitCode" to process.exitValue())
        }
    }

    private fun stopServer(): Map<String, Any?> {
        serverProcess?.let {
            it.destroy()
            try {
                if (!it.waitFor(3, TimeUnit.SECONDS)) it.destroyForcibly()
            } catch (_: Exception) {
                it.destroyForcibly()
            }
        }
        serverProcess = null
        return mapOf("ok" to true)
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

}
