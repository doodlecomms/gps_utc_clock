# Release builds shrink and rename code (R8). Hamlib's native code calls back
# into these classes by name over JNI, which R8 can't see, so keep them as is.
# Without this, libhamlib fails to load in release builds (JNI_ERR).
-keep class com.k1jsc.gps_utc_clock.RigUsbSerial { *; }
-keep class com.k1jsc.gps_utc_clock.HamlibNative { *; }
-keepclasseswithmembernames class * {
    native <methods>;
}
