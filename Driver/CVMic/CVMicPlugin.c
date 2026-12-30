/*
 * CVMicPlugin.c — Ultra-lightweight Pure C11 macOS CoreAudio HAL Virtual Microphone Driver
 * License: MIT
 *
 * Design targets:
 *   - Pure C11, zero C++/ObjC/Foundation, zero heap allocation on real-time audio path
 *   - Links only CoreFoundation + libSystem.B.dylib, exports only CVMic_Create
 *   - 4 static objects: PlugIn(1), Device(2), OutStream(3), InStream(4), 0 Controls
 *   - Fixed 48000 Hz / 2ch / Float32 Packed (0x9), Input Latency 128 frames (2.67 ms),
 *     SafetyOffset 32 frames (0.67 ms), Default BufferFrameSize 128 frames (total HAL 3.33 ms)
 *   - Idle 0 KB dirty audio pages via mmap on StartIO (0->1) and munmap on StopIO (1->0)
 *   - Lock-free echo-free ring buffer with valid-interval intersection + zero-fill
 *   - Zero-drift __uint128_t fixed-point GetZeroTimeStamp clock
 */

#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>

/* --------------------------------------------------------------------------
 * Constants & Static Object Topology
 * -------------------------------------------------------------------------- */

enum {
    kObjectID_PlugIn     = kAudioObjectPlugInObject, /* 1 */
    kObjectID_Device     = 2,
    kObjectID_Stream_Out = 3, /* Output stream (cvd writes audio here) */
    kObjectID_Stream_In  = 4  /* Input stream  (apps record virtual mic here) */
};

#define CVMIC_DEVICE_UID             "com.cheervibe.virtualmic.device"
#define CVMIC_MODEL_UID              "com.cheervibe.virtualmic.model"
#define CVMIC_DEVICE_NAME            "CVMic"
#define CVMIC_MANUFACTURER           "CheerVibe Open Source"

#define CVMIC_SAMPLE_RATE            48000ULL
#define CVMIC_SAMPLE_RATE_F64        48000.0
#define CVMIC_CHANNELS               2U
#define CVMIC_BITS_PER_CHANNEL       32U
#define CVMIC_BYTES_PER_FRAME        (CVMIC_CHANNELS * (UInt32)sizeof(float)) /* 8 */

#define CVMIC_RING_FRAMES            16384U /* 2^14 = 341.33 ms @ 48 kHz */
#define CVMIC_RING_MASK              (CVMIC_RING_FRAMES - 1U)
#define CVMIC_RING_BYTES             ((size_t)CVMIC_RING_FRAMES * CVMIC_BYTES_PER_FRAME) /* 128 KB */

#define CVMIC_INPUT_LATENCY_FRAMES   128U   /* 2.67 ms @ 48 kHz */
#define CVMIC_OUTPUT_LATENCY_FRAMES  0U
#define CVMIC_SAFETY_OFFSET_FRAMES   32U    /* 0.67 ms @ 48 kHz (total HAL 3.33 ms) */
#define CVMIC_DEFAULT_BUFFER_FRAMES  128U
#define CVMIC_MIN_BUFFER_FRAMES      64U
#define CVMIC_MAX_BUFFER_FRAMES      4096U

/* UUID bytes for allocation-free matching in CVMic_Create & QueryInterface */
static const CFUUIDBytes kPlugInTypeUUIDBytes = {
    0x44, 0x3A, 0xBA, 0xB8, 0xE7, 0xB3, 0x49, 0x1A,
    0xB9, 0x85, 0xBE, 0xB9, 0x18, 0x70, 0x30, 0xDB
};

static const CFUUIDBytes kDriverInterfaceUUIDBytes = {
    0xEE, 0xA5, 0x77, 0x3D, 0xCC, 0x43, 0x49, 0xF1,
    0x8E, 0x00, 0x8F, 0x96, 0xE7, 0xD2, 0x3B, 0x17
};

static const CFUUIDBytes kIUnknownUUIDBytes = {
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46
};

static const AudioStreamBasicDescription kStreamFormat = {
    .mSampleRate       = CVMIC_SAMPLE_RATE_F64,
    .mFormatID         = kAudioFormatLinearPCM,
    .mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, /* 0x9 */
    .mBytesPerPacket   = CVMIC_BYTES_PER_FRAME,
    .mFramesPerPacket  = 1U,
    .mBytesPerFrame    = CVMIC_BYTES_PER_FRAME,
    .mChannelsPerFrame = CVMIC_CHANNELS,
    .mBitsPerChannel   = CVMIC_BITS_PER_CHANNEL,
    .mReserved         = 0U
};

/* --------------------------------------------------------------------------
 * Driver Global State (Single Static Instance)
 * -------------------------------------------------------------------------- */

static AudioServerPlugInHostRef     g_host = NULL;
static mach_timebase_info_data_t    g_timebase = { 1U, 1U };
static pthread_mutex_t              g_state_lock = PTHREAD_MUTEX_INITIALIZER;

static _Atomic uint32_t             g_ref_count = 0U;
static _Atomic uint32_t             g_io_count = 0U;
static _Atomic uint32_t             g_buffer_frames = CVMIC_DEFAULT_BUFFER_FRAMES;
static _Atomic uint32_t             g_stream_active[2] = { 1U, 1U }; /* [0]=Out, [1]=In */

/* Lock-free real-time ring buffer & clock state */
static _Atomic(float*)              g_ring_ptr = NULL;
static _Atomic uint64_t             g_write_end = 0ULL;
static _Atomic uint64_t             g_host_anchor = 0ULL;
static _Atomic uint64_t             g_clock_seed = 0ULL;

/* Forward declaration of vtable and double-pointer singleton */
static AudioServerPlugInDriverInterface  g_driver_interface;
static AudioServerPlugInDriverInterface* g_driver_interface_ptr = &g_driver_interface;

/* --------------------------------------------------------------------------
 * Helper Utilities
 * -------------------------------------------------------------------------- */

static inline OSStatus copy_scalar(
    const void* src,
    UInt32 size,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData)
{
    if (inDataSize < size) {
        return kAudioHardwareBadPropertySizeError;
    }
    memcpy(outData, src, size);
    *outDataSize = size;
    return noErr;
}

static inline OSStatus copy_u32(
    UInt32 value,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData)
{
    return copy_scalar(&value, (UInt32)sizeof(UInt32), inDataSize, outDataSize, outData);
}

static inline OSStatus copy_cfstring(
    CFStringRef str,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData)
{
    if (inDataSize < (UInt32)sizeof(CFStringRef)) {
        return kAudioHardwareBadPropertySizeError;
    }
    CFRetain(str);
    *(CFStringRef*)outData = str;
    *outDataSize = (UInt32)sizeof(CFStringRef);
    return noErr;
}

static inline OSStatus copy_array(
    const void* items,
    UInt32 item_size,
    UInt32 total_items,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData)
{
    UInt32 max_items = inDataSize / item_size;
    UInt32 count = (total_items < max_items) ? total_items : max_items;
    UInt32 bytes = count * item_size;
    if (bytes > 0U) {
        memcpy(outData, items, bytes);
    }
    *outDataSize = bytes;
    return noErr;
}

/* --------------------------------------------------------------------------
 * IUnknown Methods (Slots 1..3)
 * -------------------------------------------------------------------------- */

static ULONG CVMic_AddRef(void* inDriver)
{
    if (inDriver != (void*)&g_driver_interface_ptr) {
        return 0U;
    }
    return atomic_fetch_add_explicit(&g_ref_count, 1U, memory_order_relaxed) + 1U;
}

static ULONG CVMic_Release(void* inDriver)
{
    if (inDriver != (void*)&g_driver_interface_ptr) {
        return 0U;
    }
    uint32_t prev = atomic_load_explicit(&g_ref_count, memory_order_relaxed);
    while (prev > 0U) {
        if (atomic_compare_exchange_weak_explicit(
                &g_ref_count, &prev, prev - 1U,
                memory_order_acq_rel, memory_order_relaxed)) {
            return prev - 1U;
        }
    }
    return 0U;
}

static HRESULT CVMic_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface)
{
    if (inDriver != (void*)&g_driver_interface_ptr) {
        return E_INVALIDARG;
    }
    if (outInterface == NULL) {
        return E_POINTER;
    }

    if (memcmp(&inUUID, &kIUnknownUUIDBytes, sizeof(CFUUIDBytes)) == 0 ||
        memcmp(&inUUID, &kDriverInterfaceUUIDBytes, sizeof(CFUUIDBytes)) == 0) {
        CVMic_AddRef(inDriver);
        *outInterface = inDriver;
        return S_OK;
    }

    *outInterface = NULL;
    return E_NOINTERFACE;
}

/* --------------------------------------------------------------------------
 * Basic Driver Operations (Slots 4..10)
 * -------------------------------------------------------------------------- */

static OSStatus CVMic_Initialize(
    AudioServerPlugInDriverRef inDriver,
    AudioServerPlugInHostRef inHost)
{
    (void)inDriver;
    g_host = inHost;
    mach_timebase_info(&g_timebase);
    if (g_timebase.denom == 0U) {
        g_timebase.numer = 1U;
        g_timebase.denom = 1U;
    }
    return noErr;
}

static OSStatus CVMic_CreateDevice(
    AudioServerPlugInDriverRef inDriver,
    CFDictionaryRef inDescription,
    const AudioServerPlugInClientInfo* inClientInfo,
    AudioObjectID* outDeviceObjectID)
{
    (void)inDriver;
    (void)inDescription;
    (void)inClientInfo;
    (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus CVMic_DestroyDevice(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID)
{
    (void)inDriver;
    (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus CVMic_AddDeviceClient(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inDriver;
    (void)inClientInfo;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return noErr;
}

static OSStatus CVMic_RemoveDeviceClient(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inDriver;
    (void)inClientInfo;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return noErr;
}

static OSStatus CVMic_PerformDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction,
    void* inChangeInfo)
{
    (void)inDriver;
    (void)inChangeAction;
    (void)inChangeInfo;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return noErr;
}

static OSStatus CVMic_AbortDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction,
    void* inChangeInfo)
{
    (void)inDriver;
    (void)inChangeAction;
    (void)inChangeInfo;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return noErr;
}

/* --------------------------------------------------------------------------
 * Property Operations: PlugIn Object (ID = 1)
 * -------------------------------------------------------------------------- */

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress* addr)
{
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyClockDeviceList:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
        case kAudioPlugInPropertyResourceBundle:
        case kAudioObjectPropertyCustomPropertyInfoList:
            return true;
        default:
            return false;
    }
}

static OSStatus PlugIn_GetPropertyDataSize(
    const AudioObjectPropertyAddress* addr,
    UInt32* outDataSize)
{
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = (UInt32)sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
            *outDataSize = (UInt32)sizeof(AudioObjectID);
            return noErr;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle:
            *outDataSize = (UInt32)sizeof(CFStringRef);
            return noErr;
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0U;
            return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus PlugIn_GetPropertyData(
    const AudioObjectPropertyAddress* addr,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData)
{
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return copy_u32(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return copy_u32(kAudioPlugInClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return copy_u32(kAudioObjectUnknown, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyManufacturer:
            return copy_cfstring(CFSTR(CVMIC_MANUFACTURER), inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            const AudioObjectID devices[1] = { kObjectID_Device };
            return copy_array(devices, (UInt32)sizeof(AudioObjectID), 1U, inDataSize, outDataSize, outData);
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID matched = kAudioObjectUnknown;
            if (inQualifierDataSize == (UInt32)sizeof(CFStringRef) && inQualifierData != NULL) {
                CFStringRef uid = *(const CFStringRef*)inQualifierData;
                if (uid != NULL && CFEqual(uid, CFSTR(CVMIC_DEVICE_UID))) {
                    matched = kObjectID_Device;
                }
            }
            return copy_u32(matched, inDataSize, outDataSize, outData);
        }
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
            return copy_u32(kAudioObjectUnknown, inDataSize, outDataSize, outData);
        case kAudioPlugInPropertyResourceBundle:
            return copy_cfstring(CFSTR(""), inDataSize, outDataSize, outData);
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0U;
            return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

/* --------------------------------------------------------------------------
 * Property Operations: Device Object (ID = 2)
 * -------------------------------------------------------------------------- */

static Boolean Device_HasProperty(const AudioObjectPropertyAddress* addr)
{
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceIsRunningSomewhere:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
        case kAudioDevicePropertyBufferFrameSize:
        case kAudioDevicePropertyBufferFrameSizeRange:
            return true;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
        case kAudioDevicePropertyStreamConfiguration:
            return (addr->mScope == kAudioObjectPropertyScopeInput) ||
                   (addr->mScope == kAudioObjectPropertyScopeOutput);
        default:
            return false;
    }
}

static OSStatus Device_IsPropertySettable(
    const AudioObjectPropertyAddress* addr,
    Boolean* outIsSettable)
{
    if (!Device_HasProperty(addr)) {
        return kAudioHardwareUnknownPropertyError;
    }
    *outIsSettable = (addr->mSelector == kAudioDevicePropertyBufferFrameSize) ? true : false;
    return noErr;
}

static OSStatus Device_GetPropertyDataSize(
    const AudioObjectPropertyAddress* addr,
    UInt32* outDataSize)
{
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = (UInt32)sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyOwner:
        case kAudioDevicePropertyRelatedDevices:
            *outDataSize = (UInt32)sizeof(AudioObjectID);
            return noErr;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
            *outDataSize = (UInt32)sizeof(CFStringRef);
            return noErr;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            if (addr->mScope == kAudioObjectPropertyScopeGlobal) {
                *outDataSize = 2U * (UInt32)sizeof(AudioObjectID);
            } else if (addr->mScope == kAudioObjectPropertyScopeOutput ||
                       addr->mScope == kAudioObjectPropertyScopeInput) {
                *outDataSize = (UInt32)sizeof(AudioObjectID);
            } else {
                *outDataSize = 0U;
            }
            return noErr;
        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0U;
            return noErr;
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceIsRunningSomewhere:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
        case kAudioDevicePropertyBufferFrameSize:
            *outDataSize = (UInt32)sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            if (addr->mScope != kAudioObjectPropertyScopeInput &&
                addr->mScope != kAudioObjectPropertyScopeOutput) {
                return kAudioHardwareUnknownPropertyError;
            }
            *outDataSize = (UInt32)sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyNominalSampleRate:
            *outDataSize = (UInt32)sizeof(Float64);
            return noErr;
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyBufferFrameSizeRange:
            *outDataSize = (UInt32)sizeof(AudioValueRange);
            return noErr;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            if (addr->mScope != kAudioObjectPropertyScopeInput &&
                addr->mScope != kAudioObjectPropertyScopeOutput) {
                return kAudioHardwareUnknownPropertyError;
            }
            *outDataSize = 2U * (UInt32)sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyPreferredChannelLayout:
            if (addr->mScope != kAudioObjectPropertyScopeInput &&
                addr->mScope != kAudioObjectPropertyScopeOutput) {
                return kAudioHardwareUnknownPropertyError;
            }
            *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                    CVMIC_CHANNELS * sizeof(AudioChannelDescription));
            return noErr;
        case kAudioDevicePropertyStreamConfiguration:
            if (addr->mScope != kAudioObjectPropertyScopeInput &&
                addr->mScope != kAudioObjectPropertyScopeOutput) {
                return kAudioHardwareUnknownPropertyError;
            }
            *outDataSize = (UInt32)(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer));
            return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_GetPropertyData(
    const AudioObjectPropertyAddress* addr,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData)
{
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return copy_u32(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return copy_u32(kAudioDeviceClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return copy_u32(kObjectID_PlugIn, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyName:
            return copy_cfstring(CFSTR(CVMIC_DEVICE_NAME), inDataSize, outDataSize, outData);
        case kAudioObjectPropertyManufacturer:
            return copy_cfstring(CFSTR(CVMIC_MANUFACTURER), inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceUID:
            return copy_cfstring(CFSTR(CVMIC_DEVICE_UID), inDataSize, outDataSize, outData);
        case kAudioDevicePropertyModelUID:
            return copy_cfstring(CFSTR(CVMIC_MODEL_UID), inDataSize, outDataSize, outData);
        case kAudioDevicePropertyTransportType:
            return copy_u32(kAudioDeviceTransportTypeVirtual, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyRelatedDevices: {
            const AudioObjectID ids[1] = { kObjectID_Device };
            return copy_array(ids, (UInt32)sizeof(AudioObjectID), 1U, inDataSize, outDataSize, outData);
        }
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            if (addr->mScope == kAudioObjectPropertyScopeGlobal) {
                const AudioObjectID streams[2] = { kObjectID_Stream_Out, kObjectID_Stream_In };
                return copy_array(streams, (UInt32)sizeof(AudioObjectID), 2U, inDataSize, outDataSize, outData);
            }
            if (addr->mScope == kAudioObjectPropertyScopeOutput) {
                const AudioObjectID s[1] = { kObjectID_Stream_Out };
                return copy_array(s, (UInt32)sizeof(AudioObjectID), 1U, inDataSize, outDataSize, outData);
            }
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                const AudioObjectID s[1] = { kObjectID_Stream_In };
                return copy_array(s, (UInt32)sizeof(AudioObjectID), 1U, inDataSize, outDataSize, outData);
            }
            *outDataSize = 0U;
            return noErr;
        }
        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0U;
            return noErr;
        case kAudioDevicePropertyClockDomain:
            return copy_u32(0U, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceIsAlive:
            return copy_u32(1U, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceIsRunningSomewhere: {
            UInt32 running = (atomic_load_explicit(&g_io_count, memory_order_acquire) > 0U) ? 1U : 0U;
            return copy_u32(running, inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                return copy_u32(1U, inDataSize, outDataSize, outData);
            }
            if (addr->mScope == kAudioObjectPropertyScopeOutput) {
                return copy_u32(0U, inDataSize, outDataSize, outData);
            }
            return kAudioHardwareUnknownPropertyError;
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            if (addr->mScope == kAudioObjectPropertyScopeInput ||
                addr->mScope == kAudioObjectPropertyScopeOutput) {
                return copy_u32(0U, inDataSize, outDataSize, outData);
            }
            return kAudioHardwareUnknownPropertyError;
        case kAudioDevicePropertyLatency: {
            UInt32 latency = (addr->mScope == kAudioObjectPropertyScopeInput)
                                 ? CVMIC_INPUT_LATENCY_FRAMES
                                 : CVMIC_OUTPUT_LATENCY_FRAMES;
            return copy_u32(latency, inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertySafetyOffset:
            return copy_u32(CVMIC_SAFETY_OFFSET_FRAMES, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyNominalSampleRate: {
            const Float64 rate = CVMIC_SAMPLE_RATE_F64;
            return copy_scalar(&rate, (UInt32)sizeof(Float64), inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            const AudioValueRange range = { CVMIC_SAMPLE_RATE_F64, CVMIC_SAMPLE_RATE_F64 };
            return copy_array(&range, (UInt32)sizeof(AudioValueRange), 1U, inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyIsHidden:
            return copy_u32(0U, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (addr->mScope != kAudioObjectPropertyScopeInput &&
                addr->mScope != kAudioObjectPropertyScopeOutput) {
                return kAudioHardwareUnknownPropertyError;
            }
            const UInt32 channels[2] = { 1U, 2U };
            return copy_scalar(channels, (UInt32)sizeof(channels), inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            if (addr->mScope != kAudioObjectPropertyScopeInput &&
                addr->mScope != kAudioObjectPropertyScopeOutput) {
                return kAudioHardwareUnknownPropertyError;
            }
            const UInt32 needed = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                           CVMIC_CHANNELS * sizeof(AudioChannelDescription));
            if (inDataSize < needed) {
                return kAudioHardwareBadPropertySizeError;
            }
            AudioChannelLayout* layout = (AudioChannelLayout*)outData;
            memset(layout, 0, needed);
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout->mNumberChannelDescriptions = CVMIC_CHANNELS;
            layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
            layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            *outDataSize = needed;
            return noErr;
        }
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return copy_u32(CVMIC_RING_FRAMES, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockAlgorithm:
            return copy_u32(kAudioDeviceClockAlgorithmRaw, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockIsStable:
            return copy_u32(1U, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyBufferFrameSize: {
            UInt32 frames = atomic_load_explicit(&g_buffer_frames, memory_order_relaxed);
            return copy_u32(frames, inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyBufferFrameSizeRange: {
            const AudioValueRange range = { (Float64)CVMIC_MIN_BUFFER_FRAMES, (Float64)CVMIC_MAX_BUFFER_FRAMES };
            return copy_scalar(&range, (UInt32)sizeof(AudioValueRange), inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyStreamConfiguration: {
            if (addr->mScope != kAudioObjectPropertyScopeInput &&
                addr->mScope != kAudioObjectPropertyScopeOutput) {
                return kAudioHardwareUnknownPropertyError;
            }
            const UInt32 needed = (UInt32)(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer));
            if (inDataSize < needed) {
                return kAudioHardwareBadPropertySizeError;
            }
            AudioBufferList* abl = (AudioBufferList*)outData;
            abl->mNumberBuffers = 1U;
            abl->mBuffers[0].mNumberChannels = CVMIC_CHANNELS;
            abl->mBuffers[0].mDataByteSize = 0U;
            abl->mBuffers[0].mData = NULL;
            *outDataSize = needed;
            return noErr;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_SetPropertyData(
    const AudioObjectPropertyAddress* addr,
    UInt32 inDataSize,
    const void* inData)
{
    if (addr->mSelector != kAudioDevicePropertyBufferFrameSize) {
        return kAudioHardwareUnsupportedOperationError;
    }
    if (inDataSize != (UInt32)sizeof(UInt32) || inData == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    UInt32 frames = *(const UInt32*)inData;
    if (frames < CVMIC_MIN_BUFFER_FRAMES || frames > CVMIC_MAX_BUFFER_FRAMES) {
        return kAudioHardwareIllegalOperationError;
    }
    atomic_store_explicit(&g_buffer_frames, frames, memory_order_relaxed);
    return noErr;
}

/* --------------------------------------------------------------------------
 * Property Operations: Stream Objects (ID = 3 Output, ID = 4 Input)
 * -------------------------------------------------------------------------- */

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress* addr)
{
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
        default:
            return false;
    }
}

static OSStatus Stream_IsPropertySettable(
    const AudioObjectPropertyAddress* addr,
    Boolean* outIsSettable)
{
    if (!Stream_HasProperty(addr)) {
        return kAudioHardwareUnknownPropertyError;
    }
    *outIsSettable = (addr->mSelector == kAudioStreamPropertyIsActive) ? true : false;
    return noErr;
}

static OSStatus Stream_GetPropertyDataSize(
    const AudioObjectPropertyAddress* addr,
    UInt32* outDataSize)
{
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = (UInt32)sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyOwner:
            *outDataSize = (UInt32)sizeof(AudioObjectID);
            return noErr;
        case kAudioObjectPropertyName:
            *outDataSize = (UInt32)sizeof(CFStringRef);
            return noErr;
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0U;
            return noErr;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            *outDataSize = (UInt32)sizeof(UInt32);
            return noErr;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outDataSize = (UInt32)sizeof(AudioStreamBasicDescription);
            return noErr;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *outDataSize = (UInt32)sizeof(AudioStreamRangedDescription);
            return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_GetPropertyData(
    AudioObjectID streamID,
    const AudioObjectPropertyAddress* addr,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData)
{
    const bool is_input = (streamID == kObjectID_Stream_In);
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return copy_u32(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return copy_u32(kAudioStreamClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return copy_u32(kObjectID_Device, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyName:
            return copy_cfstring(
                is_input ? CFSTR("CVMic Input Stream") : CFSTR("CVMic Output Stream"),
                inDataSize, outDataSize, outData);
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0U;
            return noErr;
        case kAudioStreamPropertyIsActive: {
            UInt32 active = atomic_load_explicit(&g_stream_active[is_input ? 1 : 0], memory_order_relaxed);
            return copy_u32(active, inDataSize, outDataSize, outData);
        }
        case kAudioStreamPropertyDirection:
            return copy_u32(is_input ? 1U : 0U, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyTerminalType:
            return copy_u32(
                is_input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker,
                inDataSize, outDataSize, outData);
        case kAudioStreamPropertyStartingChannel:
            return copy_u32(1U, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyLatency:
            return copy_u32(0U, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            return copy_scalar(&kStreamFormat, (UInt32)sizeof(AudioStreamBasicDescription),
                               inDataSize, outDataSize, outData);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            const AudioStreamRangedDescription ranged = {
                .mFormat = kStreamFormat,
                .mSampleRateRange = { CVMIC_SAMPLE_RATE_F64, CVMIC_SAMPLE_RATE_F64 }
            };
            return copy_array(&ranged, (UInt32)sizeof(AudioStreamRangedDescription), 1U,
                              inDataSize, outDataSize, outData);
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_SetPropertyData(
    AudioObjectID streamID,
    const AudioObjectPropertyAddress* addr,
    UInt32 inDataSize,
    const void* inData)
{
    if (addr->mSelector != kAudioStreamPropertyIsActive) {
        return kAudioHardwareUnsupportedOperationError;
    }
    if (inDataSize != (UInt32)sizeof(UInt32) || inData == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    const int idx = (streamID == kObjectID_Stream_In) ? 1 : 0;
    const UInt32 next = (*(const UInt32*)inData != 0U) ? 1U : 0U;
    const UInt32 prev = atomic_exchange_explicit(&g_stream_active[idx], next, memory_order_relaxed);
    if (prev != next && g_host != NULL && g_host->PropertiesChanged != NULL) {
        const AudioObjectPropertyAddress changed = {
            kAudioStreamPropertyIsActive,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        g_host->PropertiesChanged(g_host, streamID, 1U, &changed);
    }
    return noErr;
}

/* --------------------------------------------------------------------------
 * Property Dispatch (Slots 11..15)
 * -------------------------------------------------------------------------- */

static Boolean CVMic_HasProperty(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress)
{
    (void)inDriver;
    (void)inClientProcessID;
    if (inAddress == NULL) {
        return false;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_HasProperty(inAddress);
        case kObjectID_Device:
            return Device_HasProperty(inAddress);
        case kObjectID_Stream_Out:
        case kObjectID_Stream_In:
            return Stream_HasProperty(inAddress);
        default:
            return false;
    }
}

static OSStatus CVMic_IsPropertySettable(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    Boolean* outIsSettable)
{
    (void)inDriver;
    (void)inClientProcessID;
    if (inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            if (!PlugIn_HasProperty(inAddress)) {
                return kAudioHardwareUnknownPropertyError;
            }
            *outIsSettable = false;
            return noErr;
        case kObjectID_Device:
            return Device_IsPropertySettable(inAddress, outIsSettable);
        case kObjectID_Stream_Out:
        case kObjectID_Stream_In:
            return Stream_IsPropertySettable(inAddress, outIsSettable);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus CVMic_GetPropertyDataSize(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32* outDataSize)
{
    (void)inDriver;
    (void)inClientProcessID;
    (void)inQualifierDataSize;
    (void)inQualifierData;
    if (inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Device:
            return Device_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Stream_Out:
        case kObjectID_Stream_In:
            return Stream_GetPropertyDataSize(inAddress, outDataSize);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus CVMic_GetPropertyData(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData)
{
    (void)inDriver;
    (void)inClientProcessID;
    if (inAddress == NULL || outDataSize == NULL || (inDataSize > 0U && outData == NULL)) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_GetPropertyData(
                inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
        case kObjectID_Device:
            return Device_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
        case kObjectID_Stream_Out:
        case kObjectID_Stream_In:
            return Stream_GetPropertyData(inObjectID, inAddress, inDataSize, outDataSize, outData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus CVMic_SetPropertyData(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32 inDataSize,
    const void* inData)
{
    (void)inDriver;
    (void)inClientProcessID;
    (void)inQualifierDataSize;
    (void)inQualifierData;
    if (inAddress == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return kAudioHardwareUnsupportedOperationError;
        case kObjectID_Device:
            return Device_SetPropertyData(inAddress, inDataSize, inData);
        case kObjectID_Stream_Out:
        case kObjectID_Stream_In:
            return Stream_SetPropertyData(inObjectID, inAddress, inDataSize, inData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

/* --------------------------------------------------------------------------
 * IO Lifecycle & Real-Time Audio Path (Slots 16..22)
 * -------------------------------------------------------------------------- */

static OSStatus CVMic_StartIO(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID)
{
    (void)inDriver;
    (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&g_state_lock);
    uint32_t count = atomic_load_explicit(&g_io_count, memory_order_relaxed);
    if (count == 0U) {
        void* mem = mmap(NULL, CVMIC_RING_BYTES,
                         PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANON, -1, 0);
        if (mem == MAP_FAILED) {
            pthread_mutex_unlock(&g_state_lock);
            return kAudioHardwareUnspecifiedError;
        }

        atomic_store_explicit(&g_write_end, 0ULL, memory_order_relaxed);
        uint64_t next_seed = atomic_load_explicit(&g_clock_seed, memory_order_relaxed) + 1ULL;
        atomic_store_explicit(&g_host_anchor, mach_absolute_time(), memory_order_relaxed);
        atomic_store_explicit(&g_clock_seed, next_seed, memory_order_release);
        atomic_store_explicit(&g_ring_ptr, (float*)mem, memory_order_release);
    }
    atomic_store_explicit(&g_io_count, count + 1U, memory_order_release);
    pthread_mutex_unlock(&g_state_lock);
    return noErr;
}

static OSStatus CVMic_StopIO(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID)
{
    (void)inDriver;
    (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&g_state_lock);
    uint32_t count = atomic_load_explicit(&g_io_count, memory_order_relaxed);
    if (count > 0U) {
        count -= 1U;
        atomic_store_explicit(&g_io_count, count, memory_order_release);
        if (count == 0U) {
            atomic_store_explicit(&g_write_end, 0ULL, memory_order_relaxed);
            float* mem = atomic_exchange_explicit(&g_ring_ptr, NULL, memory_order_acq_rel);
            if (mem != NULL) {
                munmap(mem, CVMIC_RING_BYTES);
            }
        }
    }
    pthread_mutex_unlock(&g_state_lock);
    return noErr;
}

static OSStatus CVMic_GetZeroTimeStamp(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    Float64* outSampleTime,
    UInt64* outHostTime,
    UInt64* outSeed)
{
    (void)inDriver;
    (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    const uint64_t seed = atomic_load_explicit(&g_clock_seed, memory_order_acquire);
    const uint64_t anchor = atomic_load_explicit(&g_host_anchor, memory_order_relaxed);
    if (seed == 0ULL) {
        return kAudioHardwareNotRunningError;
    }

    const uint64_t now = mach_absolute_time();
    const uint64_t elapsed = (now > anchor) ? (now - anchor) : 0ULL;

    /* Pure 128-bit fixed-point arithmetic: zero floating-point drift, zero locks. */
    const __uint128_t num = (__uint128_t)elapsed * g_timebase.numer * CVMIC_SAMPLE_RATE;
    const __uint128_t den = (__uint128_t)g_timebase.denom * 1000000000ULL * CVMIC_RING_FRAMES;
    const uint64_t cycles = (uint64_t)(num / den);

    const __uint128_t host_num = (__uint128_t)cycles * CVMIC_RING_FRAMES * 1000000000ULL * g_timebase.denom;
    const __uint128_t host_den = (__uint128_t)CVMIC_SAMPLE_RATE * g_timebase.numer;

    *outSampleTime = (Float64)(cycles * (uint64_t)CVMIC_RING_FRAMES);
    *outHostTime   = anchor + (uint64_t)(host_num / host_den);
    *outSeed       = seed;
    return noErr;
}

static OSStatus CVMic_WillDoIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    Boolean* outWillDo,
    Boolean* outWillDoInPlace)
{
    (void)inDriver;
    (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (outWillDo == NULL || outWillDoInPlace == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    switch (inOperationID) {
        case kAudioServerPlugInIOOperationWriteMix:
        case kAudioServerPlugInIOOperationReadInput:
            *outWillDo = true;
            *outWillDoInPlace = true;
            break;
        default:
            *outWillDo = false;
            *outWillDoInPlace = true;
            break;
    }
    return noErr;
}

static OSStatus CVMic_BeginIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo)
{
    (void)inDriver;
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return noErr;
}

/* Cold helper: zero discontinuous write gap so stale ring frames can never echo back. */
__attribute__((noinline, cold))
static void cvmic_zero_write_gap(float* restrict ring, uint64_t prev_end, uint64_t w_start)
{
    const uint64_t gap = w_start - prev_end;
    if (gap >= CVMIC_RING_FRAMES) {
        memset(ring, 0, CVMIC_RING_BYTES);
        return;
    }
    const uint32_t g_idx = (uint32_t)(prev_end & CVMIC_RING_MASK);
    const uint32_t gap32 = (uint32_t)gap;
    if (g_idx + gap32 <= CVMIC_RING_FRAMES) {
        memset(ring + ((size_t)g_idx << 1), 0, (size_t)gap32 << 3);
        return;
    }
    const uint32_t g_first = CVMIC_RING_FRAMES - g_idx;
    memset(ring + ((size_t)g_idx << 1), 0, (size_t)g_first << 3);
    memset(ring, 0, (size_t)(gap32 - g_first) << 3);
}

/* Cold helper: partial overlap or out-of-window ReadInput with strict zero-fill silence. */
__attribute__((noinline, cold))
static void cvmic_read_input_edge(
    const float* restrict ring,
    float* restrict dst,
    uint64_t r_start,
    uint32_t n,
    uint64_t w_min,
    uint64_t w_end)
{
    const uint64_t r_end = r_start + n;
    const uint64_t v_start = (r_start > w_min) ? r_start : w_min;
    const uint64_t v_end   = (r_end < w_end)   ? r_end   : w_end;

    if (w_end == 0ULL || v_start >= v_end) {
        memset(dst, 0, (size_t)n << 3);
        return;
    }

    const uint32_t lead = (uint32_t)(v_start - r_start);
    if (lead > 0U) {
        memset(dst, 0, (size_t)lead << 3);
    }

    const uint32_t valid = (uint32_t)(v_end - v_start);
    const uint32_t idx = (uint32_t)(v_start & CVMIC_RING_MASK);
    float* restrict dst_valid = dst + ((size_t)lead << 1);
    if (__builtin_expect(idx + valid <= CVMIC_RING_FRAMES, 1)) {
        memcpy(dst_valid, ring + ((size_t)idx << 1), (size_t)valid << 3);
    } else {
        const uint32_t first = CVMIC_RING_FRAMES - idx;
        memcpy(dst_valid, ring + ((size_t)idx << 1), (size_t)first << 3);
        memcpy(dst_valid + ((size_t)first << 1), ring, (size_t)(valid - first) << 3);
    }

    const uint32_t tail = (uint32_t)(r_end - v_end);
    if (tail > 0U) {
        memset(dst + ((size_t)(lead + valid) << 1), 0, (size_t)tail << 3);
    }
}

static inline void cvmic_write_mix_body(
    float* restrict ring,
    const float* restrict src,
    uint64_t w_start,
    uint32_t n)
{
    if (__builtin_expect(n > CVMIC_RING_FRAMES, 0)) {
        const uint32_t skip = n - CVMIC_RING_FRAMES;
        src += (size_t)skip << 1;
        w_start += skip;
        n = CVMIC_RING_FRAMES;
    }

    const uint64_t prev_end = atomic_load_explicit(&g_write_end, memory_order_relaxed);
    if (__builtin_expect(prev_end != 0ULL && w_start > prev_end, 0)) {
        cvmic_zero_write_gap(ring, prev_end, w_start);
    }

    const uint32_t idx = (uint32_t)(w_start & CVMIC_RING_MASK);
    if (__builtin_expect(idx + n <= CVMIC_RING_FRAMES, 1)) {
        memcpy(ring + ((size_t)idx << 1), src, (size_t)n << 3);
    } else {
        const uint32_t first = CVMIC_RING_FRAMES - idx;
        memcpy(ring + ((size_t)idx << 1), src, (size_t)first << 3);
        memcpy(ring, src + ((size_t)first << 1), (size_t)(n - first) << 3);
    }

    atomic_store_explicit(&g_write_end, w_start + n, memory_order_release);
}

static inline void cvmic_read_input_body(
    const float* restrict ring,
    float* restrict dst,
    uint64_t r_start,
    uint32_t n)
{
    const uint64_t r_end = r_start + n;
    const uint64_t w_end = atomic_load_explicit(&g_write_end, memory_order_acquire);
    const uint64_t w_min = (w_end > CVMIC_RING_FRAMES) ? (w_end - CVMIC_RING_FRAMES) : 0ULL;

    /* Hot fast path: fully within valid window [w_min, w_end) and no ring wrap. */
    if (__builtin_expect(r_start >= w_min && r_end <= w_end, 1)) {
        const uint32_t idx = (uint32_t)(r_start & CVMIC_RING_MASK);
        if (__builtin_expect(idx + n <= CVMIC_RING_FRAMES, 1)) {
            memcpy(dst, ring + ((size_t)idx << 1), (size_t)n << 3);
            return;
        }
        const uint32_t first = CVMIC_RING_FRAMES - idx;
        memcpy(dst, ring + ((size_t)idx << 1), (size_t)first << 3);
        memcpy(dst + ((size_t)first << 1), ring, (size_t)(n - first) << 3);
        return;
    }

    cvmic_read_input_edge(ring, dst, r_start, n, w_min, w_end);
}

static OSStatus CVMic_DoIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    AudioObjectID inStreamObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
    void* ioMainBuffer,
    void* ioSecondaryBuffer)
{
    (void)inDriver;
    (void)inStreamObjectID;
    (void)inClientID;
    (void)ioSecondaryBuffer;

    if (__builtin_expect(inDeviceObjectID != kObjectID_Device, 0)) {
        return kAudioHardwareBadObjectError;
    }
    if (__builtin_expect(ioMainBuffer == NULL || inIOCycleInfo == NULL || inIOBufferFrameSize == 0U, 0)) {
        return noErr;
    }

    float* const ring = atomic_load_explicit(&g_ring_ptr, memory_order_acquire);

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        if (__builtin_expect(ring == NULL, 0)) {
            return noErr;
        }
        const Float64 st = inIOCycleInfo->mOutputTime.mSampleTime;
        if (__builtin_expect(st < 0.0, 0)) {
            return noErr;
        }
        cvmic_write_mix_body(ring, (const float*)ioMainBuffer, (uint64_t)st, inIOBufferFrameSize);
        return noErr;
    }

    if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
        float* const dst = (float*)ioMainBuffer;
        const uint32_t n = inIOBufferFrameSize;
        const Float64 st = inIOCycleInfo->mInputTime.mSampleTime;
        if (__builtin_expect(ring == NULL || st < 0.0, 0)) {
            memset(dst, 0, (size_t)n << 3);
            return noErr;
        }
        cvmic_read_input_body(ring, dst, (uint64_t)st, n);
        return noErr;
    }

    return noErr;
}

static OSStatus CVMic_EndIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo)
{
    (void)inDriver;
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    if (inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return noErr;
}

/* --------------------------------------------------------------------------
 * Complete 23-Slot AudioServerPlugInDriverInterface vtable
 * -------------------------------------------------------------------------- */

_Static_assert(sizeof(AudioServerPlugInDriverInterface) == 23U * sizeof(void*),
               "AudioServerPlugInDriverInterface must have exactly 23 vtable slots");

static AudioServerPlugInDriverInterface g_driver_interface = {
    NULL,                                    /* 0:  _reserved */
    CVMic_QueryInterface,                    /* 1:  QueryInterface */
    CVMic_AddRef,                            /* 2:  AddRef */
    CVMic_Release,                           /* 3:  Release */
    CVMic_Initialize,                        /* 4:  Initialize */
    CVMic_CreateDevice,                      /* 5:  CreateDevice */
    CVMic_DestroyDevice,                     /* 6:  DestroyDevice */
    CVMic_AddDeviceClient,                   /* 7:  AddDeviceClient */
    CVMic_RemoveDeviceClient,                /* 8:  RemoveDeviceClient */
    CVMic_PerformDeviceConfigurationChange,  /* 9:  PerformDeviceConfigurationChange */
    CVMic_AbortDeviceConfigurationChange,    /* 10: AbortDeviceConfigurationChange */
    CVMic_HasProperty,                       /* 11: HasProperty */
    CVMic_IsPropertySettable,                /* 12: IsPropertySettable */
    CVMic_GetPropertyDataSize,               /* 13: GetPropertyDataSize */
    CVMic_GetPropertyData,                   /* 14: GetPropertyData */
    CVMic_SetPropertyData,                   /* 15: SetPropertyData */
    CVMic_StartIO,                           /* 16: StartIO */
    CVMic_StopIO,                            /* 17: StopIO */
    CVMic_GetZeroTimeStamp,                  /* 18: GetZeroTimeStamp */
    CVMic_WillDoIOOperation,                 /* 19: WillDoIOOperation */
    CVMic_BeginIOOperation,                  /* 20: BeginIOOperation */
    CVMic_DoIOOperation,                     /* 21: DoIOOperation */
    CVMic_EndIOOperation                     /* 22: EndIOOperation */
};

/* --------------------------------------------------------------------------
 * Single Exported CFPlugIn Factory Symbol
 * -------------------------------------------------------------------------- */

__attribute__((visibility("default")))
void* CVMic_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID)
{
    (void)inAllocator;
    if (inRequestedTypeUUID == NULL) {
        return NULL;
    }
    const CFUUIDBytes requested = CFUUIDGetUUIDBytes(inRequestedTypeUUID);
    if (memcmp(&requested, &kPlugInTypeUUIDBytes, sizeof(CFUUIDBytes)) != 0) {
        return NULL;
    }
    CVMic_AddRef(&g_driver_interface_ptr);
    return &g_driver_interface_ptr;
}
