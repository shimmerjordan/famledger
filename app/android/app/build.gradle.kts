import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 固定的签名：scripts/signing.sh 放进来的（流水线里从 Secret 解出来），不入库。没有它就退回本机的 debug 密钥：
// 编得出来、装得上，但和发布的包签名不一样，两边互相盖不了。
val signing = rootProject.file("key.properties").takeIf { it.exists() }?.let { file ->
    Properties().apply { file.inputStream().use(::load) }
}

android {
    namespace = "com.famledger.app"
    compileSdk = maxOf(flutter.compileSdkVersion, 36)
    ndkVersion = "27.0.12077973" // 各个插件要的都是它

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
        // flutter_local_notifications 需要 java.time 的脱糖支持
        isCoreLibraryDesugaringEnabled = true
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        applicationId = "com.famledger.app"
        // flutter_secure_storage 10.x 要求 23；通知监听 + RemoteInput 的 API 在 24 上才齐
        minSdk = maxOf(flutter.minSdkVersion, 24)
        // 安卓 16。升到 37（安卓 17）之前先补一件事：连家里局域网上的服务器要在运行时申请 ACCESS_LOCAL_NETWORK，
        // 不申请就连不上。https://developer.android.com/about/versions/17/behavior-changes-17
        targetSdk = maxOf(flutter.targetSdkVersion, 36)
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildFeatures {
        // 原生侧用 BuildConfig.DEBUG 守住调试钩子（adb 端到端广播、com.android.shell 放行）
        buildConfig = true
    }

    signingConfigs {
        if (signing != null) {
            create("release") {
                storeFile = rootProject.file(signing.getProperty("storeFile"))
                storePassword = signing.getProperty("storePassword")
                keyAlias = signing.getProperty("keyAlias")
                keyPassword = signing.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // 在线更新装 APK 要用 FileProvider（update/UpdatePlugin.kt）；显式声明，
    // 不赌哪个插件把它传递进来。
    implementation("androidx.core:core:1.13.1")
    // 纯 Kotlin 辅助类（TxIndex、Notices）的 JVM 单测：./gradlew :app:testDebugUnitTest
    testImplementation("junit:junit:4.13.2")
}
