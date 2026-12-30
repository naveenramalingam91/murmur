plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "dev.murmur.app"
    compileSdk = 35

    defaultConfig {
        applicationId = "dev.murmur.app"
        minSdk = 29
        targetSdk = 35
        versionCode = (System.getenv("MURMUR_VERSION_CODE")?.toIntOrNull() ?: 1)
        versionName = (System.getenv("MURMUR_VERSION_NAME") ?: "0.1.0")

        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }
    }

    signingConfigs {
        val keystorePath = System.getenv("MURMUR_KEYSTORE_PATH")
        if (!keystorePath.isNullOrBlank()) {
            create("release") {
                storeFile = file(keystorePath)
                storePassword = System.getenv("MURMUR_KEYSTORE_PASSWORD") ?: ""
                keyAlias = System.getenv("MURMUR_KEY_ALIAS") ?: ""
                keyPassword = System.getenv("MURMUR_KEY_PASSWORD") ?: ""
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            signingConfigs.findByName("release")?.let {
                signingConfig = it
            }
        }
    }

    buildFeatures {
        compose = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.02.00"))
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.activity:activity-compose:1.10.0")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    // JNA required by UniFFI Kotlin bindings loading libmurmur_ffi.so
    implementation("net.java.dev.jna:jna:5.15.0@aar")
}
