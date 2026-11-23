# GabKit credential storage: native code calls these static methods through JNI (host/src/glue_methods.zig).
-keep class dev.gabkit.glue.GkCredentials { public static *; }
-keep class dev.gabkit.glue.GkContext { public static *; }
