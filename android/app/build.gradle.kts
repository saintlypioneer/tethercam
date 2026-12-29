import java.util.Properties

plugins { id("com.android.application") }

// The release key's location and passwords. Not in the repository; see release.sh.
val signing = Properties().apply {
    val file = rootProject.file("keystore.properties")
    if (file.exists()) file.inputStream().use { load(it) }
}

android {
    namespace = "dev.tethercam.android"
    compileSdk = 36
    defaultConfig {
        applicationId = "dev.tethercam.android"
        minSdk = 30
        targetSdk = 36
        versionCode = 1
        versionName = "1.0"
    }
    if (signing.isNotEmpty()) {
        signingConfigs.create("release") {
            storeFile = file(signing.getProperty("storeFile"))
            storePassword = signing.getProperty("storePassword")
            keyAlias = signing.getProperty("keyAlias")
            keyPassword = signing.getProperty("keyPassword")
        }
        buildTypes.getByName("release").signingConfig = signingConfigs.getByName("release")
    }
    // Encrypted with a Google key and only useful to Google Play.
    dependenciesInfo { includeInApk = false }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
