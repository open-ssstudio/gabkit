package dev.gabkit.glue;

import android.app.Activity;

import com.android.billingclient.api.AcknowledgePurchaseParams;
import com.android.billingclient.api.BillingClient;
import com.android.billingclient.api.BillingClient.BillingResponseCode;
import com.android.billingclient.api.BillingClientStateListener;
import com.android.billingclient.api.BillingFlowParams;
import com.android.billingclient.api.BillingResult;
import com.android.billingclient.api.ConsumeParams;
import com.android.billingclient.api.PendingPurchasesParams;
import com.android.billingclient.api.ProductDetails;
import com.android.billingclient.api.Purchase;
import com.android.billingclient.api.QueryProductDetailsParams;
import com.android.billingclient.api.QueryPurchasesParams;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Play Billing glue for gk_store's host commands (docs/store.md, docs/host.md "Play Billing host"). Native code
 * (host/src/store_android.zig) calls the static methods from the SDL thread and drains {@link #poll()} each frame.
 * Every method posts to the UI thread, where all Billing state lives; Billing callbacks only push records onto the
 * queue (see GkQueue for the record format and glue_wire.zig for the tags).
 *
 * Ops that need the billing service wait while it connects and fail (as the matching "done" record with ok=0, or a
 * failed result) when it is down; reconnecting uses exponential backoff, 1 s doubling to 60 s.
 */
public final class GkBilling {
    private static final GkQueue QUEUE = new GkQueue();
    private static final long MAX_BACKOFF_MS = 60_000;

    private static final int DISCONNECTED = 0;
    private static final int CONNECTING = 1;
    private static final int READY = 2;

    // UI thread only from here.
    private static BillingClient client;
    private static int state = DISCONNECTED;
    private static int attempt;
    private static boolean launching;
    private static String launchProduct = "";
    private static final Map<String, String> productTypes = new HashMap<>(); // product id -> INAPP or SUBS
    private static final java.util.Set<String> consumables = new java.util.HashSet<>(); // product ids sold as consumables
    private static final Map<String, ProductDetails> details = new HashMap<>();
    private static final Map<String, String> offerTokens = new HashMap<>(); // subscription product id -> offer token
    private static final Map<String, Purchase> purchases = new HashMap<>(); // store transaction id -> purchase
    private static final List<Op> waiting = new ArrayList<>();
    private static final Runnable RECONNECT = GkBilling::connect;
    /** Grace after the app returns to the foreground for the purchase listener to answer a sheet that closed. */
    private static final long SHEET_GRACE_MS = 4000;
    private static final Runnable SHEET_TIMEOUT = GkBilling::sheetTimedOut;

    private GkBilling() {}

    private interface Op {
        void run();

        /** The service is unavailable; answer the host so its order machine moves on. */
        void fail(int code);
    }

    /** Next record for the game thread, or null. */
    public static byte[] poll() {
        return QUEUE.poll();
    }

    /**
     * Starts Billing once. {@code spec} is {@code product_id=consumable|inapp|subs} entries separated by commas: the
     * catalogue the game sells ({@code inapp} is a non-consumable). Calling it again only adds unseen products.
     */
    public static void start(String spec) {
        GkContext.ui(() -> {
            for (String entry : spec.split(",")) {
                int eq = entry.indexOf('=');
                if (eq <= 0) continue;
                String kind = entry.substring(eq + 1).trim();
                String id = entry.substring(0, eq).trim();
                productTypes.put(id, kind.equals("subs") ? BillingClient.ProductType.SUBS : BillingClient.ProductType.INAPP);
                if (kind.equals("consumable")) consumables.add(id);
            }
            if (client != null) return;
            client = BillingClient.newBuilder(GkContext.context().getApplicationContext())
                .setListener(GkBilling::onPurchasesUpdated)
                .enablePendingPurchases(PendingPurchasesParams.newBuilder().enableOneTimeProducts().build())
                .build();
            connect();
        });
    }

    // ---- connection ----------------------------------------------------------------------------------------

    private static void connect() {
        if (client == null || state == CONNECTING) return;
        GkContext.cancel(RECONNECT);
        state = CONNECTING;
        client.startConnection(new BillingClientStateListener() {
            @Override
            public void onBillingSetupFinished(BillingResult result) {
                GkContext.ui(() -> setupFinished(result.getResponseCode()));
            }

            @Override
            public void onBillingServiceDisconnected() {
                GkContext.ui(() -> {
                    if (state == CONNECTING) return; // the setup callback of the new attempt decides
                    lost(BillingResponseCode.SERVICE_DISCONNECTED);
                });
            }
        });
    }

    private static void setupFinished(int code) {
        if (code != BillingResponseCode.OK) {
            lost(code);
            return;
        }
        state = READY;
        attempt = 0;
        QUEUE.push("connection", "ready", "0");
        List<Op> run = new ArrayList<>(waiting);
        waiting.clear();
        for (Op op : run) op.run();
    }

    private static void lost(int code) {
        state = DISCONNECTED;
        QUEUE.push("connection", "lost", Integer.toString(code));
        List<Op> failed = new ArrayList<>(waiting);
        waiting.clear();
        for (Op op : failed) op.fail(code);
        // 1 s, 2 s, 4 s ... 60 s. A permanently unavailable service (no Play Store) keeps retrying at the cap.
        long delay = Math.min(MAX_BACKOFF_MS, 1000L << Math.min(attempt, 6));
        attempt++;
        GkContext.cancel(RECONNECT);
        GkContext.uiDelayed(RECONNECT, delay);
    }

    private static void whenReady(Op op) {
        if (client == null) {
            op.fail(BillingResponseCode.SERVICE_DISCONNECTED);
        } else if (state == READY && client.isReady()) {
            op.run();
        } else if (state == CONNECTING) {
            waiting.add(op);
        } else {
            op.fail(BillingResponseCode.SERVICE_DISCONNECTED);
            attempt = 0;
            connect(); // a game action is a reason to try now rather than at the backoff time
        }
    }

    // ---- product details -----------------------------------------------------------------------------------

    /** Asks for the catalogue's prices. Answers one "product" record each, then "products_done". */
    public static void queryProducts() {
        GkContext.ui(() -> whenReady(new Op() {
            @Override
            public void run() {
                queryDetails();
            }

            @Override
            public void fail(int code) {
                QUEUE.push("products_done", "0", Integer.toString(code));
            }
        }));
    }

    private static void queryDetails() {
        String[] types = { BillingClient.ProductType.INAPP, BillingClient.ProductType.SUBS };
        int[] remaining = { 0 };
        boolean[] ok = { true };
        int[] firstError = { BillingResponseCode.OK };
        List<QueryProductDetailsParams> queries = new ArrayList<>();
        for (String type : types) {
            List<QueryProductDetailsParams.Product> list = new ArrayList<>();
            for (Map.Entry<String, String> e : productTypes.entrySet()) {
                if (!e.getValue().equals(type)) continue;
                list.add(QueryProductDetailsParams.Product.newBuilder().setProductId(e.getKey()).setProductType(type).build());
            }
            if (!list.isEmpty()) queries.add(QueryProductDetailsParams.newBuilder().setProductList(list).build());
        }
        if (queries.isEmpty()) {
            QUEUE.push("products_done", "1", "0");
            return;
        }
        remaining[0] = queries.size();
        for (QueryProductDetailsParams query : queries) {
            client.queryProductDetailsAsync(query, (result, response) -> GkContext.ui(() -> {
                if (result.getResponseCode() == BillingResponseCode.OK) {
                    for (ProductDetails d : response.getProductDetailsList()) emitProduct(d);
                } else {
                    ok[0] = false;
                    if (firstError[0] == BillingResponseCode.OK) firstError[0] = result.getResponseCode();
                }
                if (--remaining[0] == 0) QUEUE.push("products_done", ok[0] ? "1" : "0", Integer.toString(firstError[0]));
            }));
        }
    }

    private static void emitProduct(ProductDetails d) {
        String price = "";
        String currency = "";
        long micros = 0;
        boolean subscription = BillingClient.ProductType.SUBS.equals(d.getProductType());
        if (subscription) {
            List<ProductDetails.SubscriptionOfferDetails> offers = d.getSubscriptionOfferDetails();
            if (offers == null || offers.isEmpty()) return;
            // The base plan (no offer id) when there is one, else the first offer.
            ProductDetails.SubscriptionOfferDetails chosen = offers.get(0);
            for (ProductDetails.SubscriptionOfferDetails offer : offers) {
                if (offer.getOfferId() == null) {
                    chosen = offer;
                    break;
                }
            }
            List<ProductDetails.PricingPhase> phases = chosen.getPricingPhases().getPricingPhaseList();
            if (!phases.isEmpty()) {
                // The last phase is the recurring price; earlier ones are trials or introductory prices.
                ProductDetails.PricingPhase phase = phases.get(phases.size() - 1);
                price = phase.getFormattedPrice();
                currency = phase.getPriceCurrencyCode();
                micros = phase.getPriceAmountMicros();
            }
            offerTokens.put(d.getProductId(), chosen.getOfferToken());
        } else {
            ProductDetails.OneTimePurchaseOfferDetails offer = d.getOneTimePurchaseOfferDetails();
            if (offer == null) return;
            price = offer.getFormattedPrice();
            currency = offer.getPriceCurrencyCode();
            micros = offer.getPriceAmountMicros();
        }
        details.put(d.getProductId(), d);
        QUEUE.push("product", d.getProductId(), subscription ? "subs" : "inapp", d.getName(), price, currency, Long.toString(micros));
    }

    // ---- purchase ------------------------------------------------------------------------------------------

    /** Starts the purchase flow. {@code accountToken} becomes {@code obfuscatedAccountId} (empty: none). */
    public static void launch(String productId, String accountToken) {
        GkContext.ui(() -> whenReady(new Op() {
            @Override
            public void run() {
                launchNow(productId, accountToken);
            }

            @Override
            public void fail(int code) {
                pushFailed(productId, code);
            }
        }));
    }

    private static void launchNow(String productId, String accountToken) {
        ProductDetails d = details.get(productId);
        Activity activity = GkContext.activity();
        if (d == null || activity == null) {
            // No product details yet (the catalogue query has not answered) or no activity to show the sheet in.
            pushFailed(productId, d == null ? BillingResponseCode.ITEM_UNAVAILABLE : BillingResponseCode.ERROR);
            return;
        }
        if (launching) {
            // One purchase sheet at a time: a second launch would overwrite the first one's bookkeeping and strand its
            // order. Answer the new one at once; the coordinator frees its order.
            pushFailed(productId, BillingResponseCode.ERROR);
            return;
        }
        BillingFlowParams.ProductDetailsParams.Builder product = BillingFlowParams.ProductDetailsParams.newBuilder().setProductDetails(d);
        String offer = offerTokens.get(productId);
        if (offer != null) product.setOfferToken(offer);
        BillingFlowParams.Builder params = BillingFlowParams.newBuilder().setProductDetailsParamsList(java.util.Collections.singletonList(product.build()));
        if (accountToken != null && !accountToken.isEmpty()) params.setObfuscatedAccountId(accountToken);
        launching = true;
        launchProduct = productId;
        GkContext.cancel(SHEET_TIMEOUT); // a stale timer from an earlier sheet must not end this one
        BillingResult result = client.launchBillingFlow(activity, params.build());
        if (result.getResponseCode() != BillingResponseCode.OK) {
            launching = false;
            if (result.getResponseCode() == BillingResponseCode.USER_CANCELED) pushResult("cancelled", "purchase", productId, "", "", 0, 0, false);
            else pushFailed(productId, result.getResponseCode());
        }
    }

    /**
     * The app is back in the foreground (native {@code Host.onForeground}). When a purchase sheet is still marked open
     * and the listener has not answered, give it a few seconds, then answer the order as cancelled so it does not stay
     * launching (ProductBusy) until the app restarts. A purchase that completes later still arrives as a store update.
     */
    public static void onForeground() {
        GkContext.ui(() -> {
            if (!launching) return;
            GkContext.cancel(SHEET_TIMEOUT);
            GkContext.uiDelayed(SHEET_TIMEOUT, SHEET_GRACE_MS);
        });
    }

    private static void sheetTimedOut() {
        if (!launching) return;
        launching = false;
        pushResult("cancelled", "purchase", launchProduct, "", "", 0, 0, false);
    }

    private static void onPurchasesUpdated(BillingResult result, List<Purchase> list) {
        GkContext.ui(() -> {
            int code = result.getResponseCode();
            if (code == BillingResponseCode.OK && (list == null || list.isEmpty())) {
                // A success with no purchase answers nothing: end the sheet, or the order would wait forever.
                if (launching) {
                    launching = false;
                    pushFailed(launchProduct, BillingResponseCode.ERROR);
                }
                return;
            }
            if (code == BillingResponseCode.OK && list != null) {
                boolean answered = false;
                for (Purchase p : list) {
                    boolean own = launching && !p.getProducts().isEmpty() && p.getProducts().get(0).equals(launchProduct);
                    emitPurchase(p, own ? "purchase" : "store_update", false);
                    answered |= own;
                }
                // Unrelated purchases (an approved pending one, another device) do not answer the sheet in flight:
                // only its own product, or an error, ends it.
                if (answered) {
                    launching = false;
                    GkContext.cancel(SHEET_TIMEOUT);
                }
                return;
            }
            if (!launching) return; // an error with no purchase of ours in flight has nothing to answer
            launching = false;
            if (code == BillingResponseCode.USER_CANCELED) pushResult("cancelled", "purchase", launchProduct, "", "", 0, 0, false);
            else pushFailed(launchProduct, code);
        });
    }

    /** Pushes the "result" record for one purchase and remembers it for finish. */
    private static void emitPurchase(Purchase p, String origin, boolean unfinishedOnly) {
        // A purchase of several products is not sold here: the first one stands for it (assumed, docs/host.md).
        List<String> products = p.getProducts();
        if (products.isEmpty()) return;
        String product = products.get(0);
        if (p.getPurchaseState() == Purchase.PurchaseState.PENDING) {
            // A pending purchase has no order id yet; the approval arrives later as a purchase (store_update).
            pushResult("pending", origin, product, "", "", 0, 0, false);
        } else if (p.getPurchaseState() == Purchase.PurchaseState.PURCHASED) {
            String txn = transactionId(p);
            purchases.put(txn, p);
            // An acknowledged non-consumable or subscription is finished. An acknowledged consumable is not: it must still
            // be consumed (the coordinator consumes it) before the player can buy that pack again.
            if (unfinishedOnly && p.isAcknowledged() && !consumables.contains(product)) return;
            pushResult("purchased", origin, product, txn, p.getPurchaseToken(), 0, 0, p.isAcknowledged());
        }
    }

    private static String transactionId(Purchase p) {
        String order = p.getOrderId();
        return order != null && !order.isEmpty() ? order : p.getPurchaseToken();
    }

    private static void pushFailed(String product, int code) {
        pushResult("failed", "purchase", product, "", "", errorKind(code), code, false);
    }

    private static void pushResult(String kind, String origin, String product, String txn, String payload, int errorKind, int code, boolean acknowledged) {
        QUEUE.push("result", kind, origin, product, txn, payload, kindName(errorKind), Integer.toString(code), acknowledged ? "1" : "0");
    }

    // Order matches gk_store StoreErrorKind (glue_wire.zig parses the names).
    private static final String[] ERROR_KINDS = { "unknown", "network", "billing_unavailable", "item_unavailable", "already_owned", "developer_error", "payment_declined" };

    private static String kindName(int kind) {
        return ERROR_KINDS[kind];
    }

    private static int errorKind(int code) {
        switch (code) {
            case BillingResponseCode.SERVICE_UNAVAILABLE:
            case BillingResponseCode.NETWORK_ERROR:
            case BillingResponseCode.SERVICE_DISCONNECTED:
            case BillingResponseCode.SERVICE_TIMEOUT:
                return 1;
            case BillingResponseCode.BILLING_UNAVAILABLE:
            case BillingResponseCode.FEATURE_NOT_SUPPORTED:
                return 2;
            case BillingResponseCode.ITEM_UNAVAILABLE:
                return 3;
            case BillingResponseCode.ITEM_ALREADY_OWNED:
                return 4;
            case BillingResponseCode.DEVELOPER_ERROR:
                return 5;
            default:
                return 0;
        }
    }

    // ---- finish --------------------------------------------------------------------------------------------

    /** mode: 0 consume, 1 acknowledge, 2 discard (gk_store FinishMode). Answers "finish_done". */
    public static void finish(String transactionId, int mode) {
        GkContext.ui(() -> {
            if (mode == 2) { // Play refunds an unacknowledged purchase by itself; do nothing, report done.
                QUEUE.push("finish_done", transactionId, "1");
                return;
            }
            Purchase p = purchases.get(transactionId);
            if (p == null) { // finished earlier or gone: nothing left to do
                QUEUE.push("finish_done", transactionId, "1");
                return;
            }
            whenReady(new Op() {
                @Override
                public void run() {
                    finishNow(transactionId, p, mode);
                }

                @Override
                public void fail(int code) {
                    QUEUE.push("finish_done", transactionId, "0");
                }
            });
        });
    }

    private static void finishNow(String transactionId, Purchase p, int mode) {
        if (mode == 0) {
            ConsumeParams params = ConsumeParams.newBuilder().setPurchaseToken(p.getPurchaseToken()).build();
            client.consumeAsync(params, (result, token) -> GkContext.ui(() -> finished(transactionId, result.getResponseCode())));
        } else if (p.isAcknowledged()) {
            QUEUE.push("finish_done", transactionId, "1");
        } else {
            AcknowledgePurchaseParams params = AcknowledgePurchaseParams.newBuilder().setPurchaseToken(p.getPurchaseToken()).build();
            client.acknowledgePurchase(params, result -> GkContext.ui(() -> finished(transactionId, result.getResponseCode())));
        }
    }

    private static void finished(String transactionId, int code) {
        // Not owned means already consumed or refunded: nothing left to finish, which the coordinator wants as ok.
        boolean ok = code == BillingResponseCode.OK || code == BillingResponseCode.ITEM_NOT_OWNED || code == BillingResponseCode.ITEM_ALREADY_OWNED;
        if (ok) purchases.remove(transactionId);
        QUEUE.push("finish_done", transactionId, ok ? "1" : "0");
    }

    // ---- unfinished and restore ----------------------------------------------------------------------------

    /**
     * Reports every purchase the store still holds unfinished (INAPP and SUBS, pending ones included; acknowledged
     * non-consumables and subscriptions are finished and left out, acknowledged consumables are not) as "result" records with origin unfinished, then "unfinished_done".
     */
    public static void queryUnfinished() {
        GkContext.ui(() -> whenReady(new Op() {
            @Override
            public void run() {
                queryOwned("unfinished", true, "unfinished_done");
            }

            @Override
            public void fail(int code) {
                QUEUE.push("unfinished_done", "0");
            }
        }));
    }

    /** Reports every owned purchase as origin restore, then "restore_done". */
    public static void restore() {
        GkContext.ui(() -> whenReady(new Op() {
            @Override
            public void run() {
                queryOwned("restore", false, "restore_done");
            }

            @Override
            public void fail(int code) {
                QUEUE.push("restore_done", "0");
            }
        }));
    }

    private static void queryOwned(String origin, boolean unfinishedOnly, String done) {
        String[] types = { BillingClient.ProductType.INAPP, BillingClient.ProductType.SUBS };
        int[] remaining = { types.length };
        boolean[] ok = { true };
        for (String type : types) {
            client.queryPurchasesAsync(QueryPurchasesParams.newBuilder().setProductType(type).build(), (result, list) -> GkContext.ui(() -> {
                if (result.getResponseCode() == BillingResponseCode.OK) {
                    for (Purchase p : list) {
                        // A restore reports finished purchases too; pending ones only matter to the unfinished query.
                        if (!unfinishedOnly && p.getPurchaseState() != Purchase.PurchaseState.PURCHASED) continue;
                        emitPurchase(p, origin, unfinishedOnly);
                    }
                } else {
                    ok[0] = false;
                }
                if (--remaining[0] == 0) QUEUE.push(done, ok[0] ? "1" : "0");
            }));
        }
    }
}
