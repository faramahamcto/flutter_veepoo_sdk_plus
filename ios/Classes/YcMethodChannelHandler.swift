import CoreBluetooth
import Flutter
import YCProductSDK

/// YC log: unified log always. Debug builds also print to stdout (flutter run shows it) and append to
/// Documents/yc_debug.log (kept under ~1 MB), readable with
/// `xcrun devicectl device copy from --domain-type appDataContainer --source Documents/yc_debug.log`.
func ycLog(_ message: @autoclosure () -> String) {
  let text = message()
  NSLog("[YC] %@", text)
  #if DEBUG
  print("[YC] \(text)")
  YcLogFile.append(text)
  #endif
}

private enum YcLogFile {
  private static let queue = DispatchQueue(label: "flutter_veepoo_sdk.yc.log")
  private static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
    .appendingPathComponent("yc_debug.log")

  static func append(_ text: String) {
    guard let url = url else { return }
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
    queue.async {
      if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
        try? FileManager.default.removeItem(at: url)
      }
      guard let data = line.data(using: .utf8) else { return }
      if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
      } else {
        try? data.write(to: url)
      }
    }
  }
}

/// Yucheng (YC) backend for the same Dart API, selected with `setBrand(yc)`
/// (Android: `yc/YcMethodChannelHandler.kt`).
///
/// Results and events use the exact map shapes of the Veepoo handler, so the Dart models don't change.
/// Methods neither this class nor [YcHealth] handle answer `UNSUPPORTED_BRAND`.
///
/// The YC iOS SDK (`YCProduct`) connects to a scanned `CBPeripheral`, not to a MAC, and reports
/// connection changes through `YCProduct.deviceStateNotification`.
final class YcMethodChannelHandler {
  // Veepoo's connection codes (DeviceConnectionState.fromCode), as Android's YC handler sends them.
  private static let vpConnected = 2
  private static let vpDisconnected = 0
  private static let scanRoundSeconds = 3.0
  private static let scanRounds = 4 // ~12 s, Android scans 10 s
  private static let connectTimeout = 30.0 // may include a scan for the watch first

  private let events: [String: EventStream]
  private lazy var health = YcHealth(events: events)
  private var started = false

  /// Every YC watch seen so far, by upper-cased MAC (the SDK connects to the peripheral object).
  private var peripherals: [String: CBPeripheral] = [:]
  /// The current scan's results as sent to Dart, in discovery order.
  private var discovered: [(String, [String: Any])] = []
  private var scanGeneration = 0
  private var pendingConnect: (address: String, reply: Reply)?
  private var lastAddress: String?

  init(events: [String: EventStream]) {
    self.events = events
  }

  /// Creates the YC SDK once. Touching `YCProduct.shared` creates its CBCentralManager, so this only
  /// runs after Dart selected the YC brand.
  func start() {
    guard !started else { return }
    started = true
    NotificationCenter.default.addObserver(
      forName: YCProduct.deviceStateNotification, object: nil, queue: .main
    ) { [weak self] in self?.stateChanged($0) }
    health.start() // observes live data before the SDK exists, in case it reconnects by itself
    YCProduct.setLogLevel(.off, saveLevel: .off)
    _ = YCProduct.shared
  }

  // MARK: Connection state

  static var peripheral: CBPeripheral? { YCProduct.shared.currentPeripheral }

  static var isConnected: Bool { peripheral?.state == .connected }

  /// MAC of the connected watch (upper case, like Android's getBindDeviceMac), or nil.
  static var connectedAddress: String? {
    guard isConnected, let peripheral = peripheral else { return nil }
    return mac(of: peripheral)
  }

  /// The watch MAC: from the SDK when it parsed one out of the advertisement, otherwise the one
  /// learned on an earlier connection. A watch the SDK knows from a previous session (or one still
  /// attached to iOS) comes back from a scan with an empty `macAddress` and RSSI 0.
  static func mac(of peripheral: CBPeripheral) -> String? {
    let mac = peripheral.macAddress.uppercased()
    if !mac.isEmpty {
      YcMacStorage.save(mac: mac, for: peripheral.identifier)
      return mac
    }
    return YcMacStorage.mac(for: peripheral.identifier)
  }

  /// YC watches advertise as "<model> <last 4 hex digits of the MAC>" (e.g. "E810 C57B").
  private static func nameMatches(_ peripheral: CBPeripheral, address: String) -> Bool {
    let suffix = address.replacingOccurrences(of: ":", with: "").suffix(4)
    guard suffix.count == 4, let name = peripheral.name?.uppercased() else { return false }
    return name.hasSuffix(" " + suffix)
  }

  /// Asks the connected watch for its MAC when the SDK has none, so later scans can map it.
  private func learnMac(_ peripheral: CBPeripheral) {
    guard Self.mac(of: peripheral) == nil else { return }
    YCProduct.queryDeviceMacAddress(peripheral) { state, response in
      ycLog("queryDeviceMacAddress state=\(state.rawValue) mac=\(Self.describe(response))")
      if state == .succeed, let mac = response as? String, !mac.isEmpty {
        YcMacStorage.save(mac: mac.uppercased(), for: peripheral.identifier)
      }
    }
  }

  private static func describe(_ value: Any?) -> String { value.map { "\($0)" } ?? "-" }

  private func stateChanged(_ notification: Notification) {
    let info = notification.userInfo ?? [:]
    let raw = info[YCProduct.connecteStateKey]
    guard let state = (raw as? YCProductState) ?? (raw as? Int).flatMap(YCProductState.init(rawValue:)) else { return }
    let device = info[YCProduct.connectDeviceKey] as? CBPeripheral
    let address = device.flatMap { Self.mac(of: $0) }
    ycLog("connection state=\(state.rawValue) device=\(device?.name ?? "-") mac=\(address ?? "-")")

    switch state {
    case .connected:
      if let address = address { lastAddress = address }
      if let device = device {
        // Remember which peripheral the requested MAC is, so later scans can find it.
        if address == nil, let pending = pendingConnect { YcMacStorage.save(mac: pending.address, for: device.identifier) }
        learnMac(device)
      }
      emitConnection(connected: true)
      health.connectionChanged(connected: true)
      if let pending = pendingConnect, address == nil || pending.address == address {
        pendingConnect = nil
        pending.reply(nil)
      }
    case .disconnected, .connectedFailed, .unavailable, .poweredOff:
      emitConnection(connected: false)
      health.connectionChanged(connected: false)
      if let pending = pendingConnect, state != .disconnected {
        pendingConnect = nil
        pending.reply.error("CONNECT_FAILED", "YC connection failed (state=\(state.rawValue))")
      }
    default: break
    }
  }

  private func emitConnection(connected: Bool) {
    events["connection"]?.send(payload([
      "state": connected ? Self.vpConnected : Self.vpDisconnected,
      "address": pendingConnect?.address ?? lastAddress ?? Self.connectedAddress,
      "timestamp": nowMillis,
    ]))
  }

  // MARK: Method dispatch

  func handle(_ call: FlutterMethodCall, _ reply: Reply) {
    start()
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "scanDevices": scan(reply)
    case "stopScanDevices": stopScan(); reply(nil)
    case "connectDevice":
      guard let address = args["address"] as? String else {
        return reply.error("INVALID_ARGUMENT", "MAC address is required")
      }
      connect(address: address.uppercased(), reply)
    case "disconnectDevice": disconnect(reply)
    // YC has no password bind step: a ready connection is the bound state.
    case "bindDevice":
      if Self.isConnected { reply("CHECK_AND_TIME_SUCCESS") } else { reply.error("NOT_CONNECTED", "Device is not connected") }
    case "getCurrentStatus": reply(Self.isConnected ? Self.vpConnected : Self.vpDisconnected)
    case "getCurrentDeviceAddress", "getAddress": reply(Self.connectedAddress)
    case "isDeviceConnected":
      let address = (args["address"] as? String)?.uppercased()
      reply(Self.isConnected && (address == nil || address == Self.connectedAddress))
    case "isDeviceBinded": reply(Self.isConnected)
    case "readBattery": readBattery(reply)
    case "getDeviceInfo": deviceInfo(reply)
    default:
      if !health.handle(call, reply) {
        reply.error("UNSUPPORTED_BRAND", "\(call.method) is not supported for the YC brand yet")
      }
    }
  }

  // MARK: Scan

  private func scan(_ reply: Reply) {
    discovered.removeAll()
    startScan()
    reply(nil)
  }

  /// `scanningDevice` answers once, after `delayTime`, with every device it saw; a few short rounds
  /// give Dart a growing list like Android's incremental scan results.
  private func startScan() {
    scanGeneration += 1
    scanRound(generation: scanGeneration, remaining: Self.scanRounds)
  }

  private func scanRound(generation: Int, remaining: Int) {
    var answered = false
    YCProduct.scanningDevice(delayTime: Self.scanRoundSeconds) { [weak self] devices, error in
      onMain {
        guard let self = self, generation == self.scanGeneration else { return }
        ycLog("scan round: \(devices.count) device(s) error=\(error?.localizedDescription ?? "-")")
        devices.forEach {
          ycLog("  seen name=\($0.name ?? "-") mac=\($0.macAddress) state=\($0.state.rawValue) rssi=\($0.rssiValue)")
          self.found($0)
        }
        guard !answered else { return }
        answered = true
        // The completion often comes back at once with the SDK's cached list, so pace the rounds.
        guard remaining > 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scanRoundSeconds) {
          guard generation == self.scanGeneration else { return }
          self.scanRound(generation: generation, remaining: remaining - 1)
        }
      }
    }
  }

  private func stopScan() {
    scanGeneration += 1
    YCProduct.stopSearchDevice()
  }

  private func found(_ peripheral: CBPeripheral) {
    var resolved = Self.mac(of: peripheral)
    if resolved == nil, let pending = pendingConnect, Self.nameMatches(peripheral, address: pending.address) {
      ycLog("no MAC for \(peripheral.name ?? "-"); matched pending \(pending.address) by name")
      YcMacStorage.save(mac: pending.address, for: peripheral.identifier)
      resolved = pending.address
    }
    guard let address = resolved else { return }
    peripherals[address] = peripheral

    if let pending = pendingConnect, pending.address == address {
      stopScan()
      ycLog("found \(address) for pending connect (state=\(peripheral.state.rawValue))")
      if peripheral.state == .connected {
        // The SDK's own reconnect got there first: that is the connection we were asked for.
        pendingConnect = nil
        lastAddress = address
        emitConnection(connected: true)
        health.connectionChanged(connected: true)
        return pending.reply(nil)
      }
      YCProduct.connectDevice(peripheral) { state, error in
        ycLog("connectDevice completion state=\(state.rawValue) error=\(error?.localizedDescription ?? "-")")
      }
      return
    }

    let entry: [String: Any] = ["name": peripheral.name ?? "", "address": address, "rssi": peripheral.rssiValue]
    if let index = discovered.firstIndex(where: { $0.0 == address }) {
      discovered[index].1 = entry
    } else {
      discovered.append((address, entry))
    }
    events["scan"]?.send(discovered.map { $0.1 })
  }

  // MARK: Connect / disconnect

  private func connect(address: String, _ reply: Reply) {
    if Self.connectedAddress == address {
      lastAddress = address
      return reply(nil)
    }
    stopScan()
    pendingConnect?.reply.error("CONNECT_CANCELLED", "Superseded by a new connect")
    pendingConnect = (address, reply)
    lastAddress = address
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
      guard let self = self, let pending = self.pendingConnect, pending.reply === reply else { return }
      self.pendingConnect = nil
      self.stopScan()
      if let peripheral = self.peripherals[address], peripheral.state != .disconnected {
        YCProduct.disconnectDevice(peripheral) { _, _ in }
      }
      reply.error("CONNECT_FAILED", "YC connection timed out")
    }

    if let peripheral = peripherals[address] {
      YCProduct.connectDevice(peripheral) { state, error in
        ycLog("connectDevice completion state=\(state.rawValue) error=\(error?.localizedDescription ?? "-")")
      }
    } else {
      // Not seen this session (auto-connect on launch): scan until that MAC shows up.
      ycLog("connect \(address): not scanned yet, scanning for it")
      scanGeneration += 1
      scanRound(generation: scanGeneration, remaining: Int(Self.connectTimeout / Self.scanRoundSeconds))
    }
  }

  private func disconnect(_ reply: Reply) {
    stopScan()
    if let pending = pendingConnect {
      pendingConnect = nil
      pending.reply.error("CONNECT_CANCELLED", "Disconnected")
    }
    guard let peripheral = Self.peripheral else { return reply(nil) }
    YCProduct.disconnectDevice(peripheral) { state, _ in
      ycLog("disconnectDevice state=\(state.rawValue)")
      reply(nil)
    }
    reply.timeout(after: 5, code: "DISCONNECT_FAILED", "YC disconnect did not answer")
  }

  // MARK: Battery / device info

  /// YC reports battery and firmware version in one basic-info query.
  private func basicInfo(_ completion: @escaping (YCDeviceBasicInfo?) -> Void) {
    guard Self.isConnected else { return completion(nil) }
    var done = false
    let finish: (YCDeviceBasicInfo?) -> Void = { info in
      onMain {
        guard !done else { return }
        done = true
        completion(info)
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { finish(nil) }
    YCProduct.queryDeviceBasicInfo { state, response in
      finish(state == .succeed ? response as? YCDeviceBasicInfo : nil)
    }
  }

  private func readBattery(_ reply: Reply) {
    basicInfo { info in
      guard let info = info else { return reply.error("BATTERY_ERROR", "Failed to read battery") }
      let value = Int(info.batteryPower)
      reply(payload([
        "level": nil, "percent": value, "powerModel": nil, "state": Int(info.batterystatus.rawValue),
        "bat": value, "isLow": value <= 15, "isPercent": true,
      ]))
    }
  }

  private func deviceInfo(_ reply: Reply) {
    basicInfo { info in
      let version = info?.mcuFirmware.version
      reply(payload([
        "modelName": Self.peripheral?.name ?? "Unknown",
        "hardwareVersion": "Unknown",
        "softwareVersion": (version?.isEmpty == false ? version : nil) ?? "Unknown",
        "macAddress": Self.connectedAddress ?? "Unknown",
        "manufacturer": "Yucheng",
      ]))
    }
  }
}

/// iOS peripheral identifier -> watch MAC, learned on each connection (the YC SDK often returns
/// known watches without a MAC).
enum YcMacStorage {
  private static let key = "flutter_veepoo_sdk.yc.peripheralMacs"

  static func mac(for identifier: UUID) -> String? {
    (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[identifier.uuidString]
  }

  static func save(mac: String, for identifier: UUID) {
    var map = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
    guard map[identifier.uuidString] != mac else { return }
    map[identifier.uuidString] = mac
    UserDefaults.standard.set(map, forKey: key)
  }
}
