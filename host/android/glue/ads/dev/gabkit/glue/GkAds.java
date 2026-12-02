package dev.gabkit.glue;

import android.app.Activity;
import android.net.Uri;

import com.applovin.mediation.MaxAd;
import com.applovin.mediation.MaxAdRevenueListener;
import com.applovin.mediation.MaxError;
import com.applovin.mediation.MaxReward;
import com.applovin.mediation.MaxRewardedAdListener;
import com.applovin.mediation.ads.MaxInterstitialAd;
import com.applovin.mediation.ads.MaxRewardedAd;
import com.applovin.sdk.AppLovinMediationProvider;
import com.applovin.sdk.AppLovinSdk;
import com.applovin.sdk.AppLovinSdkConfiguration;
import com.applovin.sdk.AppLovinSdkInitializationConfiguration;
import com.applovin.sdk.AppLovinSdkSettings;
import com.applovin.sdk.AppLovinTermsAndPrivacyPolicyFlowSettings;

import java.util.ArrayList;
import java.util.List;

/**
 * AppLovin MAX glue (docs/ads.md, docs/host.md "AppLovin MAX host"). Native code (host/src/ads_android.zig) calls the
 * static methods from the SDL thread and drains {@link #poll()} each frame. Everything runs on the UI thread; MAX
 * callbacks only push records (tags in glue_wire.zig). Retry and backoff live in the game-side controller
 * (host/src/ads.zig): this class loads when told.
 *
 * Consent: {@link #init} enables MAX's Terms and Privacy Policy flow (Google UMP for GDPR users) before
 * {@code initialize}; the SDK shows it during initialization and calls back when the user finished, and only then is
 * "ready" pushed, so the game cannot load an ad before consent.
 */
public final class GkAds {
    private static final GkQueue QUEUE = new GkQueue();

    // UI thread only from here.
    private static AppLovinSdk sdk;
    private static boolean initialized;
    private static boolean privacyOptionsAllowed;
    private static MaxRewardedAd rewarded;
    private static MaxInterstitialAd interstitial;
    private static String rewardedUnit = "";
    private static String interstitialUnit = "";

    private GkAds() {}

    /** Next record for the game thread, or null. */
    public static byte[] poll() {
        return QUEUE.poll();
    }

    /**
     * Initializes the SDK once. {@code config} is {@code key=value} entries separated by U+001F:
     * sdk_key, rewarded_unit, interstitial_unit, privacy_policy_url, terms_url, user_id, test_device_ids (comma
     * separated advertising ids), debug_geography (gdpr or other), verbose (1), gdpr_alert (1).
     */
    public static void init(String config) {
        GkContext.ui(() -> initNow(config));
    }

    private static String value(List<String[]> entries, String key) {
        for (String[] e : entries) if (e[0].equals(key)) return e[1];
        return "";
    }

    private static void initNow(String config) {
        if (sdk != null) return;
        List<String[]> entries = new ArrayList<>();
        for (String entry : config.split(String.valueOf(GkQueue.SEP))) {
            int eq = entry.indexOf('=');
            if (eq > 0) entries.add(new String[] { entry.substring(0, eq), entry.substring(eq + 1) });
        }
        String sdkKey = value(entries, "sdk_key");
        if (sdkKey.isEmpty()) {
            QUEUE.push("init_failed", "no sdk key");
            return;
        }
        rewardedUnit = value(entries, "rewarded_unit");
        interstitialUnit = value(entries, "interstitial_unit");
        sdk = AppLovinSdk.getInstance(GkContext.context().getApplicationContext());
        AppLovinSdkSettings settings = sdk.getSettings();
        settings.setVerboseLogging(value(entries, "verbose").equals("1"));
        String userId = value(entries, "user_id");
        if (!userId.isEmpty()) settings.setUserIdentifier(userId);

        // The consent flow must be configured before initialize. The privacy policy URL is required by MAX.
        AppLovinTermsAndPrivacyPolicyFlowSettings flow = settings.getTermsAndPrivacyPolicyFlowSettings();
        String policy = value(entries, "privacy_policy_url");
        if (!policy.isEmpty()) {
            flow.setEnabled(true);
            flow.setPrivacyPolicyUri(Uri.parse(policy));
            String terms = value(entries, "terms_url");
            if (!terms.isEmpty()) flow.setTermsOfServiceUri(Uri.parse(terms));
            flow.setShowTermsAndPrivacyPolicyAlertInGdpr(value(entries, "gdpr_alert").equals("1"));
            String geography = value(entries, "debug_geography");
            if (geography.equals("gdpr")) flow.setDebugUserGeography(AppLovinSdkConfiguration.ConsentFlowUserGeography.GDPR);
            else if (geography.equals("other")) flow.setDebugUserGeography(AppLovinSdkConfiguration.ConsentFlowUserGeography.OTHER);
        }

        AppLovinSdkInitializationConfiguration.Builder builder = AppLovinSdkInitializationConfiguration
            .builder(sdkKey, GkContext.context().getApplicationContext())
            .setMediationProvider(AppLovinMediationProvider.MAX);
        List<String> adUnits = new ArrayList<>();
        if (!rewardedUnit.isEmpty()) adUnits.add(rewardedUnit);
        if (!interstitialUnit.isEmpty()) adUnits.add(interstitialUnit);
        if (!adUnits.isEmpty()) builder.setAdUnitIds(adUnits);
        String testDevices = value(entries, "test_device_ids");
        if (!testDevices.isEmpty()) {
            List<String> ids = new ArrayList<>();
            for (String id : testDevices.split(",")) if (!id.trim().isEmpty()) ids.add(id.trim());
            builder.setTestDeviceAdvertisingIds(ids);
        }
        sdk.initialize(builder.build(), configuration -> GkContext.ui(() -> initialized(configuration)));
    }

    private static void initialized(AppLovinSdkConfiguration configuration) {
        initialized = true;
        Activity activity = GkContext.activity();
        android.content.Context context = activity != null ? activity : GkContext.context();
        if (!rewardedUnit.isEmpty()) {
            rewarded = MaxRewardedAd.getInstance(rewardedUnit, context);
            Listener listener = new Listener("rewarded");
            rewarded.setListener(listener);
            rewarded.setRevenueListener(listener);
        }
        if (!interstitialUnit.isEmpty()) {
            interstitial = new MaxInterstitialAd(interstitialUnit, context);
            Listener listener = new Listener("interstitial");
            interstitial.setListener(listener);
            interstitial.setRevenueListener(listener);
        }
        // AppLovin: the privacy options entry is for GDPR users only (reopening the form resets consent).
        privacyOptionsAllowed = sdk.getCmpService().hasSupportedCmp()
            && configuration.getConsentFlowUserGeography() == AppLovinSdkConfiguration.ConsentFlowUserGeography.GDPR;
        // geography: unknown, gdpr or other. consent: the dialog state (unknown, applies, does_not_apply).
        QUEUE.push("ready",
            configuration.getConsentFlowUserGeography().name().toLowerCase(java.util.Locale.ROOT),
            configuration.getConsentDialogState().name().toLowerCase(java.util.Locale.ROOT),
            configuration.isTestModeEnabled() ? "1" : "0",
            sdk.getCmpService().hasSupportedCmp() ? "1" : "0");
    }

    /** Loads one ad. {@code format} is "rewarded" or "interstitial". Answers "loaded" or "load_failed". */
    public static void load(String format) {
        GkContext.ui(() -> {
            if (!initialized) {
                QUEUE.push("load_failed", format, "-1", "not initialized");
            } else if (format.equals("rewarded") && rewarded != null) {
                rewarded.loadAd();
            } else if (format.equals("interstitial") && interstitial != null) {
                interstitial.loadAd();
            } else {
                QUEUE.push("load_failed", format, "-3", "no ad unit for this format");
            }
        });
    }

    /**
     * Shows a loaded ad. {@code customData} reaches the server-to-server callback as {CUSTOM_DATA} (docs/ads.md).
     * Answers "displayed", "display_failed", "clicked", "reward" (rewarded only) and "hidden".
     */
    public static void show(String format, String placement, String customData) {
        GkContext.ui(() -> {
            Activity activity = GkContext.activity();
            String place = placement.isEmpty() ? null : placement;
            String custom = customData.isEmpty() ? null : customData;
            if (activity == null) {
                QUEUE.push("display_failed", format, "-4", "no activity");
            } else if (format.equals("rewarded") && rewarded != null && rewarded.isReady()) {
                rewarded.showAd(place, custom, activity);
            } else if (format.equals("interstitial") && interstitial != null && interstitial.isReady()) {
                interstitial.showAd(place, custom, activity);
            } else {
                QUEUE.push("display_failed", format, "-2", "not ready");
            }
        });
    }

    /** Sets the user id that MAX sends as {USER_ID} in server-to-server callbacks. Takes effect for later loads. */
    public static void setUserId(String userId) {
        GkContext.ui(() -> {
            if (sdk != null) sdk.getSettings().setUserIdentifier(userId);
        });
    }

    /** Shows the consent form again (GDPR re-consent). Answers "cmp_done". */
    public static void showPrivacyOptions() {
        GkContext.ui(() -> {
            Activity activity = GkContext.activity();
            if (!initialized || activity == null || !privacyOptionsAllowed) {
                QUEUE.push("cmp_done", "0", "-1", "not available");
                return;
            }
            sdk.getCmpService().showCmpForExistingUser(activity, error -> {
                if (error == null) QUEUE.push("cmp_done", "1", "0", "");
                else QUEUE.push("cmp_done", "0", error.getCode().name(), error.getMessage());
            });
        });
    }

    /** Opens the MAX mediation debugger (consent state, test mode, adapters). */
    public static void showDebugger() {
        GkContext.ui(() -> {
            if (initialized) sdk.showMediationDebugger();
        });
    }

    private static final class Listener implements MaxRewardedAdListener, MaxAdRevenueListener {
        private final String format;

        Listener(String format) {
            this.format = format;
        }

        @Override
        public void onAdLoaded(MaxAd ad) {
            QUEUE.push("loaded", format);
        }

        @Override
        public void onAdLoadFailed(String adUnitId, MaxError error) {
            QUEUE.push("load_failed", format, Integer.toString(error.getCode()), error.getMessage());
        }

        @Override
        public void onAdDisplayed(MaxAd ad) {
            QUEUE.push("displayed", format);
        }

        @Override
        public void onAdDisplayFailed(MaxAd ad, MaxError error) {
            QUEUE.push("display_failed", format, Integer.toString(error.getCode()), error.getMessage());
        }

        @Override
        public void onAdClicked(MaxAd ad) {
            QUEUE.push("clicked", format);
        }

        @Override
        public void onAdHidden(MaxAd ad) {
            QUEUE.push("hidden", format);
        }

        @Override
        public void onUserRewarded(MaxAd ad, MaxReward reward) {
            QUEUE.push("reward", format, reward.getLabel(), Integer.toString(reward.getAmount()));
        }

        /** One paid impression: revenue in USD (-1 when MAX has no value), precision "publisher_defined", "exact",
         *  "estimated" or "undefined". Also Firebase's ad_impression when the firebase glue forwards it. */
        @Override
        public void onAdRevenuePaid(MaxAd ad) {
            QUEUE.push("revenue", format, ad.getNetworkName(), ad.getAdUnitId(), ad.getPlacement(),
                Double.toString(ad.getRevenue()), ad.getRevenuePrecision());
            GkAdsRevenue.forward(ad);
        }
    }
}
