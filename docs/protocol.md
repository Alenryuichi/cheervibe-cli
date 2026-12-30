# CheerVibe BLE 字节级协议规范（Phase 1）

> **适用目标**：CheerVibe / CheerDots 2（型号 `CHP04003`，实测固件 `V1.0.6`，协议 `V3.3` / `0x2A28 = V0.3.3`）  
> **证据来源**：官方客户端 `/Applications/CheerVibe.app/Contents/MacOS/CheerVibe` 内置 Python 3.13.7 `PYZ.pyz`（`cheerdots.core.protocol`、`slot_proto`、`touch_zones`、`keymap_v2`、`dpi`、`platform.ble_link`、`services.controller`）及本机实测 `app.log` / `.ips` 崩溃报告。  
> **用途**：供 Swift CLI（`cv`）与后续轻量 Daemon（`cvd`）作为唯一字节级协议真源与单元测试对齐基准。

---

## 1. GATT 服务与特征 UUID

| 通道 | Service UUID | Characteristic UUID | 属性 | 用途与注意事项 |
|---|---|---|---|---|
| **数据通道（主控）** | `00010203-0405-0607-0809-0a0b0c0d1910` | `00010203-0405-0607-0809-0a0b0c0d2b10` | `notify, read` | **主通知通道**：状态帧、回执、槽读回、快照、动作事件 |
| 数据通道（副通知） | `...1910` | `00010203-0405-0607-0809-0a0b0c0d2b14` | `notify, read` | 固件存在该特征，主订阅只用 `2b10` |
| **数据通道（写入）** | `...1910` | `00010203-0405-0607-0809-0a0b0c0d2b11` | `write-without-response, read` | **全部下行命令通道**；必须用 `.withoutResponse`（`response=False`） |
| 音频通道（Phase 2） | `00010203-0405-0607-0809-0a0b0c0d1911` | `00010203-0405-0607-0809-0a0b0c0d2b18` | `notify, read` | 麦克风 20B/包 SBC 音频流 |
| 音频通道（扬声器） | `...1911` | `00010203-0405-0607-0809-0a0b0c0d2b19` | `write-without-response, read` | 音频下行（本项目暂不用） |
| OTA 通道 | `00010203-0405-0607-0809-0a0b0c0d1912` | `00010203-0405-0607-0809-0a0b0c0d2b12` | `write-without-response, read` | **严禁订阅 notify**（必报 `CBATTErrorDomain Code=6`） |
| 电量服务 | `0000180f-0000-1000-8000-00805f9b34fb` | `00002a19-0000-1000-8000-00805f9b34fb` | `read, notify` | 1 字节电量百分比（`0..100`） |
| 设备信息服务（DIS） | `0000180a-0000-1000-8000-00805f9b34fb` | `00002a24-...` / `2a26` / `2a28` / `2a25` | `read` | Model(`CHP04003`) / FW(`V1.0.6`) / SW 协议版本(`V0.3.3`) / Serial |
| GAP 名称 | `00001800-0000-1000-8000-00805f9b34fb` | `00002a00-0000-1000-8000-00805f9b34fb` | `read` | 广播设备名（如 `CheerVibe_1`） |

### macOS 建连与节流硬约束
1. **HID 占用时不广播**：设备已通过 macOS 系统蓝牙配对连接时不会发广播，必须优先调用 `CBCentralManager.retrieveConnectedPeripherals(withServices: [SVC_DATA, SVC_AUDIO, SVC_OTA])` 获取 `CBPeripheral`。
2. **MTU 与分帧**：macOS 系统协商 MTU = `240`（ATT 单包上限 `237B`）；协议层采用 **16 字节定长帧**（`FRAME_LEN = 16`），接收通知可能粘包，需按 16 字节切片（`protocol.split_frames`）。
3. **单在途 GATT 与写入节流**：
   - `2b11` 仅支持 `write-without-response`（无 ATT 写回执），必须按命令类型节流：
     - `0xE5` 事务槽写：帧间 `≥ 12 ms`
     - `0xE6` 单槽写：串行等待 `0x0C E6` 回执后再写下一槽（实测固件写 Flash 耗时 `~400–700 ms`，超时建议 `≥ 2.0 s`）
     - `0xE0` 写 Flash 字段：帧间 `≥ 120 ms`（或等 `0x0C` 回读确认）
     - `0xE1 FF` 读全部字段：固件按 `≥ 20 ms` 间隔连发多帧 `0x0C`
4. **避坑**：
   - 捕获 `CBInternalErrorDomain Code=31 ("MIC failure")` 时立刻中止，提示用户在系统蓝牙忽略设备重新配对；
   - macOS 27.2 CoreBluetooth 在高频断连重连时存在 `-[CBService invalidate]` 无限递归爆栈（本机已存 7 份 `.ips`），CLI 应采用「单次建连 → 批量操作 → 断开退出」短生命周期，严禁密集重连循环；
   - 写前检测官方 `CheerVibe` 进程（存在并发争抢同一 GATT 通道风险）。

---

## 2. 通用帧格式与上行分流规则

### 2.1 下行命令帧（Host → Device，写 `2b11`）

```text
Offset:  0      1       2      3 .. 15
Bytes:  [0x0A] [LEN]  [CMD]  [PARAMS ... 补 0 至 16 字节]
```

- `Byte 0`：固定 Report ID `0x0A`
- `Byte 1`：`LEN = 1 + 1 + len(params)`（含 `LEN` 自身 1 字节 + `CMD` 1 字节 + 参数字节数，不含 `Byte 0`）
- `Byte 2`：命令字 `CMD`
- `Byte 3..15`：参数，不足 16 字节尾部补 `0x00`
- **唯一非 16B 短帧特例**：`0xEC` 同步窗口（`slot_proto.cmd_sync_window`）发送 4 字节：`0A 03 EC 01`（开）/ `0A 03 EC 00`（关）。

### 2.2 上行通知帧分流优先级（Device → Host，收 `2b10`）

由于固件复用 `0x0A` 和 `0x0C` Report ID，解析器**必须严格按以下顺序**匹配每一帧（16 字节）：

| 优先级 | 匹配条件 | 帧类型 | 解析说明 |
|---|---|---|---|
| 1 | `frame[0..3] == 0A 0F ED` | **槽完整读回（`0xED`）** | `frame[3..16]` 为 13B `SlotConfig` |
| 2 | `frame[0] == 0x0A && frame[2] == 0xE8` | **设备信息上报（`0xE8`）** | `frame[3..12]` 为 9B 设备信息体 |
| 3 | `frame[0] == 0x0A` | **设备状态帧（`0x0A`）** | 见 §3.1（电量/DPI/模式/能力位/MAC） |
| 4 | `frame[0..2] == 0C EC && frame[2] == 0x02` | **同步窗口回执（`0xEC`）** | `frame[5]`：`1`=已进入静默，`0`=已退出 |
| 5 | `frame[0] == 0x0C && frame[1] >= 0xE0` | **槽协议/事务回执（`0x0C`）** | `[1]=cmd, [2]=rcp, [3]=err, [4]=tx_id, [5]=slot` |
| 6 | `frame[0] == 0x0C && frame[1] < 0xE0` | **标量字段读回/写回执（`0x0C`）** | `[1]=fid, [2]=val, [3]=result, [4]=layout_ver` |
| 7 | `frame[0] == 0x12` | **槽状态快照（`0x12`）** | `[2]=start, [3]=count(1..4)`, 后续每 3B `(slot, code, flags)` |
| 8 | `frame[0] == 0xEB` | **统一槽动作事件（`0xEB`）** | `frame[3..9]` 为 6B `SlotEvent` |
| 9 | `frame[0] == 0x10` / `0x0F` / `0x11` | 空中事件 / 触摸帧 / 旧动作事件 | Phase 1 CLI 可忽略或仅打日志 |

---

## 3. 握手全链路与状态/回执帧定义

### 3.1 连接后必发握手序列（按序执行）

1. **读 DIS 特征**：`0x2A24`（校验型号属于 `CHP04003` / `CHP07002`）、`0x2A26`（固件版本如 `V1.0.6`）、`0x2A28`（软件/协议版本，去 `V` 及前导 `0.` 得 `3.3`）。
2. **订阅通知**：订阅 `2b10`（必选）、`2A19` 电量（可选）。
3. **发 `0xA0` 状态查询**：`0A 04 A0 00 00 ...` → 设备回报 `0x0A` 状态帧，并自动连推 9 帧 `0x12` 槽状态快照（34 槽，4 槽/帧，约 7.5ms/帧）。
4. **发 `0xC5` 设置 OS 类型（仅存 RAM，每次连接必发）**：
   - `0A 03 C5 <os_type> ...`
   - **枚举（`protocol.OS_*`）**：`0=None, 1=macOS, 2=Windows, 3=Android, 4=iOS, 5=Linux, 6=HarmonyPC, 7=HarmonyPhone`
   - ⚠️ **注意**：`0xC5` 仅改 RAM 不写 Flash；不发时固件按 MTU 猜测 OS，猜错将进入 `UNKNOW_OS_TYPE` 导致语义组合键静默失效。
5. **发 `0xE7` 槽协议探测**：`0A 02 E7 00 ...` → 等待 `0A 0B E8 ...` 应答，读取 `caps` 与 `slot_count`（本机为 `0x00070FBF`、`34` 槽）。
6. **发 `0xE9` 上位机身份上报**：
   - `0A 08 E9 <platform_id> <ver_major> <ver_minor> <ver_patch> <conn_type> <platform_flags> ...`
   - ⚠️ **致命差异警告**：`0xE9` 的 `platform_id` 与 `0xC5` 的 `OS_*` **编号相反**！
     - `0xE9` 枚举（`slot_proto.PLAT_*`）：`1=Windows, 2=macOS, 3=Linux, 4=HarmonyPC, 5=Android, 6=iOS, 7=HarmonyPhone`
     - `conn_type`：`1=直连`, `2=经 App`
     - `platform_flags`（**必须与 `platform_id` 一致，否则设备拒收**）：`bit0=桌面(1..4)`, `bit1=移动(5..7)`, `bit2=主修饰键为Cmd(macOS=2, iOS=6)` → **macOS 固定为 `0x05`**（Win=`0x01`, iOS=`0x06`, Android=`0x02`）。
   - 等待 `0C E9 02 00 00 00` 回执。
7. **（读配置时）读标量字段与槽记录**：
   - 发 `0xE1 FF`（读常规字段）+ `0xE1 1E`（读滚轮速度）；
   - 逐槽发 `0xED <slot>`（`1..15` 或 `1..slot_count`）读回完整 13B `SlotConfig`。

### 3.2 `0x0A` 设备状态帧（16 字节）

| Byte | 字段 | 说明 |
|---|---|---|
| `0` | `report_id` | `0x0A` |
| `1` | `features` | `bit0`=空中模式(`1=air, 0=ground`)、`bit2`=双指缩放、`bit3`=边缘触控、`bit5`=滚轮反转 |
| `2` | `capability_hi` | 能力位高字节（本机实测 `0xDC`：`bit3`=本地组合键HID、`bit4`=指针HID设备发、`bit7`=地面双指HID；同时兼容旧 `auth_code` 字段） |
| `3` | `battery` | 电量 `0..100`（`>100` 视为无效 `None`） |
| `4` | `dpi_raw` | 当前 DPI 索引（`26/40/53/66/80` 对应 `800/1200/1600/2000/2400`） |
| `5` | `key_raw` | 状态/按键变化码（`0x00`=无、`0x01`=模式切换、`0x05`=语音会话、`0x06`=连接就绪） |
| `6` | `region` | 区域编号 |
| `7` | `device_type` | 设备版本（`1=普通, 2=纯录音, 3=转文字, 4=AI语音, 5=AI高级`） |
| `8` | `capability` | 能力位低字节（本机实测 `0xF2`，`bit1`=支持 `0xE0/E1` 自定义字段） |
| `9` | `cfg_layout_ver` | 字段表版本（本机实测 `0x06`） |
| `10..15` | `mac` | 6 字节设备 MAC（大端十六进制字符串，如 `AABBCC112233`） |

### 3.3 `0xE8` 设备信息帧（封装在 `0x0A` 内）

```text
Offset:  0     1     2     3       4..6              7..10          11
Bytes:  [0x0A][LEN] [0xE8][model] [ver_maj,min,pat] [caps u32 LE]  [slot_count]
```

- `model`：`1 = CheerDots 2`, `2 = CheerDots Pro`
- `ver`：3 字节协议版本（V3.3 固件报 `0x00, 0x03, 0x03` → `0.3.3`，仅诊断，真源以 GATT `0x2A28` 为准）
- `caps`（`u32` 小端，本机实测 `0x00070FBF`）：
  - `bit0 (0x0001)`：`CAP_D_VOICE_HOLD` 语音保持
  - `bit1 (0x0002)`：`CAP_D_BUILTIN_ASR` 内置识别
  - `bit2 (0x0004)`：`CAP_D_LOCAL_COMBO` 本地组合键
  - `bit3 (0x0008)`：`CAP_D_MOBILE_CODES` 移动端码段
  - `bit4 (0x0010)`：`CAP_D_MULTI_SLOT` 多槽独立保持
  - `bit5 (0x0020)`：`CAP_D_SLOT_PROTO` **v3 槽协议**（决定是否走槽协议）
  - `bit6 (0x0040)`：`CAP_D_SCREEN` 带屏幕
  - `bit7 (0x0080)`：`CAP_D_TOUCH_AREA` 带触摸区
  - `bit8 (0x0100)`：`CAP_LAUNCHPAD` 启动台 `0x47`
  - `bit9 (0x0200)`：`CAP_SLOT_STATUS` 槽状态快照 `0x12`
  - `bit10 (0x0400)`：`CAP_SYNC_STATE` 同步窗口 `0xEC`
  - `bit11 (0x0800)`：`CAP_D_APPLE_FN` **设备发送 Apple Fn（`caps2`）**
  - `bit16 (0x10000)`：`CAP_SLOT_READBACK` **完整槽读回 `0xED`**
  - `bit17 (0x20000)`：`CAP_SINGLE_SLOT` **单槽保存 `0xE6`**
- `slot_count`：本机为 `34`（`0x22`）。

### 3.4 `0x12` 槽状态快照帧 & `0x13` 主动拉取

- 下行拉取：`0A 03 13 00 ...`（16B）
- 上行快照：`[0]=0x12 | [1]=len | [2]=start_slot | [3]=count(1..4) | [4 + 3*i]={slot, click_code, flags}`
- `flags` 位定义：
  - `bit0 (0x01)`：`valid`（槽有效/已启用）
  - `bit1 (0x02)`：`downgraded`（降级/无效码警告）
  - `bit2 (0x04)`：`has_param`（带非零 `param1/param2`）
  - `bit3 (0x08)`：`active`（当前按下/激活中）

### 3.5 `0x0C` 回执状态码与错误码枚举

**槽命令回执（`frame[0] == 0x0C && frame[1] >= 0xE0`）**：`[0]=0x0C | [1]=cmd | [2]=rcp | [3]=err | [4]=tx_id | [5]=slot`

| `rcp` 回执态 | 含义 | `err` 错误码 | 常量名 | 含义 |
|---|---|---|---|---|
| `0` | `RCP_RECEIVED` 已收到 | `0` | `ERR_NONE` | 无错误 |
| `1` | `RCP_VALIDATED` 已校验 | `1` | `ERR_BAD_LENGTH` | 非法长度 |
| `2` | `RCP_APPLIED` 已生效 | `2` | `ERR_BAD_SLOT` | 非法槽号 |
| `3` | `RCP_REJECTED` 被拒绝 | `3` | `ERR_RESERVED_NOT_ZERO` | `C1`/`C2` 保留位非零 |
| | | `4` | `ERR_NO_TXN` | 事务不存在 |
| | | `5` | `ERR_TXN_ID_MISMATCH` | 事务 ID 不匹配 |
| | | `6` | `ERR_SLOT_INCOMPLETE` | 槽表不完整（缺槽） |
| | | `7` | `ERR_CRC_MISMATCH` | CRC16 不匹配 |
| | | `8` | `ERR_NOT_SUPPORTED` | 能力不支持 |
| | | `9` | `ERR_BUSY` | 配置忙（建议退避 `0.6s` 重试） |

**标量字段回执（`frame[0] == 0x0C && frame[1] < 0xE0`）**：`[0]=0x0C | [1]=fid | [2]=value | [3]=result | [4]=layout_ver`
- `result`：`0=成功`, `1=未知/只读 FID`, `2=值越界`, `3=Flash 写失败`。

---

## 4. 槽位配置编码（`SlotConfig` 13B）与写入协议

### 4.1 15 个活动槽位定义（CheerDots 2 / `slot_count = 34`）

| 槽号 `slot_id` | 物理位置 | 逻辑状态数 | 支持的 `ACT_*`（协议层） |
|---|---|---|---|
| `1` / `2` / `3` | 空中正面按压：上(`z1`) / 中(`z2`) / 下(`z3`) | 3 (`click/double/long`) | `NONE(0)` / `HID(1)` / `HOST(2)` / `VOICE(3)` |
| `4` / `5` | 物理侧键：左侧(`key4`) / 右上角(`key5`) | 3 (`click/double/long`) | 同上（支持 `caps2` Apple Fn） |
| `6` / `7` / `8` / `9` | 空中触摸 4 向：顶左 / 顶右 / 左上 / 左下 | 1 (`click`) | `NONE(0)` / `HID(1)`（含 `0x24` 任意组合键） / `HOST(2)` |
| `10` / `11` | 地面单指左右滑：`G1` 左滑 / `G2` 右滑（仅上 1/3 区） | 1 (`click`) | 同上 |
| `12` / `13` / `14` / `15` | 地面双指 4 向：`G3` 上 / `G4` 下 / `G5` 左 / `G6` 右 | 1 (`click`) | 同上 |
| `16 .. 34` | 空置禁用槽（CheerPlay 用 `16..19`） | — | 事务提交时必须写 `empty_slot(sid)` |

### 4.2 `SlotConfig` 13 字节二进制布局

```text
Offset:  0        1           2    3    4     5    6    7     8    9    10    11   12
Field:  [slot_id][type_byte] [c_cd c_p1 c_p2][d_cd d_p1 d_p2][l_cd l_p1 l_p2][C1] [C2]
                             |<--- click --->|<--- double -->|<---- long --->|
```

- `Byte 0` (`slot_id`)：`1 .. slot_count`（`1..34`）
- `Byte 1` (`type_byte`)：每状态占 2 bit，值为 `ACT_NONE=0`, `ACT_HID=1`, `ACT_HOST=2`, `ACT_VOICE=3`：
  ```text
  type_byte = (click_type & 0x03)
            | ((double_type & 0x03) << 2)
            | ((long_type & 0x03) << 4)
  // bits 6..7 固定为 0
  ```
- `Bytes 2..4` (`click`)、`5..7` (`double`)、`8..10` (`long`)：每状态固定 3 字节 `[action_code, param1, param2]`。
  - ⚠️ **实现陷阱**：未启用的 `double`/`long` 状态必须将对应 `*_type` 置为 `0 (ACT_NONE)` 且三字节置 `00 00 00`。
- `Byte 11` (`C1` / `caps`)：
  - `bit0 (0x01)`：`CAP_ENABLED`（槽总使能；若置 `1`，`click_type` 不可为 `0`）
  - `bit1 (0x02)`：`CAP_DOUBLE_ON`（双击使能；若置 `1`，`double_type` 不可为 `0`；双击窗口 260ms）
  - `bit2 (0x04)`：`CAP_LONG_ON`（长按使能；若置 `1`，`long_type` 不可为 `0`；长按阈值 600ms）
  - `bits 3..7 (0xF8)`：**保留位必须为 `0`**，非零固件返 `ERR_RESERVED_NOT_ZERO(3)`。
- `Byte 12` (`C2` / `caps2` — **Apple Fn 编码规则**)：
  - 仅当设备 `0xE8 caps` 宣告 `CAP_D_APPLE_FN (bit11 = 0x800)` 时允许非零，否则必须为 `0x00`；
  - `bit0 (0x01)`：`STATE_CLICK` 附加 Apple Fn 键；
  - `bit1 (0x02)`：`STATE_DOUBLE` 附加 Apple Fn 键；
  - `bits 2..7 (0xFC)`：**保留位必须为 `0`**；
  - **合法组合约束（`check_slot_table`）**：仅当对应状态为 `ACT_HID && code == 36 (0x24)` 或 `ACT_VOICE && code in (1, 2)` 时才允许置位对应 Fn bit：
    - 纯 `Fn` 键：`C2` 对应 bit 置 `1`，`param1 = 0x00, param2 = 0x00`；
    - `Fn + 键`（如 `Fn+F`）：`C2` 对应 bit 置 `1`，`param1 = mod_mask, param2 = hid_usage`。
- **显式禁用空槽 `empty_slot(sid)`**：`[sid, 00, 00, 00, 00, 00, 00, 00, 00, 00, 00, 00, 00]`（13B）。

### 4.3 写入流程 A：单槽保存（`0xE6`，V1.0.6 `bit17=1` 支持）

1. 构造 16B 帧：`0A 0F E6 <13B SlotConfig>`
2. 写入 `2b11`（`withoutResponse`）
3. 等待 `0x0C` 回执：`0C E6 <rcp> <err> 00 <slot_id>`
   - `rcp == 2 (RCP_APPLIED) && err == 0` 表示已持久化写入 Flash 并生效；
   - `rcp == 3 (RCP_REJECTED)` 查 `err` 报错。
4. （强校验推荐）发 `0A 03 ED <slot_id> ...` 读回 `0A 0F ED <13B>`，逐字节比对。

### 4.4 写入流程 B：事务批量原子写（`0xEA` / `0xE5` / `0xEF` + CRC16）

适用于 `profile apply` 全量刷写，保证断连不会写半张表：

1. **（可选，若 `bit10=1`）进入同步窗口**：发 4B `0A 03 EC 01`，等 `0C EC 02 00 00 01`（超时 200ms 忽略继续）；注意固件硬超时 3 秒，超过 2 秒需重发 `0A 03 EC 01` 续期。
2. **准备完整 34 槽表**：按 `slot_id = 1..34` 升序排列，未配置的槽用 `empty_slot(sid)` 补齐（`len == 34`）。
3. **计算 CRC-16/CCITT-FALSE**：
   - 参数：`width=16, poly=0x1021, init=0xFFFF, refin=false, refout=false, xorout=0x0000`
   - 标准测试向量：`CRC16(b"123456789") == 0x29B1 (10673)`
   - 输入数据：槽 `1..34` 升序拼接的 `34 × 13 = 442` 字节。
4. **发 `BEGIN (0xEA)`**：`0A 06 EA <tx_id:1> <slot_count:1(=0x22)> <gen_lo:1> <gen_hi:1> 00...` → 等 `0C EA` 回执（`tx_id` 每次递增 `1..255`）。
5. **逐槽发 `WRITE (0xE5)`**：按 `sid = 1..34` 发 `0A 0F E5 <13B SlotConfig>`，**每帧间隔 `≥ 12 ms`**。`0xE5` 成功不回 ACK，若中途收到 `0C E5 03 <err> <tx_id> <sid>` 则立即中止事务。
6. **发 `COMMIT (0xEF)`**：`0A 06 EF <tx_id:1> <slot_count:1(=0x22)> <crc_lo:1> <crc_hi:1> 00...`（**CRC 低字节在前**） → 等 `0C EF 02 00 <tx_id> 00` 回执（若 `err == 9 BUSY`，退避 `0.6s` 重试）。
7. **（若开了同步窗口）退出同步窗口**：发 4B `0A 03 EC 00`。
8. **强制回读校验**：逐槽发 `0xED`（或至少抽检 1..15 槽）比对 13B 载荷。

---

## 5. 动作码表与 `0x24` 自定义 HID 组合键编码

### 5.1 完整动作码表（`slot_proto.UI_ACTIONS` / `keymap_v2.CODE_NAMES`）

#### `ACT_NONE (0)`
- `0 (0x00)`：无动作（`p1=0, p2=0`）

#### `ACT_HID (1)` — 设备本地直发蓝牙 HID（掉电保存，无需常驻）
| Code (Dec / Hex) | 动作名 | 说明 / macOS 平台实测注意 |
|---|---|---|
| `1 / 0x01`, `2 / 0x02`, `3 / 0x03` | 鼠标左键 / 右键 / 中键 | 通用 |
| `4 / 0x04`, `5 / 0x05` | 鼠标后退 / 前进 | 通用（部分系统未启用） |
| `6..10 / 0x06..0x0A` | 复制 / 粘贴 / 剪切 / 撤销 / 全选 | 依赖 `0xC5` OS 类型（macOS 用 Cmd） |
| `11 / 0x0B` | 任务切换 | macOS `Cmd+Tab` (`8, 43`) |
| `12..15 / 0x0C..0x0F` | 窗口贴左 / 右 / 最大化 / 最小化 | `CODE_SEMANTICS` 写 `Cmd+方向键`，macOS 原生窗口贴边需第三方工具或改 `0x24` |
| `16 / 0x10`, `17 / 0x11`, `31 / 0x1F` | 音量 + / 音量 - / 静音 | Consumer Page 通用 |
| `18 / 0x12`, `19 / 0x13`, `20 / 0x14` | 上一曲 / 下一曲 / 播放暂停 | Consumer Page 通用 |
| `21 / 0x15`, `22 / 0x16` | PageUp / PageDown | 通用 |
| `23..27 / 0x17..0x1B` | Enter / Backspace / Esc / Space / Tab | 通用 |
| `28 / 0x1C`, `29 / 0x1D` | 放大 / 缩小 | 依赖 OS |
| `30 / 0x1E` | 显示桌面 | ⚠️ macOS 语义表为 `(0, 104)` 即 **F13**（非默认 F11=68），纯 CLI 建议改写 `0x24` 发 `F11 (0x00, 0x44)` |
| `32 / 0x20`, `33 / 0x21` | 横向滚动 正 / 负 | 设备直发 HID 滚轮 |
| `34 / 0x22`, `35 / 0x23` | 纵向滚动 正 / 负 | 设备直发 HID 滚轮 |
| **`36 / 0x24`** | **自定义快捷键（单组合键）** | **`p1 = mod_mask`, `p2 = HID Usage`（+ 可选 `C2` Apple Fn）；不依赖 `0xC5` OS 猜测，macOS 首选！** |
| `37 / 0x25` | 任务视窗（Mission Control） | macOS 语义 `(1, 82)` = `Ctrl+Up`（官方在 macOS 也直接转 `0x24 (0x01, 0x52)`） |
| `38 / 0x26`, `39 / 0x27` | 上一个 / 下一个虚拟桌面 | macOS 语义 `(1, 80)` = `Ctrl+Left` / `(1, 79)` = `Ctrl+Right` |
| `40 / 0x28` | 锁定屏幕 | macOS 语义 `(9, 17)` = `Ctrl+Cmd+N`（⚠️ 与系统 `Ctrl+Cmd+Q (9, 20)` 不一致，建议改用 `0x24`） |
| `41 / 0x29`, `42 / 0x2A` | 浏览器前进 / 后退 | macOS 语义 `(8, 48)` = `Cmd+]` / `(8, 47)` = `Cmd+[` |
| `43..46 / 0x2B..0x2E` | 方向键 上 / 下 / 左 / 右 | 通用 |

#### `ACT_HOST (2)` — 仅上报 `0xEB` 事件，依赖主机 Daemon 执行
- `65 (0x41)` 唤起常用 App、`66 (0x42)` 切换预设、`67 (0x43)` 多键宏、`68 (0x44)` 运行上位机命令、`69 (0x45)` 打开设置页、`71 (0x47)` 启动台、`74 (0x4A)` 截图。
- `param1 = 0, param2 = 0`。

#### `ACT_VOICE (3)` — 语音槽（上报 `0xEB` DOWN/UP，同时可选本地发快捷键）
- `action_code`：`1` = `VOICE_TYPE_PTT`（按住说话，松手发 UP）、`2` = `VOICE_TYPE_HOLD`（按下切换保持，再按结束）、`3` = `VOICE_TYPE_ASR`（内置语音识别，本地不发键）。
- `param1 = mod_mask`, `param2 = HID Usage`（可选搭配 `C2` Apple Fn）；`code == 3` 时 `p1 = p2 = 0`。

### 5.2 `0x24` 自定义组合键修饰键位掩码（`param1`）与 USB HID Usage（`param2`）

**修饰键掩码（标准 USB HID Keyboard Modifier Byte，`touch_zones._MOD_MASK` / `slot_proto.VOICE_MOD_*`）**：
| Bit | 值 | 含义 | macOS 对应键 |
|---|---|---|---|
| `bit0` | `0x01` | `LCTRL`（通用 `ctrl` 默认映射左键） | Left Control (`⌃`) |
| `bit1` | `0x02` | `LSHIFT` | Left Shift (`⇧`) |
| `bit2` | `0x04` | `LALT` | Left Option (`⌥`) |
| `bit3` | `0x08` | `LGUI` (`LWIN`) | Left Command (`⌘`) |
| `bit4` | `0x10` | `RCTRL` | Right Control |
| `bit5` | `0x20` | `RSHIFT` | Right Shift |
| `bit6` | `0x40` | `RALT` | Right Option |
| `bit7` | `0x80` | `RGUI` (`RWIN`) | Right Command |

> 允许纯修饰键组合（如 `lctrl+lalt` → `param1 = 0x05, param2 = 0x00`）。

**常用 USB HID Keyboard/Keypad Page (0x07) Usage 速查（`touch_zones._HID_USAGE`）**：
- `a..z`：`0x04..0x1D`（`4..29`）
- `1..9, 0`：`0x1E..0x27`（`30..39`）
- `Enter=0x28(40)`, `Esc=0x29(41)`, `Backspace=0x2A(42)`, `Tab=0x2B(43)`, `Space=0x2C(44)`
- `-=0x2D(45)`, `==0x2E(46)`, `[=0x2F(47)`, `]=0x30(48)`, `\=0x31(49)`, `;=0x33(51)`, `'=0x34(52)`, `` `=0x35(53) ``, `,=0x36(54)`, `.=0x37(55)`, `/=0x38(56)`, `Caps=0x39(57)`
- `F1..F12`：`0x3A..0x45`（`58..69`，其中 **`F11 = 0x44 (68)`**）；扩展功能键 `F13..F20`：`0x68..0x6F`（`104..111`）
- `Insert=0x49(73)`, `Home=0x4A(74)`, `PageUp=0x4B(75)`, `Delete=0x4C(76)`, `End=0x4D(77)`, `PageDown=0x4E(78)`
- 方向键：`Right=0x4F(79)`, `Left=0x50(80)`, `Down=0x51(81)`, `Up=0x52(82)`

---

## 6. 标量字段（`0xE0/0xE1/0xE2`）与专用参数命令

### 6.1 标量字段读写重置
- **写字段 `0xE0`**：`0A 04 E0 <fid> <val> 00...`（立即生效并写 Flash，等 `0C <fid> <val> <result> <ver>` 回执）
- **读字段 `0xE1`**：`0A 04 E1 <fid> 00 ...`（`fid = 0xFF` 触发设备按 FID 升序连发全部常规字段；`0x1E` 需单独查）
- **恢复字段默认 `0xE2`**：`0A 03 E2 00 ...`

| FID (Hex / Dec) | 名称 | 读写与取值范围 | 备注 |
|---|---|---|---|
| `0x01` (1) | 空中指针速度（触摸灵敏度） | RW，`1..100`（UI 用 10 档：`10, 20, ..., 100`，50=×1.00） | 写 Flash |
| `0x07` (7) | DPI 索引上限 | R（实测返回 `63` / 状态位提示上限 `80`） | 诊断 |
| `0x08` / `0x09` / `0x1F` | 能力低字节 / 字段表版本(`6`) / 能力高字节 | RO（只读） | `READONLY_CAPABILITY_FIDS` |
| `0x0D` (13) | 长按连发间隔 (ms) | RW（默认 `100`） | 写 Flash |
| `0x0E` (14) / `0x0F` (15) | 键码表版本 / 语音保持能力(`0x46`) | RO | 能力查询 |
| `0x10` (16) | 空中事件 `0x10` 上报开关 | RW（`0/1`） | 诊断/Daemon 用 |
| `0x11` (17) / `0x12` (18) | 触摸事件掩码 / 按压事件掩码 | RW（默认 `7`） | 诊断 |
| `0x13` (19) | 轻触最大时长 | RW（默认 `30`） | 写 Flash |
| `0x15` (21) / `0x16` (22) | 滑动起始位移(`8`) / 移动节流 ms(`20`) | RW | 写 Flash |
| `0x17` (23) / `0x18` (24) | 按压长按阈值(`50`) / 双击间隔上限 | RW | 写 Flash |
| `0x1E` (30) | 滚轮滚动速度 | RW，`1..10` 档（默认 `5`） | 写 Flash，需单独 `0xE1 1E` 读回 |

> 注：旧协议 v2 的槽位 FID（`0x02..0x06, 0x0A..0x0C, 0x1B..0x1D, 0x20..0x75`）在 V3.1+ 槽协议设备上已废弃，严禁写入。

### 6.2 专用参数与控制命令（均 16B 定长帧）

| CMD | 名称 | 参数字节 (`Byte 3..`) | 持久化 | 说明 |
|---|---|---|---|---|
| `0x22` | 设置 DPI | `[index]` | Flash | 预设：`26=800, 40=1200, 53=1600, 66=2000, 80=2400` |
| `0xC2` | 双指缩放开关 | `[0\|1]` | Flash | `1=开, 0=关` |
| `0xC3` | 地面惯性滚动开关 | `[0\|1]` | Flash | 仅控地面单指快滑 |
| `0xC4` | 边缘触控开关 | `[0\|1]` | Flash | `1=开, 0=关` |
| `0xC5` | OS 类型 | `[0..7]` | **RAM** | **macOS=`1`**，每次建连必发 |
| `0xC6` | 滚轮方向反转 | `[0\|1]` | Flash | `1=自然滚动/反转, 0=传统` |
| `0xC7` | 空中纵向惯性滚动 | `[0\|1]` | Flash | 仅控空中左侧纵滑，默认开 |
| `0x27` | 麦克风/绿灯控制（Phase 2） | `[0\|1\|2\|3]` | RAM | `0=停麦, 1=录音, 2=语音开麦+绿灯闪, 3=只闪绿灯不开麦` |
| `0x28` | Agent 状态灯效（Phase 2） | `[0..4]` | RAM | `0=绿常亮, 1=黄3s闪, 2=黄快闪, 3=绿闪后常亮, 4=红闪` |
| `0x46` | 按槽语音保持（Phase 2） | `[slot_id, 0\|1]` | RAM | `slot_id=0` 全局，`1..22` 单槽；`1=保持, 0=释放` |
| `0xA1` | 请求设备代发一次按键 | `[mod_mask, hid_usage]` | RAM | 遥控发键 |

### 6.3 `0xEB` 统一动作事件帧（Device → Host，Phase 2 用）

```text
Offset:  0     1     2     3         4          5       6            7        8
Bytes:  [0xEB][0x08][0xEB][slot_id] [state&0x3][phase] [action_code][param1] [param2] ...
```
- 解析切片：`frame[3..9]`（6 字节 `SlotEvent`）
- `state_id`：`0=click, 1=double, 2=long`
- `phase`：`0=TRIGGER(一次性), 1=DOWN(按下), 2=UP(释放), 3=CANCEL(取消)`。

---

## 7. Golden Byte Vectors（官方 Python 3.13.7 PYZ 实测生成）

以下全部 25 组向量均由本机直接加载 `/Applications/CheerVibe.app` 内置 `cheerdots.core.protocol` 与 `cheerdots.core.slot_proto` 执行输出，Swift 单元测试须逐字节严格相等。

### 7.1 CRC-16/CCITT-FALSE 基准向量
- `CRC16(b"123456789")` = **`0x29B1`**（`10673`）
- `CRC16(34 × empty_slot(1..34))`（442 字节全禁用表）= **`0x7BFB`**
- `CRC16(tbl34)`（含下方 `V09(slot1)` + `V10(slot5)` + `V11(slot6)`，其余 31 槽为 `empty_slot`）= **`0x406B`**（`16491`，线路小端 `6b 40`）

### 7.2 下行命令帧（TX → `2b11`）

| ID | 用途与输入参数 | 长度 | 精确 Hex 字节 |
|---|---|---|---|
| **V01** | 握手查询状态 `0xA0` | 16B | `0a 04 a0 00 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V02** | 设置 OS = macOS (`0xC5`, `OS_MAC=1`) | 16B | `0a 03 c5 01 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V03** | 槽协议探测 `0xE7` | 16B | `0a 02 e7 00 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V04** | 上位机身份 `0xE9`（macOS=`2`, v`1.0.0`, 直连=`1`, flags=`0x05`） | 16B | `0a 08 e9 02 01 00 00 01 05 00 00 00 00 00 00 00` |
| **V05** | 读槽配置 `0xED`（slot=`1`） | 16B | `0a 03 ed 01 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V06** | 主动拉取槽状态快照 `0x13` | 16B | `0a 03 13 00 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V07** | 开启同步窗口 `0xEC`（短帧） | 4B | `0a 03 ec 01` |
| **V08** | 关闭同步窗口 `0xEC`（短帧） | 4B | `0a 03 ec 00` |
| **V09** | 单槽写 `0xE6`：槽1（click=HID Enter `0x17`, double=HID `0x24` Ctrl+Right `01 4F`, long=None, C1=`0x03`, C2=`0x00`） | 16B | `0a 0f e6 01 05 17 00 00 24 01 4f 00 00 00 03 00` |
| **V10** | 单槽写 `0xE6`：槽5（click=VOICE PTT `0x01` + Apple Fn `C2=0x01`, double=HID `0x24` Esc `00 29`, long=None, C1=`0x03`） | 16B | `0a 0f e6 05 07 01 00 00 24 00 29 00 00 00 03 01` |
| **V11** | 单槽写 `0xE6`：槽6空中顶左滑（click=HID `0x24` Ctrl+Left `01 50`, double/long=None, C1=`0x01`, C2=`0x00`） | 16B | `0a 0f e6 06 01 24 01 50 00 00 00 00 00 00 01 00` |
| **V12** | 事务槽写 `0xE5`：槽16显式禁用空槽 `empty_slot(16)` | 16B | `0a 0f e5 10 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V13** | 事务开始 `0xEA`（tx=`1`, slots=`34`, gen=`1`） | 16B | `0a 06 ea 01 22 01 00 00 00 00 00 00 00 00 00 00` |
| **V14** | 事务提交 `0xEF`（tx=`1`, slots=`34`, crc=`0x406B` 对应 `tbl34`） | 16B | `0a 06 ef 01 22 6b 40 00 00 00 00 00 00 00 00 00` |
| **V15** | 读全部标量字段 `0xE1 FF` | 16B | `0a 04 e1 ff 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V16** | 写空中灵敏度 `0xE0`（FID=`0x01`, val=`60`） | 16B | `0a 04 e0 01 3c 00 00 00 00 00 00 00 00 00 00 00` |
| **V17** | 写滚轮速度 `0xE0`（FID=`0x1E`, val=`5`） | 16B | `0a 04 e0 1e 05 00 00 00 00 00 00 00 00 00 00 00` |
| **V18** | 字段恢复出厂 `0xE2` | 16B | `0a 03 e2 00 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V19** | 设置 DPI = 1200（`0x22`, idx=`40=0x28`） | 16B | `0a 03 22 28 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V20** | 滚轮反转开 `0xC6` | 16B | `0a 03 c6 01 00 00 00 00 00 00 00 00 00 00 00 00` |
| **V21** | 双指缩放开 `0xC2` / 地面惯性开 `0xC3` / 边缘触控开 `0xC4` / 空中惯性开 `0xC7` | 16B | `0a 03 c2 01 ...` / `0a 03 c3 01 ...` / `0a 03 c4 01 ...` / `0a 03 c7 01 ...`（尾补 12 个 `00`） |
| **V22** | 语音开麦+绿灯闪 `0x27=2` / 停麦 `0x27=0` / Agent 执行中黄闪 `0x28=1` | 16B | `0a 03 27 02 ...` / `0a 03 27 00 ...` / `0a 03 28 01 ...`（尾补 12 个 `00`） |

### 7.3 上行解析基准向量（RX ← `2b10`）

| ID | 接收原始 16B Hex | 期望解析结果 |
|---|---|---|
| **R01** | `0a 25 dc 64 28 00 00 02 f2 06 aa bb cc 11 22 33` | `DeviceStatus`: `battery=100, dpi_raw=40, mode=air, zoom=true, edge=false, wheel_rev=true, cap=0xF2, cap_hi=0xDC, ver=6, mac=AABBCC112233` |
| **R02** | `0a 0b e8 01 00 03 03 bf 0f 07 00 22 00 00 00 00` | `DevInfo`: `model=1(CheerDots 2), ver=0.3.3, caps=0x00070FBF, slot_count=34` |
| **R03** | `0a 0f ed 01 05 17 00 00 24 01 4f 00 00 00 03 00` | `SlotConfig`: 与 `V09`（slot 1）完全一致 |
| **R04** | `12 0f 01 04 01 17 01 02 41 05 03 18 01 04 24 05` | `SlotStatusFrame`: `start=1, count=4`, entries=`[(1,0x17,valid), (2,0x41,valid\|has_param), (3,0x18,valid), (4,0x24,valid\|has_param)]` |
| **R05** | `0c ec 02 00 00 01 00 00 00 00 00 00 00 00 00 00` | `SyncAck`: `active = true` |
| **R06** | `0c 01 3c 00 06 00 00 00 00 00 00 00 00 00 00 00` | `HostField`: `fid=0x01, value=60, result=0(成功), layout_ver=6` |
| **R07** | `eb 08 eb 05 00 01 01 00 00 00 00 00 00 00 00 00` | `SlotEvent`: `slot_id=5, state_id=0(click), phase=1(DOWN), action_code=1(VOICE_PTT), p1=0, p2=0` |
