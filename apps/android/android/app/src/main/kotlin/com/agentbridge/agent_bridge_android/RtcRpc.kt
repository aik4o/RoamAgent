package com.agentbridge.agent_bridge_android

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import java.nio.ByteBuffer
import java.util.concurrent.Executors

// All native handles belong to this worker. Native callbacks copy buffers before
// returning, and never dispose a peer on WebRTC's own signaling thread.
internal class RtcRpc(context: Context, messenger: BinaryMessenger) {
    private val app = context.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private val wire = MethodChannel(messenger, "agent_bridge/rtc")
    private val worker = Executors.newSingleThreadExecutor()
    private var factory: PeerConnectionFactory? = null
    private var current: Link? = null

    init {
        wire.setMethodCallHandler { call, result ->
            val id = call.argument<String>("id")
            val data = call.argument<String>("data").orEmpty()
            if (id == null) {
                result.success(false)
                return@setMethodCallHandler
            }
            worker.execute {
                val ok = runCatching {
                    if (call.method == "start") {
                        current?.close()
                        current = Link(id)
                        current!!.start()
                        true
                    } else {
                        val link = current?.takeIf { it.id == id }
                        when {
                            link == null -> false
                            call.method == "answer" -> { link.answer(data); true }
                            call.method == "ice" -> { link.ice(data); true }
                            call.method == "send" -> link.send(data)
                            call.method == "close" -> { link.close(); true }
                            else -> false
                        }
                    }
                }.getOrElse { false }
                main.post { result.success(ok) }
            }
        }
    }

    fun dispose() {
        wire.setMethodCallHandler(null)
        worker.execute {
            current?.close()
            factory?.dispose()
            factory = null
        }
        worker.shutdown()
    }

    private inner class Link(val id: String) : PeerConnection.Observer, DataChannel.Observer {
        private var peer: PeerConnection? = null
        private var channel: DataChannel? = null
        private var offered = false
        private var answered = false
        private var mid = ""
        private val outgoing = mutableListOf<String>()
        private val incoming = mutableListOf<String>()

        private fun event(kind: String, data: String = "") {
            main.post { wire.invokeMethod(kind, mapOf("id" to id, "data" to data)) }
        }

        private fun enqueue(action: () -> Unit) {
            if (!worker.isShutdown) runCatching {
                worker.execute {
                    if (current === this) runCatching(action).onFailure { event("closed") }
                }
            }
        }

        private fun observer(
            created: (SessionDescription) -> Unit = {},
            applied: () -> Unit = {}
        ) = object : SdpObserver {
            override fun onCreateSuccess(sdp: SessionDescription) = enqueue { created(sdp) }
            override fun onSetSuccess() = enqueue(applied)
            override fun onCreateFailure(reason: String) = event("closed")
            override fun onSetFailure(reason: String) = event("closed")
        }

        fun start() {
            if (factory == null) {
                // A missing JNI bootstrap class aborts ART inside nativeLoad before
                // Kotlin can catch it. Fail this optional transport on the JVM first.
                app.classLoader.loadClass("org.jni_zero.JniZero")
                app.classLoader.loadClass("org.jni_zero.CommonApis")
                PeerConnectionFactory.initialize(
                    PeerConnectionFactory.InitializationOptions.builder(app).createInitializationOptions()
                )
                factory = PeerConnectionFactory.builder().createPeerConnectionFactory()
            }
            val servers = listOf("stun:stun.cloudflare.com:3478", "stun:stun.l.google.com:19302")
                .map { PeerConnection.IceServer.builder(it).createIceServer() }
            val pc = checkNotNull(factory!!.createPeerConnection(PeerConnection.RTCConfiguration(servers), this))
            peer = pc
            channel = checkNotNull(pc.createDataChannel("roam.rpc.v1", DataChannel.Init()))
            channel!!.registerObserver(this)
            pc.createOffer(observer(created = { offer ->
                val lines = offer.description.lineSequence()
                require(lines.single { it.startsWith("m=") }.startsWith("m=application "))
                mid = lines.single { it.startsWith("a=mid:") }.removePrefix("a=mid:")
                pc.setLocalDescription(observer(applied = {
                    offered = true
                    event("offer", offer.description)
                    outgoing.forEach { event("ice", it) }
                    outgoing.clear()
                }), offer)
            }), MediaConstraints())
        }

        fun answer(data: String) {
            require(offered && !answered && data.length <= 16384)
            peer!!.setRemoteDescription(observer(applied = {
                answered = true
                incoming.forEach { ice(it) }
                incoming.clear()
            }), SessionDescription(SessionDescription.Type.ANSWER, data))
        }

        fun ice(data: String) {
            require(data.length <= 1024 && data.startsWith("candidate:"))
            if (answered) peer!!.addIceCandidate(IceCandidate(mid, 0, data))
            else if (incoming.size < 64) incoming.add(data)
        }

        fun send(data: String): Boolean {
            val dc = channel ?: return false
            val bytes = data.toByteArray()
            return bytes.size <= 12288 && dc.state() == DataChannel.State.OPEN &&
                dc.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), false))
        }

        fun close() {
            current = null
            channel?.unregisterObserver()
            channel?.dispose()
            peer?.dispose()
        }

        override fun onIceCandidate(candidate: IceCandidate) = enqueue {
            if (offered) event("ice", candidate.sdp)
            else if (outgoing.size < 64) outgoing.add(candidate.sdp)
        }
        override fun onMessage(buffer: DataChannel.Buffer) {
            if (buffer.binary || buffer.data.remaining() > 12288) return
            val bytes = ByteArray(buffer.data.remaining())
            buffer.data.get(bytes)
            event("message", String(bytes, Charsets.UTF_8))
        }
        override fun onStateChange() = enqueue {
            when (channel?.state()) {
                DataChannel.State.OPEN -> event("open")
                DataChannel.State.CLOSED, DataChannel.State.CLOSING -> event("closed")
                else -> Unit
            }
        }
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) {
            if (state == PeerConnection.IceConnectionState.DISCONNECTED ||
                state == PeerConnection.IceConnectionState.FAILED) event("closed")
        }
        override fun onBufferedAmountChange(amount: Long) {}
        override fun onIceCandidatesRemoved(candidates: Array<IceCandidate>) {}
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) {}
        override fun onIceConnectionReceivingChange(receiving: Boolean) {}
        override fun onSignalingChange(state: PeerConnection.SignalingState) {}
        override fun onDataChannel(channel: DataChannel) {}
        override fun onRenegotiationNeeded() {}
        override fun onAddStream(stream: MediaStream) {}
        override fun onRemoveStream(stream: MediaStream) {}
    }
}
