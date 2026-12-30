# `CVMic.driver` — 纯 C11 极简 macOS 虚拟麦克风 HAL 驱动技术规范

> 本文档为 `CVMic.driver`（MIT 开源自研 `AudioServerPlugIn`）的 Stage 1 架构与接口规格说明书。目标是以 **纯 C11、仅链 2 个系统库、~20–32 KB ARM64 二进制、空闲态 0 KB 音频缓冲脏页、亚 15ms 端到端延迟** 的极简虚拟麦克风驱动，彻底替代闭源的 `CheerVibeMic.driver`（232 KB / 4 动态库 / 2048 帧 42.7ms 输入延迟）。

---

## 1. 标识元数据与 Bundle 契约

| 字段 | 规范值 | 说明 |
|---|---|---|
| **Bundle 目录名** | `/Library/Audio/Plug-Ins/HAL/CVMic.driver` | 属主 `root:wheel`，权限 `0755`（`go-w`） |
| **Executable 名** | `CVMic` | 位于 `Contents/MacOS/CVMic` |
| **Bundle Identifier** | `com.cheervibe.virtualmic` | 全新独立标识，不与官方驱动冲突 |
| **Package Type** | `BNDL` | 标准 `CFPlugIn` Bundle |
| **Plug-In Type UUID** | `443ABAB8-E7B3-491A-B985-BEB9187030DB` | `kAudioServerPlugInTypeUUID`（SDK 固定） |
| **Driver Interface UUID** | `EEA5773D-CC43-49F1-8E00-8F96E7D23B17` | `kAudioServerPlugInDriverInterfaceUUID`（SDK 固定） |
| **Factory UUID** | `0A4F4D6C-0BB2-408E-8DBF-FB6370FAB8AB` | 新生成独立 UUID v4 |
| **Factory 导出符号** | `CVMic_Create` | 仅导出此单一 C 符号（`-Wl,-exported_symbol,_CVMic_Create`） |
| **Device UID** | `com.cheervibe.virtualmic.device` | `cvd` 查找唯一主键（优先匹配此 UID，向后兼容旧 UID） |
| **Device 显示名** | `CheerVibe Virtual Mic`（或 `CVMic`） | 避开与可能并存的旧 `CheerVibe Mic` 重名混淆 |
| **Manufacturer** | `CheerVibe Open Source` | 设备制造商名 |
| **Model UID** | `com.cheervibe.virtualmic.model` | 设备型号 UID |
| **Box UID（可选）** | `com.cheervibe.virtualmic.box` | 极简设计可不暴露 Box（`kAudioPlugInPropertyBoxList` 返回 0 字节），与实机已验证稳定行为一致 |

### 最小 `Info.plist` 模板

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>CVMic</string>
    <key>CFBundleIdentifier</key>
    <string>com.cheervibe.virtualmic</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>CVMic</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleSupportedPlatforms</key>
    <array><string>MacOSX</string></array>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>sandboxSafe</key>
    <true/>
    <key>CFPlugInFactories</key>
    <dict>
        <key>0A4F4D6C-0BB2-408E-8DBF-FB6370FAB8AB</key>
        <string>CVMic_Create</string>
    </dict>
    <key>CFPlugInTypes</key>
    <dict>
        <key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key>
        <array><string>0A4F4D6C-0BB2-408E-8DBF-FB6370FAB8AB</string></array>
    </dict>
</dict>
</plist>
```

---

## 2. `AudioServerPlugInDriverInterface` 完整 vtable 规格（已查证 SDK）

证据来源：本机 Xcode SDK `CoreAudio.framework/Headers/AudioServerPlugIn.h`（macOS 27.2）。

工厂函数 `void* CVMic_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID)` 校验 `CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)` 后，返回指向静态全局 `AudioServerPlugInDriverInterface*` 指针的地址（即 `AudioServerPlugInDriverRef`，双重指针语义）。

### 全部 23 个 vtable 槽位精确顺序与签名

| 槽位 | 方法名 | 精确 C 签名 | `CVMic` 实现策略 |
|---:|---|---|---|
| 0 | `_reserved` | `void* _reserved` | `NULL` |
| 1 | `QueryInterface` | `HRESULT (*)(void* inDriver, REFIID inUUID, LPVOID* outInterface)` | 校验 `IUnknownUUID` 或 `kAudioServerPlugInDriverInterfaceUUID`，`AddRef` 并返回 `inDriver`，否则 `E_NOINTERFACE` |
| 2 | `AddRef` | `ULONG (*)(void* inDriver)` | 原子自增静态引用计数（或单例返回 `>=1`） |
| 3 | `Release` | `ULONG (*)(void* inDriver)` | 原子自减静态引用计数 |
| 4 | `Initialize` | `OSStatus (*)(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost)` | 保存 `g_host = inHost`，查询 `mach_timebase_info(&g_timebase)`，返回 `noErr` |
| 5 | `CreateDevice` | `OSStatus (*)(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo*, AudioObjectID*)` | 不支持动态创建，返回 `kAudioHardwareUnsupportedOperationError` |
| 6 | `DestroyDevice` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID)` | 返回 `kAudioHardwareUnsupportedOperationError` |
| 7 | `AddDeviceClient` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo*)` | 返回 `noErr`（无需维护客户端表） |
| 8 | `RemoveDeviceClient` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo*)` | 返回 `noErr` |
| 9 | `PerformDeviceConfigurationChange` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void*)` | 单采样率固定格式，无需动态切换，返回 `noErr` |
| 10 | `AbortDeviceConfigurationChange` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void*)` | 返回 `noErr` |
| 11 | `HasProperty` | `Boolean (*)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*)` | 按 4 个静态对象 ID 分发（见第 3 节） |
| 12 | `IsPropertySettable` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*, Boolean*)` | 绝大部分为 `false`；`kAudioStreamPropertyIsActive` 等可按需处理 |
| 13 | `GetPropertyDataSize` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*, UInt32, const void*, UInt32*)` | 返回属性精确字节数 |
| 14 | `GetPropertyData` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*, UInt32, const void*, UInt32, UInt32*, void*)` | 填充属性值，注意 `CFStringRef` 遵循 Create/Copy 规则需 `CFRetain` 后返回 |
| 15 | `SetPropertyData` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress*, UInt32, const void*, UInt32, const void*)` | 仅接受合法可写属性（如 `BufferFrameSize` 范围内值），其余返回 `kAudioHardwareUnsupportedOperationError` |
| 16 | `StartIO` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, UInt32)` | `pthread_mutex` 保护引用计数：`0 → 1` 时 `mmap` 环形缓冲并初始化时钟锚点 |
| 17 | `StopIO` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, UInt32)` | `pthread_mutex` 保护引用计数：`1 → 0` 时立刻 `munmap` 环形缓冲，**归零物理脏页** |
| 18 | `GetZeroTimeStamp` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64*, UInt64*, UInt64*)` (`CA_REALTIME_API`) | `__uint128_t` 整数定点时钟，零浮点漂移、零锁 |
| 19 | `WillDoIOOperation` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, Boolean*, Boolean*)` | 仅对 `'rite'` (`WriteMix`) 与 `'read'` (`ReadInput`) 置 `*outWillDo = true, *outWillDoInPlace = true` |
| 20 | `BeginIOOperation` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*)` (`CA_REALTIME_API`) | 无操作直接返回 `noErr` |
| 21 | `DoIOOperation` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*, void*, void*)` (`CA_REALTIME_API`) | 无锁读写环形缓冲 + 过期区间自动填零静音（见第 4 节） |
| 22 | `EndIOOperation` | `OSStatus (*)(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*)` (`CA_REALTIME_API`) | 无操作直接返回 `noErr` |

---

## 3. 实机 `CheerVibeMic.driver` 属性探测对比与 `CVMic` 最小对象模型

### 3.1 实机 `CheerVibeMic.driver` 核心属性实测表（已查证事实）

通过只读 CoreAudio HAL API 查询当前运行中的 `CheerVibeMic.driver`（DeviceID `128`，Streams `129/130`，Control `131`）与 `CVMic.driver` 设计取值对照：

| 属性 Selector (FourCC) | Scope | `CheerVibeMic.driver` 实测值 | `CVMic.driver` 设计值 | 设计理由 |
|---|---|---|---|---|
| `TransportType` (`'tran'`) | Global | `'virt'` (`0x76697274`) | `'virt'` | 声明为虚拟音频设备 |
| **`CanBeDefaultDevice` (`'dflt'`)** | **Input** | **`1` (true, RO)** | **`1` (true, RO)** | 允许系统与听写/输入法将其选为默认麦克风 |
| **`CanBeDefaultDevice` (`'dflt'`)** | **Output** | **`0` (false, RO)** | **`0` (false, RO)** | **极关键！防止用户/系统误选作默认扬声器导致全机静音；同时不影响 `cvd` 按 DeviceID 直接开 `AudioDeviceCreateIOProcID` 写入 Output Stream** |
| **`CanBeDefaultSystemDevice` (`'sflt'`)** | **Output** | **`0` (false, RO)** | **`0` (false, RO)** | 同上，禁止成为系统提示音默认输出 |
| `IsHidden` (`'hidn'`) | Global | `0` (RO) | `0` (RO) | 必须可见，供系统设置/输入法枚举 |
| `NominalSampleRate` (`'nsrt'`) | Global | `48000.0` (RW) | `48000.0` (RO/仅接受 48000) | 与 `cvd` 3× 整数倍升采样精确对齐，零额外重采样 |
| `AvailableNominalSampleRates` (`'nsr#'`) | Global | `[(48000, 48000)]` | `[(48000, 48000)]` | 单采样率免去配置变更风暴 |
| `BufferFrameSize` (`'fsiz'`) | Global/In/Out | `512` (RW) | `512` (RW, 默认) | 兼容所有 CoreAudio 客户端 |
| `BufferFrameSizeRange` (`'fsz#'`) | Global/In/Out | `[15, 4096]` | `[16, 4096]` | 覆盖低延迟与大缓冲客户端 |
| **`Latency` (`'ltnc'`)** | **Input / Output** | **`2048` / `0`** | **`512` / `0`**（可配置回退 `1024`） | 见第 4.2 节相位分析：512 帧 = **10.67 ms**，较官方 42.67 ms 砍掉 **75% 延迟**，且保证 Reader 恒落在 Writer 已写区间内 |
| `SafetyOffset` (`'saft'`) | Input / Output | `0` / `0` | `0` / `0` | 同实机，零额外安全偏置 |
| `ZeroTimeStampPeriod` (`'ring'`) | Global | `16384` (RO) | `16384` (RO) | 2 的幂，与环形缓冲帧数一致（`341.33 ms`） |
| `ClockDomain` (`'clkd'`) | Global | `0` (RO) | `0` (RO) | 独立软件时钟域 |
| `ClockIsStable` (`'cstb'`) | Global | `1` (RO) | `1` (RO) | 单调稳定晶振 |
| `PreferredChannelsForStereo` (`'dch2'`) | In / Out | `[1, 2]` / `[1, 2]` | `[1, 2]` / `[1, 2]` | 标准立体声声道映射 |
| `StreamConfiguration` (`'slay'`) | In / Out | `1 buffer, 2 ch` | `1 buffer, 2 ch` | 单交错缓冲（`AudioBufferList`） |
| `Streams` (`'stm#'`) | Output / Input | `[129]` / `[130]` | `[3]` / `[4]` | 仅 2 条流 |
| Stream Format (`'sfmt'` / `'pft '`) | Global | `48000Hz, lpcm, 0x9, 2ch, 32bit, 8bpf` | **完全一致** | `kAudioFormatFlagIsFloat \| kAudioFormatFlagIsPacked` |
| Stream Direction (`'sdir'`) | Global | Out=`0`, In=`1` | Out=`0`, In=`1` | CoreAudio 规定 `0=Output, 1=Input` |
| Stream TerminalType (`'term'`) | Global | Out=`'spkr'`, In=`'micr'` | Out=`'spkr'`, In=`'micr'` | 标明输入为麦克风终端 |
| `Controls` (`'ctrl'`) | Global/In/Out | `[131]`（`NullAudio` 遗留无用布尔开关 `'togl'/'evis'`） | **`[]`（0 个 Control）** | 彻底剔除无用 Control 对象，减小代码体积与属性分发开销 |

### 3.2 极简 4 对象静态拓扑（零堆分配对象树）

```c
enum {
    kObjectID_PlugIn       = kAudioObjectPlugInObject, // 1
    kObjectID_Device       = 2,
    kObjectID_Stream_Out   = 3, // cvd 写入端 (Output, dir=0, term='spkr')
    kObjectID_Stream_In    = 4, // 听写 App 录音端 (Input, dir=1, term='micr')
};
```

- `PlugIn (1)`：`kAudioPlugInPropertyDeviceList = [2]`，`kAudioPlugInPropertyTranslateUIDToDevice` 匹配 `com.cheervibe.virtualmic.device → 2`，`kAudioPlugInPropertyBoxList = []`，`kAudioPlugInPropertyResourceBundle = ""`。
- `Device (2)`：`kAudioObjectPropertyOwnedObjects`（Global=`[3, 4]`、Output=`[3]`、Input=`[4]`），`kAudioDevicePropertyDeviceIsAlive = 1`，`kAudioDevicePropertyDeviceIsRunning` / `IsRunningSomewhere` 按 `atomic_load(&g_io_refcount) > 0` 返回。
- `Stream Out (3)` / `Stream In (4)`：支持 `'sact'`（IsActive，默认 `1`）、`'sdir'`、`'term'`、`'schn'`（StartingChannel=`1`）、`'ltnc'`（`0`）、`'sfmt'` / `'pft '` / `'sfma'` / `'pfta'`。

---

## 4. 纯 C11 极致压榨架构规格

### 4.1 链接依赖与编译目标（仅 2 个动态库）

- **对比官方**：`otool -L CheerVibeMicPlugin` 实测链接 4 个库（`CoreAudio`、`AudioToolbox`、`CoreFoundation`、`libSystem.B.dylib`），Universal 体积 `232 KB`。
- **`CVMic` 目标**：
  - **仅 `#include <CoreAudio/AudioServerPlugIn.h>` 获取纯 C 类型与 FourCC 常量，不链接 `CoreAudio.framework` 与 `AudioToolbox.framework`**；
  - 链接参数仅保留：`-framework CoreFoundation`（`CFUUID`/`CFString`）+ 默认 `libSystem.B.dylib`（`mach_absolute_time`/`mmap`/`pthread`/`memcpy`/`memset`）；
  - 零 Objective-C、零 C++、零 Swift runtime、零 `malloc`；
  - 编译选项：`clang -std=c11 -arch arm64 -bundle -Os -flto -fvisibility=hidden -fno-exceptions -fno-unwind-tables -Wall -Wextra -Werror -Wl,-exported_symbol,_CVMic_Create -Wl,-dead_strip` + `strip -x`，预计单二进制体积极限 **~16–32 KB**。

### 4.2 零锁、零堆分配、零空闲脏页环形缓冲设计

1. **缓冲规格**：
   - `RING_FRAMES = 16384`（`1 << 14`，掩码 `RING_MASK = 16383`），`CHANNELS = 2`，每帧 `2 × sizeof(float) = 8 B`；
   - 总大小 `RING_BYTES = 16384 × 8 = 131,072 B`（恰好 **128 KB = 8 × 16 KB Apple Silicon 页**）。
2. **懒分配与即时归还（空闲态 0 KB 物理脏页）**：
   - 状态锁仅在非实时控制路径 `StartIO` / `StopIO` 使用 `pthread_mutex_t g_state_lock`（实时 IO 路径 **0 锁**）：
   - `StartIO`：加锁 → `if (g_io_count == 0)`：
     1. `float* buf = mmap(NULL, RING_BYTES, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);`（内核保证零页，零 `calloc` 堆碎片）；
     2. 初始化时钟锚点 `g_host_anchor = mach_absolute_time()`、`g_clock_seed++`；
     3. 原子清零 `atomic_store(&g_write_end, 0)`、`atomic_store(&g_has_written, false)`；
     4. `atomic_store_explicit(&g_ring_ptr, buf, memory_order_release)`；
     5. `g_io_count++` → 解锁。
   - `StopIO`：加锁 → `if (--g_io_count == 0)`：
     1. `float* buf = atomic_exchange_explicit(&g_ring_ptr, NULL, memory_order_acq_rel);`
     2. 若 `buf != NULL`，`munmap(buf, RING_BYTES);`（物理页立即归还内核，空闲态 0 KB 音频缓冲脏页！注意：CoreAudio Host 保证在 `StopIO` 调用前已停止该设备的实时 IO 线程回调，无并发悬垂指针风险）。
3. **无锁实时 `DoIOOperation` 与「防回声」有效期校验（P0 避坑）**：
   - `kAudioServerPlugInIOOperationWriteMix ('rite')`（Output Stream，`cvd` 写入）：
     - 取 `uint64_t w_start = (uint64_t)inIOCycleInfo->mOutputTime.mSampleTime;`（假设 `>= 0`）；
     - 将 `ioMainBuffer` 中的 `n = inIOBufferFrameSize` 帧按 `idx = w_start & RING_MASK` 拆为 1 段或 2 段 `memcpy` 写入 `ring`；
     - 写入完成后执行释放栅栏：`atomic_store_explicit(&g_write_end, w_start + n, memory_order_release)`，`atomic_store_explicit(&g_has_written, true, memory_order_release)`。
   - `kAudioServerPlugInIOOperationReadInput ('read')`（Input Stream，听写/会议软件读取）：
     - 取 `uint64_t r_start = (uint64_t)inIOCycleInfo->mInputTime.mSampleTime;`、`uint64_t r_end = r_start + n;`；
     - 读取 `bool written = atomic_load_explicit(&g_has_written, memory_order_acquire);` 与 `uint64_t w_end = atomic_load_explicit(&g_write_end, memory_order_acquire);`；
     - **有效数据区间**：当前环形缓冲中唯一未被覆盖且已被写入的有效样本时间窗口为 `[w_min, w_end)`，其中 `w_min = (w_end > RING_FRAMES) ? (w_end - RING_FRAMES) : 0`；
     - **区间交集拷贝（彻底根除旧缓冲循环回声）**：
       - 计算有效交集 `[v_start, v_end) = [max(r_start, w_min), min(r_end, w_end))`；
       - 若 `!written || v_start >= v_end`：整块 `memset(ioMainBuffer, 0, n * 8)` 返回纯静音；
       - 否则：先对 `[r_start, v_start)` 与 `[v_end, r_end)` 填 `0`，仅对有效区间 `[v_start, v_end)` 从 `ring` 按 `RING_MASK` 1–2 段 `memcpy` 拷贝到输出。
   - **相位对齐验证（为何 Input Latency = `512` 帧足够）**：
     - CoreAudio Host 调度同一设备的 Output 与 Input 周期时，`mOutputTime.mSampleTime` 代表未来即将播放的时间（领先当前硬件时间），`mInputTime.mSampleTime` 代表已经采集完毕的时间（落后当前硬件时间 `InputLatency + SafetyOffset`）。
     - 当 `Input Latency = 512` 帧（10.67 ms，等于 1 个默认 IO Buffer）且 `Output Latency = 0` 时，同一时刻 `mOutputTime` 稳定领先 `mInputTime` ≥ `512` 帧，因此当 Reader 读 `r_start` 时，`cvd` 的 `WriteMix` 早已将 `[r_start, r_start + 512)` 写入 `ring`（若某客户端设置大缓冲如 1024 帧，实测时如出现局部边界欠载，将 `Input Latency` 调至 `1024` 帧 = 21.3 ms 即可 100% 兜底，仍比官方快 2×）。

### 4.3 `GetZeroTimeStamp` 零漂移 `__uint128_t` 定点时钟

```c
// Initialize 时缓存：
// mach_timebase_info(&g_tb);  // Apple Silicon 通常 numer=125, denom=3 (24 MHz)
// 常量：SAMPLE_RATE = 48000, ZERO_TS_PERIOD = 16384

uint64_t now = mach_absolute_time();
uint64_t elapsed = (now > g_host_anchor) ? (now - g_host_anchor) : 0;

// 计算完整周期数（全整数 128-bit，永不溢出、永无浮点累积漂移）：
// elapsed_ns = elapsed * numer / denom
// cycles = floor(elapsed_ns * SAMPLE_RATE / (1e9 * ZERO_TS_PERIOD))
__uint128_t num = (__uint128_t)elapsed * g_tb.numer * 48000ULL;
__uint128_t den = (__uint128_t)g_tb.denom * 1000000000ULL * 16384ULL;
uint64_t cycles = (uint64_t)(num / den);

// 精确反算该周期起点的 host_time：
__uint128_t host_num = (__uint128_t)cycles * 16384ULL * 1000000000ULL * g_tb.denom;
__uint128_t host_den = (__uint128_t)48000ULL * g_tb.numer;

*outSampleTime = (Float64)(cycles * 16384ULL);
*outHostTime   = g_host_anchor + (uint64_t)(host_num / host_den);
*outSeed       = g_clock_seed;
```

---

## 5. macOS 27.2 HAL 插件签名、沙盒与权限规范

### 5.1 已查证事实（本机 macOS 27.2 ARM64, SIP enabled）

1. **`coreaudiod` 主动放行第三方代码**：检查 `/usr/sbin/coreaudiod` 签名与 Entitlements 确认其持有 **`com.apple.private.security.clear-library-validation = true`**，明确允许进程加载 `/Library/Audio/Plug-Ins/HAL/*.driver` 中的非 Apple 第三方 Bundle。
2. **宿主沙盒规则**（`AudioServerPlugIn.h` L38–56）：
   - `coreaudiod` 宿主运行在沙盒内，插件仅允许读取自身 Bundle 与系统框架，不得访问用户目录、不得发起网络或未声明 Mach 服务；
   - `CVMic.driver` 为纯内存虚拟音频 loopback，不读任何文件、不碰网络/IPC，**天然 100% 沙盒安全**；在 `Info.plist` 中声明 `<key>sandboxSafe</key><true/>`（与本机已装 `UURemoteMicrophone.driver` 一致）。
3. **本机已安装第三方 HAL 驱动现状**：`/Library/Audio/Plug-Ins/HAL/` 下 3 个第三方驱动（`CheerVibeMic.driver`、`BDByteCastVirtualSoundCard.driver`、`UURemoteMicrophone.driver`）均采用 `Developer ID Application` + Hardened Runtime 签名（用于商业公证与绕过下载隔离 Gatekeeper）；此前 `CheerVibe` 安装脚本要求 `Developer ID` 是脚本自身校验，并非本机源码编译安装的唯一方式。

### 5.2 合理推断与 Stage 2 待实测边界

- **本地自编译安装（开源用户场景）**：
  - ARM64 Mach-O 二进制在 SIP enabled 下必须具备代码签名（绝不能完全未签名），且安装在 `/Library/Audio/Plug-Ins/HAL/CVMic.driver` 时须满足 `chown -R root:wheel` 与 `chmod -R go-w` 后执行 `sudo killall -9 coreaudiod` 重载。
  - **待实测项（Stage 2 首要验证）**：在 macOS 27.2（`/usr/sbin/coreaudiod` 带有 `com.apple.security.hardened-process` 增强安全）下，本地 **`codesign --force --deep --sign -`（ad-hoc 签名）** 的 `CVMic.driver` 能否直接被 `coreaudiod` 加载并枚举出设备？
    - 若 ad-hoc 通过：开源用户克隆仓库执行 `make install-driver` 即可零证书、零付费 Apple 开发者账号一键安装；
    - 若 ad-hoc 被 `coreaudiod` / AMFI 拒绝：通过 `log show --last 2m --predicate 'process == "coreaudiod" OR subsystem == "com.apple.securityd"'` 定位具体拒绝原因，改用免费 Apple Development 证书或本地受信任自签证书签名并写明文档。
- **公开发布预编译安装包（可选远期）**：若未来在 GitHub Releases 分发预编译 `.driver`/`.pkg`（经浏览器下载带 `com.apple.quarantine` 属性），则仍需 `Developer ID Application` 签名 + Apple Notarization（或由用户本地从源码编译免去隔离属性）。

---

## 6. 证据分级与未知边界汇总

- **已查证事实**：
  - `AudioServerPlugInDriverInterface` 23 字段完整签名、`kAudioServerPlugInTypeUUID` / `kAudioServerPlugInDriverInterfaceUUID`、`kAudioServerPlugInIOOperationWriteMix ('rite')` / `ReadInput ('read')` 均从本机 Xcode SDK 头文件核实；
  - `CheerVibeMic.driver` 的完整 CoreAudio 属性表（特别是 `CanBeDefaultDevice: Input=1, Output=0`、`CanBeDefaultSystemDevice: Output=0`、`Latency: Input=2048, Output=0`、`ZeroTimeStampPeriod=16384`、双流 48kHz/2ch/Float32 `0x9`）均经只读 HAL API 实测；
  - `/usr/sbin/coreaudiod` 持有 `com.apple.private.security.clear-library-validation = true`。
- **合理推断**：
  - `CVMic.driver` 仅链 `CoreFoundation` + `libSystem.B.dylib` 可将体积压至 ~16–32 KB，并在非 IO 期实现 0 KB 音频缓冲物理脏页；
  - 将 Input Latency 从 `2048` 降至 `512` 帧（10.67 ms）可降低 75% 驱动层延迟。
- **未知边界（Stage 2 真机实测清单）**：
  1. macOS 27.2 SIP enabled 下 `coreaudiod` 对 ad-hoc 签名 (`codesign -s -`) `CVMic.driver` 的加载策略；
  2. `Input Latency = 512` 帧在豆包输入法 / 系统听写 / Zoom / 微信等不同缓冲大小客户端下的欠载/相位对齐实测（必要时回退至 `1024` 帧）；
  3. 仅暴露 4 个对象（无 Box Object、无 Volume/Mute Control）在 macOS 27.2「系统设置 → 声音 → 输入」与第三方语音软件中的完整 UI 兼容性；
  4. `cvd` 与 `CVMic.driver` 联合实测休眠唤醒后的时钟锚点连续性与 `StopIO → munmap` 内存归还观测。
