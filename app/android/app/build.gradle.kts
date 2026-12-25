plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.diganto.liteagent"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }


    defaultConfig {
        // Lite Agent installs alongside DSH Go: own package, own name.
        applicationId = "com.diganto.liteagent"
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    packaging {
        // PRoot binaries ship as jniLibs and must be extracted to
        // nativeLibraryDir so they can be exec'd as child processes.
        jniLibs {
            useLegacyPackaging = true
        }
    }

    buildTypes {
        release {
            // Sideload build: debug signing so the APK installs without a
            // release keystore. Not a Play Store build.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

dependencies {
    // Shizuku phone control (shell uid, no root). Accessed by
    // reflection in ShizukuBridge.kt; the provider entry in the
    // manifest is what Shizuku actually talks to.
    implementation("dev.rikka.shizuku:api:13.1.5")
    implementation("dev.rikka.shizuku:provider:13.1.5")
}

flutter {
    source = "../.."
}
