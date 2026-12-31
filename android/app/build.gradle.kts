plugins { id("com.android.application") }

val releaseBuild = System.getenv("BAYMAC_RELEASE_BUILD")?.toIntOrNull()
val keystore: String? = System.getenv("BAYMAC_ANDROID_KEYSTORE")

android {
    namespace = "io.github.rabeehta.baymac"
    compileSdk = 36
    defaultConfig {
        applicationId = "io.github.rabeehta.baymac"
        minSdk = 30
        targetSdk = 36
        versionCode = releaseBuild ?: 1
        versionName = "0.1.0"
        ndk { abiFilters += "arm64-v8a" }
    }
    signingConfigs {
        if (keystore != null) create("release") {
            storeFile = file(keystore)
            storePassword = System.getenv("BAYMAC_ANDROID_KEYSTORE_PASSWORD")
            keyAlias = "baymac"
            keyPassword = System.getenv("BAYMAC_ANDROID_KEYSTORE_PASSWORD")
        }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
            if (keystore != null) signingConfig = signingConfigs.getByName("release")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    // cloudflared is a program, not a library: Android must unpack it so Baymac can run it.
    packaging { jniLibs { useLegacyPackaging = true } }
}
