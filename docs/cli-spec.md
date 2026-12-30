# CheerVibe CLI (`cv`) 契约与顶层设计规范 v1

> **状态**：定稿（Phase 1 纯 Swift CLI 实现基准，预留 Phase 2 `cvd` 接口位）  
> **目标平台**：macOS ARM64（Swift 6+ / 原生 `CoreBluetooth` / `swift-argument-parser` / `Yams`）  
> **目标硬件**：CheerVibe / CheerDots 2（实测型号 `CHP04003`，固件 `V1.0.6`，协议 `V3.3`，34 物理槽 / 15 活跃逻辑槽）  
> **协议依赖**：字节级帧结构与 Golden Vectors 以同目录 [`protocol.md`](./protocol.md) 为单一事实源；Phase 2 语音与后台事件守护进程以 [`audio-daemon-spec.md`](./audio-daemon-spec.md) 为基准。

---

## 1. 设计原则（Agent-First × Hardware-Safe）

1. **短连接、强回读、写完即退**：Phase 1 纯 CLI 默认执行 `互斥预检 → 发现已连接外设 → 建连握手 → 算 Diff → 节流/事务刷写 → 强制回读校验 → 退出`，禁止密集断连/重连循环（规避 macOS 27.2 CoreBluetooth `-[CBService invalidate]` 断连重连爆栈缺陷）。
2. **Machine-First 契约**：所有命令支持 `--json`（非 TTY 或 `CV_FORMAT=json` 自动启用）；成功信封严格写 `stdout`，错误信封与诊断日志严格写 `stderr`；绝不向 JSON 注入更新提醒或 banner 噪声。
3. **风险分级与确认门禁**：每条子命令 `--help` 显式标注 `Risk: read | write | high-risk-write`；所有写操作支持 `--dry-run` 预演；`high-risk-write` 缺少 `--yes` 时返回退出码 `10` 与结构化 `confirmation_required` 错误信封。
4. **macOS 硬编码 HID 编译策略（规避 `0xC5` 失忆与语义码 Bug）**：
   - `0xC5`（OS 类型）仅存设备 RAM，设备重启或切换蓝牙通道后会退化为靠 ATT MTU 猜测 OS，导致依赖固件翻译的语义码（如 `37/38/39/41/42`）失效。
   - 固件语义表 `CODE_SEMANTICS` 在 macOS (`plat=2`) 上存在已证实键码缺陷：`code=30`（显示桌面）映射为 `0x68` (F13，超出实机键盘描述符 `Usage Max=0x65`)、`code=40`（锁屏）映射为 `Ctrl+Cmd+N` 而非 `Ctrl+Cmd+Q`、`code=12~15`（窗口贴边）误发 `Cmd+方向键`。
   - **因此，`cv` 在 `platform: macos` 下默认将所有系统手势与平台相关快捷键编译为 `ACT_HID` + `code=0x24(36)` 自定义组合键**（直接写入 macOS 修饰键掩码与 USB HID Usage），保证掉电、重启、换主机后 100% 稳定触发。
5. **硬件持久化与宿主依赖显式隔离**：`ACT_HID` 与设备标量参数掉电持久存 Flash；`ACT_HOST` 依赖宿主监听 `0xEB`；`ACT_VOICE` 在固件端可结合 `caps2` 直发 Apple Fn 键，但鼠标麦克风 SBC 音频流与绿灯同步依赖 Phase 2 `cvd`。默认策略对 `ACT_HOST` 设防呆拦截（需显式 `--allow-host-actions`），杜绝“误以为纯硬件已生效”。

---

## 2. 全局标志与命令树

### 2.1 全局标志（所有子命令通用）

| 标志 | 默认值 | 说明 |
|---|---|---|
| `--device <alias\|uuid>` | 当前默认设备 | 指定目标设备 CoreBluetooth UUID 或别名（覆盖 `state.json`） |
| `--channel <1\|2\|3>` | 不限定 | 按蓝牙通道号过滤目标设备（多通道切换场景） |
| `--format <pretty\|json\|yaml>` | TTY=`pretty`，非 TTY=`json` | 输出格式；`--json` 等价于 `--format json` |
| `--timeout <seconds>` | `10` | BLE 建连与单步等待超时（秒） |
| `--no-daemon` | `false` | 强制直连 BLE，跳过 Phase 2 `cvd` UDS 代理（仅在 `cvd` 未运行时安全） |
| `-v, --verbose` | `false` | 向 `stderr` 输出 BLE 帧级/状态机调试日志（不污染 `stdout`） |
| `-h, --help` / `-V, --version` | — | 帮助信息（根 `--help` 顶部含 Agent Quickstart）与版本 |

**环境变量**：`CV_FORMAT`、`CV_DEVICE`、`CV_CONFIG_DIR`（默认 `~/.config/cheervibe`）、`CV_SOCKET_PATH`（默认 `~/Library/Caches/cheervibe/cvd.sock`）。

### 2.2 子命令全表

#### A. 发现、连接与诊断

| 命令 | Risk | 关键参数 | 说明 |
|---|---|---|---|
| `cv scan` | `read` | `[--duration <sec>] [--include-advertising]` | 优先通过 `CBCentralManager.retrieveConnectedPeripherals(withServices:)` 枚举已系统级连接的 `Cheer*` 设备，可选叠加广播扫描（解决 HID 占用时不广播问题） |
| `cv doctor` | `read` | `[--offline]` | 全链路只读自检（检查项见第 7 节）；`--offline` 仅查本机环境与配置不连蓝牙 |
| `cv status` | `read` | — | 建连并执行握手（`0xA0`/`0xC5`/`0xE7`/`0xE9`），输出电量、型号、固件/协议版本、能力位、当前通道、DPI 及最近应用的 Profile |
| `cv device list` | `read` | — | 列出已记录的设备别名、UUID、通道与默认设备 |
| `cv device use <alias\|uuid>` | `write` | `[--channel <1\|2\|3>]` | 设置默认目标设备，写入 `~/.config/cheervibe/state.json` |
| `cv device alias <name> <uuid>` | `write` | `[--channel <1\|2\|3>]` | 为设备 UUID 绑定易读别名（如 `work-ch1`） |

#### B. 读取、导出与自描述

| 命令 | Risk | 关键参数 | 说明 |
|---|---|---|---|
| `cv dump` | `read` | `[-o, --output <path>] [--include-raw]` | 全量读回 15 活跃槽（`0x12` + `0xED`）与全部有效标量字段（`0xE1 FF` + `0xE1 1E`），渲染为合法的 YAML Profile v1；`--include-raw` 附加原始 13B hex |
| `cv get <path>` | `read` | `<path>`（如 `params.dpi`、`keys.z2`、`air.top_left`、`ground`、`all`） | 读取单项或子树硬件实时状态 |
| `cv schema` | `read` | `[slots\|actions\|params\|profile]` | 输出槽位表、合法动作目录（含 `persistence` 与编译目标）、参数上下界或 Profile JSON Schema，作为 AI Agent 单一事实源 |

#### C. 单槽与单参数速改

| 命令 | Risk | 关键参数 | 说明 |
|---|---|---|---|
| `cv set <path> <value>` | `write` | `[--dry-run] [--allow-host-actions] [--no-verify] [--force-semantic]` | 原子化修改单个参数（`0x22`/`0xC2..C7`/`0xE0`）或单个槽位（`0xE6` 单槽持久化写）。例如：`cv set params.dpi 40`、`cv set keys.z1.double hid:space_next`、`cv set air.top_left hotkey:ctrl+left`。默认强制回读校验 |
| `cv unset <slot-path>` | `write` | `[--dry-run] [--no-verify]` | 将指定槽位（如 `air.top_left`）或触发态（如 `keys.z1.long`）置为 `none` 并回读校验 |

#### D. 声明式 Profile 管理与切换

| 命令 | Risk | 关键参数 | 说明 |
|---|---|---|---|
| `cv profile list` | `read` | — | 列出 `~/.config/cheervibe/profiles/*.yaml` 及当前 `active` / `previous` 标记 |
| `cv profile show <name\|file>` | `read` | `[--resolved]` | 展示 Profile 内容；`--resolved` 展开 `extends` 继承并显示编译后的 `SlotConfig` 摘要 |
| `cv profile save <name>` | `write` | `[--from-device] [--force]` | 从当前硬件读回并保存为命名预设（默认拒绝覆盖已有同名预设，需 `--force`） |
| `cv profile diff <name\|file>` | `read` | `[--partial]` | 读取硬件当前真实状态，逐项计算参数与 15 槽位变更，输出结构化 Diff 与 `host_required` 告警 |
| `cv profile apply <name\|file>` | `write` | `[--dry-run] [--partial] [--txn\|--single-slot] [--allow-host-actions] [--no-backup] [--no-verify]` | 将声明式 Profile 增量刷写至硬件（完整安全闭环见第 8 节）。默认采用“仅写差异槽位走 `0xE6`”；差异槽数 ≥ 6 或显式指定 `--txn` 时走 `0xEC`+`0xEA`+34×`0xE5`+`0xEF(CRC16)` 原子事务提交 |
| `cv profile use <name\|->` | `write` | `[--dry-run] [--allow-host-actions]` | 语法糖：应用预设并更新 `active`/`previous`；`cv profile use -` 一键在两套预设（如 `vibe-coding` ↔ `browsing`）间来回切换 |
| `cv profile reset` | `high-risk-write` | `[--factory \| --backup <id>] [--dry-run] [--yes]` | 恢复出厂字段（`0xE2`）+ 默认/清空槽位，或从 `~/.config/cheervibe/backups/` 回滚历史快照；缺少 `--yes` 返回 `exit 10` |

#### E. 底层协议逃生舱

| 命令 | Risk | 关键参数 | 说明 |
|---|---|---|---|
| `cv raw read-field <fid>` | `read` | `<fid>`（十进制或 `0x` 十六进制） | 发送 `0xE1 <fid>` 并返回原始 `0x0C` 回读字节 |
| `cv raw read-slot <1..34>` | `read` | `<slot_id>` | 发送 `0xED <slot_id>` 并输出 13B `SlotConfig` 原始与解码结果 |
| `cv raw send <hex>` | `high-risk-write` | `<hex>`（16B 或 4B） `[--wait-ms <ms>] [--yes]` | 通过 `...2b11` (`withoutResponse`) 发送原始帧并收集窗口内 `...2b10` 回包；缺少 `--yes` 返回 `exit 10` |

#### F. Phase 2 预留接口位：`cv daemon`（对应 `cvd`）

| 命令 | Risk | 关键参数 | 说明（Phase 1 返回 `subtype: "not_implemented_phase2"`，契约提前锁定） |
|---|---|---|---|
| `cv daemon status` | `read` | — | 查询 `cvd` 存活状态、PID、UDS 路径、当前持有的 BLE 连接、语音虚拟麦状态与已加载的 `ACT_HOST` 路由表 |
| `cv daemon start` | `write` | `[--foreground]` | 启动 `cvd` 守护进程（默认交由 `launchd` 或后台拉起） |
| `cv daemon stop` | `write` | `[--force]` | 优雅停止 `cvd`（先发 `0x27=0` 停麦并恢复系统原默认麦克风，再断开 BLE） |
| `cv daemon restart` | `write` | — | 重启 `cvd` |
| `cv daemon install` | `write` | `[--yes]` | 写入 `~/Library/LaunchAgents/com.cheervibe.cvd.plist` 并注册登录自启 |
| `cv daemon uninstall` | `high-risk-write` | `[--yes]` | 卸载 `LaunchAgent` 并停止 `cvd`（缺少 `--yes` 返回 `exit 10`） |
| `cv daemon logs` | `read` | `[--tail <n>] [--follow]` | 查看 `cvd` 结构化运行日志 |

**Phase 2 BLE 单连接复用约定**：当 `cvd` 运行并监听 `CV_SOCKET_PATH`（Unix Domain Socket）时，`cv` 所有常规读写命令自动通过 UDS 向 `cvd` 发起 JSON-RPC 代理调用，由 `cvd` 串行调度其已持有的唯一 CoreBluetooth 连接，彻底消除 `cv` 与 `cvd` 的 BLE 抢占与重复断连风险；仅当未检测到 `cvd`（或用户显式传 `--no-daemon`）时，`cv` 才自行建立短生命周期 BLE 连接。

---

## 3. JSON 输出信封与退出码契约

### 3.1 成功信封（仅写 `stdout`，exit `0`）

```json
{
  "ok": true,
  "command": "profile apply",
  "device": {
    "name": "CheerVibe_1",
    "uuid": "11111111-2222-3333-4444-555555555555",
    "model": "CHP04003",
    "firmware": "V1.0.6",
    "protocol": "V3.3",
    "channel": 1
  },
  "data": {
    "profile": "vibe-coding",
    "mode": "single_slot",
    "dry_run": false,
    "backup_path": "/Users/example/.config/cheervibe/backups/20261230-143000.yaml",
    "changed_params": ["dpi"],
    "changed_slots": [6, 7, 13],
    "verified": true,
    "mismatches": []
  },
  "meta": {
    "duration_ms": 640,
    "transport": "direct_ble"
  }
}
```

### 3.2 错误信封（仅写 `stderr`，exit 非 `0`）

```json
{
  "ok": false,
  "command": "profile apply",
  "error": {
    "type": "ble_conflict",
    "subtype": "device_busy_by_official_app",
    "code": 3002,
    "message": "Official CheerVibe.app is running and holds app.lock (pid 61750).",
    "hint": "Quit CheerVibe.app first, then re-run the command.",
    "details": {
      "lock_file": "/Users/example/Library/Application Support/CheerVibe/app.lock",
      "pid": 61750
    }
  }
}
```

**高风险门禁信封（exit `10`）**：`error.type = "confirmation"`、`error.subtype = "confirmation_required"`，附 `risk: "high-risk-write"`、`action` 与 `hint: "Re-run with --yes after explicit user confirmation."`。

### 3.3 退出码规范

| Exit Code | 语义分类 | 典型 `error.type` / `subtype` |
|---|---|---|
| `0` | 成功（含 `--dry-run` 预演成功、`profile diff` 无变更） | — |
| `1` | 通用/未分类内部错误 | `internal` |
| `2` | 参数错误、YAML Schema 校验失败、非法动作/槽位、能力位超限、`host_required` 未授权 | `validation` / `invalid_schema` / `host_action_blocked` / `capability_unsupported` |
| `3` | 本机环境/蓝牙前置条件失败（蓝牙关闭、TCC 未授权/被拒、官方 App 占用、设备未找到、配对密钥失配 `MIC failure` Code=31） | `ble_permission` / `ble_conflict` / `device_not_found` / `ble_pairing_mic_failure` |
| `4` | BLE 通信超时、固件拒收（`RCP_REJECTED` + `ERR_1..9`）、CRC 失败或**写后回读校验不一致** | `ble_io` / `firmware_rejected` / `verify_mismatch` |
| `5` | 协议主版本不兼容或功能尚未实现（如 Phase 2 `daemon` 占位） | `protocol_incompatible` / `not_implemented_phase2` |
| `10` | 高风险操作需人工确认（缺少 `--yes`） | `confirmation` / `confirmation_required` |

---

## 4. 声明式 YAML Profile Schema v1

### 4.1 目录布局（设备状态与可移植预设彻底解耦）

- `~/.config/cheervibe/state.json`：本机设备别名、CoreBluetooth UUID、默认通道、`active_profile`、`previous_profile`（不入版本控制）。
- `~/.config/cheervibe/profiles/<name>.yaml`：纯声明式场景预设（零硬件 UUID、零中文 UI 展示串、零历史迁移标记，适合 Git 管理）。
- `~/.config/cheervibe/backups/<YYYYMMDD-HHMMSS>.yaml`：每次写前自动抓取的硬件快照。

### 4.2 顶层字段规范

| 字段 | 必填 | 类型 | 说明 |
|---|---|---|---|
| `schema_version` | 是 | `int` (`1`) | Schema 主版本 |
| `name` | 是 | `string` | 预设标识（`^[a-z0-9][a-z0-9_-]*$`） |
| `description` | 否 | `string` | 人类可读说明 |
| `extends` | 否 | `string` | 继承同目录另一预设名（仅允许 1 级或无环继承，子级按字段深度合并） |
| `platform` | 否 | `macos \| windows \| linux` | 默认 `macos`；决定符号动作编译目标（macOS 默认编译为 `0x24` 组合键） |
| `compile_policy` | 否 | `object` | 可选 `prefer_custom_hid: true`（macOS 默认 `true`）、`allow_long_press: false`（因固件 V1.0.6 `long_on` 尚未经实机日志实证，显式开启时才允许配置非 `none` 的 `long` 态，并给诊断提示） |
| `params` | 否 | `object` | 硬件标量参数（详见 4.3） |
| `keys` | 否 | `object` | 槽 1–5 实体按压键映射，每槽含 `click` / `double` / `long` |
| `air_gestures` | 否 | `object` | 槽 6–9 空中 4 向滑映射，每槽仅单动作值 |
| `ground_gestures` | 否 | `object` | 槽 10–15 地面 6 手势映射，每槽仅单动作值 |

**全量 vs 局部模式**：`profile apply` 默认为**全量声明式**——文件（含 `extends` 合并后）中未出现的槽位或触发态视为 `none`（禁用）；传 `--partial` 时仅修改文件中显式声明的字段/槽位。

### 4.3 `params` 参数字段映射

| YAML 路径 | 类型与合法范围 | 固件写入指令 / FID | 掉电持久化 |
|---|---|---|---|
| `params.dpi` | `int` (`0..dpi_max`，实机上限 63 或 80；常用档位 `26=800 / 40=1200 / 53=1600 / 66=2000 / 80=2400`) | 专用帧 `0x22` | ✅ Flash |
| `params.wheel.reverse` | `bool`（`true`=macOS 自然滚动） | 专用帧 `0xC6` | ✅ Flash |
| `params.wheel.speed` | `int` (`1..10`) | 字段写 `0xE0` `FID 0x1E` | ✅ Flash |
| `params.wheel.fast_scroll` | `bool`（地面滚轮惯性） | 专用帧 `0xC3` | ✅ Flash |
| `params.touch.zoom` | `bool`（地面双指缩放开关） | 专用帧 `0xC2` | ✅ Flash |
| `params.touch.edge_touch` | `bool`（边缘触控开关） | 专用帧 `0xC4` | ✅ Flash |
| `params.air.sensitivity` | `int` (`1..100`) | 字段写 `0xE0` `FID 0x01` | ✅ Flash |
| `params.air.inertia` | `bool`（空中纵向惯性） | 专用帧 `0xC7` | ✅ Flash |
| `params.timing.*` | 高级可选：`double_click_ms` (`FID 0x18`)、`long_press_ms` (`FID 0x17`)、`repeat_ms` (`FID 0x0D`) 等 | 字段写 `0xE0` | ✅ Flash |

### 4.4 动作值语法（Action DSL）

动作值优先使用紧凑字符串，需附带元数据或 Phase 2 `cvd` 参数时支持对象形态：

| 语法形式 | 示例 | 协议 `ACT_*` 类型 | 硬件独立运行 | 说明 |
|---|---|---|---|---|
| `none` | `none` | `ACT_NONE (0)` | ✅ | 禁用该触发态 |
| `hid:<symbol>` | `hid:enter`、`hid:mission_control`、`hid:show_desktop`、`hid:scroll_up` | `ACT_HID (1)` | ✅ | 符号化内置动作；在 macOS 下按第 6 节表编译为原生码或 `0x24` 自定义组合键 |
| `hotkey:<combo>` | `hotkey:ctrl+right`、`hotkey:cmd+shift+4`、`hotkey:fn`、`hotkey:f11` | `ACT_HID (1)` `code=0x24` | ✅ | 任意单组合键（1B 修饰键掩码 + 1B USB HID Usage；含 `fn` 时置 `caps2` Apple Fn 位，要求 `CAP_D_APPLE_FN`） |
| `voice:<mode>(<combo>)` | `voice:ptt(fn)`、`voice:hold(lctrl+lalt)`、`voice:asr` | `ACT_VOICE (3)` | ⚠️ 混合 | `ptt(code=1)`/`hold(code=2)` 可由硬件直出修饰键/Fn（如 Apple Fn 触发系统听写或第三方 STT），同时上报 `0xEB` 供 Phase 2 `cvd` 开麦收音并闪绿灯；`asr(code=3)` 无本地组合键 |
| `host:<action>` 或对象形态 | `{ action: host:launch_app, app: "/Applications/Antigravity.app", requires_host: true }` | `ACT_HOST (2)` | ❌ 需 `cvd` | 唤起 App(`65`)、切预设(`66`)、多键宏(`67`)、跑命令(`68`)、打开设置(`69`)、截图(`74`)；默认被 `apply` 拦截，传 `--allow-host-actions` 放行 |

---

## 5. 逻辑槽位名 ↔ 硬件槽号 1..15 映射表

基于 `cheerdots.core.slot_proto` (`SLOT_NAMES` & `SLOT_STATE_COUNT`) 查证结果：

| 槽号 | YAML 标准路径 | CLI 兼容别名 | 官方物理名称 | 硬件状态数 | 默认可写 `ACT_*` |
|---|---|---|---|---|---|
| **1** | `keys.z1` | `z1`、`press.top` | 上部按压（空中正面） | 3 (`click`/`double`/`long`) | `NONE` / `HID` / `HOST` / `VOICE` |
| **2** | `keys.z2` | `z2`、`press.mid` | 中部按压（空中正面） | 3 (`click`/`double`/`long`) | `NONE` / `HID` / `HOST` / `VOICE` |
| **3** | `keys.z3` | `z3`、`press.bottom` | 下部按压（空中正面） | 3 (`click`/`double`/`long`) | `NONE` / `HID` / `HOST` / `VOICE` |
| **4** | `keys.side_left` | `key4`、`side.left` | 左侧按键（实体侧键） | 3 (`click`/`double`/`long`) | `NONE` / `HID` / `HOST` / `VOICE` |
| **5** | `keys.side_top_right` | `key5`、`side.top_right` | 右上角按键（实体侧键） | 3 (`click`/`double`/`long`) | `NONE` / `HID` / `HOST` / `VOICE` |
| **6** | `air_gestures.top_left` | `air.top_left`、`t1` | 空中触摸·顶部左滑 | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **7** | `air_gestures.top_right` | `air.top_right`、`t2` | 空中触摸·顶部右滑 | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **8** | `air_gestures.left_up` | `air.left_up`、`t3` | 空中触摸·左侧上滑 | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **9** | `air_gestures.left_down` | `air.left_down`、`t4` | 空中触摸·左侧下滑 | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **10** | `ground_gestures.swipe_left` | `ground.swipe_left`、`g1` | 地面手势 1（单指上部左滑） | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **11** | `ground_gestures.swipe_right` | `ground.swipe_right`、`g2` | 地面手势 2（单指上部右滑） | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **12** | `ground_gestures.two_up` | `ground.two_up`、`g3` | 地面手势 3（双指上滑） | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **13** | `ground_gestures.two_down` | `ground.two_down`、`g4` | 地面手势 4（双指下滑） | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **14** | `ground_gestures.two_left` | `ground.two_left`、`g5` | 地面手势 5（双指左滑） | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **15** | `ground_gestures.two_right` | `ground.two_right`、`g6` | 地面手势 6（双指右滑） | 1 (`click`) | `NONE` / `HID`（含 `0x24`）/ `HOST` |
| **16–34** | （保留禁用） | — | CheerDots 2 空置槽 | — | 事务提交时必须自动补齐为显式禁用 `empty_slot`，否则触发 `ERR_SLOT_INCOMPLETE(6)` |

> **槽 1–5 的 `C1` 与 `C2` 编码规则**：
> - `C1` 仅低 3 位有效：`bit0=ENABLED(0x01)`、`bit1=DOUBLE_ON(0x02)`、`bit2=LONG_ON(0x04)`；`bit3..7` **必须为 0**（否则固件报 `ERR_RESERVED_NOT_ZERO(3)`）。槽 6–15 仅 `bit0` 有效。
> - `C2`（`caps2`）仅低 2 位有效：`bit0=0x01` 表示 `click` 态附带发送 Apple Fn/Globe (`0x00FF/0x0003`)，`bit1=0x02` 表示 `double` 态附带发送 Apple Fn；`bit2..7` **必须为 0**；仅当设备 `0xE8` 能力位含 `CAP_D_APPLE_FN (0x0800)` 时允许置位。

---

## 6. macOS 动作名 ↔ `0x24` HID 编译表

### 6.1 修饰键位掩码（`param1`，标准 USB HID Keyboard Modifier Byte）

| 位 | 值 | 键名（DSL 接受大小写不敏感与常用别名） |
|---|---|---|
| bit 0 | `0x01` | `lctrl` / `ctrl` |
| bit 1 | `0x02` | `lshift` / `shift` |
| bit 2 | `0x04` | `lalt` / `alt` / `opt` / `option` |
| bit 3 | `0x08` | `lcmd` / `cmd` / `lgui` / `lwin` / `super` |
| bit 4 | `0x10` | `rctrl` |
| bit 5 | `0x20` | `rshift` |
| bit 6 | `0x40` | `ralt` / `ropt` |
| bit 7 | `0x80` | `rcmd` / `rgui` / `rwin` |

### 6.2 平台相关系统手势/快捷键（macOS 默认强制编译为 `ACT_HID` + `code=0x24 (36)`）

> 下表动作全部避开 `0xC5` RAM 猜测与固件语义表缺陷；其中 `param1=mod_mask`、`param2=USB HID Usage (Page 0x07)`。

| DSL 动作名 | 编译后 `(type, code, p1, p2, c2)` | 对应 macOS 快捷键 | 对应系统热键 / 规避原因 |
|---|---|---|---|
| `hid:mission_control` | `(1, 0x24, 0x01, 0x52, 0)` | `Ctrl + ↑` | 系统 `#32`；避免 `code=37` 依赖 `0xC5` |
| `hid:app_expose` | `(1, 0x24, 0x01, 0x51, 0)` | `Ctrl + ↓` | 系统 `#33`；官方 UI 未单列 |
| `hid:show_desktop` | `(1, 0x24, 0x00, 0x44, 0)` | `F11` | 系统 `#36`；**绕开 `code=30` 错发 `0x68`(F13) 缺陷** |
| `hid:space_prev` | `(1, 0x24, 0x01, 0x50, 0)` | `Ctrl + ←` | 系统 `#79`；避免 `code=38` 依赖 `0xC5` |
| `hid:space_next` | `(1, 0x24, 0x01, 0x4F, 0)` | `Ctrl + →` | 系统 `#81`；避免 `code=39` 依赖 `0xC5` |
| `hid:app_switch` | `(1, 0x24, 0x08, 0x2B, 0)` | `Cmd + Tab` | 应用切换；避免 `code=11` 依赖 `0xC5` |
| `hid:window_next` | `(1, 0x24, 0x08, 0x35, 0)` | `Cmd + \`` | 系统 `#27` 同应用切窗口 |
| `hid:browser_back` | `(1, 0x24, 0x08, 0x2F, 0)` | `Cmd + [` | 浏览器/IDE 返回；与官方客户端实测一致 |
| `hid:browser_forward` | `(1, 0x24, 0x08, 0x30, 0)` | `Cmd + ]` | 浏览器/IDE 前进；与官方客户端实测一致 |
| `hid:zoom_in` | `(1, 0x24, 0x08, 0x2E, 0)` | `Cmd + =` (`+`) | 离散放大 |
| `hid:zoom_out` | `(1, 0x24, 0x08, 0x2D, 0)` | `Cmd + -` | 离散缩小 |
| `hid:lock_screen` | `(1, 0x24, 0x09, 0x14, 0)` | `Ctrl + Cmd + Q` | **绕开 `code=40` 错发 `0x11`(N) 缺陷** |
| `hid:copy` / `paste` / `cut` / `undo` / `select_all` | `(1, 0x24, 0x08, 0x06/0x19/0x1B/0x1D/0x04, 0)` | `Cmd + C/V/X/Z/A` | 避免 `code=6..10` 依赖 `0xC5` |
| `hid:quick_note` | `(1, 0x24, 0x00, 0x14, fn_bit)` | `Fn + Q` | 系统 `#190`；依赖 `CAP_D_APPLE_FN`（需实机验证） |
| `hotkey:fn` | `(1, 0x24, 0x00, 0x00, fn_bit)` | `Fn / Globe` | 纯硬件发送 Apple Fn（无绿灯/不开麦） |
| `voice:ptt(fn)` | `(3, 0x01, 0x00, 0x00, fn_bit)` | `Fn` + `0xEB` 语音事件 | 硬件直出 Apple Fn，并上报 `0xEB` 供 `cvd` 开麦+闪绿灯 |

### 6.3 平台无关硬件原生动作（直接编译为固件原生 `ACT_HID` 码）

| DSL 动作名 | 固件 `code` (Dec / Hex) | 说明 |
|---|---|---|
| `hid:mouse_left` / `mouse_right` / `mouse_middle` | `1 (0x01)` / `2 (0x02)` / `3 (0x03)` | 鼠标三键 |
| `hid:vol_up` / `vol_down` / `mute` / `media_prev` / `media_next` / `play_pause` | `16..20, 31` (`0x10..0x14, 0x1F`) | Consumer 媒体键 |
| `hid:page_up` / `page_down` | `21 (0x15)` / `22 (0x16)` | 翻页 |
| `hid:enter` / `backspace` / `esc` / `space` / `tab` | `23..27` (`0x17..0x1B`) | 基础单键 |
| `hid:hscroll_right` / `hscroll_left` | `32 (0x20)` / `33 (0x21)` | 水平滚轮正/负（AC Pan） |
| `hid:scroll_down` / `scroll_up` | `34 (0x22)` / `35 (0x23)` | 垂直滚轮正/负 |
| `hid:arrow_up` / `arrow_down` / `arrow_left` / `arrow_right` | `43..46` (`0x2B..0x2E`) | 方向键 |

> **回读反编译规则**：`cv dump` / `cv get` 读回 `code=0x24` 组合键时，优先反查 6.2 表还原为语义符号（如 `(0x01, 0x52)` → `hid:mission_control`），未命中标准表则还原为规范 `hotkey:<mods+key>`，确保 `dump → apply` 往返幂等。

---

## 7. `cv doctor` 检查项清单

按顺序执行并输出逐项 `pass | warn | fail` + 可执行 `hint`（JSON 输出数组 `data.checks[]`）：

| 序号 | 检查项 | 离线模式 | 判定逻辑与失败提示 |
|---|---|---|---|
| 1 | `config_dir` | ✅ | 检查 `~/.config/cheervibe` 权限、Profile YAML 语法与 `state.json` 完整性 |
| 2 | `bluetooth_tcc` | ✅ | 读取 `CBManager.authorization`：`.allowedAlways`→pass；`.notDetermined`→warn（首次触发弹窗）；`.denied`/`.restricted`→fail（提示到「系统设置 → 隐私与安全性 → 蓝牙」授权终端或 `cv`） |
| 3 | `bluetooth_power` | ✅ | 检查 `CBCentralManager.state == .poweredOn` |
| 4 | `official_app_conflict` | ✅ | 检测 `CheerVibe` 进程与 `~/Library/Application Support/CheerVibe/app.lock`；存在则 `fail`（写操作将受阻），提示先退出官方 App |
| 5 | `daemon_socket` | ✅ | 探测 `CV_SOCKET_PATH` 是否存活（Phase 1 无守护进程时为 `info/pass`；若存在僵尸 socket 文件给清理提示） |
| 6 | `macos_hotkeys` | ✅ | 只读检查系统符号热键 `#32`（Ctrl+↑）、`#33`（Ctrl+↓）、`#36`（F11）、`#79`（Ctrl+←）、`#81`（Ctrl+→）是否启用；未启用时 `warn` 提示对应手势不会触发 |
| 7 | `device_discovery` | 仅在线 | 调用 `retrieveConnectedPeripherals(withServices: [1910, 1911, 1912])` 定位默认设备；找不到时提示确认蓝牙鼠标已配对并唤醒 |
| 8 | `ble_handshake` | 仅在线 | 建连并跑完 `0xA0`/`0xC5`/`0xE7`/`0xE9`；捕获 `CBInternalErrorDomain Code=31 ("MIC failure")` 时立即中止并提示在系统蓝牙忽略设备重新配对 |
| 9 | `firmware_capabilities` | 仅在线 | 校验主协议版本兼容，打印 `model`/`fw`/`protocol`/`caps`（确认 `CAP_D_SLOT_PROTO`、`CAP_SINGLE_SLOT`、`CAP_SLOT_READBACK`、`CAP_D_APPLE_FN`）与 `dpi_max` |

---

## 8. 写前互斥检测、BLE 传输节流与强回读校验流程

针对已查证的 macOS BLE 实机工程坑，所有写命令（`set` / `unset` / `profile apply` / `profile use` / `profile reset`）强制执行以下 6 步流水线：

### Step 1：写前互斥与权限预检
- 若存在运行中的 `cvd` 且未传 `--no-daemon`，自动切换至 UDS 代理模式。
- 否则检测 `CheerVibe` 进程与 `~/Library/Application Support/CheerVibe/app.lock`；命中即以 `exit 3` (`device_busy_by_official_app`) 快速失败，**绝不强行抢占 `1910` GATT 服务**。
- 校验 `CBManager.authorization == .allowedAlways` 且 `state == .poweredOn`。

### Step 2：单次短连接发现与握手
- **发现**：先调 `CBCentralManager.retrieveConnectedPeripherals(withServices: [SVC_DATA, SVC_AUDIO, SVC_OTA])`（已配对的 HID 鼠标不发广播，不可仅依赖 `scanForPeripherals`）。
- **订阅约束**：仅订阅 `...2b10` 通知特征，且做好单次幂等防护；**严禁订阅 OTA 写特征 `...2b12`**（必报 `CBATTErrorDomain Code=6`）。
- **写入约束**：全部下行命令均发往 `...2b11`，**必须使用 `.withoutResponse` (`CBCharacteristicWriteType.withoutResponse`)**。
- **握手序列**：读 DIS (`0x2A24/2A26/2A28`) → `0xA0`（收 `0x0A` 状态与 9 帧 `0x12` 快照）→ `0xC5` (`OS_MAC=1`) → `0xE7`（收 `0x0A .. E8` 能力位与 `slot_count=34`）→ `0xE9`（`PLAT_MACOS=2`, `flags=0x05`，等 `0x0C E9` 回执）。
- **上行分流顺序**：收到 `...2b10` 通知先按 16B 切片，优先判 `frame[0..2] == 0A 0F ED`（槽读回）与 `frame[0]==0x0A && frame[2]==0xE8`（设备信息），再落入普通 `0x0A` 状态帧，避免误解析。

### Step 3：读回现态、能力校验与计算增量 Diff
- 读回全部字段（`0xE1 FF` 接收 ≥20ms 间隔的 `0x0C` 帧 + 单独 `0xE1 1E` 读滚轮速度）与槽 1..15（`0xED <1..15>` 串行带超时单槽重试，解决连发丢包）。
- 校验目标 Profile：`params.dpi <= dpi_max`、`Apple Fn` 需 `CAP_D_APPLE_FN`、`ACT_HOST` 未带 `--allow-host-actions` 直接 `exit 2`；任何校验失败立即退出不发写帧。
- 若带 `--dry-run`，输出结构化 Diff 与预计写入帧数后直接以 `exit 0` 优雅退出。

### Step 4：写前自动快照
- 除非显式 `--no-backup`，将 Step 3 读回的完整现态自动落盘至 `~/.config/cheervibe/backups/<YYYYMMDD-HHMMSS>.yaml` 并在最终 JSON 返回 `backup_path`。

### Step 5：按策略节流刷写（单 GATT 在途约束）
- **同一时刻仅允许一个在途 GATT 操作**。
- **参数写入**：
  - 专用帧（`0x22`/`0xC2`/`0xC3`/`0xC4`/`0xC6`/`0xC7`）：仅写变化项，帧间隔 ≥ 40ms。
  - 字段写 `0xE0`（如 `FID 0x01`/`0x1E`）：每帧写 Flash，**帧间隔 ≥ 120ms** 并校验 `0x0C` 回执 `result == 0`。
- **槽位写入**（二选一）：
  - **路径 A（默认，差异槽 < 6 或 `cv set`）**：逐槽发 `0xE6 <13B>`，**串行等待 `0x0C E6 <rcp=2> <err=0> 00 <slot>` 回执**后再发下一槽；若 `rcp=3` 且 `err=9 (BUSY)` 退避 150ms 重试最多 2 次，其他错误立即中止。
  - **路径 B（差异槽 ≥ 6 或 `--txn`）**：发 `0xEC 01` 开同步窗口（注意固件 3s 硬超时）→ `0xEA` BEGIN（等 `0x0C EA`）→ 升序发 34 帧 `0xE5`（槽 16..34 补禁用空槽，**每帧间隔 ≥ 15ms**，`0xE5` 成功无 ACK）→ 计算 442B `CRC-16/CCITT-FALSE` 发 `0xEF` COMMIT（等 `0x0C EF 02 00 <tx_id> 00`）→ 发 `0xEC 00` 关同步窗口。

### Step 6：强制 Read-After-Write 回读校验与优雅退出
- 除非显式传 `--no-verify`，刷写完成后对所有**变更字段**重发 `0xE1 <fid>`、对所有**变更槽位**重发 `0xED <slot>`（间隔 ≥ 30ms，超时重试 1 次），与期望值逐字节比对：
  - 若发现偏差：自动对偏差槽位用 `0xE6` 定向补刷 1 次并再次回读；
  - 仍不一致：返回 `exit 4` (`verify_mismatch`)，在 JSON `data.mismatches` 精确报告 `{slot, expected, actual}` 及回滚命令 `cv profile reset --backup <id> --yes`。
- 完成后单次断开并直接退出进程（绝不做重连循环，最小化 CoreBluetooth 断连生命周期风险）。
