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

    static D devices[3] = {
        {12480, 7680, 109, true, 0, 0, false},
        {5152, 9056, 112, false, 0, 0, false},
        {0, 0, 0, false, 0, 0, false},
    };
    static int mask = 0;
    static int starts = 0, stops = 0, unregisters = 0;

    void FakeMT_SetMask(int value) { mask = value; }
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
        for (int i = 0; i < 3; i++) if (mask & (1 << i)) return &devices[i];
        return 0;
    }
    #ifndef NO_LIST
    CFArrayRef MTDeviceCreateList(void) {
        const void *values[3]; CFIndex n = 0;
        for (int i = 0; i < 3; i++) if (mask & (1 << i)) values[n++] = &devices[i];
        return CFArrayCreate(NULL, values, n, NULL);
    }
    #endif
    #ifndef NO_FAMILY
    int32_t MTDeviceGetFamilyID(void *d, int32_t *f) { *f = ((D *)d)->family; return 0; }
    bool MTDeviceIsBuiltIn(void *d) { return ((D *)d)->builtIn; }
    #endif
    void MTDeviceRelease(void *d) {}
    void MTRegisterContactFrameCallbackWithRefcon(void *d, CB cb, void *r) {
        ((D *)d)->callback = cb; ((D *)d)->refcon = r;
    }
    void MTUnregisterContactFrameCallback(void *d, CB cb) {
        ((D *)d)->callback = 0; unregisters++;
    }
    void MTDeviceStart(void *d, int mode) { ((D *)d)->running = true; starts++; }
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

    func testNoUsableDeviceReportsDeviceUnavailable() throws {
        let fake = try FakeLibrary(variant: .full, test: self)
        for mask: Int32 in [0, 0b100] {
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
                    .deviceUnavailable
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

    func testMonitorCoalescesBurstIntoOneCallback() {
        let fired = LockedFrames()
        let delivered = expectation(description: "one callback")
        let monitor = MultitouchDeviceMonitor(debounce: 0.05) {
            fired.failureCount += 1
            delivered.fulfill()
        }
        monitor.start()
        defer { monitor.stop() }

        for _ in 0..<5 { monitor.deviceSetDidChange() }
        wait(for: [delivered], timeout: 1)
        let settled = expectation(description: "settle")
        settled.isInverted = true
        wait(for: [settled], timeout: 0.2)
        XCTAssertEqual(fired.failureCount, 1)
    }

    func testMonitorStopCancelsPendingChange() {
        let delivered = expectation(description: "no callback after stop")
        delivered.isInverted = true
        let monitor = MultitouchDeviceMonitor(debounce: 0.05) {
            delivered.fulfill()
        }
        monitor.start()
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
    }

    fileprivate final class FakeLibrary {
        let path: String
        private let handle: UnsafeMutableRawPointer
        private let setMask: @convention(c) (Int32) -> Void
        private let startsFn: @convention(c) () -> Int32
        private let stopsFn: @convention(c) () -> Int32
        private let unregistersFn: @convention(c) () -> Int32
        private let hasCallbackFn: @convention(c) (Int32) -> Bool
        private let emitFn: @convention(c) (Int32, Double, Float, Float) -> Void

        init(variant: FakeVariant, test: MultitouchDeviceBridgeTests) throws {
            path = try MultitouchDeviceBridgeTests.buildLibrary(variant)
            guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                let reason = String(cString: dlerror())
                throw XCTSkip("Cannot load fake MultitouchSupport: \(reason)")
            }
            self.handle = handle
            test.openHandles.append(handle)
            func symbol<T>(_ name: String, as _: T.Type) -> T {
                unsafeBitCast(dlsym(handle, name), to: T.self)
            }
            setMask = symbol("FakeMT_SetMask", as: (@convention(c) (Int32) -> Void).self)
            startsFn = symbol("FakeMT_Starts", as: (@convention(c) () -> Int32).self)
            stopsFn = symbol("FakeMT_Stops", as: (@convention(c) () -> Int32).self)
            unregistersFn = symbol("FakeMT_Unregisters", as: (@convention(c) () -> Int32).self)
            hasCallbackFn = symbol("FakeMT_HasCallback", as: (@convention(c) (Int32) -> Bool).self)
            emitFn = symbol("FakeMT_Emit", as: (@convention(c) (Int32, Double, Float, Float) -> Void).self)
            setMask(0)
        }

        func setMask(_ mask: Int32) { setMask(mask) }
        var starts: Int { Int(startsFn()) }
        var stops: Int { Int(stopsFn()) }
        var unregisters: Int { Int(unregistersFn()) }
        func hasCallback(_ index: Int32) -> Bool { hasCallbackFn(index) }
        func emit(device: Int32, x: Float, y: Float) {
            emitFn(device, 1, x, y)
        }
    }

    private static func buildLibrary(_ variant: FakeVariant) throws -> String {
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
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardError = pipe
        do { try process.run() } catch {
            throw XCTSkip("Cannot run clang: \(error)")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(
                data: pipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? ""
            throw XCTSkip("Cannot compile fake MultitouchSupport: \(output)")
        }
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", libraryPath]
        try? sign.run()
        sign.waitUntilExit()
        libraryCache[variant.rawValue] = libraryPath
        return libraryPath
    }
}

private final class LockedFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TrackpadTouchFrame] = []
    private var failures = 0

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
        func start() { owner.startCount += 1 }
        func stop() { owner.stopCount += 1 }
    }

    var startCount = 0
    var stopCount = 0
    private var onChange: (@Sendable () -> Void)?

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
        onFailure: @escaping @Sendable (MultitouchSupportAdapterError) -> Void
    ) throws {
        self.onFrame = onFrame
    }

    func stop() { onFrame = nil }
    func emit(_ frame: TrackpadTouchFrame) { onFrame?(frame) }
}
