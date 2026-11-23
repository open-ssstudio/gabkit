// GabKit iOS store host: StoreKit 2 behind the C functions host/src/store_ios.zig calls (docs/host.md "Store host").
//
//  * products: Product.products(for:), localized price, currency code and micros (Decimal price scaled by 1e6).
//  * purchase: Product.purchase(options: [.appAccountToken(uuid)]) with the server-issued account token.
//  * Transaction.updates runs from `gk_store_start` on, so Ask to Buy approvals, renewals and purchases made outside the
//    app arrive as `store_update` results. Transaction.unfinished answers `gk_store_query_unfinished`.
//  * The payload is the transaction's JWS (jwsRepresentation); the game server verifies it with Apple's chain.
//  * finish(): every finish mode ends in Transaction.finish(); StoreKit has no separate acknowledge.
//  * restore: AppStore.sync(), then Transaction.currentEntitlements as `restore` results.
//
// unverified: iOS compile and device behaviour. No iOS SDK on the build machine; `zig build cross` runs
// `swiftc -typecheck` over these files when IOS_SDKROOT is set.

import Foundation
import StoreKit

private let queue = GkRecordQueue()

@available(iOS 15.0, *)
private actor Host {
    static let shared = Host()

    private var kinds: [String: String] = [:]
    private var products: [String: Product] = [:]
    private var open: [String: Transaction] = [:]
    private var updates: Task<Void, Never>?

    func start(spec: String) {
        for entry in spec.split(separator: ",") {
            let parts = entry.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { kinds[String(parts[0])] = String(parts[1]) }
        }
        if updates == nil {
            updates = Task.detached { [self] in
                for await result in Transaction.updates {
                    await self.deliver(result, origin: "store_update", acknowledged: false)
                }
            }
        }
    }

    func queryProducts() async {
        do {
            let found = try await Product.products(for: Array(kinds.keys))
            for product in found {
                products[product.id] = product
                let micros = NSDecimalNumber(decimal: product.price * 1_000_000).int64Value
                queue.push([
                    "product", product.id, product.type == .autoRenewable ? "subs" : "inapp",
                    product.displayName, product.displayPrice, product.priceFormatStyle.currencyCode, String(micros),
                ])
            }
            queue.push(["products_done", "1", "0"])
        } catch {
            queue.push(["products_done", "0", String((error as NSError).code)])
        }
    }

    func launch(productId: String, accountToken: String) async {
        if products[productId] == nil { await queryProducts() }
        guard let product = products[productId] else {
            queue.push(["result", "failed", "purchase", productId, "", "", "item_unavailable", "0", "0"])
            return
        }
        var options: Set<Product.PurchaseOption> = []
        if !accountToken.isEmpty {
            guard let uuid = UUID(uuidString: accountToken) else {
                queue.push(["result", "failed", "purchase", productId, "", "", "developer_error", "-1", "0"])
                return
            }
            options.insert(.appAccountToken(uuid))
        }
        do {
            switch try await product.purchase(options: options) {
            case .success(let verification):
                await deliver(verification, origin: "purchase", acknowledged: false)
            case .userCancelled:
                queue.push(["result", "cancelled", "purchase", productId, "", "", "unknown", "0", "0"])
            case .pending:
                // Ask to Buy or a slow payment: the transaction arrives later through Transaction.updates.
                queue.push(["result", "pending", "purchase", productId, "", "", "unknown", "0", "0"])
            @unknown default:
                queue.push(["result", "failed", "purchase", productId, "", "", "unknown", "-2", "0"])
            }
        } catch {
            queue.push(["result", "failed", "purchase", productId, "", "", errorKind(error), String((error as NSError).code), "0"])
        }
    }

    func finish(transactionId: String) async {
        if let transaction = open.removeValue(forKey: transactionId) {
            await transaction.finish()
            queue.push(["finish_done", transactionId, "1"])
            return
        }
        // Not seen in this process: finish it if StoreKit still lists it, else it was finished earlier.
        for await result in Transaction.unfinished {
            if case .verified(let transaction) = result, String(transaction.id) == transactionId {
                await transaction.finish()
                break
            }
        }
        queue.push(["finish_done", transactionId, "1"])
    }

    func queryUnfinished() async {
        for await result in Transaction.unfinished {
            await deliver(result, origin: "unfinished", acknowledged: false)
        }
        queue.push(["unfinished_done", "1"])
    }

    func restore() async {
        do {
            try await AppStore.sync()
        } catch {
            queue.push(["restore_done", "0"])
            return
        }
        for await result in Transaction.currentEntitlements {
            // Entitlements are finished transactions: the coordinator validates them and does not finish them again.
            await deliver(result, origin: "restore", acknowledged: true)
        }
        queue.push(["restore_done", "1"])
    }

    private func deliver(_ result: VerificationResult<Transaction>, origin: String, acknowledged: Bool) async {
        switch result {
        case .verified(let transaction):
            // A revoked transaction is the server's business (App Store Server Notifications), not a purchase.
            if transaction.revocationDate != nil { return }
            let id = String(transaction.id)
            open[id] = transaction
            queue.push([
                "result", "purchased", origin, transaction.productID, id, result.jwsRepresentation,
                "unknown", "0", acknowledged ? "1" : "0",
            ])
        case .unverified(let transaction, _):
            // Failed on-device verification: never offered to the server, never finished.
            queue.push(["result", "failed", origin, transaction.productID, "", "", "developer_error", "-3", "0"])
        }
    }

    private func errorKind(_ error: Error) -> String {
        if let store = error as? StoreKitError {
            switch store {
            case .networkError: return "network"
            case .notAvailableInStorefront: return "item_unavailable"
            case .notEntitled, .unknown: return "unknown"
            default: return "unknown"
            }
        }
        if let purchase = error as? Product.PurchaseError {
            switch purchase {
            case .productUnavailable: return "item_unavailable"
            case .purchaseNotAllowed: return "billing_unavailable"
            default: return "unknown"
            }
        }
        return "unknown"
    }
}

private func run(_ work: @escaping @Sendable () async -> Void) {
    Task.detached { await work() }
}

@_cdecl("gk_store_start")
public func gk_store_start(_ spec: UnsafePointer<CChar>) {
    let text = String(cString: spec)
    if #available(iOS 15.0, *) { run { await Host.shared.start(spec: text) } }
}

@_cdecl("gk_store_query_products")
public func gk_store_query_products() {
    if #available(iOS 15.0, *) { run { await Host.shared.queryProducts() } }
}

@_cdecl("gk_store_launch")
public func gk_store_launch(_ productId: UnsafePointer<CChar>, _ accountToken: UnsafePointer<CChar>) {
    let id = String(cString: productId), token = String(cString: accountToken)
    if #available(iOS 15.0, *) { run { await Host.shared.launch(productId: id, accountToken: token) } }
}

/// `mode` is the coordinator's FinishMode (0 consume, 1 acknowledge, 2 discard_rejected): all end in finish().
@_cdecl("gk_store_finish")
public func gk_store_finish(_ transactionId: UnsafePointer<CChar>, _ mode: Int32) {
    let id = String(cString: transactionId)
    if #available(iOS 15.0, *) { run { await Host.shared.finish(transactionId: id) } }
}

@_cdecl("gk_store_query_unfinished")
public func gk_store_query_unfinished() {
    if #available(iOS 15.0, *) { run { await Host.shared.queryUnfinished() } }
}

@_cdecl("gk_store_restore")
public func gk_store_restore() {
    if #available(iOS 15.0, *) { run { await Host.shared.restore() } }
}

@_cdecl("gk_store_poll")
public func gk_store_poll(_ out: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int64 {
    queue.poll(out, capacity)
}
