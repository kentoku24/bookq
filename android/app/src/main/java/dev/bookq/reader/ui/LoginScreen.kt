package dev.bookq.reader.ui

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import androidx.activity.ComponentActivity
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.browser.auth.AuthTabIntent
import androidx.browser.customtabs.CustomTabsClient
import androidx.browser.customtabs.CustomTabsIntent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.bookq.reader.AppGraph
import dev.bookq.reader.R
import dev.bookq.reader.ServerUrls
import dev.bookq.reader.trace.BookqTrace
import kotlinx.coroutines.launch

/**
 * RFC 8252 login over verified HTTPS App Links. Auth Tab receives the
 * canonical `/auth/native-callback` redirect in-process after Digital Asset
 * Links verification; non-Auth-Tab browsers get a plain Custom Tab with
 * external-handler redirects enabled, which can only be a best-effort
 * fallback for hosts represented by the manifest.
 */
private val AUTH_TAB_BROWSER_CANDIDATES = listOf(
    "com.android.chrome",
    "com.chrome.beta",
    "com.chrome.dev",
    "com.chrome.canary",
    "com.microsoft.emmx",
    "com.microsoft.emmx.beta",
    "com.microsoft.emmx.dev",
    "com.microsoft.emmx.canary",
    "com.brave.browser",
    "com.brave.browser_beta",
    "com.brave.browser_nightly",
    "org.mozilla.firefox",
    "org.mozilla.firefox_beta",
    "org.mozilla.fenix",
    "com.sec.android.app.sbrowser",
    "com.sec.android.app.sbrowser.beta",
)

@Composable
fun LoginScreen(graph: AppGraph) {
    val scope = rememberCoroutineScope()
    val activity = LocalActivity.current as? ComponentActivity
    val snackbar = remember { SnackbarHostState() }
    var busy by remember { mutableStateOf(false) }

    val loginError by graph.loginError.collectAsStateWithLifecycle()
    val cancelMsg = stringResource(R.string.login_cancelled)
    val noBrowserMsg = stringResource(R.string.login_no_browser)
    val verificationMsg = stringResource(R.string.login_verification_failed)

    // Auth Tab result → exchange the returned callback URI.
    val launcher = rememberLauncherForActivityResult(
        AuthTabIntent.AuthenticateUserResultContract(),
    ) { result ->
        busy = false
        when {
            result.resultCode == AuthTabIntent.RESULT_OK && result.resultUri != null ->
                graph.completeLogin(result.resultUri.toString())
            result.resultCode == AuthTabIntent.RESULT_CANCELED ->
                scope.launch {
                    // Auth-Tab-unsupported browsers degrade to a plain tab:
                    // the deep-link may still complete the login via
                    // AuthCallbackActivity — don't cry cancel then.
                    kotlinx.coroutines.delay(300)
                    if (graph.auth.user.value == null) {
                        snackbar.showSnackbar(cancelMsg)
                    }
                }
            result.resultCode == AuthTabIntent.RESULT_VERIFICATION_FAILED ||
                result.resultCode == AuthTabIntent.RESULT_VERIFICATION_TIMED_OUT ->
                scope.launch { snackbar.showSnackbar(verificationMsg) }
            else ->
                // Never render resultUri here: callback URIs carry the
                // one-time code and must not land in Snackbar/log/history.
                scope.launch { snackbar.showSnackbar(cancelMsg) }
        }
    }

    LaunchedEffect(loginError) {
        loginError?.let {
            snackbar.showSnackbar(it)
            graph.consumeLoginError()
        }
    }

    // Backing out of a Custom-Tab fallback delivers no result at all —
    // clear the spinner when the activity resumes without one.
    LifecycleResumeEffect(Unit) {
        busy = false
        onPauseOrDispose { }
    }

    fun launchLogin() {
        val base = ServerUrls.parse(graph.settings.serverUrl.value) ?: return
        val act = activity ?: return
        busy = true
        scope.launch {
            val pending = try {
                graph.auth.beginLogin(base)
            } catch (e: Exception) {
                busy = false
                snackbar.showSnackbar(e.message ?: cancelMsg)
                return@launch
            }
            val uri = Uri.parse(pending.authorizeUrl)
            // Never leave this as an implicit VIEW: an installed WebAPK for
            // the same HTTPS domain can win resolution (CP08-J1 had one for
            // bookq itself), bypassing the browser's Auth Tab machinery.
            // Enumerate VIEW handlers only to confirm candidate browsers can
            // handle this URL. Do not trust self-declared Auth Tab support
            // from arbitrary handlers: an installed non-browser could win
            // selection and render a phishing page. Unlisted browsers remain
            // usable through AndroidX's default-VIEW-handler priority.
            val viewHandlerPackages = act.packageManager.queryIntentActivities(
                Intent(Intent.ACTION_VIEW, uri),
                PackageManager.ResolveInfoFlags.of(PackageManager.MATCH_ALL.toLong()),
            ).map { it.activityInfo.packageName }.distinct()
            val authTabPackage = AUTH_TAB_BROWSER_CANDIDATES.firstOrNull { pkg ->
                pkg in viewHandlerPackages && CustomTabsClient.isAuthTabSupported(act, pkg)
            }
            val customTabsPackage = authTabPackage
                ?: CustomTabsClient.getPackageName(act, AUTH_TAB_BROWSER_CANDIDATES, false)
            if (customTabsPackage == null) {
                busy = false
                snackbar.showSnackbar(noBrowserMsg)
                return@launch
            }
            fun launchCustomTab() {
                // External-handler redirects let a verified App Link
                // leave the tab on browsers that honor that contract;
                // it is best-effort because arbitrary self-hosted hosts
                // cannot be represented in the release manifest.
                val customTab = CustomTabsIntent.Builder()
                    .setSendToExternalDefaultHandlerEnabled(true)
                    .build()
                customTab.intent.setPackage(customTabsPackage)
                customTab.launchUrl(act, uri)
            }
            try {
                if (authTabPackage != null) {
                    val authTab = AuthTabIntent.Builder().build()
                    authTab.intent.setPackage(authTabPackage)
                    try {
                        authTab.launch(
                            launcher,
                            uri,
                            pending.redirectHost,
                            pending.redirectPath,
                        )
                    } catch (e: Exception) {
                        launchCustomTab()
                    }
                } else {
                    launchCustomTab()
                }
            } catch (e: Exception) {
                busy = false
                snackbar.showSnackbar(noBrowserMsg)
            }
        }
    }

    Scaffold(snackbarHost = { SnackbarHost(snackbar) }) { padding ->
        Column(
            modifier = Modifier.fillMaxSize().padding(padding).padding(24.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center,
        ) {
            Text(
                stringResource(R.string.login_title),
                style = MaterialTheme.typography.displaySmall,
            )
            Spacer(Modifier.height(32.dp))
            Button(
                enabled = !busy,
                onClick = { BookqTrace.section(BookqTrace.BOOT) { launchLogin() } },
                modifier = Modifier.widthIn(max = 280.dp).fillMaxWidth(),
            ) {
                if (busy) {
                    CircularProgressIndicator(
                        Modifier.size(18.dp),
                        color = MaterialTheme.colorScheme.onPrimary,
                        strokeWidth = 2.dp,
                    )
                    Spacer(Modifier.height(0.dp))
                }
                Text(stringResource(R.string.login_google))
            }
        }
    }
}
