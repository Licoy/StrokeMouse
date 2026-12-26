import CoreGraphics
import Darwin
import XCTest
@testable import StrokeMouse

/// Exercises the real C bridge against a fake MultitouchSupport dylib that is
/// compiled on the fly, so symbol-fallback paths run through `dlsym`.
final class MultitouchDeviceBridgeTests: XCTestCase {
    private static let fakeSource = """
    #include <CoreFoundation/CoreFoundation.h>
    #include <stdbool.h>
    #include <stddef.h>
    #include <stdint.h>

    typedef struct { float x, y; } P;
    typedef struct { P position, velocity; } V;
    typedef struct {
        int32_t frame; double timestamp; int32_t pathIndex; uint32_t state;
        int32_t fingerID; int32_t handID; V normalizedVector; float zTotal;
        int32_t reserved9; float angle; float majorAxis; float minorAxis;
        V absoluteVector; int32_t reserved14; int32_t reserved15;
        float zDensity;
    } T;
    typedef void (*CB)(void *, T *, size_t, double, size_t, void *);
    typedef struct {
        int32_t width, height, family; bool builtIn;
        CB callback; void *refcon; bool running;
    } D;

    static D devices[4] = {
        {12480, 7680, 109, true, 0, 0, false},
        {5152, 9056, 112, false, 0, 0, false},
        {0, 0, 0, false, 0, 0, false},
        {5152, 9056, 112, false, 0, 0, false},
    };
    static int mask = 0;
    static int failedStarts = 0;
    static D retired;
    static D *retiredDevice;
    static int starts = 0, stops = 0, unregisters = 0;

    void FakeMT_SetMask(int value) { mask = value; }
    void FakeMT_FailStarts(int value) { failedStarts = value; }
    void FakeMT_EmitRetired(void) {
        if (retired.callback) retired.callback(retiredDevice, NULL, 0, 2, 0, retired.refcon);
    }
    int FakeMT_Starts(void) { return starts; }
    int FakeMT_Stops(void) { return stops; }
    int FakeMT_Unregisters(void) { return unregisters; }
    bool FakeMT_HasCallback(int index) { return devices[index].callback != 0; }
    void FakeMT_Emit(int index, double ts, float x, float y) {
        D *d = &devices[index];
        if (d->callback == 0) return;
        T touch = {0};
        touch.state = 4; touch.pathIndex = 1;
        touch.normalizedVector.position.x = x;
        touch.normalizedVector.position.y = y;
        d->callback(d, &touch, 1, ts, 0, d->refcon);
    }

    void *MTDeviceCreateDefault(void) {
        for (int i = 0; i < 4; i++) if (mask & (1 << i)) return &devices[i];
        return 0;
    }
    #ifndef NO_LIST
    CFArrayRef MTDeviceCreateList(void) {
        const void *values[4]; CFIndex n = 0;
        for (int i = 0; i < 4; i++) if (mask & (1 << i)) values[n++] = &devices[i];
        return CFArrayCreate(NULL, values, n, NULL);
    }
    #endif
    #ifndef NO_FAMILY
    int32_t MTDeviceGetFamilyID(void *d, int32_t *f) { *f = ((D *)d)->family; return 0; }
    bool MTDeviceIsBuiltIn(void *d) { return ((D *)d)->builtIn; }
    #endif
    void MTDeviceRelease(void *d) {}
    bool MTRegisterContactFrameCallbackWithRefcon(void *d, CB cb, void *r) {
        if (failedStarts & (16 << ((D *)d - devices))) return false;
        ((D *)d)->callback = cb; ((D *)d)->refcon = r; return true;
    }
    bool MTUnregisterContactFrameCallback(void *d, CB cb) {
        retiredDevice = d; retired = *(D *)d;
        ((D *)d)->callback = 0; unregisters++; return true;
    }
    void MTDeviceStart(void *d, int mode) {
        ((D *)d)->running = !(failedStarts & (1 << ((D *)d - devices)));
        starts++;
    }
    void MTDeviceStop(void *d) { ((D *)d)->running = false; stops++; }
    bool MTDeviceIsRunning(void *d) { return ((D *)d)->running; }
    int32_t MTDeviceGetSensorSurfaceDimensions(void *d, int32_t *w, int32_t *h) {
        *w = ((D *)d)->width; *h = ((D *)d)->height; return 0;
    }
    """

    private static let bothDevices: Int32 = 0b011
    private static let trackpadOnly: Int32 = 0b001
    private static let mouseOnly: Int32 = 0b010

    private static var libraryCache: [String: String] = [:]
    private static let cacheLock = NSLock()

    private var openHandles: [UnsafeMutableRawPointer] = []

    override func tearDown() {
        for handle in openHandles { dlclose(handle) }
        openHandles = []
        super.tearDown()
    }

    // MARK: Classification

    func testDeviceKindClassification() {
        func kind(_ builtIn: Bool, _ family: Int32, _ w: Int32, _ h: Int32)
            -> Int
        {
            Int(SMTrackpadClassifyDevice(builtIn, family, w, h))
        }
        let trackpad = Int(SMTrackpadDeviceKindTrackpad)
        let mouse = Int(SMTrackpadDeviceKindMagicMouse)
        XCTAssertEqual(kind(true, 109, 12480, 7680), trackpad)
        XCTAssertEqual(kind(false, 112, 5152, 9056), mouse)
        XCTAssertEqual(kind(false, 113, 5000, 4000), mouse)
        XCTAssertEqual(kind(false, 0, 5000, 9000), mouse)
        XCTAssertEqual(kind(false, 0, 9000, 5000), trackpad)
        XCTAssertEqual(kind(false, 109, 12480, 7680), trackpad)
        // Built-in always wins, even with a tall sensor or mouse family.
        XCTAssertEqual(kind(true, 112, 5152, 9056), trackpad)
    }

    // MARK: Frames

    func testSameKindDevicesHaveDistinctStableIDsWithoutSenderMetadata() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(0b1010)
        let frames = LockedFrames()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path, makeMonitor: { _ in NoopMonitor() }
        )
        try source.start(onFrame: frames.append, onFailure: { XCTFail("\($0)") })
        defer { source.stop() }
        for device: Int32 in [1, 3, 1] { fake.emit(device: device, x: 0.5, y: 0.5) }
        let received = frames.values
        XCTAssertEqual(received.map(\.device), [.magicMouse, .magicMouse, .magicMouse])
        let ids = received.map(\.deviceID)
        XCTAssertFalse(ids.contains(0))
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertEqual(ids.first, ids.last)
        XCTAssertTrue(received.allSatisfy { $0.senderID == nil })
    }

    func testSyntheticPressDoesNotProveHIDSenderIdentity() throws {
        let event = try XCTUnwrap(CGEvent(
            mouseEventSource: nil, mouseType: .leftMouseDown,
            mouseCursorPosition: .zero, mouseButton: .left
        ))
        let available = SMTrackpadPrepareEventSender()
        XCTAssertEqual(SMTrackpadPrepareEventSender(), available)
        XCTAssertEqual(SMTrackpadEventSenderID(event), 0)
    }

    func testFramesCarryDeviceKindAndSurfaceAspect() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(Self.bothDevices)
        let frames = LockedFrames()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path,
            makeMonitor: { _ in NoopMonitor() }
        )
        try source.start(onFrame: frames.append, onFailure: { _ in })
        defer { source.stop() }

        fake.emit(device: 0, x: 0.25, y: 0.5)
        fake.emit(device: 1, x: 0.75, y: 0.5)

        let received = frames.values
        XCTAssertEqual(received.count, 2)
        guard received.count == 2 else { return }
        XCTAssertEqual(received[0].device, .trackpad)
        XCTAssertEqual(received[0].surfaceAspect, 7680.0 / 12480.0, accuracy: 1e-9)
        XCTAssertEqual(received[1].device, .magicMouse)
        XCTAssertEqual(received[1].surfaceAspect, 9056.0 / 5152.0, accuracy: 1e-9)
        XCTAssertEqual(received[1].contacts.first?.position.x ?? 0, 0.75, accuracy: 1e-6)
    }

    func testInvalidDeviceIsSkippedWithoutFailingBridge() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(0b111)
        var error = SMTrackpadBridgeError()
        let bridge = fake.path.withCString { SMTrackpadBridgeCreate($0, &error) }
        XCTAssertNotNil(bridge)
        XCTAssertEqual(SMTrackpadBridgeDeviceCount(bridge), 2)
        SMTrackpadBridgeDestroy(bridge)
    }

    func testInitialStartDistinguishesNoDeviceFromInvalidDimensions() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        let failures: [(Int32, MultitouchSupportAdapterError)] = [
            (0, .deviceUnavailable), (0b100, .invalidDimensions),
        ]
        for (mask, failure) in failures {
            fake.setMask(mask)
            let source = CMultitouchSupportFrameSource(
                frameworkPath: fake.path,
                makeMonitor: { _ in NoopMonitor() }
            )
            XCTAssertThrowsError(
                try source.start(onFrame: { _ in }, onFailure: { _ in })
            ) { error in
                XCTAssertEqual(
                    error as? MultitouchSupportAdapterError,
                    failure
                )
            }
        }
    }

    func testStopUnregistersAndStopsEveryDevice() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(Self.bothDevices)
        let frames = LockedFrames()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path,
            makeMonitor: { _ in NoopMonitor() }
        )
        try source.start(onFrame: frames.append, onFailure: { _ in })
        let stopsBefore = fake.stops
        let unregistersBefore = fake.unregisters
        XCTAssertTrue(fake.hasCallback(0))
        XCTAssertTrue(fake.hasCallback(1))

        source.stop()

        XCTAssertEqual(fake.stops - stopsBefore, 2)
        XCTAssertEqual(fake.unregisters - unregistersBefore, 2)
        XCTAssertFalse(fake.hasCallback(0))
        XCTAssertFalse(fake.hasCallback(1))
        fake.emit(device: 0, x: 0.1, y: 0.1)
        XCTAssertTrue(frames.values.isEmpty)
    }

    // MARK: Optional symbols

    func testProbeSucceedsWithoutOptionalSymbols() throws {
        for variant in [FakeVariant.noList, .noFamily, .minimal] {
            let fake = try FakeLibrary(variant: variant, test: self)
            XCTAssertNoThrow(
                try MultitouchSupportBridgeProbe.verify(frameworkPath: fake.path)
            )
        }
    }

    func testMissingListFallsBackToDefaultDeviceAsTrackpad() throws {
        let fake = try FakeLibrary(variant: .noList, test: self)
        // The default device is the mouse-shaped one: it must still be
        // reported as a trackpad on the fallback path.
        fake.setMask(Self.mouseOnly)
        let frames = LockedFrames()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path,
            makeMonitor: { _ in NoopMonitor() }
        )
        try source.start(onFrame: frames.append, onFailure: { _ in })
        defer { source.stop() }

        fake.emit(device: 1, x: 0.5, y: 0.5)
        XCTAssertEqual(frames.values.first?.device, .trackpad)
        XCTAssertEqual(
            frames.values.first?.surfaceAspect ?? 0,
            9056.0 / 5152.0,
            accuracy: 1e-9
        )
    }

    func testMissingFamilyOrBuiltInTreatsEveryDeviceAsTrackpad() throws {
        let fake = try FakeLibrary(variant: .noFamily, test: self)
        fake.setMask(Self.bothDevices)
        let frames = LockedFrames()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path,
            makeMonitor: { _ in NoopMonitor() }
        )
        try source.start(onFrame: frames.append, onFailure: { _ in })
        defer { source.stop() }

        fake.emit(device: 0, x: 0.5, y: 0.5)
        fake.emit(device: 1, x: 0.5, y: 0.5)
        XCTAssertEqual(frames.values.map(\.device), [.trackpad, .trackpad])
    }

    // MARK: Rebuild on device change

    func testEmptyStartAndDisconnectOnlyRecoverOnRealDeviceChanges() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        let monitors = MonitorFactory()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path, makeMonitor: monitors.make
        )
        let delivery = DispatchQueue(label: "test.multitouch.reconnect")
        let adapter = MultitouchSupportAdapter(source: source, deliveryQueue: delivery)
        let frames = LockedFrames()
        try adapter.start(
            onFrame: frames.append, onDeviceChange: frames.change,
            onFailure: { XCTFail("\($0)") }
        )
        defer { adapter.stop() }
        XCTAssertEqual(adapter.deviceState, .waitingForDevices)
        XCTAssertTrue(adapter.isRunning)
        XCTAssertNil(adapter.lastFailure)
        fake.setMask(Self.mouseOnly)
        XCTAssertFalse(source.hasBridge)
        monitors.fire()
        XCTAssertEqual(adapter.deviceState, .listening)
        fake.emit(device: 1, x: 0.6, y: 0.5)
        delivery.sync {}
        fake.setMask(0)
        monitors.fire()
        XCTAssertEqual(adapter.deviceState, .waitingForDevices)
        XCTAssertFalse(source.hasBridge)
        fake.setMask(Self.trackpadOnly)
        monitors.fire()
        fake.emit(device: 0, x: 0.5, y: 0.5)
        delivery.sync {}
        XCTAssertEqual(frames.changes, [.waitingForDevices, .listening, .waitingForDevices, .listening])
        XCTAssertEqual(frames.countsAtChange, [0, 0, 1, 1])
        XCTAssertEqual(frames.values.map(\.device), [.magicMouse, .trackpad])
    }

    func testReplacementInvalidatesQueuedFramesAndRetiredCallbacks() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(Self.mouseOnly)
        let monitors = MonitorFactory()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path, makeMonitor: monitors.make
        )
        let delivery = DispatchQueue(label: "test.multitouch.switch")
        let adapter = MultitouchSupportAdapter(source: source, deliveryQueue: delivery)
        let frames = LockedFrames()
        try adapter.start(
            onFrame: frames.append, onDeviceChange: frames.change,
            onFailure: { XCTFail("\($0)") }
        )
        defer { adapter.stop() }
        delivery.suspend()
        fake.emit(device: 1, x: 0.6, y: 0.5)
        fake.setMask(Self.bothDevices)
        monitors.fire()
        fake.emitRetired()
        fake.emit(device: 0, x: 0.5, y: 0.5)
        delivery.resume()
        delivery.sync {}
        XCTAssertEqual(frames.changes, [.listening, .listening])
        XCTAssertEqual(frames.countsAtChange, [0, 0])
        XCTAssertEqual(frames.values.map(\.device), [.trackpad])
        let previous = try XCTUnwrap(monitors.onChange)
        adapter.stop()
        fake.emitRetired()
        try adapter.start { _ in XCTFail("Frame from retired device") }
        let starts = fake.starts
        previous()
        fake.emitRetired()
        delivery.sync {}
        XCTAssertEqual(fake.starts, starts)
    }

    func testPartialFailuresKeepTrackpadAndFatalRebuildLatchesFailure() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(0b101)
        let monitors = MonitorFactory()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path, makeMonitor: monitors.make
        )
        let delivery = DispatchQueue(label: "test.multitouch.failure")
        let adapter = MultitouchSupportAdapter(source: source, deliveryQueue: delivery)
        let frames = LockedFrames()
        try adapter.start(
            onFrame: frames.append, onDeviceChange: frames.change,
            onFailure: { error in
                XCTAssertEqual(error, .startFailed)
                frames.failureCount += 1
            }
        )
        defer { adapter.stop() }
        XCTAssertEqual(adapter.deviceState, .degraded(.invalidDimensions))
        fake.setMask(Self.bothDevices)
        for failure: Int32 in [0b10, 0b100000] { // Start and registration failures.
            fake.failStarts(failure)
            monitors.fire()
            XCTAssertEqual(adapter.deviceState, .degraded(.startFailed))
            XCTAssertTrue(fake.hasCallback(0))
            XCTAssertFalse(fake.hasCallback(1))
        }
        fake.emit(device: 0, x: 0.5, y: 0.5)
        delivery.sync {}
        XCTAssertEqual(frames.values.map(\.device), [.trackpad])
        fake.failStarts(Self.bothDevices)
        monitors.fire()
        delivery.sync {}
        XCTAssertEqual(frames.failureCount, 1)
        XCTAssertEqual(adapter.lastFailure, .startFailed)
        XCTAssertFalse(adapter.isRunning)
        XCTAssertNil(adapter.deviceState)
        XCTAssertFalse(fake.hasCallback(0))
        XCTAssertFalse(fake.hasCallback(1))
        let starts = fake.starts
        fake.failStarts(0)
        monitors.fire()
        XCTAssertThrowsError(try adapter.start { _ in })
        XCTAssertEqual(fake.starts, starts)
    }

    func testMonitorInstallationFailureDoesNotLeaveRunningBridge() {
        let monitors = MonitorFactory()
        let failure = MultitouchSupportAdapterError.resourceUnavailable("notification-port")
        monitors.startError = failure
        let source = CMultitouchSupportFrameSource(makeMonitor: monitors.make)
        let adapter = MultitouchSupportAdapter(source: source)
        XCTAssertThrowsError(try adapter.start(
            onFrame: { _ in XCTFail("Unexpected frame") },
            onDeviceChange: { _ in XCTFail("Unexpected device state") },
            onFailure: { _ in XCTFail("Start errors must be synchronous") }
        )) { XCTAssertEqual($0 as? MultitouchSupportAdapterError, failure) }
        XCTAssertFalse(source.hasBridge)
        XCTAssertFalse(adapter.isRunning)
        XCTAssertEqual(adapter.lastFailure, failure)
        XCTAssertEqual(monitors.stopCount, 1)
    }

    func testDeviceChangeRebuildsBridgeAndPicksUpNewDevice() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(Self.trackpadOnly)
        let frames = LockedFrames()
        let monitors = MonitorFactory()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path,
            makeMonitor: monitors.make
        )
        try source.start(onFrame: frames.append, onFailure: { _ in })
        defer { source.stop() }
        XCTAssertFalse(fake.hasCallback(1))

        fake.setMask(Self.bothDevices)
        monitors.fire()

        XCTAssertTrue(source.hasBridge)
        fake.emit(device: 1, x: 0.5, y: 0.5)
        XCTAssertEqual(frames.values.last?.device, .magicMouse)
    }

    func testRebuildWithoutDevicesDoesNotFailAndRecoversOnNextChange() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(Self.trackpadOnly)
        let frames = LockedFrames()
        let failures = LockedFrames()
        let monitors = MonitorFactory()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path,
            makeMonitor: monitors.make
        )
        try source.start(
            onFrame: frames.append,
            onFailure: { _ in failures.failureCount += 1 }
        )
        defer { source.stop() }

        fake.setMask(0)
        monitors.fire()
        XCTAssertFalse(source.hasBridge)
        XCTAssertEqual(failures.failureCount, 0)
        XCTAssertFalse(fake.hasCallback(0))

        // Still running: the next notification rebuilds, no timer retries.
        fake.setMask(Self.bothDevices)
        monitors.fire()
        XCTAssertTrue(source.hasBridge)
        fake.emit(device: 0, x: 0.5, y: 0.5)
        XCTAssertEqual(frames.values.count, 1)
    }

    func testStopStopsMonitorAndIgnoresLaterChanges() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(Self.trackpadOnly)
        let monitors = MonitorFactory()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path,
            makeMonitor: monitors.make
        )
        try source.start(onFrame: { _ in }, onFailure: { _ in })
        XCTAssertEqual(monitors.startCount, 1)

        source.stop()
        XCTAssertEqual(monitors.stopCount, 1)
        let startsBefore = fake.starts
        monitors.fire()
        XCTAssertFalse(source.hasBridge)
        XCTAssertEqual(fake.starts, startsBefore)
    }

    func testFailedInitialStartDoesNotStartMonitor() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        fake.setMask(0)
        let monitors = MonitorFactory()
        let source = CMultitouchSupportFrameSource(
            frameworkPath: fake.path,
            makeMonitor: monitors.make
        )
        XCTAssertThrowsError(
            try source.start(onFrame: { _ in }, onFailure: { _ in })
        )
        XCTAssertEqual(monitors.startCount, 0)
    }

    // MARK: Monitor debounce

    func testMonitorCoalescesBurstIntoOneCallback() throws {
        let fired = LockedFrames()
        let delivered = expectation(description: "one callback")
        let monitor = MultitouchDeviceMonitor(debounce: 0.05) {
            fired.failureCount += 1
            delivered.fulfill()
        }
        try monitor.start()
        defer { monitor.stop() }

        for _ in 0..<5 { monitor.deviceSetDidChange() }
        wait(for: [delivered], timeout: 1)
        let settled = expectation(description: "settle")
        settled.isInverted = true
        wait(for: [settled], timeout: 0.2)
        XCTAssertEqual(fired.failureCount, 1)
    }

    func testMonitorStopCancelsPendingChange() throws {
        let delivered = expectation(description: "no callback after stop")
        delivered.isInverted = true
        let monitor = MultitouchDeviceMonitor(debounce: 0.05) {
            delivered.fulfill()
        }
        try monitor.start()
        monitor.deviceSetDidChange()
        monitor.stop()
        wait(for: [delivered], timeout: 0.25)
    }

    func testAdapterPassesDeviceAndAspectThrough() throws {
        let source = StubSource()
        let adapter = MultitouchSupportAdapter(
            source: source,
            deliveryQueue: DispatchQueue(label: "MultitouchDeviceBridgeTests")
        )
        let delivered = expectation(description: "frame")
        let received = LockedFrames()
        try adapter.start { frame in
            received.append(frame)
            delivered.fulfill()
        }
        let expected = TrackpadTouchFrame(
            timestamp: 1,
            contacts: [],
            device: .magicMouse,
            deviceID: 21,
            senderID: 42,
            surfaceAspect: 1.75
        )
        source.emit(expected)
        wait(for: [delivered], timeout: 1)
        XCTAssertEqual(received.values, [expected])
        XCTAssertEqual(received.values.first?.device, .magicMouse)
        XCTAssertEqual(TrackpadTouchFrame(timestamp: 0, contacts: []).device, .trackpad)
        XCTAssertEqual(TrackpadTouchFrame(timestamp: 0, contacts: []).surfaceAspect, 1)
    }

    // MARK: Fake framework

    enum FakeVariant: String {
        case full
        case noList = "NO_LIST"
        case noFamily = "NO_FAMILY"
        case minimal = "NO_LIST NO_FAMILY"

        var fixtureName: String {
            switch self {
            case .full: return "MTFixtureFull"
            case .noList: return "MTFixtureNoList"
            case .noFamily: return "MTFixtureNoFamily"
            case .minimal: return "MTFixtureMinimal"
            }
        }
    }

    fileprivate final class FakeLibrary {
        let path: String
        private let handle: UnsafeMutableRawPointer
        private let setMaskFn: @convention(c) (Int32) -> Void
        let failStarts: @convention(c) (Int32) -> Void
        let emitRetired: @convention(c) () -> Void
        private let startsFn: @convention(c) () -> Int32
        private let stopsFn: @convention(c) () -> Int32
        private let unregistersFn: @convention(c) () -> Int32
        private let hasCallbackFn: @convention(c) (Int32) -> Bool
        private let emitFn: @convention(c) (Int32, Double, Float, Float) -> Void

        init(variant: FakeVariant, test: MultitouchDeviceBridgeTests) throws {
            path = try MultitouchDeviceBridgeTests.buildLibrary(variant)
            let handle = try XCTUnwrap(
                dlopen(path, RTLD_NOW | RTLD_LOCAL),
                "Cannot load fixture: \(dlerror().map { String(cString: $0) } ?? "unknown error")"
            )
            self.handle = handle
            test.openHandles.append(handle)
            func symbol<T>(_ name: String, as _: T.Type) throws -> T {
                let address = try XCTUnwrap(dlsym(handle, name), "Missing fixture symbol \(name)")
                return unsafeBitCast(address, to: T.self)
            }
            setMaskFn = try symbol("FakeMT_SetMask", as: (@convention(c) (Int32) -> Void).self)
            failStarts = try symbol("FakeMT_FailStarts", as: (@convention(c) (Int32) -> Void).self)
            emitRetired = try symbol("FakeMT_EmitRetired", as: (@convention(c) () -> Void).self)
            startsFn = try symbol("FakeMT_Starts", as: (@convention(c) () -> Int32).self)
            stopsFn = try symbol("FakeMT_Stops", as: (@convention(c) () -> Int32).self)
            unregistersFn = try symbol("FakeMT_Unregisters", as: (@convention(c) () -> Int32).self)
            hasCallbackFn = try symbol("FakeMT_HasCallback", as: (@convention(c) (Int32) -> Bool).self)
            emitFn = try symbol("FakeMT_Emit", as: (@convention(c) (Int32, Double, Float, Float) -> Void).self)
            failStarts(0)
            setMask(0)
        }

        func setMask(_ mask: Int32) { setMaskFn(mask) }
        var starts: Int { Int(startsFn()) }
        var stops: Int { Int(stopsFn()) }
        var unregisters: Int { Int(unregistersFn()) }
        func hasCallback(_ index: Int32) -> Bool { hasCallbackFn(index) }
        func emit(device: Int32, x: Float, y: Float) {
            emitFn(device, 1, x, y)
        }
    }

    private static func buildLibrary(_ variant: FakeVariant) throws -> String {
        // Sandboxed test hosts cannot execute xcrun. This opt-in mode only
        // accepts the four named fixtures inside the signed test bundle.
        if ProcessInfo.processInfo.environment["STROKEMOUSE_PREBUILT_MT_FIXTURES"] == "1" {
            let bundle = Bundle(for: MultitouchDeviceBridgeTests.self)
            let resource = try XCTUnwrap(bundle.url(
                forResource: variant.fixtureName, withExtension: "dylib"
            ))
            let root = bundle.bundleURL.resolvingSymlinksInPath()
            let expected = root.appendingPathComponent("Contents/Resources")
                .appendingPathComponent(variant.fixtureName + ".dylib")
            guard resource.resolvingSymlinksInPath().path == expected.path else {
                throw CocoaError(.fileReadNoPermission)
            }
            return expected.path
        }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = libraryCache[variant.rawValue] { return cached }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StrokeMouseFakeMT-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let sourcePath = directory.appendingPathComponent("fake.c").path
        let libraryPath = directory.appendingPathComponent("libfake.dylib").path
        try fakeSource.write(toFile: sourcePath, atomically: true, encoding: .utf8)

        var arguments = ["clang", "-dynamiclib", "-framework", "CoreFoundation"]
        if variant != .full {
            arguments += variant.rawValue.split(separator: " ").map { "-D\($0)" }
        }
        arguments += ["-o", libraryPath, sourcePath]
        try runFixtureTool("/usr/bin/xcrun", arguments)
        try runFixtureTool("/usr/bin/codesign", ["--force", "--sign", "-", libraryPath])
        libraryCache[variant.rawValue] = libraryPath
        return libraryPath
    }

    private static func runFixtureTool(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw NSError(
                domain: "MultitouchDeviceBridgeTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey:
                    "\(path) failed: \(String(decoding: data, as: UTF8.self))"]
            )
        }
    }
}

private final class LockedFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TrackpadTouchFrame] = []
    private var failures = 0
    private var states: [MultitouchDeviceState] = []
    private var counts: [Int] = []

    var changes: [MultitouchDeviceState] { lock.withLock { states } }
    var countsAtChange: [Int] { lock.withLock { counts } }

    @Sendable func change(_ state: MultitouchDeviceState) {
        lock.withLock {
            states.append(state)
            counts.append(storage.count)
        }
    }

    var values: [TrackpadTouchFrame] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var failureCount: Int {
        get { lock.lock(); defer { lock.unlock() }; return failures }
        set { lock.lock(); defer { lock.unlock() }; failures = newValue }
    }

    @Sendable func append(_ frame: TrackpadTouchFrame) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(frame)
    }
}

private final class NoopMonitor: MultitouchDeviceMonitoring, @unchecked Sendable {
    func start() {}
    func stop() {}
}

private final class MonitorFactory: @unchecked Sendable {
    private final class Monitor: MultitouchDeviceMonitoring, @unchecked Sendable {
        let owner: MonitorFactory
        init(owner: MonitorFactory) { self.owner = owner }
        func start() throws {
            owner.startCount += 1
            if let error = owner.startError { throw error }
        }
        func stop() { owner.stopCount += 1 }
    }

    var startCount = 0
    var stopCount = 0
    var startError: MultitouchSupportAdapterError?
    private(set) var onChange: (@Sendable () -> Void)?

    func make(
        _ onChange: @escaping @Sendable () -> Void
    ) -> MultitouchDeviceMonitoring {
        self.onChange = onChange
        return Monitor(owner: self)
    }

    func fire() { onChange?() }
}

private final class StubSource: MultitouchSupportFrameSource, @unchecked Sendable {
    private var onFrame: (@Sendable (TrackpadTouchFrame) -> Void)?

    func start(
        onFrame: @escaping @Sendable (TrackpadTouchFrame) -> Void,
        devices: MultitouchDeviceObservation,
        onFailure: @escaping @Sendable (MultitouchSupportAdapterError) -> Void
    ) throws {
        self.onFrame = onFrame
    }

    func stop() { onFrame = nil }
    func emit(_ frame: TrackpadTouchFrame) { onFrame?(frame) }
}
