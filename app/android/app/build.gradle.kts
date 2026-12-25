import java.util.Properties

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
        // Persistent Lite Agent signing key (CI secret, written to
        // android/key.properties by the workflow). Every build MUST
        // use the same key or Android refuses update-installs; the
        // ephemeral CI debug key changed every run. CI fails loudly
        // instead of silently falling back to debug signing.
        create("liteRelease") {
            val propsFile = rootProject.file("key.properties")
            if (propsFile.exists()) {
                val props = Properties()
                propsFile.inputStream().use { props.load(it) }
                storeFile = file(props.getProperty("storeFile"))
                storePassword = props.getProperty("storePassword")
                keyAlias = props.getProperty("keyAlias") ?: "lite-agent"
                keyPassword = props.getProperty("keyPassword")
            } else if (System.getenv("CI") == "true") {
                throw GradleException(
                    "key.properties missing in CI: persistent signing " +
                        "keystore was not decoded. Refusing debug signing."
                )
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (rootProject.file("key.properties").exists()) {
                signingConfigs.getByName("liteRelease")
            } else {
                signingConfigs.getByName("debug")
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
