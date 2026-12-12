import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import java.util.Properties

plugins {
    alias(libs.plugins.androidApplication)
    alias(libs.plugins.composeCompiler)
    alias(libs.plugins.composeMultiplatform)
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
    }
}

android {
    namespace = "dev.bookq.poccmp"
    compileSdk {
        version = release(37) { minorApiLevel = 1 }
    }
    defaultConfig {
        applicationId = "dev.bookq.poccmp"
        minSdk = 35
        targetSdk = 37
        versionCode = 1
        versionName = "1.0"
        // Cloudflare Access service token (#728): 端末ホーム画面からの起動でも
        // header が付くよう compile-time に焼き込む。値は local.properties の
        // cfAccessClientId / cfAccessClientSecret か同名の環境変数から —
        // いずれも commit しない (.env の CLOUDFLARE_ACCESS_CLIENT_ID/SECRET と同値)。
        val localProps = Properties().apply {
            val f = rootProject.file("local.properties")
            if (f.exists()) f.inputStream().use(::load)
        }
        fun cfg(key: String): String =
            System.getenv(key) ?: localProps.getProperty(key) ?: ""
        buildConfigField("String", "CF_ACCESS_CLIENT_ID", "\"${cfg("cfAccessClientId")}\"")
        buildConfigField("String", "CF_ACCESS_CLIENT_SECRET", "\"${cfg("cfAccessClientSecret")}\"")
    }
    buildFeatures {
        buildConfig = true
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            signingConfig = signingConfigs.getByName("debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation(project(":shared"))
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.core.ktx)
}
