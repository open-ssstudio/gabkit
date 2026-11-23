package dev.gabkit.consumer.sdk;

import android.content.Context;

import com.android.billingclient.api.BillingClient;
import com.applovin.sdk.AppLovinSdk;

/** Fixture glue: names one class of each SDK so R8 has to keep both. Game code calls it through JNI. */
public final class SdkGlue {
    private SdkGlue() {}

    public static String describe(Context context) {
        BillingClient.Builder billing = BillingClient.newBuilder(context);
        return BillingClient.class.getName() + " " + AppLovinSdk.class.getName() + " " + (billing != null)
            + " " + AppLovinSdk.getInstance(context);
    }
}
