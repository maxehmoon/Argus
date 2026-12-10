import AppKit
import Sparkle

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private lazy var preferences = WidgetPreferences()
  private lazy var updaterController = SPUStandardUpdaterController(
    startingUpdater: true,
    updaterDelegate: nil,
    userDriverDelegate: nil
  )
  private var menuBarController: MenuBarController?
  private var settingsWindowController: SettingsWindowController?

  func applicationDidFinishLaunching(_ notification: Notification) {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    guard environment["XCTestConfigurationFilePath"] == nil,
      environment["XCTestBundlePath"] == nil
    else { return }
    #endif

    NSApp.setActivationPolicy(.accessory)
    installApplicationMenu()

    let controller = MenuBarController(
      preferences: preferences,
      showSettings: { [weak self] in
        self?.showSettings()
      }
    )
    menuBarController = controller
    controller.start()
    _ = updaterController
  }

  func applicationWillTerminate(_ notification: Notification) {
    menuBarController?.stop()
  }

  func applicationShouldHandleReopen(
    _ sender: NSApplication,
    hasVisibleWindows flag: Bool
  ) -> Bool {
    showSettings()
    return true
  }

  private func installApplicationMenu() {
    let mainMenu = NSMenu()
    let applicationItem = NSMenuItem()
    let applicationMenu = NSMenu()
    let settingsItem = NSMenuItem(
      title: "Settings…",
      action: #selector(showSettings),
      keyEquivalent: ","
    )
    settingsItem.target = self
    applicationMenu.addItem(settingsItem)
    applicationMenu.addItem(.separator())
    applicationMenu.addItem(
      withTitle: "Quit Argus", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"
    ).target = NSApp
    applicationItem.submenu = applicationMenu
    mainMenu.addItem(applicationItem)
    NSApp.mainMenu = mainMenu
  }

  @objc
  private func showSettings() {
    if settingsWindowController == nil {
      settingsWindowController = SettingsWindowController(
        preferences: preferences,
        checkForUpdates: { [weak self] in
          self?.updaterController.checkForUpdates(nil)
        }
      )
    }
    settingsWindowController?.present()
  }
}
