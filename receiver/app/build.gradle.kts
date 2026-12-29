import java.util.Properties

plugins { id("com.android.application") }

android {
    namespace = "com.etharic.photobridge"
    compileSdk = 35
    defaultConfig {
        applicationId = "com.etharic.photobridge"
        minSdk = 29
        targetSdk = 29 // Android 10 with requestLegacyExternalStorage: plain file moves into DCIM/Camera
        versionCode = 25
        versionName = "0.6.3"
    }
    // One permanent key, kept outside the repo; without it Android refuses updates and the received record would be lost.
    val key = Properties().apply { rootProject.file("local.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) } }
    if (key.containsKey("key.file")) signingConfigs.create("own") {
        storeFile = file(key.getProperty("key.file")); storePassword = key.getProperty("key.password")
        keyAlias = "photobridge"; keyPassword = key.getProperty("key.password")
    }
    buildTypes { configureEach { signingConfig = signingConfigs.findByName("own") ?: signingConfigs.getByName("debug") } }
    // Where the relay is. Known only to this PC and the two phones; builds without it cannot connect.
    buildFeatures { buildConfig = true }
    defaultConfig {
        buildConfigField("String", "RELAY_URL", "\"${key.getProperty("relay.url", "")}\"")
        buildConfigField("String", "RELAY_KEY", "\"${key.getProperty("relay.key", "")}\"")
    }
    sourceSets["main"].kotlin.directories.add("../shared")
    sourceSets["test"].kotlin.directories.add("../../tools")
    lint { disable += "ExpiredTargetSdkVersion" }
}

dependencies {
    implementation("com.google.zxing:core:3.6.0") // draws the pairing QR code; Android has no QR encoder
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303") // Android's own org.json is only a stub in PC tests
}
