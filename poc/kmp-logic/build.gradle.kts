plugins {
    kotlin("multiplatform") version "2.4.21"
    kotlin("plugin.serialization") version "2.4.21"
}

// PoC (#723 Track L): same Kotlin version as android/gradle/libs.versions.toml.
// Reproduces the android/core reader page-composition closure as a KMP module:
// jvm (Android-equivalent), ios* (framework for Swift), macosArm64 (host-fast
// native verification — same ObjC export mechanics as iOS without a simulator).
kotlin {
    jvm()

    iosX64()
    iosArm64()
    iosSimulatorArm64()
    macosArm64()

    targets.withType<org.jetbrains.kotlin.gradle.plugin.mpp.KotlinNativeTarget>()
        .configureEach {
            binaries.framework {
                baseName = "BookqCoreKit"
            }
        }

    sourceSets {
        commonMain.dependencies {
            implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.12.0")
        }
        commonTest.dependencies {
            implementation(kotlin("test"))
        }
    }
}

// jvmTest mirrors the android/core practice: vectors live at <repo>/api/vectors.
tasks.withType<Test>().configureEach {
    useJUnitPlatform()
    environment("BOOKQ_VECTORS_DIR", rootDir.resolve("../../api/vectors").absolutePath)
}
