/*
 * test_driver.c — Comprehensive In-Process Test Suite, Stress Test & Benchmark for CVMic.driver
 *
 * Loads the compiled bundle Mach-O via dlopen, resolves CVMic_Create, and validates:
 *   1. CFPlugIn COM lifecycle (CVMic_Create, QueryInterface, AddRef, Release, Initialize)
 *   2. All 4 static objects (PlugIn, Device, OutStream, InStream) property contracts
 *   3. StartIO mmap allocation & StopIO munmap release (via Mach vm_region_64) + refcount + leak check
 *   4. Bit-exact 440 Hz stereo sine wave across 16384-frame ring wraparound (error == 0.0f)
 *   5. Echo-free silence immediately after writer stops & across discontinuous write gaps
 *   6. Dual-thread concurrent stress test (10,000 x 512-frame buffers, zero tear / zero crash)
 *   7. GetZeroTimeStamp monotonicity & fixed-point clock accuracy
 *   8. WriteMix + ReadInput throughput benchmark (ns / 512-frame buffer)
 */

#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(cond, msg)                                                                  \
    do {                                                                                  \
        if (!(cond)) {                                                                    \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg));             \
            exit(1);                                                                      \
        }                                                                                 \
    } while (0)

#define CHECK_EQ_U32(actual, expected, msg)                                               \
    do {                                                                                  \
        uint32_t _a = (uint32_t)(actual);                                                 \
        uint32_t _e = (uint32_t)(expected);                                               \
        if (_a != _e) {                                                                   \
            fprintf(stderr, "FAIL [%s:%d]: %s (got %u, expected %u)\n",                   \
                    __FILE__, __LINE__, (msg), _a, _e);                                   \
            exit(1);                                                                      \
        }                                                                                 \
    } while (0)

enum {
    kObjPlugIn    = kAudioObjectPlugInObject,
    kObjDevice    = 2,
    kObjStreamOut = 3,
    kObjStreamIn  = 4
};

#define RING_FRAMES     16384U
#define RING_BYTES      (RING_FRAMES * 2U * sizeof(float)) /* 131072 B */
#define BUF_FRAMES      128U
#define CHANNELS        2U
#define SAMPLE_RATE     48000.0

typedef void* (*CreateFn)(CFAllocatorRef, CFUUIDRef);

/* --------------------------------------------------------------------------
 * Mock AudioServerPlugInHostInterface
 * -------------------------------------------------------------------------- */

static _Atomic uint32_t g_host_props_changed = 0;

static OSStatus mock_PropertiesChanged(
    AudioServerPlugInHostRef inHost,
    AudioObjectID inObjectID,
    UInt32 inNumberAddresses,
    const AudioObjectPropertyAddress* inAddresses)
{
    (void)inHost;
    (void)inObjectID;
    (void)inAddresses;
    atomic_fetch_add(&g_host_props_changed, inNumberAddresses);
    return noErr;
}

static OSStatus mock_CopyFromStorage(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef* out)
{
    (void)h; (void)k;
    if (out) *out = NULL;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus mock_WriteToStorage(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef d)
{
    (void)h; (void)k; (void)d;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus mock_DeleteFromStorage(AudioServerPlugInHostRef h, CFStringRef k)
{
    (void)h; (void)k;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus mock_RequestDeviceConfigChange(
    AudioServerPlugInHostRef h, AudioObjectID id, UInt64 a, void* info)
{
    (void)h; (void)id; (void)a; (void)info;
    return noErr;
}

static const AudioServerPlugInHostInterface g_mock_host = {
    .PropertiesChanged                = mock_PropertiesChanged,
    .CopyFromStorage                  = mock_CopyFromStorage,
    .WriteToStorage                   = mock_WriteToStorage,
    .DeleteFromStorage                = mock_DeleteFromStorage,
    .RequestDeviceConfigurationChange = mock_RequestDeviceConfigChange
};

/* --------------------------------------------------------------------------
 * Mach VM Region Helper (Verifies Real mmap / munmap of 128 KB Ring)
 * -------------------------------------------------------------------------- */

static uint32_t count_128kb_rw_anon_regions(void)
{
    vm_address_t addr = 0;
    vm_size_t size = 0;
    uint32_t count = 0;
    while (true) {
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t info_cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj_name = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(
            mach_task_self(), &addr, &size,
            VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
            &info_cnt, &obj_name);
        if (kr != KERN_SUCCESS) {
            break;
        }
        if (size == (vm_size_t)RING_BYTES &&
            (info.protection & (VM_PROT_READ | VM_PROT_WRITE)) == (VM_PROT_READ | VM_PROT_WRITE)) {
            count++;
        }
        if (addr > UINTPTR_MAX - size) {
            break;
        }
        addr += size;
    }
    return count;
}

/* --------------------------------------------------------------------------
 * Property Query Helpers
 * -------------------------------------------------------------------------- */

static UInt32 get_u32_prop(
    AudioServerPlugInDriverRef drv,
    AudioObjectID obj,
    AudioObjectPropertySelector sel,
    AudioObjectPropertyScope scope)
{
    AudioObjectPropertyAddress addr = { sel, scope, kAudioObjectPropertyElementMain };
    CHECK((*drv)->HasProperty(drv, obj, 0, &addr), "HasProperty expected true");
    UInt32 size = 0;
    CHECK((*drv)->GetPropertyDataSize(drv, obj, 0, &addr, 0, NULL, &size) == noErr, "GetPropertyDataSize failed");
    CHECK_EQ_U32(size, sizeof(UInt32), "UInt32 property size");
    UInt32 val = 0xDEADBEEFU;
    UInt32 outSize = 0;
    CHECK((*drv)->GetPropertyData(drv, obj, 0, &addr, 0, NULL, sizeof(val), &outSize, &val) == noErr,
          "GetPropertyData failed");
    CHECK_EQ_U32(outSize, sizeof(UInt32), "UInt32 outSize");
    return val;
}

static void check_cfstr_prop(
    AudioServerPlugInDriverRef drv,
    AudioObjectID obj,
    AudioObjectPropertySelector sel,
    const char* expected)
{
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CHECK((*drv)->HasProperty(drv, obj, 0, &addr), "CFString HasProperty expected true");
    UInt32 size = 0;
    CHECK((*drv)->GetPropertyDataSize(drv, obj, 0, &addr, 0, NULL, &size) == noErr, "CFString size failed");
    CHECK_EQ_U32(size, sizeof(CFStringRef), "CFStringRef size");
    CFStringRef str = NULL;
    UInt32 outSize = 0;
    CHECK((*drv)->GetPropertyData(drv, obj, 0, &addr, 0, NULL, sizeof(str), &outSize, &str) == noErr,
          "CFString GetPropertyData failed");
    CHECK(str != NULL, "CFStringRef non-null");
    char buf[256] = { 0 };
    CHECK(CFStringGetCString(str, buf, sizeof(buf), kCFStringEncodingUTF8), "CFStringGetCString");
    CHECK(strcmp(buf, expected) == 0, "CFString value mismatch");
    CFRelease(str);
}

/* --------------------------------------------------------------------------
 * Test 1: COM Lifecycle & Initialize
 * -------------------------------------------------------------------------- */

static AudioServerPlugInDriverRef test_com_and_init(CreateFn create_fn)
{
    /* Wrong UUID must return NULL */
    CFUUIDRef bogus = CFUUIDCreate(NULL);
    CHECK(create_fn(NULL, bogus) == NULL, "CVMic_Create must reject wrong UUID");
    CHECK(create_fn(NULL, NULL) == NULL, "CVMic_Create must reject NULL UUID");
    CFRelease(bogus);

    AudioServerPlugInDriverRef drv = (AudioServerPlugInDriverRef)create_fn(NULL, kAudioServerPlugInTypeUUID);
    CHECK(drv != NULL && *drv != NULL, "CVMic_Create must return valid AudioServerPlugInDriverRef");

    /* QueryInterface: kAudioServerPlugInDriverInterfaceUUID */
    LPVOID iface = NULL;
    CFUUIDBytes drv_uuid = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    CHECK((*drv)->QueryInterface(drv, drv_uuid, &iface) == S_OK, "QI DriverInterfaceUUID");
    CHECK(iface == (LPVOID)drv, "QI returned interface pointer");

    /* QueryInterface: IUnknownUUID */
    LPVOID unk = NULL;
    CFUUIDBytes unk_uuid = CFUUIDGetUUIDBytes(IUnknownUUID);
    CHECK((*drv)->QueryInterface(drv, unk_uuid, &unk) == S_OK, "QI IUnknownUUID");
    CHECK(unk == (LPVOID)drv, "QI returned IUnknown pointer");

    /* QueryInterface: unsupported UUID */
    CFUUIDRef rand_uuid = CFUUIDCreate(NULL);
    CFUUIDBytes rand_bytes = CFUUIDGetUUIDBytes(rand_uuid);
    LPVOID bad = (LPVOID)0x1;
    CHECK((*drv)->QueryInterface(drv, rand_bytes, &bad) == E_NOINTERFACE, "QI unknown UUID");
    CHECK(bad == NULL, "QI unknown UUID sets outInterface=NULL");
    CFRelease(rand_uuid);

    /* AddRef / Release balance */
    ULONG r1 = (*drv)->AddRef(drv);
    ULONG r2 = (*drv)->Release(drv);
    CHECK(r1 == r2 + 1U, "AddRef/Release refcount delta");
    /* Release the two QI refs (keep original create ref) */
    (*drv)->Release(drv);
    (*drv)->Release(drv);

    /* Initialize & basic client ops */
    CHECK((*drv)->Initialize(drv, &g_mock_host) == noErr, "Initialize");

    AudioObjectID dummy = 0;
    AudioServerPlugInClientInfo ci = { .mClientID = 1, .mProcessID = getpid(), .mIsNativeEndian = true, .mBundleID = NULL };
    CFDictionaryRef empty_dict = CFDictionaryCreate(NULL, NULL, NULL, 0, NULL, NULL);
    CHECK((*drv)->CreateDevice(drv, empty_dict, &ci, &dummy) == kAudioHardwareUnsupportedOperationError,
          "CreateDevice unsupported");
    CFRelease(empty_dict);
    CHECK((*drv)->DestroyDevice(drv, kObjDevice) == kAudioHardwareUnsupportedOperationError,
          "DestroyDevice unsupported");
    CHECK((*drv)->AddDeviceClient(drv, kObjDevice, &ci) == noErr, "AddDeviceClient");
    CHECK((*drv)->RemoveDeviceClient(drv, kObjDevice, &ci) == noErr, "RemoveDeviceClient");
    CHECK((*drv)->PerformDeviceConfigurationChange(drv, kObjDevice, 0, NULL) == noErr, "PerformConfigChange");
    CHECK((*drv)->AbortDeviceConfigurationChange(drv, kObjDevice, 0, NULL) == noErr, "AbortConfigChange");

    printf("  [PASS] COM lifecycle (CVMic_Create, QueryInterface, AddRef/Release, Initialize)\n");
    return drv;
}

/* --------------------------------------------------------------------------
 * Test 2: All 4 Static Objects Properties
 * -------------------------------------------------------------------------- */

static void test_properties(AudioServerPlugInDriverRef drv)
{
    /* --- PlugIn (1) --- */
    CHECK_EQ_U32(get_u32_prop(drv, kObjPlugIn, kAudioObjectPropertyBaseClass, kAudioObjectPropertyScopeGlobal),
                 kAudioObjectClassID, "PlugIn BaseClass");
    CHECK_EQ_U32(get_u32_prop(drv, kObjPlugIn, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal),
                 kAudioPlugInClassID, "PlugIn Class");
    CHECK_EQ_U32(get_u32_prop(drv, kObjPlugIn, kAudioObjectPropertyOwner, kAudioObjectPropertyScopeGlobal),
                 kAudioObjectUnknown, "PlugIn Owner");
    check_cfstr_prop(drv, kObjPlugIn, kAudioObjectPropertyManufacturer, "CheerVibe Open Source");
    check_cfstr_prop(drv, kObjPlugIn, kAudioPlugInPropertyResourceBundle, "");

    AudioObjectPropertyAddress addr = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0 };
    UInt32 sz = 0, outSz = 0;
    CHECK((*drv)->GetPropertyDataSize(drv, kObjPlugIn, 0, &addr, 0, NULL, &sz) == noErr, "DeviceList size");
    CHECK_EQ_U32(sz, sizeof(AudioObjectID), "DeviceList 1 device");
    AudioObjectID devID = 0;
    CHECK((*drv)->GetPropertyData(drv, kObjPlugIn, 0, &addr, 0, NULL, sizeof(devID), &outSz, &devID) == noErr, "DeviceList");
    CHECK_EQ_U32(devID, kObjDevice, "DeviceList[0] == 2");

    /* TranslateUIDToDevice */
    addr.mSelector = kAudioPlugInPropertyTranslateUIDToDevice;
    CFStringRef uid = CFSTR("com.cheervibe.virtualmic.device");
    devID = 0;
    CHECK((*drv)->GetPropertyData(drv, kObjPlugIn, 0, &addr, sizeof(uid), &uid, sizeof(devID), &outSz, &devID) == noErr,
          "TranslateUID match");
    CHECK_EQ_U32(devID, kObjDevice, "TranslateUID matched device 2");
    CFStringRef wrong_uid = CFSTR("com.other.device");
    CHECK((*drv)->GetPropertyData(drv, kObjPlugIn, 0, &addr, sizeof(wrong_uid), &wrong_uid, sizeof(devID), &outSz, &devID) == noErr,
          "TranslateUID miss");
    CHECK_EQ_U32(devID, kAudioObjectUnknown, "TranslateUID unknown");

    /* Empty BoxList & ClockDeviceList */
    addr.mSelector = kAudioPlugInPropertyBoxList;
    CHECK((*drv)->GetPropertyDataSize(drv, kObjPlugIn, 0, &addr, 0, NULL, &sz) == noErr && sz == 0, "BoxList empty");

    /* --- Device (2) --- */
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioObjectPropertyBaseClass, kAudioObjectPropertyScopeGlobal),
                 kAudioObjectClassID, "Device BaseClass");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal),
                 kAudioDeviceClassID, "Device Class");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioObjectPropertyOwner, kAudioObjectPropertyScopeGlobal),
                 kObjPlugIn, "Device Owner");
    check_cfstr_prop(drv, kObjDevice, kAudioObjectPropertyName, "CVMic");
    check_cfstr_prop(drv, kObjDevice, kAudioObjectPropertyManufacturer, "CheerVibe Open Source");
    check_cfstr_prop(drv, kObjDevice, kAudioDevicePropertyDeviceUID, "com.cheervibe.virtualmic.device");
    check_cfstr_prop(drv, kObjDevice, kAudioDevicePropertyModelUID, "com.cheervibe.virtualmic.model");

    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal),
                 kAudioDeviceTransportTypeVirtual, "TransportType == 'virt'");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
                 1U, "DeviceIsAlive == 1");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal),
                 0U, "DeviceIsRunning == 0 before StartIO");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal),
                 0U, "IsHidden == 0");

    /* Critical default device guards */
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput),
                 1U, "CanBeDefaultDevice Input == 1");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput),
                 0U, "CanBeDefaultDevice Output == 0");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput),
                 0U, "CanBeDefaultSystemDevice Output == 0");

    /* Latency, SafetyOffset, ZeroTimeStampPeriod, BufferFrameSize */
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput),
                 128U, "Input Latency == 128");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput),
                 0U, "Output Latency == 0");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeInput),
                 32U, "Input SafetyOffset == 32");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput),
                 32U, "Output SafetyOffset == 32");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyZeroTimeStampPeriod, kAudioObjectPropertyScopeGlobal),
                 16384U, "ZeroTimeStampPeriod == 16384");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyClockIsStable, kAudioObjectPropertyScopeGlobal),
                 1U, "ClockIsStable == 1");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal),
                 128U, "Default BufferFrameSize == 128");

    /* BufferFrameSizeRange [64, 4096] & SetPropertyData bounds */
    addr = (AudioObjectPropertyAddress){ kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal, 0 };
    AudioValueRange bfs_range = { 0, 0 };
    CHECK((*drv)->GetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(bfs_range), &outSz, &bfs_range) == noErr,
          "BufferFrameSizeRange");
    CHECK(bfs_range.mMinimum == 64.0 && bfs_range.mMaximum == 4096.0, "BufferFrameSizeRange == [64, 4096]");

    addr.mSelector = kAudioDevicePropertyBufferFrameSize;
    Boolean settable = false;
    CHECK((*drv)->IsPropertySettable(drv, kObjDevice, 0, &addr, &settable) == noErr && settable, "BufferFrameSize settable");
    UInt32 v_ok = 1024U, v_low = 32U, v_high = 8192U, v_def = 128U;
    CHECK((*drv)->SetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(v_ok), &v_ok) == noErr, "Set BFS 1024");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal),
                 1024U, "BFS updated to 1024");
    CHECK((*drv)->SetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(v_low), &v_low) != noErr, "Reject BFS 32");
    CHECK((*drv)->SetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(v_high), &v_high) != noErr, "Reject BFS 8192");
    CHECK((*drv)->SetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(v_def), &v_def) == noErr, "Restore BFS 128");

    /* NominalSampleRate & AvailableNominalSampleRates */
    addr = (AudioObjectPropertyAddress){ kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0 };
    Float64 sr = 0.0;
    CHECK((*drv)->GetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(sr), &outSz, &sr) == noErr, "SampleRate");
    CHECK(sr == 48000.0, "NominalSampleRate == 48000.0");

    /* Streams & ControlList (0 controls) */
    addr = (AudioObjectPropertyAddress){ kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectID streams[2] = { 0, 0 };
    CHECK((*drv)->GetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(streams), &outSz, streams) == noErr, "Global streams");
    CHECK(outSz == sizeof(streams) && streams[0] == kObjStreamOut && streams[1] == kObjStreamIn, "Streams == [3, 4]");
    addr = (AudioObjectPropertyAddress){ kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal, 0 };
    CHECK((*drv)->GetPropertyDataSize(drv, kObjDevice, 0, &addr, 0, NULL, &sz) == noErr && sz == 0U, "ControlList == 0");

    /* StreamConfiguration Input & Output */
    AudioBufferList abl;
    addr = (AudioObjectPropertyAddress){ kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput, 0 };
    CHECK((*drv)->GetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(abl), &outSz, &abl) == noErr, "In StreamConfig");
    CHECK(abl.mNumberBuffers == 1U && abl.mBuffers[0].mNumberChannels == 2U, "In StreamConfig 1x2ch");
    addr.mScope = kAudioObjectPropertyScopeOutput;
    CHECK((*drv)->GetPropertyData(drv, kObjDevice, 0, &addr, 0, NULL, sizeof(abl), &outSz, &abl) == noErr, "Out StreamConfig");
    CHECK(abl.mNumberBuffers == 1U && abl.mBuffers[0].mNumberChannels == 2U, "Out StreamConfig 1x2ch");

    /* --- OutStream (3) & InStream (4) --- */
    const AudioObjectID sids[2] = { kObjStreamOut, kObjStreamIn };
    for (int i = 0; i < 2; i++) {
        AudioObjectID sid = sids[i];
        bool is_in = (sid == kObjStreamIn);
        CHECK_EQ_U32(get_u32_prop(drv, sid, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal),
                     kAudioStreamClassID, "Stream Class");
        CHECK_EQ_U32(get_u32_prop(drv, sid, kAudioObjectPropertyOwner, kAudioObjectPropertyScopeGlobal),
                     kObjDevice, "Stream Owner");
        CHECK_EQ_U32(get_u32_prop(drv, sid, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal),
                     is_in ? 1U : 0U, "Stream Direction");
        CHECK_EQ_U32(get_u32_prop(drv, sid, kAudioStreamPropertyTerminalType, kAudioObjectPropertyScopeGlobal),
                     is_in ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker, "Stream TerminalType");
        CHECK_EQ_U32(get_u32_prop(drv, sid, kAudioStreamPropertyStartingChannel, kAudioObjectPropertyScopeGlobal),
                     1U, "Stream StartingChannel == 1");
        CHECK_EQ_U32(get_u32_prop(drv, sid, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal),
                     0U, "Stream Latency == 0");

        AudioStreamBasicDescription asbd;
        memset(&asbd, 0, sizeof(asbd));
        addr = (AudioObjectPropertyAddress){ kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0 };
        CHECK((*drv)->GetPropertyData(drv, sid, 0, &addr, 0, NULL, sizeof(asbd), &outSz, &asbd) == noErr, "VirtualFormat");
        CHECK(asbd.mSampleRate == 48000.0 &&
              asbd.mFormatID == kAudioFormatLinearPCM &&
              asbd.mFormatFlags == 0x9U &&
              asbd.mChannelsPerFrame == 2U &&
              asbd.mBitsPerChannel == 32U &&
              asbd.mBytesPerFrame == 8U &&
              asbd.mFramesPerPacket == 1U &&
              asbd.mBytesPerPacket == 8U,
              "ASBD 48000Hz / 2ch / Float32 Packed (0x9)");

        /* Stream IsActive toggle triggers host PropertiesChanged */
        UInt32 before = atomic_load(&g_host_props_changed);
        UInt32 inactive = 0U, active = 1U;
        addr.mSelector = kAudioStreamPropertyIsActive;
        CHECK((*drv)->SetPropertyData(drv, sid, 0, &addr, 0, NULL, sizeof(inactive), &inactive) == noErr, "Set IsActive=0");
        CHECK_EQ_U32(get_u32_prop(drv, sid, kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal), 0U, "IsActive==0");
        CHECK((*drv)->SetPropertyData(drv, sid, 0, &addr, 0, NULL, sizeof(active), &active) == noErr, "Set IsActive=1");
        CHECK(atomic_load(&g_host_props_changed) == before + 2U, "PropertiesChanged notified");
    }

    /* Unknown object & WillDoIOOperation checks */
    addr = (AudioObjectPropertyAddress){ kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0 };
    CHECK(!(*drv)->HasProperty(drv, 99, 0, &addr), "Unknown object HasProperty == false");
    CHECK((*drv)->GetPropertyDataSize(drv, 99, 0, &addr, 0, NULL, &sz) == kAudioHardwareBadObjectError, "Unknown object error");

    Boolean willDo = false, inPlace = false;
    CHECK((*drv)->WillDoIOOperation(drv, kObjDevice, 1, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace) == noErr &&
          willDo && inPlace, "WillDo WriteMix");
    CHECK((*drv)->WillDoIOOperation(drv, kObjDevice, 1, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace) == noErr &&
          willDo && inPlace, "WillDo ReadInput");
    CHECK((*drv)->WillDoIOOperation(drv, kObjDevice, 1, kAudioServerPlugInIOOperationProcessInput, &willDo, &inPlace) == noErr &&
          !willDo, "WillDo ProcessInput == false");

    printf("  [PASS] All 4 static objects properties (CanBeDefault In=1/Out=0, BFS=128, Latency=128, Safety=32, Ring=16384, 48k/2ch/F32)\n");
}

/* --------------------------------------------------------------------------
 * Test 3: Sine Wave Wraparound Bit-Exactness & Echo-Free Silence
 * -------------------------------------------------------------------------- */

static void test_sine_wrap_and_silence(AudioServerPlugInDriverRef drv)
{
    uint32_t regions_before = count_128kb_rw_anon_regions();
    CHECK((*drv)->StartIO(drv, kObjDevice, 1) == noErr, "StartIO");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal),
                 1U, "DeviceIsRunning == 1 after StartIO");

    float tx[BUF_FRAMES * CHANNELS];
    float rx[BUF_FRAMES * CHANNELS];
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mNominalIOBufferFrameSize = BUF_FRAMES;

    /* Reading before any write must return strict all-zero silence */
    memset(rx, 0x7F, sizeof(rx));
    cycle.mInputTime.mSampleTime = 0.0;
    CHECK((*drv)->DoIOOperation(drv, kObjDevice, kObjStreamIn, 1,
                                kAudioServerPlugInIOOperationReadInput, BUF_FRAMES, &cycle, rx, NULL) == noErr,
          "Initial ReadInput");
    for (size_t i = 0; i < BUF_FRAMES * CHANNELS; i++) {
        CHECK(rx[i] == 0.0f, "Initial ReadInput must be strict 0.0f");
    }

    /* Stream 256 buffers (32768 frames = 2 full ring wraparounds) of 440 Hz stereo sine,
       starting at non-aligned frame 16320 so the very first 128-frame buffer splits across 16384! */
    const uint64_t base_frame = 16320ULL;
    float max_err = 0.0f;
    for (uint32_t b = 0; b < 256U; b++) {
        uint64_t st = base_frame + (uint64_t)b * BUF_FRAMES;
        for (uint32_t f = 0; f < BUF_FRAMES; f++) {
            double t = (double)(st + f) / SAMPLE_RATE;
            tx[f * 2U + 0U] = (float)sin(2.0 * M_PI * 440.0 * t);
            tx[f * 2U + 1U] = (float)cos(2.0 * M_PI * 440.0 * t);
        }

        cycle.mOutputTime.mSampleTime = (Float64)st;
        CHECK((*drv)->BeginIOOperation(drv, kObjDevice, 1, kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle) == noErr,
              "BeginIO WriteMix");
        CHECK((*drv)->DoIOOperation(drv, kObjDevice, kObjStreamOut, 1,
                                    kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle, tx, NULL) == noErr,
              "DoIO WriteMix");
        CHECK((*drv)->EndIOOperation(drv, kObjDevice, 1, kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle) == noErr,
              "EndIO WriteMix");

        memset(rx, 0xA5, sizeof(rx));
        cycle.mInputTime.mSampleTime = (Float64)st;
        CHECK((*drv)->DoIOOperation(drv, kObjDevice, kObjStreamIn, 1,
                                    kAudioServerPlugInIOOperationReadInput, BUF_FRAMES, &cycle, rx, NULL) == noErr,
              "DoIO ReadInput");

        CHECK(memcmp(tx, rx, sizeof(tx)) == 0, "Bit-exact 440Hz sine wraparound mismatch");
        for (size_t i = 0; i < BUF_FRAMES * CHANNELS; i++) {
            float e = fabsf(tx[i] - rx[i]);
            if (e > max_err) max_err = e;
        }
    }
    CHECK(max_err == 0.0f, "Max error must be exactly 0.0f");

    /* Confirm 128 KB mmap region is actually resident/mapped after touching all 16384 frames */
    uint32_t regions_active = count_128kb_rw_anon_regions();
    CHECK(regions_active > regions_before, "StartIO must mmap a 128 KB RW anonymous region");

    /* Stop writing: next ReadInput immediately past w_end must be strict all-zero silence (0 echo) */
    uint64_t w_end = base_frame + 256ULL * BUF_FRAMES;

    /* Partial tail overlap: last 32 frames valid, remaining 96 frames strict zero */
    memset(rx, 0x55, sizeof(rx));
    cycle.mInputTime.mSampleTime = (Float64)(w_end - 32ULL);
    CHECK((*drv)->DoIOOperation(drv, kObjDevice, kObjStreamIn, 1,
                                kAudioServerPlugInIOOperationReadInput, BUF_FRAMES, &cycle, rx, NULL) == noErr,
          "Partial tail ReadInput");
    for (uint32_t f = 32U; f < BUF_FRAMES; f++) {
        CHECK(rx[f * 2U] == 0.0f && rx[f * 2U + 1U] == 0.0f, "Past w_end tail must be strict 0.0f");
    }

    /* Full read past w_end for 160 buffers (> 1 full ring cycle) must ALL be strict 0.0f */
    for (uint32_t b = 0; b < 160U; b++) {
        memset(rx, 0x55, sizeof(rx));
        cycle.mInputTime.mSampleTime = (Float64)(w_end + (uint64_t)b * BUF_FRAMES);
        CHECK((*drv)->DoIOOperation(drv, kObjDevice, kObjStreamIn, 1,
                                    kAudioServerPlugInIOOperationReadInput, BUF_FRAMES, &cycle, rx, NULL) == noErr,
              "Post-stop ReadInput");
        for (size_t i = 0; i < BUF_FRAMES * CHANNELS; i++) {
            CHECK(rx[i] == 0.0f, "Post-stop audio must be strict zero (0 echo)");
        }
    }

    /* Discontinuous resume after gap: write 1 buffer far ahead, ensure skipped gap returns 0.0f */
    uint64_t resume_st = w_end + 8192ULL;
    for (size_t i = 0; i < BUF_FRAMES * CHANNELS; i++) tx[i] = 0.75f;
    cycle.mOutputTime.mSampleTime = (Float64)resume_st;
    CHECK((*drv)->DoIOOperation(drv, kObjDevice, kObjStreamOut, 1,
                                kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle, tx, NULL) == noErr,
          "Resume WriteMix");

    memset(rx, 0x55, sizeof(rx));
    cycle.mInputTime.mSampleTime = (Float64)(resume_st - BUF_FRAMES);
    CHECK((*drv)->DoIOOperation(drv, kObjDevice, kObjStreamIn, 1,
                                kAudioServerPlugInIOOperationReadInput, BUF_FRAMES, &cycle, rx, NULL) == noErr,
          "Read inside resume gap");
    for (size_t i = 0; i < BUF_FRAMES * CHANNELS; i++) {
        CHECK(rx[i] == 0.0f, "Discontinuous write gap must be zeroed (0 stale echo)");
    }

    CHECK((*drv)->StopIO(drv, kObjDevice, 1) == noErr, "StopIO");
    uint32_t regions_after = count_128kb_rw_anon_regions();
    CHECK_EQ_U32(regions_after, regions_before, "StopIO must munmap 128 KB region back to baseline");

    printf("  [PASS] 440Hz sine wraparound bit-exact (max_err=0.0f) + post-stop 0-echo + mmap/munmap verified\n");
}

/* --------------------------------------------------------------------------
 * Test 4: Dual-Thread Concurrent Stress Test (10,000 x 512-frame buffers)
 * -------------------------------------------------------------------------- */

typedef struct {
    AudioServerPlugInDriverRef drv;
    _Atomic uint64_t written_buffers;
    _Atomic uint64_t read_buffers;
    _Atomic uint32_t errors;
    uint32_t total_buffers;
    bool paced;
} StressCtx;

static void* writer_thread(void* arg)
{
    StressCtx* ctx = (StressCtx*)arg;
    float buf[BUF_FRAMES * CHANNELS];
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mNominalIOBufferFrameSize = BUF_FRAMES;

    for (uint32_t b = 0; b < ctx->total_buffers; b++) {
        if (ctx->paced) {
            /* Keep writer within half the ring ahead of reader (matching real-time audio cadence) */
            while (b - atomic_load_explicit(&ctx->read_buffers, memory_order_acquire) >= 64U) {
                sched_yield();
            }
        }
        uint64_t st = (uint64_t)b * BUF_FRAMES;
        for (uint32_t f = 0; f < BUF_FRAMES; f++) {
            float tag = (float)((b % 1024U) * 1000U + f);
            buf[f * 2U + 0U] = tag;
            buf[f * 2U + 1U] = -tag;
        }
        cycle.mOutputTime.mSampleTime = (Float64)st;
        if ((*ctx->drv)->DoIOOperation(ctx->drv, kObjDevice, kObjStreamOut, 1,
                                       kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle, buf, NULL) != noErr) {
            atomic_fetch_add(&ctx->errors, 1U);
        }
        atomic_store_explicit(&ctx->written_buffers, (uint64_t)(b + 1U), memory_order_release);
    }
    return NULL;
}

static void* reader_thread(void* arg)
{
    StressCtx* ctx = (StressCtx*)arg;
    float buf[BUF_FRAMES * CHANNELS];
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mNominalIOBufferFrameSize = BUF_FRAMES;

    for (uint32_t b = 0; b < ctx->total_buffers; b++) {
        if (ctx->paced) {
            while (atomic_load_explicit(&ctx->written_buffers, memory_order_acquire) <= b) {
                sched_yield();
            }
        }
        uint64_t st = (uint64_t)b * BUF_FRAMES;
        cycle.mInputTime.mSampleTime = (Float64)st;
        if ((*ctx->drv)->DoIOOperation(ctx->drv, kObjDevice, kObjStreamIn, 2,
                                       kAudioServerPlugInIOOperationReadInput, BUF_FRAMES, &cycle, buf, NULL) != noErr) {
            atomic_fetch_add(&ctx->errors, 1U);
        }
        if (ctx->paced) {
            for (uint32_t f = 0; f < BUF_FRAMES; f++) {
                float expected = (float)((b % 1024U) * 1000U + f);
                if (buf[f * 2U + 0U] != expected || buf[f * 2U + 1U] != -expected) {
                    atomic_fetch_add(&ctx->errors, 1U);
                    break;
                }
            }
        } else {
            for (size_t i = 0; i < BUF_FRAMES * CHANNELS; i++) {
                if (!isfinite(buf[i])) {
                    atomic_fetch_add(&ctx->errors, 1U);
                    break;
                }
            }
        }
        atomic_store_explicit(&ctx->read_buffers, (uint64_t)(b + 1U), memory_order_release);
    }
    return NULL;
}

static void test_concurrent_stress(AudioServerPlugInDriverRef drv)
{
    /* Phase A: 100,000 x 128-frame buffers lock-free streaming verification (0 tears) */
    CHECK((*drv)->StartIO(drv, kObjDevice, 1) == noErr, "StartIO stress A");
    StressCtx ctx = { .drv = drv, .written_buffers = 0, .read_buffers = 0, .errors = 0,
                      .total_buffers = 100000U, .paced = true };
    pthread_t wt, rt;
    CHECK(pthread_create(&wt, NULL, writer_thread, &ctx) == 0, "spawn writer A");
    CHECK(pthread_create(&rt, NULL, reader_thread, &ctx) == 0, "spawn reader A");
    pthread_join(wt, NULL);
    pthread_join(rt, NULL);
    CHECK_EQ_U32(atomic_load(&ctx.errors), 0U, "Paced dual-thread stress 0 tears");
    CHECK((*drv)->StopIO(drv, kObjDevice, 1) == noErr, "StopIO stress A");

    /* Phase B: 100,000 x 128-frame buffers unthrottled concurrent hammer (0 crashes, 0 NaN/Inf) */
    CHECK((*drv)->StartIO(drv, kObjDevice, 1) == noErr, "StartIO stress B");
    StressCtx ctx_raw = { .drv = drv, .written_buffers = 0, .read_buffers = 0, .errors = 0,
                          .total_buffers = 100000U, .paced = false };
    CHECK(pthread_create(&wt, NULL, writer_thread, &ctx_raw) == 0, "spawn writer B");
    CHECK(pthread_create(&rt, NULL, reader_thread, &ctx_raw) == 0, "spawn reader B");
    pthread_join(wt, NULL);
    pthread_join(rt, NULL);
    CHECK_EQ_U32(atomic_load(&ctx_raw.errors), 0U, "Unthrottled dual-thread stress 0 errors");
    CHECK((*drv)->StopIO(drv, kObjDevice, 1) == noErr, "StopIO stress B");

    printf("  [PASS] Dual-thread stress test (100,000 x 128f paced 0-tear + 100,000 unthrottled 0-crash)\n");
}

/* --------------------------------------------------------------------------
 * Test 5: GetZeroTimeStamp Monotonicity & Fixed-Point Clock Accuracy
 * -------------------------------------------------------------------------- */

static void test_zero_timestamp(AudioServerPlugInDriverRef drv)
{
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);

    CHECK((*drv)->StartIO(drv, kObjDevice, 1) == noErr, "StartIO clock");

    Float64 st0 = -1.0, prev_st = -1.0;
    UInt64 ht0 = 0, prev_ht = 0, seed0 = 0;

    CHECK((*drv)->GetZeroTimeStamp(drv, kObjDevice, 1, &st0, &ht0, &seed0) == noErr, "GetZTS initial");
    CHECK(seed0 > 0ULL, "Clock seed > 0");
    CHECK(st0 == 0.0, "Initial sample time == 0");
    prev_st = st0;
    prev_ht = ht0;

    /* Sleep 360 ms (> 1 ZeroTimeStampPeriod = 341.33 ms) while polling monotonicity */
    for (int i = 0; i < 36; i++) {
        usleep(10000);
        Float64 st = 0.0;
        UInt64 ht = 0, seed = 0;
        UInt64 now = mach_absolute_time();
        CHECK((*drv)->GetZeroTimeStamp(drv, kObjDevice, 1, &st, &ht, &seed) == noErr, "GetZTS poll");
        CHECK(seed == seed0, "Clock seed stable while running");
        CHECK(st >= prev_st, "SampleTime monotonic");
        CHECK(ht >= prev_ht, "HostTime monotonic");
        CHECK(ht <= now, "HostTime must not be in the future");
        CHECK(((uint64_t)st % RING_FRAMES) == 0ULL, "SampleTime multiple of 16384");
        prev_st = st;
        prev_ht = ht;
    }

    CHECK(prev_st >= (Float64)RING_FRAMES, "SampleTime advanced at least 1 period in 360 ms");

    /* Exactness check: (prev_ht - ht0) in seconds must match (prev_st - st0) / 48000.0 */
    double host_sec = ((double)(prev_ht - ht0) * (double)tb.numer / (double)tb.denom) / 1e9;
    double sample_sec = (prev_st - st0) / SAMPLE_RATE;
    double drift_ns = fabs(host_sec - sample_sec) * 1e9;
    CHECK(drift_ns < 100.0, "Fixed-point clock drift must be < 100 ns");

    CHECK((*drv)->StopIO(drv, kObjDevice, 1) == noErr, "StopIO clock");

    printf("  [PASS] GetZeroTimeStamp monotonic & accurate (advanced %.0f frames, drift=%.3f ns)\n",
           prev_st - st0, drift_ns);
}

/* --------------------------------------------------------------------------
 * Test 6: Refcount & Repeated StartIO/StopIO Leak Verification
 * -------------------------------------------------------------------------- */

static void test_lifecycle_and_leaks(AudioServerPlugInDriverRef drv)
{
    uint32_t baseline = count_128kb_rw_anon_regions();
    float buf[BUF_FRAMES * CHANNELS];
    memset(buf, 0, sizeof(buf));
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));

    /* Refcount 0 -> 1 -> 2 -> 1 -> 0 */
    CHECK((*drv)->StartIO(drv, kObjDevice, 1) == noErr, "StartIO client 1");
    CHECK((*drv)->StartIO(drv, kObjDevice, 2) == noErr, "StartIO client 2");
    for (uint32_t b = 0; b < 128U; b++) {
        cycle.mOutputTime.mSampleTime = (Float64)((uint64_t)b * BUF_FRAMES);
        (*drv)->DoIOOperation(drv, kObjDevice, kObjStreamOut, 1,
                              kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle, buf, NULL);
    }
    CHECK((*drv)->StopIO(drv, kObjDevice, 2) == noErr, "StopIO client 2 (count 2->1)");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal),
                 1U, "Still running at refcount 1");
    CHECK(count_128kb_rw_anon_regions() > baseline, "Ring still mapped at refcount 1");

    CHECK((*drv)->StopIO(drv, kObjDevice, 1) == noErr, "StopIO client 1 (count 1->0)");
    CHECK_EQ_U32(get_u32_prop(drv, kObjDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal),
                 0U, "Stopped at refcount 0");
    CHECK_EQ_U32(count_128kb_rw_anon_regions(), baseline, "Ring munmapped at refcount 0");

    /* 16 repeated full StartIO -> touch 128 KB -> StopIO cycles: 0 VM leaks */
    for (int iter = 0; iter < 16; iter++) {
        CHECK((*drv)->StartIO(drv, kObjDevice, 1) == noErr, "Repeat StartIO");
        for (uint32_t b = 0; b < 128U; b++) {
            cycle.mOutputTime.mSampleTime = (Float64)((uint64_t)b * BUF_FRAMES);
            (*drv)->DoIOOperation(drv, kObjDevice, kObjStreamOut, 1,
                                  kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle, buf, NULL);
        }
        CHECK((*drv)->StopIO(drv, kObjDevice, 1) == noErr, "Repeat StopIO");
    }
    CHECK_EQ_U32(count_128kb_rw_anon_regions(), baseline, "0 VM region leak across 16 cycles");

    printf("  [PASS] Refcount (0->1->2->1->0) & 16x StartIO/StopIO mmap/munmap 0-leak verified\n");
}

/* --------------------------------------------------------------------------
 * Test 7: WriteMix + ReadInput Throughput Benchmark (ns / 512-frame buffer)
 * -------------------------------------------------------------------------- */

static void bench_throughput(AudioServerPlugInDriverRef drv)
{
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);

    CHECK((*drv)->StartIO(drv, kObjDevice, 1) == noErr, "StartIO bench");

    float tx[BUF_FRAMES * CHANNELS];
    float rx[BUF_FRAMES * CHANNELS];
    for (size_t i = 0; i < BUF_FRAMES * CHANNELS; i++) {
        tx[i] = (float)(i & 255U) * (1.0f / 256.0f);
    }

    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mNominalIOBufferFrameSize = BUF_FRAMES;

    /* Warmup */
    for (uint32_t i = 0; i < 1000U; i++) {
        Float64 st = (Float64)((uint64_t)i * BUF_FRAMES);
        cycle.mOutputTime.mSampleTime = st;
        cycle.mInputTime.mSampleTime = st;
        (*drv)->DoIOOperation(drv, kObjDevice, kObjStreamOut, 1,
                              kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle, tx, NULL);
        (*drv)->DoIOOperation(drv, kObjDevice, kObjStreamIn, 1,
                              kAudioServerPlugInIOOperationReadInput, BUF_FRAMES, &cycle, rx, NULL);
    }

    const uint32_t iters = 100000U;
    uint64_t t0 = mach_absolute_time();
    for (uint32_t i = 0; i < iters; i++) {
        Float64 st = (Float64)((uint64_t)(i + 1000U) * BUF_FRAMES);
        cycle.mOutputTime.mSampleTime = st;
        cycle.mInputTime.mSampleTime = st;
        (*drv)->DoIOOperation(drv, kObjDevice, kObjStreamOut, 1,
                              kAudioServerPlugInIOOperationWriteMix, BUF_FRAMES, &cycle, tx, NULL);
        (*drv)->DoIOOperation(drv, kObjDevice, kObjStreamIn, 1,
                              kAudioServerPlugInIOOperationReadInput, BUF_FRAMES, &cycle, rx, NULL);
    }
    uint64_t t1 = mach_absolute_time();

    /* Prevent dead-code elimination */
    volatile float sink = rx[0] + rx[BUF_FRAMES * CHANNELS - 1U];
    (void)sink;

    CHECK((*drv)->StopIO(drv, kObjDevice, 1) == noErr, "StopIO bench");

    double total_ns = (double)(t1 - t0) * (double)tb.numer / (double)tb.denom;
    double ns_per_buf = total_ns / (double)iters;
    double bytes_per_iter = (double)(BUF_FRAMES * CHANNELS * sizeof(float)) * 2.0; /* 1 KB write + 1 KB read */
    double gb_per_sec = (bytes_per_iter * (double)iters) / total_ns;

    printf("  [BENCH] WriteMix + ReadInput (%u x 128-frame / 1 KB buffers): %.1f ns / buffer (%.2f GB/s, %.4f%% of 2.67ms audio budget)\n",
           iters, ns_per_buf, gb_per_sec, (ns_per_buf / 2666666.7) * 100.0);
}

/* --------------------------------------------------------------------------
 * Test 0: Real CoreFoundation CFPlugIn Bundle Discovery (coreaudiod loader path)
 * -------------------------------------------------------------------------- */

static void test_cfplugin_bundle_discovery(const char* bundle_dir_path)
{
    CFStringRef path_str = CFStringCreateWithCString(NULL, bundle_dir_path, kCFStringEncodingUTF8);
    CHECK(path_str != NULL, "CFStringCreateWithCString bundle path");
    CFURLRef url = CFURLCreateWithFileSystemPath(NULL, path_str, kCFURLPOSIXPathStyle, true);
    CFRelease(path_str);
    CHECK(url != NULL, "CFURLCreateWithFileSystemPath");

    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    CFRelease(url);
    CHECK(plugin != NULL, "CFPlugInCreate on CVMic.driver bundle");

    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    CHECK(factories != NULL && CFArrayGetCount(factories) == 1,
          "Info.plist must register exactly 1 AudioServerPlugIn factory");

    CFUUIDRef factory_uuid = (CFUUIDRef)CFArrayGetValueAtIndex(factories, 0);
    CFUUIDRef expected_factory = CFUUIDCreateFromString(NULL, CFSTR("0A4F4D6C-0BB2-408E-8DBF-FB6370FAB8AB"));
    CHECK(CFEqual(factory_uuid, expected_factory), "Factory UUID matches 0A4F4D6C-0BB2-408E-8DBF-FB6370FAB8AB");
    CFRelease(expected_factory);

    AudioServerPlugInDriverRef drv =
        (AudioServerPlugInDriverRef)CFPlugInInstanceCreate(NULL, factory_uuid, kAudioServerPlugInTypeUUID);
    CHECK(drv != NULL && *drv != NULL, "CFPlugInInstanceCreate invokes CVMic_Create");
    (*drv)->Release(drv);

    CFRelease(factories);
    CFRelease(plugin);
    printf("  [PASS] CFPlugIn bundle discovery (Info.plist Type/Factory UUID -> CVMic_Create)\n");
}

int main(int argc, char** argv)
{
    const char* bundle_bin = (argc > 1) ? argv[1] : "build/CVMic.driver/Contents/MacOS/CVMic";
    const char* bundle_dir = (argc > 2) ? argv[2] : "build/CVMic.driver";
    printf("Loading CVMic driver binary: %s\n", bundle_bin);

    test_cfplugin_bundle_discovery(bundle_dir);

    void* handle = dlopen(bundle_bin, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        fprintf(stderr, "dlopen failed: %s\n", dlerror());
        return 1;
    }

    CreateFn create_fn = (CreateFn)dlsym(handle, "CVMic_Create");
    if (!create_fn) {
        fprintf(stderr, "dlsym(CVMic_Create) failed: %s\n", dlerror());
        return 1;
    }

    AudioServerPlugInDriverRef drv = test_com_and_init(create_fn);
    test_properties(drv);
    test_sine_wrap_and_silence(drv);
    test_concurrent_stress(drv);
    test_zero_timestamp(drv);
    test_lifecycle_and_leaks(drv);
    bench_throughput(drv);

    (*drv)->Release(drv);
    dlclose(handle);

    printf("ALL TESTS PASSED (100%%)\n");
    return 0;
}
