package dev.gabkit.glue;

import com.applovin.mediation.MaxAd;

/** No revenue forward: the game sees the revenue event only (gk_host.ads). */
final class GkAdsRevenue {
    private GkAdsRevenue() {}

    static void forward(MaxAd ad) {}
}
