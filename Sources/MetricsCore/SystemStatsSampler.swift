import Darwin
import Foundation
import IOKit

private struct CPUTicks: Equatable {
  let user: UInt32
  let system: UInt32
  let idle: UInt32
  let nice: UInt32
}

private struct CPUSample {
  let percent: Double?
  let breakdown: CPUUsageBreakdown?
}

private struct MemorySample {
  let usedBytes: UInt64?
  let breakdown: MemoryBreakdown?
}

private struct NetworkSample {
  let rate: CounterRates?
  let totalReceivedBytes: UInt64?
  let totalSentBytes: UInt64?
}

public final class SystemStatsSampler {
  private static let routeBufferHeadroom = 4 * 1_024

  private let hostPort: mach_port_t
  private let pageSize: UInt64
  private let physicalMemory: UInt64
  private let timebaseNumerator: UInt64
  private let timebaseDenominator: UInt64
  private let additionalSampler = AdditionalStatsSampler()

  private var previousCPU: CPUTicks?
  private var previousCPUTime: UInt64?
  private var networkIsConnected: Bool?
  private var currentInterfaces: [NetworkInterfaceIdentifier: IOCounters] = [:]
  private var networkRates = CounterRateSampler<NetworkInterfaceIdentifier>()
  private var storageRates = CounterRateSampler<UInt64>()
  private var physicalStorageDevices: [UInt64: Bool] = [:]

  private var routeMIB: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
  private var routeBuffer: [UInt8] = []

  var sampledNetworkInterfaceCount: Int {
    currentInterfaces.count
  }

  public init() {
    hostPort = mach_host_self()

    var hostPageSize = vm_size_t(getpagesize())
    if host_page_size(hostPort, &hostPageSize) != KERN_SUCCESS {
      hostPageSize = vm_size_t(getpagesize())
    }
    pageSize = UInt64(hostPageSize)
    physicalMemory = ProcessInfo.processInfo.physicalMemory

    var timebase = mach_timebase_info_data_t()
    if mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 {
      timebaseNumerator = UInt64(timebase.numer)
      timebaseDenominator = UInt64(timebase.denom)
    } else {
      timebaseNumerator = 1
      timebaseDenominator = 1
    }
  }

  deinit {
    mach_port_deallocate(mach_task_self_, hostPort)
  }

  public func sample(options: SystemSampleOptions = .all) -> StatsSnapshot {
    if !options.contains(.cpu) { previousCPU = nil; previousCPUTime = nil }
    if !options.contains(.network) {
      currentInterfaces.removeAll(keepingCapacity: true)
      networkRates = CounterRateSampler()
    }
    if !options.contains(.storage) { storageRates = CounterRateSampler() }
    let networkIdentity = options.contains(.network) ? additionalSampler.networkIdentity() : nil
    let now = mach_continuous_time()
    let cpu =
      options.contains(.cpu)
      ? sampleCPU(at: now)
      : CPUSample(percent: nil, breakdown: nil)
    let memory =
      options.contains(.memory)
      ? sampleMemory()
      : MemorySample(usedBytes: nil, breakdown: nil)
    let network =
      options.contains(.network)
      ? sampleNetwork(interfaceName: networkIdentity?.name, at: now)
      : NetworkSample(
        rate: nil,
        totalReceivedBytes: nil,
        totalSentBytes: nil
      )
    let storageActivity =
      options.contains(.storage)
      ? sampleStorageActivity(at: now)
      : nil

    return StatsSnapshot(
      cpuPercent: cpu.percent,
      memoryUsed: memory.usedBytes,
      memoryTotal: physicalMemory,
      downloadBytesPerSecond: network.rate?.first,
      uploadBytesPerSecond: network.rate?.second,
      storage: options.contains(.storage) ? additionalSampler.storage() : nil,
      battery: options.contains(.battery) ? additionalSampler.battery() : nil,
      swap: options.contains(.swap) ? additionalSampler.swap() : nil,
      loadAverages: options.contains(.load)
        ? additionalSampler.loadAverages()
        : nil,
      cpuBreakdown: cpu.breakdown,
      memoryBreakdown: memory.breakdown,
      networkDetails: options.contains(.network)
        ? NetworkDetails(
          totalReceivedBytes: network.totalReceivedBytes,
          totalSentBytes: network.totalSentBytes,
          isConnected: networkIsConnected,
          interfaceName: networkIdentity?.name,
          interfaceType: networkIdentity?.type,
          networkName: networkIdentity?.networkName,
          localAddress: networkIdentity?.localAddress,
          ipv6Address: networkIdentity?.ipv6Address,
          gatewayAddress: networkIdentity?.gatewayAddress,
          dnsServers: networkIdentity?.dnsServers ?? [],
          signalDBm: networkIdentity?.signalDBm,
          channelNumber: networkIdentity?.channelNumber,
          transmitRateMbps: networkIdentity?.transmitRateMbps
        )
        : nil,
      storageActivity: storageActivity
    )
  }

  public func invalidateBatteryCache() {
    additionalSampler.invalidateBattery()
  }

  public func invalidateNetworkIdentityCache() {
    additionalSampler.invalidateNetworkIdentity()
    networkRates = CounterRateSampler()
  }

  public func updateNetworkConnection(isConnected: Bool) {
    networkIsConnected = isConnected
    invalidateNetworkIdentityCache()
  }

  private func sampleCPU(at now: UInt64) -> CPUSample {
    var load = host_cpu_load_info_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
    )
    let result = withUnsafeMutablePointer(to: &load) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
      }
    }
    guard result == KERN_SUCCESS else {
      previousCPU = nil
      previousCPUTime = nil
      return CPUSample(percent: nil, breakdown: nil)
    }

    let current = CPUTicks(
      user: load.cpu_ticks.0,
      system: load.cpu_ticks.1,
      idle: load.cpu_ticks.2,
      nice: load.cpu_ticks.3
    )
    defer { previousCPU = current; previousCPUTime = now }
    guard let previousCPU, let previousCPUTime,
      now > previousCPUTime, seconds(now - previousCPUTime) <= 10
    else {
      return CPUSample(percent: nil, breakdown: nil)
    }

    let user = tickDelta(from: previousCPU.user, to: current.user)
    let system = tickDelta(from: previousCPU.system, to: current.system)
    let idle = tickDelta(from: previousCPU.idle, to: current.idle)
    let nice = tickDelta(from: previousCPU.nice, to: current.nice)
    let total = user + system + idle + nice

    guard total > 0 else {
      return CPUSample(percent: nil, breakdown: nil)
    }
    let userPercent = Double(user + nice) / Double(total) * 100
    let systemPercent = Double(system) / Double(total) * 100
    let idlePercent = Double(idle) / Double(total) * 100
    return CPUSample(
      percent: min(100, userPercent + systemPercent),
      breakdown: CPUUsageBreakdown(
        userPercent: userPercent,
        systemPercent: systemPercent,
        idlePercent: idlePercent
      )
    )
  }

  private func sampleMemory() -> MemorySample {
    var statistics = vm_statistics64_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
    )
    let result = withUnsafeMutablePointer(to: &statistics) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
      }
    }
    guard result == KERN_SUCCESS else {
      return MemorySample(usedBytes: nil, breakdown: nil)
    }

    // Activity Monitor's high-level categories use resident internal pages
    // after subtracting purgeable memory, plus wired and compressed memory.
    // `active_count` alone is not equivalent to "App Memory".
    let internalPages = UInt64(statistics.internal_page_count)
    let purgeablePages = UInt64(statistics.purgeable_count)
    let appPages = internalPages - min(internalPages, purgeablePages)
    let wiredPages = UInt64(statistics.wire_count)
    let compressedPages = UInt64(statistics.compressor_page_count)
    let freePages = UInt64(statistics.free_count)
    let usedPages = appPages + wiredPages + compressedPages
    return MemorySample(
      usedBytes: min(physicalMemory, usedPages * pageSize),
      breakdown: MemoryBreakdown(
        appBytes: appPages * pageSize,
        wiredBytes: wiredPages * pageSize,
        compressedBytes: compressedPages * pageSize,
        freeBytes: freePages * pageSize,
        pressureLevel: sampleMemoryPressureLevel()
      )
    )
  }

  private func sampleMemoryPressureLevel() -> MemoryPressureLevel {
    var rawValue: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard
      sysctlbyname(
        "kern.memorystatus_vm_pressure_level",
        &rawValue,
        &size,
        nil,
        0
      ) == 0
    else { return .unavailable }
    return memoryPressureLevel(rawValue: rawValue)
  }

  private func seconds(_ ticks: UInt64) -> Double {
    Double(ticks) * Double(timebaseNumerator) / Double(timebaseDenominator) / 1_000_000_000
  }

  private func sampleNetwork(interfaceName: String?, at now: UInt64) -> NetworkSample {
    currentInterfaces.removeAll(keepingCapacity: true)
    if let interfaceName {
      let index = if_nametoindex(interfaceName)
      if index != 0, let counters = readInterfaceCounters(index: index) {
        currentInterfaces[NetworkInterfaceIdentifier(name: interfaceName, index: index)] = counters
      }
    }
    let rate = networkRates.sample(currentInterfaces, at: seconds(now))
    let totals = currentInterfaces.values.first
    return NetworkSample(
      rate: rate,
      totalReceivedBytes: totals?.first,
      totalSentBytes: totals?.second
    )
  }

  private func sampleStorageActivity(at now: UInt64) -> StorageActivity? {
    storageRates.sample(readStorageBytes(), at: seconds(now)).map {
      StorageActivity(readBytesPerSecond: $0.first, writeBytesPerSecond: $0.second)
    }
  }

  private func readStorageBytes() -> [UInt64: IOCounters]? {
    var iterator: io_iterator_t = 0
    guard
      IOServiceGetMatchingServices(
        kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator
      ) == KERN_SUCCESS
    else { return nil }
    defer { IOObjectRelease(iterator) }

    var counters: [UInt64: IOCounters] = [:]
    var seenDevices: Set<UInt64> = []
    defer {
      physicalStorageDevices = physicalStorageDevices.filter { seenDevices.contains($0.key) }
    }
    var service = IOIteratorNext(iterator)
    while service != 0 {
      defer {
        IOObjectRelease(service)
        service = IOIteratorNext(iterator)
      }
      var identifier: UInt64 = 0
      guard IORegistryEntryGetRegistryEntryID(service, &identifier) == KERN_SUCCESS else {
        continue
      }
      seenDevices.insert(identifier)
      if physicalStorageDevices[identifier] == nil {
        let characteristics =
          IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, "Protocol Characteristics" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
          ) as? [String: Any]
        // Leave incomplete metadata uncached so the next sample can retry it.
        physicalStorageDevices[identifier] = isPhysicalStorageDevice(characteristics)
      }
      guard physicalStorageDevices[identifier] == true,
        let property = IORegistryEntryCreateCFProperty(
          service, "Statistics" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [String: Any],
        let bytesRead = property["Bytes (Read)"] as? NSNumber,
        let bytesWritten = property["Bytes (Write)"] as? NSNumber
      else { continue }
      counters[identifier] = IOCounters(
        first: bytesRead.uint64Value, second: bytesWritten.uint64Value)
    }
    return counters.isEmpty ? nil : counters
  }

  private func readInterfaceCounters(index: UInt32) -> IOCounters? {
    routeMIB[5] = Int32(bitPattern: index)
    if routeBuffer.isEmpty {
      routeBuffer = [UInt8](repeating: 0, count: Self.routeBufferHeadroom)
    }
    for attempt in 0..<2 {
      var length = routeBuffer.count
      let result = routeMIB.withUnsafeMutableBufferPointer { mib in
        routeBuffer.withUnsafeMutableBytes { buffer in
          sysctl(mib.baseAddress, u_int(mib.count), buffer.baseAddress, &length, nil, 0)
        }
      }

      if result == 0 {
        return routeBuffer.withUnsafeBytes {
          Self.parseRouteMessages($0, length: length, interfaceIndex: index)
        }
      }
      guard errno == ENOMEM, attempt == 0 else { return nil }
      var requiredSize = 0
      let sizeResult = routeMIB.withUnsafeMutableBufferPointer {
        sysctl($0.baseAddress, u_int($0.count), nil, &requiredSize, nil, 0)
      }
      guard sizeResult == 0 else { return nil }
      let newSize = max(routeBuffer.count * 2, requiredSize + Self.routeBufferHeadroom)
      routeBuffer = [UInt8](repeating: 0, count: newSize)
    }
    return nil
  }

  private static func parseRouteMessages(
    _ buffer: UnsafeRawBufferPointer, length: Int, interfaceIndex: UInt32
  ) -> IOCounters? {
    guard (0...buffer.count).contains(length) else { return nil }
    var offset = 0
    var counters: IOCounters?
    while offset < length {
      guard length - offset >= 4 else { return nil }
      let messageLength = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
      let messageType = buffer.load(fromByteOffset: offset + 3, as: UInt8.self)
      guard messageLength >= 4, messageLength <= length - offset else { return nil }

      if Int32(messageType) == RTM_IFINFO2,
        messageLength >= MemoryLayout<if_msghdr2>.size
      {
        let info = buffer.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
        let isLoopback = (info.ifm_flags & IFF_LOOPBACK) != 0

        if !isLoopback, UInt32(info.ifm_index) == interfaceIndex {
          // One routing layer only: never add a tunnel to its backing link.
          counters = IOCounters(
            first: info.ifm_data.ifi_ibytes, second: info.ifm_data.ifi_obytes
          )
        }
      }

      offset += messageLength
    }

    return counters
  }
}

struct NetworkInterfaceIdentifier: Hashable {
  let name: String
  let index: UInt32
}

struct IOCounters: Equatable {
  let first: UInt64
  let second: UInt64
}

struct CounterRates: Equatable {
  let first: Double
  let second: Double
}

struct CounterRateSampler<Key: Hashable> {
  private var previous: (values: [Key: IOCounters], time: Double)?

  mutating func sample(_ current: [Key: IOCounters]?, at time: Double) -> CounterRates? {
    guard let current, !current.isEmpty else {
      previous = nil
      return nil
    }
    defer { previous = (current, time) }
    guard let previous, time > previous.time, time - previous.time <= 10 else { return nil }
    var first = 0.0
    var second = 0.0
    var matched = false
    for (identifier, value) in current {
      guard let prior = previous.values[identifier],
        value.first >= prior.first, value.second >= prior.second
      else { continue }
      first += Double(value.first - prior.first)
      second += Double(value.second - prior.second)
      matched = true
    }
    guard matched else { return nil }
    return CounterRates(
      first: first / (time - previous.time), second: second / (time - previous.time))
  }
}

func isPhysicalStorageDevice(_ characteristics: [String: Any]?) -> Bool? {
  let interconnect = characteristics?["Physical Interconnect"] as? String
  let location = characteristics?["Physical Interconnect Location"] as? String
  if interconnect == "Virtual Interface" || location == "File" || location == "RAM" {
    return false
  }
  guard let interconnect, !interconnect.isEmpty, let location, !location.isEmpty else {
    return nil
  }
  return true
}

func tickDelta(from previous: UInt32, to current: UInt32) -> UInt64 {
  if current >= previous {
    return UInt64(current - previous)
  }
  return UInt64(UInt32.max - previous) + UInt64(current) + 1
}

func memoryPressureLevel(rawValue: Int32) -> MemoryPressureLevel {
  switch rawValue {
  case 1: .normal
  case 2: .warning
  case 4: .critical
  default: .unavailable
  }
}
