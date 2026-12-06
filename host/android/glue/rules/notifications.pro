# GabKit notifications glue: native code calls these static methods through JNI (host/src/glue_methods.zig).
-keep class dev.gabkit.glue.GkNotifications { public static *; }
-keep class dev.gabkit.glue.GkContext { public static *; }
