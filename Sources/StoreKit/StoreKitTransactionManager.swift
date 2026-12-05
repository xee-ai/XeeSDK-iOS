//  StoreKitTransactionManager.swift
//  XeeSDK
//
//  Created by Xee team.
//

import StoreKit

protocol StoreKitTransactionManager: Actor, Sendable {

    /// `force`: walk the device's purchase history again even when an earlier walk this launch found nothing.
    func syncTransactionHistory(for userId: XeeUserId, force: Bool) async throws(XeeError)
    func syncUnfinishedTransactions()  async throws(XeeError)
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
extension SK2TransactionManager: StoreKitTransactionManager {}


