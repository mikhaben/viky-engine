#if os(macOS)
    import AVFoundation
    import CoreAudio
    import CoreMedia
    import Testing
    import VikyEngineCore

    @testable import VikyEngineAppleAudio

    private let builtInID: AudioDeviceID = 1
    private let usbID: AudioDeviceID = 2
    private let bluetoothID: AudioDeviceID = 3
    private let otherBuiltInID: AudioDeviceID = 4
    private let inputUIDs = [builtInID: "built-in", usbID: "usb", bluetoothID: "bluetooth", otherBuiltInID: "other"]
    private let transports = [
        builtInID: kAudioDeviceTransportTypeBuiltIn, usbID: kAudioDeviceTransportTypeUSB,
        bluetoothID: kAudioDeviceTransportTypeBluetooth, otherBuiltInID: kAudioDeviceTransportTypeBuiltIn,
    ]

    struct DirectInputTests {
        @Test func explicitBuiltInDictationBypassesBluetoothDefaultInput() {
            for bluetooth in [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE] {
                #expect(
                    DirectAudioInput.shouldUse(
                        pinnedTransport: kAudioDeviceTransportTypeBuiltIn, defaultInputTransport: bluetooth,
                        meetingCapture: false))
            }
        }

        @Test func otherCaptureRoutesKeepTheirAudioEngine() {
            #expect(
                DirectAudioInput.shouldUse(
                    pinnedTransport: nil, defaultInputTransport: kAudioDeviceTransportTypeBluetooth,
                    meetingCapture: false) == false)
            #expect(
                DirectAudioInput.shouldUse(
                    pinnedTransport: kAudioDeviceTransportTypeUSB,
                    defaultInputTransport: kAudioDeviceTransportTypeBluetooth,
                    meetingCapture: false) == false)
            #expect(
                DirectAudioInput.shouldUse(
                    pinnedTransport: kAudioDeviceTransportTypeBuiltIn,
                    defaultInputTransport: kAudioDeviceTransportTypeUSB,
                    meetingCapture: false) == false)
            #expect(
                DirectAudioInput.shouldUse(
                    pinnedTransport: kAudioDeviceTransportTypeBuiltIn,
                    defaultInputTransport: kAudioDeviceTransportTypeBluetooth,
                    meetingCapture: true) == false)
        }

        @Test("timestamped capture can open the built-in default or an authorized built-in pin directly")
        func timestampedBuiltIn() throws {
            let system = route(uid: "built-in", selection: .systemDefault, match: .systemDefault)
            let defaultMic = try direct(system, defaultID: builtInID)
            #expect(defaultMic?.id == builtInID)
            #expect(defaultMic?.uid == "built-in")
            #expect(defaultMic?.notBefore == nil)

            let pin = AudioDeviceSelection.device(uid: "built-in", modelID: nil)
            let pinnedMic = try direct(route(uid: "built-in", selection: pin), defaultID: bluetoothID)
            #expect(pinnedMic?.id == builtInID)
            #expect(pinnedMic?.uid == "built-in")
        }

        @Test("a new default requires its own authorized identity and keeps Bluetooth on the engine path")
        func defaultChanged() throws {
            let system = route(uid: "built-in", selection: .systemDefault, match: .systemDefault)
            #expect(throws: TimestampedInputFailure.deviceChanged(expected: "built-in", bound: "other")) {
                try direct(system, defaultID: otherBuiltInID)
            }
            system.activate(try system.graph(boundUID: "built-in") { true }, followsDefault: true)
            #expect(try direct(system, defaultID: otherBuiltInID)?.uid == "other")
            #expect(try direct(system, defaultID: bluetoothID) == nil)
        }

        @Test("Bluetooth and USB pins, aggregates and missing-pin replacements keep the engine path")
        func remainingEngineRoutes() throws {
            for uid in ["bluetooth", "usb"] {
                let pin = AudioDeviceSelection.device(uid: uid, modelID: nil)
                #expect(try direct(route(uid: uid, selection: pin), defaultID: builtInID) == nil)
            }
            let system = route(uid: "built-in", selection: .systemDefault, match: .systemDefault)
            #expect(try direct(system, defaultID: builtInID, kind: .aggregate(soleInputUID: "built-in")) == nil)
            let missing = AudioDeviceSelection.device(uid: "missing", modelID: nil)
            let replacement = route(uid: "built-in", selection: missing, match: .systemDefault)
            #expect(try direct(replacement, defaultID: builtInID) == nil)
        }

        @Test(arguments: [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE])
        func heldBluetoothUsesDirectCaptureForAnAuthorizedPinOrDefault(transport: UInt32) throws {
            let requestedAt = CMTime(value: 2, timescale: 1)
            let system = route(
                uid: "bluetooth", selection: .systemDefault, match: .systemDefault, requestedAt: requestedAt)
            let pin = AudioDeviceSelection.device(uid: "bluetooth", modelID: nil)
            let pinned = route(uid: "bluetooth", selection: pin, requestedAt: requestedAt)
            let defaultMic = try direct(
                system, defaultID: bluetoothID, bluetoothTransport: transport, preference: { $0 == "bluetooth" })
            let pinnedMic = try direct(
                pinned, defaultID: builtInID, bluetoothTransport: transport, preference: { $0 == "bluetooth" })
            #expect(defaultMic?.uid == "bluetooth")
            #expect(defaultMic?.notBefore == requestedAt)
            #expect(pinnedMic?.id == bluetoothID)
            #expect(pinnedMic?.notBefore == requestedAt)
            #expect(try direct(system, defaultID: bluetoothID, preference: { $0 == "other" }) == nil)
        }

        @Test func bluetoothPreferenceDoesNotAuthorizeTheCaptureDevice() throws {
            let wrongDefault = route(uid: "other", selection: .systemDefault, match: .systemDefault)
            #expect(throws: TimestampedInputFailure.deviceChanged(expected: "other", bound: "bluetooth")) {
                try direct(wrongDefault, defaultID: bluetoothID, preference: { _ in true })
            }
            let system = route(uid: "bluetooth", selection: .systemDefault, match: .systemDefault)
            #expect(
                try direct(
                    system, defaultID: bluetoothID, kind: .aggregate(soleInputUID: "bluetooth"),
                    preference: { _ in true }) == nil)
            let missing = AudioDeviceSelection.device(uid: "missing", modelID: nil)
            let replacement = route(uid: "bluetooth", selection: missing, match: .systemDefault)
            #expect(try direct(replacement, defaultID: bluetoothID, preference: { _ in true }) == nil)
            let usb = route(uid: "usb", selection: .device(uid: "usb", modelID: nil))
            #expect(try direct(usb, defaultID: bluetoothID, preference: { _ in true }) == nil)
        }

        @Test func directBluetoothTrimsOnlyThePreOpenNativeFrames() throws {
            let format = try #require(
                AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
            buffer.frameLength = 4
            let samples = try #require(buffer.floatChannelData?[0])
            samples[0] = -2
            samples[1] = -1
            samples[2] = 1
            samples[3] = 2
            let start = CMTime(value: 480_000, timescale: 48_000)
            let firstAllowed = CMTime(value: 480_002, timescale: 48_000)

            #expect(try DirectAudioInput.admitPCM(buffer, timestamp: start, notBefore: start) == start)
            #expect(buffer.frameLength == 4)
            #expect(
                try DirectAudioInput.admitPCM(
                    buffer, timestamp: start, notBefore: CMTime(value: 480_004, timescale: 48_000)) == nil)
            #expect(throws: EngineFailure.self) {
                try DirectAudioInput.admitPCM(buffer, timestamp: .invalid, notBefore: start)
            }

            let edge = CMTime(value: 10_000_031_250, timescale: 1_000_000_000)
            #expect(try DirectAudioInput.admitPCM(buffer, timestamp: start, notBefore: edge) == firstAllowed)
            #expect(buffer.frameLength == 2)
            #expect(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))) == [1, 2])
        }

        private func route(
            uid: String, selection: AudioDeviceSelection, match: ResolvedInputDevice.Match = .exact,
            requestedAt: CMTime = .invalid
        ) -> TimestampedInputRoute {
            TimestampedInputRoute(
                device: ResolvedInputDevice(uid: uid, selection: selection, match: match),
                capacitySamples: 16_000, requestedAt: requestedAt, onUnboundGraph: { _ in })
        }

        private func direct(
            _ route: TimestampedInputRoute, defaultID: AudioDeviceID, kind: InputDeviceKind = .device,
            bluetoothTransport: UInt32 = kAudioDeviceTransportTypeBluetooth,
            preference: @Sendable (String) -> Bool = { _ in false }
        ) throws(EngineFailure) -> (id: AudioDeviceID, uid: String, notBefore: CMTime?)? {
            let devices = InputDeviceReader(
                inputUID: { inputUIDs[$0] },
                deviceID: { uid in inputUIDs.first(where: { $0.value == uid })?.key },
                defaultInputID: { defaultID }, kind: { _ in kind }, isBluetooth: { $0 == bluetoothID })
            return try DirectInputTarget.authorizedTimestamped(
                for: route.selection, route: route, prefersDirectBluetooth: preference, devices: devices,
                transport: { $0 == bluetoothID ? bluetoothTransport : transports[$0] })
        }
    }
#endif
