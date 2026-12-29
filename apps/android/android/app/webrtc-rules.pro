# Native WebRTC resolves its Java callbacks by name through JNI.
-keep class org.webrtc.** { *; }
# JNI_OnLoad resolves the SDK's generated bridge before creating a peer.
-keep class org.jni_zero.** { *; }
