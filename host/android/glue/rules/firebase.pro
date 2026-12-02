# GabKit Firebase glue: native code calls these static methods through JNI (host/src/glue_methods.zig).
-keep class dev.gabkit.glue.GkFirebase { public static *; }
# Crashlytics groups non-fatals by these types' names.
-keepnames class dev.gabkit.glue.GkFirebaseCrashlytics$GkError
-keepnames class dev.gabkit.glue.GkFirebaseCrashlytics$GkFreeze
-keepnames class dev.gabkit.glue.GkFirebaseCrashlytics$GkExit
