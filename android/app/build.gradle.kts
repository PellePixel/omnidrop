import java.io.File

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "se.omnidrop.omnidrop"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "se.omnidrop.omnidrop"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // A fixed key so updates install over the previous version. CI gets it
    // from secrets (OMNIDROP_KEYSTORE*), local builds from
    // ~/Projects/omnidrop-keys. Without either, the debug key is used (then
    // updates can't install over a build signed with another key).
    val keystore = System.getenv("OMNIDROP_KEYSTORE")?.let { File(it) }
        ?: File(System.getProperty("user.home"), "Projects/omnidrop-keys/android.jks")
    val keystorePassword = System.getenv("OMNIDROP_KEYSTORE_PASSWORD")
        ?: File(keystore.parentFile, "android-password.txt").takeIf { it.exists() }?.readText()?.trim()
    val hasKey = keystore.exists() && !keystorePassword.isNullOrEmpty()

    signingConfigs {
        if (hasKey) {
            create("omnidrop") {
                storeFile = keystore
                storePassword = keystorePassword
                keyAlias = "omnidrop"
                keyPassword = keystorePassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (hasKey) "omnidrop" else "debug")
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
    implementation("androidx.core:core:1.13.1") // FileProvider for updates
    implementation("androidx.biometric:biometric:1.1.0") // fingerprint
    implementation("androidx.fragment:fragment-ktx:1.8.5")
    // Google's document scanner (camera → straightened PDF), via Play services
    implementation("com.google.android.gms:play-services-mlkit-document-scanner:16.0.0-beta1")
}
