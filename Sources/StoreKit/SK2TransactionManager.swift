//  SK2TransactionManager.swift
//  XeeSDK
//
//  Created by Xee team.
//

import StoreKit

private let log = Log.sk2TransactionManager

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
actor SK2TransactionManager {
    private let httpSession: Backend.MainExecutor
    private let storage: PurchasePayloadStorage

    private var lastTransactionOriginalIdentifier: String?
    /// A walk of the purchase history this launch found no transaction. New ones reach the SDK through
    /// `Transaction.updates` or a purchase, so the walk is not repeated on every profile sync; a restore
    /// repeats it.
    private var historyFoundNothing = false
    private var verifiedCurrentEntitlementsCached: (value: [SK2Transaction], at: Date)?

    private static let cacheDuration: TimeInterval = 60 * 5

    private var syncingTransactionsHistory: (task: XeeResultTask<Void>, userId: XeeUserId, force: Bool)?
    private var syncingUnfinishedTransactions: XeeResultTask<Void>?

    init(
        httpSession: Backend.MainExecutor,
        storage: PurchasePayloadStorage
    ) {
        self.httpSession = httpSession
        self.storage = storage
    }

    func clearCache() {
        verifiedCurrentEntitlementsCached = nil
    }

    fileprivate func getLastTransactionOriginalIdentifier(force: Bool) async -> String? {
        if let cached = lastTransactionOriginalIdentifier { return cached }
        if historyFoundNothing, !force { return nil }
        guard let id = await SK2TransactionManager.fetchLastVerifiedTransaction()?.unfOriginalIdentifier else {
            historyFoundNothing = true
            return nil
        }
        lastTransactionOriginalIdentifier = id
        return id
    }

    var hasUnfinishedTransactions: Bool {
        get async {
            await SK2Transaction.unfinished.contains {
                if case .verified = $0 { true } else { false }
            }
        }
    }

    func getVerifiedCurrentEntitlements() async -> [SK2Transaction] {
        if let cache = verifiedCurrentEntitlementsCached,
           Date().timeIntervalSince(cache.at) < Self.cacheDuration
        {
            return cache.value
        }
        let transactions = await Self.fetchVerifiedCurrentEntitlements()

        verifiedCurrentEntitlementsCached = (transactions, at: Date())
        return transactions
    }

    func syncTransactionHistory(for userId: XeeUserId, force: Bool) async throws(XeeError) {
        let task: XeeResultTask<Void>
        // A restore (`force`) does not share a sync that may skip the walk.
        if let syncing = syncingTransactionsHistory, userId.isEqualProfileId(syncing.userId), syncing.force || !force {
            task = syncing.task
        } else {
            task = Task {
                defer { syncingTransactionsHistory = nil }
                guard let sdk = await Xee.optionalSDK else { return .failure(XeeError.notActivated()) }
                return await sdk.sendLastTransactionOriginalId(manager: self, for: userId, force: force)
            }
            syncingTransactionsHistory = (task, userId, force)
        }
        try await task.value.get()
    }

    func syncUnfinishedTransactions() async throws(XeeError) {
        let task: XeeResultTask<Void>
        if let syncing = syncingUnfinishedTransactions {
            task = syncing
        } else {
            task = Task {
                defer { syncingUnfinishedTransactions = nil }
                guard let sdk = await Xee.optionalSDK else { return .failure(XeeError.notActivated()) }
                return await sdk.sendUnfinishedTransactions(manager: self)
            }
            syncingUnfinishedTransactions = task
        }
        try await task.value.get()
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
private extension Xee {
    func sendLastTransactionOriginalId(manager: SK2TransactionManager, for userId: XeeUserId, force: Bool) async -> XeeResult<Void> {
        guard let originalTransactionId = await manager.getLastTransactionOriginalIdentifier(force: force) else {
            return .success(())
        }

        do throws(HTTPError) {
            let response = try await httpSession.syncTransactionsHistory(
                originalTransactionId: originalTransactionId,
                for: userId
            )
            handleTransactionResponse(response)
            return .success(())
        } catch {
            return .failure(error.asXeeError)
        }
    }

    func sendUnfinishedTransactions(manager: SK2TransactionManager) async -> XeeResult<Void> {
        guard !observerMode else { return .success(()) }
        let unfinishedTranasactions = await SK2TransactionManager.fetchUnfinishedTransactions()
        guard !unfinishedTranasactions.isEmpty else { return .success(()) }
        for sk2SignedTransaction in unfinishedTranasactions {
            switch sk2SignedTransaction {
            case let .unverified(sk2Transaction, error):
                log.error("Unfinished transaction \(sk2Transaction.unfIdentifier) (originalId: \(sk2Transaction.unfOriginalIdentifier),  productId: \(sk2Transaction.unfProductId)) is unverified. Error: \(error.localizedDescription)")
                await sk2Transaction.finish()
                log.warn("Finish unverified unfinished transaction: \(sk2Transaction) of product: \(sk2Transaction.unfProductId) error: \(error.localizedDescription)")

                await purchasePayloadStorage.removePurchasePayload(forTransaction: sk2Transaction)
                await purchasePayloadStorage.removeUnfinishedTransaction(sk2Transaction.unfIdentifier)
                Xee.trackSystemEvent(XeeAppleRequestParameters(
                    methodName: .finishTransaction,
                    params: sk2Transaction.logParams(other: ["unverified": error.localizedDescription])
                ))
            case let .verified(sk2Transaction):
                if await purchasePayloadStorage.isSyncedTransaction(sk2Transaction.unfIdentifier) { continue }

                guard !sk2Transaction.isXcodeEnvironment else {
                    log.verbose("Skip backend sync for Xcode environment transaction \(sk2Transaction.id)")
                    await attemptToFinish(transaction: sk2Transaction, logSource: "unfinished")
                    continue
                }

                do {
                    let productOrNil = try? await productsManager.fetchProduct(
                        id: sk2Transaction.unfProductId,
                        fetchPolicy: .returnCacheDataElseLoad
                    )

                    try await report(
                        .init(
                            product: productOrNil,
                            transaction: sk2Transaction
                        ),
                        payload: purchasePayloadStorage.purchasePayload(
                            byTransaction: sk2Transaction,
                            orCreateFor: ProfileStorage.userId
                        ),
                        reason: .unfinished
                    )

                    await attemptToFinish(transaction: sk2Transaction, logSource: "unfinished")
                } catch {
                    log.error("Failed to validate unfinished transaction: \(sk2Transaction) for product: \(sk2Transaction.unfProductId)")
                    return .failure(error)
                }
            }
        }
        return .success(())
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
extension Xee {
    func getUnfinishedTransactions() async throws(XeeError) -> [XeeUnfinishedTransaction] {
        let transactions = await SK2TransactionManager.fetchUnfinishedTransactions()
        let ids = await purchasePayloadStorage.unfinishedTransactionIds()
        guard !ids.isEmpty, !transactions.isEmpty else { return [] }

        return transactions.compactMap {
            if ids.contains($0.unsafePayloadValue.unfIdentifier) {
                XeeUnfinishedTransaction(sk2SignedTransaction: $0)
            } else {
                nil
            }
        }
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
private extension SK2TransactionManager {
    static func fetchUnfinishedTransactions() async -> [SK2SignedTransaction] {
        let stamp = Log.stamp

        Xee.trackSystemEvent(XeeAppleRequestParameters(methodName: .getUnfinishedSK2Transactions, stamp: stamp))
        log.verbose("call  SK2Transaction.unfinished")

        let signedTransactions = await SK2Transaction.unfinished.reduce(into: []) { $0.append($1) }

        Xee.trackSystemEvent(XeeAppleResponseParameters(methodName: .getUnfinishedSK2Transactions, stamp: stamp, params: ["count": signedTransactions.count]))

        log.verbose("SK2Transaction.unfinished.count = \(signedTransactions.count)")
        return signedTransactions
    }

    private static func fetchVerifiedCurrentEntitlements() async -> [SK2Transaction] {
        let stamp = Log.stamp

        Xee.trackSystemEvent(XeeAppleRequestParameters(methodName: .getSK2CurrentEntitlements, stamp: stamp))
        log.verbose("call  SK2Transaction.currentEntitlements")

        let signedTransactions = await SK2Transaction.currentEntitlements.reduce(into: []) { $0.append($1) }
        let transactions: [SK2Transaction] = signedTransactions.compactMap(\.verifiedTransaction)

        Xee.trackSystemEvent(XeeAppleResponseParameters(methodName: .getSK2CurrentEntitlements, stamp: stamp, params: ["total_count": signedTransactions.count, "verified_count": transactions.count]))

        let unfinishedConsumablesTransactions = await Self.fetchUnfinishedTransactions()
            .compactMap(\.verifiedTransaction)
            .filter { $0.productType == .consumable }

        log.verbose("SK2Transaction.currentEntitlements total count: \(signedTransactions.count), verified count: \(transactions.count), unfinished consumables: \(unfinishedConsumablesTransactions.count)")

        return transactions + unfinishedConsumablesTransactions
    }

    static func fetchLastVerifiedTransaction() async -> SK2Transaction? {
        var lastTransaction: SK2Transaction?
        let stamp = Log.stamp

        Xee.trackSystemEvent(XeeAppleRequestParameters(methodName: .getAllSK2Transactions, stamp: stamp))
        log.verbose("call  SK2Transaction.all")

        for await transaction in SK2Transaction.all.compactMap(\.verifiedTransaction) {
            log.verbose("found transaction originalId: \(transaction.unfOriginalIdentifier), purchase date:\(transaction.purchaseDate)")

            guard !transaction.isXcodeEnvironment else { continue }
            guard let lasted = lastTransaction,
                  transaction.purchaseDate < lasted.purchaseDate
            else {
                lastTransaction = transaction
                continue
            }
        }

        let params: EventParameters? =
            if let lastTransaction {
                [
                    "original_transaction_id": lastTransaction.unfOriginalIdentifier,
                    "transaction_id": lastTransaction.unfIdentifier,
                    "purchase_date": lastTransaction.purchaseDate,
                ]
            } else {
                nil
            }

        Xee.trackSystemEvent(XeeAppleResponseParameters(methodName: .getAllSK2Transactions, stamp: stamp, params: params))

        return lastTransaction
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
extension SK2SignedTransaction {
    var verifiedTransaction: SK2Transaction? {
        switch self {
        case let .unverified(transaction, _):
            log.warn("found unverified transaction originalId: \(transaction.unfOriginalIdentifier), purchase date:\(transaction.purchaseDate), environment: \(transaction.unfEnvironment)")
            return nil
        case let .verified(transaction):
            return transaction
        }
    }
}
