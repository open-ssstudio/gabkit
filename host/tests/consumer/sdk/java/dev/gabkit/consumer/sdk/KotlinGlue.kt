package dev.gabkit.consumer.sdk

/** Fixture: Kotlin glue compiles beside the Java glue and calls it. */
object KotlinGlue {
    @JvmStatic
    fun describe(context: android.content.Context): String = "kotlin:" + SdkGlue.describe(context)
}
