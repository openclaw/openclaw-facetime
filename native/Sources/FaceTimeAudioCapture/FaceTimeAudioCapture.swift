@preconcurrency import AVFoundation
import AudioToolbox
import Darwin
import Foundation
import Security

private let defaultProcessNames = ["avconferenced", "FaceTime", "Phone"]
private let outputSampleRate = 24_000.0
private let allowedSigningIdentifiers: Set<String> = [
  "com.apple.FaceTime",
  "com.apple.avconferenced",
  "com.apple.mobilephone",
]

private enum CaptureError: LocalizedError {
  case audioProcessNotFound([String])
  case ambiguousAudioOwners([String])
  case coreAudio(String, OSStatus)
  case inputRouteMismatch(String, [String])
  case outputRouteMismatch(String, [String])
  case audioOwnerChanged(String)
  case invalidAudioFormat
  case usageDescriptionMissing
  case conversionFailed(String)
  case standardOutputClosed

  var errorDescription: String? {
    switch self {
    case .audioProcessNotFound(let names):
      return
        "No active Apple-signed FaceTime audio owner was found (looked for: \(names.joined(separator: ", "))). Connect the call before starting the bridge."
    case .ambiguousAudioOwners(let owners):
      return
        "Multiple Apple-signed FaceTime audio owners are active (\(owners.joined(separator: ", "))). Close unrelated calls and retry."
    case .coreAudio(let operation, let status):
      return "\(operation) failed with Core Audio status \(status)."
    case .inputRouteMismatch(let owner, let devices):
      let selected = devices.isEmpty ? "none" : devices.joined(separator: ", ")
      return
        "\(owner) is not routed to OpenClaw-Mic (input devices: \(selected)). Select OpenClaw-Mic in the call app before retrying."
    case .outputRouteMismatch(let owner, let devices):
      let selected = devices.isEmpty ? "none" : devices.joined(separator: ", ")
      return
        "\(owner) is not routed exclusively to physical output devices (output devices: \(selected)). Select speakers or headphones in the call app before retrying."
    case .audioOwnerChanged(let owners):
      return
        "The active FaceTime audio owner changed while the bridge was running (active owners: \(owners)). The call was stopped to avoid capturing or playing the wrong process."
    case .invalidAudioFormat:
      return "Core Audio returned an unsupported audio format."
    case .usageDescriptionMissing:
      return
        "The capture helper is missing its embedded NSAudioCaptureUsageDescription. Restart OpenClaw to rebuild the FaceTime plugin artifact."
    case .conversionFailed(let message):
      return "Audio conversion failed: \(message)"
    case .standardOutputClosed:
      return "Capture stdout closed; waiting for the parent control stream."
    }
  }
}

private let captureQueueOverflowError = CaptureError.conversionFailed(
  "bounded capture queue overflow")

private struct Arguments {
  var checkOnly = false
  var listDefaultDevices = false
  var listProcesses = false
  var processNames = defaultProcessNames

  static func parse(_ raw: [String]) -> Arguments {
    var result = Arguments()
    var customProcessNames: [String] = []
    var index = 0
    while index < raw.count {
      switch raw[index] {
      case "--check":
        result.checkOnly = true
      case "--default-devices":
        result.listDefaultDevices = true
      case "--list-processes":
        result.listProcesses = true
      case "--process":
        index += 1
        guard index < raw.count, !raw[index].hasPrefix("-"),
          !raw[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
          fputs("facetime-audio-capture: --process requires a nonblank process name\\n", stderr)
          exit(2)
        }
        customProcessNames.append(raw[index])
      default:
        fputs("Unknown argument: \(raw[index])\n", stderr)
        exit(2)
      }
      index += 1
    }
    if !customProcessNames.isEmpty {
      result.processNames = customProcessNames
    }
    return result
  }
}

private struct AudioDeviceDescription: Codable {
  let isAggregate: Bool
  let name: String
  let uid: String
}

private struct DefaultAudioDevices: Codable {
  let input: AudioDeviceDescription
  let output: AudioDeviceDescription
}

extension AudioObjectID {
  fileprivate static var system: AudioObjectID { AudioObjectID(kAudioObjectSystemObject) }

  fileprivate func read<T>(
    _ selector: AudioObjectPropertySelector,
    defaultValue: T
  ) throws -> T {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var dataSize: UInt32 = 0
    var status = AudioObjectGetPropertyDataSize(
      self,
      &address,
      0,
      nil,
      &dataSize)
    guard status == noErr else {
      throw CaptureError.coreAudio("Read property size \(selector)", status)
    }
    var value = defaultValue
    status = withUnsafeMutablePointer(to: &value) { pointer in
      AudioObjectGetPropertyData(
        self,
        &address,
        0,
        nil,
        &dataSize,
        pointer)
    }
    guard status == noErr else {
      throw CaptureError.coreAudio("Read property \(selector)", status)
    }
    return value
  }

  fileprivate func readProcessList() throws -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyProcessObjectList,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var dataSize: UInt32 = 0
    var status = AudioObjectGetPropertyDataSize(self, &address, 0, nil, &dataSize)
    guard status == noErr else {
      throw CaptureError.coreAudio("Read audio process list size", status)
    }
    var values = [AudioObjectID](
      repeating: kAudioObjectUnknown,
      count: Int(dataSize) / MemoryLayout<AudioObjectID>.size)
    status = AudioObjectGetPropertyData(self, &address, 0, nil, &dataSize, &values)
    guard status == noErr else {
      throw CaptureError.coreAudio("Read audio process list", status)
    }
    return values
  }

  fileprivate func readObjectIDs(
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope
  ) throws -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: scope,
      mElement: kAudioObjectPropertyElementMain)
    var dataSize: UInt32 = 0
    var status = AudioObjectGetPropertyDataSize(self, &address, 0, nil, &dataSize)
    guard status == noErr else {
      throw CaptureError.coreAudio("Read object list size \(selector)", status)
    }
    var values = [AudioObjectID](
      repeating: kAudioObjectUnknown,
      count: Int(dataSize) / MemoryLayout<AudioObjectID>.size)
    status = AudioObjectGetPropertyData(self, &address, 0, nil, &dataSize, &values)
    guard status == noErr else {
      throw CaptureError.coreAudio("Read object list \(selector)", status)
    }
    return values
  }

  fileprivate func readString(_ selector: AudioObjectPropertySelector) throws -> String {
    try read(selector, defaultValue: "" as CFString) as String
  }
}

private func processName(pid: pid_t, requireIdentity: Bool = false) throws -> String {
  var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
  let count = proc_name(pid, &buffer, UInt32(buffer.count))
  guard count > 0 else {
    if requireIdentity {
      throw CaptureError.audioOwnerChanged("unreadable process identity for pid \(pid)")
    }
    return "pid-\(pid)"
  }
  return String(cString: buffer)
}

private func isAppleSigned(pid: pid_t) throws -> Bool {
  let attributes = [kSecGuestAttributePid as String: Int(pid)] as CFDictionary
  var code: SecCode?
  let lookup = SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code)
  guard lookup == errSecSuccess, let code else {
    throw CaptureError.coreAudio("Read audio process signing identity", lookup)
  }
  var requirement: SecRequirement?
  let created = SecRequirementCreateWithString(
    "anchor apple" as CFString, SecCSFlags(), &requirement)
  guard created == errSecSuccess, let requirement else {
    throw CaptureError.coreAudio("Create Apple signing requirement", created)
  }
  let verified = SecCodeCheckValidity(code, SecCSFlags(), requirement)
  if [errSecCSReqFailed, errSecCSUnsigned, errSecCSSignatureFailed].contains(verified) {
    return false
  }
  guard verified == errSecSuccess else {
    throw CaptureError.coreAudio("Verify audio process signing identity", verified)
  }
  return true
}

private func readAudioProcesses(requireCompleteSnapshot: Bool = false) throws -> [AudioProcess] {
  try AudioObjectID.system.readProcessList().compactMap { objectID in
    var processID: pid_t?
    do {
      let pid: pid_t = try objectID.read(kAudioProcessPropertyPID, defaultValue: -1)
      processID = pid
      let identity = try CapturedProcessIdentity.read(pid: pid)
      let running: UInt32 = try objectID.read(
        kAudioProcessPropertyIsRunningOutput,
        defaultValue: 0)
      let bundleID: String
      if requireCompleteSnapshot {
        bundleID = try objectID.readString(kAudioProcessPropertyBundleID)
      } else {
        bundleID = (try? objectID.readString(kAudioProcessPropertyBundleID)) ?? ""
      }
      let executableName = try processName(pid: pid, requireIdentity: requireCompleteSnapshot)
      guard try isAppleSigned(pid: pid) else {
        return nil
      }
      guard try CapturedProcessIdentity.read(pid: pid) == identity else {
        throw CaptureError.audioOwnerChanged("process generation changed during discovery")
      }
      let trustedIdentity =
        bundleID.isEmpty && executableName == "avconferenced"
        ? "com.apple.avconferenced" : bundleID
      let name =
        trustedIdentity == "com.apple.FaceTime"
        ? "FaceTime" : trustedIdentity == "com.apple.mobilephone" ? "Phone" : executableName
      return AudioProcess(
        bundleID: bundleID,
        name: name,
        objectID: objectID,
        identity: identity,
        runningOutput: running != 0,
        trustedIdentity: trustedIdentity)
    } catch {
      if requireCompleteSnapshot {
        if let pid = processID, pid > 0, Darwin.kill(pid, 0) != 0 && errno == ESRCH {
          return nil
        }
        throw error
      }
      return nil
    }
  }
}

private func readDefaultAudioDevice(
  _ selector: AudioObjectPropertySelector
) throws -> AudioDeviceDescription {
  let device: AudioDeviceID = try AudioObjectID.system.read(
    selector,
    defaultValue: AudioDeviceID(kAudioObjectUnknown))
  let objectClass: AudioClassID = try device.read(
    kAudioObjectPropertyClass,
    defaultValue: AudioClassID(0))
  return AudioDeviceDescription(
    isAggregate: objectClass == kAudioAggregateDeviceClassID,
    name: try device.readString(kAudioObjectPropertyName),
    uid: try device.readString(kAudioDevicePropertyDeviceUID))
}

private func readDefaultAudioDevices() throws -> DefaultAudioDevices {
  try DefaultAudioDevices(
    input: readDefaultAudioDevice(kAudioHardwarePropertyDefaultInputDevice),
    output: readDefaultAudioDevice(kAudioHardwarePropertyDefaultOutputDevice))
}

private func inputDeviceNames(_ process: AudioProcess) throws -> [String] {
  let inputDevices = try process.objectID.readObjectIDs(
    kAudioProcessPropertyDevices,
    scope: kAudioObjectPropertyScopeInput)
  return try inputDevices.compactMap { device in
    // The process device list can include its output-only speaker even under
    // input scope during a FaceTime handoff. Only a device with input streams
    // can source microphone audio, so output-only devices are safe to ignore.
    let inputStreams = try device.readObjectIDs(
      kAudioDevicePropertyStreams,
      scope: kAudioDevicePropertyScopeInput)
    guard !inputStreams.isEmpty else {
      return nil
    }
    return try device.readString(kAudioObjectPropertyName)
  }
}

private func outputRouteDevices(_ process: AudioProcess) throws -> [OpenClawOutputRouteDevice] {
  let outputDevices = try process.objectID.readObjectIDs(
    kAudioProcessPropertyDevices,
    scope: kAudioObjectPropertyScopeOutput)
  return try outputDevices.map { device in
    let name = try device.readString(kAudioObjectPropertyName)
    let objectClass: AudioClassID = try device.read(
      kAudioObjectPropertyClass,
      defaultValue: AudioClassID(0))
    let transport: UInt32 = try device.read(
      kAudioDevicePropertyTransportType,
      defaultValue: UInt32(0))
    let physical = objectClass != kAudioAggregateDeviceClassID
      && transport != kAudioDeviceTransportTypeVirtual
      && !name.localizedCaseInsensitiveContains("BlackHole")
      && !name.hasPrefix("OpenClaw-")
    return OpenClawOutputRouteDevice(name: name, physical: physical)
  }
}

private func requireExpectedActiveOwner(
  _ expected: AudioProcess,
  requestedNames: Set<String>
) throws {
  let current = try resolveActiveOwner(requestedNames: requestedNames)
  guard current.hasSameIdentity(as: expected) else {
    throw CaptureError.audioOwnerChanged("\(current.name) pid=\(current.pid)")
  }
}

private func selectActiveOwner(_ active: [AudioProcess]) -> AudioProcess? {
  if active.count == 1 {
    return active[0]
  }
  let mediaOwners = active.filter { $0.trustedIdentity == "com.apple.avconferenced" }
  if mediaOwners.count == 1 {
    // FaceTime and Phone are UI companions for the same call while
    // avconferenced owns its media. Prefer the media process instead of
    // treating the normal companion pair as two unrelated calls.
    return mediaOwners[0]
  }
  return nil
}

private func activeAudioOwners(
  requestedNames: Set<String>,
  requireCompleteSnapshot: Bool = false
) throws -> [AudioProcess] {
  try readAudioProcesses(requireCompleteSnapshot: requireCompleteSnapshot).filter {
    $0.runningOutput
      && requestedNames.contains($0.name.lowercased())
      && allowedSigningIdentifiers.contains($0.trustedIdentity)
  }
}

private func discoverActiveOwner(
  requestedNames: Set<String>,
  requireCompleteSnapshot: Bool = false
) throws -> AudioProcess? {
  let active = try activeAudioOwners(
    requestedNames: requestedNames, requireCompleteSnapshot: requireCompleteSnapshot)
  if active.isEmpty { return nil }
  guard let selected = selectActiveOwner(active) else {
    let description = active.map { "\($0.name) pid=\($0.pid)" }.joined(separator: ", ")
    throw CaptureError.audioOwnerChanged(description)
  }
  return selected
}

private func resolveActiveOwner(requestedNames: Set<String>) throws -> AudioProcess {
  guard let selected = try discoverActiveOwner(requestedNames: requestedNames) else {
    throw CaptureError.audioOwnerChanged("none")
  }
  return selected
}

private func waitForActiveOwner(
  requestedNames: Set<String>,
  processNames: [String],
  timeout: Duration
) async throws -> AudioProcess {
  let deadline = ContinuousClock.now + timeout
  var active: [AudioProcess] = []
  while ContinuousClock.now < deadline {
    active = try activeAudioOwners(requestedNames: requestedNames)
    if let selected = selectActiveOwner(active) {
      return selected
    }
    // FaceTime and avconferenced briefly overlap while an answered call moves
    // to its steady audio owner. Wait through that handoff, but retain the
    // fail-closed ambiguity check if more than one owner remains active.
    try await Task.sleep(for: .milliseconds(100))
  }
  if active.count > 1 {
    throw CaptureError.ambiguousAudioOwners(
      active.map { "\($0.name) pid=\($0.pid)" })
  }
  throw CaptureError.audioProcessNotFound(processNames)
}

private func waitForOpenClawRoutes(
  _ process: AudioProcess,
  requestedNames: Set<String>,
  phase: OpenClawInputRoutePhase
) async throws {
  let deadline = ContinuousClock.now + .seconds(10)
  var inputNames: [String] = []
  var outputDecision = OpenClawOutputRouteDecision.retry
  while ContinuousClock.now < deadline {
    try requireExpectedActiveOwner(process, requestedNames: requestedNames)
    outputDecision = decideOpenClawOutputRoute(try outputRouteDevices(process))
    switch outputDecision {
    case .ready, .retry:
      break
    case .fail(let names):
      throw CaptureError.outputRouteMismatch(
        "\(process.name) pid=\(process.pid)", names)
    }
    inputNames = (try? inputDeviceNames(process)) ?? []
    switch decideOpenClawInputRoute(inputNames, phase: phase) {
    case .ready:
      if outputDecision == .ready {
        return
      }
    case .retry:
      break
    case .fail(let failedNames):
      throw CaptureError.inputRouteMismatch(
        "\(process.name) pid=\(process.pid)", failedNames)
    }
    try await Task.sleep(for: .milliseconds(100))
  }
  if outputDecision == .retry {
    throw CaptureError.outputRouteMismatch("\(process.name) pid=\(process.pid)", [])
  }
  throw CaptureError.inputRouteMismatch(
    "\(process.name) pid=\(process.pid)", inputNames)
}

private final class ConverterInput: @unchecked Sendable {
  var buffer: AVAudioPCMBuffer?

  init(_ buffer: AVAudioPCMBuffer) {
    self.buffer = buffer
  }
}

private final class PCMWriter: @unchecked Sendable {
  // Keep enough preallocated slots to absorb short scheduler stalls without
  // allocating or blocking the realtime CoreAudio callback.
  private static let slotCount = 64
  private static let slotFrames: AVAudioFrameCount = 8192
  private let targetFormat = AVAudioFormat(
    commonFormat: .pcmFormatInt16,
    sampleRate: outputSampleRate,
    channels: 1,
    interleaved: true)!
  private let sourceFormat: AVAudioFormat
  private let converter: AVAudioConverter
  private let slots: [AVAudioPCMBuffer]
  private let worker = DispatchQueue(label: "ai.openclaw.facetime-capture-writer")
  private let pending = FixedSlotQueue(capacity: PCMWriter.slotCount)
  private let onFailure: @Sendable (Error) -> Void
  private lazy var workerSignal: DispatchSourceUserDataAdd = {
    let source = DispatchSource.makeUserDataAddSource(queue: self.worker)
    source.setEventHandler { [weak self] in self?.drainPending() }
    source.resume()
    return source
  }()

  init(
    streamDescription: AudioStreamBasicDescription,
    onFailure: @escaping @Sendable (Error) -> Void
  ) throws {
    var description = streamDescription
    guard let sourceFormat = AVAudioFormat(streamDescription: &description),
      let converter = AVAudioConverter(from: sourceFormat, to: self.targetFormat)
    else {
      throw CaptureError.invalidAudioFormat
    }
    self.sourceFormat = sourceFormat
    self.converter = converter
    self.onFailure = onFailure
    self.slots = try (0..<Self.slotCount).map { _ in
      guard let buffer = AVAudioPCMBuffer(
        pcmFormat: sourceFormat,
        frameCapacity: Self.slotFrames)
      else { throw CaptureError.invalidAudioFormat }
      return buffer
    }
    _ = self.workerSignal
  }

  func enqueue(_ audioBufferList: UnsafePointer<AudioBufferList>) -> Bool {
    let result = self.pending.tryEnqueue { slotIndex in
      let source = UnsafeMutableAudioBufferListPointer(
        UnsafeMutablePointer(mutating: audioBufferList))
      // AVAudioPCMBuffer narrows mDataByteSize to frameLength. Restore the full
      // capacity before reusing a slot that previously held a shorter callback.
      self.slots[slotIndex].frameLength = Self.slotFrames
      let target = UnsafeMutableAudioBufferListPointer(
        self.slots[slotIndex].mutableAudioBufferList)
      guard source.count == target.count else { return false }
      let bytesPerFrame = max(
        Int(self.sourceFormat.streamDescription.pointee.mBytesPerFrame), 1)
      var frameLength = Int.max
      for index in 0..<source.count {
        let byteCount = Int(source[index].mDataByteSize)
        guard byteCount <= Int(target[index].mDataByteSize),
          let sourceData = source[index].mData,
          let targetData = target[index].mData
        else { return false }
        memcpy(targetData, sourceData, byteCount)
        target[index].mDataByteSize = UInt32(byteCount)
        frameLength = min(frameLength, byteCount / bytesPerFrame)
      }
      guard frameLength >= 0, frameLength <= Int(Self.slotFrames) else { return false }
      self.slots[slotIndex].frameLength = AVAudioFrameCount(frameLength)
      return true
    }
    switch result {
    case .enqueued, .replacedOldest:
      self.workerSignal.add(data: 1)
      return true
    case .droppedContention, .droppedFull:
      // The realtime callback must never block behind the drain worker. A
      // dropped frame is safer than treating bounded backpressure as a fatal
      // capture failure and tearing down a healthy call.
      return true
    case .rejected:
      return false
    }
  }

  private func drainPending() {
    while true {
      guard let slotIndex = self.pending.removeFirst() else {
        return
      }
      do {
        try self.convertAndWrite(self.slots[slotIndex])
      } catch {
        self.onFailure(error)
      }
      self.pending.complete(slotIndex)
    }
  }

  private func convertAndWrite(_ sourceBuffer: AVAudioPCMBuffer) throws {
    let ratio = self.targetFormat.sampleRate / self.sourceFormat.sampleRate
    let capacity = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 1
    guard
      let outputBuffer = AVAudioPCMBuffer(
        pcmFormat: self.targetFormat,
        frameCapacity: capacity)
    else {
      throw CaptureError.invalidAudioFormat
    }

    let input = ConverterInput(sourceBuffer)
    var conversionError: NSError?
    let status = self.converter.convert(to: outputBuffer, error: &conversionError) { _, status in
      guard let buffer = input.buffer else {
        status.pointee = .noDataNow
        return nil
      }
      input.buffer = nil
      status.pointee = .haveData
      return buffer
    }
    if status == .error {
      throw CaptureError.conversionFailed(
        conversionError?.localizedDescription ?? "unknown converter error")
    }
    guard outputBuffer.frameLength > 0,
      let samples = outputBuffer.int16ChannelData?[0]
    else {
      return
    }
    let byteCount = Int(outputBuffer.frameLength) * MemoryLayout<Int16>.size
    if !CaptureStandardOutput.write(Data(bytes: samples, count: byteCount), to: .standardOutput) {
      throw CaptureError.standardOutputClosed
    }
  }
}

private final class CaptureLifecycle: @unchecked Sendable {
  private let lock = NSLock()
  private let failureQueue = DispatchQueue(label: "ai.openclaw.facetime-capture-failure")
  let parentLoss = ParentLossCoordinator()
  private var terminationSignals: [any DispatchSourceSignal] = []
  private var failure: Error?
  private lazy var captureOverflowSignal: DispatchSourceUserDataAdd = {
    let source = DispatchSource.makeUserDataAddSource(queue: self.failureQueue)
    source.setEventHandler { [weak self] in
      _ = self?.fail(captureQueueOverflowError)
    }
    source.resume()
    return source
  }()

  init() {
    _ = self.captureOverflowSignal
    for signalNumber in [SIGINT, SIGTERM] {
      signal(signalNumber, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
      source.setEventHandler { [weak self] in self?.parentLoss.requestStop() }
      source.resume()
      self.terminationSignals.append(source)
    }
  }

  deinit {
    for source in self.terminationSignals { source.cancel() }
  }

  func fail(_ error: Error) -> Bool {
    self.lock.lock()
    defer { self.lock.unlock() }
    guard self.failure == nil else { return false }
    self.failure = error
    return true
  }

  func signalCaptureOverflow() {
    self.captureOverflowSignal.add(data: 1)
  }

  func state() -> (failure: Error?, stopping: Bool) {
    self.lock.lock()
    let failure = self.failure
    self.lock.unlock()
    return (failure, self.parentLoss.isStopping())
  }
}

private func settleCapturedCarrier(_ expected: AudioProcess) -> Bool {
  func hasExited() -> Bool {
    expected.identity.hasExited()
  }
  func stillOwnsCapturedProcess() throws -> Bool {
    try readAudioProcesses(requireCompleteSnapshot: true).contains {
      $0.hasSameIdentity(as: expected)
    }
  }
  for signal in [SIGTERM, SIGKILL] {
    if hasExited() { return true }
    do {
      // A complete snapshot can also prove the captured audio object retired
      // while its UI process remains alive. Never signal that stale identity.
      if try !stillOwnsCapturedProcess() { return true }
    } catch {
      return false
    }
    let result = expected.identity.sendSignal(signal)
    if result == ESRCH { return true }
    guard result == 0 else { return hasExited() }
    for _ in 0..<10 {
      if hasExited() { return true }
      usleep(50_000)
    }
  }
  return hasExited()
}

private func startReadingParentCommands(
  markCloseSafe: @escaping @Sendable () -> Void,
  unexpectedEOF: @escaping @Sendable () -> Void
) {
  DispatchQueue.global(qos: .userInitiated).async {
    defer { unexpectedEOF() }
    let headerSize = 5
    let safeClose: UInt8 = 4
    var buffered = Data()
    while true {
      let chunk = FileHandle.standardInput.availableData
      guard !chunk.isEmpty else { return }
      buffered.append(chunk)
      while buffered.count >= headerSize {
        let type = buffered[buffered.startIndex]
        let length = buffered.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length <= 256 * 1024 else { return }
        let frameLength = headerSize + Int(length)
        guard buffered.count >= frameLength else { break }
        // Skip whole playback frames, including any marker bytes inside PCM.
        buffered.removeFirst(frameLength)
        if type == safeClose && length == 4 {
          markCloseSafe()
        }
      }
    }
  }
}

private final class ProcessTap: CarrierSuppressionTap, @unchecked Sendable {
  private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
  private var ioProcID: AudioDeviceIOProcID?
  private var tapID = AudioObjectID(kAudioObjectUnknown)
  private let tapDescription: CATapDescription
  private let writer: PCMWriter
  private let lifecycle: CaptureLifecycle

  init(processObjectIDs: [AudioObjectID], lifecycle: CaptureLifecycle) throws {
    self.lifecycle = lifecycle
    self.tapDescription = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
    self.tapDescription.uuid = UUID()
    // Capture the call owner while suppressing only that process at hardware.
    // This remains effective across default-output and volume changes.
    self.tapDescription.muteBehavior = .muted

    var createdTapID = AudioObjectID(kAudioObjectUnknown)
    var status = AudioHardwareCreateProcessTap(self.tapDescription, &createdTapID)
    guard status == noErr else {
      throw CaptureError.coreAudio("Create FaceTime process tap", status)
    }
    self.tapID = createdTapID
    fputs("facetime-audio-capture: created FaceTime process tap\n", stderr)

    do {
      let streamDescription: AudioStreamBasicDescription = try createdTapID.read(
        kAudioTapPropertyFormat,
        defaultValue: AudioStreamBasicDescription())
      self.writer = try PCMWriter(streamDescription: streamDescription) { [lifecycle] error in
        if lifecycle.fail(error) {
          fputs("facetime-audio-capture: fatal: \(error.localizedDescription)\n", stderr)
        }
        if let captureError = error as? CaptureError, case .standardOutputClosed = captureError {
          lifecycle.parentLoss.requestStop()
        }
      }
    } catch {
      // A throwing initializer has no initialized writer and cannot use stop().
      // Retried emergency capture must not leak the tap allocated above.
      _ = AudioHardwareDestroyProcessTap(createdTapID)
      throw error
    }

    // Keep hardware subdevices out of this aggregate. A duplex headset would
    // add unrelated input buffers to the callback, which is tap-format-only.
    let aggregateDescription: [String: Any] = [
      kAudioAggregateDeviceNameKey: "OpenClaw FaceTime Capture",
      kAudioAggregateDeviceUIDKey: "ai.openclaw.facetime-capture.\(UUID().uuidString)",
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceIsStackedKey: false,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceTapListKey: [
        [
          kAudioSubTapDriftCompensationKey: true,
          kAudioSubTapUIDKey: self.tapDescription.uuid.uuidString,
        ]
      ],
    ]
    status = AudioHardwareCreateAggregateDevice(
      aggregateDescription as CFDictionary,
      &self.aggregateDeviceID)
    guard status == noErr else {
      self.stop()
      throw CaptureError.coreAudio("Create private aggregate tap device", status)
    }
    fputs("facetime-audio-capture: created private aggregate tap device\n", stderr)
  }

  func start() throws {
    let queue = DispatchQueue(label: "ai.openclaw.facetime-core-audio-tap")
    var createdIOProcID: AudioDeviceIOProcID?
    var status = AudioDeviceCreateIOProcIDWithBlock(
      &createdIOProcID,
      self.aggregateDeviceID,
      queue
    ) { [writer = self.writer, lifecycle = self.lifecycle] _, inputData, _, _, _ in
      if !writer.enqueue(inputData) {
        lifecycle.signalCaptureOverflow()
      }
    }
    guard status == noErr, let createdIOProcID else {
      throw CaptureError.coreAudio("Create tap I/O callback", status)
    }
    self.ioProcID = createdIOProcID
    status = AudioDeviceStart(self.aggregateDeviceID, createdIOProcID)
    guard status == noErr else {
      throw CaptureError.coreAudio("Start FaceTime process tap", status)
    }
    fputs("facetime-audio-capture: started FaceTime process tap\n", stderr)
  }

  func stop() {
    if self.aggregateDeviceID != kAudioObjectUnknown {
      if let ioProcID = self.ioProcID {
        _ = AudioDeviceStop(self.aggregateDeviceID, ioProcID)
        _ = AudioDeviceDestroyIOProcID(self.aggregateDeviceID, ioProcID)
        self.ioProcID = nil
      }
      _ = AudioHardwareDestroyAggregateDevice(self.aggregateDeviceID)
      self.aggregateDeviceID = kAudioObjectUnknown
    }
    if self.tapID != kAudioObjectUnknown {
      _ = AudioHardwareDestroyProcessTap(self.tapID)
      self.tapID = kAudioObjectUnknown
    }
  }

  deinit {
    self.stop()
  }
}

private func startProcessTap(
  _ process: AudioProcess,
  lifecycle: CaptureLifecycle
) throws -> ProcessTap {
  let tap = try ProcessTap(processObjectIDs: [process.objectID], lifecycle: lifecycle)
  try tap.start()
  return tap
}

private func waitForTerminationSignal(
  _ lifecycle: CaptureLifecycle,
  process: AudioProcess,
  requestedNames: Set<String>,
  ownerRef: CaptureCarrierOwner
) async throws {
  var currentProcess = process
  var reportedFailure = false
  var nextRouteCheck = ContinuousClock.now
  while true {
    let state = lifecycle.state()
    if state.stopping && ownerRef.stopCaptures() {
      return
    }
    if let failure = state.failure, !reportedFailure {
      reportedFailure = true
      fputs("facetime-audio-capture: fatal-safety-retained: \(failure.localizedDescription)\n", stderr)
    }
    if ContinuousClock.now >= nextRouteCheck {
      do {
        let activeProcess: AudioProcess
        do {
          activeProcess = try resolveActiveOwner(requestedNames: requestedNames)
        } catch CaptureError.audioOwnerChanged {
          // FaceTime can briefly stop both candidate processes while moving
          // the live call between FaceTime and avconferenced. Retain the
          // existing muted tap while the legitimate owner settles.
          activeProcess = try await waitForActiveOwner(
            requestedNames: requestedNames,
            processNames: requestedNames.sorted(),
            timeout: carrierHandoffGracePeriod)
        }
        if !activeProcess.hasSameIdentity(as: currentProcess) {
          // Start the replacement tap before releasing any prior tap so a
          // legitimate Apple audio-owner handoff has no audible gap.
          try ownerRef.capture(activeProcess)
          if state.failure != nil {
            // A broken output pipe does not revoke suppression ownership while
            // the ordered control stream still owns the close decision.
            currentProcess = activeProcess
          } else {
            try await waitForOpenClawRoutes(
              activeProcess,
              requestedNames: requestedNames,
              phase: .steadyState)
            // The new owner is fully routed before the prior muted tap is
            // released, so handoff is gapless without retaining stale capture.
            if ownerRef.finishHandoff(activeProcess) {
              currentProcess = activeProcess
              fputs(
                "facetime-audio-capture: rebound process tap to \(activeProcess.name) pid=\(activeProcess.pid)\n",
                stderr)
            }
          }
        }
        if state.failure == nil {
          let outputDecision = decideOpenClawOutputRoute(try outputRouteDevices(currentProcess))
          switch outputDecision {
          case .ready, .retry:
            break
          case .fail(let names):
            throw CaptureError.outputRouteMismatch(
              "\(currentProcess.name) pid=\(currentProcess.pid)", names)
          }
          let inputNames = (try? inputDeviceNames(currentProcess)) ?? []
          let inputDecision = decideOpenClawInputRoute(inputNames, phase: .steadyState)
          switch inputDecision {
          case .ready:
            break
          case .retry:
            break
          case .fail(let names):
            throw CaptureError.inputRouteMismatch(
              "\(currentProcess.name) pid=\(currentProcess.pid)", names)
          }
          if inputDecision == .retry || outputDecision == .retry {
            // Applying transmission state can briefly clear either process
            // device list. Retain the muted tap while both expected routes return.
            try await waitForOpenClawRoutes(
              currentProcess,
              requestedNames: requestedNames,
              phase: .steadyState)
          }
        }
      } catch {
        if lifecycle.fail(error) {
          fputs("facetime-audio-capture: fatal-safety-retained: \(error.localizedDescription)\n", stderr)
        }
      }
      nextRouteCheck = ContinuousClock.now + .milliseconds(250)
    }
    try await Task.sleep(for: .milliseconds(50))
  }
}

@main
private struct FaceTimeAudioCapture {
  static func main() async {
    // Gateway loss closes stdout as well as stdin. Keep the tap alive while
    // the EOF watchdog confirms carrier termination instead of dying on SIGPIPE.
    CaptureStandardOutput.ignoreBrokenPipeSignal()
    do {
      let raw = Array(CommandLine.arguments.dropFirst())
      if raw.contains("--help") || raw.contains("-h") {
        print("""
          Usage: facetime-audio-capture [--check] [--process NAME ...]
                 facetime-audio-capture --list-processes | --default-devices
                 facetime-audio-capture --select-backend [--app FaceTime|Phone]
                 facetime-audio-capture --version

          Capture 24 kHz mono PCM16 on stdout. Repeat --process to select audio owners.
          --check briefly taps an owner. --list-processes and --default-devices report audio state.
          --select-backend may load the helper into the selected app (default FaceTime).
          """)
        return
      }
      if raw == ["--version"] {
        let file = Bundle.main.executableURL?.resolvingSymlinksInPath()
          .deletingLastPathComponent().appendingPathComponent("VERSION")
        let version = file.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        print(version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "development")
        return
      }
      if raw.first == "--select-backend" {
        guard raw.count == 1 || (raw.count == 3 && raw[1] == "--app"
          && ["FaceTime", "Phone"].contains(raw[2])) else {
          fputs("Usage: facetime-audio-capture --select-backend [--app FaceTime|Phone]\n", stderr)
          exit(2)
        }
        let selection = selectHelperBackend(
          app: raw.count == 3 ? raw[2] : "FaceTime",
          executable: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(selection))
        try FileHandle.standardOutput.write(contentsOf: Data("\n".utf8))
        return
      }
      let arguments = Arguments.parse(raw)
      guard
        let usageDescription = Bundle.main.object(
          forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String,
        !usageDescription.isEmpty
      else {
        throw CaptureError.usageDescriptionMissing
      }
      if arguments.listDefaultDevices {
        let data = try JSONEncoder().encode(readDefaultAudioDevices())
        try FileHandle.standardOutput.write(contentsOf: data)
        try FileHandle.standardOutput.write(contentsOf: Data("\n".utf8))
        return
      }
      let processes = try readAudioProcesses()
      if arguments.listProcesses {
        for process in processes.sorted(by: { $0.name < $1.name }) {
          let inputs = (try? inputDeviceNames(process))?.joined(separator: ",") ?? "unavailable"
          fputs(
            "\(process.name)\tpid=\(process.pid)\toutput=\(process.runningOutput ? "active" : "idle")\tinputs=\(inputs)\tbundle=\(process.bundleID)\ttrusted=\(process.trustedIdentity)\n",
            stderr)
        }
        return
      }
      let requestedNames = Set(arguments.processNames.map { $0.lowercased() })
      let authorized = processes.filter {
        requestedNames.contains($0.name.lowercased())
          && allowedSigningIdentifiers.contains($0.trustedIdentity)
      }
      let selected: AudioProcess
      if arguments.checkOnly {
        let active = authorized.filter(\.runningOutput)
        if let activeOwner = selectActiveOwner(active) {
          selected = activeOwner
        } else if active.count > 1 {
          throw CaptureError.ambiguousAudioOwners(
            active.map { "\($0.name) pid=\($0.pid)" })
        } else if let idle = authorized.first {
          selected = idle
        } else {
          throw CaptureError.audioProcessNotFound(arguments.processNames)
        }
      } else {
        selected = try await waitForActiveOwner(
          requestedNames: requestedNames,
          processNames: arguments.processNames,
          // The parent gives capture startup 10 seconds; leave room to
          // construct and start the process tap after the owner settles.
          timeout: .seconds(8))
      }
      let selectedDescription = "\(selected.name) (pid \(selected.pid))"
      let lifecycle = CaptureLifecycle()
      if arguments.checkOnly {
        let tap = try startProcessTap(selected, lifecycle: lifecycle)
        defer { tap.stop() }
        try await Task.sleep(for: .milliseconds(250))
        fputs(
          "facetime-audio-capture: ready; tapped audio owner(s): \(selectedDescription)\n",
          stderr)
        return
      }
      var currentProcess = selected
      let ownerRef = CaptureCarrierOwner(
        discoverCurrent: {
          try discoverActiveOwner(requestedNames: requestedNames, requireCompleteSnapshot: true)
        },
        startCapture: { try startProcessTap($0, lifecycle: lifecycle) },
        settleCarrier: settleCapturedCarrier)
      defer { ownerRef.stopCaptures() }
      // The first PCM write can fail as soon as capture starts. Register its
      // settlement handler before creating any tap.
      lifecycle.parentLoss.setHandler {
        while !ownerRef.shutdownStep() {
          _ = lifecycle.fail(CaptureCarrierOwnerError.terminationUnconfirmed)
          usleep(250_000)
        }
      }
      try ownerRef.capture(currentProcess)
      // The OpenClaw host owns playback via SoX. A second engine can rebind
      // OpenClaw-Feed and tear down the carrier.
      startReadingParentCommands(
        markCloseSafe: { lifecycle.parentLoss.markCloseSafe() },
        unexpectedEOF: { lifecycle.parentLoss.handleUnexpectedParentEOF() })
      do {
        while true {
          do {
            try await waitForOpenClawRoutes(
              currentProcess,
              requestedNames: requestedNames,
              phase: .initialReadiness)
            _ = ownerRef.finishHandoff(currentProcess)
            break
          } catch CaptureError.audioOwnerChanged {
            currentProcess = try await waitForActiveOwner(
              requestedNames: requestedNames,
              processNames: arguments.processNames,
              timeout: carrierHandoffGracePeriod)
            try ownerRef.capture(currentProcess)
          }
        }
        fputs(
          "facetime-audio-capture: verified OpenClaw-Mic input route\n",
          stderr)
        fputs(
          "facetime-audio-capture: tapping \(currentProcess.name) (pid \(currentProcess.pid)) as 24 kHz mono PCM16\n",
          stderr)
      } catch {
        if lifecycle.fail(error) {
          fputs("facetime-audio-capture: fatal-safety-retained: \(error.localizedDescription)\n", stderr)
        }
      }
      try await waitForTerminationSignal(
        lifecycle,
        process: currentProcess,
        requestedNames: requestedNames,
        ownerRef: ownerRef)
    } catch {
      fputs("facetime-audio-capture: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }
}
