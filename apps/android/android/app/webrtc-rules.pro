# Native WebRTC resolves its Java callbacks by name through JNI.
-keep class org.webrtc.** { *; }
# JNI_OnLoad resolves these callbacks by name. The SDK omits the optional
# JniZeroJni backend for the public setJniClassLoader API.
-keep class org.jni_zero.JniZero { private static <methods>; }
-keep class org.jni_zero.CommonApis { *; }
