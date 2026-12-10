#include "MultitouchSupportBridge.h"
#include "MultitouchSupportPrivateABI.h"

#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static const char *const SMDefaultFrameworkPath =
    "/System/Library/PrivateFrameworks/"
    "MultitouchSupport.framework/MultitouchSupport";
enum {
    SMMaximumContactCount = 64,
    SMMaximumDeviceCount = 16,
};

typedef struct {
    void *framework;
    SMPrivateMTDeviceCreateDefault createDefault;
    SMPrivateMTDeviceRelease release;
    SMPrivateMTRegisterCallback registerCallback;
    SMPrivateMTUnregisterCallback unregisterCallback;
    SMPrivateMTDeviceStart start;
    SMPrivateMTDeviceStop stop;
    SMPrivateMTDeviceIsRunning isRunning;
    SMPrivateMTGetDimensions getDimensions;
    // Optional: NULL when the framework does not export them.
    SMPrivateMTDeviceCreateList createList;
    SMPrivateMTDeviceGetFamilyID getFamilyID;
    SMPrivateMTDeviceIsBuiltIn isBuiltIn;
} SMLoader;

/// One entry per usable device. The slot address is the stable refcon handed
/// to the private callback, so it must not move while registered.
typedef struct {
    SMTrackpadBridge *bridge;
    SMPrivateMTDeviceRef device;
    SMTrackpadDeviceKind kind;
    double surfaceAspect;
    bool registered;
} SMDeviceSlot;

struct SMTrackpadBridge {
    SMLoader loader;
    // Exactly one owner is set: the list owns its devices, while the
    // fallback default device is released individually.
    CFArrayRef deviceList;
    SMPrivateMTDeviceRef ownedDefaultDevice;
    SMDeviceSlot *slots;
    size_t slotCount;
    pthread_mutex_t lifecycleLock;
    pthread_mutex_t callbackLock;
    pthread_cond_t callbacksDrained;
    bool started;
    bool acceptingCallbacks;
    size_t callbacksInFlight;
    SMTrackpadFrameCallback frameCallback;
    SMTrackpadFailureCallback failureCallback;
    void *callbackContext;
};

static void SMPrivateFrameCallback(
    SMPrivateMTDeviceRef device,
    SMPrivateMTTouch *touches,
    size_t touchCount,
    double timestamp,
    size_t frame,
    void *refcon
);

static void SMClearError(SMTrackpadBridgeError *error) {
    if (error == NULL) {
        return;
    }
    error->code = SMTrackpadBridgeErrorCodeNone;
    error->status = 0;
    error->detail = NULL;
}

static bool SMFail(
    SMTrackpadBridgeError *error,
    SMTrackpadBridgeErrorCode code,
    int32_t status,
    const char *detail
) {
    if (error != NULL) {
        error->code = code;
        error->status = status;
        error->detail = detail;
    }
    return false;
}

static bool SMLoadSymbol(
    void *framework,
    const char *name,
    void *destination,
    size_t destinationSize,
    SMTrackpadBridgeError *error
) {
    void *symbol = dlsym(framework, name);
    if (symbol == NULL) {
        return SMFail(
            error,
            SMTrackpadBridgeErrorCodeMissingSymbol,
            0,
            name
        );
    }
    if (destinationSize != sizeof(symbol)) {
        return SMFail(
            error,
            SMTrackpadBridgeErrorCodeResourceUnavailable,
            0,
            "function-pointer-size"
        );
    }
    memcpy(destination, &symbol, sizeof(symbol));
    return true;
}

#define SM_LOAD(loader, field, symbol, error) \
    SMLoadSymbol( \
        (loader)->framework, symbol, &(loader)->field, \
        sizeof((loader)->field), error \
    )

static void SMLoadOptionalSymbol(
    void *framework,
    const char *name,
    void *destination,
    size_t destinationSize
) {
    void *symbol = dlsym(framework, name);
    if (symbol != NULL && destinationSize == sizeof(symbol)) {
        memcpy(destination, &symbol, sizeof(symbol));
    }
}

static bool SMLoadOptionalSymbols(SMLoader *loader) {
    SMLoadOptionalSymbol(
        loader->framework, "MTDeviceCreateList",
        &loader->createList, sizeof(loader->createList)
    );
    SMLoadOptionalSymbol(
        loader->framework, "MTDeviceGetFamilyID",
        &loader->getFamilyID, sizeof(loader->getFamilyID)
    );
    SMLoadOptionalSymbol(
        loader->framework, "MTDeviceIsBuiltIn",
        &loader->isBuiltIn, sizeof(loader->isBuiltIn)
    );
    return true;
}

SMTrackpadDeviceKind SMTrackpadClassifyDevice(
    bool isBuiltIn,
    int32_t familyID,
    int32_t width,
    int32_t height
) {
    if (isBuiltIn) {
        return SMTrackpadDeviceKindTrackpad;
    }
    if (familyID == 112 || familyID == 113 || height > width) {
        return SMTrackpadDeviceKindMagicMouse;
    }
    return SMTrackpadDeviceKindTrackpad;
}

static bool SMLoad(
    SMLoader *loader,
    const char *frameworkPath,
    SMTrackpadBridgeError *error
) {
    memset(loader, 0, sizeof(*loader));
    SMClearError(error);
    const char *path = frameworkPath != NULL
        ? frameworkPath
        : SMDefaultFrameworkPath;
    loader->framework = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (loader->framework == NULL) {
        return SMFail(
            error,
            SMTrackpadBridgeErrorCodeFrameworkUnavailable,
            0,
            NULL
        );
    }

    return SM_LOAD(loader, createDefault, "MTDeviceCreateDefault", error)
        && SM_LOAD(loader, release, "MTDeviceRelease", error)
        && SM_LOAD(
            loader,
            registerCallback,
            "MTRegisterContactFrameCallbackWithRefcon",
            error
        )
        && SM_LOAD(
            loader,
            unregisterCallback,
            "MTUnregisterContactFrameCallback",
            error
        )
        && SM_LOAD(loader, start, "MTDeviceStart", error)
        && SM_LOAD(loader, stop, "MTDeviceStop", error)
        && SM_LOAD(loader, isRunning, "MTDeviceIsRunning", error)
        && SM_LOAD(
            loader,
            getDimensions,
            "MTDeviceGetSensorSurfaceDimensions",
            error
        )
        && SMLoadOptionalSymbols(loader);
}

bool SMTrackpadBridgeProbe(
    const char *frameworkPath,
    SMTrackpadBridgeError *error
) {
    SMLoader loader;
    return SMLoad(&loader, frameworkPath, error);
}

static bool SMDimensionsAreValid(
    SMPrivateMTGetDimensions getDimensions,
    SMPrivateMTDeviceRef device,
    int32_t *width,
    int32_t *height,
    int32_t *status
) {
    *width = 0;
    *height = 0;
    *status = getDimensions(device, width, height);
    return *status == 0 && *width > 0 && *height > 0
        && *width <= 1000000 && *height <= 1000000;
}

static void SMFillSlot(
    SMTrackpadBridge *bridge,
    SMDeviceSlot *slot,
    SMPrivateMTDeviceRef device,
    int32_t width,
    int32_t height,
    bool classify
) {
    slot->bridge = bridge;
    slot->device = device;
    slot->surfaceAspect = (double)height / (double)width;
    slot->kind = SMTrackpadDeviceKindTrackpad;
    if (classify && bridge->loader.isBuiltIn != NULL
        && bridge->loader.getFamilyID != NULL) {
        int32_t family = 0;
        if (bridge->loader.getFamilyID(device, &family) != 0) {
            family = 0;
        }
        slot->kind = SMTrackpadClassifyDevice(
            bridge->loader.isBuiltIn(device),
            family,
            width,
            height
        );
    }
}

static void SMReleaseDevices(SMTrackpadBridge *bridge) {
    if (bridge->deviceList != NULL) {
        CFRelease(bridge->deviceList);
        bridge->deviceList = NULL;
    }
    if (bridge->ownedDefaultDevice != NULL) {
        bridge->loader.release(bridge->ownedDefaultDevice);
        bridge->ownedDefaultDevice = NULL;
    }
    free(bridge->slots);
    bridge->slots = NULL;
    bridge->slotCount = 0;
}

static bool SMEnumerateDevices(
    SMTrackpadBridge *bridge,
    SMTrackpadBridgeError *error
) {
    int32_t width = 0;
    int32_t height = 0;
    int32_t status = 0;
    if (bridge->loader.createList != NULL) {
        CFArrayRef list = bridge->loader.createList();
        if (list == NULL) {
            return SMFail(
                error, SMTrackpadBridgeErrorCodeDeviceUnavailable, 0, NULL
            );
        }
        bridge->deviceList = list;
        CFIndex count = CFArrayGetCount(list);
        if (count > SMMaximumDeviceCount) {
            count = SMMaximumDeviceCount;
        }
        if (count <= 0) {
            return SMFail(
                error, SMTrackpadBridgeErrorCodeDeviceUnavailable, 0, NULL
            );
        }
        bridge->slots = calloc((size_t)count, sizeof(SMDeviceSlot));
        if (bridge->slots == NULL) {
            return SMFail(
                error,
                SMTrackpadBridgeErrorCodeResourceUnavailable,
                0,
                "bridge-allocation"
            );
        }
        for (CFIndex index = 0; index < count; index += 1) {
            SMPrivateMTDeviceRef device = (SMPrivateMTDeviceRef)
                CFArrayGetValueAtIndex(list, index);
            // A device with unusable dimensions is skipped, not fatal.
            if (device == NULL
                || !SMDimensionsAreValid(
                    bridge->loader.getDimensions,
                    device,
                    &width,
                    &height,
                    &status
                )) {
                continue;
            }
            SMFillSlot(
                bridge,
                &bridge->slots[bridge->slotCount],
                device,
                width,
                height,
                true
            );
            bridge->slotCount += 1;
        }
        if (bridge->slotCount == 0) {
            return SMFail(
                error, SMTrackpadBridgeErrorCodeDeviceUnavailable, 0, NULL
            );
        }
        return true;
    }

    // Without the list symbol, behave exactly like the single-device path
    // and treat the default device as a trackpad.
    SMPrivateMTDeviceRef device = bridge->loader.createDefault();
    if (device == NULL) {
        return SMFail(
            error, SMTrackpadBridgeErrorCodeDeviceUnavailable, 0, NULL
        );
    }
    bridge->ownedDefaultDevice = device;
    if (!SMDimensionsAreValid(
        bridge->loader.getDimensions, device, &width, &height, &status
    )) {
        return SMFail(
            error, SMTrackpadBridgeErrorCodeInvalidDimensions, status, NULL
        );
    }
    bridge->slots = calloc(1, sizeof(SMDeviceSlot));
    if (bridge->slots == NULL) {
        return SMFail(
            error,
            SMTrackpadBridgeErrorCodeResourceUnavailable,
            0,
            "bridge-allocation"
        );
    }
    SMFillSlot(bridge, &bridge->slots[0], device, width, height, false);
    bridge->slotCount = 1;
    return true;
}

SMTrackpadBridge *SMTrackpadBridgeCreate(
    const char *frameworkPath,
    SMTrackpadBridgeError *error
) {
    SMTrackpadBridge *bridge = calloc(1, sizeof(*bridge));
    if (bridge == NULL) {
        SMFail(
            error,
            SMTrackpadBridgeErrorCodeResourceUnavailable,
            0,
            "bridge-allocation"
        );
        return NULL;
    }
    if (!SMLoad(&bridge->loader, frameworkPath, error)) {
        free(bridge);
        return NULL;
    }

    if (!SMEnumerateDevices(bridge, error)) {
        SMReleaseDevices(bridge);
        free(bridge);
        return NULL;
    }

    int syncStatus = pthread_mutex_init(&bridge->lifecycleLock, NULL);
    if (syncStatus != 0) {
        SMReleaseDevices(bridge);
        SMFail(
            error,
            SMTrackpadBridgeErrorCodeResourceUnavailable,
            syncStatus,
            "synchronization"
        );
        free(bridge);
        return NULL;
    }
    syncStatus = pthread_mutex_init(&bridge->callbackLock, NULL);
    if (syncStatus != 0) {
        pthread_mutex_destroy(&bridge->lifecycleLock);
        SMReleaseDevices(bridge);
        SMFail(
            error,
            SMTrackpadBridgeErrorCodeResourceUnavailable,
            syncStatus,
            "synchronization"
        );
        free(bridge);
        return NULL;
    }
    syncStatus = pthread_cond_init(&bridge->callbacksDrained, NULL);
    if (syncStatus != 0) {
        pthread_mutex_destroy(&bridge->callbackLock);
        pthread_mutex_destroy(&bridge->lifecycleLock);
        SMReleaseDevices(bridge);
        SMFail(
            error,
            SMTrackpadBridgeErrorCodeResourceUnavailable,
            syncStatus,
            "synchronization"
        );
        free(bridge);
        return NULL;
    }
    return bridge;
}

size_t SMTrackpadBridgeDeviceCount(SMTrackpadBridge *bridge) {
    return bridge == NULL ? 0 : bridge->slotCount;
}

static void SMDeactivateCallbacks(SMTrackpadBridge *bridge) {
    pthread_mutex_lock(&bridge->callbackLock);
    bridge->acceptingCallbacks = false;
    while (bridge->callbacksInFlight > 0) {
        pthread_cond_wait(
            &bridge->callbacksDrained,
            &bridge->callbackLock
        );
    }
    bridge->frameCallback = NULL;
    bridge->failureCallback = NULL;
    bridge->callbackContext = NULL;
    pthread_mutex_unlock(&bridge->callbackLock);
}

bool SMTrackpadBridgeStart(
    SMTrackpadBridge *bridge,
    SMTrackpadFrameCallback frameCallback,
    SMTrackpadFailureCallback failureCallback,
    void *context,
    SMTrackpadBridgeError *error
) {
    SMClearError(error);
    if (bridge == NULL || frameCallback == NULL || context == NULL) {
        return SMFail(
            error,
            SMTrackpadBridgeErrorCodeStartFailed,
            0,
            "invalid-start-arguments"
        );
    }

    pthread_mutex_lock(&bridge->lifecycleLock);
    if (bridge->started) {
        pthread_mutex_unlock(&bridge->lifecycleLock);
        return true;
    }
    pthread_mutex_lock(&bridge->callbackLock);
    bridge->frameCallback = frameCallback;
    bridge->failureCallback = failureCallback;
    bridge->callbackContext = context;
    bridge->acceptingCallbacks = true;
    pthread_mutex_unlock(&bridge->callbackLock);

    size_t runningCount = 0;
    for (size_t index = 0; index < bridge->slotCount; index += 1) {
        SMDeviceSlot *slot = &bridge->slots[index];
        bridge->loader.registerCallback(
            slot->device,
            SMPrivateFrameCallback,
            slot
        );
        slot->registered = true;
        bridge->loader.start(slot->device, 0);
        if (bridge->loader.isRunning(slot->device)) {
            runningCount += 1;
            continue;
        }
        // One device failing to start must not take the others down.
        bridge->loader.unregisterCallback(
            slot->device,
            SMPrivateFrameCallback
        );
        slot->registered = false;
    }
    if (runningCount == 0) {
        SMDeactivateCallbacks(bridge);
        pthread_mutex_unlock(&bridge->lifecycleLock);
        return SMFail(
            error,
            SMTrackpadBridgeErrorCodeStartFailed,
            0,
            NULL
        );
    }
    bridge->started = true;
    pthread_mutex_unlock(&bridge->lifecycleLock);
    return true;
}

void SMTrackpadBridgeStop(SMTrackpadBridge *bridge) {
    if (bridge == NULL) {
        return;
    }
    pthread_mutex_lock(&bridge->lifecycleLock);
    if (bridge->started) {
        pthread_mutex_lock(&bridge->callbackLock);
        bridge->acceptingCallbacks = false;
        pthread_mutex_unlock(&bridge->callbackLock);
        for (size_t index = 0; index < bridge->slotCount; index += 1) {
            SMDeviceSlot *slot = &bridge->slots[index];
            if (!slot->registered) {
                continue;
            }
            bridge->loader.stop(slot->device);
            bridge->loader.unregisterCallback(
                slot->device,
                SMPrivateFrameCallback
            );
            slot->registered = false;
        }
        bridge->started = false;
    }
    SMDeactivateCallbacks(bridge);
    pthread_mutex_unlock(&bridge->lifecycleLock);
}

bool SMTrackpadBridgeIsRunning(SMTrackpadBridge *bridge) {
    if (bridge == NULL) {
        return false;
    }
    pthread_mutex_lock(&bridge->lifecycleLock);
    bool running = bridge->started;
    pthread_mutex_unlock(&bridge->lifecycleLock);
    return running;
}

void SMTrackpadBridgeDestroy(SMTrackpadBridge *bridge) {
    if (bridge == NULL) {
        return;
    }
    SMTrackpadBridgeStop(bridge);
    SMReleaseDevices(bridge);
    pthread_cond_destroy(&bridge->callbacksDrained);
    pthread_mutex_destroy(&bridge->callbackLock);
    pthread_mutex_destroy(&bridge->lifecycleLock);
    free(bridge);
}

static bool SMCopyPhase(
    uint32_t state,
    SMTrackpadContactPhase *phase
) {
    switch (state) {
        case 3:
            *phase = SMTrackpadContactPhaseBegan;
            return true;
        case 4:
            *phase = SMTrackpadContactPhaseMoved;
            return true;
        case 5:
            *phase = SMTrackpadContactPhaseEnded;
            return true;
        case 0:
        case 1:
        case 2:
        case 6:
        case 7:
            // Non-contact in-range/hover/linger states are not fingers on the
            // surface. Filtering them prevents a normal grouped lift from
            // looking like an interruption.
            return false;
        default:
            return false;
    }
}

static bool SMFrameIsValid(
    SMPrivateMTTouch *touches,
    size_t touchCount,
    double timestamp
) {
    if (!isfinite(timestamp) || touchCount > SMMaximumContactCount
        || (touchCount > 0 && touches == NULL)) {
        return false;
    }
    for (size_t index = 0; index < touchCount; index += 1) {
        SMPrivateMTTouch touch = touches[index];
        double x = touch.normalizedVector.position.x;
        double y = touch.normalizedVector.position.y;
        if (touch.state > 7 || !isfinite(x) || !isfinite(y)
            || fabs(x) > 4 || fabs(y) > 4) {
            return false;
        }
        for (size_t prior = 0; prior < index; prior += 1) {
            if (touches[prior].pathIndex == touch.pathIndex) {
                return false;
            }
        }
    }
    return true;
}

static bool SMBeginCallback(
    SMTrackpadBridge *bridge,
    SMTrackpadFrameCallback *frameCallback,
    SMTrackpadFailureCallback *failureCallback,
    void **context
) {
    pthread_mutex_lock(&bridge->callbackLock);
    if (!bridge->acceptingCallbacks) {
        pthread_mutex_unlock(&bridge->callbackLock);
        return false;
    }
    bridge->callbacksInFlight += 1;
    *frameCallback = bridge->frameCallback;
    *failureCallback = bridge->failureCallback;
    *context = bridge->callbackContext;
    pthread_mutex_unlock(&bridge->callbackLock);
    return true;
}

static void SMEndCallback(SMTrackpadBridge *bridge) {
    pthread_mutex_lock(&bridge->callbackLock);
    bridge->callbacksInFlight -= 1;
    if (bridge->callbacksInFlight == 0) {
        pthread_cond_broadcast(&bridge->callbacksDrained);
    }
    pthread_mutex_unlock(&bridge->callbackLock);
}

static void SMPrivateFrameCallback(
    SMPrivateMTDeviceRef device,
    SMPrivateMTTouch *touches,
    size_t touchCount,
    double timestamp,
    size_t frame,
    void *refcon
) {
    (void)device;
    (void)frame;
    SMDeviceSlot *slot = refcon;
    SMTrackpadBridge *bridge = slot != NULL ? slot->bridge : NULL;
    SMTrackpadFrameCallback frameCallback = NULL;
    SMTrackpadFailureCallback failureCallback = NULL;
    void *context = NULL;
    if (bridge == NULL
        || !SMBeginCallback(
            bridge,
            &frameCallback,
            &failureCallback,
            &context
        )) {
        return;
    }

    if (!SMFrameIsValid(touches, touchCount, timestamp)) {
        if (failureCallback != NULL) {
            failureCallback(
                context,
                SMTrackpadBridgeErrorCodeInvalidFrame
            );
        }
        SMEndCallback(bridge);
        return;
    }

    SMTrackpadContact contacts[SMMaximumContactCount];
    size_t contactCount = 0;
    for (size_t index = 0; index < touchCount; index += 1) {
        SMPrivateMTTouch touch = touches[index];
        SMTrackpadContactPhase phase;
        if (!SMCopyPhase(touch.state, &phase)) {
            continue;
        }
        contacts[contactCount].identifier = touch.pathIndex;
        contacts[contactCount].phase = phase;
        contacts[contactCount].x = touch.normalizedVector.position.x;
        contacts[contactCount].y = touch.normalizedVector.position.y;
        contactCount += 1;
    }
    frameCallback(
        context,
        slot->kind,
        slot->surfaceAspect,
        timestamp,
        contacts,
        contactCount
    );
    SMEndCallback(bridge);
}
