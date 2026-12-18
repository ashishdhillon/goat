import com.android.build.gradle.LibraryExtension
import org.gradle.api.JavaVersion
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.tasks.KotlinCompile

plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.android.library) apply false
    alias(libs.plugins.kotlin.android) apply false
    alias(libs.plugins.kotlin.compose) apply false
}

// Mirror native/android/libs/build.gradle.kts shared SDK/NDK defaults so
// -PgoatIncludeSharedNativeLibs=true configures included M2-A library modules
// cleanly without modifying standalone native/android/libs builds.
val goatSharedCompileSdk = 36
val goatSharedMinSdk = 24
val goatSharedTargetSdk = 36
val goatSharedNdkVersion = "27.1.12297006"

extra["compileSdkVersion"] = goatSharedCompileSdk
extra["minSdkVersion"] = goatSharedMinSdk
extra["targetSdkVersion"] = goatSharedTargetSdk
extra["ndkVersion"] = goatSharedNdkVersion

subprojects {
    plugins.withId("com.android.library") {
        extensions.configure<LibraryExtension> {
            compileSdk = goatSharedCompileSdk
            defaultConfig {
                minSdk = goatSharedMinSdk
            }
            compileOptions {
                sourceCompatibility = JavaVersion.VERSION_17
                targetCompatibility = JavaVersion.VERSION_17
            }
            testOptions {
                targetSdk = goatSharedTargetSdk
                unitTests.isIncludeAndroidResources = true
            }
        }
    }

    tasks.withType<KotlinCompile>().configureEach {
        compilerOptions {
            jvmTarget.set(JvmTarget.JVM_17)
        }
    }
}
