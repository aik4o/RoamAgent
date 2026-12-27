package com.agentbridge.agent_bridge_android

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import kotlin.concurrent.thread

// System document picker grants access only to the selected source or destination.
class ChatDocuments(private val activity: Activity) {
    private val code = 4092
    private var pending: MethodChannel.Result? = null
    private var output: ByteArray? = null

    fun launch(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) {
            result.error("busy", "请先完成上一次文件操作", null)
            return
        }
        val save = call.method == "saveChatFile"
        val intent = Intent(if (save) Intent.ACTION_CREATE_DOCUMENT else Intent.ACTION_OPEN_DOCUMENT)
        intent.addCategory(Intent.CATEGORY_OPENABLE)
        if (save) {
            val name = call.argument<String>("name") ?: "attachment"
            output = call.argument<ByteArray>("bytes")
            if (output == null) {
                result.error("invalid", "缺少文件内容", null)
                return
            }
            intent.type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(
                name.substringAfterLast('.', "").lowercase()
            ) ?: "application/octet-stream"
            intent.putExtra(Intent.EXTRA_TITLE, name)
        } else {
            intent.type = if (call.argument<Boolean>("images") == true) "image/*" else "*/*"
            intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
        pending = result
        try {
            activity.startActivityForResult(intent, code)
        } catch (_: Exception) {
            pending = null
            output = null
            result.error("unavailable", "无法打开系统文件选择器", null)
        }
    }

    fun complete(request: Int, status: Int, intent: Intent?): Boolean {
        if (request != code) return false
        val reply = pending ?: return true
        val bytes = output
        output = null
        if (status != Activity.RESULT_OK || intent == null) {
            pending = null
            reply.success(null)
            return true
        }
        thread(name = "chat-documents") {
            val result = runCatching {
                if (bytes == null) readFiles(intent)
                else {
                    val destination = requireNotNull(intent.data)
                    require(destination.scheme == "content")
                    requireNotNull(activity.contentResolver.openOutputStream(destination, "w")).use {
                        it.write(bytes)
                    }
                    true
                }
            }
            activity.runOnUiThread {
                pending = null
                result.fold({ reply.success(it) }, {
                    val msg = if (it is FileLimit) "最多 6 个附件，合计不超过 8 MB" else "文件读写失败，请检查权限和存储空间"
                    reply.error("document", msg, null)
                })
            }
        }
        return true
    }

    private class FileLimit : Exception()

    private fun readFiles(intent: Intent): List<Map<String, Any>> {
        val uris = linkedSetOf<Uri>()
        intent.data?.let { uris.add(it) }
        intent.clipData?.let { clip ->
            if (clip.itemCount > 6) throw FileLimit()
            for (i in 0 until clip.itemCount) clip.getItemAt(i).uri?.let { uris.add(it) }
        }
        if (uris.size > 6) throw FileLimit()
        val resolver = activity.contentResolver
        var remaining = 8 * 1024 * 1024
        return uris.map { uri ->
            require(uri.scheme == "content")
            val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "attachment.bin"
            val out = ByteArrayOutputStream()
            requireNotNull(resolver.openInputStream(uri)).use { stream ->
                val buf = ByteArray(65536)
                while (true) {
                    val count = stream.read(buf)
                    if (count < 0) break
                    remaining -= count
                    if (remaining < 0) throw FileLimit()
                    out.write(buf, 0, count)
                }
            }
            mapOf("name" to name, "bytes" to out.toByteArray())
        }
    }
}
