package dev.bookq.data

import dev.bookq.core.api.AuthUser
import dev.bookq.core.api.BookqJson
import dev.bookq.core.api.TokenPair
import dev.bookq.core.api.TokenPairResponse
import dev.bookq.core.auth.JwtClaims
import dev.bookq.core.auth.Pkce
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.coroutines.executeAsync
import java.io.IOException
import java.security.MessageDigest

/**
 * Holds the native bearer token pair and runs the RFC 8252 PKCE login:
 * `GET /auth/login?client=native&code_challenge=…&redirect_mode=https`
 * → verified `https://<canonical>/auth/native-callback#code=…`
 * → `POST /api/v1/auth/token`. The ownership-less `bookq://auth` shape is
 * accepted only for a login persisted by a pre-upgrade app version.
 */
class AuthManager(
    private val store: TokenStore,
    private val pendingStore: PendingLoginStore,
    /** Client for the token exchange — must NOT carry the auth interceptor
     *  (the exchange is the Bearer bootstrap; no cookie mixing either). */
    private val exchangeClient: OkHttpClient,
    private val baseUrlProvider: () -> HttpUrl?,
    private val scope: CoroutineScope =
        CoroutineScope(SupervisorJob() + Dispatchers.IO),
    /** Application id whose signing statement must appear in native-config.
     *  AppGraph supplies the real package so debug-only assetlinks cannot
     *  send a release client into a browser flow that cannot complete. */
    private val nativePackageNameProvider: () -> String = { "dev.bookq.reader" },
) {

    /** Result of [beginLogin] — hand [authorizeUrl] to the browser and
     *  [redirectHost]/[redirectPath] to Auth Tab's verified HTTPS overload. */
    data class LoginRequest(
        val authorizeUrl: String,
        val state: String,
        val verifier: String,
        val redirectHost: String,
        val redirectPath: String,
    )

    sealed class AuthError(message: String) : Exception(message) {
        data object Cancelled : AuthError("ログインがキャンセルされました")
        data object NoToken : AuthError("認証トークンを取得できませんでした")
        data object MalformedCallback : AuthError("認証トークンを取得できませんでした")
        data object NoCode : AuthError("認証トークンを取得できませんでした")
        data object NoPendingLogin : AuthError("認証トークンを取得できませんでした")
        data object StateMismatch : AuthError("認証状態が一致しません (state)")
        data object NativeAuthUnavailable :
            AuthError("サーバーが HTTPS App Links ログインに対応していません。サーバーを更新してください")
        /** Internal control flow for an already-consumed duplicate browser
         *  callback; app-level callers ignore it rather than treating the
         *  successful first completion as a competing login. */
        data object DuplicateCallback : AuthError("duplicate auth callback")
        class Exchange(val status: Int) :
            AuthError("トークン交換に失敗しました (HTTP $status)")
        class Network(cause: Throwable) :
            AuthError("ネットワークエラー: ${cause.message}")
    }

    /** Bearer for the interceptor — thread-safe, readable off-coroutine. */
    @Volatile
    var token: String? = null
        private set

    private val _user = MutableStateFlow<AuthUser?>(null)
    val user: StateFlow<AuthUser?> = _user.asStateFlow()

    @Volatile
    private var refreshToken: String? = null

    /** Emitted once when the session is definitively dead: the refresh
     *  exchange was rejected (400/401) — the presented refresh is consumed
     *  server-side either way, so we also log out. Network failures during
     *  refresh do NOT emit (transient — the session may still be fine). */
    private val _sessionExpired = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
    val sessionExpired: SharedFlow<Unit> = _sessionExpired.asSharedFlow()

    /**
     * IO hop for keystore/file work. `scope.coroutineContext` itself
     * would reparent the block to the scope's supervisor (caller
     * cancellation could no longer reach it); dropping the Job keeps
     * the caller's structured concurrency while only borrowing the
     * dispatcher (IO in prod, the test scheduler under runTest).
     */
    private val ioContext = scope.coroutineContext.minusKey(Job)

    /** Restore the persisted pair at launch. */
    suspend fun restore() = withContext(ioContext) {
        val pair = store.load() ?: return@withContext
        token = pair.accessToken
        refreshToken = pair.refreshToken
        _user.value = JwtClaims.userFromAccessToken(pair.accessToken)
    }

    @Serializable
    private data class NativeAuthConfig(
        val https_redirect: Boolean = false,
        val callback_url: String? = null,
        val authorized_packages: List<String> = emptyList(),
    )

    /** Capability discovery for the updated server. Old servers answer 404
     *  and misconfigured servers answer `https_redirect=false`; both are a
     *  fail-fast upgrade/configuration error rather than a doomed browser
     *  round-trip. */
    private suspend fun nativeAuthConfig(base: HttpUrl): NativeAuthConfig {
        val url = base.withTrailingSlash().newBuilder()
            .addPathSegments("auth/native-config")
            .build()
        val request = Request.Builder().url(url).get().build()
        val resp = try {
            exchangeClient.newCall(request).executeAsync()
        } catch (e: IOException) {
            throw AuthError.Network(e)
        }
        resp.use {
            if (it.code != 200) throw AuthError.NativeAuthUnavailable
            return try {
                BookqJson.decodeFromString<NativeAuthConfig>(it.body.string())
            } catch (e: Exception) {
                throw AuthError.NativeAuthUnavailable
            }
        }
    }

    /**
     * Step 1 of RFC 8252: discover the canonical verified HTTPS callback,
     * build the authorize URL and persist the pending login so a process
     * death during the browser round-trip can still complete. The callback
     * URL is server-generated from configured BASE_URL; it is never derived
     * from the user-configured ingress alias.
     */
    suspend fun beginLogin(base: HttpUrl): LoginRequest {
        val config = nativeAuthConfig(base)
        val callback = config.callback_url?.toHttpUrlOrNull()
            ?: throw AuthError.NativeAuthUnavailable
        if (!config.https_redirect ||
            nativePackageNameProvider() !in config.authorized_packages ||
            callback.scheme != "https" ||
            callback.port != 443 ||
            callback.query != null ||
            !callback.encodedPath.endsWith(NATIVE_CALLBACK_SUFFIX)
        ) {
            throw AuthError.NativeAuthUnavailable
        }

        // OAuth transaction cookies are host-bound. If the user configured
        // an ingress alias (for example ts.net) while the server canonicalizes
        // OAuth to BASE_URL, the browser round-trip must START on the
        // canonical origin or `/auth/callback` will not receive the tx cookie.
        // Token exchange still uses the already-reachable configured base —
        // it is a Bearer/bootstrap POST without cookie affinity.
        val canonicalBase = callback.toString()
            .removeSuffix(NATIVE_CALLBACK_SUFFIX)
            .toHttpUrlOrNull()
            ?: throw AuthError.NativeAuthUnavailable
        val verifier = Pkce.makeVerifier()
        val state = Pkce.makeVerifier()
        val url = canonicalBase.withTrailingSlash().newBuilder()
            .addPathSegments("auth/login")
            .addQueryParameter("client", "native")
            .addQueryParameter("code_challenge", Pkce.challenge(verifier))
            .addQueryParameter("code_challenge_method", "S256")
            .addQueryParameter("state", state)
            .addQueryParameter("redirect_mode", "https")
            .build()
        withContext(ioContext) {
            pendingStore.save(
                PendingLogin(base.toString(), state, verifier, callback.toString()),
            )
        }
        return LoginRequest(
            authorizeUrl = url.toString(),
            state = state,
            verifier = verifier,
            redirectHost = callback.host,
            redirectPath = callback.encodedPath,
        )
    }

    // Auth Tab and a manifest deep-link can both deliver the same browser
    // redirect. Serialize callback consumption and remember the just-won
    // callback briefly so the duplicate is a no-op instead of racing the
    // server-side one-time code and surfacing a spurious failure.
    private val loginCompletionMutex = Mutex()
    private var completedCallbackKey: String? = null
    private var completedCallbackUser: AuthUser? = null
    private var completedCallbackAtMs: Long = 0

    /**
     * Step 2: consume the verified HTTPS callback (or the legacy custom
     * scheme for a pre-upgrade persisted login), verify the echoed state,
     * exchange the one-time code, persist the pair, and expose the user.
     */
    suspend fun completeLogin(callbackUri: String): AuthUser {
        val key = callbackKey(callbackUri)
        return loginCompletionMutex.withLock {
            val cached = completedCallbackUser
            if (completedCallbackKey == key && cached != null && _user.value == cached &&
                System.currentTimeMillis() - completedCallbackAtMs < DUPLICATE_CALLBACK_CACHE_MS
            ) {
                throw AuthError.DuplicateCallback
            }
            val user = doCompleteLogin(callbackUri)
            completedCallbackKey = key
            completedCallbackUser = user
            completedCallbackAtMs = System.currentTimeMillis()
            user
        }
    }

    private suspend fun doCompleteLogin(callbackUri: String): AuthUser {
        // java.net.URI — OkHttp HttpUrl only accepts http(s) schemes, so
        // it cannot parse the legacy `bookq://` custom-scheme callback.
        val uri = try {
            java.net.URI(callbackUri)
        } catch (e: java.net.URISyntaxException) {
            throw AuthError.MalformedCallback
        }
        val pending = withContext(ioContext) { pendingStore.load() }
            ?: throw AuthError.NoPendingLogin
        val params = when (uri.scheme) {
            CALLBACK_SCHEME -> {
                // A new-mode pending login must not silently downgrade to
                // the ownership-less custom scheme. Null means a pre-upgrade
                // persisted login and keeps the legacy migration path alive.
                if (pending.httpsCallbackUrl != null || uri.host != "auth") {
                    throw AuthError.MalformedCallback
                }
                parseQuery(uri.rawQuery)
            }
            "https" -> {
                val expected = pending.httpsCallbackUrl
                    ?: throw AuthError.MalformedCallback
                validateHttpsCallback(uri, expected)
                // Credentials are carried in the fragment so the fallback
                // document/server access logs never see them.
                parseQuery(uri.rawFragment)
            }
            else -> throw AuthError.MalformedCallback
        }
        val code = params["code"]?.takeIf { it.isNotEmpty() }
            ?: throw AuthError.NoCode
        // CSRF guard: the echoed state must match the one we sent.
        val state = params["state"]
        if (state != pending.state) throw AuthError.StateMismatch
        val base = pending.baseUrl.toHttpUrlOrNull() ?: throw AuthError.MalformedCallback
        val resp = exchange(base, mapOf(
            "grant_type" to "authorization_code",
            "code" to code,
            "code_verifier" to pending.verifier,
        ))
        applyPair(TokenPair(resp))
        withContext(ioContext) { pendingStore.clear() }
        return _user.value ?: throw AuthError.NoToken
    }

    private fun validateHttpsCallback(uri: java.net.URI, expected: String) {
        val exp = try {
            java.net.URI(expected)
        } catch (e: java.net.URISyntaxException) {
            throw AuthError.MalformedCallback
        }
        if (!uri.query.isNullOrEmpty() ||
            uri.userInfo != null ||
            uri.scheme != exp.scheme ||
            uri.host == null ||
            exp.host == null ||
            !uri.host.equals(exp.host, ignoreCase = true) ||
            uri.port != exp.port ||
            uri.path != exp.path
        ) {
            throw AuthError.MalformedCallback
        }
    }

    // MARK: - Refresh

    /**
     * Return a fresh access token, or null when refresh is impossible /
     * failed (caller then drops to the login screen). Single-flight:
     * concurrent callers share one in-flight exchange — the rotation
     * contract consumes the presented refresh either way, so replaying it
     * would kill the session.
     */
    private val refreshMutex = Mutex()
    private var refreshJob: Deferred<String?>? = null

    suspend fun refreshAccessToken(): String? {
        val job = refreshMutex.withLock {
            refreshJob ?: scope.async { doRefresh() }.also { refreshJob = it }
        }
        return job.await()
    }

    private suspend fun doRefresh(): String? {
        try {
            val rt = refreshToken ?: return null
            val base = baseUrlProvider() ?: return null
            val resp = exchange(base, mapOf(
                "grant_type" to "refresh_token",
                "refresh_token" to rt,
            ))
            val pair = TokenPair(resp)
            applyPair(pair)
            return pair.accessToken
        } catch (e: AuthError.Exchange) {
            if (e.status == 400 || e.status == 401) {
                // Definitive session death — drop local state and tell the
                // app to route to Login.
                logout()
                _sessionExpired.tryEmit(Unit)
            }
            return null
        } catch (e: Exception) {
            return null
        } finally {
            refreshMutex.withLock { refreshJob = null }
        }
    }

    private suspend fun applyPair(pair: TokenPair) {
        withContext(ioContext) { store.save(pair) }
        token = pair.accessToken
        refreshToken = pair.refreshToken
        _user.value = JwtClaims.userFromAccessToken(pair.accessToken)
    }

    /** POST /api/v1/auth/token — unauthenticated bootstrap endpoint. */
    private suspend fun exchange(base: HttpUrl, body: Map<String, String>): TokenPairResponse {
        val url = base.withTrailingSlash().newBuilder()
            .addPathSegments("api/v1/auth/token").build()
        val jsonBody = JsonObject(body.mapValues { JsonPrimitive(it.value) })
            .toString().toRequestBody(JSON_MEDIA)
        val request = Request.Builder().url(url).post(jsonBody).build()
        val resp = try {
            exchangeClient.newCall(request).executeAsync()
        } catch (e: IOException) {
            throw AuthError.Network(e)
        }
        resp.use {
            if (it.code !in 200..299) throw AuthError.Exchange(it.code)
            return try {
                BookqJson.decodeFromString<TokenPairResponse>(it.body.string())
            } catch (e: Exception) {
                throw AuthError.NoToken
            }
        }
    }

    suspend fun logout() {
        // Volatile state drops first so the very next request stops
        // carrying the old bearer; the file clears ride IO.
        token = null
        refreshToken = null
        _user.value = null
        withContext(ioContext) {
            store.clear()
            pendingStore.clear()
        }
    }

    /** Test hook — inject a pair as if login/refresh had returned it. */
    fun testSeed(pair: TokenPair) {
        token = pair.accessToken
        refreshToken = pair.refreshToken
        _user.value = JwtClaims.userFromAccessToken(pair.accessToken)
    }

    companion object {
        const val CALLBACK_SCHEME = "bookq"
        private const val NATIVE_CALLBACK_SUFFIX = "/auth/native-callback"
        private const val DUPLICATE_CALLBACK_CACHE_MS = 10_000L
        private val JSON_MEDIA = "application/json; charset=utf-8".toMediaType()

        private fun callbackKey(callbackUri: String): String {
            val digest = MessageDigest.getInstance("SHA-256")
                .digest(callbackUri.toByteArray(Charsets.UTF_8))
            return digest.joinToString("") { "%02x".format(it) }
        }

        /** Percent-decoded query map for the custom-scheme callback. */
        private fun parseQuery(raw: String?): Map<String, String> {
            if (raw.isNullOrEmpty()) return emptyMap()
            val out = LinkedHashMap<String, String>()
            for (pair in raw.split('&')) {
                val eq = pair.indexOf('=')
                val k = if (eq >= 0) pair.substring(0, eq) else pair
                val v = if (eq >= 0) pair.substring(eq + 1) else ""
                out[java.net.URLDecoder.decode(k, Charsets.UTF_8)] =
                    java.net.URLDecoder.decode(v, Charsets.UTF_8)
            }
            return out
        }
    }
}
