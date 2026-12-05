#if canImport(Testing)

@testable import Xee
import Foundation
import Testing

/// How often the SDK talks to the server on its own: the profile sync while the app is open, and the
/// retries of a failed profile create at first launch.
struct SyncPacingTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Profile sync while the app is open

    @Test func theProfileIsSyncedEveryFiveMinutes() {
        #expect(LifecycleManager.profileSyncInterval == 300)
    }

    @Test func aProfileNeverSyncedThisLaunchIsSyncedNow() {
        #expect(LifecycleManager.syncDelay(syncedAt: nil, now: now) == 0)
    }

    @Test func aRecentSyncPushesTheNextOneBack() {
        #expect(LifecycleManager.syncDelay(syncedAt: now.addingTimeInterval(-30), now: now) == 270)
        #expect(LifecycleManager.syncDelay(syncedAt: now, now: now) == 300)
    }

    @Test func aSyncOlderThanTheIntervalIsDueNow() {
        #expect(LifecycleManager.syncDelay(syncedAt: now.addingTimeInterval(-300), now: now) == 0)
        #expect(LifecycleManager.syncDelay(syncedAt: now.addingTimeInterval(-3600), now: now) == 0)
    }

    @Test func aSyncDatedInTheFutureByAChangedClockIsDueNow() {
        #expect(LifecycleManager.syncDelay(syncedAt: now.addingTimeInterval(120), now: now) == 0)
    }

    @Test func failedSyncsBackOffFromTenSecondsUpToTheInterval() {
        #expect(LifecycleManager.retryDelay(afterFailures: 1) == 10)
        #expect(LifecycleManager.retryDelay(afterFailures: 2) == 20)
        #expect(LifecycleManager.retryDelay(afterFailures: 3) == 40)
        #expect(LifecycleManager.retryDelay(afterFailures: 6) == 300)
        #expect(LifecycleManager.retryDelay(afterFailures: 50) == 300)
    }

    // MARK: - Profile create at first launch

    @Test func theFirstCreateRetryWaitsOneSecond() {
        #expect(Xee.profileCreateRetryDelay(afterFailures: 1, jitter: 0) == 1)
    }

    @Test func createRetriesDoubleEachTime() {
        #expect(Xee.profileCreateRetryDelay(afterFailures: 2, jitter: 0) == 2)
        #expect(Xee.profileCreateRetryDelay(afterFailures: 3, jitter: 0) == 4)
        #expect(Xee.profileCreateRetryDelay(afterFailures: 5, jitter: 0) == 16)
    }

    /// Short enough that `getProfile()`, which waits for the create, answers soon after the network returns.
    @Test func createRetriesNeverWaitMoreThanThirtySeconds() {
        #expect(Xee.profileCreateRetryDelay(afterFailures: 6, jitter: 0) == 30)
        #expect(Xee.profileCreateRetryDelay(afterFailures: 6, jitter: 1) == 30)
        #expect(Xee.profileCreateRetryDelay(afterFailures: 1000, jitter: 1) == 30)
    }

    @Test func jitterSpreadsDevicesByUpToAQuarter() {
        #expect(Xee.profileCreateRetryDelay(afterFailures: 3, jitter: 1) == 5)
        #expect(Xee.profileCreateRetryDelay(afterFailures: 3, jitter: 0.5) == 4.5)
    }

    @Test func aBadAttemptCountOrJitterStillGivesASaneWait() {
        #expect(Xee.profileCreateRetryDelay(afterFailures: 0, jitter: 0) == 1)
        #expect(Xee.profileCreateRetryDelay(afterFailures: 2, jitter: -3) == 2)
        #expect(Xee.profileCreateRetryDelay(afterFailures: 2, jitter: 9) == 2.5)
    }
}

#endif
