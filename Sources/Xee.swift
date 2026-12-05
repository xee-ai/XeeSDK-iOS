//  Xee.swift
//  XeeSDK
//
//  Created by Xee team.
//

import Foundation

private let log = Log.default

@XeeActor
public final class Xee {
    let profileStorage: ProfileStorage

    let apiKeyPrefix: String

    let backend: Backend
    let httpSession: Backend.MainExecutor

    let transactionManager: StoreKitTransactionManager
    let productsManager: StoreKitProductsManager
    var purchaser: StorekitPurchaser?

    package let observerMode: Bool

    let purchasePayloadStorage: PurchasePayloadStorage

    init(
        configuration: XeeConfiguration,
        backend: Backend
    ) async {
        self.observerMode = configuration.observerMode
        self.apiKeyPrefix = configuration.apiKeyPrefix
        self.backend = backend
        self.profileStorage = ProfileStorage()
        self.httpSession = backend.createDefaultExecutor()

        let productVendorIdsStorage = BackendProductInfoStorage()
        await PurchasePayloadStorage.migration(for: ProfileStorage.userId)
        self.purchasePayloadStorage = PurchasePayloadStorage()

        if configuration.transactionFinishBehavior != .manual {
            _ = await PurchasePayloadStorage.removeAllUnfinishedTransactionState()
        }

        self.transactionManager = SK2TransactionManager(
            httpSession: httpSession,
            storage: purchasePayloadStorage
        )
        let sk2ProductsManager = SK2ProductsManager(
            apiKeyPrefix: apiKeyPrefix,
            session: httpSession,
            storage: productVendorIdsStorage
        )
        self.productsManager = sk2ProductsManager

        self.sharedProfileManager = restoreProfileManager(configuration)
        if !observerMode {
            self.purchaser = SK2Purchaser.startObserving(
                transactionSynchronizer: self,
                sk2ProductsManager: sk2ProductsManager,
                storage: purchasePayloadStorage
            )
        }
    }

    private var sharedProfileManager: ProfileManager.Shared?

    private func restoreProfileManager(
        _ configuration: XeeConfiguration
    ) -> ProfileManager.Shared {
        let currentProfileId = profileStorage.profileId
        let newCustomerUserId = configuration.customerUserId
        let newAppAccountToken = newCustomerUserId != nil ? configuration.appAccountToken : nil
        let currentAppAccountToken = profileStorage.appAccountToken()
        profileStorage.setAppAccountToken(newAppAccountToken)

        let newUserId = XeeUserId(
            profileId: currentProfileId,
            customerId: newCustomerUserId
        )

        guard let currentProfile = profileStorage.profile else {
            // no existing user found: with a customer user ID, under the ID computed from it
            if let newCustomerUserId {
                let computed = XeeUserId(
                    profileId: XeeUserId.computedProfileId(for: newCustomerUserId),
                    customerId: newCustomerUserId
                )
                profileStorage.startComputedProfile(computed)
                return .creating(
                    next: .init(userId: computed),
                    task: createNewProfileOnServer(computed, newAppAccountToken)
                )
            }
            return .creating(
                next: .init(userId: newUserId),
                task: createNewProfileOnServer(newUserId, newAppAccountToken)
            )
        }

        guard let next = OfflineProfileManager.ifNeedCreateNewUser(
            currentProfile.value,
            currentAppAccountToken,
            newCustomerUserId,
            newAppAccountToken
        ) else {
            return .current(.init(
                storage: profileStorage,
                profile: currentProfile,
                sentEnvironment: .none
            ))
        }

        return .creating(
            next: next,
            task: createNewProfileOnServer(next.userId, newAppAccountToken)
        )
    }

    private func createNewProfileOnServer(
        _ newUserId: XeeUserId,
        _ appAccountToken: UUID?
    ) -> Task<ProfileManager, Error> {
        Task.detached(priority: .userInitiated) { @XeeActor @Sendable () async throws -> ProfileManager in
            var failures = 0
            while !Task.isCancelled {
                let analyticsDisabled = (try? self.profileStorage.externalAnalyticsDisabled(for: newUserId)) ?? false
                let meta = await Environment.Meta(includedAnalyticIds: !analyticsDisabled)
                let httpSession = self.httpSession

                let result = await Result.from { () throws -> VH<XeeProfile> in
                    try await httpSession.createProfile(
                        userId: newUserId,
                        appAccountToken: appAccountToken,
                        parameters: XeeProfileParameters(analyticsDisabled: analyticsDisabled),
                        environmentMeta: meta
                    )
                }

                guard case let .creating(next, _) = self.sharedProfileManager,
                      newUserId == next.userId,
                      !Task.isCancelled
                else {
                    throw XeeError.profileWasChanged()
                }

                switch result {
                case let .success(createdProfile):
                    if newUserId.isNotEqualProfileId(createdProfile) {
                        self.profileStorage.clearProfile(newProfile: createdProfile)
                    } else {
                        self.profileStorage.setIdentifiedProfile(createdProfile)
                    }

                    let manager = ProfileManager(
                        storage: self.profileStorage,
                        profile: createdProfile,
                        sentEnvironment: meta.sentEnvironment
                    )
                    self.sharedProfileManager = .current(manager)
                    return manager

                case let .failure(error):
                    // A refusal that cannot change (wrong key, taken token) ends here with the server's
                    // answer. Anything else (offline, timeout, server error) is tried again, a little later
                    // each time, so an offline first launch or a server outage is not hit in a tight loop.
                    if let http = error as? HTTPError, http.isFinal {
                        throw http.asXeeError
                    }
                    failures += 1
                    let wait = Xee.profileCreateRetryDelay(afterFailures: failures, jitter: .random(in: 0 ... 1))
                    try? await Task.sleep(seconds: wait)
                    continue
                }
            }
            throw XeeError.profileWasChanged()
        }
    }

    /// The wait before the next try to create the profile: 1 s, doubling with each failure in a row, up to
    /// 30 s, plus up to a quarter more (`jitter`, 0...1) so devices that failed together do not retry together.
    nonisolated static func profileCreateRetryDelay(afterFailures failures: Int, jitter: Double) -> TimeInterval {
        let maxDelay: TimeInterval = 30
        let base = min(maxDelay, pow(2, Double(min(max(failures, 1), 16) - 1)))
        return min(maxDelay, base + base * 0.25 * min(1, max(0, jitter)))
    }
}

extension Xee {
    func identify(
        toCustomerUserId newCustomerUserId: String,
        withAppAccountToken newAppAccountToken: UUID?
    ) async throws(XeeError) {
        let currentAppAccountToken = profileStorage.appAccountToken()
        profileStorage.setAppAccountToken(newAppAccountToken)
        let currentProfileId = profileStorage.profileId
        var next: OfflineProfileManager

        switch sharedProfileManager {
        case nil:
            next = .init(userId: .init(profileId: currentProfileId, customerId: newCustomerUserId))

        case let .current(manager):
            if let value = OfflineProfileManager.ifNeedCreateNewUser(
                manager.currentProfile,
                currentAppAccountToken,
                newCustomerUserId,
                newAppAccountToken
            ) {
                next = value
            } else {
                return
            }

        case let .creating(manager, task):
            if let value = OfflineProfileManager.ifNeedCreateNewUser(
                manager.currentProfile,
                currentAppAccountToken,
                newCustomerUserId,
                newAppAccountToken
            ) {
                next = value
                task.cancel()
            } else {
                _ = try await task.profileManager
                return
            }
        }

        if next.userId.isNotEqualProfileId(currentProfileId) {
            log.info("Fixed incorrect profileId form: \(next.userId.profileId) to: \(currentProfileId) ")
            next = .init(userId: .init(profileId: currentProfileId, customerId: newCustomerUserId))
        }

        log.verbose("start identify \(next.userId) ")

        let task = createNewProfileOnServer(next.userId, newAppAccountToken)
        let previous = sharedProfileManager
        sharedProfileManager = .creating(
            next: next,
            task: task
        )

        do {
            _ = try await task.profileManager
        } catch {
            // The server refused: keep the profile the app already had, so it keeps working.
            if case .current = previous,
               case let .creating(creating, _) = sharedProfileManager,
               creating.userId == next.userId
            {
                sharedProfileManager = previous
                profileStorage.setAppAccountToken(currentAppAccountToken)
            }
            throw error
        }
    }

    func logout() async throws(XeeError) {
        switch sharedProfileManager {
        case nil:
            break
        case let .current(manager):
            if manager.userId.isAnonymous {
                throw .unidentifiedUserLogout()
            }
        case let .creating(creating, task):
            if creating.userId.isAnonymous {
                _ = try await task.profileManager
                return
            }
            task.cancel()
        }

        profileStorage.clearProfile()

        let newAnonymousUserId = XeeUserId(
            profileId: profileStorage.profileId,
            customerId: nil
        )

        log.verbose("logout \(newAnonymousUserId) ")

        let task = createNewProfileOnServer(newAnonymousUserId, nil)
        sharedProfileManager = .creating(
            next: .init(userId: newAnonymousUserId),
            task: task
        )
        _ = try await task.profileManager
    }
}

private extension ProfileManager {
    enum Shared {
        case current(ProfileManager)
        case creating(next: OfflineProfileManager, task: Task<ProfileManager, Error>)
    }
}

private extension Task where Success == ProfileManager {
    var profileManager: ProfileManager {
        get async throws(XeeError) {
            do {
                return try await value
            } catch {
                if let xeeError = error as? XeeError {
                    throw xeeError
                }
                throw .profileWasChanged()
            }
        }
    }
}

extension Xee {
    var userId: XeeUserId? {
        switch sharedProfileManager {
        case nil:
            nil
        case let .current(manager):
            manager.userId
        case let .creating(next, _):
            next.userId
        }
    }

    var profileManager: ProfileManager? {
        if case let .current(manager) = sharedProfileManager {
            manager
        } else {
            nil
        }
    }

    var offlineProfileManager: OfflineProfileManager? {
        if case let .creating(manager, _) = sharedProfileManager {
            manager
        } else {
            nil
        }
    }

    func profileManager(withProfileId userId: XeeUserId) throws(XeeError) -> ProfileManager? {
        guard let manager = profileManager else { return nil }
        guard manager.isEqualProfileId(userId) else { throw .profileWasChanged() }
        return manager
    }

    /// The user whose profile the server is still making, when its ID is computed from the customer user ID and so
    /// cannot change: a paywall can be asked for under it without waiting.
    var creatingComputedUserId: XeeUserId? {
        guard case let .creating(next, _) = sharedProfileManager, next.userId.isComputed else { return nil }
        return next.userId
    }

    /// How long `getProfile(policy: .savedThenRefresh)` waits for a profile that is still being made.
    static let creatingProfileBudget: TaskDuration = .seconds(1)

    /// While a profile is being made (a first launch, `identify`, `logout`), the profile the app can show at once: the
    /// one it will have, with the access StoreKit verifies on the device (what an offline device gets). Nil when the
    /// profile exists, was made within `budget`, or could not be made (the caller then goes the normal way and meets
    /// the result or the error). It holds no `storeAccountToken`, and a purchase, `identify` or a paywall still waits
    /// for the created profile. The made profile reaches the app through `didLoadLatestProfile`.
    func profileWhileCreating(budget: TaskDuration) async -> XeeProfile? {
        guard let offline = offlineProfileManager else { return nil }
        let created = await finishes(within: budget) { [self] in _ = try await createdProfileManager }
        guard !created else { return nil }
        log.info("the profile is still being made after \(budget); answering with the access StoreKit verifies")
        return await profileWithOfflineAccessLevels(offline.currentProfile)
    }

    var createdProfileManager: ProfileManager {
        get async throws(XeeError) {
            switch sharedProfileManager {
            case nil:
                throw .notActivated()
            case let .current(manager):
                return manager
            case let .creating(_, task):
                do {
                    return try await withTaskCancellationWithError(CancellationError()) {
                        try await task.profileManager
                    }
                } catch {
                    if let xeeError = error as? XeeError {
                        throw xeeError
                    }
                    throw .profileWasChanged()
                }
            }
        }
    }
}

extension ProfileManager? {
    var orThrows: ProfileManager {
        get throws(XeeError) {
            switch self {
            case nil:
                throw .profileWasChanged()
            case let value?:
                value
            }
        }
    }
}
