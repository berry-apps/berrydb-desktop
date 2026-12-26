import BerryLicense
import SwiftUI

/// AI credit packs sold through the App Store. Prices are StoreKit's
/// `displayPrice` for the buyer's storefront, loaded when the section
/// appears, never a hard-coded amount.
///
/// App Review Guideline 3.1.1 requires in-app purchase for digital credit
/// bought in the app and rules out pointing to another way to pay, so this
/// section names no other payment method.
/// https://developer.apple.com/app-store/review/guidelines/#in-app-purchase
struct AppStoreCreditSection: View {
    @ObservedObject var purchases: AppStorePurchases

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if purchases.products.isEmpty, purchases.state == .loading {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text(L("Loading packs…")).font(.caption).foregroundStyle(.secondary)
                }
            } else if purchases.products.isEmpty, purchases.productsLoaded {
                // `Product.products(for:)` leaves out identifiers the App
                // Store does not offer, so an empty answer is not an error.
                // https://developer.apple.com/documentation/storekit/product/products(for:)
                Text(L("AI credit packs are not available right now. Try again later."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    ForEach(purchases.products, id: \.id) { product in
                        Button {
                            Task { await purchases.buy(product.id) }
                        } label: {
                            VStack(spacing: 1) {
                                Text(product.displayPrice).fontWeight(.semibold)
                                Text(product.displayName).font(.caption2).foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(purchases.isPurchasing)
                    }
                }
            }
            statusLine
            Text(L("Purchases are processed by the App Store."))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .task {
            await purchases.loadProducts()
            // Also the retry for a purchase kept unfinished while signed out
            // or offline: opening the sheet after signing in redeems it.
            await purchases.redeemUnfinished()
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        switch purchases.state {
        case .idle, .loading:
            EmptyView()
        case .purchasing:
            HStack(spacing: 4) {
                ProgressView().controlSize(.small)
                Text(L("Waiting for the App Store…")).font(.caption).foregroundStyle(.secondary)
            }
        case .pending:
            Label(L("Waiting for approval. The credit is added once the purchase is approved."), systemImage: "hourglass")
                .font(.caption).foregroundStyle(.secondary)
        case .credited(let capped):
            Label(Self.creditedMessage(capped: capped),
                  systemImage: capped ? "exclamationmark.circle" : "checkmark.circle.fill")
                .font(.caption).foregroundStyle(capped ? .orange : .green)
        case .problem(let issue):
            Label(Self.message(for: issue), systemImage: "exclamationmark.circle")
                .font(.caption).foregroundStyle(issue == .temporary ? .orange : .red)
                .textSelection(.enabled)
        }
    }

    /// The server answers `capped` for a test (sandbox) purchase only when
    /// the account has no room left under its limit for test purchases: it
    /// records the purchase with no credit. A purchase that partly fits is
    /// credited the room left and answered as `credited`.
    static func creditedMessage(capped: Bool) -> String {
        capped
            ? L("No AI credit was added because this account has reached the limit for test purchases.")
            : L("AI credit added.")
    }

    /// The cause of a purchase that added no credit, and what clears it.
    static func message(for issue: AppStoreRedeemIssue) -> String {
        switch issue {
        case .signInRequired:
            L("Sign in with your email address to buy AI credit. A purchase already made is added after signing in.")
        case .emailRequired:
            L("This account has no email address, and AI credit is added to an account by its email address. Sign in with an email address to buy AI credit.")
        case .otherAccount:
            L("This purchase was made by another BerryDB account. Sign in with that account on this Mac to receive the credit.")
        case .noAccount:
            L("This purchase is not linked to a BerryDB account, so it cannot be credited automatically. Contact support at info@berryhub.app.")
        case .held:
            L("The purchase is on hold and has not been credited yet. It is credited when it is confirmed. For help, contact info@berryhub.app.")
        case .refunded:
            L("The App Store refunded this purchase, so it adds no credit.")
        case .notCreditable:
            L("This purchase is not an AI credit pack and adds no credit.")
        case .pendingDeletion:
            L("This account is scheduled for deletion and cannot receive credit. Cancel the deletion to receive it.")
        case .unverified:
            L("The App Store could not verify this purchase. Contact support if you were charged.")
        case .temporary:
            L("The purchase could not be finished right now. A payment the App Store took is kept and added automatically once BerryDB confirms it.")
        }
    }
}
