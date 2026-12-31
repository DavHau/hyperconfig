// Phone adb (../../README.md). Platform APIs only, besides Kotlin's stdlib and the Java sources of
// SPAKE2 that ../package.nix puts into spake2/.
plugins {
    id("com.android.application")
}

android {
    namespace = "com.davhau.phoneadb"
    compileSdk = 36
    buildToolsVersion = "37.0.0"
    defaultConfig {
        applicationId = "com.davhau.phoneadb"
        // The foreground service type specialUse: API 34.
        minSdk = 34
        // Not 37: from there on the server's address needs a permission of its own while the phone is in the same
        // network as the server (ACCESS_LOCAL_NETWORK).
        targetSdk = 36
        versionCode = (project.findProperty("versionCode") as? String)?.toIntOrNull() ?: 1
        versionName = (project.findProperty("versionName") as? String) ?: "dev"
    }
    sourceSets["main"].java.srcDir("../spake2")
    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    lint {
        abortOnError = false
        checkReleaseBuilds = false
    }
    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }
}
