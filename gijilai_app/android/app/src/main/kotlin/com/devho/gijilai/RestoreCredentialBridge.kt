package com.devho.gijilai

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import androidx.credentials.ClearCredentialStateRequest
import androidx.credentials.CreateRestoreCredentialRequest
import androidx.credentials.CreateRestoreCredentialResponse
import androidx.credentials.CredentialManager
import androidx.credentials.CredentialManagerCallback
import androidx.credentials.GetCredentialRequest
import androidx.credentials.GetCredentialResponse
import androidx.credentials.GetRestoreCredentialOption
import androidx.credentials.RestoreCredential
import androidx.credentials.exceptions.ClearCredentialException
import androidx.credentials.exceptions.CreateCredentialException
import androidx.credentials.exceptions.GetCredentialException
import androidx.credentials.exceptions.NoCredentialException
import androidx.credentials.exceptions.restorecredential.E2eeUnavailableException
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.net.URI
import java.util.concurrent.Executor

/**
 * Android Restore Credentials 브리지. 모든 메서드는 예외를 삼키고 상태값만 돌려주며 UI를 띄우지 않는다.
 * 마커는 백업 대상이 아닌 noBackupFilesDir에만 둔다(복사된 마커가 새 기기의 키 생성을 막으면 안 된다).
 */
class RestoreCredentialBridge(private val context: Context, messenger: BinaryMessenger) {
    companion object {
        const val CHANNEL = "com.devho.gijilai/restore_credentials"
        private const val MARKER_FILE = "restore_credential_marker.json"
        private val BASE_HOSTS = setOf("gijilai.com", "www.gijilai.com")
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val mainExecutor = Executor { mainHandler.post(it) }
    private val markerLock = Any()

    @Volatile
    private var extraHost: String? = null

    init {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(::onMethodCall)
    }

    private fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "isSupported" -> result.success(Build.VERSION.SDK_INT >= Build.VERSION_CODES.P)
                "create" -> create(call.argument<String>("requestJson"), result)
                "get" -> get(call.argument<String>("requestJson"), result)
                "clear" -> clear(result)
                "readMarker" -> result.success(readMarker())
                "writeMarker" -> result.success(writeMarker(call.argument<String>("json")))
                "deleteMarker" -> result.success(deleteMarker())
                "allowHost" -> {
                    extraHost = call.argument<String>("host")?.lowercase()
                    result.success(true)
                }
                "setCookies" -> result.success(
                    setCookies(call.argument<String>("url"), call.argument<List<String>>("cookies")),
                )
                "getCookies" -> result.success(getCookies(call.argument<String>("url")))
                else -> result.notImplemented()
            }
        } catch (_: Throwable) {
            // 브리지는 앱을 절대 죽이지 않는다.
            runCatching { result.success(statusMap("error")) }
        }
    }

    private fun statusMap(status: String, json: String? = null): Map<String, Any?> =
        mapOf("status" to status, "json" to json)

    private fun supported() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P

    // ───── Credential Manager ─────

    private fun create(requestJson: String?, result: MethodChannel.Result) {
        if (requestJson.isNullOrEmpty() || !supported()) {
            result.success(statusMap(if (supported()) "error" else "unsupported"))
            return
        }
        createWith(requestJson, cloudBackup = true, canRetry = true, result = result)
    }

    private fun createWith(requestJson: String, cloudBackup: Boolean, canRetry: Boolean, result: MethodChannel.Result) {
        try {
            CredentialManager.create(context).createCredentialAsync(
                context,
                CreateRestoreCredentialRequest(requestJson, cloudBackup),
                null,
                mainExecutor,
                object : CredentialManagerCallback<androidx.credentials.CreateCredentialResponse, CreateCredentialException> {
                    override fun onResult(response: androidx.credentials.CreateCredentialResponse) {
                        val json = (response as? CreateRestoreCredentialResponse)?.responseJson
                        result.success(if (json != null) statusMap("ok", json) else statusMap("error"))
                    }

                    override fun onError(e: CreateCredentialException) {
                        if (e is E2eeUnavailableException && canRetry) {
                            // E2EE 백업을 쓸 수 없는 기기는 백업 없이 한 번 더 시도한다.
                            createWith(requestJson, cloudBackup = false, canRetry = false, result = result)
                        } else {
                            result.success(statusMap("error"))
                        }
                    }
                },
            )
        } catch (_: Throwable) {
            result.success(statusMap("error"))
        }
    }

    private fun get(requestJson: String?, result: MethodChannel.Result) {
        if (requestJson.isNullOrEmpty() || !supported()) {
            result.success(statusMap(if (supported()) "error" else "unsupported"))
            return
        }
        try {
            CredentialManager.create(context).getCredentialAsync(
                context,
                GetCredentialRequest(listOf(GetRestoreCredentialOption(requestJson))),
                null,
                mainExecutor,
                object : CredentialManagerCallback<GetCredentialResponse, GetCredentialException> {
                    override fun onResult(response: GetCredentialResponse) {
                        val json = (response.credential as? RestoreCredential)?.authenticationResponseJson
                        result.success(if (json != null) statusMap("ok", json) else statusMap("none"))
                    }

                    override fun onError(e: GetCredentialException) {
                        result.success(statusMap(if (e is NoCredentialException) "none" else "error"))
                    }
                },
            )
        } catch (_: Throwable) {
            result.success(statusMap("error"))
        }
    }

    private fun clear(result: MethodChannel.Result) {
        if (!supported()) {
            result.success(true)
            return
        }
        try {
            CredentialManager.create(context).clearCredentialStateAsync(
                ClearCredentialStateRequest(ClearCredentialStateRequest.TYPE_CLEAR_RESTORE_CREDENTIAL),
                null,
                mainExecutor,
                object : CredentialManagerCallback<Void?, ClearCredentialException> {
                    override fun onResult(response: Void?) = result.success(true)
                    override fun onError(e: ClearCredentialException) = result.success(false)
                },
            )
        } catch (_: Throwable) {
            result.success(false)
        }
    }

    // ───── 마커 (noBackupFilesDir) ─────

    private fun markerFile() = File(context.noBackupFilesDir, MARKER_FILE)

    private fun readMarker(): String? = synchronized(markerLock) {
        runCatching { markerFile().takeIf { it.exists() }?.readText() }.getOrNull()
    }

    private fun writeMarker(json: String?): Boolean = synchronized(markerLock) {
        if (json == null) return false
        runCatching {
            val tmp = File(context.noBackupFilesDir, "$MARKER_FILE.tmp")
            tmp.writeText(json)
            if (!tmp.renameTo(markerFile())) {
                markerFile().writeText(json)
                tmp.delete()
            }
            true
        }.getOrDefault(false)
    }

    private fun deleteMarker(): Boolean = synchronized(markerLock) {
        runCatching { val f = markerFile(); !f.exists() || f.delete() }.getOrDefault(false)
    }

    // ───── 쿠키 (세션이 Supabase 쿠키에 있고, webview_flutter 쿠키 매니저는 Max-Age를 버린다) ─────

    private fun allowedUrl(url: String?): String? {
        if (url == null) return null
        return runCatching {
            val uri = URI(url)
            val host = uri.host?.lowercase()
            if (uri.scheme == "https" && host != null && (host in BASE_HOSTS || host == extraHost)) url else null
        }.getOrNull()
    }

    private fun setCookies(url: String?, headers: List<String>?): Boolean {
        val safeUrl = allowedUrl(url) ?: return false
        if (headers.isNullOrEmpty()) return true
        val manager = CookieManager.getInstance()
        manager.setAcceptCookie(true)
        headers.forEach { manager.setCookie(safeUrl, it) }
        manager.flush()
        return true
    }

    private fun getCookies(url: String?): String {
        val safeUrl = allowedUrl(url) ?: return ""
        return CookieManager.getInstance().getCookie(safeUrl) ?: ""
    }
}
