import java.util.Properties

plugins { id("com.android.application") }

// The sender for Android phones.
android {
    namespace = "com.etharic.photobridge.phone"
    compileSdk = 35
    defaultConfig {
        applicationId = "com.etharic.photobridge.phone"
        minSdk = 29
        targetSdk = 34
        versionCode = 1
        versionName = "0.1.0"
    }
    val key = Properties().apply { rootProject.file("local.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) } }
    if (key.containsKey("key.file")) signingConfigs.create("own") {
        storeFile = file(key.getProperty("key.file")); storePassword = key.getProperty("key.password")
        keyAlias = "photobridge"; keyPassword = key.getProperty("key.password")
    }
    buildTypes { configureEach { signingConfig = signingConfigs.findByName("own") ?: signingConfigs.getByName("debug") } }
    buildFeatures { buildConfig = true }
    sourceSets["main"].kotlin.directories.add("../shared")
    lint { disable += listOf("ExpiredTargetSdkVersion", "OldTargetApi", "BatteryLife") }
}
