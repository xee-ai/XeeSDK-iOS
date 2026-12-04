//  XeeConfiguration.swift
//  XeeSDK
//
//  Created by Xee team.
//

import XeeLogger
import Foundation

public struct XeeConfiguration: Sendable {
    static let `default` = (
        observerMode: false,
        idfaCollectionDisabled: false,
        ipAddressCollectionDisabled: false,
        clipboardAttribution: false,
        transactionFinishBehavior: TransactionFinishBehavior.default,
        clearDataOnBackup: false
    )

    let apiKey: String
    let customerUserId: String?
    let appAccountToken: UUID?
    let observerMode: Bool
    let idfaCollectionDisabled: Bool
    let ipAddressCollectionDisabled: Bool
    let clipboardAttribution: Bool
    let callbackDispatchQueue: DispatchQueue?
    let backend: Backend.Configuration
    let logLevel: XeeLog.Level?
    let crossPlatformSDK: (name: String, version: String)?
    let transactionFinishBehavior: TransactionFinishBehavior
    let clearDataOnBackup: Bool
}

extension XeeConfiguration {
    @XeeActor
    static var transactionFinishBehavior = Self.default.transactionFinishBehavior

    var apiKeyPrefix: String {
        String(apiKey.prefix(while: { $0 != "." }))
    }
}
