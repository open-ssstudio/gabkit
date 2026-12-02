package dev.gabkit.glue;

import com.applovin.mediation.MaxAd;

/** MAX impression revenue forwarded to Firebase as ad_impression (Glue.firebase.forward_ad_revenue). */
final class GkAdsRevenue {
    private GkAdsRevenue() {}

    static void forward(MaxAd ad) {
        GkFirebase.adImpression(ad.getNetworkName(), ad.getFormat().getLabel(), ad.getAdUnitId(), ad.getRevenue());
    }
}
