package dev.gabkit.glue;

import android.os.Bundle;

import com.google.firebase.analytics.FirebaseAnalytics;
import com.google.firebase.analytics.FirebaseAnalytics.ConsentStatus;
import com.google.firebase.analytics.FirebaseAnalytics.ConsentType;

import java.util.EnumMap;
import java.util.Map;

/** Firebase Analytics, called on GkFirebase's worker only. */
final class GkFirebaseAnalytics {
    private static FirebaseAnalytics analytics;

    private GkFirebaseAnalytics() {}

    private static FirebaseAnalytics get() {
        if (analytics == null) analytics = FirebaseAnalytics.getInstance(GkContext.context().getApplicationContext());
        return analytics;
    }

    static void log(String name, Bundle params) {
        get().logEvent(name, params);
    }

    static void userId(String id) {
        get().setUserId(id);
    }

    static void userProperty(String name, String value) {
        get().setUserProperty(name, value);
    }

    /** Null leaves a type unchanged. */
    static void consent(Boolean analyticsStorage, Boolean adStorage, Boolean adUserData, Boolean adPersonalization) {
        Map<ConsentType, ConsentStatus> map = new EnumMap<>(ConsentType.class);
        put(map, ConsentType.ANALYTICS_STORAGE, analyticsStorage);
        put(map, ConsentType.AD_STORAGE, adStorage);
        put(map, ConsentType.AD_USER_DATA, adUserData);
        put(map, ConsentType.AD_PERSONALIZATION, adPersonalization);
        if (!map.isEmpty()) get().setConsent(map);
    }

    private static void put(Map<ConsentType, ConsentStatus> map, ConsentType type, Boolean granted) {
        if (granted != null) map.put(type, granted ? ConsentStatus.GRANTED : ConsentStatus.DENIED);
    }

    static void collection(boolean on) {
        get().setAnalyticsCollectionEnabled(on);
    }

    static void adImpression(String network, String format, String adUnit, double revenue) {
        Bundle params = new Bundle();
        params.putString(FirebaseAnalytics.Param.AD_PLATFORM, "appLovin");
        params.putString(FirebaseAnalytics.Param.AD_SOURCE, network);
        params.putString(FirebaseAnalytics.Param.AD_FORMAT, format);
        params.putString(FirebaseAnalytics.Param.AD_UNIT_NAME, adUnit);
        params.putDouble(FirebaseAnalytics.Param.VALUE, revenue);
        params.putString(FirebaseAnalytics.Param.CURRENCY, "USD");
        get().logEvent(FirebaseAnalytics.Event.AD_IMPRESSION, params);
    }
}
