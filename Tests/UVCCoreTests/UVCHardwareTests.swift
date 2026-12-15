import Combine
import Foundation
import CUVCHardware
import UVCCore

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String, file: StaticString = #fileID, line: UInt = #line) {
        self.description = "\(file):\(line) — \(message)"
    }
}

struct TestSkipped: Error {
    let reason: String
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String = "Assertion failed", file: StaticString = #fileID, line: UInt = #line) throws {
    if !condition() {
        throw TestFailure(message, file: file, line: line)
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String = "", file: StaticString = #fileID, line: UInt = #line) throws {
    if actual != expected {
        let prefix = label.isEmpty ? "" : "[\(label)] "
        throw TestFailure("\(prefix)Expected \(expected), got \(actual)", file: file, line: line)
    }
}

@main
struct UVCHardwareTestSuite {
    @MainActor
    static func main() async {
        print("===============================================================")
        print(" WebCam Controller — Unit & Live USB Hardware Test Suite")
        print("===============================================================")

        var passed = 0
        var skipped = 0
        var failed = 0

        func runTest(_ name: String, block: @MainActor () throws -> Void) {
            do {
                try block()
                passed += 1
                print("  [PASS] \(name)")
            } catch let skip as TestSkipped {
                skipped += 1
                print("  [SKIP] \(name) — \(skip.reason)")
            } catch {
                failed += 1
                print("  [FAIL] \(name)\n         -> \(error)")
            }
        }

        func runAsyncTest(_ name: String, block: @MainActor () async throws -> Void) async {
            do {
                try await block()
                passed += 1
                print("  [PASS] \(name)")
            } catch let skip as TestSkipped {
                skipped += 1
                print("  [SKIP] \(name) — \(skip.reason)")
            } catch {
                failed += 1
                print("  [FAIL] \(name)\n         -> \(error)")
            }
        }

        runTest("1. Auto-Exposure Mode UVC 1.5 Bitmask Decoding") {
            let modes9 = AutoExposureMode.supportedModes(fromBitmask: 9)
            try expectEqual(modes9, [.manual, .aperturePriority], "Bitmask 9")

            let state = AutoExposureModeState(
                isSupported: true,
                canSet: true,
                supportedBitmask: 9,
                defaultMode: .aperturePriority,
                current: .aperturePriority
            )
            try expect(state.isModeSupported(.manual), "Manual supported")
            try expect(!state.isModeSupported(.auto), "Auto unsupported")
            try expect(!state.isModeSupported(.shutterPriority), "Shutter unsupported")
            try expect(state.isModeSupported(.aperturePriority), "Aperture supported")
            try expect(!state.allowsManualExposureTime, "Aperture Priority locks manual exposure time")
        }

        runTest("2. NumericRangeControlState Signed/Unsigned Clamping & Step Snapping") {
            let signedBrightness = NumericRangeControlState(
                isSupported: true,
                canSet: true,
                minimum: -64,
                maximum: 64,
                step: 1,
                defaultValue: 3,
                current: 3
            )
            try expectEqual(signedBrightness.clampedAndSnapped(-100), -64)
            try expectEqual(signedBrightness.clampedAndSnapped(200), 64)
            try expectEqual(signedBrightness.clampedAndSnapped(-15), -15)

            let kelvinStep10 = NumericRangeControlState(
                isSupported: true,
                canSet: true,
                minimum: 2800,
                maximum: 6500,
                step: 10,
                defaultValue: 4600,
                current: 4600
            )
            try expectEqual(kelvinStep10.clampedAndSnapped(3804), 3800)
            try expectEqual(kelvinStep10.clampedAndSnapped(3806), 3810)
        }

        runTest("3. CameraIdentity Persistent ID & USB Port Relocation Matching") {
            let camPortA = CameraIdentity(
                vendorId: 0x041e,
                productId: 0x40a3,
                locationId: 0x00110000,
                uvcVersionBCD: 0x0100,
                videoControlInterfaceNumber: 0,
                cameraTerminalId: 1,
                processingUnitId: 2,
                productName: "Creative Live! Cam Sync V3",
                vendorName: "Creative Technology Ltd",
                serialNumber: "SN0001"
            )
            try expectEqual(camPortA.persistentID, "041e:40a3:SN0001")
            try expectEqual(camPortA.vidPidHex, "0x041e:0x40a3")
            try expectEqual(camPortA.uvcVersionString, "1.00")
            try expect(camPortA.matchesConfiguredID("041e:40a3:SN0001"))
            try expect(camPortA.matchesConfiguredID("041e:40a3@00220000"))
            try expect(!camPortA.matchesConfiguredID("046d:082d:OTHER"))
        }

        runTest("4. PresetStore Persistence & Startup Preset Exclusivity per Camera ID") {
            let suiteName = "com.webcamcontroller.tests.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let store = PresetStore(defaults: testDefaults)
            let identity = CameraIdentity(
                vendorId: 0x041e,
                productId: 0x40a3,
                locationId: 0x00110000,
                uvcVersionBCD: 0x0100,
                videoControlInterfaceNumber: 0,
                cameraTerminalId: 1,
                processingUnitId: 2,
                productName: "Creative Live! Cam Sync V3",
                vendorName: "Creative",
                serialNumber: "SN0001"
            )

            let p1 = store.upsertPreset(
                name: "Daylight",
                for: identity,
                snapshot: CameraSettingsSnapshot(brightness: 10, contrast: 40),
                loadAtStart: true
            )
            let p2 = store.upsertPreset(
                name: "Night Studio",
                for: identity,
                snapshot: CameraSettingsSnapshot(brightness: -8, whiteBalanceAuto: false, whiteBalanceTemperature: 3600),
                loadAtStart: true
            )

            try expectEqual(store.presets(for: identity).count, 2)
            try expectEqual(store.startupPreset(for: identity)?.id, p2.id)

            store.deletePreset(id: p1.id)
            try expectEqual(store.presets(for: identity).count, 1)
        }

        runTest("5. Live USB Discovery & Descriptor Introspection via IOKit Endpoint 0") {
            let suiteName = "com.webcamcontroller.livedisc.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(defaults: testDefaults, enableHotplugWatcher: false)
            defer { manager.shutdown() }

            guard let cam = manager.selectedCamera else {
                throw TestSkipped(reason: "no physical USB UVC camera attached")
            }
            try expect(cam.identity.vendorId != 0, "Non-zero USB Vendor ID")
            try expect(cam.identity.productId != 0, "Non-zero USB Product ID")
            try expect(cam.brightness.isSupported, "Brightness supported")
            try expect(cam.contrast.isSupported, "Contrast supported")
            try expect(cam.whiteBalanceTemperature.isSupported, "White Balance Temperature supported")
            try expect(cam.autoExposureMode.isSupported, "Auto-Exposure Mode supported")
        }

        runTest("6. Live Hardware Register Write/Readback (Brightness, Contrast, Backlight) + Anti-Reset Lock") {
            let suiteName = "com.webcamcontroller.livewrite.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(defaults: testDefaults, enableHotplugWatcher: false)
            defer { manager.shutdown() }

            guard let camera = manager.selectedCamera else {
                throw TestSkipped(reason: "no physical USB UVC camera attached")
            }
            let id = camera.identity
            let originalSnapshot = camera.captureSnapshot()
            defer { camera.applySnapshot(originalSnapshot) }

            // A) Signed Brightness physical write & independent USB handle readback
            let origBrightness = camera.brightness.current
            let targetBrightness = (origBrightness + 9 <= camera.brightness.maximum) ? (origBrightness + 9) : (origBrightness - 9)
            try expect(camera.setBrightness(targetBrightness), "setBrightness succeeded")

            guard let vh = cuvc_open_device(id.locationId, id.vendorId, id.productId) else {
                throw TestFailure("Failed to open independent verification handle")
            }
            defer { cuvc_close_device(vh) }

            var hwBrightness: Int64 = 0
            try expect(
                cuvc_get_int(vh, UInt8(CUVC_REQ_GET_CUR.rawValue), UInt8(id.processingUnitId), UInt8(CUVC_PU_BRIGHTNESS_CONTROL.rawValue), 2, true, &hwBrightness),
                "Independent GET_CUR brightness"
            )
            try expectEqual(Int(hwBrightness), targetBrightness, "Physical ISP brightness register")

            // B) Simulate external app (Photo Booth / Zoom) resetting brightness register behind our back
            try expect(
                cuvc_set_int(vh, UInt8(id.processingUnitId), UInt8(CUVC_PU_BRIGHTNESS_CONTROL.rawValue), 2, true, Int64(origBrightness)),
                "Simulated external reset"
            )
            let restored = camera.enforceLockedSnapshotIfDrifted()
            try expect(restored >= 1, "Anti-reset daemon detected and re-injected drifted register")

            var lockedBrightness: Int64 = 0
            _ = cuvc_get_int(vh, UInt8(CUVC_REQ_GET_CUR.rawValue), UInt8(id.processingUnitId), UInt8(CUVC_PU_BRIGHTNESS_CONTROL.rawValue), 2, true, &lockedBrightness)
            try expectEqual(Int(lockedBrightness), targetBrightness, "Hardware Lock restored brightness")

            // C) Contrast + Backlight Compensation physical write & readback
            let origContrast = camera.contrast.current
            let targetContrast = (origContrast + 5 <= camera.contrast.maximum) ? (origContrast + 5) : (origContrast - 5)
            try expect(camera.setContrast(targetContrast), "setContrast succeeded")

            var hwContrast: Int64 = 0
            _ = cuvc_get_int(vh, UInt8(CUVC_REQ_GET_CUR.rawValue), UInt8(id.processingUnitId), UInt8(CUVC_PU_CONTRAST_CONTROL.rawValue), 2, false, &hwContrast)
            try expectEqual(Int(hwContrast), targetContrast, "Physical ISP contrast register")

            if camera.backlightCompensation.isSupported {
                try expect(camera.setBacklightEnabled(false), "Backlight Off")
                var hwBLC: Int64 = -1
                _ = cuvc_get_int(vh, UInt8(CUVC_REQ_GET_CUR.rawValue), UInt8(id.processingUnitId), UInt8(CUVC_PU_BACKLIGHT_COMPENSATION_CONTROL.rawValue), 2, false, &hwBLC)
                try expectEqual(Int(hwBLC), camera.backlightCompensation.minimum, "Backlight Off register")
            }
        }

        runTest("7. Live Hardware Manual White Balance (Kelvin) & Manual Exposure Time (Shutter) Control") {
            let suiteName = "com.webcamcontroller.livekelvin.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(defaults: testDefaults, enableHotplugWatcher: false)
            defer { manager.shutdown() }

            guard let camera = manager.selectedCamera else {
                throw TestSkipped(reason: "no physical USB UVC camera attached")
            }
            let id = camera.identity
            let originalSnapshot = camera.captureSnapshot()
            defer { camera.applySnapshot(originalSnapshot) }

            guard let vh = cuvc_open_device(id.locationId, id.vendorId, id.productId) else {
                throw TestFailure("Failed to open verification handle")
            }
            defer { cuvc_close_device(vh) }

            // Manual White Balance Temperature (3900 K)
            try expect(camera.setWhiteBalanceAuto(false), "Disable Auto White Balance")
            usleep(6_000)
            let targetKelvin = camera.whiteBalanceTemperature.clampedAndSnapped(3900)
            try expect(camera.setWhiteBalanceTemperature(targetKelvin), "Set White Balance 3900K")

            var hwKelvin: Int64 = 0
            _ = cuvc_get_int(vh, UInt8(CUVC_REQ_GET_CUR.rawValue), UInt8(id.processingUnitId), UInt8(CUVC_PU_WHITE_BALANCE_TEMPERATURE_CONTROL.rawValue), 2, false, &hwKelvin)
            try expectEqual(Int(hwKelvin), targetKelvin, "Physical ISP Kelvin register")

            // Manual Exposure Mode + Physical Shutter Exposure Time (200 = 20.0ms = 1/50s)
            if camera.autoExposureMode.isModeSupported(.manual) {
                try expect(camera.setAutoExposureMode(.manual), "Switch AE Mode to Manual")
                usleep(6_000)
                let targetExp = camera.exposureTime.clampedAndSnapped(200)
                try expect(camera.setExposureTime(targetExp), "Set Exposure Time 200")

                var hwExp: Int64 = 0
                _ = cuvc_get_int(vh, UInt8(CUVC_REQ_GET_CUR.rawValue), UInt8(id.cameraTerminalId), UInt8(CUVC_CT_EXPOSURE_TIME_ABSOLUTE_CONTROL.rawValue), 4, false, &hwExp)
                try expectEqual(Int(hwExp), targetExp, "Physical Sensor Exposure Time register")
            }
        }

        runTest("8. Multi-Resolution & FPS Compatibility Matrix Validation (1080p@60fps vs 2K@30fps + YUY2 Clamping)") {
            let syntheticModes: [UVCStreamResolutionMode] = [
                UVCStreamResolutionMode(
                    formatIndex: 1,
                    frameIndex: 1,
                    codec: .mjpeg,
                    width: 1920,
                    height: 1080,
                    defaultFPS: 30,
                    supportedFPS: [15, 24, 30, 60].map { UVCFrameRateOption(fps: $0) }
                ),
                UVCStreamResolutionMode(
                    formatIndex: 1,
                    frameIndex: 2,
                    codec: .mjpeg,
                    width: 2560,
                    height: 1440,
                    defaultFPS: 30,
                    supportedFPS: [15, 24, 30].map { UVCFrameRateOption(fps: $0) }
                ),
                UVCStreamResolutionMode(
                    formatIndex: 2,
                    frameIndex: 1,
                    codec: .uncompressed,
                    width: 2560,
                    height: 1440,
                    defaultFPS: 3,
                    supportedFPS: [UVCFrameRateOption(fps: 3)]
                )
            ]

            let mjpegRes = UVCStreamValidator.resolutions(for: .mjpeg, in: syntheticModes)
            try expectEqual(mjpegRes.first?.width, 2560, "Highest resolution (2K QHD) sorted first")
            try expectEqual(mjpegRes.first?.resolutionStandardBadge, "2K QHD")

            // 1) 60 fps IS valid at 1080p MJPEG
            let sel1080p60 = UVCStreamValidator.validateSelection(
                modes: syntheticModes,
                desiredCodec: .mjpeg,
                desiredWidth: 1920,
                desiredHeight: 1080,
                desiredFPS: 60
            )
            try expectEqual(sel1080p60?.fps, 60, "60 fps unlocked on 1080p")

            // 2) Switching from 1080p@60fps to 2K (max 30fps) MUST clamp FPS to 30fps
            let sel2KFrom60 = UVCStreamValidator.validateSelection(
                modes: syntheticModes,
                desiredCodec: .mjpeg,
                desiredWidth: 2560,
                desiredHeight: 1440,
                desiredFPS: 60
            )
            try expectEqual(sel2KFrom60?.width, 2560)
            try expectEqual(sel2KFrom60?.height, 1440)
            try expectEqual(sel2KFrom60?.fps, 30, "60 fps clamped to max compatible 30 fps on 2K")

            // 3) Switching from MJPEG 2K@30fps to Uncompressed YUY2 2K (only 3fps) MUST clamp to 3fps
            let selYUY2 = UVCStreamValidator.validateSelection(
                modes: syntheticModes,
                desiredCodec: .uncompressed,
                desiredWidth: 2560,
                desiredHeight: 1440,
                desiredFPS: 30
            )
            try expectEqual(selYUY2?.codec, .uncompressed)
            try expectEqual(selYUY2?.fps, 3, "30 fps clamped to 3 fps on Uncompressed 2K")
        }

        runTest("9. Live USB VideoStreaming Descriptor Introspection (2K 2560x1440 @ 30fps) & Stream Rollback") {
            let suiteName = "com.webcamcontroller.livestream.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(defaults: testDefaults, enableHotplugWatcher: false)
            defer { manager.shutdown() }

            guard let camera = manager.selectedCamera else {
                throw TestSkipped(reason: "no physical USB UVC camera attached")
            }
            let originalSnapshot = camera.captureSnapshot()
            defer { camera.applySnapshot(originalSnapshot) }

            try expect(!camera.streamModes.isEmpty, "Expected non-empty UVC VideoStreaming modes")
            try expect(camera.defaultStream != nil, "Expected valid hardware default stream")

            // Verify 2K (2560x1440) @ max 30 fps on Creative Live! Cam Sync V3
            if camera.identity.vendorId == 0x041e && camera.identity.productId == 0x40a3 {
                let mjpegModes = UVCStreamValidator.resolutions(for: .mjpeg, in: camera.streamModes)
                let mode2K = mjpegModes.first(where: { $0.width == 2560 && $0.height == 1440 })
                try expect(mode2K != nil, "2560x1440 (2K QHD) MJPEG mode discovered from USB descriptor")
                try expectEqual(mode2K?.maxFPS, 30, "Creative Live! Cam Sync V3 2K max FPS is 30")
                try expect(!(mode2K?.supports(fps: 60) ?? true), "60 fps is not marked compatible on 2K")

                let yuy2Modes = UVCStreamValidator.resolutions(for: .uncompressed, in: camera.streamModes)
                let yuy2_2K = yuy2Modes.first(where: { $0.width == 2560 && $0.height == 1440 })
                try expectEqual(yuy2_2K?.maxFPS, 3, "Uncompressed YUY2 2K max FPS is 3")
            }

            // Negotiate 15 fps on current resolution, verify modification state, then punctual rollback to defaultStream
            if let curMode = camera.currentStreamMode, curMode.supports(fps: 15), camera.defaultStream?.fps != 15 {
                try expect(camera.selectStreamFPS(15), "Negotiate 15 fps over Endpoint 0")
                try expectEqual(camera.selectedStream?.fps, 15, "Selected stream updated to 15 fps")
                try expect(camera.isStreamModifiedFromDefault, "Stream marked modified from default")

                try expect(camera.resetStreamToDefault(), "Rollback stream to hardware default")
                try expectEqual(camera.selectedStream, camera.defaultStream, "Stream rolled back to exact default")
                try expect(!camera.isStreamModifiedFromDefault, "Stream no longer marked modified")
            }
        }

        runTest("10. Punctual Single-Setting Hardware Rollback to Factory Default (GET_DEF)") {
            let suiteName = "com.webcamcontroller.liverollback.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(defaults: testDefaults, enableHotplugWatcher: false)
            defer { manager.shutdown() }

            guard let camera = manager.selectedCamera else {
                throw TestSkipped(reason: "no physical USB UVC camera attached")
            }
            let originalSnapshot = camera.captureSnapshot()
            defer { camera.applySnapshot(originalSnapshot) }

            func pickCustomValue(for control: NumericRangeControlState, offset: Int) -> Int {
                let up = control.clampedAndSnapped(control.defaultValue + offset)
                if up != control.defaultValue { return up }
                let down = control.clampedAndSnapped(control.defaultValue - offset)
                if down != control.defaultValue { return down }
                return control.clampedAndSnapped(control.maximum)
            }

            let customBrightness = pickCustomValue(for: camera.brightness, offset: 12)
            let customContrast = pickCustomValue(for: camera.contrast, offset: 8)

            try expect(camera.setBrightness(customBrightness), "Set custom brightness")
            try expect(camera.setContrast(customContrast), "Set custom contrast")

            // Punctually rollback ONLY brightness to GET_DEF while keeping contrast customized
            try expect(camera.setBrightness(camera.brightness.defaultValue), "Rollback brightness to GET_DEF")
            try expectEqual(camera.brightness.current, camera.brightness.defaultValue, "Brightness rolled back to factory default")
            try expectEqual(camera.contrast.current, customContrast, "Contrast remained untouched by punctual brightness rollback")
        }

        runTest("11. SemanticVersion Parsing & GitHub Release Precedence") {
            let v1_0 = SemanticVersion(parsing: "v1.0")
            let v1_1_beta = SemanticVersion(parsing: "1.1.0-beta.1")
            let v1_1 = SemanticVersion(parsing: "v1.1.0+build42")
            let v1_2 = SemanticVersion(parsing: "1.2.0")

            try expect(v1_0 != nil && v1_1_beta != nil && v1_1 != nil && v1_2 != nil, "Parsed all semantic versions")
            try expect(v1_0! < v1_1_beta!, "1.0.0 < 1.1.0-beta.1")
            try expect(v1_1_beta! < v1_1!, "Prerelease 1.1.0-beta.1 < Release 1.1.0")
            try expect(v1_1! < v1_2!, "1.1.0 < 1.2.0")
            try expectEqual(v1_1?.description, "1.1.0")
        }

        runTest("12. Photographic Shutter Speed (`1/60s`) & Optical Zoom (`1.3×`) Formatting/Parsing") {
            try expectEqual(UVCValueFormatter.shutterShortLabel(units100us: 166), "1/60s")
            try expectEqual(UVCValueFormatter.shutterShortLabel(units100us: 200), "1/50s")
            try expectEqual(UVCValueFormatter.shutterShortLabel(units100us: 333), "1/30s")

            try expectEqual(UVCValueFormatter.parseShutterUnits("1/60"), 167)
            try expectEqual(UVCValueFormatter.parseShutterUnits("1/50s"), 200)
            try expectEqual(UVCValueFormatter.parseShutterUnits("20ms"), 200)
            try expectEqual(UVCValueFormatter.parseShutterUnits("166"), 166)

            try expectEqual(UVCValueFormatter.zoomShortLabel(130, minimum: 100), "1.3×")
            try expectEqual(UVCValueFormatter.zoomShortLabel(100, minimum: 100), "1.0×")
        }

        runTest("13. UVCCommandBridge CLI Alias Normalization, Readouts & Resolution Token Parsing") {
            try expectEqual(UVCCameraDevice.normalizeControlID("shutter"), "exposure_time")
            try expectEqual(UVCCameraDevice.normalizeControlID("kelvin"), "white_balance")
            try expectEqual(UVCCameraDevice.normalizeControlID("anti-flicker"), "power_line_frequency")
            try expectEqual(UVCCameraDevice.normalizeControlID("low_light"), "exposure_priority")

            let res2k = UVCCameraDevice.parseResolutionToken("2k")
            try expectEqual(res2k?.0, 2560)
            try expectEqual(res2k?.1, 1440)
            let resCustom = UVCCameraDevice.parseResolutionToken("1920x1080")
            try expectEqual(resCustom?.0, 1920)
            try expectEqual(resCustom?.1, 1080)

            let showcase = UVCCameraDevice.makeDocumentationShowcaseDevice()
            let shutterReadout = try showcase.readControl("shutter")
            try expectEqual(shutterReadout.id, "exposure_time")
            try expectEqual(shutterReadout.formattedDisplay, "1/60s")
            let wbReadout = try showcase.readControl("kelvin")
            try expectEqual(wbReadout.id, "white_balance")
            try expect(wbReadout.isSupported, "White balance supported on showcase device")
        }

        runTest("14. Live USB Firmware, Extension Unit Introspection & UVC < 1.5 Anti-Flicker Stall Guard") {
            let suiteName = "com.webcamcontroller.fwxu.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(defaults: testDefaults, enableHotplugWatcher: false, enableBackgroundMonitors: false)
            defer { manager.shutdown() }

            guard let camera = manager.selectedCamera else {
                throw TestSkipped(reason: "no physical USB UVC camera attached")
            }
            try expect(camera.identity.firmwareHex.hasPrefix("0x"), "Firmware BCD hex formatted")
            if camera.identity.uvcVersionBCD < 0x0150 && camera.powerLineFrequency.isSupported {
                try expect(
                    camera.powerLineFrequency.maximum <= 2,
                    "UVC < 1.5 camera clamps PowerLineFrequency max <= 2 (60 Hz) to prevent Endpoint 0 Auto(3) stall"
                )
            }
        }

        runTest("15. webcamcontroller:// URL Scheme Parsing") {
            func parse(_ raw: String) -> (command: ControllerURLCommand, camera: String?)? {
                URL(string: raw).flatMap(ControllerURLCommand.parse)
            }
            try expectEqual(parse("webcamcontroller://preset/Meeting")?.command, .preset("Meeting"))
            try expectEqual(parse("webcamcontroller://preset/Night%20Mode")?.command, .preset("Night Mode"))
            try expectEqual(parse("webcamcontroller://preset/2")?.command, .preset("2"))
            try expectEqual(parse("webcamcontroller://reset")?.command, .reset)
            try expectEqual(parse("webcamcontroller://lock/on")?.command, .lock(true))
            try expectEqual(parse("webcamcontroller://lock/OFF")?.command, .lock(false))
            try expectEqual(parse("webcamcontroller://config/toggle")?.command, .configuration(.toggle))
            try expectEqual(parse("webcamcontroller://config/off")?.command, .configuration(.off))
            try expectEqual(parse("webcamcontroller://camera/Brio")?.command, .camera("Brio"))
            try expectEqual(parse("webcamcontroller://preset/Studio?camera=C920")?.camera, "C920")

            let set = parse("webcamcontroller://set?exposure_mode=manual&shutter=1/60&camera=0")
            try expectEqual(set?.camera, "0")
            if case let .set(items)? = set?.command {
                try expectEqual(items.map(\.control), ["exposure_mode", "shutter"])
                try expectEqual(items.map(\.value), ["manual", "1/60"])
            } else {
                throw TestFailure("set command should parse into assignments")
            }

            try expect(parse("webcamcontroller://config/maybe") == nil, "unknown config action rejected")
            try expect(parse("webcamcontroller://set") == nil, "empty set rejected")
            try expect(parse("webcamcontroller://preset") == nil, "preset without name rejected")
            try expect(parse("https://example.com/preset/x") == nil, "foreign scheme rejected")
        }

        runTest("16. Configuration On/Off Keeps Your Values and Restores Them") {
            let suiteName = "com.webcamcontroller.cfgtoggle.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(defaults: testDefaults, enableHotplugWatcher: false, enableBackgroundMonitors: false)
            defer { manager.shutdown() }

            try expect(manager.isConfigurationEnabled, "configuration is ON by default")
            try expect(manager.setConfigurationEnabled(false) == false, "turning off reports OFF")
            try expect(!manager.isConfigurationEnabled, "configuration flag is OFF")
            try expectEqual(testDefaults.object(forKey: "com.webcamcontroller.isConfigurationEnabled") as? Bool, false, "OFF is persisted")
            try expect(manager.setConfigurationEnabled(true), "turning on reports ON")
            try expect(manager.execute(.configuration(.toggle)).contains("OFF"), "toggle command turns configuration off")
            try expect(manager.execute(.configuration(.on)).contains("ON"), "on command turns configuration on")
            try expect(manager.execute(.camera("no-such-camera")).contains("not found"), "unknown camera is reported")
        }

        runTest("17. Preset Export / Import Round-Trip, USB Link Warning & Forbidden XU Selector Guard") {
            let suiteName = "com.webcamcontroller.presetio.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let store = PresetStore(defaults: testDefaults)
            let identity = CameraIdentity(
                vendorId: 0x046d, productId: 0x082d, locationId: 0x01100000,
                uvcVersionBCD: 0x0100, videoControlInterfaceNumber: 0,
                cameraTerminalId: 1, processingUnitId: 3,
                productName: "Test Cam", vendorName: "Test", serialNumber: "SN1"
            )
            store.upsertPreset(name: "Meeting", for: identity, snapshot: CameraSettingsSnapshot(brightness: 12, whiteBalanceTemperature: 4500), loadAtStart: true)
            let exported = try store.exportData()

            let other = PresetStore(defaults: UserDefaults(suiteName: suiteName + ".b")!)
            defer { UserDefaults(suiteName: suiteName + ".b")?.removePersistentDomain(forName: suiteName + ".b") }
            try expectEqual(try other.importData(exported), 1, "first import")
            try expectEqual(try other.importData(exported), 1, "second import")
            let names = other.presets(for: identity).map(\.name).sorted()
            try expectEqual(names, ["Meeting", "Meeting 2"], "duplicate names are numbered")
            try expect(other.presets(for: identity).allSatisfy { !$0.loadAtStart }, "Load at Start is never imported")
            try expectEqual(other.presets(for: identity).first?.snapshot.brightness, 12, "snapshot preserved")

            try expect(CameraIdentity.usbLinkWarning(bcdUSB: 0x0310, speed: 2) != nil, "USB 3 camera on USB 2 link warns")
            try expect(CameraIdentity.usbLinkWarning(bcdUSB: 0x0310, speed: 3) == nil, "SuperSpeed link is fine")
            try expect(CameraIdentity.usbLinkWarning(bcdUSB: 0x0200, speed: 2) == nil, "USB 2 camera on USB 2 link is fine")
            try expect(CameraIdentity.usbLinkWarning(bcdUSB: 0x0310, speed: 0) == nil, "unknown speed never warns")

            let insta360XU: [UInt8] = [0x2d, 0x67, 0xf1, 0xfa, 0x1b, 0xb7, 0x93, 0x47, 0x8c, 0x91, 0x7b, 0x1c, 0x9b, 0x7f, 0x95, 0xf8]
            try expect(cuvc_selector_is_forbidden(insta360XU, 17), "Insta360 XU9 selector 17 (USB mode switch) is blocked")
            try expect(!cuvc_selector_is_forbidden(insta360XU, 30), "other Insta360 selectors stay writable")
            try expect(!cuvc_selector_is_forbidden([UInt8](repeating: 0xAB, count: 16), 17), "unrelated GUIDs are unaffected")
        }

        runTest("18. Natural-Language Look Adjustment, 2D PTZ Reset & Max Quality Stream Selection") {
            let showcase = UVCCameraDevice.makeDocumentationShowcaseDevice()
            let initialWB = showcase.whiteBalanceTemperature.current
            let initialContrast = showcase.contrast.current

            let lookMsg = showcase.applyLook("warmer, more contrast")
            try expect(lookMsg.contains("warmer"), "warmer step applied")
            try expect(lookMsg.contains("more contrast"), "more contrast step applied")
            try expect(showcase.whiteBalanceTemperature.current > initialWB, "Kelvin increased for warmer look")
            try expect(showcase.contrast.current > initialContrast, "Contrast increased")

            let bwMsg = showcase.applyLook("black and white")
            try expect(bwMsg.contains("monochrome"), "monochrome step applied")
            try expectEqual(showcase.saturation.current, showcase.saturation.minimum, "Saturation set to minimum for B&W")

            showcase.resetImageToDefaults()
            try expectEqual(showcase.saturation.current, showcase.saturation.defaultValue, "Saturation restored by resetImageToDefaults")
            try expectEqual(showcase.contrast.current, showcase.contrast.defaultValue, "Contrast restored by resetImageToDefaults")

            _ = showcase.setPanTiltAbsolute(pan: 10800, tilt: -7200)
            try expectEqual(showcase.panAbsolute.current, 10800, "2D Pan updated")
            try expectEqual(showcase.tiltAbsolute.current, -7200, "2D Tilt updated")
            showcase.resetViewToDefaults()
            try expectEqual(showcase.panAbsolute.current, showcase.panAbsolute.defaultValue, "Pan reset by resetViewToDefaults")
            try expectEqual(showcase.tiltAbsolute.current, showcase.tiltAbsolute.defaultValue, "Tilt reset by resetViewToDefaults")
            try expectEqual(showcase.zoomAbsolute.current, showcase.zoomAbsolute.defaultValue, "Zoom reset by resetViewToDefaults")

            // Natural max-quality selection (16:9 highest resolution >= 30fps, highest FPS at that size)
            let nat2K = UVCStreamValidator.naturalSelection(in: showcase.streamModes, minFPS: 30)
            try expectEqual(nat2K?.width, 2560, "Natural selection picks 2K width")
            try expectEqual(nat2K?.fps, 30, "Natural selection picks 30 fps at 2K")

            let modes1080 = showcase.streamModes.filter { $0.width < 2560 }
            let nat1080 = UVCStreamValidator.naturalSelection(in: modes1080, minFPS: 30)
            try expectEqual(nat1080?.width, 1920, "Natural selection picks 1080p")
            try expectEqual(nat1080?.fps, 60, "Natural selection picks 60 fps over 30 fps at 1080p")

            // Vendor profile matching
            let c200 = CameraIdentity(
                vendorId: 0x291A, productId: 0x3369, locationId: 1,
                uvcVersionBCD: 0x0110, videoControlInterfaceNumber: 0,
                cameraTerminalId: 1, processingUnitId: 2,
                productName: "Anker PowerConf C200", vendorName: "Anker", serialNumber: "1"
            )
            try expectEqual(VendorProfileRegistry.matchingProfile(for: c200)?.name, "Anker PowerConf C200")
        }

        runTest("19. WebSocket Remote Network Control Protocol (JSON, Plain-Text CLI & Token Auth)") {
            let suiteName = "com.webcamcontroller.ws.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(defaults: testDefaults, enableHotplugWatcher: false, enableBackgroundMonitors: false)
            defer { manager.shutdown() }
            manager.loadDocumentationShowcaseCamera()

            let ws = manager.webSocketServer
            var authed = true

            // 1. JSON status
            let statusReply = ws.handleIncomingMessage("{\"action\":\"status\",\"id\":\"req-1\"}", clientAuthenticated: &authed)
            try expect(statusReply.contains("\"ok\":true"), "JSON status ok")
            try expect(statusReply.contains("\"id\":\"req-1\""), "Request ID echoed")
            try expect(statusReply.contains("Pro UVC 2K Studio Webcam"), "Camera name included in status")

            // 2. JSON set control
            let setReply = ws.handleIncomingMessage("{\"action\":\"set\",\"control\":\"brightness\",\"value\":24}", clientAuthenticated: &authed)
            try expect(setReply.contains("\"ok\":true"), "JSON set ok")
            try expectEqual(manager.selectedCamera?.brightness.current, 24, "Brightness updated via WebSocket JSON set")

            // 3. Plain-text command over WebSocket
            let textReply = ws.handleIncomingMessage("set contrast=75 zoom=180", clientAuthenticated: &authed)
            try expect(textReply.contains("\"ok\":true"), "Plain-text set ok")
            try expectEqual(manager.selectedCamera?.contrast.current, 75, "Contrast updated via WebSocket text command")
            try expectEqual(manager.selectedCamera?.zoomAbsolute.current, 180, "Zoom updated via WebSocket text command")

            // 4. Token authentication enforcement
            manager.webSocketAuthToken = "secret-123"
            var unauthedClient = false
            let denied = ws.handleIncomingMessage("{\"action\":\"status\"}", clientAuthenticated: &unauthedClient)
            try expect(denied.contains("\"ok\":false"), "Unauthenticated request rejected when token is configured")
            try expect(!unauthedClient, "Client remains unauthenticated")

            let granted = ws.handleIncomingMessage("{\"action\":\"auth\",\"token\":\"secret-123\"}", clientAuthenticated: &unauthedClient)
            try expect(granted.contains("\"ok\":true"), "Valid token authenticates session")
            try expect(unauthedClient, "Session marked authenticated")
        }

        runTest("20. Startup Presets Apply Only When Enabled, Never from One-Shot Tools (webcamctl)") {
            let suiteName = "com.webcamcontroller.startuppreset.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let setup = CameraManager(
                defaults: testDefaults,
                enableHotplugWatcher: false,
                enableBackgroundMonitors: false
            )
            guard let setupCamera = setup.selectedCamera else {
                setup.shutdown()
                throw TestSkipped(reason: "no physical USB UVC camera attached")
            }
            let originalSnapshot = setupCamera.captureSnapshot()
            let original = setupCamera.brightness.current
            let presetBrightness = (original + 12 <= setupCamera.brightness.maximum)
                ? (original + 12)
                : (original - 12)
            setup.presetStore.upsertPreset(
                name: "Startup",
                for: setupCamera.identity,
                snapshot: CameraSettingsSnapshot(brightness: presetBrightness),
                loadAtStart: true
            )
            setup.shutdown()

            defer {
                let restore = CameraManager(
                    defaults: testDefaults,
                    enableHotplugWatcher: false,
                    enableBackgroundMonitors: false,
                    applyStartupPresets: false
                )
                restore.selectedCamera?.applySnapshot(originalSnapshot)
                restore.shutdown()
            }

            do {
                let toolManager = CameraManager(
                    defaults: testDefaults,
                    enableHotplugWatcher: false,
                    enableBackgroundMonitors: false
                )
                defer { toolManager.shutdown() }
                guard let toolCamera = toolManager.selectedCamera else {
                    throw TestSkipped(reason: "no physical USB UVC camera attached")
                }
                toolCamera.refreshAllFromHardware()
                try expectEqual(toolCamera.brightness.current, original, "Startup preset not applied by a one-shot tool")
            }

            do {
                let appManager = CameraManager(
                    defaults: testDefaults,
                    enableHotplugWatcher: false,
                    enableBackgroundMonitors: false,
                    applyStartupPresets: true
                )
                defer { appManager.shutdown() }
                guard let appCamera = appManager.selectedCamera else {
                    throw TestSkipped(reason: "no physical USB UVC camera attached")
                }
                appCamera.refreshAllFromHardware()
                try expectEqual(appCamera.brightness.current, presetBrightness, "Startup preset applied when enabled")
            }
        }

        runTest("21. Startup Preset Gating Policy & Offline Application Matrix") {
            let suiteName = "com.webcamcontroller.startuppolicy.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let policyCases: [(hotplug: Bool, apply: Bool?, expected: Bool, label: String)] = [
                (false, nil, false, "CLI/dump default (hotplug off, apply nil)"),
                (false, false, false, "Explicit off (hotplug off, apply false)"),
                (false, true, true, "Explicit opt-in (hotplug off, apply true)"),
                (true, nil, true, "App default (hotplug on, apply nil)"),
                (true, false, false, "Explicit opt-out (hotplug on, apply false)")
            ]
            for c in policyCases {
                let mgr = CameraManager(
                    defaults: testDefaults,
                    enableHotplugWatcher: c.hotplug,
                    enableBackgroundMonitors: false,
                    applyStartupPresets: c.apply
                )
                defer { mgr.shutdown() }
                try expectEqual(mgr.startupPresetsEnabled, c.expected, c.label)
            }

            let showcaseIdentity = UVCCameraDevice.makeDocumentationShowcaseDevice().identity
            let savedPreset = PresetStore(defaults: testDefaults).upsertPreset(
                name: "Startup",
                for: showcaseIdentity,
                snapshot: CameraSettingsSnapshot(brightness: 25),
                loadAtStart: true
            )

            // A) One-shot tool (hotplug off, default applyStartupPresets): must not apply startup preset
            do {
                let toolManager = CameraManager(
                    defaults: testDefaults,
                    enableHotplugWatcher: false,
                    enableBackgroundMonitors: false
                )
                defer { toolManager.shutdown() }
                toolManager.loadDocumentationShowcaseCamera()
                let initialBrightness = toolManager.selectedCamera!.brightness.current
                toolManager.applyStartupPresetsIfNeeded()
                try expectEqual(toolManager.selectedCamera?.brightness.current, initialBrightness, "One-shot tool leaves brightness unchanged")
                try expectEqual(toolManager.selectedPresetSelection, CameraManager.cameraDefaultPresetSentinel, "One-shot tool leaves preset selection unchanged")
            }

            // B & C) Opted in: applies startup preset once per runtimeID, and is idempotent on repeat
            do {
                let appManager = CameraManager(
                    defaults: testDefaults,
                    enableHotplugWatcher: false,
                    enableBackgroundMonitors: false,
                    applyStartupPresets: true
                )
                defer { appManager.shutdown() }
                appManager.loadDocumentationShowcaseCamera()
                appManager.applyStartupPresetsIfNeeded()
                try expectEqual(appManager.selectedCamera?.brightness.current, 25, "Startup preset applied when enabled")
                try expectEqual(appManager.selectedPresetSelection, savedPreset.id.uuidString, "Selected preset updated to startup preset")
                try expect(appManager.statusMessage.contains("Startup"), "Status message mentions loaded startup preset")

                _ = appManager.selectedCamera?.setBrightness(18)
                appManager.applyStartupPresetsIfNeeded()
                try expectEqual(appManager.selectedCamera?.brightness.current, 18, "Startup preset applies only once per runtimeID")
            }

            // D) autoLoadPresetOnConnect == false skips startup preset even when startupPresetsEnabled is true
            do {
                let disabledAutoManager = CameraManager(
                    defaults: testDefaults,
                    enableHotplugWatcher: false,
                    enableBackgroundMonitors: false,
                    applyStartupPresets: true
                )
                defer { disabledAutoManager.shutdown() }
                disabledAutoManager.autoLoadPresetOnConnect = false
                disabledAutoManager.loadDocumentationShowcaseCamera()
                let initialBrightness = disabledAutoManager.selectedCamera!.brightness.current
                disabledAutoManager.applyStartupPresetsIfNeeded()
                try expectEqual(disabledAutoManager.selectedCamera?.brightness.current, initialBrightness, "autoLoadPresetOnConnect=false skips startup preset")
            }

            // E) isConfigurationEnabled == false skips startup preset even when startupPresetsEnabled is true
            do {
                let disabledConfigManager = CameraManager(
                    defaults: testDefaults,
                    enableHotplugWatcher: false,
                    enableBackgroundMonitors: false,
                    applyStartupPresets: true
                )
                defer { disabledConfigManager.shutdown() }
                disabledConfigManager.setConfigurationEnabled(false)
                disabledConfigManager.loadDocumentationShowcaseCamera()
                let initialBrightness = disabledConfigManager.selectedCamera!.brightness.current
                disabledConfigManager.applyStartupPresetsIfNeeded()
                try expectEqual(disabledConfigManager.selectedCamera?.brightness.current, initialBrightness, "isConfigurationEnabled=false skips startup preset")
            }
        }

        runTest("22. Selected Camera Refresh Loading Flag Lifecycle & Change Notifications") {
            let suiteName = "com.webcamcontroller.refreshflag.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(
                defaults: testDefaults,
                enableHotplugWatcher: false,
                enableBackgroundMonitors: false
            )
            defer { manager.shutdown() }

            try expectEqual(manager.isRefreshingSelectedCamera, false, "Refresh flag defaults to false")

            var changeNotifications = 0
            let cancellable = manager.objectWillChange.sink { _ in
                changeNotifications += 1
            }
            defer { cancellable.cancel() }

            manager.isRefreshingSelectedCamera = true
            try expectEqual(manager.isRefreshingSelectedCamera, true, "Refresh flag updates to true")
            manager.isRefreshingSelectedCamera = false
            try expectEqual(manager.isRefreshingSelectedCamera, false, "Refresh flag updates back to false")
            try expect(changeNotifications >= 2, "Publishing refresh flag emits objectWillChange notifications")

            manager.loadDocumentationShowcaseCamera()
            try expectEqual(manager.isRefreshingSelectedCamera, false, "Loading showcase camera keeps refresh flag false")

            manager.isRefreshingSelectedCamera = true
            manager.shutdown()
            try expectEqual(manager.isRefreshingSelectedCamera, false, "shutdown() clears refresh flag")
        }

        await runAsyncTest("23. Hardware Refresh Freshness Window & Stale Expiration Logic") {
            let showcase = UVCCameraDevice.makeDocumentationShowcaseDevice()

            try expect(showcase.lastHardwareRefreshAt == nil, "Showcase device starts with nil lastHardwareRefreshAt")
            try expectEqual(showcase.isHardwareStateFresh(within: 3.0), false, "Nil refresh timestamp is never fresh")

            let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
            showcase.markHardwareRefreshed(at: baseDate)

            try expectEqual(showcase.isHardwareStateFresh(within: 3.0, now: baseDate), true, "Age 0s is fresh")
            try expectEqual(showcase.isHardwareStateFresh(within: 3.0, now: baseDate.addingTimeInterval(2.9)), true, "Age 2.9s within 3.0s window is fresh")
            try expectEqual(showcase.isHardwareStateFresh(within: 3.0, now: baseDate.addingTimeInterval(3.0)), true, "Age 3.0s at boundary is fresh")
            try expectEqual(showcase.isHardwareStateFresh(within: 3.0, now: baseDate.addingTimeInterval(3.1)), false, "Age 3.1s exceeds 3.0s window")
            try expectEqual(showcase.isHardwareStateFresh(within: 3.0, now: baseDate.addingTimeInterval(-1.0)), false, "Backwards clock jump is treated as stale")
            try expectEqual(showcase.isHardwareStateFresh(within: 0.0, now: baseDate), false, "Zero maxAge disables freshness skip")
            try expectEqual(showcase.isHardwareStateFresh(within: -1.0, now: baseDate), false, "Negative maxAge disables freshness skip")

            showcase.markHardwareRefreshed(at: nil)
            try expect(showcase.lastHardwareRefreshAt == nil, "Clearing refresh timestamp sets nil")
            try expectEqual(showcase.isHardwareStateFresh(within: 3.0, now: baseDate), false, "Cleared refresh timestamp is stale")

            let applied = await showcase.refreshAllFromHardwareAsync(syncLockedTarget: false)
            try expectEqual(applied, false, "Async refresh returns false cleanly without a hardware handle")
            try expect(showcase.lastHardwareRefreshAt == nil, "Handleless async refresh leaves timestamp nil")
        }

        await runAsyncTest("24. Off-Main-Thread Async Hardware Refresh, Freshness Update, Cancellation & Concurrent Write Safety") {
            let suiteName = "com.webcamcontroller.asyncrefresh.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }

            let manager = CameraManager(
                defaults: testDefaults,
                enableHotplugWatcher: false,
                enableBackgroundMonitors: false
            )
            defer { manager.shutdown() }

            guard let camera = manager.selectedCamera else {
                throw TestSkipped(reason: "no physical USB UVC camera attached")
            }
            let id = camera.identity
            let originalSnapshot = camera.captureSnapshot()
            let originalBrightness = camera.brightness.current
            defer { camera.applySnapshot(originalSnapshot) }

            // A) Initial sync refresh on connect populates lastHardwareRefreshAt
            try expect(camera.lastHardwareRefreshAt != nil, "Initial connect records lastHardwareRefreshAt")
            try expectEqual(camera.isHardwareStateFresh(within: 5.0), true, "Fresh immediately after connect")

            // B) Off-main-thread async refresh detects an external USB write and refreshes freshness timestamp
            guard let vh = cuvc_open_device(id.locationId, id.vendorId, id.productId) else {
                throw TestFailure("Failed to open independent verification handle")
            }
            defer { cuvc_close_device(vh) }

            let targetBrightness = (originalBrightness + 7 <= camera.brightness.maximum)
                ? (originalBrightness + 7)
                : (originalBrightness - 7)
            try expect(
                cuvc_set_int(vh, UInt8(id.processingUnitId), UInt8(CUVC_PU_BRIGHTNESS_CONTROL.rawValue), 2, true, Int64(targetBrightness)),
                "External brightness write succeeded"
            )

            camera.markHardwareRefreshed(at: Date.distantPast)
            try expectEqual(camera.isHardwareStateFresh(within: 3.0), false, "Old timestamp is stale")

            let applied = await camera.refreshAllFromHardwareAsync(syncLockedTarget: false)
            try expectEqual(applied, true, "Async hardware refresh applied fresh snapshot")
            try expectEqual(camera.brightness.current, targetBrightness, "Async refresh read external brightness change")
            try expectEqual(camera.isHardwareStateFresh(within: 3.0), true, "Async refresh updated lastHardwareRefreshAt")

            // C) Pre-cancelled task aborts cleanly without updating lastHardwareRefreshAt
            camera.markHardwareRefreshed(at: nil)
            let cancelledTask = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                return await camera.refreshAllFromHardwareAsync(syncLockedTarget: false)
            }
            let cancelledApplied = await cancelledTask.value
            try expectEqual(cancelledApplied, false, "Cancelled async refresh does not apply")
            try expect(camera.lastHardwareRefreshAt == nil, "Cancelled async refresh leaves timestamp nil")

            // D) Local write while async refresh is in flight is not clobbered by stale background read
            let inflightTask = Task { @MainActor in
                await camera.refreshAllFromHardwareAsync(syncLockedTarget: false)
            }
            await Task.yield()
            try expect(camera.setBrightness(originalBrightness), "Concurrent local brightness write succeeded")
            _ = await inflightTask.value
            try expectEqual(camera.brightness.current, originalBrightness, "Local write was not overwritten by in-flight async refresh")
        }

        runTest("25. Precise Slider Field Parsing, Unicode Minus, Overflow Clamping, Shutter Entry & Nudging") {
            let brightness = NumericRangeControlState(
                isSupported: true, canSet: true,
                minimum: -64, maximum: 64, step: 1, defaultValue: 0, current: 8
            )
            try expectEqual(brightness.parseFieldInput("12"), 12, "Plain positive integer")
            try expectEqual(brightness.parseFieldInput("+12"), 12, "Leading plus integer")
            try expectEqual(brightness.parseFieldInput("-15"), -15, "ASCII negative integer")
            try expectEqual(brightness.parseFieldInput("\u{2212}15"), -15, "Unicode minus (U+2212) stays negative")
            try expectEqual(brightness.parseFieldInput("  -200 "), -64, "Clamps below minimum")
            try expectEqual(brightness.parseFieldInput("500"), 64, "Clamps above maximum")
            try expectEqual(brightness.parseFieldInput("999999999999999999999999"), 64, "Huge positive integer clamps without overflow")
            try expectEqual(brightness.parseFieldInput("-999999999999999999999999"), -64, "Huge negative integer clamps without overflow")
            try expect(brightness.parseFieldInput("") == nil, "Empty string rejected")
            try expect(brightness.parseFieldInput("   ") == nil, "Whitespace rejected")
            try expect(brightness.parseFieldInput("12.5") == nil, "Decimal input rejected instead of becoming 125")
            try expect(brightness.parseFieldInput("abc12") == nil, "Mixed alphanumeric rejected")
            try expect(brightness.parseFieldInput("5-1") == nil, "Mid-string minus rejected")
            try expect(brightness.parseFieldInput("1/60") == nil, "Slash rejected when shutter notation is disabled")
            try expect(brightness.parseFieldInput(",10") == nil, "Leading separator rejected")
            try expect(brightness.parseFieldInput("10,") == nil, "Trailing separator rejected")

            let kelvin = NumericRangeControlState(
                isSupported: true, canSet: true,
                minimum: 2800, maximum: 6500, step: 10, defaultValue: 4600, current: 4600
            )
            try expectEqual(kelvin.parseFieldInput("4,500"), 4500, "Comma thousands separator")
            try expectEqual(kelvin.parseFieldInput("4 500"), 4500, "Space thousands separator")
            try expectEqual(kelvin.parseFieldInput("4\u{00A0}506"), 4510, "NBSP thousands separator + step snapping")
            try expectEqual(kelvin.nudgedValue(up: true, logarithmic: false), 4610, "Linear nudge up by step")
            try expectEqual(kelvin.nudgedValue(up: false, logarithmic: false), 4590, "Linear nudge down by step")

            let pan = NumericRangeControlState(
                isSupported: true, canSet: true,
                minimum: -36000, maximum: 36000, step: 3600, defaultValue: 0, current: 0
            )
            try expectEqual(pan.formattedFieldText(18000, fieldScale: 3600), "5", "Pan raw arcseconds formatted as degrees")
            try expectEqual(pan.parseFieldInput("5", fieldScale: 3600), 18000, "Pan degrees scaled to arcseconds")
            try expectEqual(pan.parseFieldInput("+5°", fieldScale: 3600), 18000, "Pan with + and degree suffix")
            try expectEqual(pan.parseFieldInput("\u{2212}5°", fieldScale: 3600), -18000, "Pan with Unicode minus and degree suffix")
            try expectEqual(pan.parseFieldInput("9999999999999999", fieldScale: 3600), 36000, "Pan multiplication overflow clamps safely")
            try expectEqual(pan.parseFieldInput("-9999999999999999", fieldScale: 3600), -36000, "Pan negative multiplication overflow clamps safely")

            let exposure = NumericRangeControlState(
                isSupported: true, canSet: true,
                minimum: 1, maximum: 5000, step: 1, defaultValue: 156, current: 156
            )
            try expectEqual(exposure.parseFieldInput("39", allowShutterNotation: true), 39, "Raw exposure units")
            try expectEqual(exposure.parseFieldInput("1/64", allowShutterNotation: true), 156, "Exposure shutter fraction 1/64")
            try expectEqual(exposure.parseFieldInput("1/256s", allowShutterNotation: true), 39, "Exposure shutter fraction 1/256s")
            try expectEqual(exposure.parseFieldInput("20ms", allowShutterNotation: true), 200, "Exposure milliseconds 20ms")
            try expectEqual(exposure.parseFieldInput("1/0.000000000000001", allowShutterNotation: true), 5000, "Extreme shutter fraction clamps without overflow")
            try expectEqual(exposure.nudgedValue(up: true, logarithmic: true), 312, "Log exposure nudge up doubles")
            try expectEqual(exposure.nudgedValue(up: false, logarithmic: true), 78, "Log exposure nudge down halves")

            var exposureAtMax = exposure
            exposureAtMax.current = 4000
            try expectEqual(exposureAtMax.nudgedValue(up: true, logarithmic: true), 5000, "Log exposure nudge up clamps at maximum")
            var exposureAtMin = exposure
            exposureAtMin.current = 1
            try expectEqual(exposureAtMin.nudgedValue(up: false, logarithmic: true), 1, "Log exposure nudge down stays at minimum")

            // Narrow contrast range (e.g. Microsoft LifeCam Studio 0...10, default 5)
            let narrowContrast = NumericRangeControlState(
                isSupported: true, canSet: true,
                minimum: 0, maximum: 10, step: 1, defaultValue: 5, current: 5
            )
            let customNarrow = narrowContrast.clampedAndSnapped(narrowContrast.defaultValue + 8)
            try expect(customNarrow != narrowContrast.defaultValue && customNarrow >= narrowContrast.minimum && customNarrow <= narrowContrast.maximum, "Narrow contrast range stays strictly in-bounds")
        }

        runTest("26. Auto-Unlock on Manual Adjustments (Exposure, White Balance, Focus)") {
            let showcase = UVCCameraDevice.makeDocumentationShowcaseDevice()

            // Enable Auto modes first
            try expect(showcase.setAutoExposureMode(.aperturePriority), "Switch AE mode to Aperture Priority")
            try expect(!showcase.autoExposureMode.allowsManualExposureTime, "Exposure time starts locked by AE mode")
            try expect(showcase.setWhiteBalanceAuto(true), "Enable White Balance Auto")
            try expect(showcase.setFocusAuto(true), "Enable Focus Auto")

            // Default autoUnlock: false preserves existing guardrails
            try expect(!showcase.setExposureTime(200), "Default setExposureTime rejects while Auto is active")
            try expect(!showcase.setWhiteBalanceTemperature(4200), "Default setWhiteBalanceTemperature rejects while Auto is active")
            try expect(!showcase.setFocusAbsolute(90), "Default setFocusAbsolute rejects while Auto is active")

            // Interaction with autoUnlock: true switches off Auto and applies the manual value
            try expect(showcase.setExposureTime(200, autoUnlock: true), "setExposureTime(autoUnlock: true) unlocks and applies")
            try expectEqual(showcase.autoExposureMode.current, .manual, "AE switched to Manual")
            try expectEqual(showcase.exposureTime.current, 200, "Exposure time updated to 200")

            try expect(showcase.setWhiteBalanceTemperature(4200, autoUnlock: true), "setWhiteBalanceTemperature(autoUnlock: true) unlocks and applies")
            try expectEqual(showcase.whiteBalanceAuto.current, false, "White Balance Auto disabled")
            try expectEqual(showcase.whiteBalanceTemperature.current, 4200, "White Balance updated to 4200K")

            try expect(showcase.setFocusAbsolute(90, autoUnlock: true), "setFocusAbsolute(autoUnlock: true) unlocks and applies")
            try expectEqual(showcase.focusAuto.current, false, "Focus Auto disabled")
            try expectEqual(showcase.focusAbsolute.current, 90, "Focus updated to 90")
        }

        await runAsyncTest("27. Manual Write Read-Back Verification & Retry (ManualWriteVerifier)") {
            final class MockRegisterBank: @unchecked Sendable {
                private let lock = NSLock()
                var currentValue = 0
                var writeAttempts = 0
                var succeedOnWriteAttempt = 1
                var allowContinue = true

                func read() -> Int {
                    lock.lock()
                    defer { lock.unlock() }
                    return currentValue
                }

                func write(_ target: Int) -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    writeAttempts += 1
                    if writeAttempts >= succeedOnWriteAttempt {
                        currentValue = target
                        return true
                    }
                    return true
                }
            }

            let wbTarget = ManualWriteTarget(id: "white_balance", unit: 2, selector: 0x0A, bytes: 2, signed: false, target: 4500)

            // A) Matches immediately on first read -> 0 retries, 0 writes
            do {
                let bank = MockRegisterBank()
                bank.currentValue = 4500
                let confirmed = ManualWriteVerifier.verifyAndRetrySync(
                    targets: [wbTarget],
                    maxAttempts: 5,
                    delayMicroseconds: 0,
                    read: { _ in bank.read() },
                    write: { bank.write($0.target) }
                )
                try expectEqual(confirmed, 1, "Immediately matching target confirmed")
                try expectEqual(bank.writeAttempts, 0, "Zero writes when register already matches")
            }

            // B) Slow-settling firmware ignores first 2 writes and accepts on 3rd (sync & async)
            do {
                let bank = MockRegisterBank()
                bank.currentValue = 4600
                bank.succeedOnWriteAttempt = 3
                let confirmed = ManualWriteVerifier.verifyAndRetrySync(
                    targets: [wbTarget],
                    maxAttempts: 5,
                    delayMicroseconds: 1_000,
                    read: { _ in bank.read() },
                    write: { bank.write($0.target) }
                )
                try expectEqual(confirmed, 1, "Sync retry converges on 3rd attempt")
                try expectEqual(bank.writeAttempts, 3, "Stops immediately once verified")
            }

            do {
                let bank = MockRegisterBank()
                bank.currentValue = 4600
                bank.succeedOnWriteAttempt = 3
                let confirmed = await ManualWriteVerifier.verifyAndRetryAsync(
                    targets: [wbTarget],
                    maxAttempts: 5,
                    delayNanoseconds: 1_000_000,
                    shouldContinue: { bank.allowContinue },
                    read: { _ in bank.read() },
                    write: { bank.write($0.target) }
                )
                try expectEqual(confirmed, 1, "Async retry converges on 3rd attempt")
                try expectEqual(bank.writeAttempts, 3, "Async retry stops immediately once verified")
            }

            // C) Superseded by newer mutation -> aborts immediately without further writes
            do {
                let bank = MockRegisterBank()
                bank.currentValue = 4600
                bank.succeedOnWriteAttempt = 99
                bank.allowContinue = false
                let confirmed = await ManualWriteVerifier.verifyAndRetryAsync(
                    targets: [wbTarget],
                    maxAttempts: 5,
                    delayNanoseconds: 1_000_000,
                    shouldContinue: { bank.allowContinue },
                    read: { _ in bank.read() },
                    write: { bank.write($0.target) }
                )
                try expectEqual(confirmed, 0, "Aborted retry confirms 0")
                try expectEqual(bank.writeAttempts, 0, "No writes executed when shouldContinue is false")
            }

            // D) Permanently stuck register -> stops cleanly after maxAttempts
            do {
                let bank = MockRegisterBank()
                bank.currentValue = 4600
                bank.succeedOnWriteAttempt = 99
                let confirmed = ManualWriteVerifier.verifyAndRetrySync(
                    targets: [wbTarget],
                    maxAttempts: 4,
                    delayMicroseconds: 500,
                    read: { _ in bank.read() },
                    write: { bank.write($0.target) }
                )
                try expectEqual(confirmed, 0, "Stuck register returns 0 confirmed")
                try expectEqual(bank.writeAttempts, 4, "Stops at exact maxAttempts")
            }
        }

        runTest("28. Chroma Subsampling (4:2:2 vs 4:2:0) Preference & Effects-Aware 4K Selection") {
            let nv12Mode = UVCStreamResolutionMode(
                formatIndex: 2,
                frameIndex: 1,
                codec: .uncompressed,
                pixelSubsampling: .yuv420,
                fourCC: "NV12",
                width: 1920,
                height: 1080,
                defaultFPS: 30,
                supportedFPS: [UVCFrameRateOption(fps: 30)]
            )
            let yuy2Mode = UVCStreamResolutionMode(
                formatIndex: 3,
                frameIndex: 1,
                codec: .uncompressed,
                pixelSubsampling: .yuv422,
                fourCC: "YUY2",
                width: 1920,
                height: 1080,
                defaultFPS: 30,
                supportedFPS: [UVCFrameRateOption(fps: 30)]
            )
            let mjpegNoFourCC = UVCStreamResolutionMode(
                formatIndex: 1,
                frameIndex: 1,
                codec: .mjpeg,
                width: 1920,
                height: 1080,
                defaultFPS: 60,
                supportedFPS: [30, 60].map { UVCFrameRateOption(fps: $0) }
            )

            try expectEqual(yuy2Mode.formatBadge, "YUY2 4:2:2", "formatBadge includes FourCC and 4:2:2 label")
            try expectEqual(nv12Mode.formatBadge, "NV12 4:2:0", "formatBadge includes FourCC and 4:2:0 label")
            try expectEqual(mjpegNoFourCC.formatBadge, "MJPEG", "formatBadge falls back to codec title")

            let deduped = UVCStreamValidator.resolutions(for: .uncompressed, in: [nv12Mode, yuy2Mode])
            try expectEqual(deduped.count, 1, "Deduplicated by resolution")
            try expectEqual(deduped.first?.pixelSubsampling, .yuv422, "Prefers 4:2:2 over 4:2:0 at equal FPS")

            let natUncompressed = UVCStreamValidator.naturalSelection(in: [nv12Mode, yuy2Mode], minFPS: 30)
            try expectEqual(natUncompressed?.formatIndex, yuy2Mode.formatIndex, "naturalSelection prefers 4:2:2 at equal resolution & FPS")

            // Effects-aware selection skips 4K when sub-4K >= 30fps modes exist, and suggests 1080p@60 alternative
            let mode4K = UVCStreamResolutionMode(
                formatIndex: 1,
                frameIndex: 1,
                codec: .mjpeg,
                width: 3840,
                height: 2160,
                defaultFPS: 30,
                supportedFPS: [30].map { UVCFrameRateOption(fps: $0) }
            )
            let mode1080 = UVCStreamResolutionMode(
                formatIndex: 1,
                frameIndex: 2,
                codec: .mjpeg,
                width: 1920,
                height: 1080,
                defaultFPS: 30,
                supportedFPS: [30, 60].map { UVCFrameRateOption(fps: $0) }
            )

            let mixedModes = [mode4K, mode1080]
            let natMixed = UVCStreamValidator.naturalSelection(in: mixedModes, minFPS: 30)
            try expectEqual(natMixed?.width, 3840, "naturalSelection still picks 4K")

            let effectsSafe = UVCStreamValidator.preferredEffectsSafeSelection(in: mixedModes, minFPS: 30)
            try expectEqual(effectsSafe?.width, 1920, "preferredEffectsSafeSelection skips 4K")
            try expectEqual(effectsSafe?.fps, 60, "preferredEffectsSafeSelection picks 1080p@60")

            if let sel4K = natMixed, let sel1080 = effectsSafe {
                let altFor4K = UVCStreamValidator.effectsCompatibleAlternative(for: sel4K, in: mixedModes, minFPS: 30)
                try expectEqual(altFor4K?.width, 1920, "4K mode offers 1080p@60 effects-compatible switch")
                try expectEqual(altFor4K?.fps, 60)

                let altFor1080 = UVCStreamValidator.effectsCompatibleAlternative(for: sel1080, in: mixedModes, minFPS: 30)
                try expect(altFor1080 == nil, "Sub-4K mode does not show 4K effects warning alternative")
            } else {
                throw TestFailure("Expected non-nil stream selections")
            }

            let only4K = UVCStreamValidator.preferredEffectsSafeSelection(in: [mode4K], minFPS: 30)
            try expectEqual(only4K?.width, 3840, "All-4K camera falls back to 4K cleanly")
        }

        print("---------------------------------------------------------------")
        print(" Summary: \(passed) passed, \(skipped) skipped, \(failed) failed")
        print("===============================================================")
        if failed > 0 {
            exit(1)
        }
    }
}
