plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.example.buzzing"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: 上架前必须改成正式包名（com.example.* 无法发布）
        applicationId = "com.example.buzzing"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: 上架前补正式签名（当前仍用 debug 签名）
            signingConfig = signingConfigs.getByName("debug")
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
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // 说明：com.google.android.play:core 已废弃（Play Core 拆分），保留是为了不改变现有行为，
    // 后续应改为 com.google.android.play:feature-delivery 或直接移除。
    implementation("com.google.android.play:core:1.10.3")
    // implementation("com.getui:gtsdk:3.3.12.0")  // 个推 SDK
    // implementation("com.getui:gtc:3.2.18.0")    // 个推核心组件
}
