import CoreBluetooth
import Flutter
import YCProductSDK

/// Health features of the YC backend (Android: `yc/YcHealth.kt`): live measurements, history
/// (steps / sleep / origin data), ECG, auto-measure and profile. Everything is converted to the
/// exact map shapes the Veepoo handler sends, so the Dart models stay untouched.
///
/// The YC iOS SDK pushes live values through `YCProduct.receivedRealTimeNotification` and
/// measurement results through `YCProduct.deviceControlNotification`.
final class YcHealth {
  // Measurement types, equal to YCAppControlMeasureHealthDataType raw values (and Android's T_*).
  private static let tHeart = 0
  private static let tBloodPressure = 1
  private static let tSpo2 = 2
  private static let tTemperature = 4
  private static let tGlucose = 5

  private static let historyTimeout = 15.0
  private static let cacheSeconds = 20.0
  private static let liveTimeout = 40.0
  /// A measurement the watch accepted but never reported back on.
  private static let resultTimeout = 90.0
  private static let ecgNoSignal = 20.0
  private static let freshReading = 90 * 60.0

  private let events: [String: EventStream]
  private var started = false

  // Latest live readings, used to build the final "complete" event when the watch says it is done.
  private var lastHeart = 0
  private var lastSys = 0
  private var lastDia = 0
  private var lastSpo2 = 0
  private var lastTemp: Double?
  private var lastGlucose: Double?
  private var activeType: Int?
  /// Real-time upload used as fallback when the watch rejects an on-demand measurement.
  private var realMode: YCRealTimeDataType?
  private var validReadings = 0
  private var liveGeneration = 0

  private var ecgActive = false
  private var ecgHeart = 0
  private var ecgSamples = 0
  private var ecgStartedAt = Date()
  private var lastEcgChunk: [Int]?

  private var liveSteps: (steps: Int, meters: Int, kcal: Int)?
  private var profileHeightCm = 0
  private var profileWeightKg = 0
  private var bloodPollGeneration = 0 // bumping it cancels a running blood-component poll
  /// Monitors the watch can switch: type -> (on, interval minutes). In-memory: YC has no read-back call.
  private static let autoTypes = [0, 5, 4]
  private var auto: [Int: (on: Bool, interval: Int)] = [0: (false, 10), 5: (false, 10), 4: (false, 10)]

  init(events: [String: EventStream]) {
    self.events = events
  }

  func start() {
    guard !started else { return }
    started = true
    let center = NotificationCenter.default
    center.addObserver(forName: YCProduct.receivedRealTimeNotification, object: nil, queue: .main) { [weak self] in
      self?.realTime($0)
    }
    center.addObserver(forName: YCProduct.deviceControlNotification, object: nil, queue: .main) { [weak self] in
      self?.deviceControl($0)
    }
  }

  /// Called by the handler on every connection change.
  func connectionChanged(connected: Bool) {
    if connected {
      // Live step counter for the step stream and today's totals (Android receives it unasked).
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.enableStepUpload() }
    } else {
      liveSteps = nil
      cachedRecords = nil
      realMode = nil
      ecgActive = false
      if let type = activeType {
        activeType = nil
        emitState(type, measuring: false, complete: false, failed: true)
      }
    }
  }

  /// Returns false when the method is not a health method (the caller answers UNSUPPORTED_BRAND).
  func handle(_ call: FlutterMethodCall, _ reply: Reply) -> Bool {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "startDetectHeart": startMeasure(Self.tHeart, reply)
    case "stopDetectHeart": stopMeasure(Self.tHeart, reply)
    case "startDetectBloodPressure": startMeasure(Self.tBloodPressure, reply)
    case "stopDetectBloodPressure": stopMeasure(Self.tBloodPressure, reply)
    case "startDetectSpoh": startMeasure(Self.tSpo2, reply)
    case "stopDetectSpoh": stopMeasure(Self.tSpo2, reply)
    case "startDetectTemperature": startMeasure(Self.tTemperature, reply)
    case "stopDetectTemperature": stopMeasure(Self.tTemperature, reply)
    case "startDetectBloodGlucose": startMeasure(Self.tGlucose, reply)
    case "stopDetectBloodGlucose": stopMeasure(Self.tGlucose, reply)
    case "startDetectECG", "startDetectEcg": startEcg(reply)
    case "stopDetectECG", "stopDetectEcg": stopEcg(reply)
    case "settingHeartWarning":
      let high = args["high"] as? Int ?? 150, low = args["low"] as? Int ?? 50, open = args["open"] as? Bool ?? true
      ack(reply, "HEART_WARNING_FAILED") {
        YCProduct.setDeviceHeartRateAlarm(isEnable: open, maxHeartRate: Self.byte(high), minHeartRate: Self.byte(low), completion: $0)
      }
    case "setUserProfile": setUserProfile(args, reply)
    case "enableAllAutoMeasurements": enableAllAutoMeasurements(reply)
    case "ycProbe": probe(reply)
    case "readHeartWarning": reply(nil) // Veepoo only logs the value
    case "startDetectBloodComponent": startBloodComponent(reply)
    case "stopDetectBloodComponent": bloodPollGeneration += 1; reply(nil)
    case "startDetectBodyComponent": startBodyComponent(reply)
    case "stopDetectBodyComponent": reply(nil)
    case "readBodyComponentId": reply([Int]()) // YC keeps no body-scan records
    case "readBodyComponentData": reply([[String: Any]]())
    case "startMiniCheckup":
      emit("miniCheckup", ["type": "error", "errorCode": "FUNCTION_NOT_SUPPORT", "timestamp": nowMillis])
      reply(nil)
    case "stopMiniCheckup":
      emit("miniCheckup", ["type": "stopped", "timestamp": nowMillis])
      reply(nil)
    case "readHRVData": readHrv(days: args["days"] as? Int ?? 7, startDay: args["startDay"] as? Int ?? 0, reply)
    case "readAutoMeasureSettings": reply(autoList())
    case "setAutoMeasureSetting": setAutoMeasure(args, reply)
    case "readStepDataForDate":
      let ms = (args["timestamp"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 * 1000
      let from = Self.calendar.startOfDay(for: Date(timeIntervalSince1970: ms / 1000))
      readStepData(from: from, to: from.addingTimeInterval(86_400), reply)
    case "readStepData": readStepData(from: Self.dayStart(0), to: nil, reply)
    case "readSleepData": readSleep(reply)
    case "readOriginData3Days": readOrigin(days: [0, 1, 2], single: false, reply)
    case "readOriginDataForDay": readOrigin(days: [args["day"] as? Int ?? 0], single: true, reply)
    default: return false
    }
    return true
  }

  // MARK: Helpers

  private func emit(_ name: String, _ data: [String: Any?]) {
    events[name]?.send(payload(data))
  }

  /// Runs a YC write command: `nil` on success, otherwise an error with [code].
  private func ack(_ reply: Reply, _ code: String, _ command: (@escaping (YCProductState, Any?) -> Void) -> Void) {
    command { state, _ in
      if state == .succeed { reply(nil) } else { reply.error(code, "YC command failed (state=\(state.rawValue))") }
    }
    reply.timeout(after: 8, code: code, "YC command did not answer")
  }

  private static func byte(_ value: Int) -> UInt8 { UInt8(max(0, min(255, value))) }

  /// UInt8 / Int / NSNumber payloads of the SDK as Int.
  private static func anyInt(_ value: Any?) -> Int? {
    switch value {
    case let v as UInt8: return Int(v)
    case let v as Int: return v
    case let v as NSNumber: return v.intValue
    default: return nil
    }
  }

  private static func describe(_ value: Any?) -> String {
    guard let value = value else { return "-" }
    if let object = value as? NSObject, object.responds(to: NSSelectorFromString("toString")),
       let text = object.value(forKey: "toString") as? String {
      return text.replacingOccurrences(of: "\n", with: " ")
    }
    return "\(value)"
  }

  static let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian) // the phone may use the Persian calendar
    calendar.timeZone = .current
    return calendar
  }()

  private static func formatter(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = format
    return formatter
  }

  private static let dateFormatter = formatter("yyyy-MM-dd")
  private static let timeFormatter = formatter("HH:mm")
  private static let dateTimeFormatter = formatter("yyyy-MM-dd HH:mm:ss")

  static func dayStart(_ offset: Int) -> Date {
    let today = calendar.startOfDay(for: Date())
    return calendar.date(byAdding: .day, value: -offset, to: today) ?? today
  }

  /// History timestamps. Accepts unix milliseconds, unix seconds, and the 2000-based epoch some
  /// firmwares use (same tolerance as Android's toMillis).
  static func date(_ value: Int) -> Date {
    if value >= 100_000_000_000 { return Date(timeIntervalSince1970: Double(value) / 1000) }
    if value >= 1_000_000_000 { return Date(timeIntervalSince1970: Double(value)) }
    return Date(timeIntervalSince1970: Double(value) + 946_684_800)
  }

  private static func millis(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

  // MARK: Live measurements

  private static func realMode(for type: Int) -> YCRealTimeDataType? {
    switch type {
    case tHeart: return .heartRate
    case tSpo2: return .bloodOxygen
    case tBloodPressure: return .bloodPressure
    case tTemperature: return .combinedData
    default: return nil
    }
  }

  private func startMeasure(_ type: Int, _ reply: Reply) {
    guard YcMethodChannelHandler.isConnected else { return reply.error("NOT_CONNECTED", "Device is not connected") }
    guard let dataType = YCAppControlMeasureHealthDataType(rawValue: UInt8(type)) else {
      return reply.error("INVALID_ARGUMENT", "Unknown measurement type \(type)")
    }
    stopRealMode()
    activeType = type
    validReadings = 0
    liveGeneration += 1
    let generation = liveGeneration
    lastHeart = 0; lastSys = 0; lastDia = 0; lastSpo2 = 0; lastTemp = nil; lastGlucose = nil
    emitState(type, measuring: true, complete: false, failed: false)

    YCProduct.controlMeasureHealthData(measureType: .single, dataType: dataType) { [weak self] state, response in
      onMain {
        guard let self = self, generation == self.liveGeneration else { return }
        ycLog("start measurement type=\(type) state=\(state.rawValue) response=\(Self.describe(response))")
        if state == .succeed {
          // Values arrive as real-time data; the result comes through deviceControlNotification.
          self.failIfStuck(type, generation: generation, after: Self.resultTimeout)
          return reply(nil)
        }
        // Some firmwares reject on-demand measurements but still stream values in real-time mode
        // (Android: appRealDataFromDevice fallback); finish after a few valid readings.
        guard let mode = Self.realMode(for: type) else {
          if type == Self.tGlucose { return self.glucoseFromHistory(reply) }
          self.activeType = nil
          self.emitState(type, measuring: false, complete: false, failed: true)
          return reply.error("MEASURE_FAILED", "This watch does not support measurement type \(type) (state=\(state.rawValue))")
        }
        self.realMode = mode
        YCProduct.realTimeDataUplod(isEnable: true, dataType: mode) { state, _ in
          ycLog("real-time upload \(mode.rawValue) on: state=\(state.rawValue)")
        }
        if type == Self.tTemperature { self.pollTemperature(generation: generation) }
        self.failIfStuck(type, generation: generation, after: Self.liveTimeout)
        reply(nil)
      }
    }
  }

  /// No valid value in time (not worn, or no such sensor): report failure instead of hanging.
  private func failIfStuck(_ type: Int, generation: Int, after seconds: Double) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
      guard let self = self, generation == self.liveGeneration, self.activeType == type else { return }
      ycLog("measurement type=\(type): no result in \(Int(seconds)) s")
      self.emitState(type, measuring: false, complete: false, failed: true)
      self.activeType = nil
      self.stopRealMode()
    }
  }

  /// Watches that reject an on-demand glucose measurement still measure by themselves and store the
  /// value in the combined history: report the latest stored value if fresh, otherwise failure.
  private func glucoseFromHistory(_ reply: Reply) {
    reply(nil)
    history(.combinedData) { [weak self] rows in
      guard let self = self else { return }
      let latest = rows.compactMap { $0 as? YCHealthDataCombinedData }
        .filter { $0.bloodGlucose > 0 }
        .max { $0.startTimeStamp < $1.startTimeStamp }
      let fresh = latest.map { Date().timeIntervalSince(Self.date($0.startTimeStamp)) <= Self.freshReading } ?? false
      self.lastGlucose = fresh ? latest.map { Self.glucoseMmol($0.bloodGlucose) } : nil
      self.activeType = nil
      self.emitState(Self.tGlucose, measuring: false, complete: fresh, failed: !fresh)
    }
  }

  private func stopMeasure(_ type: Int, _ reply: Reply) {
    if activeType == type { activeType = nil }
    liveGeneration += 1
    stopRealMode()
    // Stopping is best-effort: an unsupported command must not surface as an error.
    guard YcMethodChannelHandler.isConnected,
          let dataType = YCAppControlMeasureHealthDataType(rawValue: UInt8(type)) else { return reply(nil) }
    YCProduct.controlMeasureHealthData(measureType: .off, dataType: dataType) { _, _ in reply(nil) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { reply(nil) }
  }

  private func stopRealMode() {
    guard let mode = realMode else { return }
    realMode = nil
    YCProduct.realTimeDataUplod(isEnable: false, dataType: mode) { [weak self] _, _ in
      onMain { self?.enableStepUpload() }
    }
  }

  private func enableStepUpload() {
    guard YcMethodChannelHandler.isConnected, realMode == nil else { return }
    YCProduct.realTimeDataUplod(isEnable: true, dataType: .step) { state, _ in
      ycLog("real-time step upload on: state=\(state.rawValue)")
    }
  }

  /// Some watches report body temperature only when asked while a measurement is open.
  private func pollTemperature(generation: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self = self, generation == self.liveGeneration, self.activeType == Self.tTemperature else { return }
      YCProduct.queryDeviceRealTimeTemperature { state, response in
        onMain {
          ycLog("real-time temperature state=\(state.rawValue) value=\(Self.describe(response))")
          if state == .succeed, let t = response as? Double, t > 0, self.activeType == Self.tTemperature {
            self.lastTemp = t
            self.liveTick(Self.tTemperature)
          }
          self.pollTemperature(generation: generation)
        }
      }
    }
  }

  /// One more valid live reading: keep "measuring", or finish after three in real-time mode.
  private func liveTick(_ type: Int) {
    if realMode != nil {
      validReadings += 1
      if validReadings >= 3 {
        emitState(type, measuring: false, complete: true, failed: false)
        activeType = nil
        stopRealMode()
        return
      }
    }
    emitState(type, measuring: true, complete: false, failed: false)
  }

  /// Emits the current state of measurement [type] on its event channel, in the Veepoo shape.
  private func emitState(_ type: Int, measuring: Bool, complete: Bool, failed: Bool) {
    let state = failed ? "failed" : complete ? "complete" : measuring ? "measuring" : "idle"
    let progress = complete ? 100 : 0
    switch type {
    case Self.tHeart:
      emit("heart", [
        "data": lastHeart,
        // STATE_HEART_NORMAL is what the Veepoo SDK reports for a valid reading.
        "state": complete ? "STATE_HEART_NORMAL" : failed ? "STATE_HEART_WEAR_ERROR" : "STATE_HEART_DETECT",
      ])
    case Self.tBloodPressure:
      emit("bloodPressure", [
        "systolic": lastSys, "diastolic": lastDia, "progress": progress,
        "state": state, "isMeasuring": measuring, "timestamp": nowMillis,
      ])
    case Self.tSpo2:
      emit("spoh", [
        "spohStatus": "OPEN", "deviceStatus": measuring ? "DETECT_OXYGEN" : "FREE",
        "value": lastSpo2, "checking": measuring, "checkingProgress": progress, "rate": lastHeart,
      ])
    case Self.tTemperature:
      emit("temperature", [
        "temperatureCelsius": lastTemp, "temperatureFahrenheit": lastTemp.map { $0 * 9 / 5 + 32 },
        "state": state, "isMeasuring": measuring, "progress": progress, "timestamp": nowMillis,
      ])
    case Self.tGlucose:
      emit("bloodGlucose", [
        "glucoseMmolL": lastGlucose, "glucoseMgdL": lastGlucose.map { $0 * 18 },
        "state": state, "isMeasuring": measuring, "progress": progress,
        "calibrationMode": false, "timestamp": nowMillis,
      ])
    default: break
    }
  }

  /// Notification userInfo keys are the type's raw value as a string ("0" = step on an E810), not
  /// the `toString` text; accept both, and a number.
  private static func keyMatches(_ key: AnyHashable, raw: Int, name: String) -> Bool {
    if let number = key.base as? NSNumber { return number.intValue == raw }
    let text = "\(key.base)"
    return text == "\(raw)" || text == name
  }

  private static let realTimeTypes: [YCReceivedRealTimeDataType] = [.step, .heartRate, .bloodOxygen, .bloodPressure, .comprehensiveData, .ecg]

  private static func realTimeType(_ key: AnyHashable) -> YCReceivedRealTimeDataType? {
    realTimeTypes.first { keyMatches(key, raw: Int($0.rawValue), name: $0.toString) }
  }

  private func realTime(_ notification: Notification) {
    guard let info = notification.userInfo else { return }
    for (key, value) in info {
      guard let report = value as? YCReceivedDeviceReportInfo else { continue }
      let data = report.data
      switch Self.realTimeType(key) {
      case .step?:
        guard let step = data as? YCReceivedRealTimeStepInfo else { continue }
        liveSteps = (Int(step.step), Int(step.distance), Int(step.calories))
        emit("stepData", [
          // distanceMeters carries km (Veepoo's unit, shown as km by the app)
          "steps": Int(step.step), "distanceMeters": Double(step.distance) / 1000,
          "calories": Double(step.calories), "activeMinutes": nil, "timestamp": nowMillis,
        ])
      case .heartRate?:
        lastHeart = Self.anyInt(data) ?? 0
        ycLog("real heart=\(lastHeart)")
        if activeType == Self.tHeart && lastHeart > 0 { liveTick(Self.tHeart) }
      case .bloodOxygen?:
        lastSpo2 = Self.anyInt(data) ?? 0
        ycLog("real spo2=\(lastSpo2)")
        if activeType == Self.tSpo2 && lastSpo2 > 0 { liveTick(Self.tSpo2) }
      case .bloodPressure?:
        guard let bp = data as? YCReceivedRealTimeBloodPressureInfo else { continue }
        ycLog("real bp=\(Self.describe(bp))")
        lastSys = bp.systolicBloodPressure
        lastDia = bp.diastolicBloodPressure
        if ecgActive { ecgHeart = bp.heartRate }
        if bp.heartRate > 0 { lastHeart = bp.heartRate }
        if activeType == Self.tBloodPressure && lastSys > 0 && lastDia > 0 { liveTick(Self.tBloodPressure) }
      case .comprehensiveData?:
        guard let all = data as? YCReceivedComprehensiveDataModeInfo else { continue }
        ycLog("real comprehensive=\(Self.describe(all))")
        if all.temperature > 0 { lastTemp = all.temperature }
        if activeType == Self.tTemperature && lastTemp != nil { liveTick(Self.tTemperature) }
        if all.bloodGlucose > 0 {
          lastGlucose = Self.glucoseMmol(all.bloodGlucose)
          if activeType == Self.tGlucose { emitState(Self.tGlucose, measuring: true, complete: false, failed: false) }
        }
      case .ecg?:
        guard ecgActive, let samples = data as? [Int32] else { continue }
        onEcgChunk(samples.map { Int($0) })
      default:
        if !(data is [Int32]) { ycLog("real \(key): \(Self.describe(data))") } // ppg etc. are noisy
      }
    }
  }

  /// The watch says a measurement ended (exit / success / fail).
  private func deviceControl(_ notification: Notification) {
    let resultType = YCDeviceControlType.healthDataMeasurementResult
    let entry = notification.userInfo?.first { Self.keyMatches($0.key, raw: Int(resultType.rawValue), name: resultType.toString) }
    if entry == nil { ycLog("device control: \(notification.userInfo?.map { "\($0.key)=\(Self.describe(($0.value as? YCReceivedDeviceReportInfo)?.data))" } ?? [])") }
    guard let report = entry?.value as? YCReceivedDeviceReportInfo,
          let result = report.data as? YCDeviceControlMeasureHealthDataResultInfo else { return }
    let type = Int(result.dataType.rawValue)
    ycLog("measurement result type=\(type) state=\(result.state.rawValue)")
    guard [Self.tHeart, Self.tBloodPressure, Self.tSpo2, Self.tTemperature, Self.tGlucose].contains(type) else { return }
    switch result.state {
    case .enter: return // the watch opened its measuring screen
    case .success:
      if type == Self.tGlucose && lastGlucose == nil { return glucoseFromHistory(Reply { _ in }) }
      emitState(type, measuring: false, complete: true, failed: false)
    case .fail: emitState(type, measuring: false, complete: false, failed: true)
    default: emitState(type, measuring: false, complete: false, failed: false)
    }
    if activeType == type {
      activeType = nil
      liveGeneration += 1
      stopRealMode()
    }
  }

  // MARK: ECG

  private func startEcg(_ reply: Reply) {
    guard YcMethodChannelHandler.isConnected else { return reply.error("NOT_CONNECTED", "Device is not connected") }
    ecgSamples = 0; ecgHeart = 0; ecgActive = true; ecgStartedAt = Date(); lastEcgChunk = nil
    emitEcg("measuring", [], measuring: true, progress: 0)
    YCProduct.startECGMeasurement { [weak self] state, _ in
      onMain {
        ycLog("ECG start state=\(state.rawValue)")
        if state == .succeed { return reply(nil) }
        self?.ecgActive = false
        reply.error("ECG_FAILED", "YC ECG start failed (state=\(state.rawValue))")
      }
    }
    let startedAt = ecgStartedAt
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.ecgNoSignal) { [weak self] in
      guard let self = self, self.ecgActive, self.ecgStartedAt == startedAt, self.ecgSamples == 0 else { return }
      self.emitEcg("poorSignal", [], measuring: true, progress: 0)
    }
  }

  private func onEcgChunk(_ chunk: [Int]) {
    if chunk == lastEcgChunk { return } // guard against a repeated delivery (seen on Android)
    lastEcgChunk = chunk
    ecgSamples += chunk.count
    // A reading takes ~30 s; report time-based progress, capped below 100 until stopped.
    let progress = min(99, max(0, Int(Date().timeIntervalSince(ecgStartedAt) * 1000 / 300)))
    emitEcg("measuring", chunk, measuring: true, progress: progress)
  }

  private func stopEcg(_ reply: Reply) {
    ecgActive = false
    guard YcMethodChannelHandler.isConnected else {
      emitEcg(ecgSamples == 0 ? "failed" : "complete", [], measuring: false, progress: 100)
      return reply(nil)
    }
    YCProduct.stopECGMeasurement { [weak self] state, _ in
      onMain {
        guard let self = self else { return }
        self.emitEcg(self.ecgSamples == 0 ? "failed" : "complete", [], measuring: false, progress: 100)
        if state == .succeed { reply(nil) } else { reply.error("ECG_FAILED", "YC ECG stop failed (state=\(state.rawValue))") }
      }
    }
  }

  private func emitEcg(_ state: String, _ waveform: [Int], measuring: Bool, progress: Int) {
    emit("ecg", [
      "waveformData": waveform, "heartRate": ecgHeart, "state": state,
      "isMeasuring": measuring, "progress": progress,
      "diagnosticResult": nil, "signalQuality": nil, "timestamp": nowMillis,
    ])
  }

  // MARK: Profile / auto measure

  private func setUserProfile(_ args: [String: Any], _ reply: Reply) {
    let height = args["heightCm"] as? Int ?? 170
    let weight = Int((args["weightKg"] as? NSNumber)?.doubleValue ?? 70)
    let age = args["age"] as? Int ?? 30
    profileHeightCm = height
    profileWeightKg = weight
    let gender: YCDeviceGender = (args["gender"] as? String)?.lowercased() == "female" ? .female : .male
    ack(reply, "SET_PROFILE_FAILED") {
      YCProduct.setDeviceUserInfo(height: Self.byte(height), weight: Self.byte(weight), gender: gender, age: Self.byte(age), completion: $0)
    }
  }

  private static func autoCommand(_ type: Int, enabled: Bool, interval: Int) -> ((@escaping (YCProductState, Any?) -> Void) -> Void)? {
    let minutes = byte(interval)
    switch type {
    case 0: return { YCProduct.setDeviceHealthMonitoringMode(isEnable: enabled, interval: minutes, completion: $0) }
    case 5: return { YCProduct.setDeviceTemperatureMonitoringMode(isEnable: enabled, interval: minutes, completion: $0) }
    case 4: return { YCProduct.setDeviceBloodOxygenMonitoringMode(isEnable: enabled, interval: minutes, completion: $0) }
    default: return nil
    }
  }

  private func autoMap(_ type: Int, on: Bool, interval: Int, success: Bool? = nil) -> [String: Any] {
    payload([
      "type": type, "isSwitchOpen": on, "stepUnit": 1, "isSlotModify": false,
      "isIntervalModify": true, "supportStartMinute": 0, "supportEndMinute": 1439,
      "measureInterval": interval, "currentStartMinute": 0, "currentEndMinute": 1439, "success": success,
    ])
  }

  private func autoList() -> [[String: Any]] {
    Self.autoTypes.map { type in
      let value = auto[type] ?? (false, 10)
      return autoMap(type, on: value.on, interval: value.interval)
    }
  }

  /// Turns on the monitors the app relies on, every 5 minutes; one AutoMeasureData map per monitor.
  private func enableAllAutoMeasurements(_ reply: Reply) {
    let interval = 5
    var out: [[String: Any]] = []
    func next(_ index: Int) {
      guard index < Self.autoTypes.count else { return reply(out) }
      let type = Self.autoTypes[index]
      var done = false
      let finish: (Bool) -> Void = { ok in
        onMain {
          guard !done else { return }
          done = true
          if ok { self.auto[type] = (true, interval) }
          out.append(self.autoMap(type, on: ok, interval: interval, success: ok))
          next(index + 1)
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(false) } // a monitor the watch lacks never answers
      Self.autoCommand(type, enabled: true, interval: interval)? { state, _ in finish(state == .succeed) }
    }
    next(0)
  }

  private func setAutoMeasure(_ args: [String: Any], _ reply: Reply) {
    guard let type = args["type"] as? Int, let enabled = args["enabled"] as? Bool else {
      return reply.error("INVALID_ARGUMENT", "type and enabled are required")
    }
    let interval = args["measureInterval"] as? Int ?? auto[type]?.interval ?? 5
    guard let command = Self.autoCommand(type, enabled: enabled, interval: interval) else {
      return reply.error("UNSUPPORTED_BRAND", "Auto measure type \(type) is not supported on YC")
    }
    command { [weak self] state, _ in
      onMain {
        guard let self = self else { return }
        let ok = state == .succeed
        if ok { self.auto[type] = (enabled, interval) }
        reply(self.autoMap(type, on: ok ? enabled : self.auto[type]?.on ?? false, interval: interval, success: ok))
      }
    }
    reply.timeout(after: 8, code: "AUTO_MEASURE_FAILED", "YC command did not answer")
  }

  // MARK: History

  private struct Record {
    let date: Date
    var heart: Int?, sys: Int?, dia: Int?, spo2: Int?
    var temp: Double?, resp: Int?, hrv: Int?, glucose: Int?
    var steps: Int?, distance: Double?, calories: Double?
    // Blood analysis, like Veepoo's blood component: uric acid μmol/L, lipids mmol/L.
    var uric: Double?, chol: Double?, tg: Double?, hdl: Double?, ldl: Double?
  }

  /// YC glucose as mmol/L. The iOS SDK already divides the raw value (mmol/L * 10, which Android's
  /// bloodSugarValue carries) by ten: an E810 combined record reads `bloodGlucose: 5.2`.
  static func glucoseMmol(_ value: Double) -> Double { value }

  /// One history table from the watch. The SDK runs one command at a time, so callers chain them.
  private func history(_ type: YCQueryHealthDataType, _ done: @escaping ([Any]) -> Void) {
    guard YcMethodChannelHandler.isConnected else { return done([]) }
    var finished = false
    let finish: ([Any]) -> Void = { rows in
      onMain {
        guard !finished else { return }
        finished = true
        done(rows)
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.historyTimeout) {
      if !finished { ycLog("history \(type.rawValue): no answer in \(Int(Self.historyTimeout)) s") }
      finish([])
    }
    YCProduct.queryHealthData(dataType: type) { state, response in
      let rows = state == .succeed ? (response as? [Any] ?? []) : []
      ycLog("history \(type.rawValue) state=\(state.rawValue) rows=\(rows.count) first=\(Self.describe(rows.first)) last=\(Self.describe(rows.last))")
      finish(rows)
    }
  }

  // The app reads day 2, 1, 0 in a row; one device read serves all three, so cache it briefly and
  // let concurrent callers share the read in flight.
  private var cachedRecords: [Record]?
  private var cachedAt = Date.distantPast
  private var waiting: [([Record]) -> Void]?

  /// Reads heart rate, blood pressure, sport, combined and comprehensive (blood analysis) history one
  /// after another and merges them per timestamp (Android: readRecords).
  private func readRecords(progress: @escaping (Double) -> Void = { _ in }, _ done: @escaping ([Record]) -> Void) {
    if let cached = cachedRecords, Date().timeIntervalSince(cachedAt) < Self.cacheSeconds { return done(cached) }
    if waiting != nil { waiting?.append(done); return }
    waiting = [done]

    var records: [Int: Record] = [:]
    func record(_ timestamp: Int, _ update: (inout Record) -> Void) {
      let date = Self.date(timestamp)
      let key = Self.millis(date)
      var value = records[key] ?? Record(date: date)
      update(&value)
      records[key] = value
    }

    history(.heartRate) { rows in
      rows.compactMap { $0 as? YCHealthDataHeartRate }.forEach { r in record(r.startTimeStamp) { $0.heart = r.heartRate } }
      progress(0.2)
      self.history(.bloodPressure) { rows in
        rows.compactMap { $0 as? YCHealthDataBloodPressure }.forEach { r in
          record(r.startTimeStamp) { $0.sys = r.systolicBloodPressure; $0.dia = r.diastolicBloodPressure }
        }
        progress(0.4)
        // Sport history comes in 30-minute blocks: steps, distance (m) and calories per block.
        self.history(.step) { rows in
          rows.compactMap { $0 as? YCHealthDataStep }.forEach { r in
            record(r.startTimeStamp) { $0.steps = r.step; $0.distance = Double(r.distance); $0.calories = Double(r.calories) }
          }
          progress(0.6)
          // "Combined" only for what the single tables lack. Its step value repeats the 30-minute
          // block's count on every row, so it is not additive and is ignored here.
          self.history(.combinedData) { rows in
            rows.compactMap { $0 as? YCHealthDataCombinedData }.forEach { r in
              record(r.startTimeStamp) { rec in
                if r.bloodOxygen > 0 { rec.spo2 = r.bloodOxygen }
                if r.respirationRate > 0 { rec.resp = r.respirationRate }
                if r.hrv > 0 { rec.hrv = r.hrv }
                if r.temperatureValid && r.temperature > 0 { rec.temp = r.temperature }
                // mmol/L like the Veepoo SDK (OriginData3.bloodGlucose); the app converts to mg/dL itself.
                if r.bloodGlucose > 0 { rec.glucose = Int(Self.glucoseMmol(r.bloodGlucose).rounded()) }
              }
            }
            progress(0.8)
            // Uric acid and blood lipids live only in the comprehensive measurement history.
            self.history(.invasiveComprehensiveData) { rows in
              func positive(_ v: Double) -> Double? { v > 0 ? v : nil }
              rows.compactMap { $0 as? YCHealthDataInvasiveComprehensiveData }.forEach { r in
                record(r.startTimeStamp) { rec in
                  if r.uricAcid > 0 { rec.uric = Double(r.uricAcid) }
                  if let v = positive(r.totalCholesterol) { rec.chol = v }
                  if let v = positive(r.triglycerides) { rec.tg = v }
                  if let v = positive(r.hdlCholesterol) { rec.hdl = v }
                  if let v = positive(r.ldlCholesterol) { rec.ldl = v }
                }
              }
              progress(1)
              let out = records.values.sorted { $0.date < $1.date }
              self.cachedRecords = out
              self.cachedAt = Date()
              let callbacks = self.waiting ?? []
              self.waiting = nil
              callbacks.forEach { $0(out) }
            }
          }
        }
      }
    }
  }

  private func readOrigin(days: [Int], single: Bool, _ reply: Reply) {
    guard days.contains(0) else { return readOriginDays(days, single: single, reply) }
    refreshLiveSteps { [weak self] in self?.readOriginDays(days, single: single, reply) }
  }

  private func readOriginDays(_ days: [Int], single: Bool, _ reply: Reply) {
    readRecords(progress: { [weak self] p in
      self?.emit("originProgress", ["progress": p, "day": 0, "dayLabel": dayLabel(0), "totalDays": days.count])
    }) { [weak self] records in
      guard let self = self else { return }
      let daily: [[String: Any]] = days.map { day in
        let from = Self.dayStart(day)
        let to = from.addingTimeInterval(86_400)
        let dayRecords: [[String: Any]] = records.filter { $0.date >= from && $0.date < to }.map { r in
          payload([
            "date": Self.dateFormatter.string(from: r.date), "time": Self.timeFormatter.string(from: r.date),
            "heartRate": r.heart.flatMap { $0 > 0 ? $0 : nil },
            "systolic": r.sys.flatMap { $0 > 0 ? $0 : nil }, "diastolic": r.dia.flatMap { $0 > 0 ? $0 : nil },
            "temperature": r.temp, "bloodOxygen": r.spo2,
            "steps": r.steps.flatMap { $0 > 0 ? $0 : nil },
            "calories": r.calories.flatMap { $0 > 0 ? $0 : nil },
            "distance": r.distance.flatMap { $0 > 0 ? $0 / 1000 : nil }, // Veepoo reports km; YC reports metres
            "bloodGlucose": r.glucose, "respirationRate": r.resp, "hrvValue": r.hrv,
            "uricAcid": r.uric, "totalCholesterol": r.chol, "triglyceride": r.tg, "hdl": r.hdl, "ldl": r.ldl,
          ])
        }
        var aggregate = VPOriginData.aggregate(day: day, date: Self.dateFormatter.string(from: from), records: dayRecords)
        if day == 0, let live = self.liveSteps, live.steps > (aggregate["totalSteps"] as? Int ?? 0) {
          aggregate["totalSteps"] = live.steps
          aggregate["totalDistance"] = Double(live.meters) / 1000 // km, like Veepoo
          aggregate["totalCalories"] = Double(live.kcal)
        }
        return aggregate
      }
      if single { reply(daily.first) } else { reply(daily) }
    }
  }

  // MARK: Steps / sleep

  /// The watch's own step counter for today (Android: getNowStep).
  private func refreshLiveSteps(_ done: @escaping () -> Void) {
    guard YcMethodChannelHandler.isConnected else { return done() }
    var finished = false
    let finish = {
      onMain {
        guard !finished else { return }
        finished = true
        done()
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: finish)
    YCProduct.queryDeviceCurrentExerciseInfo { [weak self] state, response in
      let info = response as? YCDeviceCurrentExercise
      ycLog("current exercise state=\(state.rawValue) step=\(info?.step ?? -1) distance=\(info?.distance ?? -1) calories=\(info?.calories ?? -1)")
      if state == .succeed, let info = info, info.step > 0 {
        onMain { self?.liveSteps = (info.step, info.distance, info.calories) }
      }
      finish()
    }
  }

  private func readStepData(from: Date, to: Date?, _ reply: Reply) {
    guard to == nil else { return readStepHistory(from: from, to: to, reply) } // past day: history only
    refreshLiveSteps { [weak self] in self?.readStepHistory(from: from, to: nil, reply) }
  }

  private func readStepHistory(from: Date, to: Date?, _ reply: Reply) {
    history(.step) { [weak self] rows in
      var steps = 0, meters = 0, kcal = 0, seconds = 0
      for r in rows.compactMap({ $0 as? YCHealthDataStep }) {
        let start = Self.date(r.startTimeStamp)
        if start < from || (to.map { start >= $0 } ?? false) { continue }
        steps += r.step; meters += r.distance; kcal += r.calories
        seconds += max(0, r.endTimeStamp - r.startTimeStamp)
      }
      // The live counter is fresher than stored blocks; never report fewer steps than it knows.
      if to == nil, let live = self?.liveSteps, live.steps > steps {
        steps = live.steps; meters = live.meters; kcal = live.kcal
      }
      reply(payload([
        // distanceMeters carries km (Veepoo's unit, shown as km by the app)
        "steps": steps, "distanceMeters": Double(meters) / 1000, "calories": Double(kcal),
        "activeMinutes": seconds / 60, "timestamp": nowMillis,
      ]))
    }
  }

  private func readSleep(_ reply: Reply) {
    history(.sleep) { rows in
      // Most recent session that ended within the last 36 h.
      let cutoff = Date().addingTimeInterval(-36 * 3600)
      guard let session = rows.compactMap({ $0 as? YCHealthDataSleep })
        .filter({ Self.date($0.endTimeStamp) >= cutoff })
        .max(by: { $0.endTimeStamp < $1.endTimeStamp }) else { return reply(nil) }

      // Newer firmwares mark the record with deepSleepCount 0xFFFF and fill the *Seconds fields.
      let inSeconds = session.deepSleepCount == 0xFFFF
      let deep = inSeconds ? session.deepSleepSeconds / 60 : session.deepSleepMinutes
      let light = inSeconds ? session.lightSleepSeconds / 60 : session.lightSleepMinutes
      let rem = inSeconds ? session.remSleepSeconds / 60 : session.remSleepMinutes
      let total = deep + light + rem
      var awake = 0
      // 0 = awake, 1 = light, 2 = deep (the digits Veepoo's sleep line uses); REM counts as light.
      var curve: [Int] = []
      for detail in session.sleepDetailDatas {
        let minutes = max(0, detail.duration / 60)
        let level: Int
        switch detail.sleepType {
        case .deepSleep: level = 2
        case .lightSleep, .rem: level = 1
        default: level = 0
        }
        if detail.sleepType == .awake { awake += minutes }
        curve.append(contentsOf: Array(repeating: level, count: minutes))
      }
      // YC has no quality score: derived from the 8 h target (stand-in, not a vendor value).
      let quality = min(100, max(0, total * 100 / 480))
      reply(payload([
        "totalSleepMinutes": total, "deepSleepMinutes": deep, "lightSleepMinutes": light + rem,
        "awakeMinutes": awake, "sleepQuality": quality,
        "sleepStartTime": Self.millis(Self.date(session.startTimeStamp)),
        "sleepEndTime": Self.millis(Self.date(session.endTimeStamp)),
        "sleepCurve": curve,
      ]))
    }
  }

  // MARK: HRV

  private func readHrv(days: Int, startDay: Int, _ reply: Reply) {
    readRecords { records in
      let from = Self.dayStart(startDay + days - 1)
      let to = Self.dayStart(startDay - 1)
      let list: [[String: Any]] = records.filter { $0.hrv != nil && $0.date >= from && $0.date < to }.map {
        let stamp = Self.dateTimeFormatter.string(from: $0.date)
        return payload([
          "date": stamp, "hrvValue": $0.hrv, "heartRate": $0.heart,
          "rrValues": nil, "hrvType": nil, "timestamp": stamp,
        ])
      }
      reply(payload(["hrvDataList": list, "dayHrvScore": nil, "totalRecords": list.count]))
    }
  }

  // MARK: Blood / body component

  private func emitBlood(_ state: String, _ record: YCHealthDataInvasiveComprehensiveData? = nil, progress: Int = 0) {
    func positive(_ v: Double?) -> Double? { v.flatMap { $0 > 0 ? $0 : nil } }
    emit("bloodComponent", [
      "uricAcid": positive(record.map { Double($0.uricAcid) }), "totalCholesterol": positive(record?.totalCholesterol),
      "triglyceride": positive(record?.triglycerides), "hdl": positive(record?.hdlCholesterol),
      "ldl": positive(record?.ldlCholesterol),
      "state": state, "isMeasuring": state == "measuring", "progress": progress, "timestamp": nowMillis,
    ])
  }

  /// YC reports no live lipid / uric-acid value: the watch measures, then stores a comprehensive
  /// record. Start the uric-acid measurement and poll that history for a fresh record.
  private func startBloodComponent(_ reply: Reply) {
    bloodPollGeneration += 1
    let generation = bloodPollGeneration
    emitBlood("measuring")
    // Best effort: some watches reject it yet record uric acid / lipids by themselves.
    YCProduct.controlMeasureHealthData(measureType: .single, dataType: .uricAcid) { state, _ in
      ycLog("start uric acid state=\(state.rawValue)")
    }
    reply(nil)
    func poll(_ attempt: Int) {
      guard generation == bloodPollGeneration else { return }
      if attempt > 9 { return emitBlood("failed") } // ~90 s
      DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
        guard let self = self, generation == self.bloodPollGeneration else { return }
        self.history(.invasiveComprehensiveData) { rows in
          guard generation == self.bloodPollGeneration else { return }
          let latest = rows.compactMap { $0 as? YCHealthDataInvasiveComprehensiveData }
            .filter { Date().timeIntervalSince(Self.date($0.startTimeStamp)) <= Self.freshReading }
            .max { $0.startTimeStamp < $1.startTimeStamp }
          guard let record = latest else {
            self.emitBlood("measuring", progress: (attempt + 1) * 10)
            return poll(attempt + 1)
          }
          self.emitBlood("complete", record, progress: 100)
        }
      }
    }
    poll(0)
  }

  /// YC has no body-scan feature; the only body value is body fat inside the combined history.
  private func startBodyComponent(_ reply: Reply) {
    emit("bodyComponent", ["state": "measuring", "isMeasuring": true, "progress": 0, "timestamp": nowMillis])
    reply(nil)
    history(.combinedData) { [weak self] rows in
      guard let self = self else { return }
      let fat = rows.compactMap { $0 as? YCHealthDataCombinedData }.filter { $0.fat > 0 }
        .max { $0.startTimeStamp < $1.startTimeStamp }?.fat
      let bmi: Double? = self.profileHeightCm > 0 && self.profileWeightKg > 0
        ? Double(self.profileWeightKg) / pow(Double(self.profileHeightCm) / 100, 2) : nil
      // BMI alone is NOT a result: the app uploads every missing metric as 0 and would store a wrong
      // body analysis. Without a real body-fat value, report failure.
      guard let fat = fat else {
        return self.emit("bodyComponent", ["state": "failed", "isMeasuring": false, "progress": 100, "timestamp": nowMillis])
      }
      self.emit("bodyComponent", [
        "bmi": bmi, "bodyFatRate": fat, "fatRate": fat, "state": "complete",
        "isMeasuring": false, "progress": 100, "timestamp": nowMillis,
      ])
    }
  }

  // MARK: Debug probe

  /// Logs what the watch supports and its raw history tables (debug aid, like Android's ycProbe).
  private func probe(_ reply: Reply) {
    let tables: [YCQueryHealthDataType] = [.step, .sleep, .heartRate, .bloodPressure, .combinedData, .bloodOxygen,
                                          .bodyTemperature, .invasiveComprehensiveData]
    if let items = YcMethodChannelHandler.peripheral?.supportItems { ycLog("probe supportItems=\(Self.describe(items))") }
    refreshLiveSteps {
      func next(_ index: Int) {
        guard index < tables.count else { return reply("probe finished") }
        self.history(tables[index]) { rows in
          rows.suffix(5).forEach { ycLog("probe table \(tables[index].rawValue): \(Self.describe($0))") }
          next(index + 1)
        }
      }
      next(0)
    }
  }
}
