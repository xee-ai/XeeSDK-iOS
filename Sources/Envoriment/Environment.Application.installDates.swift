//  Environment.Application.installDates.swift
//  XeeSDK
//
//  Created by Xee team.
//

import Foundation
import StoreKit

extension Environment.Application {
    /// When the app landed on this device: the creation date of its Documents folder. App updates keep the folder
    /// and deleting the app removes it, so a date well before the SDK's first launch means the app was already here
    /// before Xee (an existing user who updated), not a new install.
    static var installedOnDevice: Date? {
        guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else { return nil }
        return attributes[.creationDate] as? Date
    }

    /// When this Apple Account first downloaded the app (`AppTransaction.originalPurchaseDate`, iOS 16 and later).
    /// Earlier than `installedOnDevice` means a redownload: the app was deleted and installed again, or installed
    /// on another device. `nil` when StoreKit has no answer within two seconds; the install is still reported.
    static var firstDownloaded: Date? {
        get async {
            guard #available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *) else { return nil }
            return try? await withThrowingTimeout(.seconds(2)) {
                switch try await AppTransaction.shared {
                case let .verified(transaction), let .unverified(transaction, _):
                    transaction.originalPurchaseDate
                }
            }
        }
    }
}
