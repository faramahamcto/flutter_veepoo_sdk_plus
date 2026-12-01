# iOS ↔ Android API Mapping

How each method-channel call of this plugin maps to the native Veepoo SDKs (and, at the end, the Yucheng/YC SDKs).
Implemented in `ios/Classes/`.

- Android doc: [VeepooSDK-Android-API-Document.md](VeepooSDK-Android-API-Document.md)
- iOS doc: [VeepooSDK-iOS-API-Document.md](VeepooSDK-iOS-API-Document.md) — v1.3.0, copied from
  `HBandSDK/iOS_Ble_SDK` → `iOS_sdk_source/doc/VeepooSDK iOS Api_en.md` (the GitHub wiki is no longer updated since 2026-06-22).
- iOS framework + demo: `HBandSDK/iOS_Ble_SDK` → `iOS_sdk_source/Framework`, `iOS_sdk_source/Demo`.

## Key model differences

| Topic | Android | iOS |
|---|---|---|
| Entry point | `VPOperateManager.getInstance()` | `VPBleCentralManage.sharedBleManager()` (connection) + `.peripheralManage` (device ops) + `VPDataBaseOperation` (stored data) |
| Password / bind | Separate `confirmDevicePwd` after connect | Part of `veepooSDKConnectDevice` — state `BleVerifyPasswordSuccess` (4) / `Failure` (5). `bindDevice` should resolve on that state |
| Daily / history data | Pull per day: `readOriginDataSingleDay`, `readSleepData`, … return data in callbacks | **Two steps**: `veepooSdkStartReadDeviceAllData` syncs everything into the SDK's SQLite DB (with progress), then query by date + MAC via `VPDataBaseOperation` (`yyyy-MM-dd`, `tableID = peripheralModel.deviceAddress`). Requires `peripheralManage = VPPeripheralManage.shareVPPeripheralManager()` (SDK persistence) |
| Day selector | Day offset (0 = today) | Date string `yyyy-MM-dd` (offset version exists only in self-persistence mode) |
| Feature support check | `VpSpGetUtil…isSupportX()` | `peripheralModel` properties (`deviceFuctionData[...]`, `bodyCompositionType`, `bloodAnalysisType`, `autoMonitSwitchType`, …) |
| Concurrency | Command queue | **No concurrent ops** — don't start a measurement while daily data is syncing (device reports *busy*) |
| Permissions | Runtime BT scan/connect + location | Only `NSBluetoothAlwaysUsageDescription`; no location needed for BLE. `requestBluetoothPermissions` / `openBluetooth` / `openAppSettings` become iOS-native (CoreBluetooth state + `UIApplication.openSettingsURLString`) |
| Device address | Real MAC | `peripheralModel.deviceAddress` (SDK reads it from advertising data — use it, not the CoreBluetooth UUID, so the server sees the same ID as Android) |
| Reconnect | Plugin-managed | SDK auto-reconnects unless `veepooSDKDisconnectDevice` was called; background needs `bluetooth-central` mode |

## Method-by-method

| Channel method / stream | Android (`VPOperateManager`) | iOS |
|---|---|---|
| `scanDevices` / `stopScanDevices` / `scan_bluetooth_event_channel` | `startScanDevice` / `stopScanDevice` | `veepooSDKStartScanDeviceAndReceiveScanningDevice:` / `veepooSDKStopScanDevice` (dedupe by `deviceAddress`) |
| `connectDevice` + `connection_status_event_channel` | `connectDevice`, `registerConnectStatusListener` | `veepooSDKConnectDevice:deviceConnectBlock:` (`DeviceConnectState`) |
| `bindDevice` / `isDeviceBinded` | `confirmDevicePwd` | Implicit in connect (`BleVerifyPasswordSuccess`) |
| `disconnectDevice` | `disconnectWatch` | `veepooSDKDisconnectDevice` |
| `getCurrentStatus` / `isDeviceConnected` / `getAddress` | `getConnectStatus`, `currentConnectGatt` | `sharedBleManager().isConnected`, `peripheralModel.deviceAddress` |
| `isBluetoothEnabled` / `openBluetooth` / `closeBluetooth` | `isBluetoothOpened` / `openBluetooth` / `closeBluetooth` | CoreBluetooth state; iOS can't toggle BT — open Settings instead, `closeBluetooth` = no-op |
| `readBattery` | `readBattery` | `veepooSDKReadDeviceBatteryAndChargeInfo:` |
| `getDeviceInfo` | `currentConnectGatt` / version callbacks | `peripheralModel` (model, `deviceVersion`, …) |
| `setUserProfile` | `syncPersonInfo` | `veepooSDKSynchronousPersonalInformation:result:` (`VPSyncPersonalInfo`; note field `status` = height) |
| `settingHeartRate` / `readHeartWarning` | `settingHeartWarning` / `readHeartWarning` | `veepooSDKSettingDeviceHeartAlarmWithHeartAlarmModel:settingMode:…` |
| `enableAllAutoMeasurements` | `readAutoMeasureSettingData` / `setAutoMeasureSettingData`, `changeCustomSetting`, `settingSpo` | `veepooSDKReadAutoMonitSwitchInfo:` / `veepooSDKSetAutoMonitSwitchWithModel:` if `autoMonitSwitchType != 0`, else `veepooSDKSettingBaseFunctionType:settingState:completeBlock:` (don't mix both) |
| `readOriginData` / `readOriginDataForDay` / `origin_data_progress_event_channel` | `readOriginDataSingleDay` | `veepooSdkStartReadDeviceAllData` (progress) → `VPDataBaseOperation.veepooSDKGetOriginalDataWithDate:andTableID:` (5-min records, keys `"HH:mm"`) + `…HalfHourData…` |
| `readSleepData` | `readSleepData` | `veepooSDKGetSleepDataWithDate:` or `veepooSDKGetAccurateSleepDataWithDate:` (check sleep type on device) |
| `readStepData` / `step_data_event_channel` | `readSportStep` | `veepooSDKGetStepDataWithDate:andTableID:changeUserStature:` (no push stream — poll, the demo uses a 5 s timer) |
| HRV | `readHRVOriginBySetting` | `VPDataBaseOperation.veepooSDKGetDeviceHrvData…` |
| `startDetectHeart` / `stopDetectHeart` | `startDetectHeart` / `stopDetectHeart` | `veepooSDKTestHeartStart:testResult:` (`start: true/false`) |
| `startDetectSpoh` / `stop…` | `startDetectSPO` / `stopDetectSPO` | `veepooSDKTestOxygenStart:…` |
| `startDetectBloodPressure` / `stop…` | `startDetectBP` / `stopDetectBP` | `veepooSDKTestBloodStart:…` |
| `startDetectTemperature` / `stop…` | `startDetectTempture` / `stopDetectTempture` | `veepooSDK_temperatureTestStart:result:` |
| `startDetectEcg` / `stop…` | `startDetectECG` / `stopDetectECG` | `veepooSDKTestECGStart:testResult:` |
| `startDetectBloodGlucose` / `stop…` | `startBloodGlucoseDetect` / `stopBloodGlucoseDetect` | `veepooSDKTestBloodGlucoseStart:…` |
| `startDetectBodyComponent` / `stop…` (+ stored reads) | `startDetectBodyComponent`, `readBodyComponentId`, `readBodyComponentData` | `veepooSDKTestBodyCompositionStart:…`; stored results via daily-data sync |
| `startDetectBloodComponent` / `stop…` | `startDetectBloodComponent` / `stopDetectBloodComponent` | `veepooSDKTestBloodAnalysisStart:…` |
| `startMiniCheckup` / `stopMiniCheckup` | `startMiniCheckup` / `stopMiniCheckup` | `veepooSDK_healthGlanceTestStart:andProgress:andResult:` — "Health Glance" measures the same set (heart, SpO2, PPG + cuff BP, glucose, temperature, stress, emotion, fatigue, HRV, GSR, blood + body composition); sent as `detail` + `result` events |

On iOS every `start…` call takes a single `start: Bool` + one result block (the same call stops the test with `false`), so each Android start/stop pair maps to one iOS method.

## iOS implementation decisions

Where the iOS SDK can't reproduce Android exactly, the bridge does this:

| Topic | iOS behaviour |
|---|---|
| `connectDevice(address)` | Uses the model from the last scan; if the watch wasn't scanned this session (auto-reconnect on launch) it scans until that MAC appears. 30 s timeout. Resolves on "connected", like Android. |
| `bindDevice` | Reuses the SDK's automatic default-password check (it also syncs the phone time) → `CHECK_AND_TIME_SUCCESS`; only sends the given password explicitly if that check failed. |
| `connection_status` events | `state` sent as the strings `connected` / `disconnected` (the Dart model accepts both forms). |
| `getCurrentStatus` | `2` connected / `0` disconnected (`DeviceConnectionState.fromCode`). |
| Stored-data reads | One `veepooSdkStartReadDeviceAllData` sync (progress → `origin_data_progress`), then database queries. A sync under 60 s old is reused, so per-day calls don't re-sync. |
| `readOriginDataForDay` / `3Days` | Merges the base 5-min table with the SpO2, HRV (per-minute, averaged into 5-min slots), temperature, glucose, blood-analysis and BP tables by `HH:mm`; daily/hourly aggregation is the Android code ported. Fields with no iOS source (`wear`, `tempOne/Two`, `drinkPart*`, `sleepStates`, ...) are absent. |
| `readSleepData` | Today's sleep record (falls back to yesterday), periods of that day combined. `sleepStartTime`/`sleepEndTime` are epoch ms and `sleepCurve` an int list, as the Dart model expects. |
| `readStepData` | `distanceMeters` carries **km**, same as Android (the app displays it as km). |
| `readBodyComponentId/Data` | iOS has no record ids: returns the last 7 days of watch-stored results; ids are 1-based positions (oldest first). |
| Blood pressure / glucose tests | Private mode, matching Android's `DETECT_MODEL_PRIVATE`. |
| `enableAllAutoMeasurements` | `autoMonitSwitchType != 0` → per-type auto-monitor settings; otherwise the per-function switches (HR, BP, glucose, stress, night SpO2, temperature, HRV, blood component, PPG), one at a time. |
| `openBluetooth` / `closeBluetooth` | iOS apps can't toggle Bluetooth: opens the app's Settings page / no-op. |
| Not implemented (on either platform) | `setDeviceSettings` & friends, `read*History`, `readBloodPressure`/`readTemperature`/`readBloodGlucose`/`readEcgData`, `setBloodPressureAlarm`, `setBloodGlucoseCalibration` → `notImplemented`. |

## Yucheng (YC) backend on iOS

Selected with `setBrand(yc)`, like Android. Code: `ios/Classes/YcMethodChannelHandler.swift` (connection)
and `ios/Classes/YcHealth.swift` (health), mirroring `android/.../yc/YcMethodChannelHandler.kt` and `YcHealth.kt`.
Vendor SDK: `YCProductSDK.framework` from gitee `yucheng_3/ios-sdk` → `swift_5.10/SDK包` (static, swiftinterface
from Swift 6.0.3); usage examples in `swift_5.10/sdkDemo/SwiftDemo`. Entry point `YCProduct` (static methods).
Same channel names, method names, argument keys and map shapes as Veepoo / Android YC. Anything else answers
`UNSUPPORTED_BRAND`. Permission / adapter calls (`requestBluetoothPermissions`, `isBluetoothEnabled`,
`openBluetooth`, `closeBluetooth`, `openAppSettings`) stay on the Veepoo path for both brands, as on Android.

### Shared JieLi frameworks

Both vendors ship DFUnits, JLDialUnit, JL_BLEKit and ZipZap as different builds; only one copy of each can
link. The plugin vendors the **YC builds**, plus JL_HashPair, JL_OTALib and JL_AdvParse, which the newer
JL_BLEKit was split into (Veepoo's old monolithic JL_BLEKit contained them). Checked with `nm`: every class and
selector VeepooBleSDK, ABParTool and GRDFUSDK import from these frameworks is defined in the YC set (only
`-[JL_EntityM dealloc]` is gone, which NSObject covers). JLAV2Lib and the RTK* frameworks of the YC package are
not linked: nothing imports them. Veepoo's headers only forward-declare JieLi types, so they compile unchanged.

### Method mapping (YC iOS)

| Channel method / stream | Android YC (`YCBTClient`) | iOS YC (`YCProduct`) |
|---|---|---|
| `scanDevices` / `stopScanDevices` / scan events | `startScanBle` / `stopScanBle` | `scanningDevice(delayTime:)` in 4 paced rounds (its completion often answers at once with a cached list) / `stopSearchDevice` |
| `connectDevice` + `connection_status` events | `connectBle(mac)`, `registerBleStateChange` | `connectDevice(CBPeripheral)`, `deviceStateNotification` (`connecteStateKey`, `connectDeviceKey`). Events: `state` 2 / 0, `address`, `timestamp` |
| `disconnectDevice` | `disconnectBle` | `disconnectDevice` |
| `bindDevice` / `isDeviceBinded` | connection = bound | same: `CHECK_AND_TIME_SUCCESS` when connected |
| `getCurrentStatus` / `getAddress` / `isDeviceConnected` | `connectState()`, `getBindDeviceMac()` | `currentPeripheral.state`, MAC (see below) |
| `readBattery` / `getDeviceInfo` | `getDeviceInfo` | `queryDeviceBasicInfo` (`batteryPower`, `batterystatus`, `mcuFirmware.version`); model = peripheral name |
| `readOriginDataForDay` / `readOriginData3Days` + progress | `healthHistoryData` heart / blood / sport / all | `queryHealthData` `.heartRate`, `.bloodPressure`, `.step`, `.combinedData`, `.invasiveComprehensiveData`, one after another (progress 20 % each), merged per timestamp, aggregated by the shared `VPOriginData.aggregate` (Android: `aggregateDailyData`). Cached 20 s |
| `readStepData` / `readStepDataForDate` | `getNowStep` + sport history | `queryDeviceCurrentExerciseInfo` + `.step` history |
| `step_data_event_channel` | — | real-time step upload (`realTimeDataUplod(.step)`, switched on after connect) |
| `readSleepData` | sleep history | `.sleep` (`deepSleepCount == 0xFFFF` → use the `*Seconds` fields) |
| `readHRVData` | from merged records | same |
| `start/stopDetectHeart`, `…Spoh`, `…BloodPressure`, `…Temperature`, `…BloodGlucose` | `appStartMeasurement`; fallback `appRealDataFromDevice` | `controlMeasureHealthData(.single / .off, type)`; values from `receivedRealTimeNotification`, result from `deviceControlNotification` (`healthDataMeasurementResult`). Fallback `realTimeDataUplod` (+ `queryDeviceRealTimeTemperature` polling); glucose falls back to the latest combined record < 90 min |
| `start/stopDetectEcg` | `appEcgTestStart` / `appEcgTestEnd` | `startECGMeasurement` / `stopECGMeasurement`, samples from real-time `.ecg` |
| `setUserProfile`, `settingHeartWarning`, `enableAllAutoMeasurements`, `read/setAutoMeasureSetting` | `settingUserInfo`, `settingHeartAlarm`, `setting*Monitor` | `setDeviceUserInfo`, `setDeviceHeartRateAlarm`, `setDeviceHealthMonitoringMode` / `setDeviceTemperatureMonitoringMode` / `setDeviceBloodOxygenMonitoringMode` (5 min) |
| `start/stopDetectBloodComponent` | uric-acid start + poll comprehensive history | `.uricAcid` start + poll `.invasiveComprehensiveData` (also reports HDL / LDL / triglycerides) |
| `startDetectBodyComponent` | body fat from combined history | same (`YCHealthDataCombinedData.fat`) |
| `startMiniCheckup`, `readBodyComponentId/Data` | not supported / empty | same |
| `ycProbe` (debug) | logs raw data | logs support items + last rows of each history table |

### Data notes (verified on an E810 "Pars Watch 10", iOS 27.2.1)

| Topic | Behaviour |
|---|---|
| Timestamps | Unix **seconds** (UTC). `YcHealth.date` also accepts ms and the 2000-based epoch, like Android's `toMillis`. |
| Glucose | The iOS SDK model already gives **mmol/L** (`bloodGlucose: 5.2`); Android's raw `bloodSugarValue` is mmol/L × 10. History records carry it rounded to an Int, same as Android's `Math.round(v / 10.0)`. The app multiplies by 18. |
| Sport history | 30-minute blocks (`startTimeStamp` → `endTimeStamp` = 1800 s): steps, distance (m), calories per block. Distance is sent as km, like Veepoo. |
| Combined history | Its `step` repeats the 30-minute block's count on every row, so it is not additive and is ignored. Used only for SpO2, respiration, HRV, temperature, glucose. |
| Uric acid / lipids | From the comprehensive measurement history (Android `Health_HistoryComprehensiveMeasureData`, iOS `.invasiveComprehensiveData`), one row per measurement, merged into the records as `uricAcid` (μmol/L), `totalCholesterol`, `triglyceride`, `hdl`, `ldl` (mmol/L), like Veepoo's blood component. Android lipids come as `<name>Integer` + `<name>Float` parts. HDL / LDL / triglycerides only come in `accurate` mode (strip accessory, `isSupportBloodFatPlugIn`); the E810 (`isSupportBloodFat` only) estimates total cholesterol: 156 of 157 rows had it, none had HDL / LDL / TG. |
| MET | YC has no MET value in any table; `met` is absent (same as Android YC). |
| MAC | A watch the SDK already knows comes back from a scan with an **empty `macAddress`** and RSSI 0. The plugin stores peripheral identifier → MAC on every connection (`queryDeviceMacAddress` when the SDK has none) and, the first time only, matches a pending connect by the advertised name suffix (`"E810 C57B"` ↔ `…:C5:7B`). |
| Notification keys | `receivedRealTimeNotification` / `deviceControlNotification` userInfo keys are the type's **raw value** (`"0"` = step), not its `toString`. |
| Reconnect | If the SDK reconnected by itself, a pending `connectDevice` for that MAC resolves at once. |
| Debug log | `[YC]` lines go to the unified log; debug builds also print them and append to `Documents/yc_debug.log`. |

### Verification status (YC iOS)

| Area | Status |
|---|---|
| Brand switch, scan, connect, auto-connect after relaunch, disconnect / reconnect, connection events | Verified on the watch |
| Battery, server registration via `getAddress` | Verified |
| History sync (heart, BP, sport, combined), today's steps, live step stream | Verified |
| Live measurements (heart, SpO2, BP, temperature, ECG, glucose), blood / body component, profile, auto-measure | Implemented, compiles; **not verified** — the app has no reachable screen that starts them (`HealthPage` is not used) |
| Veepoo after the JieLi framework swap | Builds and links; **not yet verified on a Veepoo watch** |
