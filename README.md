<div align="center">

# cheervibe-cli (`cv` + `cvd` + `CVMic.driver`)

**100% 开源自研的 CheerVibe / CheerDots 2 macOS 原生全栈套件——彻底零官方软件与闭源驱动依赖**

*100% open-source, native Swift 6 + C11 + ARM64 NEON replacement for the 920 MB CheerVibe desktop app and closed-source audio driver — complete stack in just **3.2 MB** (**287× smaller**).*

[![Platform](https://img.shields.io/badge/macOS-14%2B%20ARM64-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![Tech Stack](https://img.shields.io/badge/Swift%206%20%2B%20C11%20%2B%20NEON-F05138?logo=swift&logoColor=white)](https://www.swift.org/)
[![Total Size](https://img.shields.io/badge/Total%20Disk-3.2%20MB%20(287x%20smaller)-2ea44f)](#为什么重写一眼看懂对比)
[![Idle Footprint](https://img.shields.io/badge/Idle-2.80%20MB%20%7C%200.0%25%20CPU%20%7C%200%20wakeups-0969da)](#为什么重写一眼看懂对比)
[![Virtual Mic](https://img.shields.io/badge/CVMic.driver-44%20KB%20%7C%203.33%20ms-8250df)](#架构与零官方依赖原理)
[![Zero Official Deps](https://img.shields.io/badge/Official%20Deps-0%20Bytes-1f883d)](#架构与零官方依赖原理)
[![License](https://img.shields.io/badge/License-MIT-blue)](LICENSE)

</div>

---

**`cheervibe-cli`** 将原本重达 **920 MB** 的官方客户端与闭源音频驱动，彻底重写为三枚原生组件（合计仅 **3.2 MB**）：

- **`cv`（2.5 MB）**：声明式硬件配置 CLI。用干净的 YAML 管理 15 个按键/手势槽位与 DPI、滚轮、灵敏度等硬件参数，支持 `--dry-run` 预演、写前自动快照与**强制写后回读校验**，并内建 AI Agent 友好的 `--json` 契约。
- **`cvd`（685 KB）**：极致压榨的 `LaunchAgent` 后台守护进程。待机仅占 **`2.80 MB`** 物理内存、**`0.0%` CPU、`0` 次/秒唤醒**，内置 ARM64 NEON 音频管线与单连接 UDS 代理。
- **`CVMic.driver`（44 KB）**：纯 C11 自研 CoreAudio HAL 虚拟麦克风驱动。空闲仅占 **`56 字节`**、延迟压至 **`3.33 ms`**，彻底告别闭源驱动。

---

## 为什么重写？（一眼看懂对比）

官方客户端为了「改几个快捷键 + 转发一路蓝牙语音」，打包了整套 Python 与桌面 GUI 运行时。以下是 Apple Silicon macOS 实机同口径压测的核心差异：

```text
安装包体积   官方  ████████████████████████████████████████  920 MB
             自研  ▏                                         3.2 MB   (-99.65% · 小 287 倍)

后台常驻内存 官方  ████████████████████████████████████████  ~668 MB
             自研  ▏                                         2.80 MB  (-99.58% · 省 238 倍)

虚拟麦延迟   官方  ████████████████████████████████████████  42.67 ms
             自研  ███                                       3.33 ms  (-92.2%  · 降 12.8 倍)

按键到开麦   官方  ████████████████████████████████████████  ~52 ms
             自研  ▏                                         <0.02 ms (并行开麦 · 彻底不吞字头)
```

| 对比维度 | 官方 App + 闭源驱动 | **本项目 (`cv` + `cvd` + `CVMic.driver`)** | 人话解读 |
|---|---|---|---|
| **安装包磁盘占用** | `920 MB` | **`3.2 MB`**（`2.5M + 685K + 44K`） | **体积缩小 287 倍**，清出近 1 GB 硬盘 |
| **后台常驻内存** | `~668 MB` | **独享 `2.80 MB`**（活跃堆 `221 KB` / RSS `8.5 MB`） | 内存不到官方 **1/230**，常驻毫无存在感 |
| **平时待机耗电 / CPU** | 持续轮询与界面渲染 | **`0.0% CPU` · `0 次/秒唤醒`**（仅 2 线程） | 不说话时不跑一行代码，笔记本续航零损耗 |
| **虚拟麦克风驱动** | `232 KB` 闭源（空闲占 `256 KB` · 延迟 `42.67 ms`） | **`44 KB` 纯 C11 开源**（空闲 **`56 B`** · 延迟 **`3.33 ms`** · 回调 **`25.4 ns`**） | 延迟暴降 **12.8 倍**，100% 开源可审计 |
| **按键到开麦防吞字头** | 串行等待切麦与建流（`~52 ms`） | **`< 20 µs` 并行开麦** + **`0.25–0.43 ms` 极速启流** | 按下语音键立刻张嘴，绝不吞开头第一个字 |
| **语音解码（NEON）** | 脚本层逐帧解码 | **`228.8 ns/包`**（SBC `189 ns` + 3× 重采样 `33 ns`，**0 误差**，`0.0046% CPU`） | 几乎零开销实时解码，音质比特级精确 |
| **改键 / 切场景能力** | 大窗口逐项点击；隐藏长按；`F11` 失效 | **命令 `2–3 ms`**（UDS **`92 µs`**）· YAML 一键切 · **解锁 5 实体键 600 ms 长按** · 修复 **`F11` 显示桌面** & **`App Exposé`** | 写完掉电保存，编码与浏览手感一键秒切 |
| **稳定性与官方依赖** | 依赖官方大客户端（存在断连闪退） | **0 崩溃 · 强制写后回读校验 · 0 字节官方软件与驱动依赖** | 官方客户端与闭源驱动可直接彻底卸载 |
| **官方固件 OTA 更新** | ✅ 支持 | **❌ 暂不支持** | 硬件本身已最新或未来需升官方固件时，临时用官方安装包升完即可 |

---

## 架构与零官方依赖原理

```mermaid
flowchart LR
    HW["CheerVibe 硬件 (BLE GATT / Flash)"]

    subgraph macOS["macOS Apple Silicon (100% 开源自研 · 0 字节官方依赖)"]
        direction LR
        subgraph Core["单连接守护与配置层"]
            direction TB
            CVD["cvd 守护进程 (685 KB · NEON 228.8 ns/包 · 待机 2.80 MB)"]
            CLI["cv 命令行 (2.5 MB · YAML Profile / AI Agent --json)"]
            CLI <-->|"UDS 代理 (92 µs)"| CVD
        end

        subgraph Audio["开源音频输出层"]
            direction TB
            DRV["CVMic.driver (44 KB 纯 C11 HAL · 3.33 ms · 空闲 56 B)"]
            APPS["豆包输入法 / macOS 听写 / 会议软件"]
            DRV -->|"系统虚拟麦克风"| APPS
        end

        CVD -->|"无锁推送 (25.4 ns 回调)"| DRV
    end

    HW <-->|"BLE 单连 (0xEB / 2b14 音频 / 2b11 指令)"| CVD
    CLI -.->|"无 cvd 时短连接直连 BLE"| HW
```

- **彻底零官方依赖**：从 BLE 协议栈、ARM64 NEON Telink-SBC 音频解码到 CoreAudio 虚拟麦克风驱动全栈自研，**无需保留任何官方应用或闭源驱动**（同时若本机已有旧 `CheerVibeMic.driver` 或开源 `BlackHole 2ch`，`cvd` 同样平滑兼容）。
- **单 BLE 连接零争抢**：蓝牙配对后 `cvd` 静默接管外设；日常 `cv` 命令自动通过 UDS（`~/Library/Application Support/cheervibe/cvd.sock`）以 `92 µs` 级延迟透明代理，彻底规避双端抢占 BLE 导致的断连问题；若只改键不需鼠标麦克风，也可不开 `cvd`，`cv` 自动短连接写完即退。
- **Flash 掉电持久化**：所有纯硬件 HID 按键、macOS 全面屏快捷键与 DPI/滚轮参数直接刷入设备 Flash，重启鼠标或换电脑无需任何后台软件也能直接生效。

---

## Quick Start（3 分钟全套上手）

### 1. 前置条件

- **设备与系统**：Apple Silicon Mac（ARM64），**macOS 14.0+**
- **编译工具**：Swift 6+ / Xcode Command Line Tools（`xcode-select --install`）
- **蓝牙配对**：先在 macOS「系统设置 → 蓝牙」中正常配对并连接你的 CheerVibe 鼠标
- **清理旧冲突**：如之前装过官方 `CheerVibe.app`，请先彻底退出（随后可直接卸载）

### 2. 一键编译安装（推荐）

```bash
git clone https://github.com/Alenryuichi/cheervibe-cli.git
cd cheervibe-cli

# 全套安装：编译并安装 cv、cvd、vibe-coding.yaml，以及 44 KB 开源驱动 CVMic.driver（需 sudo）
./install.sh --with-driver

# 如果仅需改键/手势、不需要鼠标机身麦克风，可省略 --with-driver（零 sudo）：
# ./install.sh
```

> 确保 `~/.local/bin` 在你的 `PATH` 中（例如在 `~/.zshrc` 加入 `export PATH="$HOME/.local/bin:$PATH"`）。如需卸载 `CVMic.driver`，执行 `sudo ./Driver/CVMic/uninstall.sh`。

<details>
<summary>手动分步编译命令（供极客自定义）</summary>

```bash
# 1. 编译并安装 44 KB 纯 C11 开源虚拟麦克风驱动
./Driver/CVMic/build.sh
sudo ./Driver/CVMic/install.sh

# 2. 编译体积优化版原生二进制（内嵌 Info.plist / Info-cvd.plist 以满足 macOS 蓝牙 TCC）
swift build -c release -Xswiftc -Osize
mkdir -p ~/.local/bin ~/.config/cheervibe/profiles
cp .build/release/cv  ~/.local/bin/cv
cp .build/release/cvd ~/.local/bin/cvd
strip -x ~/.local/bin/cv ~/.local/bin/cvd
codesign --force --sign - ~/.local/bin/cv ~/.local/bin/cvd
cp profiles/vibe-coding.yaml ~/.config/cheervibe/profiles/vibe-coding.yaml
```

</details>

### 3. 开启 `cvd` 后台自启（LaunchAgent）

```bash
cv daemon install
cv daemon start
cv doctor
```

> **macOS 蓝牙权限提示**：首次运行 `cv` / `cvd` 时，请允许系统蓝牙授权弹窗；若未弹窗，打开 **「系统设置 → 隐私与安全性 → 蓝牙」**，勾选你的终端应用（Terminal / iTerm2 / Warp 等）与 `~/.local/bin/cvd`，再运行 `cv doctor` 确认全绿。

### 4. 常用命令速查

```bash
cv doctor                              # 全链路体检（蓝牙 TCC、冲突检测、系统热键、驱动与固件能力位）
cv status                              # 2–3 ms 查看电量、固件版本、协议版本、DPI 与连接状态
cv dump -o backup.yaml                 # 将鼠标当前全部 15 个槽位与参数导出为 YAML 备份
cv profile diff vibe-coding            # 对比目标预设与硬件当前真实状态
cv profile apply vibe-coding --dry-run # 仅预演变更，不触碰硬件
cv profile use vibe-coding             # 一键刷入预设（写前自动备份 + 写后强制回读校验）
cv profile use -                       # 在两套场景预设间一键往返切换（如 vibe-coding <-> browsing）
cv set params.dpi 53                   # 原子速改单个参数（自动回读校验）
cv set keys.side_left.double hid:app_expose
cv daemon status && cv daemon logs --tail 50
```

---

## 开箱预设速查：`profiles/vibe-coding.yaml`

仓库内置面向 macOS 开发的 [`profiles/vibe-coding.yaml`](profiles/vibe-coding.yaml)。在 `platform: macos` 下，所有系统手势默认编译为 **`ACT_HID + 0x24` 自定义组合键**，彻底绕开固件 `0xC5` 断电失忆与 `code=30` 错发 `F13` 等缺陷：

| 硬件区域 | 槽位 | 触发方式 | 实际发出按键 / 行为 |
|---|---|---|---|
| **正面按压 · 上** | `keys.z1` | 单击 / 双击 | `Enter` / 切右全屏空间 (`Ctrl + →`) |
| **正面按压 · 中** | `keys.z2` | 单击 / 双击 | 切换应用 (`Cmd + Tab`) / 同应用切窗 (`Cmd + \``) |
| **正面按压 · 下** | `keys.z3` | 单击 / 双击 | `Backspace` / 切左全屏空间 (`Ctrl + ←`) |
| **实体左侧键** | `keys.side_left` | 单击 / 双击 | 调度中心 (`Ctrl + ↑`) / **App Exposé (`Ctrl + ↓`)** |
| **实体右上角键** | `keys.side_top_right` | 单击 / 双击 | **按住 Fn 语音** (`voice:ptt(fn)`，联动 `cvd` 开麦+闪绿灯) / `Esc` |
| **空中顶部左右滑** | `air.top_left` / `top_right` | 滑动 | 后退 (`Cmd + [`) / 前进 (`Cmd + ]`) |
| **空中左侧上下滑** | `air.left_up` / `left_down` | 滑动 | 纵向滚轮 负 / 正 |
| **地面单指左右滑** | `ground.swipe_left` / `right` | 上部 1/3 滑动 | 横向滚轮 负 / 正 |
| **地面双指 4 向** | `ground.two_up` / `down` / `left` / `right` | 双指滑动 | 调度中心 (`Ctrl+↑`) / **显示桌面 (`F11`，修复 F13 坑)** / 切左屏 (`Ctrl+←`) / 切右屏 (`Ctrl+→`) |

> **解锁隐藏长按**：在 Profile 的 `compile_policy` 中开启 `allow_long_press: true`，即可为槽 1–5 任意实体键配置 `long:`（600 ms 长按，官方 UI 隐藏能力，已真机实证支持）。

---

## AI Agent 友好契约

`cv` 按 Agent-First 规范设计，可直接被 Claude Code / Codex / OpenClaw 等智能体稳定编排：

- **纯净 JSON 信封**：传入 `--json`（或在非 TTY 管道下自动启用）时，成功固定写 `stdout`（`{"ok": true, "device": ..., "data": ..., "meta": ...}`），错误固定写 `stderr`（`{"ok": false, "error": {"type", "subtype", "code", "message", "hint"}}`），零 banner 与更新噪声。
- **离线自举 Schema**：`cv schema slots --json`、`cv schema actions --json`、`cv schema params --json` 提供槽位名、动作枚举与参数边界的单一事实源，防止 Agent 编造键码。
- **预演与高风险门禁**：所有写操作支持 `--dry-run`；高风险写操作（`profile reset`、`raw send`、`daemon uninstall`）未显式传 `--yes` 时返回 **`exit 10`** 与 `confirmation_required` 错误信封，便于 Agent 走人工确认闭环。
- **语义退出码**：`0` 成功 · `2` 参数/Schema 校验失败 · `3` 蓝牙/TCC 权限/官方 App 冲突 · `4` BLE 超时/固件拒收/回读不一致 · `5` 协议不兼容 · `10` 高风险待确认。

---

## 技术亮点与架构目录

为将常驻内存压到极致，`cvd` 与 `Yams` / `swift-argument-parser` 等 CLI 依赖完全隔离，音频热点路径全部下沉为 C11 + ARM64 NEON 与无锁环形缓冲：

```text
cheervibe-cli/
├── install.sh               # 一键编译安装脚本（支持 --with-driver 自动装 CVMic.driver）
├── LICENSE                  # MIT License
├── Driver/
│   └── CVMic/               # 44 KB 纯 C11 开源 CoreAudio HAL 虚拟麦克风驱动
│                            #   - CVMicPlugin.c : 3.33 ms 延迟、25.4 ns 回调、空闲仅 56 字节
│                            #   - build.sh / install.sh / uninstall.sh / test_driver.c
├── Sources/
│   ├── CheerVibeWire/       # 纯 Swift 零依赖字节协议层（16B 帧、SlotConfig 13B、CRC16-CCITT-FALSE）
│   ├── CCheerVibeDSP/       # C11 + ARM64 NEON 高性能底软：
│   │                        #   - telink_sbc.c  : 0-LSB 比特精确 Telink-SBC + 3× 重采样 (228.8 ns/包)
│   │                        #   - spsc_ring.c   : mmap/munmap 无锁 SPSC 缓冲（空闲零物理页）
│   │                        #   - iokit_power.c : IOKit 睡眠/唤醒回调，唤醒自动平滑恢复
│   ├── CheerVibeCore/       # YAML Profile v1 Schema、macOS 0x24 HID 编译器、JSON 信封与错误码
│   ├── CheerVibeBLE/        # 原生 CoreBluetooth 传输（已连接外设直连 + 帧节流）与 UDS 客户端
│   ├── CheerVibeAudio/      # CoreAudio 虚拟麦输出（<20 µs 并行开麦）、语音状态机、UDS 服务端、0xEB 分发
│   ├── cv/                  # 2.5 MB 命令行入口（swift-argument-parser + 内嵌 Info.plist）
│   └── cvd/                 # 685 KB 超轻守护进程入口（-dead_strip + 内嵌 Info-cvd.plist）
├── Tests/                   # 49 项单元测试（Golden Vectors、SBC 0-LSB 精度、状态机、UDS 回路）
├── profiles/
│   └── vibe-coding.yaml     # macOS Vibe Coding 开箱预设
└── docs/
    ├── cli-spec.md          # CLI 命令树、Schema、退出码与回读校验规范
    ├── protocol.md          # BLE GATT UUID、帧格式与 Golden Byte Vectors
    ├── audio-daemon-spec.md # 语音链路与 cvd 守护进程架构设计
    └── virtual-mic-driver-spec.md # CVMic.driver CoreAudio HAL 驱动设计与性能分析
```

运行测试（无需连接实体鼠标）：

```bash
swift test
./Driver/CVMic/build.sh && ./Driver/CVMic/build/test_driver
```

---

## Roadmap

- [x] **100% 开源自研虚拟麦克风驱动（`CVMic.driver`）**：44 KB 纯 C11 HAL 插件，彻底移除闭源驱动依赖
- [x] **ARM64 NEON 音频管线与零唤醒待机**：`228.8 ns/包`、`2.80 MB` 空闲物理内存、`0.0%` CPU
- [x] **一键编译安装脚本（`./install.sh --with-driver`）**：自动完成驱动编译、`-Osize` 优化、符号剥离与签名
- [ ] **更多开箱场景预设**：内置 `browsing.yaml`、`presentation.yaml`、`video-editing.yaml`
- [ ] **Homebrew Tap 公式分发**：支持 `brew install` 零手动编译体验
- [ ] **前台应用条件路由**：在 `cvd` 中按当前活跃 App（IDE / 浏览器 / Finder）动态分发不同动作

---

## 免责声明

本项目为基于公开硬件通信观测独立开发的第三方开源工具，与 CheerDots / CheerVibe 官方无任何关联或背书。硬件配置写入具有固有风险，`cv` 默认启用写前快照备份与写后强制回读校验，请在使用前自行评估。本项目不提供官方固件 OTA 刷写功能，以免触发硬件变砖风险。

## License

[MIT License](LICENSE)
