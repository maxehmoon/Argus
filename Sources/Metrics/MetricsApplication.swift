import AppKit
import MetricsCore

@main
enum ArgusApplication {
  @MainActor
  static func main() {
    let application = NSApplication.shared
    if CommandLine.arguments.dropFirst() == ["--smoke-test"] {
      let smokeTest = RuntimeSmokeTest()
      application.delegate = smokeTest
      withExtendedLifetime(smokeTest) { application.run() }
      exit(EXIT_FAILURE)
    }

    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
  }
}

@MainActor
private final class RuntimeSmokeTest: NSObject, NSApplicationDelegate {
  private let sampler = SystemStatsSampler()
  private let options: SystemSampleOptions = [.cpu, .memory, .storage]

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)
    _ = sampler.sample(options: options)
    _ = Timer.scheduledTimer(
      timeInterval: 1,
      target: self,
      selector: #selector(checkSnapshot(_:)),
      userInfo: nil,
      repeats: false
    )
  }

  @objc private func checkSnapshot(_ timer: Timer) {
    let snapshot = sampler.sample(options: options)
    guard
      snapshot.cpuPercent != nil,
      let memoryUsed = snapshot.memoryUsed, memoryUsed > 0,
      let storage = snapshot.storage, storage.totalBytes > 0
    else {
      FileHandle.standardError.write(Data("Argus could not sample CPU, memory or storage.\n".utf8))
      exit(EXIT_FAILURE)
    }

    print("Argus launched and sampled CPU, memory and storage.")
    exit(EXIT_SUCCESS)
  }
}
