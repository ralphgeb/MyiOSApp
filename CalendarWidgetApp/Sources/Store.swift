import SwiftUI
import StoreKit

/// The one-time Ahead Plus purchase (StoreKit 2).
/// The result is saved in the App Group so the widget knows whether Plus applies.
@MainActor
final class Store: ObservableObject {
    /// Must match the Product ID created in App Store Connect.
    static let productID = "com.ralphgeb.calendarwidgetapp.unlock"

    @Published var product: Product?
    @Published var isPro = SharedSettings.isPro
    @Published var isBusy = false
    @Published var message: String?

    private var updates: Task<Void, Never>?

    init() {
        updates = Task { [weak self] in
            for await result in StoreKit.Transaction.updates {
                await self?.handle(result)
            }
        }
        Task { await refresh() }
    }

    deinit { updates?.cancel() }

    /// TestFlight only: "Reset to free version" makes the app act as if Ahead Plus wasn't bought,
    /// until it is bought or restored again. Never set in an App Store download.
    private static let forcedFreeKey = "testflight.forcedFree"
    static var forcedFree: Bool {
        get { SharedSettings.defaults.bool(forKey: forcedFreeKey) }
        set { SharedSettings.defaults.set(newValue, forKey: forcedFreeKey) }
    }

    /// Loads Ahead Plus from the App Store, trying a few times (the first request can fail on a
    /// slow or just-woken connection).
    func loadProduct() async {
        for attempt in 0..<3 {
            if product != nil { return }
            if attempt > 0 { try? await Task.sleep(for: .seconds(1.5)) }
            product = try? await Product.products(for: [Self.productID]).first
        }
    }

    func refresh() async {
        await loadProduct()
        var owned = false
        for await result in StoreKit.Transaction.currentEntitlements {
            if case .verified(let t) = result, t.productID == Self.productID, t.revocationDate == nil {
                owned = true
            }
        }
        #if targetEnvironment(simulator)
        owned = true   // the simulator (Appetize) can't buy: everything is unlocked to look at
        #endif
        if Self.forcedFree { owned = false }
        setPro(owned)
    }

    /// TestFlight: back to the free version, to test what free users see.
    func resetToFree() {
        Self.forcedFree = true
        setPro(false)
    }

    /// Simulator only: Ahead Plus back on after "Reset to free version".
    func simulatorUnlock() async {
        Self.forcedFree = false
        await refresh()
    }

    func buy() async {
        isBusy = true
        defer { isBusy = false }
        message = nil
        // The button always works: if Ahead Plus hasn't loaded yet, try again now.
        await loadProduct()
        guard let product else {
            message = "Ahead Plus couldn't be loaded from the App Store. Check your internet connection and try again."
            return
        }
        do {
            switch try await product.purchase() {
            case .success(let result): await handle(result)
            case .pending: message = "Your purchase is waiting for approval."
            default: break
            }
        } catch {
            message = error.localizedDescription
        }
    }

    func restore() async {
        isBusy = true
        defer { isBusy = false }
        Self.forcedFree = false
        try? await AppStore.sync()
        await refresh()
        if !isPro { message = "No previous purchase was found for this Apple ID." }
    }

    /// A purchase made with Apple's own panel (`ProductView` in the paywall).
    func complete(_ result: Result<Product.PurchaseResult, Error>) async {
        switch result {
        case .success(.success(let verification)):
            if case .verified = verification { await handle(verification) }
            else { message = "The App Store couldn't confirm the purchase." }
        case .success(.pending):
            message = "Your purchase is waiting for approval. Ahead Plus turns on as soon as it's approved."
        case .success(.userCancelled): break
        case .failure(let error): message = error.localizedDescription
        @unknown default: break
        }
    }

    private func handle(_ result: VerificationResult<StoreKit.Transaction>) async {
        guard case .verified(let t) = result, t.productID == Self.productID else { return }
        Self.forcedFree = false
        await t.finish()
        setPro(t.revocationDate == nil)
    }

    private func setPro(_ value: Bool) {
        let changed = SharedSettings.isPro != value
        isPro = value
        SharedSettings.isPro = value
        if changed {
            SharedSettings.reloadWidgets()
            NotificationCenter.default.post(name: .colorsChanged, object: nil)   // free and Plus look different
        }
    }
}

/// The Ahead Plus window, as Jeroboam does it: wait for the App Store to answer, then show Apple's own
/// purchase panel (name, price in the buyer's currency, Face ID sheet), so it works exactly as App Review
/// expects. If the product can't be loaded, a button that tries again and says what went wrong.
struct PaywallView: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    /// True once the App Store has answered (or given up).
    @State private var ready = false

    static let privacyURL = URL(string: "https://ralphgeb.github.io/MyiOSApp/privacy.html")!
    static let termsURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!

    var body: some View {
        // Drawn in the app's own colors, never the inherited tint (that made the button white on white).
        let theme = AppTheme(scheme: scheme)
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    Image(systemName: "lock.open.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(theme.accent)
                        .padding(.top, 12)

                    Text("Ahead Plus")
                        .font(.title2.bold())

                    VStack(alignment: .leading, spacing: 12) {
                        Label("Choose which calendars to show", systemImage: "calendar")
                        Label("All themes, plus your own colors", systemImage: "paintpalette")
                        Label("Use the medium and Lock Screen widgets", systemImage: "lock.rectangle")
                        Label("One payment, yours forever", systemImage: "checkmark.seal")
                    }
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if store.isPro {
                        Label("Ahead Plus is unlocked", systemImage: "checkmark.circle.fill")
                            .font(.headline)
                            .foregroundStyle(.green)
                            .padding(.top, 8)
                    } else if !ready {
                        ProgressView().controlSize(.large).tint(theme.accent).padding(.vertical, 24)
                    } else if store.product != nil && !Store.forcedFree {
                        storeOffer(theme)
                    } else {
                        fallbackButton(theme)
                    }

                    if let message = store.message {
                        Text(message).font(.footnote).foregroundStyle(theme.ink.opacity(0.6))
                            .multilineTextAlignment(.center)
                    }

                    if !store.isPro {
                        Button("Restore purchase") { Task { await store.restore() } }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(theme.ink)
                            .disabled(store.isBusy)
                        HStack(spacing: 18) {
                            Link("Privacy policy", destination: Self.privacyURL)
                            Link("Terms of use", destination: Self.termsURL)
                        }
                        .font(.footnote)
                        .foregroundStyle(theme.ink.opacity(0.6))
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .foregroundStyle(theme.ink)
            .background(theme.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.foregroundStyle(theme.ink)
                }
            }
        }
        .tint(theme.accent)
        .presentationDetents([.large])
        .task {
            store.message = nil
            await store.loadProduct()
            withAnimation(.smooth(duration: 0.25)) { ready = true }
        }
        .onChange(of: store.isPro) { _, on in
            if on { Task { try? await Task.sleep(for: .seconds(1.2)); dismiss() } }
        }
    }

    /// Apple's own panel for the one-time purchase: its name, price and buy button come from the App Store.
    private func storeOffer(_ theme: AppTheme) -> some View {
        ProductView(id: Store.productID) {
            Image(systemName: "sparkles")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(theme.accent)
        }
        .productViewStyle(.compact)
        .padding(16)
        .background(theme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onInAppPurchaseCompletion { _, result in
            await store.complete(result)
        }
        // already bought on this Apple Account (another phone, or reinstalled): Plus turns on
        .currentEntitlementTask(for: Store.productID) { state in
            if case .success(let r?) = state, case .verified(let t) = r, t.revocationDate == nil, !Store.forcedFree, !store.isPro {
                await store.refresh()
            }
        }
    }

    /// If the App Store couldn't be reached: tries again, and says what went wrong.
    /// Also after TestFlight's "Reset to free version": Apple's panel greys out a purchase this
    /// Apple Account already owns, so this button runs Apple's real purchase sheet instead
    /// (Apple says it's already bought and doesn't charge again).
    private func fallbackButton(_ theme: AppTheme) -> some View {
        Button {
            Task { await store.buy() }
        } label: {
            Group {
                if store.isBusy { ProgressView().tint(theme.accentText) }
                else if let price = store.product?.displayPrice { Text("Get Ahead Plus · \(price)") }
                else { Text("Get Ahead Plus") }
            }
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(theme.accentText)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(theme.accent, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(store.isBusy)
    }
}
