package com.davhau.voiceunlock

import java.net.HttpURLConnection
import java.net.URL
import org.json.JSONObject

/** The gateway's phone API (https://voice.davhau.com/api/...). Blocking: call off the main thread. */
object Api {
    const val BASE = BuildConfig.GATEWAY_URL

    class Reply(val status: Int, val body: JSONObject)

    private fun call(method: String, path: String, body: JSONObject?): Reply {
        val c = URL(BASE + path).openConnection() as HttpURLConnection
        c.requestMethod = method
        c.connectTimeout = 10_000
        c.readTimeout = 15_000
        c.instanceFollowRedirects = false
        c.setRequestProperty("Accept", "application/json")
        if (body != null) {
            c.doOutput = true
            c.setRequestProperty("Content-Type", "application/json")
            c.outputStream.use { it.write(body.toString().toByteArray()) }
        }
        val code = c.responseCode
        val text = (if (code < 400) c.inputStream else c.errorStream)?.bufferedReader()?.use { it.readText() } ?: ""
        c.disconnect()
        val json = try { JSONObject(text) } catch (e: Exception) { JSONObject().put("status", "http-$code") }
        return Reply(code, json)
    }

    fun pairStart() = call("POST", "/api/pair/start", null)
    fun pairSubmit(b: JSONObject) = call("POST", "/api/pair/submit", b)
    fun pairStatus(pid: String) = call("GET", "/api/pair/$pid", null)
    fun request(rid: String) = call("GET", "/api/request/$rid", null)
    fun approve(rid: String, kid: String, sig: String) =
        call("POST", "/api/approve", JSONObject().put("rid", rid).put("kid", kid).put("sig", sig))
    fun deny(rid: String) = call("POST", "/api/deny", JSONObject().put("rid", rid))
    fun endpoint(b: JSONObject) = call("POST", "/api/endpoint", b)
}
