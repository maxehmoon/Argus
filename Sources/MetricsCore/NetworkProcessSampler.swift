import Darwin
import Foundation

public struct AppNetworkUsage: Sendable, Equatable {
  public let name: String
  public let bundlePath: String?
  public let downloadBytesPerSecond: Double
  public let uploadBytesPerSecond: Double

  public init(
    name: String,
    bundlePath: String?,
    downloadBytesPerSecond: Double,
    uploadBytesPerSecond: Double
  ) {
    self.name = name
    self.bundlePath = bundlePath
    self.downloadBytesPerSecond = downloadBytesPerSecond
    self.uploadBytesPerSecond = uploadBytesPerSecond
  }
}

public final class NetworkProcessSampler: Sendable {
  public init() {}

  public func topApplications(limit: Int = 5) async -> [AppNetworkUsage]? {
    guard limit > 0 else { return [] }
    let command = BoundedProcess()
    return await withTaskCancellationHandler {
      await Task.detached(priority: .utility) {
        guard
          let data = command.run(
            executable: "/usr/bin/nettop",
            arguments: [
              "-P", "-d", "-x", "-L", "2", "-s", "1", "-t", "external",
              "-J", "time,bytes_in,bytes_out", "-n",
            ],
            timeout: .seconds(NetTopOutputParser.maximumElapsedSeconds)
          ),
          let samples = NetTopOutputParser.parseFinalDeltaBlock(
            String(decoding: data, as: UTF8.self))
        else { return nil }
        return Self.applications(from: samples, limit: limit)
      }.value
    } onCancel: {
      command.cancel()
    }
  }

  private static func applications(from samples: [NetTopProcessSample], limit: Int)
    -> [AppNetworkUsage]
  {
    var identities: [pid_t: NetworkAppIdentity] = [:]
    identities.reserveCapacity(samples.count)
    for sample in samples where sample.hasTraffic {
      guard let processIdentifier = sample.processIdentifier,
        identities[processIdentifier] == nil,
        let identity = NetworkProcessIdentityResolver.identity(
          for: processIdentifier,
          fallbackName: sample.name
        )
      else {
        continue
      }
      identities[processIdentifier] = identity
    }

    return NetTopOutputParser.aggregate(
      samples,
      identitiesByProcessIdentifier: identities,
      limit: limit
    )
  }
}

struct NetTopProcessSample: Sendable, Equatable {
  let name: String
  let processIdentifier: pid_t?
  let downloadBytesPerSecond: Double
  let uploadBytesPerSecond: Double

  var hasTraffic: Bool {
    downloadBytesPerSecond > 0 || uploadBytesPerSecond > 0
  }
}

struct NetworkAppIdentity: Sendable, Equatable {
  let name: String
  let bundlePath: String?
}

enum NetTopOutputParser {
  static let maximumElapsedSeconds = 4.0

  static func parseFinalDeltaBlock(_ output: String) -> [NetTopProcessSample]? {
    var headerCount = 0
    var firstTimestamp: Double?
    var elapsedSeconds: Double?
    var finalBlock: [NetTopProcessSample] = []

    for rawLine in output.split(whereSeparator: \.isNewline) {
      let line = String(rawLine).trimmingCharacters(in: .whitespaces)
      guard !line.isEmpty else { continue }

      if line == "time,,bytes_in,bytes_out," || line == "time,,bytes_in,bytes_out" {
        headerCount += 1
        guard headerCount <= 2 else { return nil }
        continue
      }
      guard headerCount > 0 else { continue }
      guard let separator = line.firstIndex(of: ","),
        let timestamp = secondsSinceMidnight(line[..<separator])
      else { return nil }

      // Rows are timestamped as nettop writes them. Use the first row of each
      // block so every process in the ranking uses the same elapsed time.
      if headerCount == 1 {
        if firstTimestamp == nil { firstTimestamp = timestamp }
        continue
      }
      if elapsedSeconds == nil {
        guard let firstTimestamp else { return nil }
        let difference = timestamp - firstTimestamp
        let interval = difference < 0 ? difference + 86_400 : difference
        guard interval > 0, interval <= maximumElapsedSeconds else { return nil }
        elapsedSeconds = interval
      }
      guard let elapsedSeconds,
        let sample = parseDataRow(line[line.index(after: separator)...], elapsedSeconds: elapsedSeconds)
      else { return nil }
      finalBlock.append(sample)
    }

    return headerCount == 2 ? finalBlock : nil
  }

  static func aggregate(
    _ samples: [NetTopProcessSample],
    identitiesByProcessIdentifier: [pid_t: NetworkAppIdentity] = [:],
    limit: Int
  ) -> [AppNetworkUsage] {
    guard limit > 0 else { return [] }

    struct Totals {
      let name: String
      let bundlePath: String?
      var downloadBytesPerSecond: Double
      var uploadBytesPerSecond: Double
    }

    var totalsByApplication: [String: Totals] = [:]
    totalsByApplication.reserveCapacity(samples.count)

    for sample in samples where sample.hasTraffic {
      let identity =
        sample.processIdentifier.flatMap {
          identitiesByProcessIdentifier[$0]
        } ?? NetworkAppIdentity(name: sample.name, bundlePath: nil)
      let key = identity.bundlePath.map { "path:\($0)" } ?? "name:\(identity.name)"

      if var totals = totalsByApplication[key] {
        totals.downloadBytesPerSecond += sample.downloadBytesPerSecond
        totals.uploadBytesPerSecond += sample.uploadBytesPerSecond
        totalsByApplication[key] = totals
      } else {
        totalsByApplication[key] = Totals(
          name: identity.name,
          bundlePath: identity.bundlePath,
          downloadBytesPerSecond: sample.downloadBytesPerSecond,
          uploadBytesPerSecond: sample.uploadBytesPerSecond
        )
      }
    }

    return totalsByApplication.values
      .sorted { left, right in
        let leftTotal = left.downloadBytesPerSecond + left.uploadBytesPerSecond
        let rightTotal = right.downloadBytesPerSecond + right.uploadBytesPerSecond
        if leftTotal != rightTotal {
          return leftTotal > rightTotal
        }
        if left.downloadBytesPerSecond != right.downloadBytesPerSecond {
          return left.downloadBytesPerSecond > right.downloadBytesPerSecond
        }
        return left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
      }
      .prefix(limit)
      .map {
        AppNetworkUsage(
          name: $0.name,
          bundlePath: $0.bundlePath,
          downloadBytesPerSecond: $0.downloadBytesPerSecond,
          uploadBytesPerSecond: $0.uploadBytesPerSecond
        )
      }
  }

  private static func secondsSinceMidnight(_ timestamp: Substring) -> Double? {
    let parts = timestamp.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3,
      let hours = Int(parts[0]), (0..<24).contains(hours),
      let minutes = Int(parts[1]), (0..<60).contains(minutes),
      let seconds = Double(parts[2]), (0..<60).contains(seconds)
    else { return nil }
    return Double(hours * 3600 + minutes * 60) + seconds
  }

  private static func parseDataRow(_ line: Substring, elapsedSeconds: Double)
    -> NetTopProcessSample?
  {
    guard let columns = columnsParsedFromRight(line),
      let bytesIn = UInt64(unquoted(columns.second)),
      let bytesOut = UInt64(unquoted(columns.third))
    else { return nil }

    let processField = unquoted(columns.name)
    let process = splitProcessIdentifier(from: processField)
    guard !process.name.isEmpty else { return nil }

    return NetTopProcessSample(
      name: process.name,
      processIdentifier: process.identifier,
      downloadBytesPerSecond: Double(bytesIn) / elapsedSeconds,
      uploadBytesPerSecond: Double(bytesOut) / elapsedSeconds
    )
  }

  private static func columnsParsedFromRight(
    _ line: Substring
  ) -> (name: String, second: String, third: String)? {
    var content = line
    if content.last == "," {
      content.removeLast()
    }

    guard let thirdSeparator = content.lastIndex(of: ",") else { return nil }
    let third = content[content.index(after: thirdSeparator)...]
    let beforeThird = content[..<thirdSeparator]
    guard let secondSeparator = beforeThird.lastIndex(of: ",") else { return nil }

    let name = beforeThird[..<secondSeparator]
    let second = beforeThird[beforeThird.index(after: secondSeparator)...]
    return (
      String(name).trimmingCharacters(in: .whitespaces),
      String(second).trimmingCharacters(in: .whitespaces),
      String(third).trimmingCharacters(in: .whitespaces)
    )
  }

  private static func splitProcessIdentifier(
    from processField: String
  ) -> (name: String, identifier: pid_t?) {
    guard let separator = processField.lastIndex(of: ".") else {
      return (processField, nil)
    }

    let identifierStart = processField.index(after: separator)
    let identifierText = processField[identifierStart...]
    guard !identifierText.isEmpty,
      identifierText.allSatisfy(\.isNumber),
      let identifier = pid_t(identifierText)
    else {
      return (processField, nil)
    }

    return (String(processField[..<separator]), identifier)
  }

  private static func unquoted(_ field: String) -> String {
    let trimmed = field.trimmingCharacters(in: .whitespaces)
    guard trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"" else {
      return trimmed
    }

    return String(trimmed.dropFirst().dropLast())
      .replacingOccurrences(of: "\"\"", with: "\"")
  }
}

private enum NetworkProcessIdentityResolver {
  private static let pathBufferSize = 4 * 1_024

  static func identity(
    for processIdentifier: pid_t,
    fallbackName: String
  ) -> NetworkAppIdentity? {
    let path = withUnsafeTemporaryAllocation(
      of: CChar.self,
      capacity: pathBufferSize
    ) { buffer -> String? in
      guard let baseAddress = buffer.baseAddress else { return nil }
      let length = proc_pidpath(
        processIdentifier,
        baseAddress,
        UInt32(buffer.count)
      )
      guard length > 0 else { return nil }
      return String(cString: baseAddress)
    }

    guard let path, let bundlePath = outerApplicationPath(in: path) else {
      return nil
    }

    let applicationName = URL(fileURLWithPath: bundlePath)
      .deletingPathExtension()
      .lastPathComponent
    return NetworkAppIdentity(
      name: applicationName.isEmpty ? fallbackName : applicationName,
      bundlePath: bundlePath
    )
  }

  private static func outerApplicationPath(in executablePath: String) -> String? {
    if executablePath.hasSuffix(".app") {
      return executablePath
    }
    guard
      let range = executablePath.range(
        of: ".app/",
        options: [.caseInsensitive]
      )
    else {
      return nil
    }
    return String(executablePath[..<range.upperBound].dropLast())
  }
}

// Only the worker reads stdout; cancellation and launch share a lock so that a
// cancellation before launch cannot leave a child behind. Output is non-blocking
// and bounded as well as the process lifetime.
final class BoundedProcess: @unchecked Sendable {
  private let lock = NSLock()
  private let process = Process()
  private var cancelled = false

  func cancel() {
    lock.lock()
    defer { lock.unlock() }
    cancelled = true
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
  }

  func run(executable: String, arguments: [String], timeout: Duration = .seconds(4)) -> Data? {
    let output = Pipe()
    let reader = output.fileHandleForReading
    let writer = output.fileHandleForWriting
    defer { try? reader.close(); try? writer.close() }
    lock.lock()
    guard !cancelled else { lock.unlock(); return nil }
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice

    do {
      try process.run()
    } catch {
      lock.unlock()
      return nil
    }
    lock.unlock()
    try? writer.close()

    let descriptor = reader.fileDescriptor
    let flags = fcntl(descriptor, F_GETFL)
    guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
      cancel()
      process.waitUntilExit()
      return nil
    }
    let deadline = ContinuousClock.now.advanced(by: timeout)
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    var ended = false
    while ContinuousClock.now < deadline {
      lock.lock()
      let wasCancelled = cancelled
      lock.unlock()
      if wasCancelled { break }
      let count = read(descriptor, &buffer, buffer.count)
      if count > 0 {
        guard data.count + count <= 8 * 1_024 * 1_024 else { break }
        data.append(contentsOf: buffer.prefix(count))
      } else if count == 0 {
        ended = true
        if !process.isRunning {
          process.waitUntilExit()
          return process.terminationReason == .exit && process.terminationStatus == 0 ? data : nil
        }
      } else if errno != EAGAIN && errno != EINTR {
        break
      }
      if count <= 0 {
        // An inherited stdout or a child that closes stdout early must not hang
        // the sampler. poll also bounds cancellation latency to 50 ms.
        var descriptorState = pollfd(fd: ended ? -1 : descriptor, events: Int16(POLLIN), revents: 0)
        _ = poll(&descriptorState, 1, 50)
      }
    }
    cancel()
    process.waitUntilExit()
    return nil
  }
}
