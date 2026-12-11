@file:OptIn(androidx.benchmark.macro.ExperimentalMetricApi::class)

package dev.bookq.reader.baselineprofile

import android.content.Intent
import androidx.benchmark.macro.FrameTimingMetric
import androidx.benchmark.macro.MacrobenchmarkScope
import androidx.benchmark.macro.StartupMode
import androidx.benchmark.macro.StartupTimingMetric
import androidx.benchmark.macro.junit4.MacrobenchmarkRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.BySelector
import androidx.test.uiautomator.Until
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Track U (#723) black-box reader benchmark.
 *
 * Unlike ReaderBenchmark this class is framework-agnostic: it launches the
 * launcher activity of `-e targetPackage <pkg>` and drives only screen
 * coordinates plus cross-framework accessibility markers (`pocGrid` /
 * `pocReader`). The shipping Android client keeps its richer resource-id
 * path as a fallback so the same class can measure the baseline.
 */
@RunWith(AndroidJUnit4::class)
class PocBlackBoxBenchmark {

    @get:Rule
    val benchmarkRule = MacrobenchmarkRule()

    @Test
    fun coldStartup() = benchmarkRule.measureRepeated(
        packageName = targetPackage(),
        metrics = listOf(StartupTimingMetric()),
        compilationMode = compilationMode(),
        startupMode = StartupMode.COLD,
        iterations = 10,
        setupBlock = { pressHome() },
    ) {
        startActivityAndWait(pocLaunchIntent(serverUrl(), openReader = false))
        if (!waitForGrid(30_000)) error("grid marker never appeared")
    }

    @Test
    fun tapTurn() = benchmarkRule.measureRepeated(
        packageName = targetPackage(),
        metrics = listOf(FrameTimingMetric()),
        compilationMode = compilationMode(),
        startupMode = StartupMode.HOT,
        iterations = 10,
        setupBlock = {
            launchPocReader()
        },
    ) {
        val tapX = if (pocTapDir > 0) device.displayWidth * 15 / 100 else device.displayWidth * 85 / 100
        device.executeShellCommand("input tap $tapX ${device.displayHeight / 2}")
        pocTapDir = -pocTapDir
        // UIAutomator idle can return before a Compose coroutine starts the
        // animated page turn; keep the measurement window open through it.
        android.os.SystemClock.sleep(1000)
        device.waitForIdle(450)
    }

    @Test
    fun swipeTurn() = benchmarkRule.measureRepeated(
        packageName = targetPackage(),
        metrics = listOf(FrameTimingMetric()),
        compilationMode = compilationMode(),
        startupMode = StartupMode.HOT,
        iterations = 10,
        setupBlock = {
            launchPocReader()
        },
    ) {
        if (pocSwipeDir > 0) {
            device.swipe(
                device.displayWidth * 80 / 100, device.displayHeight / 2,
                device.displayWidth * 15 / 100, device.displayHeight / 2, 24,
            )
        } else {
            device.swipe(
                device.displayWidth * 15 / 100, device.displayHeight / 2,
                device.displayWidth * 80 / 100, device.displayHeight / 2, 24,
            )
        }
        pocSwipeDir = -pocSwipeDir
        device.waitForIdle(650)
    }

    private fun MacrobenchmarkScope.launchPocReader() {
        pressHome()
        startActivityAndWait(pocLaunchIntent(serverUrl(), openReader = true))
        if (targetPackage() == PACKAGE_NAME) {
            // The shipping app has no PoC deep-link hook; enter through the
            // real browse surface exactly as ReaderBenchmark does.
            reachReader()
        }
        if (!waitForReader(35_000)) error("reader marker never appeared")
        device.waitForIdle(1_000)
    }

    private fun MacrobenchmarkScope.waitForGrid(timeoutMs: Long): Boolean {
        val pkg = targetPackage()
        if (pkg == PACKAGE_NAME) {
            return device.wait(Until.hasObject(By.res("browseGrid").pkg(pkg)), timeoutMs) == true
        }
        return waitForMarker(pkg, "pocGrid", timeoutMs)
    }

    private fun MacrobenchmarkScope.waitForReader(timeoutMs: Long): Boolean {
        val pkg = targetPackage()
        if (pkg == PACKAGE_NAME) {
            return device.wait(Until.hasObject(By.res("readerPager").pkg(pkg)), timeoutMs) == true
        }
        return waitForMarker(pkg, "pocReader", timeoutMs)
    }

    private fun MacrobenchmarkScope.waitForMarker(
        pkg: String,
        marker: String,
        timeoutMs: Long,
    ): Boolean {
        val deadline = android.os.SystemClock.uptimeMillis() + timeoutMs
        while (android.os.SystemClock.uptimeMillis() < deadline) {
            if (device.hasObject(By.descContains(marker).pkg(pkg)) ||
                device.hasObject(By.textContains(marker).pkg(pkg))) {
                return true
            }
            android.os.SystemClock.sleep(250)
        }
        return false
    }

    private fun pocLaunchIntent(url: String, openReader: Boolean): Intent =
        Intent(Intent.ACTION_MAIN).apply {
            addCategory(Intent.CATEGORY_LAUNCHER)
            setClassName(targetPackage(), targetPackage() + ".MainActivity")
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("serverURL", url)
            putExtra("pocStartReader", openReader)
        }
}

private var pocTapDir = 1
private var pocSwipeDir = 1

private fun targetPackage(): String = InstrumentationRegistry.getArguments()
    .getString("targetPackage")
    ?: error("-e targetPackage <package> is required")
