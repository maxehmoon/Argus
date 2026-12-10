import Testing

@testable import MetricsCore

@Suite("CPU temperature discovery")
struct CPUHardwareSamplerTests {
  @Test func retriesFailedSetupAtTheNextDiscovery() {
    let reader = SMCTemperatureReader()
    let started = ContinuousClock.now
    var setupAttempts = 0
    var reads = 0

    func sample(after elapsed: Duration) -> Double? {
      reader.read(
        candidateKeys: ["first"],
        at: started.advanced(by: elapsed),
        prepare: {
          setupAttempts += 1
          return setupAttempts > 1
        },
        temperature: { _ in
          reads += 1
          return 48
        }
      )
    }

    #expect(sample(after: .zero) == nil)
    #expect(sample(after: .seconds(1)) == nil)
    #expect(setupAttempts == 1)
    #expect(reads == 0)
    #expect(sample(after: .seconds(30)) == 48)
    #expect(setupAttempts == 2)
    #expect(reads == 1)
  }

  @Test(arguments: [false, true])
  func recoversSensorsMissingFromTheFirstDiscovery(hasWorkingSensor: Bool) {
    let reader = SMCTemperatureReader()
    let started = ContinuousClock.now
    var values: [String: Double] = hasWorkingSensor ? ["first": 44] : [:]
    var keysRead: [String] = []

    func sample(after elapsed: Duration) -> Double? {
      keysRead.removeAll()
      return reader.read(
        candidateKeys: ["first", "second"],
        at: started.advanced(by: elapsed),
        prepare: { true },
        temperature: { key in
          keysRead.append(key)
          return values[key]
        }
      )
    }

    #expect(sample(after: .zero) == values["first"])
    #expect(keysRead == ["first", "second"])

    values["second"] = 57
    #expect(sample(after: .seconds(1)) == values["first"])
    #expect(keysRead == (hasWorkingSensor ? ["first"] : []))

    #expect(sample(after: .seconds(30)) == 57)
    #expect(keysRead == ["first", "second"])
    #expect(sample(after: .seconds(31)) == 57)
    #expect(keysRead == (hasWorkingSensor ? ["first", "second"] : ["second"]))
  }
}
