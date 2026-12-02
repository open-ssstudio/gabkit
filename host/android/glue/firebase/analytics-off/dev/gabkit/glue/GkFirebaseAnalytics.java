package dev.gabkit.glue;

import android.os.Bundle;

/** Glue.firebase.analytics off: no Analytics SDK, every call does nothing. */
final class GkFirebaseAnalytics {
    private GkFirebaseAnalytics() {}

    static void log(String name, Bundle params) {}

    static void userId(String id) {}

    static void userProperty(String name, String value) {}

    static void consent(Boolean analyticsStorage, Boolean adStorage, Boolean adUserData, Boolean adPersonalization) {}

    static void collection(boolean on) {}

    static void adImpression(String network, String format, String adUnit, double revenue) {}
}
