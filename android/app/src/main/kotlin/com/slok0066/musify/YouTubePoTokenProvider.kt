package com.slok0066.musify

import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.webkit.JavascriptInterface
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLDecoder
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

data class PoTokenBundle(
    val visitorData: String,
    val sessionPot: String,
    val contentPot: String,
) {
    fun toMap(): Map<String, String> = mapOf(
        "visitorData" to visitorData,
        "sessionPot" to sessionPot,
        "contentPot" to contentPot,
    )
}

/**
 * Generates Google BotGuard WebPO tokens locally via a headless [WebView] +
 * `att/get` + `GenerateIT`, enabling full-length (`> 1 MiB`) and instant-seek
 * YouTube audio streaming without external servers.
 */
class YouTubePoTokenProvider(context: Context) {
    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()

    private val lock = Any()
    private var webView: WebView? = null
    private var pageReady = false
    private var minterReady = false
    @Volatile private var visitorData: String = ""
    @Volatile private var sessionPot: String = ""
    private var expiresAtMs: Long = 0L
    private var bootInFlight = false
    @Volatile private var released = false
    private val bootWaiters = mutableListOf<(Boolean) -> Unit>()

    private val reqSeq = AtomicInteger(1)
    private val snapshotWaiters = ConcurrentHashMap<Int, (String?) -> Unit>()
    private val mintWaiters = ConcurrentHashMap<Int, (String?) -> Unit>()
    private val contentPotCache = ConcurrentHashMap<String, String>()

    fun warmUp() {
        if (released || executor.isShutdown) return
        executor.execute {
            ensureBootstrapped(forceRefresh = false) { /* warm */ }
        }
    }

    fun getTokens(
        videoId: String,
        forceRefresh: Boolean = false,
        callback: (PoTokenBundle?) -> Unit,
    ) {
        if (released || videoId.isBlank() || executor.isShutdown) {
            mainHandler.post { callback(null) }
            return
        }
        executor.execute {
            ensureBootstrapped(forceRefresh = forceRefresh) { ready ->
                if (!ready) {
                    mainHandler.post { callback(null) }
                    return@ensureBootstrapped
                }
                val vd = visitorData
                val sPot = sessionPot
                if (vd.isEmpty() || sPot.isEmpty()) {
                    mainHandler.post { callback(null) }
                    return@ensureBootstrapped
                }
                if (!forceRefresh) {
                    val cachedContent = contentPotCache[videoId]
                    if (!cachedContent.isNullOrEmpty()) {
                        mainHandler.post { callback(PoTokenBundle(vd, sPot, cachedContent)) }
                        return@ensureBootstrapped
                    }
                }
                mintString(videoId) { cPot ->
                    if (cPot.isNullOrEmpty()) {
                        mainHandler.post { callback(null) }
                    } else {
                        if (contentPotCache.size > 128) contentPotCache.clear()
                        contentPotCache[videoId] = cPot
                        mainHandler.post { callback(PoTokenBundle(vd, sPot, cPot)) }
                    }
                }
            }
        }
    }

    private fun ensureBootstrapped(forceRefresh: Boolean, callback: (Boolean) -> Unit) {
        val now = System.currentTimeMillis()
        synchronized(lock) {
            if (!forceRefresh &&
                minterReady &&
                now < expiresAtMs &&
                visitorData.isNotEmpty() &&
                sessionPot.isNotEmpty()
            ) {
                callback(true)
                return
            }
            bootWaiters.add(callback)
            if (bootInFlight) return
            bootInFlight = true
            minterReady = false
            contentPotCache.clear()
        }

        if (released || executor.isShutdown) {
            finishBoot(false)
            return
        }
        executor.execute {
            runBootstrap(forceReloadWebView = forceRefresh)
        }
    }

    private fun finishBoot(success: Boolean) {
        val waiters: List<(Boolean) -> Unit>
        synchronized(lock) {
            bootInFlight = false
            if (!success) {
                minterReady = false
            }
            waiters = bootWaiters.toList()
            bootWaiters.clear()
        }
        for (w in waiters) {
            try {
                w(success)
            } catch (_: Throwable) {
            }
        }
    }

    private fun runBootstrap(forceReloadWebView: Boolean = false) {
        try {
            val attPayload = JSONObject()
                .put("engagementType", "ENGAGEMENT_TYPE_UNBOUND")
                .put(
                    "context",
                    JSONObject().put(
                        "client",
                        JSONObject()
                            .put("clientName", "WEB")
                            .put("clientVersion", WEB_CLIENT_VERSION)
                            .put("userAgent", WEB_USER_AGENT)
                            .put("hl", "en")
                            .put("timeZone", "UTC")
                            .put("utcOffsetMinutes", 0),
                    ),
                )
            val attRaw = httpPost(
                urlStr = "https://www.youtube.com/youtubei/v1/att/get?prettyPrint=false",
                body = attPayload.toString(),
                headers = mapOf(
                    "Content-Type" to "application/json",
                    "User-Agent" to WEB_USER_AGENT,
                ),
            ) ?: run {
                finishBoot(false)
                return
            }

            val attJson = JSONObject(attRaw)
            val vd = attJson.optJSONObject("responseContext")?.optString("visitorData", "") ?: ""
            val challenge = attJson.optString("challenge", "")
            val bg = attJson.optJSONObject("bgChallenge")
            val interpWrapped = bg?.optJSONObject("interpreterUrl")
                ?.optString("privateDoNotAccessOrElseTrustedResourceUrlWrappedValue", "") ?: ""
            val program = bg?.optString("program", "") ?: ""
            val globalName = bg?.optString("globalName", "") ?: ""

            if (vd.isEmpty() || challenge.isEmpty() || interpWrapped.isEmpty() ||
                program.isEmpty() || globalName.isEmpty()
            ) {
                finishBoot(false)
                return
            }

            val interpUrl = if (interpWrapped.startsWith("//")) "https:$interpWrapped" else interpWrapped
            val interpJs = httpGet(interpUrl, mapOf("User-Agent" to WEB_USER_AGENT)) ?: run {
                finishBoot(false)
                return
            }

            initWebViewAndRun(forceReloadWebView) { ready ->
                if (!ready) {
                    finishBoot(false)
                    return@initWebViewAndRun
                }
                evalSnapshot(interpJs, globalName, program) { bgResponse ->
                    if (bgResponse.isNullOrEmpty()) {
                        finishBoot(false)
                        return@evalSnapshot
                    }
                    executor.execute {
                        if (released) {
                            finishBoot(false)
                            return@execute
                        }
                        try {
                            val reqBody = JSONArray()
                                .put(challenge)
                                .put(bgResponse)
                                .toString()
                            val itRaw = httpPost(
                                urlStr = "https://jnn-pa.googleapis.com/\$rpc/google.internal.waa.v1.Waa/GenerateIT",
                                body = reqBody,
                                headers = mapOf(
                                    "Content-Type" to "application/json+protobuf",
                                    "X-Goog-Api-Key" to WAA_API_KEY,
                                    "Origin" to "https://www.youtube.com",
                                    "Referer" to "https://www.youtube.com/",
                                    "User-Agent" to WEB_USER_AGENT,
                                ),
                            )
                            if (itRaw.isNullOrEmpty()) {
                                finishBoot(false)
                                return@execute
                            }
                            val itArr = JSONArray(itRaw)
                            val integrityToken = itArr.optString(0, "")
                            val ttlSec = itArr.optLong(1, 21600L).coerceIn(60L, 21600L)
                            if (integrityToken.isEmpty()) {
                                finishBoot(false)
                                return@execute
                            }

                            val decodedVd = try {
                                URLDecoder.decode(vd, "UTF-8")
                            } catch (_: Throwable) {
                                vd
                            }
                            initMinterAndSessionPot(integrityToken, decodedVd) { sPot ->
                                if (sPot.isNullOrEmpty()) {
                                    finishBoot(false)
                                    return@initMinterAndSessionPot
                                }
                                synchronized(lock) {
                                    visitorData = vd
                                    sessionPot = sPot
                                    expiresAtMs = System.currentTimeMillis() + (ttlSec * 1000L) - 120_000L
                                    minterReady = true
                                }
                                finishBoot(true)
                            }
                        } catch (_: Throwable) {
                            finishBoot(false)
                        }
                    }
                }
            }
        } catch (_: Throwable) {
            finishBoot(false)
        }
    }

    @SuppressLint("SetJavaScriptEnabled", "AddJavascriptInterface")
    private fun initWebViewAndRun(
        forceReload: Boolean = false,
        onReady: (Boolean) -> Unit,
    ) {
        mainHandler.post {
            if (released) {
                onReady(false)
                return@post
            }
            try {
                val existing = webView
                if (existing != null && pageReady && !forceReload) {
                    onReady(true)
                    return@post
                }
                if (forceReload) pageReady = false
                val view = existing ?: WebView(appContext).also { wv ->
                    wv.settings.javaScriptEnabled = true
                    wv.settings.domStorageEnabled = true
                    wv.settings.userAgentString = WEB_USER_AGENT
                    wv.addJavascriptInterface(JsBridge(), "MusifyPotBridge")
                    webView = wv
                }
                var done = false
                view.webViewClient = object : WebViewClient() {
                    override fun onPageFinished(v: WebView?, url: String?) {
                        if (done) return
                        done = true
                        pageReady = true
                        onReady(true)
                    }
                }
                mainHandler.postDelayed({
                    if (!done) {
                        done = true
                        onReady(false)
                    }
                }, 4000L)
                view.loadDataWithBaseURL(
                    "https://www.youtube.com/robots.txt",
                    "<!doctype html><html><head></head><body></body></html>",
                    "text/html",
                    "UTF-8",
                    null,
                )
            } catch (_: Throwable) {
                onReady(false)
            }
        }
    }

    private fun evalSnapshot(
        interpJs: String,
        globalName: String,
        program: String,
        callback: (String?) -> Unit,
    ) {
        val id = reqSeq.getAndIncrement()
        snapshotWaiters[id] = callback
        mainHandler.postDelayed({
            snapshotWaiters.remove(id)?.invoke(null)
        }, 5000L)

        val script = """
            (function() {
              try {
                var __id = $id;
                (0, eval)(${JSONObject.quote(interpJs)});
                var vm = window[${JSONObject.quote(globalName)}];
                if (!vm || typeof vm.a !== 'function') {
                  MusifyPotBridge.onSnapshot(__id, '');
                  return;
                }
                var funcs = null;
                vm.a(${JSONObject.quote(program)}, function(a, b, c, d) {
                  funcs = { a: a, b: b, c: c, d: d };
                }, true, undefined, function() {}, [[], []]);
                var tries = 0;
                function waitFuncs() {
                  if (funcs && typeof funcs.a === 'function') {
                    var webPo = [];
                    window.__musifyWebPo = webPo;
                    funcs.a(function(resp) {
                      MusifyPotBridge.onSnapshot(__id, String(resp || ''));
                    }, [undefined, undefined, webPo, undefined]);
                  } else if (tries++ < 150) {
                    setTimeout(waitFuncs, 20);
                  } else {
                    MusifyPotBridge.onSnapshot(__id, '');
                  }
                }
                waitFuncs();
              } catch (e) {
                MusifyPotBridge.onSnapshot($id, '');
              }
            })();
        """.trimIndent()

        mainHandler.post {
            val wv = webView
            if (wv == null) {
                snapshotWaiters.remove(id)?.invoke(null)
            } else {
                wv.evaluateJavascript(script, null)
            }
        }
    }

    private fun initMinterAndSessionPot(
        integrityToken: String,
        decodedVisitorData: String,
        callback: (String?) -> Unit,
    ) {
        val id = reqSeq.getAndIncrement()
        mintWaiters[id] = callback
        mainHandler.postDelayed({
            mintWaiters.remove(id)?.invoke(null)
        }, 4000L)

        val script = """
            (function() {
              var __id = $id;
              try {
                function b64ToU8(s) {
                  var norm = s.replace(/-/g, '+').replace(/_/g, '/');
                  while (norm.length % 4) norm += '=';
                  var bin = atob(norm);
                  var u8 = new Uint8Array(bin.length);
                  for (var i = 0; i < bin.length; i++) u8[i] = bin.charCodeAt(i);
                  return u8;
                }
                function u8ToB64Url(u8) {
                  var bin = '';
                  for (var i = 0; i < u8.length; i++) bin += String.fromCharCode(u8[i]);
                  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_');
                }
                window.__musifyMintB64 = function(str) {
                  var enc = new TextEncoder().encode(str);
                  return Promise.resolve(window.__musifyMint(enc)).then(u8ToB64Url);
                };
                var getMinter = window.__musifyWebPo && window.__musifyWebPo[0];
                if (typeof getMinter !== 'function') {
                  MusifyPotBridge.onMinted(__id, '');
                  return;
                }
                Promise.resolve(getMinter(b64ToU8(${JSONObject.quote(integrityToken)})))
                  .then(function(minter) {
                    window.__musifyMint = minter;
                    return window.__musifyMintB64(${JSONObject.quote(decodedVisitorData)});
                  })
                  .then(function(pot) {
                    MusifyPotBridge.onMinted(__id, String(pot || ''));
                  })
                  .catch(function() {
                    MusifyPotBridge.onMinted(__id, '');
                  });
              } catch (e) {
                MusifyPotBridge.onMinted(__id, '');
              }
            })();
        """.trimIndent()

        mainHandler.post {
            val wv = webView
            if (wv == null) {
                mintWaiters.remove(id)?.invoke(null)
            } else {
                wv.evaluateJavascript(script, null)
            }
        }
    }

    private fun mintString(binding: String, callback: (String?) -> Unit) {
        val id = reqSeq.getAndIncrement()
        mintWaiters[id] = callback
        mainHandler.postDelayed({
            mintWaiters.remove(id)?.invoke(null)
        }, 3000L)

        val script = """
            (function() {
              var __id = $id;
              try {
                if (typeof window.__musifyMintB64 !== 'function') {
                  MusifyPotBridge.onMinted(__id, '');
                  return;
                }
                window.__musifyMintB64(${JSONObject.quote(binding)})
                  .then(function(pot) { MusifyPotBridge.onMinted(__id, String(pot || '')); })
                  .catch(function() { MusifyPotBridge.onMinted(__id, ''); });
              } catch (e) {
                MusifyPotBridge.onMinted(__id, '');
              }
            })();
        """.trimIndent()

        mainHandler.post {
            val wv = webView
            if (wv == null) {
                mintWaiters.remove(id)?.invoke(null)
            } else {
                wv.evaluateJavascript(script, null)
            }
        }
    }

    inner class JsBridge {
        @JavascriptInterface
        fun onSnapshot(id: Int, result: String?) {
            snapshotWaiters.remove(id)?.invoke(result?.takeIf { it.isNotEmpty() })
        }

        @JavascriptInterface
        fun onMinted(id: Int, result: String?) {
            mintWaiters.remove(id)?.invoke(result?.takeIf { it.isNotEmpty() })
        }
    }

    fun release() {
        released = true
        for (id in snapshotWaiters.keys.toList()) {
            snapshotWaiters.remove(id)?.invoke(null)
        }
        for (id in mintWaiters.keys.toList()) {
            mintWaiters.remove(id)?.invoke(null)
        }
        finishBoot(false)
        mainHandler.post {
            try {
                webView?.destroy()
            } catch (_: Throwable) {
            }
            webView = null
            pageReady = false
        }
        executor.shutdownNow()
    }

    private fun httpGet(urlStr: String, headers: Map<String, String>): String? {
        var conn: HttpURLConnection? = null
        return try {
            conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = 5000
                readTimeout = 6000
                headers.forEach { (k, v) -> setRequestProperty(k, v) }
            }
            if (conn.responseCode !in 200..299) return null
            readAll(conn)
        } catch (_: Throwable) {
            null
        } finally {
            conn?.disconnect()
        }
    }

    private fun httpPost(
        urlStr: String,
        body: String,
        headers: Map<String, String>,
    ): String? {
        var conn: HttpURLConnection? = null
        return try {
            val payload = body.toByteArray(Charsets.UTF_8)
            conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                doOutput = true
                connectTimeout = 5000
                readTimeout = 6000
                setFixedLengthStreamingMode(payload.size)
                headers.forEach { (k, v) -> setRequestProperty(k, v) }
            }
            conn.outputStream.use { it.write(payload) }
            if (conn.responseCode !in 200..299) return null
            readAll(conn)
        } catch (_: Throwable) {
            null
        } finally {
            conn?.disconnect()
        }
    }

    private fun readAll(conn: HttpURLConnection): String {
        val out = ByteArrayOutputStream()
        conn.inputStream.use { input ->
            val buf = ByteArray(8192)
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                out.write(buf, 0, n)
            }
        }
        return out.toString("UTF-8")
    }

    companion object {
        private const val WEB_CLIENT_VERSION = "2.20250312.04.00"
        private const val WEB_USER_AGENT =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        private const val WAA_API_KEY = "AIzaSyDyT5W0Jh49F30Pqqtyfdf7pDLFKLJoAnw"
    }
}
