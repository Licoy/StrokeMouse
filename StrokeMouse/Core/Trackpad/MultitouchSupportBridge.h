#ifndef MultitouchSupportBridge_h
#define MultitouchSupportBridge_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int32_t SMTrackpadBridgeErrorCode;
enum {
    SMTrackpadBridgeErrorCodeNone = 0,
    SMTrackpadBridgeErrorCodeFrameworkUnavailable = 1,
    SMTrackpadBridgeErrorCodeMissingSymbol = 2,
    SMTrackpadBridgeErrorCodeDeviceUnavailable = 3,
    SMTrackpadBridgeErrorCodeInvalidDimensions = 4,
    SMTrackpadBridgeErrorCodeStartFailed = 5,
    SMTrackpadBridgeErrorCodeInvalidFrame = 6,
    SMTrackpadBridgeErrorCodeResourceUnavailable = 7,
};

typedef struct {
    SMTrackpadBridgeErrorCode code;
    int32_t status;
    const char *detail;
} SMTrackpadBridgeError;

typedef int32_t SMTrackpadContactPhase;
enum {
    SMTrackpadContactPhaseBegan = 0,
    SMTrackpadContactPhaseMoved = 1,
    SMTrackpadContactPhaseResting = 2,
    SMTrackpadContactPhaseEnded = 3,
    SMTrackpadContactPhaseCancelled = 4,
};

typedef struct {
    int64_t identifier;
    SMTrackpadContactPhase phase;
    double x;
    double y;
} SMTrackpadContact;

typedef int32_t SMTrackpadDeviceKind;
enum {
    SMTrackpadDeviceKindTrackpad = 0,
    SMTrackpadDeviceKindMagicMouse = 1,
};

typedef struct SMTrackpadBridge SMTrackpadBridge;

/// `deviceKind` and `surfaceAspect` (sensor height / width) describe the
/// device that produced the frame.
typedef void (*SMTrackpadFrameCallback)(
    void *context,
    SMTrackpadDeviceKind deviceKind,
    double surfaceAspect,
    double timestamp,
    const SMTrackpadContact *contacts,
    size_t contactCount
);

typedef void (*SMTrackpadFailureCallback)(
    void *context,
    SMTrackpadBridgeErrorCode code
);

/// Magic Mouse is a non-built-in device whose family is 112/113 or whose
/// sensor is taller than wide; everything else is a trackpad.
SMTrackpadDeviceKind SMTrackpadClassifyDevice(
    bool isBuiltIn,
    int32_t familyID,
    int32_t width,
    int32_t height
);

/// Verifies that the framework can be opened and every required symbol resolves.
/// MTDeviceCreateList, MTDeviceGetFamilyID and MTDeviceIsBuiltIn are optional.
/// The framework is deliberately left loaded for the process lifetime.
bool SMTrackpadBridgeProbe(
    const char *frameworkPath,
    SMTrackpadBridgeError *error
);

/// Enumerates every multitouch device (falls back to the default device when
/// the list symbol is missing) and keeps those with valid sensor dimensions.
/// Reports DeviceUnavailable when none is usable.
SMTrackpadBridge *SMTrackpadBridgeCreate(
    const char *frameworkPath,
    SMTrackpadBridgeError *error
);

/// Registers the refcon callback, starts the device, and verifies running state.
bool SMTrackpadBridgeStart(
    SMTrackpadBridge *bridge,
    SMTrackpadFrameCallback frameCallback,
    SMTrackpadFailureCallback failureCallback,
    void *context,
    SMTrackpadBridgeError *error
);

/// Stops delivery, unregisters the callback, and waits for callbacks in flight.
void SMTrackpadBridgeStop(SMTrackpadBridge *bridge);
bool SMTrackpadBridgeIsRunning(SMTrackpadBridge *bridge);
/// Number of usable devices the bridge will start.
size_t SMTrackpadBridgeDeviceCount(SMTrackpadBridge *bridge);

/// Stops and releases the device. The dlopen handle remains loaded intentionally.
void SMTrackpadBridgeDestroy(SMTrackpadBridge *bridge);

#ifdef __cplusplus
}
#endif

#endif
