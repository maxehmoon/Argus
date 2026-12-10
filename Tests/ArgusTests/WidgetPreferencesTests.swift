import Foundation
import ServiceManagement
import Testing

@testable import Argus

@Suite("Widget preferences")
@MainActor
struct WidgetPreferencesTests {
  @Test
  func usesStableDefaults() {
    withDefaults { defaults in
      let preferences = WidgetPreferences(defaults: defaults)

      #expect(preferences.enabledWidgets.contains(.cpu))
      #expect(preferences.enabledWidgets.contains(.memory))
      #expect(preferences.enabledWidgets.contains(.network))
      #expect(preferences.refreshRate == .balanced)
      #expect(preferences.graphPeriod == .threeMinutes)
      #expect(preferences.animateChanges)
      #expect(preferences.showPublicIP)
    }
  }

  @Test
  func persistsEveryUserSetting() {
    withDefaults { defaults in
      let preferences = WidgetPreferences(defaults: defaults)
      preferences.setEnabled(true, for: .storage)
      preferences.setEnabled(false, for: .memory)
      preferences.setRefreshRate(.everySecond)
      preferences.setGraphPeriod(.fiveMinutes)
      preferences.setAnimateChanges(false)
      preferences.setShowPublicIP(false)

      let restored = WidgetPreferences(defaults: defaults)
      #expect(restored.isEnabled(.storage))
      #expect(!restored.isEnabled(.memory))
      #expect(restored.refreshRate == .everySecond)
      #expect(restored.graphPeriod == .fiveMinutes)
      #expect(!restored.animateChanges)
      #expect(!restored.showPublicIP)
    }
  }

  @Test
  func keepsAtLeastOneWidgetEnabled() {
    withDefaults { defaults in
      let preferences = WidgetPreferences(defaults: defaults)
      for widget in WidgetKind.allCases where widget != .cpu {
        preferences.setEnabled(false, for: widget)
      }

      preferences.setEnabled(false, for: .cpu)
      #expect(preferences.enabledWidgets == [.cpu])
    }
  }

  @Test
  func publishesMotionPreferenceChangesImmediately() {
    withDefaults { defaults in
      let preferences = WidgetPreferences(defaults: defaults)
      var changes: [Bool] = []
      preferences.onAnimateChangesChange = { changes.append($0) }
      preferences.setAnimateChanges(false)
      preferences.setAnimateChanges(false)
      preferences.setAnimateChanges(true)
      #expect(changes == [false, true])
    }
  }

  private func withDefaults(
    _ body: (UserDefaults) -> Void
  ) {
    let suiteName = "com.maxmoon.argus.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }
    body(defaults)
  }
}

@Suite("Start at login")
struct StartAtLoginTests {
  @Test
  func pendingAndEnabledRegistrationsCanBeRemoved() {
    for status in [SMAppService.Status.requiresApproval, .enabled] {
      var registrations = 0
      var removals = 0

      #expect(status.isRegisteredForLogin)
      status.updateLoginRegistration(
        enabled: false, register: { registrations += 1 }, unregister: { removals += 1 }
      )
      status.updateLoginRegistration(
        enabled: true, register: { registrations += 1 }, unregister: { removals += 1 }
      )

      #expect(registrations == 0)
      #expect(removals == 1)
    }
  }

  @Test
  func unregisteredServiceRegistersWhenEnabled() {
    let status = SMAppService.Status.notRegistered
    var registrations = 0
    var removals = 0

    #expect(!status.isRegisteredForLogin)
    status.updateLoginRegistration(
      enabled: true, register: { registrations += 1 }, unregister: { removals += 1 }
    )
    status.updateLoginRegistration(
      enabled: false, register: { registrations += 1 }, unregister: { removals += 1 }
    )

    #expect(registrations == 1)
    #expect(removals == 0)
  }
}
