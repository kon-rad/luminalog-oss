plugins {
    id("com.android.application") version "8.9.2"
    id("org.jetbrains.kotlin.android") version "2.1.21"
    id("org.jetbrains.kotlin.plugin.compose") version "2.1.21"
    id("com.google.gms.google-services") version "4.4.2" apply false
}

if (file("src/release/google-services.json").isFile) {
    apply(plugin = "com.google.gms.google-services")
    tasks.matching { it.name == "processDebugGoogleServices" }.configureEach { enabled = false }
}

android {
    namespace = "com.konradgnat.argo"
    compileSdk = 35
    defaultConfig {
        applicationId = "com.konradgnat.argo"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "0.1"
    }
    buildTypes { debug { applicationIdSuffix = ".sandbox" } }
    buildFeatures { compose = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
kotlin { compilerOptions { jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17) } }

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.05.01"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.9.0")
    implementation("com.google.firebase:firebase-auth:23.2.1")
    releaseImplementation("androidx.credentials:credentials:1.5.0")
    releaseImplementation("androidx.credentials:credentials-play-services-auth:1.5.0")
    releaseImplementation("com.google.android.libraries.identity.googleid:googleid:1.1.1")
    testImplementation("junit:junit:4.13.2")
}
