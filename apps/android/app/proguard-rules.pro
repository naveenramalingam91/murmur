# Keep UniFFI generated Kotlin bindings and JNA native bridge intact in release builds
-keep class uniffi.murmur_ffi.** { *; }
-keep interface uniffi.murmur_ffi.** { *; }
-keep class com.sun.jna.** { *; }
-keep class * implements com.sun.jna.** { *; }
-dontwarn java.awt.**
-dontwarn com.sun.jna.**
