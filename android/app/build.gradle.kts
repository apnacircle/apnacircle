plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Firebase (v0.3): apply the google-services plugin ONLY when
// google-services.json exists in this folder. It is gitignored —
// it exists on machines where the console project was set up, and
// is injected as a CI secret on the GitHub runner. Without the
// file the app builds fine and runs in local demo mode.
// v0.6.44 rename: the CI secret may still hold the pre-rename
// config (only com.apnacircle.app); ensure the com.gigblow.circle
// client exists before the plugin reads the file. No-op once the
// secret is updated.
val gsFile = file("google-services.json")
if (gsFile.exists()) {
    val gsText = gsFile.readText()
    if (!gsText.contains("com.gigblow.circle")) {
        val root = groovy.json.JsonSlurper().parseText(gsText)
            as MutableMap<String, Any?>
        val clients = root["client"] as MutableList<Any?>
        if (clients.isNotEmpty()) {
            val copy = groovy.json.JsonSlurper().parseText(
                groovy.json.JsonOutput.toJson(clients[0])
            ) as MutableMap<String, Any?>
            val clientInfo = copy["client_info"] as MutableMap<String, Any?>
            clientInfo["mobilesdk_app_id"] =
                "1:685026091550:android:e5c90cd1237c6b3792040f"
            (clientInfo["android_client_info"] as MutableMap<String, Any?>)["package_name"] =
                "com.gigblow.circle"
            clients.add(copy)
            gsFile.writeText(
                groovy.json.JsonOutput.prettyPrint(
                    groovy.json.JsonOutput.toJson(root)
                )
            )
        }
    }
    apply(plugin = "com.google.gms.google-services")
}

android {
    namespace = "com.gigblow.circle"
    // compileSdk 36 (raised from 35 in v0.6.25, 27 Nov 2026):
    // the v0.6.23 media packages pulled androidx.core 1.18.0 /
    // activity 1.12.4, whose AAR metadata REQUIRES compileSdk
    // >= 36 — CI run #376 failed at :app:checkReleaseAarMetadata
    // on 35. The workflow installs the android-36 platform
    // explicitly (see build-apk.yml), so the runner always has it.
    compileSdk = 36
    // NDK 27.0.12077973 = AGP 8.9.1 default.
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // Run #204 fix (24 Nov 2026): flutter_local_notifications
        // (v0.6.10) needs core library desugaring — without this the
        // release build fails at :app:checkReleaseAarMetadata.
        isCoreLibraryDesugaringEnabled = true
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "com.gigblow.circle"
        // minSdk 24 = Android 7.0 (raised from 21 on 22 Nov 2026).
        // Flutter 3.35's Gradle plugin FAILS the build when minSdk < 23
        // and warns below 24, so Android 5.0/6.0 are no longer supported.
        minSdk = 24
        targetSdk = 35
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // AndroidManifest.xml uses ${applicationName}; Flutter's plugin
        // only injects it when defaultConfig does NOT override
        // manifestPlaceholders, so define it here or the manifest
        // merger fails (Run #7, 22 Nov 2026).
        manifestPlaceholders["applicationName"] =
            "io.flutter.app.FlutterApplication"
    }

    signingConfigs {
        // Release signing is configured on the build machine:
        // create a keystore with keytool, put its path/passwords in
        // android/key.properties (NEVER commit it). See README.
        create("release") {
            keyAlias = "apnacircle"
        }
    }

    buildTypes {
        release {
            // v0.6.43 (6 Dec 2026): CI signs the release with the
            // dedicated upload keystore when its path/passwords
            // are in the environment (GIGBLOW_CIRCLE_KEYSTORE_PATH,
            // GIGBLOW_CIRCLE_KEYSTORE_PASSWORD, GIGBLOW_CIRCLE_KEY_ALIAS,
            // GIGBLOW_CIRCLE_KEY_PASSWORD — set from GitHub secrets
            // in CI; see .github/workflows/build-apk.yml). Without
            // them the build falls back to the debug keys, exactly
            // as before — a debug-signed AAB is single-use on Play
            // (the runner generates a fresh debug key every run),
            // so the Play upload MUST use the keystore-signed AAB.
            // v0.6.44: accept the pre-rename APNACIRCLE_* env names
            // too — the CI workflow file could not be updated via
            // the GitHub integration (no workflows permission), so
            // the runner still exports the old names.
            val keystorePath = System.getenv("GIGBLOW_CIRCLE_KEYSTORE_PATH")
                ?: System.getenv("APNACIRCLE_KEYSTORE_PATH")
            val keystorePassword =
                System.getenv("GIGBLOW_CIRCLE_KEYSTORE_PASSWORD")
                    ?: System.getenv("APNACIRCLE_KEYSTORE_PASSWORD")
            val keyAlias = System.getenv("GIGBLOW_CIRCLE_KEY_ALIAS")
                ?: System.getenv("APNACIRCLE_KEY_ALIAS")
            val keyPassword = System.getenv("GIGBLOW_CIRCLE_KEY_PASSWORD")
                ?: System.getenv("APNACIRCLE_KEY_PASSWORD")
            if (keystorePath != null &&
                keystorePassword != null &&
                keyAlias != null &&
                keyPassword != null
            ) {
                signingConfigs.getByName("release").apply {
                    storeFile = file(keystorePath)
                    storePassword = keystorePassword
                    this.keyAlias = keyAlias
                    this.keyPassword = keyPassword
                }
                signingConfig = signingConfigs.getByName("release")
            } else {
                signingConfig = signingConfigs.getByName("debug")
            }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Keep in step with the Kotlin plugin version in settings.gradle.kts (2.1.0).
    implementation("org.jetbrains.kotlin:kotlin-stdlib:2.1.0")
    // Run #204 fix (24 Nov 2026): desugaring library required by
    // flutter_local_notifications (v0.6.10) — pairs with
    // isCoreLibraryDesugaringEnabled above. Run #215 proved 2.0.4
    // is NOT enough: the plugin needs 2.1.4 or above.
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
}
