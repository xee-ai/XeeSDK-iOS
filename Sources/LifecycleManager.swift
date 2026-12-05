//  LifecycleManager.swift
//  XeeSDK
//
//  Created by Xee team.
//

import Foundation
import StoreKit

#if canImport(UIKit)
import UIKit
#endif

private let log = Log.Category(name: "LifecycleManager")

@XeeActor
final class LifecycleManager {
    private enum Constants {
        static let appOpenedSendInterval: TimeInterval = 60.0

        static let idfaStatusCheckDuration: TimeInterval = 600.0
        static let idfaStatusCheckInterval: TimeInterval = 5.0
    }

    /// How old the profile may get while the app is in the foreground before the SDK asks the server again.
    /// Every profile request counts (the app's `getProfile`, a purchase, an update), so the SDK adds one only
    /// when nothing else asked for this long. An unchanged profile comes back as an empty body.
    nonisolated static let profileSyncInterval: TimeInterval = 300
    /// The wait after a failed sync; it doubles with each failure in a row, up to `profileSyncInterval`.
    nonisolated static let profileSyncFirstRetry: TimeInterval = 10

    static let shared = LifecycleManager()

    private var appOpenedSentAt: Date?
    /// The store country the server has: the one the launch request carried, then each one sent since.
    private var sentStorefrontCountry: String?
    /// A store country that changed and is not on the server yet.
    private var storefrontCountryToSend: String?

    private var profileSyncTask: Task<Void, Never>?

    func initialize() {
        log.info("LifecycleManager initialize")

        subscribeForLifecycleEvents()
        subscribeForStorefrontUpdate()
        Task { @XeeActor in
            // An app woken in the background (a push, a background fetch) gets no didEnterBackground, so it
            // must not start the loop: one with a background mode could keep it running for hours.
            guard await !Self.appIsInBackground() else { return }
            // The launch already asks for the profile; the first check comes after that request had its chance.
            self.startProfileSync(firstWait: Self.profileSyncFirstRetry)
        }
        scheduleIDFAUpdate()
    }

    // MARK: - Profile sync

    /// The wait before the next sync: none when the profile was never confirmed this launch or is older than
    /// `profileSyncInterval` (or dated in the future by a changed clock), else what is left of the interval.
    nonisolated static func syncDelay(syncedAt: Date?, now: Date) -> TimeInterval {
        guard let syncedAt else { return 0 }
        let age = now.timeIntervalSince(syncedAt)
        guard age >= 0, age < profileSyncInterval else { return 0 }
        return profileSyncInterval - age
    }

    /// The wait after `failures` failed syncs in a row: 10 s, 20 s, 40 s… up to `profileSyncInterval`.
    nonisolated static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        let doublings = Double(min(max(failures, 1), 16) - 1)
        return min(profileSyncInterval, profileSyncFirstRetry * pow(2, doublings))
    }

    private var profileSyncedAt: Date? {
        Xee.optionalSDK?.profileManager?.lastSyncedAt
    }

    /// Keeps the profile no older than `profileSyncInterval` while the app is in the foreground. Does nothing
    /// when the loop already runs, so an alert or Control Center closing over the app sends nothing.
    private func startProfileSync(firstWait: TimeInterval = 0) {
        guard profileSyncTask == nil else { return }
        let stamp = Log.stamp
        log.verbose("LifecycleManager: \(stamp) startProfileSync")

        profileSyncTask = Task { @XeeActor [weak self] in
            if firstWait > 0, (try? await Task.sleep(seconds: firstWait)) == nil { return }
            var failures = 0
            while !Task.isCancelled, let self {
                let wait = Self.syncDelay(syncedAt: profileSyncedAt, now: Date())
                if wait > 0 {
                    failures = 0
                    if (try? await Task.sleep(seconds: wait)) == nil { return }
                    continue
                }

                let before = profileSyncedAt
                let error: Error?
                do {
                    try await syncProfile(logStamp: stamp)
                    error = nil
                } catch let caught {
                    error = caught
                }
                // `getProfile` answers the saved profile when the server cannot be reached, so a sync worked
                // only if the server confirmed the profile.
                if error == nil, let after = profileSyncedAt, after != before { continue }

                failures += 1
                let retry = Self.retryDelay(afterFailures: failures)
                log.warn("LifecycleManager: \(stamp) syncProfile failed, next try in \(Int(retry)) s: \(error.map { "\($0)" } ?? "no answer")")
                if (try? await Task.sleep(seconds: retry)) == nil { return }
            }
        }
    }

    private func stopProfileSync() {
        profileSyncTask?.cancel()
        profileSyncTask = nil
    }

    private func syncProfile(logStamp stamp: String) async throws {
        if let country = storefrontCountryToSend {
            log.verbose("LifecycleManager: \(stamp) syncProfile with storeCountry = \(country)")
            try await sendStorefrontCountry()
        } else {
            log.verbose("LifecycleManager: \(stamp) syncProfile")
            _ = try await Xee.getProfile(maxAge: 0)
        }
    }

    // MARK: - Storefront

    private func subscribeForStorefrontUpdate() {
        Task { @XeeActor [weak self] in
            // The launch request carries the storefront of that moment; StoreKit reports it again at start.
            self?.sentStorefrontCountry = await Environment.StoreKit.storefront?.countryCode
            for await value in XeeStorefront.updates {
                guard let self, value.countryCode != sentStorefrontCountry else { continue }
                storefrontCountryToSend = value.countryCode
                // When this fails, the next sync sends it.
                try? await sendStorefrontCountry()
            }
        }
    }

    private func sendStorefrontCountry() async throws {
        guard let country = storefrontCountryToSend else { return }
        try await Xee.updateProfile(params: XeeProfileParameters(storeCountry: country))
        sentStorefrontCountry = country
        if storefrontCountryToSend == country { storefrontCountryToSend = nil }
    }

    // MARK: - App Open Event Logic

    private func subscribeForLifecycleEvents() {
        #if canImport(UIKit)
        Task {
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil,
                using: handleDidBecomeActiveNotification
            )
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: nil,
                using: handleDidEnterBackgroundNotification
            )
        }
        #endif
    }

    @Sendable
    private nonisolated func handleDidBecomeActiveNotification(_: Notification) {
        Task { @XeeActor in
            log.verbose("handleDidBecomeActiveNotification")
            Xee.trackSystemEvent(XeeInternalEventParameters(eventName: "app_become_active"))

            // Back from the background: sync now if the profile is older than the interval, else when it gets so.
            self.startProfileSync()

            Xee.applicationDidBecomeActive()

            if let appOpenedSentAt, Date().timeIntervalSince(appOpenedSentAt) < Constants.appOpenedSendInterval {
                log.verbose("handleDidBecomeActiveNotification SKIP")
                return
            }
            appOpenedSentAt = Date()

            Task.detached(priority: .utility) {
                try? await Xee.trackEvent(.appOpened)
            }
            log.verbose("handleDidBecomeActiveNotification track")
        }
    }

    @Sendable
    private nonisolated func handleDidEnterBackgroundNotification(_: Notification) {
        Task { @XeeActor in
            log.verbose("handleDidEnterBackgroundNotification: profile sync paused")
            self.stopProfileSync()
        }
    }

    /// True when the app runs in the background. False in an app extension, which has no shared application.
    @MainActor
    private static func appIsInBackground() -> Bool {
        #if canImport(UIKit) && !os(watchOS)
        guard let app = UIApplication.value(forKey: "sharedApplication") as? UIApplication else { return false }
        return app.applicationState == .background
        #else
        return false
        #endif
    }

    // MARK: - IDFA Update Logic

    private func scheduleIDFAUpdate() {
        Task { @XeeActor in
            let timerStartedAt = Date()

            while true {
                let now = Date()
                if now.timeIntervalSince1970 - timerStartedAt.timeIntervalSince1970 > Constants.idfaStatusCheckDuration {
                    log.verbose("stop IdfaUpdateTimer")
                    return
                }

                let status = await Environment.Device.idfaRetrievalStatus
                log.verbose("idfaUpdateTimer tick, status = \(status)")

                switch status {
                case .allowed:
                    _ = try? await Xee.getProfile(maxAge: 0)
                    return
                case .notDetermined:
                    try await Task.sleep(seconds: Constants.idfaStatusCheckInterval)
                case .denied, .notAvailable:
                    return
                }
            }
        }
    }
}
