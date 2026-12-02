package dev.gabkit.glue;

import android.os.Bundle;
import android.util.GkLogStub;

/** Records GkFirebase's Analytics calls. */
final class GkFirebaseAnalytics {
    static void log(String name, Bundle params) { GkLogStub.calls.append("event ").append(name).append(';'); }

    static void userId(String id) { GkLogStub.calls.append("user ").append(id).append(';'); }

    static void userProperty(String name, String value) {
        GkLogStub.calls.append("prop ").append(name).append('=').append(value).append(';');
    }

    static void consent(Boolean analyticsStorage, Boolean adStorage, Boolean adUserData, Boolean adPersonalization) {
        GkLogStub.calls.append("consent ").append(analyticsStorage).append(';');
    }

    static void collection(boolean on) { GkLogStub.calls.append("collection ").append(on).append(';'); }

    static void adImpression(String network, String format, String adUnit, double revenue) {
        GkLogStub.calls.append("ad ").append(revenue).append(';');
    }
}
