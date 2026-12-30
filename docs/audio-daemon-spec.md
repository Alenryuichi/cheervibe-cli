# CheerVibe Phase 2：语音转发与轻量 Daemon (`cvd`) 技术规范

> 本文档为路线 B（`cv` 纯 Swift CLI + `cvd` 轻量 Swift Daemon）的 Phase 2 架构与协议规格说明书，目标是以 **单一原生 Swift 后台进程（目标二进制 <5 MB、常驻 RSS <15 MB）** 彻底替代约 500 MB 的官方 PyInstaller `CheerVibe.app`，仅保留真正依赖常驻的硬需求：**蓝牙麦克风 SBC 解码与虚拟声卡转发**、**传输驱动的系统默认麦克风切换**、**`0xEB` 上位机动作路由**、以及 **Unix Domain Socket BLE 单连接代理**。

---

## 1. 结论先行与职责边界

| 模块 | 职责 | 技术实现 | 所需 macOS 权限 |
|---|---|---|---|
| **BLE 语音链路** | 监听 `0xEB` 语音事件，下发 `0x27` 控制开/停麦与绿灯，接收 `...2b18` SBC 音频包 | Swift 原生 `CoreBluetooth` | 蓝牙 TCC |
| **SBC 解码器** | 解码 Telink 非标准 10-block SBC（20B/23B → 80 samples @ 16 kHz int16） | 纯 Swift 定点实现（零 C/Python 依赖） | 无 |
| **虚拟麦克风写入** | 16 kHz mono → 48 kHz stereo Float32，直写已安装的 `CheerVibeMic.driver` Output 端 | 原生 CoreAudio HAL `AudioDeviceCreateIOProcID`（显式关闭 Input 流） | **无需麦克风 TCC** |
| **默认麦自动跟随** | 仅在语音推流期切至 `CheerVibe Mic`，尾部排空结束立即恢复原麦克风 | CoreAudio `kAudioHardwarePropertyDefaultInputDevice ('dIn ')` | 无 |
| **BLE 单连接代理** | 通过 Unix Domain Socket 接收 `cv` CLI 请求并在串行 GATT 队列内代发 | `~/Library/Application Support/cheervibe/cvd.sock` (`0600`) | 无 |
| **上位机动作路由** | 处理 `ACT_HOST` (`0xEB`)：唤起 App、Shell 命令、前台 App 路由、Apps/通知中心、窗口贴边 | `NSWorkspace` / `CGEvent` / `AXUIElement` / `HIServices` | 辅助功能 TCC（仅宏/窗口/通知中心按需） |

> **关键资产复用**：官方安装好的 `/Library/Audio/Plug-Ins/HAL/CheerVibeMic.driver`（v2.1.2，已 Apple Developer ID 签名）位于系统级 `/Library/Audio/Plug-Ins/HAL/`，**完全独立于 `/Applications/CheerVibe.app`**。卸载官方 App 后该 HAL 驱动仍正常驻留 `coreaudiod`，`cvd` 直接按 Device UID 读写即可，**无需重新开发或签名 CoreAudio 驱动**。

---

## 2. BLE 音频帧格式与 Telink-SBC 解码规范（已查证事实）

证据来源：`CheerVibe` 内置 PYZ `cheerdots.core.sbc`、`cheerdots.services.voice`、`cheerdots.platform.ble_link` 及实机 `app.log`。

### 2.1 GATT 通道与分包规则

- **音频服务 UUID**：`00010203-0405-0607-0809-0a0b0c0d1911`
- **麦克风通知特征 UUID**：`00010203-0405-0607-0809-0a0b0c0d2b18`（属性 `[notify, read]`）
- **实测传输特征**（macOS MTU=240，ATT 载荷 237B）：
  - 正常形态（23B 整帧）：3 字节精简同步头 `9C 00 00` + 20 字节裸负载；
  - 兼容形态（20B 裸包，本机 `app.log` 实测 `RX ← 音频包 len=20`）：直接上传 20 字节裸负载，无 `9C` 前缀；
  - BLE 通知可能拆包或粘包，需用接收缓冲累积切帧（与 `VoiceService.feed()` 一致）：
    1. 若当前缓冲为空且单次回调恰好 `20 B`（`PAYLOAD_LEN`）且首字节 `!= 0x9C`：视作裸单包帧（并做相邻完全相同 20B 帧去重防 BLE 重传）；
    2. 若检测到 `9C 00 00`、`9C 11 0C` 或 `9C 21 0C` 头：按 `FRAME_LEN = 23 B` 切出整帧；
    3. 会话结束或异常中止时必须调用 `dropPending()` 清空残留半帧缓冲与解码器环形状态，防止下次开头爆音。

### 2.2 帧规整（`normalize_frame`）与字节布局

设备上传的 20B 裸负载或 `9C 00 00 + 20B` 均必须规整为标准 23B 伪头帧后解码：

- **伪头常量**：`PSEUDO_HEADER_8 = [0x9C, 0x11, 0x0C]`（`0x9C` 同步字、`0x11` 对应 16kHz/8sb/MONO/Loudness、`0x0C` 对应 bitpool=12）
- **规整规则**：
  - `len == 23` 且 `frame[0..<3] == [0x9C, 0x00, 0x00]` → 替换为 `PSEUDO_HEADER_8 + frame[3..<23]`
  - `len == 20` 且 `frame[0] != 0x9C` → 拼接为 `PSEUDO_HEADER_8 + frame[0..<20]`
- **23 字节整帧精确布局（反汇编固件 `sbc_encode.a` 确认）**：

| 字节偏移 | 长度 | 含义 | 注意事项 |
|---|---|---|---|
| `0..2` | 3 B | 帧头 `9C 11 0C` | 固定参数：16000 Hz / MONO / 8 subbands / **10 blocks（非标准）** / bitpool=12 / Loudness |
| `3` | 1 B | CRC / 保留字节 | **⚠️ 必须跳过！scale factor 从 index 4 开始，若从 index 3 读会全帧噪声** |
| `4..7` | 4 B | Scale Factors | 8 个子带 × 4 bit（MSB-first 无符号整数 `0..15`） |
| `8..22` | 15 B | 量化音频比特流 | `10 blocks × 12 bit/block = 120 bit = 15 B`，帧校验 `32 + 32 + 120 = 184 bit = 23 B` |

- **产出规格**：每帧解码输出 `10 blocks × 8 subbands = 80 samples`（int16 单声道 @ 16000 Hz，时长恰好 **5.0 ms/帧**，即 **200 帧/秒**）。

### 2.3 纯 Swift 定点 SBC 解码算法规格

按 A2DP 12.6.3–12.6.5 与 Telink RCU 定点合成滤波器（Q16 余弦矩阵 + Q15 原型滤波器，全程 `Int64` 整数运算，零浮点漂移）：

1. **位分配（Loudness, 16 kHz / 8 subbands）**：
   - `SBC_OFFSET8[rate_idx=0 (16kHz)] = [-2, 0, 0, 0, 0, 0, 0, 1]`
   - 对 `sb in 0..<8`：若 `sf[sb] == 0` 则 `bitneed[sb] = -5`；否则 `loudness = sf[sb] - SBC_OFFSET8[0][sb]`，若 `loudness > 0` 取 `loudness >> 1`，否则取 `loudness`。
   - 按标准 A2DP 12.6.3 从 `max_bitneed` 向下迭代 `bitslice` 分配 `bitpool = 12` 位（每子带分配 `bits[sb] ∈ [0, 16]`，且 `bits[sb] == 1` 时不单独占 1 bit 的修正规则按 A2DP 附录 B 实现）。
2. **定点反量化（逐块 `blk in 0..<10`，逐子带 `sb in 0..<8`）**：
   - 若 `b = bits[sb] == 0`，则 `src[sb] = 0`；
   - 否则 MSB-first 读取 `b` bit 无符号整数 `code`，计算（全部用 `Int64` 整数算术）：
     ```
     sample = (((code * 2 + 1) << sf[sb]) / ((1 << b) - 1)) - (1 << sf[sb])
     ```
     （注意：Python 字节码使用整除 `//`；分子分母均非负时与 Swift 整数 `/` 一致。）
3. **8 子带定点合成滤波器（`_synthesis`）**：
   - 维护状态：环形缓冲 `v: [Int64]`（长度 `170`）、索引 `offset: [Int]`（长度 `16`，初始化为 `[0, 16, 32, ..., 144]` 等按步进递减，归零时将 `v[0..<9]` 拷至 `v[160..<169]` 并将 `offset[i]` 重置为 `160`）。
   - 矩阵乘（`i in 0..<16`）：`offset[i] -= 1; v[offset[i]] = (Σ_{sb=0..7} SYN[i][sb] * src[sb]) >> 15`。
   - 80 抽头多相滤波输出 `dst[0..<8]`（`Int16`，每步 10 抽头累加后 `>> 15` 并钳位 `[-32767, 32767]`）。
   - **完整系数表（源自 `cheerdots.core.sbc.SbcDecoder`，已转为有符号 `Int32`）**：
     - `SYN`（16×8 行主序，Q16）：直接按 `uint32 → Int32(bitPattern:)` 映射 `SbcDecoder` 常量表（第 0 行 `[46340, -46341, -46341, 46340, 46340, -46341, -46341, 46340]`，第 4 行全 `0`，第 12 行全 `-65536` 等，实现时可从官方 PYZ 导出 Golden Vector 校验逐采样点 bit-exact 一致）。
     - `PROTO`（80 抽头，Q15）：同样由 `SbcDecoder` 80 项 `Int32(bitPattern:)` 常量表给出（对称原型窗，首项 `0`，第 1 项 `-528`，峰值 `17825`）。

---

## 3. 语音状态机与异常恢复规范（已查证事实）

证据来源：`cheerdots.core.protocol`、`cheerdots.services.controller`（L2740–3920）及 `app.log` L8379–8500 真实会话记录。

### 3.1 `0x27` 音频控制帧格式（`CMD_AUDIO_CTRL = 0x27`）

下行 16B 帧：`0A 03 27 <val> 00 00 ... 00`（经 `...2b11` `withoutResponse` 写入）：

| `<val>` | 常量名 | 设备行为与绿灯状态 | `cvd` 使用场景 |
|---|---|---|---|
| `0x00` | `AUDIO_CTRL_OFF` | 停止麦克风推流，熄灭绿灯 | 语音结束（延迟 `1.0s` 后发）、异常音频复位、断连清理 |
| `0x01` | `AUDIO_CTRL_RECORD` | 开麦推流 + 绿灯闪烁（录音语义） | 仅本地 WAV 录音时用（`cvd` 默认不启用） |
| `0x02` | `AUDIO_CTRL_VOICE` | **开麦推流 + 绿灯闪烁（语音输入语义）** | **`cvd` 标准语音转发默认取值** |
| `0x03` | `AUDIO_CTRL_LED_ONLY` | 不推流、仅绿灯闪烁 | 仅在使用电脑内置麦时作为状态提示 |

### 3.2 `0xEB` 触发与设备直发快捷键原则（V183 口径）

- **设备控制快捷键，上位机绝不重复注入**：当槽位配为 `ACT_VOICE (type=3)`（含 `0x01` 按住说话 / `0x02` 单击切换）且绑定了第三方听写快捷键（如 Apple `Fn` 或 `lctrl+lalt`），**由固件本地通过 BLE HID 按下与抬起该快捷键**；`cvd` 收到 `0xEB` 后**只管开麦推流、转发虚拟声卡、切换默认麦克风，绝不重复合成键码**（避免双发）。
- **状态转换规则**：
  - **按住说话（PTT）**：`phase = DOWN` → 启动会话；`phase = UP` → 进入结束/排空流程；`phase = CANCEL` → 立即取消。兜底：若旧固件漏发 `UP`，在会话活跃时再次收到 `DOWN` 视为结束（防止开麦卡死）。
  - **单击切换（Toggle）**：`phase = TRIGGER / UP`（视固件上报相位，实机 `app.log` 见槽 5/8 触发时收 `0xEB` 抬起帧）：无会话 → 启动；有会话 → 结束。

### 3.3 完整语音会话时序与 6 条硬性防护定时器

```mermaid
sequenceDiagram
    participant Dev as CheerVibe 硬件
    participant CVD as cvd Daemon
    participant CA as CoreAudio (CheerVibe Mic)
    participant App as 第三方听写/输入法

    Dev->>App: BLE HID 直发快捷键 (如 Apple Fn / Ctrl+Opt)
    Dev->>CVD: BLE Notify 0xEB (语音槽触发)
    CVD->>CA: 启动 IOProc 输出流 (仅 Output, 关闭 Input)
    CVD->>CA: 记住当前真实麦，切默认输入 → CheerVibe Mic
    CVD->>Dev: TX 0x27 = 0x02 (开麦推流 + 绿灯闪烁)
    Note over CVD: 启动首包看门狗 (2.5s)
    loop 持续说话 (~200 帧/秒, 5ms/帧)
        Dev->>CVD: Notify ...2b18 (20B/23B Telink-SBC)
        CVD->>CA: 解码 16k→48k Stereo Float32 写入环缓
        CA->>App: Loopback Input 实时送达音频
    end
    Dev->>App: BLE HID 抬起/再次触发快捷键
    Dev->>CVD: BLE Notify 0xEB (语音结束)
    Note over CVD: 若帧数 < 20 (短按保护)，延后 1.0s 再进入收尾
    Note over CVD: 排程 1.0s 后发停麦 + 1.3s 后结束本地会话
    loop 尾部补收窗口 (0 ~ 1.3s，不丢最后几包)
        Dev->>CVD: 在途 SBC 尾包继续解码写入
        CVD->>CA: 写入尾包 PCM
    end
    Note over CVD: t + 1.0s
    CVD->>Dev: TX 0x27 = 0x00 (停麦 + 灭绿灯)
    Note over CVD: t + 1.3s (尾部补收完成)
    CVD->>CA: 停止/静音虚拟麦，切回原系统默认真实麦克风
    Note over CVD: t + 4.0s (停麦后 3.0s 验证)
    CVD->>CVD: 核查是否仍有残余音频包
```

6 条经官方实机踩坑验证的定时器/阈值常量（`cheerdots.services.controller`）：

| 常量 | 实测值 | 工程原因与防坑作用 |
|---|---|---|
| `SHORT_TAP_MIN_FRAMES` | `20` 帧 (100 ms) | 设备收 `0x27=2` 到出首包约耗时 65 ms；快速短按抬手时往往为 0 帧 |
| `SHORT_TAP_GRACE_S` | `1.0 s` | 抬手时帧数 `< 20` 则宽限等待最多 1.0s 让推流起来后再进入停麦排空 |
| `MIC_OFF_DRAIN_S` | `1.0 s` | 抬手后延迟 1.0s 再发 `0x27=0x00`，让硬件与 BLE 缓冲区内的尾部语音先推完 |
| `VOICE_TAIL_DRAIN_S` | `1.3 s` (`MIC_OFF_DRAIN_S + 0.3s`) | 本地会话与虚拟麦克风多保持 0.3s（共 1.3s），确保最后半秒人声完整送达第三方软件 |
| `MIC_OFF_VERIFY_S` | `3.0 s` | 发完 `0x27=0x00` 后 3s 内统计迟到包数量，确认硬件停麦生效 |
| `VOICE_FIRST_PACKET_S` | `2.5 s` | 开麦 2.5s 未收到任何 `...2b18` 包触发一次自动重订阅（`VOICE_RECOVER_ONCE=true`），避免假开麦 |

**异常未停麦自动复位（Stray Audio Guard）**：
- 在「非活跃会话、非尾部补收、非停麦排空」状态下收到任何 `...2b18` 音频包，说明硬件麦克风异常滞留开启（例如上次崩溃或丢包导致 `0x27=0x00` 未送达）。
- `cvd` 首次检测到即记录日志并**立即补发 `0x27 = 0x00`**（带 2s 节流避免风暴），强制熄灭绿灯、阻止硬件持续耗电。

---

## 4. CoreAudio 虚拟麦克风原生接入规范（零 PortAudio 纯 Swift 方案）

### 4.1 已安装驱动实机剖析（已查证事实）

通过 `CoreAudio` HAL API 与 `strings` 实测 `/Library/Audio/Plug-Ins/HAL/CheerVibeMic.driver`：
- **Bundle ID / 版本**：`com.cheerdots.cheervibe.virtualmic` (`v2.1.2`)
- **设备标识**：
  - Name: `CheerVibe Mic`
  - Device UID: **`com.cheerdots.cheervibe.virtualmic.device`**（唯一可靠查找键，勿仅按名称查找）
  - Box UID: `com.cheerdots.cheervibe.virtualmic.box`
  - Model UID: `com.cheerdots.cheervibe.virtualmic.model`
- **硬件流规格**（双向 Loopback，基于 Apple `NullAudio` AudioServerPlugIn 改造，无自定义私有 Property）：
  - Output Stream（写入端）与 Input Stream（录音端）各 1 条；
  - 固定格式：`48000.0 Hz`，`kAudioFormatLinearPCM ('lpcm')`，`flags = 0x9`（`kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked`，即交错 Float32），`2 channels`，`32 bits/channel`，`8 bytes/frame`；
  - 默认 `Buffer Frame Size = 512`（约 10.67 ms/回调）。

### 4.2 Swift 原生写入实现（直接替代 PortAudio / sounddevice）

参考官方 `cheerdots.platform.mac_mic_stream.MacMicStream` 的底层方案，Swift 直接调用系统 `CoreAudio.framework`（零第三方依赖）：

1. **按 UID 查找 `AudioDeviceID`**：查询 `kAudioHardwarePropertyDevices ('dev#')` 遍历匹配 `kAudioDevicePropertyDeviceUID ('uid ') == "com.cheerdots.cheervibe.virtualmic.device"`，并校验同时存在 Input (`inpt`) 与 Output (`outp`) 流。
2. **注册渲染回调**：`AudioDeviceCreateIOProcID(deviceID, renderProc, context, &ioProcID)`。
3. **⚠️ 必做关键步骤：显式关闭 Output 进程的 Input 录音流**：
   - 在调用 `AudioDeviceStart` 之前，对 `deviceID` 设置属性：
     - `mSelector = kAudioDevicePropertyIOProcStreamUsage ('suse')`
     - `mScope = kAudioDevicePropertyScopeInput ('inpt')`
     - `mElement = kAudioObjectPropertyElementMain (0)`
     - 载荷 `AudioHardwareIOProcStreamUsage { mIOProc: ioProcID, mNumberStreams: 1, mStreamIsOn: [0] }`
   - **原因**：`CheerVibe Mic` 是双向设备，若不关闭 Input 流，CoreAudio 会为 `cvd` 触发 macOS 麦克风 TCC 权限弹窗、在菜单栏亮橙点，并额外占用录音通道。
4. **启动与实时渲染（Lock-Free 原则）**：
   - 调用 `AudioDeviceStart(deviceID, ioProcID)`。
   - **重采样与环缓**（在 BLE 解码线程完成，**绝不在 Audio IOProc 实时线程分配内存或阻塞**）：
     - 16 kHz `Int16` → `/ 32768.0` 转 `Float32`（可选乘软件增益 `gain / 100.0` 并钳位 `[-1, 1]`）；
     - 16 kHz → 48 kHz 恰好 **3× 整数倍升采样**（80 samples → 240 frames），线性插值（或 `Accelerate.vDSP`）即可保证毫秒级零开销；单声道复制到左右 2ch 交错写入 SPSC 环形缓冲（上限 `2.0 s = 96000 frames`，超限丢弃最旧帧防累积延迟）。
   - **IOProc 回调**：直接从 SPSC 环缓拷贝 `mDataByteSize / 8` 帧到 `outOutputData->mBuffers[0].mData`；缓冲不足部分 `memset` 填 `0` 输出纯静音。
   - **常驻占位可选开关（`hold` 模式）**：参考官方 V343 设计，若开启 `hold`，启动后保持 IOProc 常开（空闲写 0），会话开始免去重新建流延迟（~20ms）。

### 4.3 传输驱动的系统默认麦克风切换与恢复（V95 口径）

严格遵循「**传输驱动，绝非连接驱动**」（避免非语音期间系统默认麦停在静音虚拟声卡导致会议软件无声）：

1. **切入时机**（语音会话开始、下发 `0x27=0x02` 前）：
   - 读取当前默认输入设备：`AudioObjectGetPropertyData(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice ('dIn '), ...)`；
   - 若当前默认设备 **不是** `CheerVibe Mic`，将其 `AudioDeviceID` 与 `DeviceUID` 记录为 `previousInputDevice`；
   - 写入默认输入设备：`AudioObjectSetPropertyData(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice ('dIn '), ..., &cheerVibeMicID)`（在独立串行队列执行，不阻塞 BLE 回调线程）。
2. **恢复时机**（尾部补收 `1.3s` 结束 / BLE 断连 / `cvd` 收到 `SIGTERM`/`SIGINT`）：
   - 若 `previousInputDevice` 仍在线，恢复为该设备；若已被拔出（如蓝牙耳机断开），则回落到首个非虚拟真实输入设备（优先内置 `MacBook Pro Microphone`）。
3. **启动自检与双防呆保护**：
   - `cvd` 启动时若发现系统默认输入设备**异常滞留**在 `CheerVibe Mic`（上次崩溃未恢复），自动切回真实麦克风；
   - `cvd` **永远不修改** `kAudioHardwarePropertyDefaultOutputDevice ('dOut')` 为虚拟麦，且若检测到系统默认输出被误设为 `CheerVibe Mic`（全机静音故障），自动纠正回真实扬声器（同官方 `sync_system_speaker`）。

---

## 5. `cvd` 轻量 Swift Daemon 架构设计

### 5.1 核心架构决策：`cv` CLI 与 `cvd` 的 BLE 单连接协同

| 方案 | 机制 | 延迟与体验 | CoreBluetooth 稳定性 | 结论 |
|---|---|---|---|---|
| **方案 A（推荐）：Unix Domain Socket 透明代理** | `cvd` 持有唯一 BLE 长连接与串行 GATT 队列；`cv` 探测到 `cvd.sock` 即走本地 RPC 代发，`cvd` 未运行时 `cv` 回退直连 | **<50ms**（免扫描/免建连/免握手） | **最优**：全程零断连切换，彻底规避 macOS 27.2 断连爆栈 | **✅ 采用** |
| **方案 B（备选）：互斥暂停重连** | `cv` 发信号让 `cvd` 断开 BLE → `cv` 自己建连读写 → 退出后再唤醒 `cvd` 重连 | 2–4 秒（每次双端重连握手） | **高风险**：反复断连重连正是触发 `-[CBService invalidate]` 崩溃的根因 | ❌ 放弃 |

**Unix Domain Socket 代理协议约定（供 `cv` 与 `cvd` 共同遵守）**：
- **Socket 路径**：`~/Library/Application Support/cheervibe/cvd.sock`（目录 `0700`，Socket `0600`，仅当前用户可读写；同步维护 `cvd.pid` 与 `flock` 单实例锁）。
- **传输格式**：单行 NDJSON（`\n` 分隔）请求/响应，与 `cv --json` 信封风格保持一致：
  - 请求：`{"id": 1, "method": "ble.status" | "ble.read_slots" | "ble.write_slot" | "ble.apply_profile" | "ble.read_fields" | "ble.write_field" | "ble.raw", "params": {...}}`
  - 响应：`{"id": 1, "ok": true, "data": {...}}` 或 `{"id": 1, "ok": false, "error": {"type": "...", "code": ..., "message": "..."}}`
- **并发与隔离保证**：
  - `cvd` 内部所有 BLE 下行命令统一进入单一 **串行 GATT 调度器**（严格遵守 `0xE5` ≥12ms、`0xE0` ≥120ms、`0xE1 FF` ≥20ms、`0xE6` 串行等回执）；
  - 语音推流进行中收到写槽请求时，默认排队等待语音结束或返回 `busy`（避免配置刷写干扰实时音频流）。
- **与官方 App 互斥检测**：`cvd` 启动时检查是否存在运行中的 `CheerVibe` 进程（`NSRunningApplication` bundle ID 或进程名），若检测到则拒绝抢占并给出明确错误码与提示。

### 5.2 `ACT_HOST` (`0xEB`) 上位机事件极简路由

`cvd` 监听 `0xEB` 统一槽事件，对 `ACT_HOST (type=2)` 提供极简但高价值的 macOS 原生能力（规则声明在 `~/.config/cheervibe/daemon.yaml`）：

| 动作类型 | 对应槽码 / 扩展名 | macOS 原生实现 | 依赖权限 |
|---|---|---|---|
| **唤起 App / 应用组轮切** | `code=65` (`launch`) | `NSWorkspace.shared.openApplication(at:configuration:)`；多 App 组按当前前台 App 循环切下一应用 | 无 |
| **打开 Apps (原 Launchpad)** | `code=71` (`apps`) | 打开 `/System/Applications/Apps.app`（兼容 macOS 27.2，无需 `#160` 快捷键） | 无 |
| **运行自定义命令** | `code=68` (`exec`) | `Process` 异步派生执行，带超时保护 | 无 |
| **多键宏** | `code=67` (`macro`) | `CGEvent(keyboardEventSource:virtualKey:keyDown:)` 串行注入 | 辅助功能 TCC |
| **前台 App 动态路由** | `cvd` 规则扩展 | 通过 `NSWorkspace.shared.frontmostApplication?.bundleIdentifier` 按应用映射不同快捷键（如 Chrome `Cmd+[/]`、IDE Navigate Back/Forward） | 辅助功能 TCC |
| **窗口几何管理** | `cvd` 规则扩展（贴左/贴右/居中/最大化） | `AXUIElementCopyAttributeValue` / `SetAttributeValue` (`kAXPositionAttribute` / `kAXSizeAttribute`)，彻底取代有缺陷的 `Cmd+方向键` | 辅助功能 TCC |
| **系统手势兜底** | Mission Control / App Exposé / 显示桌面 / 通知中心 | `HIServices` `CoreDockSendNotification`（已查证 27.2 导出）或 AX 点击状态栏时钟（通知中心） | 无（通知中心需 AX） |

### 5.3 macOS 27.2 CoreBluetooth 稳定性与 `launchd` 托管方案

针对实机实证的 **`-[CBService invalidate]` 无限递归爆栈崩溃** 与 **`MIC failure` 配对失效**，`cvd` 强制采取以下工程加固：

1. **建连路径**：已配对且被 HID 占用的设备不广播，必须先调 `centralManager.retrieveConnectedPeripherals(withServices: [SVC_DATA, SVC_AUDIO, SVC_OTA])` 获取 `CBPeripheral`，找不到再降级扫描；每次连上按 `0xA0 → 0xC5(0x01) → 0xE7 → 0xE9(0x02)` 握手（同时顺带解决 `0xC5` 仅存 RAM 的换机/重启重置问题）。
2. **规避 `CBService invalidate` 爆栈**：
   - **长连接单实例**，彻底消除高频断连/重连循环；
   - 在 `didDisconnectPeripheral` 回调中：**先将 `peripheral.delegate = nil`，不要在回调同步栈内再调用 `cancelPeripheralConnection` 或遍历 services**，投递到 `DispatchQueue.main.asyncAfter(deadline: .now() + 0.5)` 释放旧引用，再按指数退避（`2s → 4s → 8s → 16s → 30s` 封顶）重连；
   - 切勿订阅 OTA 特征 `...2b12`，切勿对已 `isNotifying == true` 的特征重复调 `setNotifyValue(true, for:)`。
3. **`MIC failure` (Code=31) 熔断**：识别 `CBInternalErrorDomain Code=31` 或错误描述含 `mic failure` 时，立即停止重连循环，写入结构化状态 `needs_repair`（供 `cv status`/`cv doctor` 提示用户在系统蓝牙设置中忽略并重配对）。
4. **`launchd` 托管配置**（`~/Library/LaunchAgents/com.cheervibe.cvd.plist`，由 `cv daemon install / uninstall / status / logs` 管理）：
   - `ProgramArguments`: `["/usr/local/bin/cvd", "--config", "~/.config/cheervibe/daemon.yaml"]`（或编译为内置 `Info.plist` 的轻量 `.app` Bundle 内的可执行文件，确保 macOS 蓝牙 TCC 拥有稳定独立的 Bundle ID `com.cheervibe.cvd`！）
   - `RunAtLoad`: `true`
   - `KeepAlive`: `{ "SuccessfulExit": false }`（崩溃自动拉起，正常 `cv daemon stop` 退出不重启）
   - `ThrottleInterval`: `10`（防极端蓝牙故障时拉起风暴）
   - `StandardOutPath` / `StandardErrorPath`: `~/Library/Logs/cheervibe/cvd.log`（配内置日志轮转，单文件上限 5 MB）

---

## 6. 证据分级与未知边界

- **已查证事实**：
  - `CheerVibeMic.driver` v2.1.2 位于 `/Library/Audio/Plug-Ins/HAL/`，UID `com.cheerdots.cheervibe.virtualmic.device`，双向 48 kHz / 2ch / Float32 `lpcm`，无私有 CoreAudio Property。
  - 官方 macOS 写入路径通过 `AudioDeviceCreateIOProcID` + `kAudioDevicePropertyIOProcStreamUsage ('suse')` 关闭 Input 流写入虚拟麦，并用 `kAudioHardwarePropertyDefaultInputDevice ('dIn ')` 实现传输驱动切换。
  - Telink SBC 参数为 16 kHz / MONO / 8 sb / 10 blocks / bitpool 12 / 23B 整帧（index 3 跳过、index 4 开始读 scale factor），`0x27` 取值 `0/1/2/3` 及 6 个排空/看门狗定时常量均源自 PYZ 字节码与 `app.log` 实证。
- **合理推断**：
  - Swift 原生 `CoreBluetooth` + 延迟释放 + 指数退避可显著降低乃至规避 Bleak/PyObjC 触发的 `-[CBService invalidate]` 爆栈概率（仍须在 macOS 27.2 上做断连/睡眠唤醒压测验证）。
  - Unix Domain Socket 透明代理能让 `cv` CLI 与 `cvd` 在无需断开蓝牙的前提下无缝共存。
- **未知边界（需 Phase 2 实机验证）**：
  1. `cvd` 作为裸 Mach-O 二进制嵌入 `__TEXT,__info_plist` 运行于 `launchd` LaunchAgent 下时，macOS 27.2 蓝牙 TCC 是否稳定持久授权，还是必须包裹在极简 `.app` Bundle（`CheerVibeDaemon.app`）中运行（优先推荐验证 `.app` 包壳）。
  2. `SbcDecoder` 纯 Swift 移植需抓取一组真机 `...2b18` 原始 20B 包作为 Golden Test，与官方 `cheerdots.core.sbc` 输出逐采样点对比确认零偏差（RMS 误差 = 0）。
  3. macOS 休眠唤醒（`NSWorkspace.didWakeNotification`）后 `CheerVibeMic` 的 CoreAudio IOProc 是否需要销毁重建以防止唤醒后静音。
