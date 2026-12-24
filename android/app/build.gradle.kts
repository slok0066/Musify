import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseKeystore = keystorePropertiesFile.exists()
if (hasReleaseKeystore) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

android {
    namespace = "com.slok0066.musify"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.slok0066.musify"
        // Musify targets Android 5.0 (API 21) through Android 16 (API 36).
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // NOTE: ABI restriction is deliberately NOT expressed as
        // `ndk.abiFilters` here. Flutter's Gradle plugin rewrites those filters
        // during apply(), and AGP flatly rejects `ndk.abiFilters` existing at
        // the same time as `splits.abi`:
        //   "Conflicting configuration : 'armeabi-v7a,arm64-v8a' in ndk
        //    abiFilters cannot be present when splits abi filters are set"
        // which breaks `--split-per-abi`. The ARM-only rule is enforced one
        // step later instead — see the `packaging` block below.
    }

    // ARM64-v8a only: no ARMv7 support and no x86/x86_64 emulation payload.
    // Plugins (SoLoud, jni, masko) ship prebuilt libs for several ABIs; strip
    // everything that is not arm64 so the APK contains exactly one ABI.
    //
    // Packaging filters run *after* variant configuration, so unlike
    // `ndk.abiFilters` they cannot be reset by the Flutter plugin and cannot
    // conflict with `splits.abi`.
    packaging {
        jniLibs {
            excludes += listOf(
                "lib/armeabi-v7a/**",
                "lib/x86/**",
                "lib/x86_64/**",
            )
        }
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                enableV1Signing = true
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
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

dependencies {
    implementation("androidx.media3:media3-common:1.9.2")
    implementation("androidx.media3:media3-exoplayer:1.9.2")
}
