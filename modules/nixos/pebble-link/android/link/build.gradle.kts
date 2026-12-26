// The remote link: a foreground service that keeps one outgoing mutual-TLS
// WebSocket to our server and runs its commands on libpebble3.
plugins {
    alias(libs.plugins.android.library)
}

android {
    namespace = "com.davhau.pebblelink"
    compileSdk = libs.versions.android.compileSdk.get().toInt()
    defaultConfig { minSdk = libs.versions.android.minSdk.get().toInt() }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    compilerOptions {
        optIn.addAll("kotlin.uuid.ExperimentalUuidApi", "kotlin.time.ExperimentalTime")
    }
}

dependencies {
    implementation(project(":libpebble3"))
    implementation(project(":util"))
    implementation(project(":pebble"))
    implementation(libs.coroutines)
    implementation(libs.serialization)
    implementation(libs.koin.core)
    implementation(libs.settings)
    implementation(libs.compose.ui)
    implementation(libs.androidx.core.ktx)
    implementation(libs.ktor.client.okhttp)
    testImplementation(libs.kotlin.test)
    testImplementation(libs.kotlin.test.junit)
}
