import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.madreesdigipro.pakdm"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.madreesdigipro.pakdm"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["appName"] = "Pak Download Manager"
    }

    val keystorePropertiesFile = rootProject.file("key.properties")
    val keystoreProperties = Properties()
    if (keystorePropertiesFile.exists()) {
        keystoreProperties.load(FileInputStream(keystorePropertiesFile))
    }

    signingConfigs {
        create("release") {
            if (keystorePropertiesFile.exists()) {
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
            }
        }
    }

    buildTypes {
        getByName("debug") {
            // Side-by-side debug package so wireless ADB debugging never
            // overwrites or mutates installed production user data.
            applicationIdSuffix = ".debug"
            versionNameSuffix = "-debug"
            manifestPlaceholders["appName"] = "PakDM Debug"
        }
        getByName("release") {
            isMinifyEnabled = false
            isShrinkResources = false
            signingConfig = if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                // Fail loudly on release tasks when production signing config
                // is absent so a debug-signed APK can never be distributed.
                null
            }
        }
        maybeCreate("profile").apply {
            // Side-by-side local profile package for isolated performance
            // benchmarking — never collides with production or debug data.
            initWith(getByName("release"))
            applicationIdSuffix = ".profile"
            versionNameSuffix = "-profile"
            manifestPlaceholders["appName"] = "PakDM Profile"
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    packaging {
        jniLibs {
            // Opt-in benchmark switch (PAKDM_COMPRESS_NATIVE=true or -PpakdmCompressNative=true);
            // default remains false until physical device measurements prove zero regression.
            useLegacyPackaging =
                (providers.environmentVariable("PAKDM_COMPRESS_NATIVE").orNull == "true" ||
                    project.findProperty("pakdmCompressNative")?.toString() == "true")
        }
    }

    sourceSets {
        getByName("main").jniLibs.setSrcDirs(emptyList<String>())
        getByName("release").jniLibs.srcDir("src/main/jniLibs")
        getByName("profile").jniLibs.srcDir("../../build/profile-jni")
        getByName("debug").jniLibs.srcDir("../../build/debug-jni")
    }
}

gradle.taskGraph.whenReady {
    val isReleaseTask = allTasks.any { t ->
        val n = t.name.lowercase()
        (n.contains("assemblerelease") || n.contains("bundlerelease"))
    }
    val keystoreFile = rootProject.file("key.properties")
    if (isReleaseTask && !keystoreFile.exists()) {
        throw org.gradle.api.GradleException(
            "Production android/key.properties is required for release builds to preserve signing continuity."
        )
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
