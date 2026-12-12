// Voice Unlock: the phone side of ../../ (the voice gateway). Platform APIs
// only (BiometricPrompt, Android Keystore, PebbleKit's classic intents,
// UnifiedPush by hand): no library besides Kotlin's stdlib.
plugins {
    id("com.android.application")
}

android {
    namespace = "com.davhau.voiceunlock"
    compileSdk = 36
    buildToolsVersion = "37.0.0"
    defaultConfig {
        applicationId = "com.davhau.voiceunlock"
        // PURPOSE_AGREE_KEY (the push key in the Keystore): API 31.
        minSdk = 31
        targetSdk = 36
        versionCode = (project.findProperty("versionCode") as? String)?.toIntOrNull() ?: 1
        versionName = (project.findProperty("versionName") as? String) ?: "1.0-dev"
        buildConfigField("String", "GATEWAY_URL",
            "\"${project.findProperty("gatewayUrl") ?: "https://voice.davhau.com"}\"")
        buildConfigField("String", "PEBBLE_UUID",
            "\"${project.findProperty("pebbleUuid") ?: "66ca45cd-3555-4eda-b8f9-284c301d255b"}\"")
    }
    buildFeatures {
        buildConfig = true
    }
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

