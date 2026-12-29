import Foundation
import Testing
@testable import SwitcherCore

@MainActor
struct UsageRefreshTests {
    @Test func fiveProfilesLimitConcurrentReads() async throws {
        let fixture = try await UsageFixture(count: 5)
        defer { fixture.clean() }
        await fixture.refresh()
        let peak = await fixture.client.peak
        let attempts = await fixture.client.attempts
        print("Five simulated profiles: peak reads \(peak), profiles read \(attempts.count)")
        #expect(peak <= 2)
        #expect(attempts.count == 5)
        #expect(attempts.values.allSatisfy { $0 == 1 })
        #expect(fixture.model.usageStates.values.filter { $0.displayedUsage != nil }.count == 5)
    }

    @Test func transientTimeoutRetriesOnlyTheAffectedProfile() async throws {
        let fixture = try await UsageFixture(count: 5)
        defer { fixture.clean() }
        await fixture.client.fail("sample-3", with: [.timeout])
        await fixture.refresh()
        let attempts = await fixture.client.attempts
        #expect(attempts["sample-3"] == 2)
        #expect(attempts.values.reduce(0, +) == 6)
        #expect(fixture.model.usageStates.count == 5)
        #expect(fixture.model.usageStates.values.allSatisfy { $0.displayedUsage?.remainingPercent == 75 })
    }

    @Test func repeatedTimeoutKeepsCacheAndStops() async throws {
        let fixture = try await UsageFixture(count: 1)
        defer { fixture.clean() }
        await fixture.refresh()
        await fixture.client.fail("sample-1", with: [.timeout, .timeout, .timeout])
        await fixture.refresh()
        let attempts = await fixture.client.attempts
        #expect(attempts["sample-1"] == 3)
        let state = try #require(fixture.model.usageStates.values.first)
        #expect(state.displayedUsage?.remainingPercent == 75)
        #expect(state.refreshError != nil)
    }

    @Test func otherFailuresAreNotRetried() async throws {
        let fixture = try await UsageFixture(count: 2)
        defer { fixture.clean() }
        await fixture.client.fail("sample-1", with: [.identityUnavailable])
        await fixture.client.fail("sample-2", with: [.remoteError(code: 429, message: "rate limited")])
        await fixture.refresh()
        let attempts = await fixture.client.attempts
        #expect(attempts.values.reduce(0, +) == 2)
        let states = fixture.model.usageStates
        #expect(states.count == 2)
        for state in states.values {
            guard case .unavailable(let message) = state else {
                Issue.record("First read failures should be unavailable without a cache")
                continue
            }
            #expect(!message.isEmpty)
        }
    }

    @Test func cancellationStopsQueuedReadsAndRetries() async throws {
        let fixture = try await UsageFixture(count: 5)
        defer { fixture.clean() }
        await fixture.client.fail("sample-1", with: [.timeout])
        await fixture.client.pauseReads()
        fixture.model.refreshWeeklyUsage()
        for _ in 0..<200 {
            if await fixture.client.peak >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        fixture.model.stopBackgroundUsageRefresh()
        await fixture.model.waitForWeeklyUsageRefresh()
        let attempts = await fixture.client.attempts
        #expect(attempts.values.reduce(0, +) == 2)
    }
}

@MainActor
private struct UsageFixture {
    let root: URL
    let client: UsageProbe
    let model: AccountController

    init(count: Int) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-tests-\(UUID())")
        let active = root.appendingPathComponent("active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        let store = AccountStore(baseURL: root.appendingPathComponent("data"), activeHomeURL: active)
        let probe = UsageProbe()
        client = probe
        model = AccountController(store: store, codex: probe,
            switchService: SwitchService(desktop: NoopDesktop(), store: store, codex: probe))
        _ = try await store.loadRegistry()
        for index in 1...count {
            let name = "sample-\(index)"
            let email = "\(name)@example.test"
            let profile = AccountProfile(id: UUID(), displayName: name, email: email,
                                         accountID: name, createdAt: Date())
            let home = try await store.createProfileDirectory(id: profile.id)
            try TestAuthFixture.authJSON(accountID: name, email: email)
                .write(to: home.appendingPathComponent("auth.json"))
            try await store.addProfile(profile)
        }
        await model.start()
    }

    func refresh() async {
        model.refreshWeeklyUsage()
        await model.waitForWeeklyUsageRefresh()
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

private actor UsageProbe: AccountClient {
    private var failures: [String: [CodexClientError]] = [:]
    private var active = 0
    private var paused = false
    private(set) var peak = 0
    private(set) var attempts: [String: Int] = [:]

    func fail(_ account: String, with errors: [CodexClientError]) { failures[account] = errors }
    func pauseReads() { paused = true }

    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        guard let id = expectedAccountID else { throw CodexClientError.identityUnavailable }
        attempts[id, default: 0] += 1
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        try await Task.sleep(for: paused ? .seconds(10) : .milliseconds(60))
        if var pending = failures[id], !pending.isEmpty {
            let error = pending.removeFirst()
            failures[id] = pending
            throw error
        }
        return WeeklyUsage(remainingPercent: 75)
    }

    func readIdentity(profileHome: URL) async throws -> AccountIdentity { throw CodexClientError.identityUnavailable }
    func login(profileHome: URL) async throws -> AccountIdentity { throw CodexClientError.identityUnavailable }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        throw CodexClientError.identityUnavailable
    }
}
