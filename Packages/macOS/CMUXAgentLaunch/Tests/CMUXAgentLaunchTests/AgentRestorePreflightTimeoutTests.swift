import CMUXAgentLaunch
import Testing

@Suite("AgentRestorePreflightTimeout")
struct AgentRestorePreflightTimeoutTests {
    @Test func preflightTimeoutSupportsRaisedOverridesUpToMaximumCap() {
        #expect(AgentRestorePreflightInvocation.defaultTimeoutSeconds == 10)
        #expect(AgentRestorePreflightInvocation.maximumTimeoutSeconds == 60)
        #expect(AgentRestorePreflightInvocation.timeoutSeconds(environment: [:]) == 10)
        #expect(AgentRestorePreflightInvocation.timeoutSeconds(
            environment: [AgentRestorePreflightInvocation.timeoutEnvironmentKey: "0.5"]
        ) == 0.5)
        #expect(AgentRestorePreflightInvocation.timeoutSeconds(
            environment: [AgentRestorePreflightInvocation.timeoutEnvironmentKey: "30"]
        ) == 30)
        #expect(AgentRestorePreflightInvocation.timeoutSeconds(
            environment: [AgentRestorePreflightInvocation.timeoutEnvironmentKey: "999"]
        ) == 60)
        #expect(AgentRestorePreflightInvocation.timeoutSeconds(
            environment: [AgentRestorePreflightInvocation.timeoutEnvironmentKey: "-5"]
        ) == 10)
    }
}
