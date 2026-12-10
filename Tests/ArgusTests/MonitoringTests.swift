import AppKit
import Testing

@testable import Argus

@Suite("Application monitoring")
struct MonitoringTests {
  @Test @MainActor
  func systemTimerFiresDuringMenuTracking() {
    var refreshCount = 0
    let timer = scheduleSystemRefresh(every: 1, firstFireAfter: 0) { refreshCount += 1 }
    defer { timer.invalidate() }

    let deadline = Date(timeIntervalSinceNow: 0.5)
    while refreshCount == 0, RunLoop.main.run(mode: .eventTracking, before: deadline),
      Date() < deadline
    {}

    #expect(refreshCount == 1)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func invalidatedLookupCannotReplaceTheNewCache(cancelOldRequest: Bool) async throws {
    let requests = LookupRequests()
    let lookup = PublicIPLookup { _ in await requests.response() }
    let old = Task { await lookup.fetch(generation: 0) }
    await requests.waitForOldRequest()
    if cancelOldRequest { old.cancel() }
    await lookup.invalidate(before: 1)

    let new = await lookup.fetch(generation: 1)
    await requests.completeOldRequest()
    let obsolete = await old.value
    let cached = await lookup.fetch(generation: 1)

    #expect(new?.ipAddress == "198.51.100.2")
    #expect(obsolete == nil)
    #expect(cached?.ipAddress == "198.51.100.2")
    #expect(await requests.count == 2)
  }
}

private actor LookupRequests {
  private(set) var count = 0
  private var oldResponse: CheckedContinuation<Data, Never>?
  private var oldRequestStarted: CheckedContinuation<Void, Never>?

  func response() async -> Data {
    count += 1
    if count == 1 {
      return await withCheckedContinuation { continuation in
        oldResponse = continuation
        oldRequestStarted?.resume()
        oldRequestStarted = nil
      }
    }
    return Self.reply(ip: "198.51.100.2")
  }

  func waitForOldRequest() async {
    if oldResponse != nil { return }
    await withCheckedContinuation { oldRequestStarted = $0 }
  }

  func completeOldRequest() {
    oldResponse?.resume(returning: Self.reply(ip: "192.0.2.1"))
    oldResponse = nil
  }

  private static func reply(ip: String) -> Data {
    Data("{\"ip\":\"\(ip)\",\"country_code\":\"GB\",\"success\":true}".utf8)
  }
}
