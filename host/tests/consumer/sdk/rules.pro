# The glue is reached from native code, so R8 cannot see its entry point.
-keep class dev.gabkit.consumer.sdk.SdkGlue { public static *; }
-keep class dev.gabkit.consumer.sdk.KotlinGlue { public static *; }
