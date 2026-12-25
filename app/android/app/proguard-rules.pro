# R8 rules for the release build (Flutter adds its own on top).

# Conscrypt's pre-Lollipop socket adapters reference platform classes that
# don't exist on minSdk 26; those paths are never reached.
-dontwarn com.android.org.conscrypt.SSLParametersImpl
-dontwarn org.apache.harmony.xnet.provider.jsse.SSLParametersImpl

# 不打扰模式: the privileged process is started by class name, outside R8's
# view (Shizuku UserService, `app_process … PrivilegedDisplayMain` over self-ADB),
# and talks to the app through a hand-written Binder and Parcel/Bundle protocol.
-keep class io.github.ccch1mneyyy.dsh_app.phone.background.** { *; }

# Independent Shizuku service and self-ADB/app_process command entry points.
-keep class io.github.ccch1mneyyy.dsh_app.phone.shell.** { *; }

# The one-attempt self-update UserService is loaded by Shizuku outside R8 references.
-keep class io.github.ccch1mneyyy.dsh_app.update.privileged.** { *; }

# Plugin-gated Root host app_process entrypoint (RootHostMain) is invoked by class name.
-keep class io.github.ccch1mneyyy.dsh_app.root.** { *; }

# ONNX JNI looks up exception/value classes and constructors by their original names.
# Without these, an inference error aborts the process instead of throwing OrtException.
-keep class ai.onnxruntime.** { *; }

# Bouncy Castle is only called directly (the ADB certificate in phone.background,
# libadb's pairing cipher) and no BC provider is registered, so R8 keeps what those
# reach. libadb-android looks Conscrypt up by name for TLS and pairing key export.
-dontwarn org.bouncycastle.**
-keep class org.conscrypt.** { *; }
-keep class io.github.muntashirakon.adb.** { *; }

# Skydive real-time visual/voice control: JNI callbacks, passthrough H.264 encoder,
# Shizuku reflection hooks, and libwebrtc classes reached across JNI boundaries.
-keep class io.github.ccch1mneyyy.dsh_app.phone.skydive.** { *; }
-keep class org.webrtc.** { *; }
-dontwarn org.webrtc.**

# Lite Agent native GGUF (llama.cpp JNI): native code looks the token
# callback up by name (GetMethodID "onToken"). R8 renamed it to y0.a
# in v1.8.2 and every generation failed with
# 'no non-static method "Ly0;.onToken(...)"'. Keep the whole JNI
# surface (entry points + callback) under its original names.
-keep class com.diganto.liteagent.** { *; }
-keep interface com.diganto.liteagent.** { *; }
-keepclassmembers class com.diganto.liteagent.** {
    native <methods>;
    void onToken(java.lang.String);
}
