package com.agentbridge.agent_bridge_android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    companion object {
        private const val REQ_AUDIO_PERM = 4091
        private const val REQ_ALERT_PERM = 4092
        private const val SAMPLE_RATE = 16000
    }

    private val documents = ChatDocuments(this)
    private val isRecording = AtomicBoolean(false)
    private var audioRecord: AudioRecord? = null
    private var recordThread: Thread? = null
    private var pcmBuffer: ByteArrayOutputStream? = null
    private var pendingStartResult: MethodChannel.Result? = null
    private var deviceChannel: MethodChannel? = null
    private var directRpc: RtcRpc? = null
    private var alertPermission: MethodChannel.Result? = null
    private var pendingPairingUri: String? = null
    @Volatile
    private var lastLevel: Double = 0.0

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        extractPairingUri(intent)?.let { pendingPairingUri = it }
    }

    override fun onResume() {
        super.onResume()
        if (ConversationEntry.hasPending()) deviceChannel?.invokeMethod("onConversationTap", null)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val uri = extractPairingUri(intent) ?: return
        val ch = deviceChannel
        if (ch != null) {
            runOnUiThread {
                ch.invokeMethod("onPairingUri", uri)
            }
        } else {
            pendingPairingUri = uri
        }
    }

    private fun extractPairingUri(intent: Intent?): String? {
        val data = intent?.dataString?.trim() ?: return null
        return if (data.startsWith("agentbridge://")) data else null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        directRpc = RtcRpc(this, flutterEngine.dartExecutor.binaryMessenger)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "agent_bridge/device")
        deviceChannel = channel
        channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "takeConversation" -> result.success(ConversationEntry.take())
                    "alertsAllowed" -> result.success(ConversationAlerts.allowed(this))
                    "allowAlerts" -> {
                        if (Build.VERSION.SDK_INT >= 33 && alertPermission == null &&
                            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                            alertPermission = result
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_ALERT_PERM)
                        } else {
                            result.success(ConversationAlerts.allowed(this))
                        }
                    }
                    "alertSettings" -> {
                        val settings = if (Build.VERSION.SDK_INT >= 26) {
                            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        } else {
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
                        }
                        startActivity(settings)
                        result.success(null)
                    }
                    "backgroundConnection" -> result.success(
                        ConversationAlerts.background(this, call.arguments == true))
                    "conversationAlert" -> {
                        ConversationAlerts.post(this, call.argument<String>("target")!!,
                            call.argument<String>("title")!!, call.argument<String>("agent")!!)
                        result.success(null)
                    }
                    "getInitialPairingUri" -> {
                        val uri = pendingPairingUri
                        pendingPairingUri = null
                        result.success(uri)
                    }
                    "getAppVersionInfo" -> {
                        try {
                            val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                packageManager.getPackageInfo(
                                    packageName,
                                    PackageManager.PackageInfoFlags.of(0)
                                )
                            } else {
                                @Suppress("DEPRECATION")
                                packageManager.getPackageInfo(packageName, 0)
                            }
                            val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                pkgInfo.longVersionCode
                            } else {
                                @Suppress("DEPRECATION")
                                pkgInfo.versionCode.toLong()
                            }
                            result.success(
                                mapOf(
                                    "versionName" to (pkgInfo.versionName ?: "0.1.0"),
                                    "versionCode" to code.toInt()
                                )
                            )
                        } catch (e: Exception) {
                            result.success(mapOf("versionName" to "0.1.0", "versionCode" to 1))
                        }
                    }
                    "getUpdatesCacheDir" -> {
                        val dir = File(cacheDir, "updates")
                        if (!dir.exists()) dir.mkdirs()
                        result.success(dir.absolutePath)
                    }
                    "installApk" -> {
                        val path = call.argument<String>("path") ?: ""
                        handleInstallApk(path, result)
                    }
                    "setKeepScreenOn" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        runOnUiThread {
                            if (enabled) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                        }
                        result.success(true)
                    }
                    "pickChatFiles", "saveChatFile" -> documents.launch(call, result)
                    "startRecording" -> handleStartRecording(result)
                    "peekRecording" -> handlePeekRecording(result)
                    "peekPcmDelta" -> {
                        val offset = call.argument<Int>("offset") ?: 0
                        handlePeekPcmDelta(offset, result)
                    }
                    "getAudioLevel" -> result.success(lastLevel)
                    "stopRecording" -> handleStopRecording(result)
                    "stopRecordingDelta" -> {
                        val offset = call.argument<Int>("offset") ?: 0
                        handleStopRecordingDelta(offset, result)
                    }
                    "cancelRecording" -> {
                        stopRecorderInternal()
                        pcmBuffer = null
                        lastLevel = 0.0
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!documents.complete(requestCode, resultCode, data)) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    private fun handleStartRecording(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
            != PackageManager.PERMISSION_GRANTED
        ) {
            pendingStartResult = result
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                REQ_AUDIO_PERM
            )
            return
        }
        startRecorderInternal(result)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_ALERT_PERM) {
            val result = alertPermission
            alertPermission = null
            result?.success(ConversationAlerts.allowed(this))
        }
        if (requestCode == REQ_AUDIO_PERM) {
            val pending = pendingStartResult
            pendingStartResult = null
            if (pending != null) {
                if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                    startRecorderInternal(pending)
                } else {
                    pending.error("PERMISSION_DENIED", "未授予麦克风权限，请在手机设置中允许录音", null)
                }
            }
        }
    }

    private fun startRecorderInternal(result: MethodChannel.Result) {
        if (isRecording.get()) {
            result.success(true)
            return
        }
        try {
            val minBuf = AudioRecord.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            )
            val bufSize = maxOf(minBuf * 2, SAMPLE_RATE * 2)
            val rec = AudioRecord(
                MediaRecorder.AudioSource.VOICE_RECOGNITION,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufSize
            )
            if (rec.state != AudioRecord.STATE_INITIALIZED) {
                rec.release()
                result.error("RECORDER_INIT", "无法初始化麦克风录音器", null)
                return
            }

            val out = ByteArrayOutputStream()
            pcmBuffer = out
            audioRecord = rec
            isRecording.set(true)
            rec.startRecording()

            val t = Thread {
                val chunk = ByteArray(4096)
                while (isRecording.get()) {
                    val n = rec.read(chunk, 0, chunk.size)
                    if (n > 0) {
                        var sumSq = 0.0
                        var samples = 0
                        var i = 0
                        while (i + 1 < n) {
                            val lo = chunk[i].toInt() and 0xFF
                            val hi = chunk[i + 1].toInt()
                            val sample = ((hi shl 8) or lo).toDouble() / 32768.0
                            sumSq += sample * sample
                            samples += 1
                            i += 2
                        }
                        if (samples > 0) {
                            val rms = Math.sqrt(sumSq / samples)
                            lastLevel = minOf(1.0, rms * 6.0)
                        }
                        synchronized(out) {
                            out.write(chunk, 0, n)
                        }
                    }
                }
            }
            t.start()
            recordThread = t
            result.success(true)
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", "缺少麦克风权限: ${e.message}", null)
        } catch (e: Exception) {
            result.error("RECORDER_ERROR", "启动录音失败: ${e.message}", null)
        }
    }

    private fun stopRecorderInternal() {
        isRecording.set(false)
        try {
            audioRecord?.stop()
        } catch (_: Exception) {
        }
        try {
            recordThread?.join(500)
        } catch (_: Exception) {
        }
        try {
            audioRecord?.release()
        } catch (_: Exception) {
        }
        audioRecord = null
        recordThread = null
    }

    private fun handlePeekRecording(result: MethodChannel.Result) {
        val out = pcmBuffer
        if (!isRecording.get() || out == null) {
            result.success(null)
            return
        }
        val pcm = synchronized(out) { out.toByteArray() }
        if (pcm.size < 3200) { // <100ms
            result.success(mapOf("wav" to null, "level" to lastLevel, "durationMs" to 0))
            return
        }
        val durationMs = (pcm.size * 1000L) / (SAMPLE_RATE * 2L)
        result.success(
            mapOf(
                "wav" to buildWavBytes(pcm, SAMPLE_RATE, 1, 16),
                "level" to lastLevel,
                "durationMs" to durationMs.toInt()
            )
        )
    }

    private fun handlePeekPcmDelta(offset: Int, result: MethodChannel.Result) {
        val out = pcmBuffer
        if (!isRecording.get() || out == null) {
            result.success(null)
            return
        }
        val pcm = synchronized(out) { out.toByteArray() }
        val total = pcm.size - (pcm.size % 2)
        val safeOffset = offset.coerceIn(0, total)
        val deltaLen = total - safeOffset
        val delta = if (deltaLen > 0) pcm.copyOfRange(safeOffset, total) else ByteArray(0)
        val durationMs = (total * 1000L) / (SAMPLE_RATE * 2L)
        result.success(
            mapOf(
                "pcm" to delta,
                "nextOffset" to total,
                "level" to lastLevel,
                "durationMs" to durationMs.toInt()
            )
        )
    }

    private fun handleStopRecordingDelta(offset: Int, result: MethodChannel.Result) {
        stopRecorderInternal()
        lastLevel = 0.0
        val out = pcmBuffer
        pcmBuffer = null
        if (out == null) {
            result.error("NO_AUDIO", "未采集到音频", null)
            return
        }
        val pcm = synchronized(out) { out.toByteArray() }
        val total = pcm.size - (pcm.size % 2)
        if (total <= 0) {
            result.error("NO_AUDIO", "录音为空，请重试", null)
            return
        }
        val safeOffset = offset.coerceIn(0, total)
        val delta = if (total > safeOffset) pcm.copyOfRange(safeOffset, total) else ByteArray(0)
        result.success(
            mapOf(
                "pcm" to delta,
                "offset" to safeOffset,
                "totalBytes" to total
            )
        )
    }

    private fun handleStopRecording(result: MethodChannel.Result) {
        stopRecorderInternal()
        lastLevel = 0.0
        val out = pcmBuffer
        pcmBuffer = null
        if (out == null) {
            result.error("NO_AUDIO", "未采集到音频", null)
            return
        }
        val pcm = synchronized(out) { out.toByteArray() }
        if (pcm.isEmpty()) {
            result.error("NO_AUDIO", "录音为空，请重试", null)
            return
        }
        result.success(buildWavBytes(pcm, SAMPLE_RATE, 1, 16))
    }

    private fun buildWavBytes(pcm: ByteArray, sampleRate: Int, channels: Int, bitsPerSample: Int): ByteArray {
        val byteRate = sampleRate * channels * bitsPerSample / 8
        val blockAlign = (channels * bitsPerSample / 8).toShort()
        val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        header.put("RIFF".toByteArray(Charsets.US_ASCII))
        header.putInt(36 + pcm.size)
        header.put("WAVE".toByteArray(Charsets.US_ASCII))
        header.put("fmt ".toByteArray(Charsets.US_ASCII))
        header.putInt(16)
        header.putShort(1) // PCM
        header.putShort(channels.toShort())
        header.putInt(sampleRate)
        header.putInt(byteRate)
        header.putShort(blockAlign)
        header.putShort(bitsPerSample.toShort())
        header.put("data".toByteArray(Charsets.US_ASCII))
        header.putInt(pcm.size)

        val wav = ByteArray(44 + pcm.size)
        System.arraycopy(header.array(), 0, wav, 0, 44)
        System.arraycopy(pcm, 0, wav, 44, pcm.size)
        return wav
    }

    private fun handleInstallApk(path: String, result: MethodChannel.Result) {
        val file = File(path)
        if (!file.exists() || !file.isFile) {
            result.error("APK_NOT_FOUND", "找不到下载的安装包文件", null)
            return
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                val permIntent = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName")
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(permIntent)
                result.error("NEED_INSTALL_PERM", "请先开启“允许安装未知应用”权限，然后再次点击立即更新", null)
                return
            }
            val apkUri = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                file
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(apkUri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            result.success(true)
        } catch (e: Exception) {
            result.error("INSTALL_ERROR", "无法调起系统安装器: ${e.message}", null)
        }
    }

    override fun onDestroy() {
        directRpc?.dispose()
        if (isFinishing) ConversationAlerts.background(this, false)
        stopRecorderInternal()
        super.onDestroy()
    }
}
