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

    signingConfigs {
        // Persistent Lite Agent signing key (CI secret). Every build
        // MUST use the same key or Android refuses update-installs;
        // the ephemeral CI debug key changed every run.
        create("liteRelease") {
            val ksPath = System.getenv("LITE_KEYSTORE_PATH")
            if (!ksPath.isNullOrBlank()) {
                storeFile = file(ksPath)
                storePassword = System.getenv("LITE_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("LITE_KEY_ALIAS") ?: "lite-agent"
                keyPassword = System.getenv("LITE_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (System.getenv("LITE_KEYSTORE_PATH").isNullOrBlank()) {
                signingConfigs.getByName("debug")
            } else {
                signingConfigs.getByName("liteRelease")
            }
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
