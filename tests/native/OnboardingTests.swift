import Foundation

// Unit tests for the 3-step onboarding flow and dynamic per-app CleanupMode mapping.
// Compiled alongside v2t/native/AppWindow.swift by tests/native/run.zsh.

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct OnboardingTests {
    static func main() {
        // 1. CleanupMode maps cleanupEnabled + cleanupPerApp accurately.
        let state = AppState()
        check(state.cleanupMode == .perApp, "fresh AppState defaults to dynamic By app cleanup")
        check(CleanupMode.perApp.configPairs == ["cleanup.enabled", "true", "cleanup.per_app", "true"],
              "perApp sets cleanup.enabled=true and cleanup.per_app=true")
        check(CleanupMode.off.configPairs == ["cleanup.enabled", "false"],
              "off sets cleanup.enabled=false")
        check(CleanupMode.always.configPairs == ["cleanup.enabled", "true", "cleanup.per_app", "false"],
              "always sets cleanup.enabled=true and cleanup.per_app=false")

        state.cleanupEnabled = false
        check(state.cleanupMode == .off, "disabled cleanup maps to .off regardless of cleanupPerApp")
        state.cleanupEnabled = true
        state.cleanupPerApp = false
        check(state.cleanupMode == .always, "enabled without per_app maps to .always")

        var recordedPairs: [[String]] = []
        state.choose = { recordedPairs.append($0) }
        state.cleanupModeBinding.wrappedValue = .perApp
        check(recordedPairs.last == ["cleanup.enabled", "true", "cleanup.per_app", "true"],
              "cleanupModeBinding forwards configPairs to state.choose")

        // 2. OnboardingFlow progresses cleanly through the 3 steps.
        let flow = OnboardingFlow(state: state)
        state.onboarding = .permissions
        state.microphone = false
        state.accessibility = false
        check(!flow.canContinue(.permissions), "cannot continue from permissions before grants")
        check(flow.primaryActionTitle(.permissions) == "Allow Microphone",
              "first primary CTA asks for Microphone")

        var micRequested = 0
        var axRequested = 0
        var started = 0
        var finished = 0
        state.requestMicrophone = { micRequested += 1 }
        state.requestAccessibility = { axRequested += 1 }
        state.start = { started += 1 }
        state.finishOnboarding = { finished += 1; state.onboarding = nil }

        flow.performPrimaryAction(.permissions)
        check(micRequested == 1 && axRequested == 0, "primary CTA triggers requestMicrophone when mic missing")

        state.microphone = true
        check(flow.primaryActionTitle(.permissions) == "Open Accessibility Settings",
              "second primary CTA asks for Accessibility")
        flow.performPrimaryAction(.permissions)
        check(axRequested == 1, "primary CTA triggers requestAccessibility when ax missing")

        state.accessibility = true
        check(flow.canContinue(.permissions), "canContinue flips true once both permissions granted")
        flow.next(after: .permissions)
        check(state.onboarding == .speechAndCleanup, "advances from permissions to speechAndCleanup")
        check(started == 1, "starts engine automatically on entering speechAndCleanup with permissions granted")

        // 3. Step 2 blocks Continue while DMG engine install is running, and offers Try Again on error.
        state.engineInstalled = false
        state.installingEngine = true
        check(!flow.canContinue(.speechAndCleanup), "blocks Continue while engine is installing")

        state.installingEngine = false
        state.engineInstallError = "uv failed"
        check(flow.primaryActionTitle(.speechAndCleanup) == "Try Again", "shows Try Again on engine install error")
        var installCalls = 0
        state.installEngine = { installCalls += 1 }
        flow.performPrimaryAction(.speechAndCleanup)
        check(installCalls == 1, "Try Again triggers installEngine")

        state.engineInstallError = nil
        state.engineInstalled = true
        check(flow.canContinue(.speechAndCleanup), "allows Continue once engine installed")
        check(flow.primaryActionTitle(.speechAndCleanup) == "Continue", "CTA reads Continue when ready")
        flow.next(after: .speechAndCleanup)
        check(state.onboarding == .tryIt, "advances from speechAndCleanup to tryIt")

        // 4. Step 3 finishes onboarding.
        check(flow.primaryActionTitle(.tryIt) == "Done", "final step CTA reads Done")
        flow.performPrimaryAction(.tryIt)
        check(finished == 1 && state.onboarding == nil, "Done calls finishOnboarding and clears onboarding")

        // 5. Skipping permissions does not start the engine prematurely.
        let skipped = AppState()
        var skippedStarts = 0
        skipped.start = { skippedStarts += 1 }
        skipped.onboarding = .permissions
        OnboardingFlow(state: skipped).next(after: .permissions)
        check(skipped.onboarding == .speechAndCleanup && skippedStarts == 0,
              "skipping permissions does not auto-start the engine")

        // 6. Relaunch rules: honor onboardingDone even with default-only installs (no config/history).
        check(OnboardingFlow.shouldBegin(hasConfigOrHistory: false, started: false, done: false),
              "fresh install opens onboarding")
        check(OnboardingFlow.shouldBegin(hasConfigOrHistory: true, started: true, done: false),
              "unfinished onboarding resumes even if a setting created config.toml")
        check(!OnboardingFlow.shouldBegin(hasConfigOrHistory: false, started: true, done: true),
              "completed default-only install does not reopen onboarding on relaunch")
        check(!OnboardingFlow.shouldBegin(hasConfigOrHistory: true, started: false, done: false),
              "existing user upgrading skips onboarding")

        print("OnboardingTests: all passed")
    }
}
