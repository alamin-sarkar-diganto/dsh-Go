package com.diganto.liteagent

import android.content.pm.PackageManager
import android.os.ParcelFileDescriptor
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.lang.reflect.Proxy
import java.util.concurrent.TimeUnit

/**
 * Shizuku access purely by reflection, so compilation never depends on
 * Shizuku API signatures and a missing/changed API fails honestly at
 * runtime instead of breaking the build. Shell uid only, never root.
 */
object ShizukuBridge {

    private const val MAX_OUTPUT_BYTES = 512 * 1024

    private fun shizukuClass(): Class<*> = Class.forName("rikka.shizuku.Shizuku")

    private fun callStatic(name: String, vararg args: Any?): Any? {
        val types = args.map { arg ->
            when (arg) {
                is Int -> Int::class.javaPrimitiveType
                is Array<*> -> Array<String>::class.java
                null -> String::class.java
                else -> arg.javaClass
            }
        }.toTypedArray()
        val method: Method = shizukuClass().getMethod(name, *types)
        return try {
            method.invoke(null, *args)
        } catch (e: InvocationTargetException) {
            throw e.targetException ?: e
        }
    }

    fun isRunning(): Boolean = try {
        callStatic("pingBinder") as? Boolean ?: false
    } catch (e: Throwable) {
        false
    }

    fun hasPermission(): Boolean {
        if (!isRunning()) return false
        return try {
            (callStatic("checkSelfPermission") as? Int) ==
                PackageManager.PERMISSION_GRANTED
        } catch (e: Throwable) {
            false
        }
    }

    fun uid(): Int? = try {
        if (isRunning()) callStatic("getUid") as? Int else null
    } catch (e: Throwable) {
        null
    }

    /**
     * Ask Shizuku for permission; [onResult] fires once with the verdict
     * (or the current state if the listener route is unavailable).
     */
    fun requestPermission(requestCode: Int, onResult: (Boolean) -> Unit) {
        if (!isRunning()) {
            onResult(false)
            return
        }
        if (hasPermission()) {
            onResult(true)
            return
        }
        var listener: Any? = null
        var delivered = false
        fun deliver(granted: Boolean) {
            synchronized(this) {
                if (delivered) return
                delivered = true
            }
            try {
                if (listener != null) {
                    shizukuClass()
                        .getMethod(
                            "removeRequestPermissionResultListener",
                            Class.forName(
                                "rikka.shizuku.Shizuku\$OnRequestPermissionResultListener"
                            )
                        )
                        .invoke(null, listener)
                }
            } catch (e: Throwable) {
                // Listener cleanup is best effort.
            }
            onResult(granted)
        }
        try {
            val listenerClass = Class.forName(
                "rikka.shizuku.Shizuku\$OnRequestPermissionResultListener"
            )
            listener = Proxy.newProxyInstance(
                listenerClass.classLoader,
                arrayOf(listenerClass)
            ) { _, method, args ->
                if (method.name == "onRequestPermissionResult" &&
                    args != null && args.size >= 2
                ) {
                    val code = args[0] as? Int
                    val grant = args[1] as? Int
                    if (code == requestCode) {
                        deliver(grant == PackageManager.PERMISSION_GRANTED)
                    }
                }
                null
            }
            shizukuClass()
                .getMethod("addRequestPermissionResultListener", listenerClass)
                .invoke(null, listener)
        } catch (e: Throwable) {
            listener = null
        }
        try {
            callStatic("requestPermission", requestCode)
        } catch (e: Throwable) {
            deliver(false)
            return
        }
        if (listener == null) {
            // No callback route: report current state; caller can poll
            // phoneStatus after the user answers the Shizuku dialog.
            deliver(hasPermission())
            return
        }
        // The dialog may be ignored; do not leave the Dart future hanging.
        Thread {
            Thread.sleep(90_000)
            deliver(hasPermission())
        }.apply { isDaemon = true }.start()
    }

    data class ShellResult(val exitCode: Int, val output: String)

    /** Blocking; call off the platform thread. Throws with honest reason. */
    fun shell(command: String, timeoutMs: Long = 30_000): ShellResult {
        if (!isRunning()) {
            throw IllegalStateException(
                "Shizuku is not running. Start Shizuku (wireless debugging, " +
                    "no root) and try again; it must be restarted after reboot."
            )
        }
        if (!hasPermission()) {
            throw IllegalStateException(
                "Shizuku permission not granted to Lite Agent. " +
                    "Request it in Settings > Phone control first."
            )
        }
        val cmd = arrayOf("sh", "-c", command)
        // Preferred: Shizuku.newProcess returns a java.lang.Process.
        try {
            val method = shizukuClass().getMethod(
                "newProcess",
                Array<String>::class.java,
                Array<String>::class.java,
                String::class.java
            )
            val process = method.invoke(
                null, *arrayOf<Any?>(cmd, null, null)
            ) as? Process
            if (process != null) return runProcess(process, timeoutMs)
        } catch (e: NoSuchMethodException) {
            // Fall through to the binder service route.
        } catch (e: InvocationTargetException) {
            throw IllegalStateException(
                "Shizuku shell failed to start: ${e.targetException?.message ?: e.message}"
            )
        }
        return shellViaService(cmd, timeoutMs)
    }

    private fun runProcess(process: Process, timeoutMs: Long): ShellResult {
        val out = StreamCollector(process.inputStream)
        val err = StreamCollector(process.errorStream)
        out.start(); err.start()
        val finished = try {
            process.waitFor(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (e: Throwable) {
            // Older Process impl without timed wait: poll exitValue.
            val deadline = System.currentTimeMillis() + timeoutMs
            var done = false
            while (System.currentTimeMillis() < deadline) {
                try {
                    process.exitValue(); done = true; break
                } catch (stillRunning: IllegalThreadStateException) {
                    Thread.sleep(100)
                }
            }
            done
        }
        if (!finished) {
            try { process.destroy() } catch (e: Throwable) { /* best effort */ }
            out.join(2_000); err.join(2_000)
            throw IllegalStateException(
                "Shizuku shell timed out after ${timeoutMs / 1000}s. " +
                    "Partial output: ${merge(out.text(), err.text())}"
            )
        }
        out.join(5_000); err.join(5_000)
        return ShellResult(process.exitValue(), merge(out.text(), err.text()))
    }

    /** IShizukuService.newProcess route when Shizuku.newProcess is absent. */
    private fun shellViaService(cmd: Array<String>, timeoutMs: Long): ShellResult {
        val binder = try {
            callStatic("getBinder")
        } catch (e: Throwable) {
            null
        } ?: throw IllegalStateException(
            "Shizuku binder unavailable even though Shizuku reports running."
        )
        val stubClass = Class.forName("moe.shizuku.server.IShizukuService\$Stub")
        val service = stubClass
            .getMethod("asInterface", android.os.IBinder::class.java)
            .invoke(null, binder)
            ?: throw IllegalStateException("Could not bind IShizukuService.")
        val remote = try {
            service.javaClass.getMethod(
                "newProcess",
                Array<String>::class.java,
                Array<String>::class.java,
                String::class.java
            ).invoke(service, *arrayOf<Any?>(cmd, null, null))
        } catch (e: InvocationTargetException) {
            throw IllegalStateException(
                "Shizuku shell failed to start: ${e.targetException?.message ?: e.message}"
            )
        } ?: throw IllegalStateException("Shizuku returned no remote process.")

        fun streamOf(methodName: String): InputStream? = try {
            val pfd = remote.javaClass.getMethod(methodName).invoke(remote)
                as? ParcelFileDescriptor
            pfd?.let { ParcelFileDescriptor.AutoCloseInputStream(it) }
        } catch (e: Throwable) {
            null
        }
        // IRemoteProcess names streams from the process side:
        // getOutputStream is its stdout, getErrorStream its stderr.
        val out = streamOf("getOutputStream")?.let { StreamCollector(it) }
        val err = streamOf("getErrorStream")?.let { StreamCollector(it) }
        out?.start(); err?.start()

        var exitCode: Int? = null
        val waiter = Thread {
            try {
                exitCode = remote.javaClass.getMethod("waitFor").invoke(remote) as? Int
            } catch (e: Throwable) {
                exitCode = try {
                    remote.javaClass.getMethod("exitValue").invoke(remote) as? Int
                } catch (e2: Throwable) {
                    null
                }
            }
        }.apply { isDaemon = true }
        waiter.start()
        waiter.join(timeoutMs)
        if (waiter.isAlive) {
            try {
                remote.javaClass.getMethod("destroy").invoke(remote)
            } catch (e: Throwable) { /* best effort */ }
            out?.join(2_000); err?.join(2_000)
            throw IllegalStateException(
                "Shizuku shell timed out after ${timeoutMs / 1000}s. " +
                    "Partial output: ${merge(out?.text() ?: "", err?.text() ?: "")}"
            )
        }
        out?.join(5_000); err?.join(5_000)
        return ShellResult(exitCode ?: -1, merge(out?.text() ?: "", err?.text() ?: ""))
    }

    private fun merge(stdout: String, stderr: String): String = when {
        stdout.isEmpty() -> stderr
        stderr.isEmpty() -> stdout
        else -> "$stdout\n[stderr]\n$stderr"
    }

    private class StreamCollector(private val input: InputStream) {
        private val buffer = ByteArrayOutputStream()
        private var truncated = false
        private val thread = Thread {
            try {
                val chunk = ByteArray(8192)
                while (true) {
                    val read = input.read(chunk)
                    if (read < 0) break
                    synchronized(buffer) {
                        if (buffer.size() < MAX_OUTPUT_BYTES) {
                            val keep = minOf(read, MAX_OUTPUT_BYTES - buffer.size())
                            buffer.write(chunk, 0, keep)
                            if (keep < read) truncated = true
                        } else {
                            truncated = true
                        }
                    }
                }
            } catch (e: Throwable) {
                // Stream closed on destroy/timeout; keep what we have.
            }
        }.apply { isDaemon = true }

        fun start() = thread.start()
        fun join(ms: Long) = thread.join(ms)
        fun text(): String {
            val body = synchronized(buffer) { buffer.toString(Charsets.UTF_8.name()) }
            return if (truncated) "$body\n[output truncated at 512 KB]" else body
        }
    }
}
