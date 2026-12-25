package com.diganto.liteagent

import android.app.Activity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/// Native GGUF engine (llama.cpp JNI, PocketPal-style): model runs
/// in-process with mmap, no Ubuntu/PRoot. Channel lite_agent/llama,
/// token stream on lite_agent/llama_stream.
@androidx.annotation.Keep
object LlamaNative {
    /// Non-null when liblite_llama.so failed to load (real reason,
    /// shown in the GGUF test log instead of a silent crash).
    val loadError: String? = try {
        System.loadLibrary("lite_llama")
        null
    } catch (e: Throwable) {
        "${e.javaClass.simpleName}: ${e.message}"
    }

    // @Keep: JNI GetMethodID("onToken") diye khuje — R8 rename
    // korle generation fail (v1.8.2 bug). proguard-rules eo keep ache.
    @androidx.annotation.Keep
    interface TokenCallback {
        @androidx.annotation.Keep
        fun onToken(piece: String)
    }

    @androidx.annotation.Keep
    external fun nativeLoad(path: String, nCtx: Int, nThreads: Int): String
    @androidx.annotation.Keep
    external fun nativeUnload()
    @androidx.annotation.Keep
    external fun nativeIsLoaded(): Boolean
    @androidx.annotation.Keep
    external fun nativeLoadedPath(): String
    @androidx.annotation.Keep
    external fun nativeStop()
    @androidx.annotation.Keep
    external fun nativeGenerate(
        roles: Array<String>,
        contents: Array<String>,
        maxTokens: Int,
        temp: Float,
        topP: Float,
        topK: Int,
        repeatPenalty: Float,
        callback: TokenCallback,
    ): String
}

class LlamaHandler(private val activity: Activity) {
    // Load + generate are long native calls: one worker thread so
    // they never race each other, UI thread stays free.
    private val worker = Executors.newSingleThreadExecutor()
    @Volatile private var sink: EventChannel.EventSink? = null

    fun register(messenger: BinaryMessenger) {
        EventChannel(messenger, "lite_agent/llama_stream")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, events: EventChannel.EventSink?) {
                    sink = events
                }
                override fun onCancel(args: Any?) {
                    sink = null
                }
            })

        MethodChannel(messenger, "lite_agent/llama")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "ping" -> result.success(mapOf(
                        "ok" to (LlamaNative.loadError == null),
                        "error" to LlamaNative.loadError,
                        "cores" to Runtime.getRuntime().availableProcessors(),
                        "loaded" to runCatching { LlamaNative.nativeIsLoaded() }
                            .getOrDefault(false),
                        "loadedPath" to runCatching { LlamaNative.nativeLoadedPath() }
                            .getOrDefault(""),
                    ))
                    "load" -> {
                        val path = call.argument<String>("path") ?: ""
                        val ctx = call.argument<Int>("contextSize") ?: 2048
                        val threads = call.argument<Int>("threads") ?: 0
                        worker.execute {
                            val out = try {
                                if (LlamaNative.loadError != null) {
                                    "ERROR: native lib load hoy nai: " +
                                        LlamaNative.loadError
                                } else if (!File(path).exists()) {
                                    "ERROR: model file nai: $path"
                                } else {
                                    LlamaNative.nativeLoad(
                                        path, ctx.coerceIn(512, 8192),
                                        if (threads > 0) threads else autoThreads(),
                                    )
                                }
                            } catch (e: Throwable) {
                                "ERROR: native load exception: ${e.message}"
                            }
                            activity.runOnUiThread { result.success(out) }
                        }
                    }
                    "unload" -> worker.execute {
                        runCatching { LlamaNative.nativeUnload() }
                        activity.runOnUiThread { result.success(true) }
                    }
                    "stop" -> {
                        runCatching { LlamaNative.nativeStop() }
                        result.success(true)
                    }
                    "generate" -> {
                        val roles = (call.argument<List<String>>("roles")
                            ?: emptyList()).toTypedArray()
                        val contents = (call.argument<List<String>>("contents")
                            ?: emptyList()).toTypedArray()
                        val maxTokens = call.argument<Int>("maxTokens") ?: 1024
                        val temp = (call.argument<Double>("temp") ?: 0.7).toFloat()
                        val topP = (call.argument<Double>("topP") ?: 0.9).toFloat()
                        val topK = call.argument<Int>("topK") ?: 40
                        val repeat = (call.argument<Double>("repeatPenalty")
                            ?: 1.1).toFloat()
                        worker.execute {
                            val out = try {
                                if (LlamaNative.loadError != null) {
                                    "ERROR: native lib load hoy nai: " +
                                        LlamaNative.loadError
                                } else LlamaNative.nativeGenerate(
                                    roles, contents, maxTokens, temp, topP,
                                    topK, repeat,
                                    object : LlamaNative.TokenCallback {
                                        override fun onToken(piece: String) {
                                            activity.runOnUiThread {
                                                sink?.success(piece)
                                            }
                                        }
                                    },
                                )
                            } catch (e: Throwable) {
                                "ERROR: native generate exception: ${e.message}"
                            }
                            activity.runOnUiThread { result.success(out) }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /// Big cores only-ish: T616 is 2xA75 + 6xA55, 4 threads is the
    /// sweet spot; never use every core (UI/thermal).
    private fun autoThreads(): Int {
        val cores = Runtime.getRuntime().availableProcessors()
        return when {
            cores >= 8 -> 4
            cores >= 6 -> 4
            cores >= 4 -> 3
            else -> maxOf(1, cores - 1)
        }
    }
}
