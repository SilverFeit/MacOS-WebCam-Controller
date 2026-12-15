import Foundation
import Combine
import CUVCHardware

private final class CUVCHandleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var rawHandle: OpaquePointer?

    init(_ handle: OpaquePointer?) {
        self.rawHandle = handle
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rawHandle != nil
    }

    func withHandle<T>(_ body: (OpaquePointer) -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let h = rawHandle else { return nil }
        return body(h)
    }

    func close() {
        lock.lock()
        let h = rawHandle
        rawHandle = nil
        lock.unlock()
        if let h {
            cuvc_close_device(h)
        }
    }

    deinit {
        if let h = rawHandle {
            cuvc_close_device(h)
        }
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

private struct StreamProbeResult: Sendable {
    let streamModes: [UVCStreamResolutionMode]
    let defaultStream: UVCStreamSelection?
    let selectedStream: UVCStreamSelection?
    let liveHardwareStream: UVCStreamSelection?
    let isHardwareStreamingActive: Bool
    let streamStatusNote: String
}

private struct HardwareProbeSnapshot: Sendable {
    let autoExposureMode: AutoExposureModeState
    let autoExposurePriority: BooleanControlState
    let exposureTime: NumericRangeControlState
    let focusAuto: BooleanControlState
    let focusAbsolute: NumericRangeControlState
    let irisAbsolute: NumericRangeControlState
    let zoomAbsolute: NumericRangeControlState
    let rollAbsolute: NumericRangeControlState
    let scanningMode: BooleanControlState
    let privacy: BooleanControlState
    let panAbsolute: NumericRangeControlState
    let tiltAbsolute: NumericRangeControlState

    let backlightCompensation: NumericRangeControlState
    let brightness: NumericRangeControlState
    let contrast: NumericRangeControlState
    let contrastAuto: BooleanControlState
    let gain: NumericRangeControlState
    let powerLineFrequency: NumericRangeControlState
    let hue: NumericRangeControlState
    let hueAuto: BooleanControlState
    let saturation: NumericRangeControlState
    let sharpness: NumericRangeControlState
    let gamma: NumericRangeControlState
    let whiteBalanceAuto: BooleanControlState
    let whiteBalanceTemperature: NumericRangeControlState
    let digitalMultiplier: NumericRangeControlState

    let stream: StreamProbeResult
    let vendorProfile: VendorProfile?
    let vendorControls: [VendorXUControlState]
}

public struct ManualWriteTarget: Equatable, Sendable {
    public let id: String
    public let unit: UInt8
    public let selector: UInt8
    public let bytes: UInt8
    public let signed: Bool
    public let target: Int

    public init(id: String, unit: UInt8, selector: UInt8, bytes: UInt8, signed: Bool, target: Int) {
        self.id = id
        self.unit = unit
        self.selector = selector
        self.bytes = bytes
        self.signed = signed
        self.target = target
    }
}

public enum ManualWriteVerifier {
    /// Reads back manual hardware targets and retries mismatched writes until confirmed or `maxAttempts` is reached.
    /// Returns the number of targets verified equal to their desired value.
    @discardableResult
    public static func verifyAndRetrySync(
        targets: [ManualWriteTarget],
        maxAttempts: Int = 5,
        delayMicroseconds: useconds_t = 120_000,
        read: (ManualWriteTarget) -> Int?,
        write: (ManualWriteTarget) -> Bool
    ) -> Int {
        guard !targets.isEmpty else { return 0 }
        var remaining = targets.filter { read($0) != $0.target }
        var confirmed = targets.count - remaining.count
        if remaining.isEmpty { return confirmed }

        for _ in 0..<max(1, maxAttempts) {
            if delayMicroseconds > 0 {
                usleep(delayMicroseconds)
            }
            var stillPending: [ManualWriteTarget] = []
            for item in remaining {
                _ = write(item)
                if read(item) == item.target {
                    confirmed += 1
                } else {
                    stillPending.append(item)
                }
            }
            remaining = stillPending
            if remaining.isEmpty { break }
        }
        return confirmed
    }

    /// Asynchronously reads back manual hardware targets off the caller's critical path and retries until confirmed, cancelled, or `maxAttempts` is reached.
    @discardableResult
    public static func verifyAndRetryAsync(
        targets: [ManualWriteTarget],
        maxAttempts: Int = 5,
        delayNanoseconds: UInt64 = 120_000_000,
        shouldContinue: @Sendable () async -> Bool,
        read: @Sendable (ManualWriteTarget) -> Int?,
        write: @Sendable (ManualWriteTarget) -> Bool
    ) async -> Int {
        guard !targets.isEmpty else { return 0 }
        var remaining = targets.filter { read($0) != $0.target }
        var confirmed = targets.count - remaining.count
        if remaining.isEmpty { return confirmed }

        for _ in 0..<max(1, maxAttempts) {
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled, await shouldContinue() else {
                return confirmed
            }
            var stillPending: [ManualWriteTarget] = []
            for item in remaining {
                guard !Task.isCancelled, await shouldContinue() else {
                    return confirmed
                }
                _ = write(item)
                if read(item) == item.target {
                    confirmed += 1
                } else {
                    stillPending.append(item)
                }
            }
            remaining = stillPending
            if remaining.isEmpty { break }
        }
        return confirmed
    }
}

@MainActor
public final class UVCCameraDevice: ObservableObject, Identifiable {
    public nonisolated var id: String { identity.runtimeID }
    public let identity: CameraIdentity

    private let handleBox: CUVCHandleBox
    private nonisolated static let hardwareReadQueue = DispatchQueue(
        label: "com.webcamcontroller.uvc.hardware-read",
        qos: .userInitiated
    )
    private var localMutationCounter: UInt64 = 0
    private var presetConfirmTask: Task<Void, Never>?

    /// Timestamp of the last completed full hardware read (`refreshAllFromHardware` or `refreshAllFromHardwareAsync`).
    public private(set) var lastHardwareRefreshAt: Date?

    // MARK: - Basic Controls (Exposure)
    @Published public private(set) var autoExposureMode = AutoExposureModeState()
    @Published public private(set) var autoExposurePriority = BooleanControlState()
    @Published public private(set) var exposureTime = NumericRangeControlState()
    @Published public private(set) var gain = NumericRangeControlState()

    // MARK: - Basic Controls (Image Processing Unit)
    @Published public private(set) var brightness = NumericRangeControlState()
    @Published public private(set) var contrast = NumericRangeControlState()
    @Published public private(set) var contrastAuto = BooleanControlState()
    @Published public private(set) var hue = NumericRangeControlState()
    @Published public private(set) var hueAuto = BooleanControlState()
    @Published public private(set) var saturation = NumericRangeControlState()
    @Published public private(set) var sharpness = NumericRangeControlState()
    @Published public private(set) var gamma = NumericRangeControlState()

    // MARK: - Basic Controls (White Balance)
    @Published public private(set) var whiteBalanceAuto = BooleanControlState()
    @Published public private(set) var whiteBalanceTemperature = NumericRangeControlState()

    // MARK: - Advanced Controls (Anti-flicker, Backlight, Focus, PTZ, Optics)
    @Published public private(set) var powerLineFrequency = NumericRangeControlState()
    @Published public private(set) var backlightCompensation = NumericRangeControlState()
    @Published public private(set) var focusAuto = BooleanControlState()
    @Published public private(set) var focusAbsolute = NumericRangeControlState()
    @Published public private(set) var zoomAbsolute = NumericRangeControlState()
    @Published public private(set) var digitalMultiplier = NumericRangeControlState()
    @Published public private(set) var panAbsolute = NumericRangeControlState()
    @Published public private(set) var tiltAbsolute = NumericRangeControlState()
    @Published public private(set) var irisAbsolute = NumericRangeControlState()
    @Published public private(set) var rollAbsolute = NumericRangeControlState()
    @Published public private(set) var scanningMode = BooleanControlState()
    @Published public private(set) var privacy = BooleanControlState()

    // MARK: - Advanced Controls (UVC VideoStreaming Resolutions & Compatible FPS)
    @Published public private(set) var streamModes: [UVCStreamResolutionMode] = []
    @Published public private(set) var defaultStream: UVCStreamSelection?
    @Published public private(set) var selectedStream: UVCStreamSelection?
    @Published public private(set) var liveHardwareStream: UVCStreamSelection?
    @Published public private(set) var isHardwareStreamingActive: Bool = false
    @Published public private(set) var streamStatusNote: String = ""

    // MARK: - Vendor Extension Unit (XU) Controls
    public private(set) var vendorProfile: VendorProfile?
    @Published public private(set) var vendorControls: [VendorXUControlState] = []

    /// Desired user-configured state for Anti-Reset Hardware Lock
    public private(set) var lockedTargetSnapshot = CameraSettingsSnapshot()

    public var isConnected: Bool { handleBox.isOpen }

    private var ctUnit: UInt8 { Self.ctUnit(for: identity) }
    private var puUnit: UInt8 { Self.puUnit(for: identity) }

    private nonisolated static func ctUnit(for identity: CameraIdentity) -> UInt8 {
        UInt8(clamping: max(0, identity.cameraTerminalId))
    }

    private nonisolated static func puUnit(for identity: CameraIdentity) -> UInt8 {
        UInt8(clamping: max(0, identity.processingUnitId))
    }

    public init?(cInfo: CUVCDeviceInfo) {
        let ident = CameraIdentity(cInfo: cInfo)
        guard let opened = cuvc_open_device(ident.locationId, ident.vendorId, ident.productId) else {
            return nil
        }
        self.identity = ident
        self.handleBox = CUVCHandleBox(opened)
        refreshAllFromHardware(syncLockedTarget: true)
    }

    private init(showcaseIdentity: CameraIdentity) {
        self.identity = showcaseIdentity
        self.handleBox = CUVCHandleBox(nil)
    }

    /// Deterministic offline UVC capability profile used exclusively by `--render-docs-assets`
    /// so UI screenshots can be regenerated cleanly even when no physical camera is attached.
    public static func makeDocumentationShowcaseDevice() -> UVCCameraDevice {
        let ident = CameraIdentity(
            vendorId: 0x041e,
            productId: 0x40a3,
            locationId: 0x00110000,
            firmwareBCD: 0x0214,
            uvcVersionBCD: 0x0150,
            videoControlInterfaceNumber: 0,
            cameraTerminalId: 1,
            processingUnitId: 2,
            productName: "Pro UVC 2K Studio Webcam",
            vendorName: "USB Video Class Hardware",
            serialNumber: "UVC-2K-001"
        )
        let dev = UVCCameraDevice(showcaseIdentity: ident)

        dev.autoExposureMode = AutoExposureModeState(
            isSupported: true,
            canSet: true,
            supportedBitmask: 15,
            defaultMode: .aperturePriority,
            current: .manual
        )
        dev.autoExposurePriority = BooleanControlState(isSupported: true, canSet: true, defaultValue: true, current: false)
        dev.exposureTime = NumericRangeControlState(isSupported: true, canSet: true, minimum: 1, maximum: 2500, step: 1, defaultValue: 156, current: 166)
        dev.gain = NumericRangeControlState(isSupported: true, canSet: true, minimum: 0, maximum: 100, step: 1, defaultValue: 0, current: 18)

        dev.brightness = NumericRangeControlState(isSupported: true, canSet: true, minimum: -64, maximum: 64, step: 1, defaultValue: 0, current: 8)
        dev.contrast = NumericRangeControlState(isSupported: true, canSet: true, minimum: 0, maximum: 100, step: 1, defaultValue: 50, current: 58)
        dev.hue = NumericRangeControlState(isSupported: true, canSet: true, minimum: -40, maximum: 40, step: 1, defaultValue: 0, current: 0)
        dev.saturation = NumericRangeControlState(isSupported: true, canSet: true, minimum: 0, maximum: 128, step: 1, defaultValue: 64, current: 72)
        dev.sharpness = NumericRangeControlState(isSupported: true, canSet: true, minimum: 0, maximum: 10, step: 1, defaultValue: 4, current: 5)
        dev.gamma = NumericRangeControlState(isSupported: true, canSet: true, minimum: 72, maximum: 300, step: 1, defaultValue: 100, current: 100)

        dev.whiteBalanceAuto = BooleanControlState(isSupported: true, canSet: true, defaultValue: true, current: false)
        dev.whiteBalanceTemperature = NumericRangeControlState(isSupported: true, canSet: true, minimum: 2800, maximum: 6500, step: 10, defaultValue: 4600, current: 4450)

        dev.powerLineFrequency = NumericRangeControlState(isSupported: true, canSet: true, minimum: 0, maximum: 3, step: 1, defaultValue: 1, current: 2)
        dev.backlightCompensation = NumericRangeControlState(isSupported: true, canSet: true, minimum: 0, maximum: 8, step: 1, defaultValue: 0, current: 4)
        dev.focusAuto = BooleanControlState(isSupported: true, canSet: true, defaultValue: true, current: false)
        dev.focusAbsolute = NumericRangeControlState(isSupported: true, canSet: true, minimum: 0, maximum: 250, step: 5, defaultValue: 100, current: 85)
        dev.zoomAbsolute = NumericRangeControlState(isSupported: true, canSet: true, minimum: 100, maximum: 400, step: 10, defaultValue: 100, current: 130)
        dev.panAbsolute = NumericRangeControlState(isSupported: true, canSet: true, minimum: -36000, maximum: 36000, step: 3600, defaultValue: 0, current: 7200)
        dev.tiltAbsolute = NumericRangeControlState(isSupported: true, canSet: true, minimum: -36000, maximum: 36000, step: 3600, defaultValue: 0, current: -3600)

        let modes: [UVCStreamResolutionMode] = [
            UVCStreamResolutionMode(
                formatIndex: 1,
                frameIndex: 2,
                codec: .mjpeg,
                width: 2560,
                height: 1440,
                defaultFPS: 30,
                supportedFPS: [10, 15, 24, 30].map { UVCFrameRateOption(fps: $0) }
            ),
            UVCStreamResolutionMode(
                formatIndex: 1,
                frameIndex: 1,
                codec: .mjpeg,
                width: 1920,
                height: 1080,
                defaultFPS: 30,
                supportedFPS: [10, 15, 24, 30, 60].map { UVCFrameRateOption(fps: $0) }
            ),
            UVCStreamResolutionMode(
                formatIndex: 1,
                frameIndex: 3,
                codec: .mjpeg,
                width: 1280,
                height: 720,
                defaultFPS: 30,
                supportedFPS: [15, 24, 30, 60].map { UVCFrameRateOption(fps: $0) }
            ),
            UVCStreamResolutionMode(
                formatIndex: 2,
                frameIndex: 1,
                codec: .uncompressed,
                width: 2560,
                height: 1440,
                defaultFPS: 5,
                supportedFPS: [5, 10].map { UVCFrameRateOption(fps: $0) }
            )
        ]
        dev.streamModes = modes
        dev.defaultStream = UVCStreamValidator.defaultSelection(in: modes)
        dev.selectedStream = UVCStreamValidator.validateSelection(
            modes: modes,
            desiredCodec: .mjpeg,
            desiredWidth: 2560,
            desiredHeight: 1440,
            desiredFPS: 30
        )
        dev.liveHardwareStream = dev.selectedStream
        dev.isHardwareStreamingActive = true
        dev.streamStatusNote = "Active USB stream: 2560×1440 @ 30 fps (MJPEG)"
        dev.lockedTargetSnapshot = dev.captureSnapshot()
        return dev
    }

    public func disconnect() {
        presetConfirmTask?.cancel()
        presetConfirmTask = nil
        handleBox.close()
    }

    /// Returns `true` when the last completed full hardware read is within `maxAge` seconds of `now`.
    /// Non-positive `maxAge` or a future timestamp (e.g. clock jump backwards) is treated as stale (`false`).
    public func isHardwareStateFresh(within maxAge: TimeInterval, now: Date = Date()) -> Bool {
        guard maxAge > 0, let last = lastHardwareRefreshAt else { return false }
        let age = now.timeIntervalSince(last)
        return age >= 0 && age <= maxAge
    }

    /// Updates or clears the recorded hardware refresh timestamp (primarily for deterministic testing).
    public func markHardwareRefreshed(at date: Date? = Date()) {
        lastHardwareRefreshAt = date
    }

    public func copyRawConfigurationDescriptor() -> [UInt8]? {
        handleBox.withHandle { h -> [UInt8]? in
            var buf = [UInt8](repeating: 0, count: 8192)
            var outLen: UInt32 = 0
            if cuvc_copy_config_descriptor(h, &buf, UInt32(buf.count), &outLen), outLen > 0 {
                return Array(buf.prefix(Int(outLen)))
            }
            if outLen > UInt32(buf.count), outLen <= 65536 {
                buf = [UInt8](repeating: 0, count: Int(outLen))
                if cuvc_copy_config_descriptor(h, &buf, UInt32(buf.count), &outLen), outLen > 0 {
                    return Array(buf.prefix(Int(outLen)))
                }
            }
            return nil
        } ?? nil
    }

    public var lastHardwareErrorDescription: String? {
        guard let code = handleBox.withHandle({ cuvc_get_last_error($0) }), code != 0 else {
            return nil
        }
        return DiagnosticsLogger.ioReturnDescription(code)
    }

    // MARK: - Full Hardware Introspection

    public func refreshAllFromHardware(syncLockedTarget: Bool = false) {
        guard handleBox.isOpen else { return }
        guard let snapshot = Self.readHardwareSnapshot(
            handleBox: handleBox,
            identity: identity,
            existingStreamModes: streamModes,
            existingDefaultStream: defaultStream,
            existingSelectedStream: selectedStream,
            existingStatusNote: streamStatusNote,
            syncLockedTarget: syncLockedTarget,
            isCancelled: { false }
        ) else {
            return
        }
        applyHardwareProbeSnapshot(snapshot, syncLockedTarget: syncLockedTarget)
    }

    /// Reads all UVC hardware registers off the main thread on a dedicated serial I/O queue,
    /// then applies the snapshot atomically on `@MainActor`.
    /// Returns `true` if a fresh snapshot was applied; `false` if disconnected, cancelled,
    /// or superseded by a local write made while the background read was in flight.
    @discardableResult
    public func refreshAllFromHardwareAsync(syncLockedTarget: Bool = false) async -> Bool {
        guard handleBox.isOpen else { return false }
        let box = handleBox
        let ident = identity
        let existingModes = streamModes
        let existingDefault = defaultStream
        let existingSelected = selectedStream
        let existingNote = streamStatusNote
        let startMutation = localMutationCounter
        let cancelFlag = CancellationFlag()

        let snapshot: HardwareProbeSnapshot? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.hardwareReadQueue.async {
                    if cancelFlag.isCancelled || !box.isOpen {
                        continuation.resume(returning: nil)
                        return
                    }
                    let result = Self.readHardwareSnapshot(
                        handleBox: box,
                        identity: ident,
                        existingStreamModes: existingModes,
                        existingDefaultStream: existingDefault,
                        existingSelectedStream: existingSelected,
                        existingStatusNote: existingNote,
                        syncLockedTarget: syncLockedTarget,
                        isCancelled: { cancelFlag.isCancelled }
                    )
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }

        guard !Task.isCancelled, !cancelFlag.isCancelled, handleBox.isOpen, let snapshot else {
            return false
        }
        guard localMutationCounter == startMutation else {
            return false
        }
        applyHardwareProbeSnapshot(snapshot, syncLockedTarget: syncLockedTarget)
        return true
    }

    private func applyHardwareProbeSnapshot(
        _ snapshot: HardwareProbeSnapshot,
        syncLockedTarget: Bool,
        refreshedAt: Date = Date()
    ) {
        autoExposureMode = snapshot.autoExposureMode
        autoExposurePriority = snapshot.autoExposurePriority
        exposureTime = snapshot.exposureTime
        focusAuto = snapshot.focusAuto
        focusAbsolute = snapshot.focusAbsolute
        irisAbsolute = snapshot.irisAbsolute
        zoomAbsolute = snapshot.zoomAbsolute
        rollAbsolute = snapshot.rollAbsolute
        scanningMode = snapshot.scanningMode
        privacy = snapshot.privacy
        panAbsolute = snapshot.panAbsolute
        tiltAbsolute = snapshot.tiltAbsolute

        backlightCompensation = snapshot.backlightCompensation
        brightness = snapshot.brightness
        contrast = snapshot.contrast
        contrastAuto = snapshot.contrastAuto
        gain = snapshot.gain
        powerLineFrequency = snapshot.powerLineFrequency
        hue = snapshot.hue
        hueAuto = snapshot.hueAuto
        saturation = snapshot.saturation
        sharpness = snapshot.sharpness
        gamma = snapshot.gamma
        whiteBalanceAuto = snapshot.whiteBalanceAuto
        whiteBalanceTemperature = snapshot.whiteBalanceTemperature
        digitalMultiplier = snapshot.digitalMultiplier

        streamModes = snapshot.stream.streamModes
        defaultStream = snapshot.stream.defaultStream
        selectedStream = snapshot.stream.selectedStream
        liveHardwareStream = snapshot.stream.liveHardwareStream
        isHardwareStreamingActive = snapshot.stream.isHardwareStreamingActive
        streamStatusNote = snapshot.stream.streamStatusNote

        vendorProfile = snapshot.vendorProfile
        vendorControls = snapshot.vendorControls

        lastHardwareRefreshAt = refreshedAt

        if syncLockedTarget {
            lockedTargetSnapshot = captureSnapshot()
        }
    }

    private nonisolated static func readHardwareSnapshot(
        handleBox: CUVCHandleBox,
        identity: CameraIdentity,
        existingStreamModes: [UVCStreamResolutionMode],
        existingDefaultStream: UVCStreamSelection?,
        existingSelectedStream: UVCStreamSelection?,
        existingStatusNote: String,
        syncLockedTarget: Bool,
        isCancelled: () -> Bool
    ) -> HardwareProbeSnapshot? {
        func shouldAbort() -> Bool {
            isCancelled() || !handleBox.isOpen
        }

        let ct = ctUnit(for: identity)
        let pu = puUnit(for: identity)

        if shouldAbort() { return nil }
        let autoExposureMode = probeAutoExposureMode(handleBox: handleBox, ctUnit: ct)
        if shouldAbort() { return nil }
        let autoExposurePriority = probeBoolControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_AE_PRIORITY_CONTROL.rawValue))
        if shouldAbort() { return nil }
        let exposureTime = probeIntControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_EXPOSURE_TIME_ABSOLUTE_CONTROL.rawValue), bytes: 4, signed: false)
        if shouldAbort() { return nil }
        let focusAuto = probeBoolControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_FOCUS_AUTO_CONTROL.rawValue))
        if shouldAbort() { return nil }
        let focusAbsolute = probeIntControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_FOCUS_ABSOLUTE_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let irisAbsolute = probeIntControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_IRIS_ABSOLUTE_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let zoomAbsolute = probeIntControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_ZOOM_ABSOLUTE_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let rollAbsolute = probeIntControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_ROLL_ABSOLUTE_CONTROL.rawValue), bytes: 2, signed: true)
        if shouldAbort() { return nil }
        let scanningMode = probeBoolControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_SCANNING_MODE_CONTROL.rawValue))
        if shouldAbort() { return nil }
        let privacy = probeBoolControl(handleBox: handleBox, unit: ct, selector: UInt8(CUVC_CT_PRIVACY_CONTROL.rawValue))
        if shouldAbort() { return nil }
        let (panAbsolute, tiltAbsolute) = probePanTiltControl(handleBox: handleBox, ctUnit: ct)

        if shouldAbort() { return nil }
        let backlightCompensation = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_BACKLIGHT_COMPENSATION_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let brightness = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_BRIGHTNESS_CONTROL.rawValue), bytes: 2, signed: true)
        if shouldAbort() { return nil }
        let contrast = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_CONTRAST_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let contrastAuto = probeBoolControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_CONTRAST_AUTO_CONTROL.rawValue))
        if shouldAbort() { return nil }
        let gain = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_GAIN_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let powerLineFrequency = probePowerLineFrequency(handleBox: handleBox, puUnit: pu, identity: identity)
        if shouldAbort() { return nil }
        let hue = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_HUE_CONTROL.rawValue), bytes: 2, signed: true)
        if shouldAbort() { return nil }
        let hueAuto = probeBoolControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_HUE_AUTO_CONTROL.rawValue))
        if shouldAbort() { return nil }
        let saturation = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_SATURATION_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let sharpness = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_SHARPNESS_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let gamma = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_GAMMA_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let whiteBalanceAuto = probeBoolControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_WHITE_BALANCE_TEMPERATURE_AUTO_CONTROL.rawValue))
        if shouldAbort() { return nil }
        let whiteBalanceTemperature = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_WHITE_BALANCE_TEMPERATURE_CONTROL.rawValue), bytes: 2, signed: false)
        if shouldAbort() { return nil }
        let digitalMultiplier = probeIntControl(handleBox: handleBox, unit: pu, selector: UInt8(CUVC_PU_DIGITAL_MULTIPLIER_CONTROL.rawValue), bytes: 2, signed: false)

        if shouldAbort() { return nil }
        let stream: StreamProbeResult
        if syncLockedTarget || existingStreamModes.isEmpty {
            stream = probeStreamModesSnapshot(
                handleBox: handleBox,
                existingSelectedStream: existingSelectedStream,
                existingStatusNote: existingStatusNote,
                preserveUserSelection: !syncLockedTarget
            )
        } else {
            stream = probeActiveStreamSnapshot(
                handleBox: handleBox,
                streamModes: existingStreamModes,
                defaultStream: existingDefaultStream,
                existingSelectedStream: existingSelectedStream,
                existingStatusNote: existingStatusNote,
                preserveUserSelection: true
            )
        }

        if shouldAbort() { return nil }
        let (vendorProfile, vendorControls) = probeVendorControlsSnapshot(
            handleBox: handleBox,
            identity: identity,
            isCancelled: isCancelled
        )
        if shouldAbort() { return nil }

        return HardwareProbeSnapshot(
            autoExposureMode: autoExposureMode,
            autoExposurePriority: autoExposurePriority,
            exposureTime: exposureTime,
            focusAuto: focusAuto,
            focusAbsolute: focusAbsolute,
            irisAbsolute: irisAbsolute,
            zoomAbsolute: zoomAbsolute,
            rollAbsolute: rollAbsolute,
            scanningMode: scanningMode,
            privacy: privacy,
            panAbsolute: panAbsolute,
            tiltAbsolute: tiltAbsolute,
            backlightCompensation: backlightCompensation,
            brightness: brightness,
            contrast: contrast,
            contrastAuto: contrastAuto,
            gain: gain,
            powerLineFrequency: powerLineFrequency,
            hue: hue,
            hueAuto: hueAuto,
            saturation: saturation,
            sharpness: sharpness,
            gamma: gamma,
            whiteBalanceAuto: whiteBalanceAuto,
            whiteBalanceTemperature: whiteBalanceTemperature,
            digitalMultiplier: digitalMultiplier,
            stream: stream,
            vendorProfile: vendorProfile,
            vendorControls: vendorControls
        )
    }

    // MARK: - VideoStreaming Resolution & FPS Introspection / Negotiation

    public var availableStreamCodecs: [UVCVideoCodec] {
        UVCStreamValidator.availableCodecs(in: streamModes)
    }

    public var currentStreamResolutions: [UVCStreamResolutionMode] {
        let codec = selectedStream?.codec ?? availableStreamCodecs.first ?? .mjpeg
        return UVCStreamValidator.resolutions(for: codec, in: streamModes)
    }

    public var currentStreamMode: UVCStreamResolutionMode? {
        guard let sel = selectedStream else { return currentStreamResolutions.first }
        return currentStreamResolutions.first(where: {
            $0.width == sel.width && $0.height == sel.height
        }) ?? currentStreamResolutions.first
    }

    public var availableFPSTiers: [Int] {
        UVCStreamValidator.allFPSTiers(in: streamModes)
    }

    public var isStreamModifiedFromDefault: Bool {
        guard let sel = selectedStream, let def = defaultStream else { return false }
        return sel != def
    }

    public var effectsCompatibleStreamAlternative: UVCStreamSelection? {
        guard let sel = selectedStream else { return nil }
        return UVCStreamValidator.effectsCompatibleAlternative(for: sel, in: streamModes, minFPS: 30)
    }

    public func probeStreamModes(preserveUserSelection: Bool = false) {
        let result = Self.probeStreamModesSnapshot(
            handleBox: handleBox,
            existingSelectedStream: selectedStream,
            existingStatusNote: streamStatusNote,
            preserveUserSelection: preserveUserSelection
        )
        streamModes = result.streamModes
        defaultStream = result.defaultStream
        selectedStream = result.selectedStream
        liveHardwareStream = result.liveHardwareStream
        isHardwareStreamingActive = result.isHardwareStreamingActive
        streamStatusNote = result.streamStatusNote
    }

    public func refreshActiveStreamState(preserveUserSelection: Bool = false) {
        guard handleBox.isOpen, !streamModes.isEmpty else { return }
        let result = Self.probeActiveStreamSnapshot(
            handleBox: handleBox,
            streamModes: streamModes,
            defaultStream: defaultStream,
            existingSelectedStream: selectedStream,
            existingStatusNote: streamStatusNote,
            preserveUserSelection: preserveUserSelection
        )
        selectedStream = result.selectedStream
        liveHardwareStream = result.liveHardwareStream
        isHardwareStreamingActive = result.isHardwareStreamingActive
        streamStatusNote = result.streamStatusNote
    }

    private nonisolated static func probeStreamModesSnapshot(
        handleBox: CUVCHandleBox,
        existingSelectedStream: UVCStreamSelection?,
        existingStatusNote: String,
        preserveUserSelection: Bool
    ) -> StreamProbeResult {
        guard let parsed = handleBox.withHandle({ h -> [UVCStreamResolutionMode] in
            var rawModes = Array(repeating: CUVCStreamMode(), count: Int(CUVC_MAX_STREAM_MODES))
            let count = Int(cuvc_enumerate_stream_modes(h, &rawModes, Int32(CUVC_MAX_STREAM_MODES)))
            var list: [UVCStreamResolutionMode] = []
            if count > 0 {
                for idx in 0..<min(count, rawModes.count) {
                    if let m = UVCStreamResolutionMode(cMode: rawModes[idx]) {
                        list.append(m)
                    }
                }
            }
            return list
        }) else {
            return StreamProbeResult(
                streamModes: [],
                defaultStream: nil,
                selectedStream: nil,
                liveHardwareStream: nil,
                isHardwareStreamingActive: false,
                streamStatusNote: existingStatusNote
            )
        }

        let defStream = UVCStreamValidator.defaultSelection(in: parsed)
        if parsed.isEmpty {
            return StreamProbeResult(
                streamModes: parsed,
                defaultStream: defStream,
                selectedStream: nil,
                liveHardwareStream: nil,
                isHardwareStreamingActive: false,
                streamStatusNote: existingStatusNote
            )
        }
        return probeActiveStreamSnapshot(
            handleBox: handleBox,
            streamModes: parsed,
            defaultStream: defStream,
            existingSelectedStream: existingSelectedStream,
            existingStatusNote: existingStatusNote,
            preserveUserSelection: preserveUserSelection
        )
    }

    private nonisolated static func probeActiveStreamSnapshot(
        handleBox: CUVCHandleBox,
        streamModes: [UVCStreamResolutionMode],
        defaultStream: UVCStreamSelection?,
        existingSelectedStream: UVCStreamSelection?,
        existingStatusNote: String,
        preserveUserSelection: Bool
    ) -> StreamProbeResult {
        let vsIfc = existingSelectedStream?.vsInterfaceNumber ?? streamModes.first?.vsInterfaceNumber ?? 1
        let activeResult = handleBox.withHandle { h -> (Bool, CUVCActiveStreamState) in
            var active = CUVCActiveStreamState()
            let ok = cuvc_get_active_stream_state(h, vsIfc, &active)
            return (ok, active)
        }

        let isActive: Bool
        let liveStream: UVCStreamSelection?
        if let (ok, active) = activeResult, ok, active.isValid {
            isActive = active.alternateSetting > 0
            liveStream = UVCStreamValidator.selectionFromHardwareState(active, in: streamModes)
        } else {
            isActive = false
            liveStream = nil
        }

        let resolvedSelected: UVCStreamSelection?
        if preserveUserSelection, let existing = existingSelectedStream,
           let revalidated = UVCStreamValidator.validateSelection(
               modes: streamModes,
               desiredCodec: existing.codec,
               desiredWidth: existing.width,
               desiredHeight: existing.height,
               desiredFPS: existing.fps
           ) {
            resolvedSelected = revalidated
        } else {
            resolvedSelected = liveStream ?? defaultStream
        }

        let note: String
        if let live = liveStream {
            if isActive {
                note = "Active USB stream: \(live.detailedSummary)"
            } else {
                note = "Hardware USB mode: \(live.detailedSummary)"
            }
        } else if let def = defaultStream {
            note = "Default USB mode: \(def.detailedSummary)"
        } else {
            note = existingStatusNote
        }

        return StreamProbeResult(
            streamModes: streamModes,
            defaultStream: defaultStream,
            selectedStream: resolvedSelected,
            liveHardwareStream: liveStream,
            isHardwareStreamingActive: isActive,
            streamStatusNote: note
        )
    }

    @discardableResult
    public func selectStreamCodec(_ codec: UVCVideoCodec) -> Bool {
        let base = selectedStream ?? defaultStream
        let w = base?.width ?? 1920
        let h = base?.height ?? 1080
        let fps = base?.fps ?? 30
        guard let validated = UVCStreamValidator.validateSelection(
            modes: streamModes,
            desiredCodec: codec,
            desiredWidth: w,
            desiredHeight: h,
            desiredFPS: fps
        ) else {
            return false
        }
        return applyStreamSelection(validated)
    }

    @discardableResult
    public func selectStreamResolution(width: Int, height: Int) -> Bool {
        let base = selectedStream ?? defaultStream
        let codec = base?.codec ?? availableStreamCodecs.first ?? .mjpeg
        let fps = base?.fps ?? 30
        guard let validated = UVCStreamValidator.validateSelection(
            modes: streamModes,
            desiredCodec: codec,
            desiredWidth: width,
            desiredHeight: height,
            desiredFPS: fps
        ) else {
            return false
        }
        return applyStreamSelection(validated)
    }

    @discardableResult
    public func selectStreamFPS(_ fps: Int) -> Bool {
        let base = selectedStream ?? defaultStream
        guard let current = base,
              let validated = UVCStreamValidator.validateSelection(
                  modes: streamModes,
                  desiredCodec: current.codec,
                  desiredWidth: current.width,
                  desiredHeight: current.height,
                  desiredFPS: fps
              ) else {
            return false
        }
        return applyStreamSelection(validated)
    }

    @discardableResult
    public func resetStreamToDefault() -> Bool {
        guard let def = defaultStream else { return false }
        return applyStreamSelection(def)
    }

    @discardableResult
    public func applyStreamSelection(_ selection: UVCStreamSelection) -> Bool {
        guard handleBox.isOpen, !streamModes.isEmpty else { return false }
        guard let validated = UVCStreamValidator.validateSelection(
            modes: streamModes,
            desiredCodec: selection.codec,
            desiredWidth: selection.width,
            desiredHeight: selection.height,
            desiredFPS: selection.fps
        ) else {
            return false
        }

        let outcome: (
            ok: Bool,
            hostPipeLockedDifferentFrame: Bool,
            negotiated: CUVCActiveStreamState,
            liveStreamOverride: UVCStreamSelection?
        )? = handleBox.withHandle { h in
            var currentActive = CUVCActiveStreamState()
            _ = cuvc_get_active_stream_state(h, validated.vsInterfaceNumber, &currentActive)

            let hostPipeLockedDifferentFrame =
                currentActive.isValid &&
                currentActive.alternateSetting > 0 &&
                (currentActive.formatIndex != validated.formatIndex || currentActive.frameIndex != validated.frameIndex)

            var negotiated = CUVCActiveStreamState()
            if !hostPipeLockedDifferentFrame {
                let ok = cuvc_negotiate_stream_state(
                    h,
                    validated.vsInterfaceNumber,
                    validated.formatIndex,
                    validated.frameIndex,
                    validated.interval100ns,
                    true,
                    &negotiated
                )
                return (ok, false, negotiated, nil)
            } else {
                // Host app (e.g. Photo Booth / Zoom) holds an active isochronous pipe locked to another frame size:
                // 1) Stage requested format + resolution + FPS via VS_PROBE_CONTROL without overflowing host buffer
                let probeOk = cuvc_negotiate_stream_state(
                    h,
                    validated.vsInterfaceNumber,
                    validated.formatIndex,
                    validated.frameIndex,
                    validated.interval100ns,
                    false,
                    &negotiated
                )
                guard probeOk else { return (false, true, negotiated, nil) }

                // 2) If the active host resolution also supports the chosen FPS, commit the FPS live on the active frame!
                var liveOverride: UVCStreamSelection? = nil
                if let activeMode = streamModes.first(where: {
                    $0.vsInterfaceNumber == validated.vsInterfaceNumber &&
                    $0.formatIndex == currentActive.formatIndex &&
                    $0.frameIndex == currentActive.frameIndex
                }), let compatibleOpt = activeMode.option(forFPS: validated.fps) {
                    var liveCommit = CUVCActiveStreamState()
                    if cuvc_negotiate_stream_state(
                        h,
                        validated.vsInterfaceNumber,
                        currentActive.formatIndex,
                        currentActive.frameIndex,
                        compatibleOpt.interval100ns,
                        true,
                        &liveCommit
                    ) {
                        liveOverride = UVCStreamSelection(mode: activeMode, option: compatibleOpt)
                    }
                }
                return (true, true, negotiated, liveOverride)
            }
        }

        guard let outcome, outcome.ok else { return false }

        if !outcome.hostPipeLockedDifferentFrame {
            selectedStream = validated
            liveHardwareStream = validated
            isHardwareStreamingActive = outcome.negotiated.alternateSetting > 0
            if isHardwareStreamingActive {
                streamStatusNote = "Live USB stream updated: \(validated.detailedSummary)"
            } else {
                streamStatusNote = "Committed to USB hardware: \(validated.detailedSummary)"
            }
        } else {
            if let liveOverride = outcome.liveStreamOverride {
                liveHardwareStream = liveOverride
            }
            selectedStream = validated
            isHardwareStreamingActive = true
            let liveDesc = liveHardwareStream?.compactSummary ?? "active frame"
            streamStatusNote = "Host app locked \(liveDesc) · Staged \(validated.detailedSummary) on USB Probe"
        }

        localMutationCounter &+= 1
        lockedTargetSnapshot.streamCodec = validated.codec.rawValue
        lockedTargetSnapshot.streamWidth = validated.width
        lockedTargetSnapshot.streamHeight = validated.height
        lockedTargetSnapshot.streamFPS = validated.fps
        return true
    }

    // MARK: - Low-Level Probing Helpers

    private nonisolated static func probeAutoExposureMode(
        handleBox: CUVCHandleBox,
        ctUnit: UInt8
    ) -> AutoExposureModeState {
        handleBox.withHandle { h in
            let sel = UInt8(CUVC_CT_AE_MODE_CONTROL.rawValue)
            var info: UInt8 = 0
            guard cuvc_get_info(h, ctUnit, sel, &info), info != 0 else {
                return AutoExposureModeState()
            }

            let canSet = (info & UInt8(CUVC_INFO_SUPPORTS_SET.rawValue)) != 0
            var resMask: Int64 = 0
            if !cuvc_get_int(h, UInt8(CUVC_REQ_GET_RES.rawValue), ctUnit, sel, 1, false, &resMask) {
                _ = cuvc_get_int(h, UInt8(CUVC_REQ_GET_MAX.rawValue), ctUnit, sel, 1, false, &resMask)
            }

            var defRaw: Int64 = Int64(AutoExposureMode.aperturePriority.rawValue)
            _ = cuvc_get_int(h, UInt8(CUVC_REQ_GET_DEF.rawValue), ctUnit, sel, 1, false, &defRaw)

            var curRaw: Int64 = defRaw
            _ = cuvc_get_int(h, UInt8(CUVC_REQ_GET_CUR.rawValue), ctUnit, sel, 1, false, &curRaw)

            let supported = AutoExposureMode.supportedModes(fromBitmask: Int(resMask))
            let defMode = AutoExposureMode(rawValue: Int(defRaw)) ?? supported.first ?? .aperturePriority
            let curMode = AutoExposureMode(rawValue: Int(curRaw)) ?? defMode

            return AutoExposureModeState(
                isSupported: true,
                canSet: canSet,
                supportedBitmask: Int(resMask),
                defaultMode: defMode,
                current: curMode
            )
        } ?? AutoExposureModeState()
    }

    private nonisolated static func probePowerLineFrequency(
        handleBox: CUVCHandleBox,
        puUnit: UInt8,
        identity: CameraIdentity
    ) -> NumericRangeControlState {
        var state = probeIntControl(
            handleBox: handleBox,
            unit: puUnit,
            selector: UInt8(CUVC_PU_POWER_LINE_FREQUENCY_CONTROL.rawValue),
            bytes: 1,
            signed: false
        )
        if state.isSupported && state.maximum <= state.minimum {
            state.minimum = 0
            state.maximum = 2
            state.step = 1
        }
        // "Auto" anti-flicker (value 3) was introduced in UVC 1.5; UVC 1.0/1.1 cameras often stall
        // Endpoint 0 if sent 3 even when GET_MAX reports 3.
        if state.isSupported && identity.uvcVersionBCD > 0 && identity.uvcVersionBCD < 0x0150 {
            state.maximum = min(state.maximum, 2)
        }
        return state
    }

    private nonisolated static func probeBoolControl(
        handleBox: CUVCHandleBox,
        unit: UInt8,
        selector: UInt8
    ) -> BooleanControlState {
        handleBox.withHandle { h in
            var info: UInt8 = 0
            guard cuvc_get_info(h, unit, selector, &info), info != 0 else {
                return BooleanControlState()
            }
            let canSet = (info & UInt8(CUVC_INFO_SUPPORTS_SET.rawValue)) != 0
            var defVal: Int64 = 0
            let hasDef = cuvc_get_int(h, UInt8(CUVC_REQ_GET_DEF.rawValue), unit, selector, 1, false, &defVal)
            var curVal: Int64 = hasDef ? defVal : 0
            let hasCur = cuvc_get_int(h, UInt8(CUVC_REQ_GET_CUR.rawValue), unit, selector, 1, false, &curVal)
            if !hasCur && !hasDef {
                return BooleanControlState()
            }
            return BooleanControlState(
                isSupported: true,
                canSet: canSet,
                defaultValue: defVal != 0,
                current: curVal != 0
            )
        } ?? BooleanControlState()
    }

    private nonisolated static func probeIntControl(
        handleBox: CUVCHandleBox,
        unit: UInt8,
        selector: UInt8,
        bytes: UInt8,
        signed: Bool
    ) -> NumericRangeControlState {
        handleBox.withHandle { h in
            var info: UInt8 = 0
            guard cuvc_get_info(h, unit, selector, &info), info != 0 else {
                return NumericRangeControlState()
            }

            let canSet = (info & UInt8(CUVC_INFO_SUPPORTS_SET.rawValue)) != 0
            var minVal: Int64 = 0
            var maxVal: Int64 = 0
            let hasMin = cuvc_get_int(h, UInt8(CUVC_REQ_GET_MIN.rawValue), unit, selector, bytes, signed, &minVal)
            let hasMax = cuvc_get_int(h, UInt8(CUVC_REQ_GET_MAX.rawValue), unit, selector, bytes, signed, &maxVal)

            var stepVal: Int64 = 1
            if !cuvc_get_int(h, UInt8(CUVC_REQ_GET_RES.rawValue), unit, selector, bytes, signed, &stepVal) || stepVal <= 0 {
                stepVal = 1
            }

            var defVal: Int64 = hasMin ? minVal : 0
            _ = cuvc_get_int(h, UInt8(CUVC_REQ_GET_DEF.rawValue), unit, selector, bytes, signed, &defVal)

            var curVal: Int64 = defVal
            let hasCur = cuvc_get_int(h, UInt8(CUVC_REQ_GET_CUR.rawValue), unit, selector, bytes, signed, &curVal)

            if !hasMin && !hasMax && !hasCur {
                return NumericRangeControlState()
            }

            return NumericRangeControlState(
                isSupported: true,
                canSet: canSet,
                minimum: Int(minVal),
                maximum: Int(maxVal),
                step: max(1, Int(stepVal)),
                defaultValue: Int(defVal),
                current: Int(curVal)
            )
        } ?? NumericRangeControlState()
    }

    private nonisolated static func probePanTiltControl(
        handleBox: CUVCHandleBox,
        ctUnit: UInt8
    ) -> (NumericRangeControlState, NumericRangeControlState) {
        handleBox.withHandle { h in
            let sel = UInt8(CUVC_CT_PANTILT_ABSOLUTE_CONTROL.rawValue)
            var info: UInt8 = 0
            guard cuvc_get_info(h, ctUnit, sel, &info), info != 0 else {
                return (NumericRangeControlState(), NumericRangeControlState())
            }
            let canSet = (info & UInt8(CUVC_INFO_SUPPORTS_SET.rawValue)) != 0

            var minPan: Int32 = 0, minTilt: Int32 = 0
            var maxPan: Int32 = 0, maxTilt: Int32 = 0
            guard cuvc_get_pantilt(h, UInt8(CUVC_REQ_GET_MIN.rawValue), ctUnit, &minPan, &minTilt),
                  cuvc_get_pantilt(h, UInt8(CUVC_REQ_GET_MAX.rawValue), ctUnit, &maxPan, &maxTilt) else {
                return (NumericRangeControlState(), NumericRangeControlState())
            }

            var resPan: Int32 = 3600, resTilt: Int32 = 3600
            if !cuvc_get_pantilt(h, UInt8(CUVC_REQ_GET_RES.rawValue), ctUnit, &resPan, &resTilt) {
                resPan = 3600
                resTilt = 3600
            }
            var defPan: Int32 = 0, defTilt: Int32 = 0
            _ = cuvc_get_pantilt(h, UInt8(CUVC_REQ_GET_DEF.rawValue), ctUnit, &defPan, &defTilt)

            var curPan: Int32 = defPan, curTilt: Int32 = defTilt
            _ = cuvc_get_pantilt(h, UInt8(CUVC_REQ_GET_CUR.rawValue), ctUnit, &curPan, &curTilt)

            let pan = NumericRangeControlState(
                isSupported: true,
                canSet: canSet,
                minimum: Int(minPan),
                maximum: Int(maxPan),
                step: max(1, Int(resPan)),
                defaultValue: Int(defPan),
                current: Int(curPan)
            )
            let tilt = NumericRangeControlState(
                isSupported: true,
                canSet: canSet,
                minimum: Int(minTilt),
                maximum: Int(maxTilt),
                step: max(1, Int(resTilt)),
                defaultValue: Int(defTilt),
                current: Int(curTilt)
            )
            return (pan, tilt)
        } ?? (NumericRangeControlState(), NumericRangeControlState())
    }

    // MARK: - Direct Hardware Setters (Live Endpoint 0 Injection)

    @discardableResult
    public func setAutoExposureMode(_ mode: AutoExposureMode) -> Bool {
        guard autoExposureMode.isSupported, autoExposureMode.isModeSupported(mode) else { return false }
        let ct = ctUnit
        let ok = handleBox.withHandle { h in
            cuvc_set_int(h, ct, UInt8(CUVC_CT_AE_MODE_CONTROL.rawValue), 1, false, Int64(mode.rawValue))
        } ?? true
        if ok {
            localMutationCounter &+= 1
            autoExposureMode.current = mode
            lockedTargetSnapshot.autoExposureMode = mode.rawValue
            // Read back current exposure time so manual slider starts at exact live shutter value
            if exposureTime.isSupported,
               let expCur = handleBox.withHandle({ h -> Int? in
                   var val: Int64 = 0
                   return cuvc_get_int(h, UInt8(CUVC_REQ_GET_CUR.rawValue), ct, UInt8(CUVC_CT_EXPOSURE_TIME_ABSOLUTE_CONTROL.rawValue), 4, false, &val) ? Int(val) : nil
               }) ?? nil {
                exposureTime.current = expCur
                if mode.allowsManualExposureTime {
                    lockedTargetSnapshot.exposureTime = expCur
                }
            }
        }
        return ok
    }

    @discardableResult
    public func setAutoExposurePriority(_ enabled: Bool) -> Bool {
        let ok = writeBool(enabled, state: &autoExposurePriority, unit: ctUnit, selector: UInt8(CUVC_CT_AE_PRIORITY_CONTROL.rawValue))
        if ok { lockedTargetSnapshot.autoExposurePriority = enabled ? 1 : 0 }
        return ok
    }

    @discardableResult
    public func setExposureTime(_ value: Int, autoUnlock: Bool = false) -> Bool {
        if !autoExposureMode.allowsManualExposureTime {
            guard autoUnlock,
                  let targetMode = autoExposureMode.preferredManualExposureMode,
                  setAutoExposureMode(targetMode) else {
                return false
            }
            if handleBox.isOpen { usleep(4_000) }
        }
        let ok = writeInt(value, state: &exposureTime, unit: ctUnit, selector: UInt8(CUVC_CT_EXPOSURE_TIME_ABSOLUTE_CONTROL.rawValue), bytes: 4, signed: false)
        if ok { lockedTargetSnapshot.exposureTime = exposureTime.current }
        return ok
    }

    @discardableResult
    public func setGain(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &gain, unit: puUnit, selector: UInt8(CUVC_PU_GAIN_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.gain = gain.current }
        return ok
    }

    @discardableResult
    public func setBrightness(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &brightness, unit: puUnit, selector: UInt8(CUVC_PU_BRIGHTNESS_CONTROL.rawValue), bytes: 2, signed: true)
        if ok { lockedTargetSnapshot.brightness = brightness.current }
        return ok
    }

    @discardableResult
    public func setContrastAuto(_ enabled: Bool) -> Bool {
        let ok = writeBool(enabled, state: &contrastAuto, unit: puUnit, selector: UInt8(CUVC_PU_CONTRAST_AUTO_CONTROL.rawValue))
        if ok { lockedTargetSnapshot.contrastAuto = enabled }
        return ok
    }

    @discardableResult
    public func setContrast(_ value: Int, autoUnlock: Bool = false) -> Bool {
        if contrastAuto.isSupported && contrastAuto.current {
            guard autoUnlock, contrastAuto.canSet, setContrastAuto(false) else {
                return false
            }
            if handleBox.isOpen { usleep(4_000) }
        }
        let ok = writeInt(value, state: &contrast, unit: puUnit, selector: UInt8(CUVC_PU_CONTRAST_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.contrast = contrast.current }
        return ok
    }

    @discardableResult
    public func setHueAuto(_ enabled: Bool) -> Bool {
        let ok = writeBool(enabled, state: &hueAuto, unit: puUnit, selector: UInt8(CUVC_PU_HUE_AUTO_CONTROL.rawValue))
        if ok { lockedTargetSnapshot.hueAuto = enabled }
        return ok
    }

    @discardableResult
    public func setHue(_ value: Int, autoUnlock: Bool = false) -> Bool {
        if hueAuto.isSupported && hueAuto.current {
            guard autoUnlock, hueAuto.canSet, setHueAuto(false) else {
                return false
            }
            if handleBox.isOpen { usleep(4_000) }
        }
        let ok = writeInt(value, state: &hue, unit: puUnit, selector: UInt8(CUVC_PU_HUE_CONTROL.rawValue), bytes: 2, signed: true)
        if ok { lockedTargetSnapshot.hue = hue.current }
        return ok
    }

    @discardableResult
    public func setSaturation(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &saturation, unit: puUnit, selector: UInt8(CUVC_PU_SATURATION_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.saturation = saturation.current }
        return ok
    }

    @discardableResult
    public func setSharpness(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &sharpness, unit: puUnit, selector: UInt8(CUVC_PU_SHARPNESS_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.sharpness = sharpness.current }
        return ok
    }

    @discardableResult
    public func setGamma(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &gamma, unit: puUnit, selector: UInt8(CUVC_PU_GAMMA_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.gamma = gamma.current }
        return ok
    }

    @discardableResult
    public func setWhiteBalanceAuto(_ enabled: Bool) -> Bool {
        let ok = writeBool(enabled, state: &whiteBalanceAuto, unit: puUnit, selector: UInt8(CUVC_PU_WHITE_BALANCE_TEMPERATURE_AUTO_CONTROL.rawValue))
        if ok {
            lockedTargetSnapshot.whiteBalanceAuto = enabled
            let pu = puUnit
            if whiteBalanceTemperature.isSupported,
               let curKelvin = handleBox.withHandle({ h -> Int? in
                   var val: Int64 = 0
                   return cuvc_get_int(h, UInt8(CUVC_REQ_GET_CUR.rawValue), pu, UInt8(CUVC_PU_WHITE_BALANCE_TEMPERATURE_CONTROL.rawValue), 2, false, &val) ? Int(val) : nil
               }) ?? nil {
                whiteBalanceTemperature.current = curKelvin
                if !enabled {
                    lockedTargetSnapshot.whiteBalanceTemperature = curKelvin
                }
            }
        }
        return ok
    }

    @discardableResult
    public func setWhiteBalanceTemperature(_ value: Int, autoUnlock: Bool = false) -> Bool {
        if whiteBalanceAuto.isSupported && whiteBalanceAuto.current {
            guard autoUnlock, whiteBalanceAuto.canSet, setWhiteBalanceAuto(false) else {
                return false
            }
            if handleBox.isOpen { usleep(4_000) }
        }
        let ok = writeInt(value, state: &whiteBalanceTemperature, unit: puUnit, selector: UInt8(CUVC_PU_WHITE_BALANCE_TEMPERATURE_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.whiteBalanceTemperature = whiteBalanceTemperature.current }
        return ok
    }

    @discardableResult
    public func setPowerLineFrequency(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &powerLineFrequency, unit: puUnit, selector: UInt8(CUVC_PU_POWER_LINE_FREQUENCY_CONTROL.rawValue), bytes: 1, signed: false)
        if ok { lockedTargetSnapshot.powerLineFrequency = powerLineFrequency.current }
        return ok
    }

    @discardableResult
    public func setBacklightCompensation(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &backlightCompensation, unit: puUnit, selector: UInt8(CUVC_PU_BACKLIGHT_COMPENSATION_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.backlightCompensation = backlightCompensation.current }
        return ok
    }

    @discardableResult
    public func setBacklightEnabled(_ enabled: Bool) -> Bool {
        guard backlightCompensation.isSupported else { return false }
        if !enabled {
            return setBacklightCompensation(backlightCompensation.minimum)
        } else {
            let activeVal = backlightCompensation.defaultValue > backlightCompensation.minimum
                ? backlightCompensation.defaultValue
                : backlightCompensation.maximum
            return setBacklightCompensation(activeVal)
        }
    }

    @discardableResult
    public func setFocusAuto(_ enabled: Bool) -> Bool {
        let ok = writeBool(enabled, state: &focusAuto, unit: ctUnit, selector: UInt8(CUVC_CT_FOCUS_AUTO_CONTROL.rawValue))
        if ok {
            lockedTargetSnapshot.focusAuto = enabled
            let ct = ctUnit
            if focusAbsolute.isSupported,
               let curFocus = handleBox.withHandle({ h -> Int? in
                   var val: Int64 = 0
                   return cuvc_get_int(h, UInt8(CUVC_REQ_GET_CUR.rawValue), ct, UInt8(CUVC_CT_FOCUS_ABSOLUTE_CONTROL.rawValue), 2, false, &val) ? Int(val) : nil
               }) ?? nil {
                focusAbsolute.current = curFocus
                if !enabled {
                    lockedTargetSnapshot.focusAbsolute = curFocus
                }
            }
        }
        return ok
    }

    @discardableResult
    public func setFocusAbsolute(_ value: Int, autoUnlock: Bool = false) -> Bool {
        if focusAuto.isSupported && focusAuto.current {
            guard autoUnlock, focusAuto.canSet, setFocusAuto(false) else {
                return false
            }
            if handleBox.isOpen { usleep(4_000) }
        }
        let ok = writeInt(value, state: &focusAbsolute, unit: ctUnit, selector: UInt8(CUVC_CT_FOCUS_ABSOLUTE_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.focusAbsolute = focusAbsolute.current }
        return ok
    }

    @discardableResult
    public func setZoomAbsolute(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &zoomAbsolute, unit: ctUnit, selector: UInt8(CUVC_CT_ZOOM_ABSOLUTE_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.zoomAbsolute = zoomAbsolute.current }
        return ok
    }

    @discardableResult
    public func setDigitalMultiplier(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &digitalMultiplier, unit: puUnit, selector: UInt8(CUVC_PU_DIGITAL_MULTIPLIER_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.digitalMultiplier = digitalMultiplier.current }
        return ok
    }

    @discardableResult
    public func setPanAbsolute(_ value: Int) -> Bool {
        guard panAbsolute.isSupported, panAbsolute.canSet else { return false }
        let snappedPan = panAbsolute.clampedAndSnapped(value)
        let ct = ctUnit
        let curTilt = Int32(tiltAbsolute.current)
        let ok = handleBox.withHandle { h in
            cuvc_set_pantilt(h, ct, Int32(snappedPan), curTilt)
        } ?? true
        if ok {
            localMutationCounter &+= 1
            panAbsolute.current = snappedPan
            lockedTargetSnapshot.panAbsolute = snappedPan
        }
        return ok
    }

    @discardableResult
    public func setTiltAbsolute(_ value: Int) -> Bool {
        guard tiltAbsolute.isSupported, tiltAbsolute.canSet else { return false }
        let snappedTilt = tiltAbsolute.clampedAndSnapped(value)
        let ct = ctUnit
        let curPan = Int32(panAbsolute.current)
        let ok = handleBox.withHandle { h in
            cuvc_set_pantilt(h, ct, curPan, Int32(snappedTilt))
        } ?? true
        if ok {
            localMutationCounter &+= 1
            tiltAbsolute.current = snappedTilt
            lockedTargetSnapshot.tiltAbsolute = snappedTilt
        }
        return ok
    }

    @discardableResult
    public func setPanTiltAbsolute(pan: Int, tilt: Int) -> Bool {
        guard (panAbsolute.isSupported && panAbsolute.canSet) || (tiltAbsolute.isSupported && tiltAbsolute.canSet) else {
            return false
        }
        let snappedPan = panAbsolute.isSupported ? panAbsolute.clampedAndSnapped(pan) : panAbsolute.current
        let snappedTilt = tiltAbsolute.isSupported ? tiltAbsolute.clampedAndSnapped(tilt) : tiltAbsolute.current
        let ct = ctUnit
        let ok = handleBox.withHandle { h in
            cuvc_set_pantilt(h, ct, Int32(snappedPan), Int32(snappedTilt))
        } ?? true
        if ok {
            localMutationCounter &+= 1
            if panAbsolute.isSupported {
                panAbsolute.current = snappedPan
                lockedTargetSnapshot.panAbsolute = snappedPan
            }
            if tiltAbsolute.isSupported {
                tiltAbsolute.current = snappedTilt
                lockedTargetSnapshot.tiltAbsolute = snappedTilt
            }
        }
        return ok
    }

    @discardableResult
    public func setIrisAbsolute(_ value: Int, autoUnlock: Bool = false) -> Bool {
        if !autoExposureMode.allowsManualIris {
            guard autoUnlock,
                  let targetMode = autoExposureMode.preferredManualIrisMode,
                  setAutoExposureMode(targetMode) else {
                return false
            }
            if handleBox.isOpen { usleep(4_000) }
        }
        let ok = writeInt(value, state: &irisAbsolute, unit: ctUnit, selector: UInt8(CUVC_CT_IRIS_ABSOLUTE_CONTROL.rawValue), bytes: 2, signed: false)
        if ok { lockedTargetSnapshot.irisAbsolute = irisAbsolute.current }
        return ok
    }

    @discardableResult
    public func setRollAbsolute(_ value: Int) -> Bool {
        let ok = writeInt(value, state: &rollAbsolute, unit: ctUnit, selector: UInt8(CUVC_CT_ROLL_ABSOLUTE_CONTROL.rawValue), bytes: 2, signed: true)
        if ok { lockedTargetSnapshot.rollAbsolute = rollAbsolute.current }
        return ok
    }

    @discardableResult
    public func setScanningMode(_ progressive: Bool) -> Bool {
        let ok = writeBool(progressive, state: &scanningMode, unit: ctUnit, selector: UInt8(CUVC_CT_SCANNING_MODE_CONTROL.rawValue))
        if ok { lockedTargetSnapshot.scanningMode = progressive }
        return ok
    }

    @discardableResult
    public func setPrivacy(_ closed: Bool) -> Bool {
        let ok = writeBool(closed, state: &privacy, unit: ctUnit, selector: UInt8(CUVC_CT_PRIVACY_CONTROL.rawValue))
        if ok { lockedTargetSnapshot.privacy = closed }
        return ok
    }

    // MARK: - Private Write Primitives

    private func writeInt(
        _ rawValue: Int,
        state: inout NumericRangeControlState,
        unit: UInt8,
        selector: UInt8,
        bytes: UInt8,
        signed: Bool
    ) -> Bool {
        guard state.isSupported, state.canSet else { return false }
        let snapped = state.clampedAndSnapped(rawValue)
        let ok = handleBox.withHandle { h in
            cuvc_set_int(h, unit, selector, bytes, signed, Int64(snapped))
        } ?? true
        if ok {
            localMutationCounter &+= 1
            state.current = snapped
        }
        return ok
    }

    private func writeBool(
        _ value: Bool,
        state: inout BooleanControlState,
        unit: UInt8,
        selector: UInt8
    ) -> Bool {
        guard state.isSupported, state.canSet else { return false }
        let ok = handleBox.withHandle { h in
            cuvc_set_int(h, unit, selector, 1, false, value ? 1 : 0)
        } ?? true
        if ok {
            localMutationCounter &+= 1
            state.current = value
        }
        return ok
    }

    // MARK: - Presets, Factory Defaults & Anti-Reset Lock

    public func captureSnapshot() -> CameraSettingsSnapshot {
        CameraSettingsSnapshot(
            autoExposureMode: autoExposureMode.isSupported ? autoExposureMode.current.rawValue : nil,
            autoExposurePriority: autoExposurePriority.isSupported ? (autoExposurePriority.current ? 1 : 0) : nil,
            exposureTime: exposureTime.isSupported ? exposureTime.current : nil,
            gain: gain.isSupported ? gain.current : nil,
            brightness: brightness.isSupported ? brightness.current : nil,
            contrast: contrast.isSupported ? contrast.current : nil,
            contrastAuto: contrastAuto.isSupported ? contrastAuto.current : nil,
            hue: hue.isSupported ? hue.current : nil,
            hueAuto: hueAuto.isSupported ? hueAuto.current : nil,
            saturation: saturation.isSupported ? saturation.current : nil,
            sharpness: sharpness.isSupported ? sharpness.current : nil,
            gamma: gamma.isSupported ? gamma.current : nil,
            whiteBalanceAuto: whiteBalanceAuto.isSupported ? whiteBalanceAuto.current : nil,
            whiteBalanceTemperature: whiteBalanceTemperature.isSupported ? whiteBalanceTemperature.current : nil,
            powerLineFrequency: powerLineFrequency.isSupported ? powerLineFrequency.current : nil,
            backlightCompensation: backlightCompensation.isSupported ? backlightCompensation.current : nil,
            focusAuto: focusAuto.isSupported ? focusAuto.current : nil,
            focusAbsolute: focusAbsolute.isSupported ? focusAbsolute.current : nil,
            zoomAbsolute: zoomAbsolute.isSupported ? zoomAbsolute.current : nil,
            digitalMultiplier: digitalMultiplier.isSupported ? digitalMultiplier.current : nil,
            panAbsolute: panAbsolute.isSupported ? panAbsolute.current : nil,
            tiltAbsolute: tiltAbsolute.isSupported ? tiltAbsolute.current : nil,
            irisAbsolute: irisAbsolute.isSupported ? irisAbsolute.current : nil,
            rollAbsolute: rollAbsolute.isSupported ? rollAbsolute.current : nil,
            scanningMode: scanningMode.isSupported ? scanningMode.current : nil,
            privacy: privacy.isSupported ? privacy.current : nil,
            streamCodec: selectedStream?.codec.rawValue,
            streamWidth: selectedStream?.width,
            streamHeight: selectedStream?.height,
            streamFPS: selectedStream?.fps
        )
    }

    public func applySnapshot(_ snapshot: CameraSettingsSnapshot, verifyManualWritesSynchronously: Bool = false) {
        presetConfirmTask?.cancel()
        presetConfirmTask = nil
        localMutationCounter &+= 1
        // If snapshot saves both a manual register AND an Auto mode ON, unlock temporarily to write manual shadow register cleanly
        if let exp = snapshot.exposureTime,
           let aeRaw = snapshot.autoExposureMode,
           let targetMode = AutoExposureMode(rawValue: aeRaw),
           !targetMode.allowsManualExposureTime,
           autoExposureMode.isModeSupported(.manual) {
            _ = setAutoExposureMode(.manual)
            usleep(4_000)
            _ = setExposureTime(exp)
        }

        if let wbTemp = snapshot.whiteBalanceTemperature,
           snapshot.whiteBalanceAuto == true,
           whiteBalanceAuto.isSupported {
            _ = setWhiteBalanceAuto(false)
            usleep(4_000)
            _ = setWhiteBalanceTemperature(wbTemp)
        }

        // 1. Apply mode/auto switches FIRST so manual registers are unlocked on the sensor ISP
        if let aeRaw = snapshot.autoExposureMode, let mode = AutoExposureMode(rawValue: aeRaw) {
            _ = setAutoExposureMode(mode)
        }
        if let aePrio = snapshot.autoExposurePriority {
            _ = setAutoExposurePriority(aePrio != 0)
        }
        if let wbAuto = snapshot.whiteBalanceAuto {
            _ = setWhiteBalanceAuto(wbAuto)
        }
        if let fAuto = snapshot.focusAuto {
            _ = setFocusAuto(fAuto)
        }
        if let cAuto = snapshot.contrastAuto {
            _ = setContrastAuto(cAuto)
        }
        if let hAuto = snapshot.hueAuto {
            _ = setHueAuto(hAuto)
        }

        // Brief 5ms microcontroller state-machine settle when switching out of Auto mode
        if handleBox.isOpen {
            usleep(5_000)
        }

        // 2. Apply manual numeric registers and record auto-gated ones for read-back verification
        var pendingConfirmations: [ManualWriteTarget] = []

        if let exp = snapshot.exposureTime, autoExposureMode.allowsManualExposureTime {
            if setExposureTime(exp), handleBox.isOpen {
                pendingConfirmations.append(ManualWriteTarget(
                    id: "exposure_time", unit: ctUnit,
                    selector: UInt8(CUVC_CT_EXPOSURE_TIME_ABSOLUTE_CONTROL.rawValue),
                    bytes: 4, signed: false, target: exposureTime.current
                ))
            }
        }
        if let g = snapshot.gain { _ = setGain(g) }
        if let b = snapshot.brightness { _ = setBrightness(b) }
        if let c = snapshot.contrast, !(contrastAuto.isSupported && contrastAuto.current) {
            if setContrast(c), handleBox.isOpen {
                pendingConfirmations.append(ManualWriteTarget(
                    id: "contrast", unit: puUnit,
                    selector: UInt8(CUVC_PU_CONTRAST_CONTROL.rawValue),
                    bytes: 2, signed: false, target: contrast.current
                ))
            }
        }
        if let h = snapshot.hue, !(hueAuto.isSupported && hueAuto.current) {
            if setHue(h), handleBox.isOpen {
                pendingConfirmations.append(ManualWriteTarget(
                    id: "hue", unit: puUnit,
                    selector: UInt8(CUVC_PU_HUE_CONTROL.rawValue),
                    bytes: 2, signed: true, target: hue.current
                ))
            }
        }
        if let s = snapshot.saturation { _ = setSaturation(s) }
        if let sh = snapshot.sharpness { _ = setSharpness(sh) }
        if let gm = snapshot.gamma { _ = setGamma(gm) }
        if let wbTemp = snapshot.whiteBalanceTemperature, !(whiteBalanceAuto.isSupported && whiteBalanceAuto.current) {
            if setWhiteBalanceTemperature(wbTemp), handleBox.isOpen {
                pendingConfirmations.append(ManualWriteTarget(
                    id: "white_balance", unit: puUnit,
                    selector: UInt8(CUVC_PU_WHITE_BALANCE_TEMPERATURE_CONTROL.rawValue),
                    bytes: 2, signed: false, target: whiteBalanceTemperature.current
                ))
            }
        }
        if let plf = snapshot.powerLineFrequency { _ = setPowerLineFrequency(plf) }
        if let blc = snapshot.backlightCompensation { _ = setBacklightCompensation(blc) }
        if let fAbs = snapshot.focusAbsolute, !(focusAuto.isSupported && focusAuto.current) {
            if setFocusAbsolute(fAbs), handleBox.isOpen {
                pendingConfirmations.append(ManualWriteTarget(
                    id: "focus", unit: ctUnit,
                    selector: UInt8(CUVC_CT_FOCUS_ABSOLUTE_CONTROL.rawValue),
                    bytes: 2, signed: false, target: focusAbsolute.current
                ))
            }
        }
        if let zAbs = snapshot.zoomAbsolute { _ = setZoomAbsolute(zAbs) }
        if let dMult = snapshot.digitalMultiplier { _ = setDigitalMultiplier(dMult) }
        if let pAbs = snapshot.panAbsolute { _ = setPanAbsolute(pAbs) }
        if let tAbs = snapshot.tiltAbsolute { _ = setTiltAbsolute(tAbs) }
        if let iAbs = snapshot.irisAbsolute, autoExposureMode.allowsManualIris {
            if setIrisAbsolute(iAbs), handleBox.isOpen {
                pendingConfirmations.append(ManualWriteTarget(
                    id: "iris", unit: ctUnit,
                    selector: UInt8(CUVC_CT_IRIS_ABSOLUTE_CONTROL.rawValue),
                    bytes: 2, signed: false, target: irisAbsolute.current
                ))
            }
        }
        if let rAbs = snapshot.rollAbsolute { _ = setRollAbsolute(rAbs) }
        if let scan = snapshot.scanningMode { _ = setScanningMode(scan) }
        if let priv = snapshot.privacy { _ = setPrivacy(priv) }

        if let codecRaw = snapshot.streamCodec,
           let codec = UVCVideoCodec(rawValue: codecRaw),
           let w = snapshot.streamWidth,
           let h = snapshot.streamHeight,
           let fps = snapshot.streamFPS,
           let validated = UVCStreamValidator.validateSelection(
               modes: streamModes,
               desiredCodec: codec,
               desiredWidth: w,
               desiredHeight: h,
               desiredFPS: fps
           ) {
            _ = applyStreamSelection(validated)
        }

        // Some cameras ignore manual writes sent right after exiting Auto mode; read back and retry briefly if needed.
        let mismatched = pendingConfirmations.filter { target in
            Self.readManualTarget(target, handleBox: handleBox) != target.target
        }
        if !mismatched.isEmpty {
            let box = handleBox
            if verifyManualWritesSynchronously {
                _ = ManualWriteVerifier.verifyAndRetrySync(
                    targets: mismatched,
                    read: { Self.readManualTarget($0, handleBox: box) },
                    write: { Self.writeManualTarget($0, handleBox: box) }
                )
            } else {
                let expectedMutation = localMutationCounter
                presetConfirmTask = Task.detached(priority: .userInitiated) { [weak self] in
                    _ = await ManualWriteVerifier.verifyAndRetryAsync(
                        targets: mismatched,
                        shouldContinue: { [weak self] in
                            await MainActor.run {
                                guard let self else { return false }
                                return self.localMutationCounter == expectedMutation && self.handleBox.isOpen
                            }
                        },
                        read: { Self.readManualTarget($0, handleBox: box) },
                        write: { Self.writeManualTarget($0, handleBox: box) }
                    )
                }
            }
        }

        lockedTargetSnapshot = captureSnapshot()
    }

    private nonisolated static func readManualTarget(_ target: ManualWriteTarget, handleBox: CUVCHandleBox) -> Int? {
        handleBox.withHandle { h -> Int? in
            var val: Int64 = 0
            return cuvc_get_int(h, UInt8(CUVC_REQ_GET_CUR.rawValue), target.unit, target.selector, target.bytes, target.signed, &val)
                ? Int(val)
                : nil
        } ?? nil
    }

    private nonisolated static func writeManualTarget(_ target: ManualWriteTarget, handleBox: CUVCHandleBox) -> Bool {
        handleBox.withHandle { h in
            cuvc_set_int(h, target.unit, target.selector, target.bytes, target.signed, Int64(target.target))
        } ?? false
    }

    public func resetAllToHardwareDefaults() {
        presetConfirmTask?.cancel()
        presetConfirmTask = nil
        localMutationCounter &+= 1
        _ = resetStreamToDefault()

        // Set manual modes temporarily where needed so default manual registers can also be written cleanly,
        // then restore default Auto modes.
        if autoExposureMode.isSupported {
            if autoExposureMode.isModeSupported(.manual) {
                _ = setAutoExposureMode(.manual)
                usleep(4_000)
                if exposureTime.isSupported { _ = setExposureTime(exposureTime.defaultValue) }
                if irisAbsolute.isSupported { _ = setIrisAbsolute(irisAbsolute.defaultValue) }
            }
            _ = setAutoExposureMode(autoExposureMode.defaultMode)
        }
        if autoExposurePriority.isSupported { _ = setAutoExposurePriority(autoExposurePriority.defaultValue) }
        if gain.isSupported { _ = setGain(gain.defaultValue) }
        if brightness.isSupported { _ = setBrightness(brightness.defaultValue) }
        if contrastAuto.isSupported { _ = setContrastAuto(contrastAuto.defaultValue) }
        if contrast.isSupported { _ = setContrast(contrast.defaultValue) }
        if hueAuto.isSupported { _ = setHueAuto(hueAuto.defaultValue) }
        if hue.isSupported { _ = setHue(hue.defaultValue) }
        if saturation.isSupported { _ = setSaturation(saturation.defaultValue) }
        if sharpness.isSupported { _ = setSharpness(sharpness.defaultValue) }
        if gamma.isSupported { _ = setGamma(gamma.defaultValue) }

        if whiteBalanceAuto.isSupported {
            _ = setWhiteBalanceAuto(false)
            usleep(4_000)
            if whiteBalanceTemperature.isSupported {
                _ = setWhiteBalanceTemperature(whiteBalanceTemperature.defaultValue)
            }
            _ = setWhiteBalanceAuto(whiteBalanceAuto.defaultValue)
        } else if whiteBalanceTemperature.isSupported {
            _ = setWhiteBalanceTemperature(whiteBalanceTemperature.defaultValue)
        }

        if powerLineFrequency.isSupported { _ = setPowerLineFrequency(powerLineFrequency.defaultValue) }
        if backlightCompensation.isSupported { _ = setBacklightCompensation(backlightCompensation.defaultValue) }

        if focusAuto.isSupported {
            _ = setFocusAuto(false)
            usleep(4_000)
            if focusAbsolute.isSupported { _ = setFocusAbsolute(focusAbsolute.defaultValue) }
            _ = setFocusAuto(focusAuto.defaultValue)
        } else if focusAbsolute.isSupported {
            _ = setFocusAbsolute(focusAbsolute.defaultValue)
        }

        if zoomAbsolute.isSupported { _ = setZoomAbsolute(zoomAbsolute.defaultValue) }
        if digitalMultiplier.isSupported { _ = setDigitalMultiplier(digitalMultiplier.defaultValue) }
        if panAbsolute.isSupported { _ = setPanAbsolute(panAbsolute.defaultValue) }
        if tiltAbsolute.isSupported { _ = setTiltAbsolute(tiltAbsolute.defaultValue) }
        if rollAbsolute.isSupported { _ = setRollAbsolute(rollAbsolute.defaultValue) }
        if scanningMode.isSupported { _ = setScanningMode(scanningMode.defaultValue) }
        if privacy.isSupported { _ = setPrivacy(privacy.defaultValue) }
        for v in vendorControls where v.isSupported && v.canSet {
            _ = setVendorControl(id: v.id, value: v.defaultValue)
        }

        refreshAllFromHardware(syncLockedTarget: true)
    }

    /// Resets optical framing (Zoom, Digital Multiplier, Pan, Tilt, Roll) to hardware defaults.
    public func resetViewToDefaults() {
        if zoomAbsolute.isSupported { _ = setZoomAbsolute(zoomAbsolute.defaultValue) }
        if digitalMultiplier.isSupported { _ = setDigitalMultiplier(digitalMultiplier.defaultValue) }
        if panAbsolute.isSupported || tiltAbsolute.isSupported {
            _ = setPanTiltAbsolute(pan: panAbsolute.defaultValue, tilt: tiltAbsolute.defaultValue)
        }
        if rollAbsolute.isSupported { _ = setRollAbsolute(rollAbsolute.defaultValue) }
    }

    /// Resets image-processing controls (Exposure, Gain, Brightness, Contrast, Saturation, Sharpness, Gamma, Hue, White Balance, Backlight) to hardware defaults.
    public func resetImageToDefaults() {
        presetConfirmTask?.cancel()
        presetConfirmTask = nil
        if autoExposureMode.isSupported {
            if autoExposureMode.isModeSupported(.manual) {
                _ = setAutoExposureMode(.manual)
                usleep(4_000)
                if exposureTime.isSupported { _ = setExposureTime(exposureTime.defaultValue) }
                if irisAbsolute.isSupported { _ = setIrisAbsolute(irisAbsolute.defaultValue) }
            }
            _ = setAutoExposureMode(autoExposureMode.defaultMode)
        }
        if autoExposurePriority.isSupported { _ = setAutoExposurePriority(autoExposurePriority.defaultValue) }
        if gain.isSupported { _ = setGain(gain.defaultValue) }
        if brightness.isSupported { _ = setBrightness(brightness.defaultValue) }
        if contrastAuto.isSupported { _ = setContrastAuto(contrastAuto.defaultValue) }
        if contrast.isSupported { _ = setContrast(contrast.defaultValue) }
        if hueAuto.isSupported { _ = setHueAuto(hueAuto.defaultValue) }
        if hue.isSupported { _ = setHue(hue.defaultValue) }
        if saturation.isSupported { _ = setSaturation(saturation.defaultValue) }
        if sharpness.isSupported { _ = setSharpness(sharpness.defaultValue) }
        if gamma.isSupported { _ = setGamma(gamma.defaultValue) }

        if whiteBalanceAuto.isSupported {
            _ = setWhiteBalanceAuto(false)
            usleep(4_000)
            if whiteBalanceTemperature.isSupported {
                _ = setWhiteBalanceTemperature(whiteBalanceTemperature.defaultValue)
            }
            _ = setWhiteBalanceAuto(whiteBalanceAuto.defaultValue)
        } else if whiteBalanceTemperature.isSupported {
            _ = setWhiteBalanceTemperature(whiteBalanceTemperature.defaultValue)
        }

        if backlightCompensation.isSupported { _ = setBacklightCompensation(backlightCompensation.defaultValue) }
    }

    /// Applies a natural-language or keyword look phrase (e.g. `"warmer, more contrast"`, `"black and white"`, `"natural"`).
    @discardableResult
    public func applyLook(_ phrase: String) -> String {
        let steps = LookAdjustment.parse(phrase)
        guard !steps.isEmpty else {
            return "Unrecognized look phrase: '\(phrase)'"
        }

        var appliedLabels: [String] = []
        for step in steps {
            switch step.operation {
            case .resetImage:
                resetImageToDefaults()
                appliedLabels.append("natural image defaults")
            case .resetView:
                resetViewToDefaults()
                appliedLabels.append("reset view")
            case let .normalized(fraction):
                guard let ctrl = step.control else { continue }
                if applyNormalizedOrRelative(ctrl, normalized: fraction, deltaFraction: nil) {
                    appliedLabels.append(step.label)
                }
            case let .relativeFraction(delta):
                guard let ctrl = step.control else { continue }
                if applyNormalizedOrRelative(ctrl, normalized: nil, deltaFraction: delta) {
                    appliedLabels.append(step.label)
                }
            }
        }

        if appliedLabels.isEmpty {
            return "Camera does not support requested look controls"
        }
        return "Applied look: " + appliedLabels.joined(separator: ", ")
    }

    private func applyNormalizedOrRelative(_ control: LookAdjustment.TargetControl, normalized: Double?, deltaFraction: Double?) -> Bool {
        func computeTarget(_ state: NumericRangeControlState) -> Int {
            let span = Double(max(1, state.maximum - state.minimum))
            if let norm = normalized {
                let raw = Double(state.minimum) + span * min(max(norm, 0.0), 1.0)
                return state.clampedAndSnapped(Int(raw.rounded()))
            }
            if let delta = deltaFraction {
                let stepShift = max(Double(state.step), (span * abs(delta)).rounded()) * (delta >= 0 ? 1.0 : -1.0)
                return state.clampedAndSnapped(state.current + Int(stepShift))
            }
            return state.current
        }

        switch control {
        case .brightness:
            guard brightness.isSupported else { return false }
            return setBrightness(computeTarget(brightness))
        case .contrast:
            guard contrast.isSupported else { return false }
            if contrastAuto.isSupported && contrastAuto.current { _ = setContrastAuto(false) }
            return setContrast(computeTarget(contrast))
        case .saturation:
            guard saturation.isSupported else { return false }
            return setSaturation(computeTarget(saturation))
        case .sharpness:
            guard sharpness.isSupported else { return false }
            return setSharpness(computeTarget(sharpness))
        case .whiteBalanceTemperature:
            guard whiteBalanceTemperature.isSupported else { return false }
            if whiteBalanceAuto.isSupported && whiteBalanceAuto.current {
                _ = setWhiteBalanceAuto(false)
                usleep(4_000)
            }
            return setWhiteBalanceTemperature(computeTarget(whiteBalanceTemperature))
        case .backlight:
            guard backlightCompensation.isSupported else { return false }
            return setBacklightCompensation(computeTarget(backlightCompensation))
        case .zoom:
            if zoomAbsolute.isSupported {
                return setZoomAbsolute(computeTarget(zoomAbsolute))
            } else if digitalMultiplier.isSupported {
                return setDigitalMultiplier(computeTarget(digitalMultiplier))
            }
            return false
        }
    }

    // MARK: - Vendor Extension Unit (XU) Probing & Control

    public func probeVendorControls() {
        let (profile, controls) = Self.probeVendorControlsSnapshot(
            handleBox: handleBox,
            identity: identity,
            isCancelled: { false }
        )
        self.vendorProfile = profile
        self.vendorControls = controls
    }

    private nonisolated static func probeVendorControlsSnapshot(
        handleBox: CUVCHandleBox,
        identity: CameraIdentity,
        isCancelled: () -> Bool
    ) -> (VendorProfile?, [VendorXUControlState]) {
        let profile = VendorProfileRegistry.matchingProfile(for: identity)
        guard let profile else {
            return (nil, [])
        }

        var results: [VendorXUControlState] = []
        for spec in profile.controls {
            if isCancelled() || !handleBox.isOpen { return (profile, results) }
            guard let unitID = resolveVendorUnitID(for: spec, identity: identity) else { continue }
            if let state = probeSingleVendorControl(handleBox: handleBox, spec: spec, unitID: unitID) {
                results.append(state)
            }
        }
        return (profile, results)
    }

    private nonisolated static func resolveVendorUnitID(for spec: VendorProfile.ControlSpec, identity: CameraIdentity) -> UInt8? {
        if let guid = spec.unitGUID?.lowercased(),
           let matched = identity.extensionUnits.first(where: { $0.guidString.lowercased() == guid }) {
            return matched.unitId
        }
        if let uid = spec.unitID {
            if identity.extensionUnits.isEmpty || identity.extensionUnits.contains(where: { $0.unitId == uid }) {
                return uid
            }
        }
        return spec.unitID
    }

    private nonisolated static func probeSingleVendorControl(
        handleBox: CUVCHandleBox,
        spec: VendorProfile.ControlSpec,
        unitID: UInt8
    ) -> VendorXUControlState? {
        handleBox.withHandle { h -> VendorXUControlState? in
            let len = UInt16(spec.length ?? defaultPayloadLength(for: spec.encoding))
            guard len > 0 && len <= 64 else { return nil }

            var curBuf = [UInt8](repeating: 0, count: Int(len))
            var outAct: UInt16 = 0
            let hasCur = cuvc_get_control_bytes(
                h,
                UInt8(CUVC_REQ_GET_CUR.rawValue),
                unitID,
                spec.selector,
                &curBuf,
                len,
                &outAct
            )
            guard hasCur else { return nil }

            var defBuf = curBuf
            _ = cuvc_get_control_bytes(
                h,
                UInt8(CUVC_REQ_GET_DEF.rawValue),
                unitID,
                spec.selector,
                &defBuf,
                len,
                &outAct
            )

            let curVal = decodeVendorValue(spec: spec, bytes: curBuf)
            let defVal = spec.naturalDefault ?? decodeVendorValue(spec: spec, bytes: defBuf)
            let minVal = spec.min ?? 0
            let maxVal = spec.max ?? (spec.kind == .toggle ? 1 : max(1, curVal))
            let stepVal = max(1, spec.step ?? 1)

            return VendorXUControlState(
                spec: spec,
                resolvedUnitID: unitID,
                isSupported: true,
                canSet: true,
                minimum: minVal,
                maximum: maxVal,
                step: stepVal,
                defaultValue: defVal,
                current: curVal
            )
        } ?? nil
    }

    @discardableResult
    public func setVendorControl(id: String, value: Int) -> Bool {
        guard let idx = vendorControls.firstIndex(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
            return false
        }
        var state = vendorControls[idx]
        guard state.isSupported, state.canSet else { return false }
        let clamped = min(max(value, state.minimum), state.maximum)

        let spec = state.spec
        let resolvedUnitID = state.resolvedUnitID
        let ok = handleBox.withHandle { h -> Bool in
            let len = UInt16(spec.length ?? Self.defaultPayloadLength(for: spec.encoding))
            var buf = [UInt8](repeating: 0, count: Int(len))
            var outAct: UInt16 = 0
            // Read current buffer first for bitfield / offset encodings
            _ = cuvc_get_control_bytes(
                h,
                UInt8(CUVC_REQ_GET_CUR.rawValue),
                resolvedUnitID,
                spec.selector,
                &buf,
                len,
                &outAct
            )
            Self.encodeVendorValue(clamped, spec: spec, into: &buf)
            return cuvc_set_control_bytes(
                h,
                resolvedUnitID,
                spec.selector,
                &buf,
                len
            )
        } ?? true

        guard ok else { return false }

        localMutationCounter &+= 1
        state.current = clamped
        vendorControls[idx] = state
        return true
    }

    private nonisolated static func defaultPayloadLength(for encoding: VendorProfile.EncodingKind) -> Int {
        switch encoding {
        case .u8: return 1
        case .u16le, .i16le, .bitInU16le: return 2
        case .u8AtOffset: return 2
        case .u16leAtOffset: return 4
        }
    }

    private nonisolated static func decodeVendorValue(spec: VendorProfile.ControlSpec, bytes: [UInt8]) -> Int {
        switch spec.encoding {
        case .u8:
            return bytes.first.map(Int.init) ?? 0
        case .u16le:
            guard bytes.count >= 2 else { return 0 }
            return Int(UInt16(bytes[0]) | (UInt16(bytes[1]) << 8))
        case .i16le:
            guard bytes.count >= 2 else { return 0 }
            let raw = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
            return Int(Int16(bitPattern: raw))
        case .bitInU16le:
            guard bytes.count >= 2 else { return 0 }
            let raw = Int(UInt16(bytes[0]) | (UInt16(bytes[1]) << 8))
            let bit = spec.bit ?? 0
            return (raw >> bit) & 1
        case .u8AtOffset:
            let off = spec.offset ?? 0
            guard bytes.indices.contains(off) else { return 0 }
            return Int(bytes[off])
        case .u16leAtOffset:
            let off = spec.offset ?? 0
            guard bytes.count >= off + 2 else { return 0 }
            return Int(UInt16(bytes[off]) | (UInt16(bytes[off + 1]) << 8))
        }
    }

    private nonisolated static func encodeVendorValue(_ value: Int, spec: VendorProfile.ControlSpec, into bytes: inout [UInt8]) {
        switch spec.encoding {
        case .u8:
            if !bytes.isEmpty { bytes[0] = UInt8(clamping: value) }
        case .u16le:
            if bytes.count >= 2 {
                let u = UInt16(clamping: value)
                bytes[0] = UInt8(u & 0xFF)
                bytes[1] = UInt8((u >> 8) & 0xFF)
            }
        case .i16le:
            if bytes.count >= 2 {
                let s = Int16(clamping: value)
                let u = UInt16(bitPattern: s)
                bytes[0] = UInt8(u & 0xFF)
                bytes[1] = UInt8((u >> 8) & 0xFF)
            }
        case .bitInU16le:
            if bytes.count >= 2 {
                var u = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
                let mask = UInt16(1 << (spec.bit ?? 0))
                if value != 0 { u |= mask } else { u &= ~mask }
                bytes[0] = UInt8(u & 0xFF)
                bytes[1] = UInt8((u >> 8) & 0xFF)
            }
        case .u8AtOffset:
            let off = spec.offset ?? 0
            if bytes.indices.contains(off) {
                bytes[off] = UInt8(clamping: value)
            }
        case .u16leAtOffset:
            let off = spec.offset ?? 0
            if bytes.count >= off + 2 {
                let u = UInt16(clamping: value)
                bytes[off] = UInt8(u & 0xFF)
                bytes[off + 1] = UInt8((u >> 8) & 0xFF)
            }
        }
    }

    /// Checks live hardware registers against `lockedTargetSnapshot` and re-injects any drifted values
    /// (for instance when Zoom/Teams/Photo Booth resets camera registers on stream start).
    @discardableResult
    public func enforceLockedSnapshotIfDrifted() -> Int {
        guard handleBox.isOpen else { return 0 }
        let target = lockedTargetSnapshot
        refreshAllFromHardware(syncLockedTarget: false)

        var restoredCount = 0

        if let aeRaw = target.autoExposureMode,
           autoExposureMode.isSupported,
           autoExposureMode.current.rawValue != aeRaw,
           let mode = AutoExposureMode(rawValue: aeRaw) {
            if setAutoExposureMode(mode) { restoredCount += 1 }
            usleep(4_000)
        }

        if let aePrio = target.autoExposurePriority,
           autoExposurePriority.isSupported,
           autoExposurePriority.current != (aePrio != 0) {
            if setAutoExposurePriority(aePrio != 0) { restoredCount += 1 }
        }

        if let wbAuto = target.whiteBalanceAuto,
           whiteBalanceAuto.isSupported,
           whiteBalanceAuto.current != wbAuto {
            if setWhiteBalanceAuto(wbAuto) { restoredCount += 1 }
            usleep(4_000)
        }

        if let fAuto = target.focusAuto,
           focusAuto.isSupported,
           focusAuto.current != fAuto {
            if setFocusAuto(fAuto) { restoredCount += 1 }
            usleep(4_000)
        }

        if let exp = target.exposureTime,
           exposureTime.isSupported,
           autoExposureMode.allowsManualExposureTime,
           exposureTime.current != exp {
            if setExposureTime(exp) { restoredCount += 1 }
        }

        if let g = target.gain, gain.isSupported, gain.current != g {
            if setGain(g) { restoredCount += 1 }
        }
        if let b = target.brightness, brightness.isSupported, brightness.current != b {
            if setBrightness(b) { restoredCount += 1 }
        }
        if let c = target.contrast, contrast.isSupported, contrast.current != c {
            if setContrast(c) { restoredCount += 1 }
        }
        if let h = target.hue, hue.isSupported, hue.current != h {
            if setHue(h) { restoredCount += 1 }
        }
        if let s = target.saturation, saturation.isSupported, saturation.current != s {
            if setSaturation(s) { restoredCount += 1 }
        }
        if let sh = target.sharpness, sharpness.isSupported, sharpness.current != sh {
            if setSharpness(sh) { restoredCount += 1 }
        }
        if let gm = target.gamma, gamma.isSupported, gamma.current != gm {
            if setGamma(gm) { restoredCount += 1 }
        }
        if let wbTemp = target.whiteBalanceTemperature,
           whiteBalanceTemperature.isSupported,
           !(whiteBalanceAuto.isSupported && whiteBalanceAuto.current),
           whiteBalanceTemperature.current != wbTemp {
            if setWhiteBalanceTemperature(wbTemp) { restoredCount += 1 }
        }
        if let plf = target.powerLineFrequency, powerLineFrequency.isSupported, powerLineFrequency.current != plf {
            if setPowerLineFrequency(plf) { restoredCount += 1 }
        }
        if let blc = target.backlightCompensation, backlightCompensation.isSupported, backlightCompensation.current != blc {
            if setBacklightCompensation(blc) { restoredCount += 1 }
        }
        if let fAbs = target.focusAbsolute,
           focusAbsolute.isSupported,
           !(focusAuto.isSupported && focusAuto.current),
           focusAbsolute.current != fAbs {
            if setFocusAbsolute(fAbs) { restoredCount += 1 }
        }
        if let zAbs = target.zoomAbsolute, zoomAbsolute.isSupported, zoomAbsolute.current != zAbs {
            if setZoomAbsolute(zAbs) { restoredCount += 1 }
        }
        if let pAbs = target.panAbsolute, panAbsolute.isSupported, panAbsolute.current != pAbs {
            if setPanAbsolute(pAbs) { restoredCount += 1 }
        }
        if let tAbs = target.tiltAbsolute, tiltAbsolute.isSupported, tiltAbsolute.current != tAbs {
            if setTiltAbsolute(tAbs) { restoredCount += 1 }
        }

        lockedTargetSnapshot = target
        return restoredCount
    }
}
