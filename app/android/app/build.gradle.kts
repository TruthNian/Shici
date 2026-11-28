import java.util.Properties
import java.io.FileInputStream
plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}
val signingProperties = Properties()
val signingFile = rootProject.file("key.properties")
val qaBuild = System.getenv("SHICI_QA_BUILD") == "true"
if (signingFile.exists()) signingProperties.load(FileInputStream(signingFile))
android {
    namespace = "dev.shici.shici"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    defaultConfig {
        applicationId = if (qaBuild) "dev.shici.opensource.qa" else "dev.shici.opensource"
        manifestPlaceholders["shiciLabel"] = if (qaBuild) "拾词开源验证" else "拾词开源版"
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }
    if (signingFile.isFile) {
        signingConfigs {
            create("release") {
                keyAlias = signingProperties.getProperty("keyAlias")
                keyPassword = signingProperties.getProperty("keyPassword")
                storeFile = file(signingProperties.getProperty("storeFile"))
                storePassword = signingProperties.getProperty("storePassword")
            }
        }
        buildTypes { release { signingConfig = signingConfigs.getByName("release") } }
    }
}
kotlin { compilerOptions { jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17 } }
flutter { source = "../.." }
