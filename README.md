<div align="center">

![cheervibe-cli hero](assets/hero-banner.png)

### **920 MB → 3.2 MB（小 287 倍）· 100% 开源自研的 CheerVibe macOS 原生套件**

[![macOS 14+ ARM64](https://img.shields.io/badge/macOS-14%2B%20ARM64-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![3.2 MB Total](https://img.shields.io/badge/Total%20Disk-3.2%20MB%20(287x%20smaller)-2ea44f)](#一眼看懂实测对比)
[![Idle 2.80 MB](https://img.shields.io/badge/Idle-2.80%20MB%20%7C%200.0%25%20CPU%20%7C%200%20wakeups-0969da)](#一眼看懂实测对比)
[![MIT License](https://img.shields.io/badge/License-MIT-blue)](LICENSE)

</div>

---

## 一眼看懂实测对比

![Benchmark Comparison](assets/benchmark-comparison.svg)

| 维度 | 官方客户端 + 闭源驱动 | **本项目 (`cv` + `cvd` + `CVMic.driver`)** |
|---|---|---|
| **总磁盘占用** | `920 MB` | **`3.2 MB`**（`cv` 2.5M + `cvd` 685K + `CVMic` 44K，**小 287 倍**） |
| **常驻物理内存** | `~668 MB` | **`2.80 MB`**（活跃堆 `221 KB`，**0.0% 空闲 CPU / 0 唤醒**） |
| **虚拟麦克风** | `232 KB` 闭源 · 延迟 `42.67 ms` | **`44 KB` 纯 C11 开源** · 延迟 **`3.33 ms`**（快 **12.8 倍**，空闲 `56 B`） |
| **开麦与解码** | 串行 `~52 ms`（易吞字头） | **`< 20 µs` 并行开麦** + **ARM64 NEON `228.8 ns/包`**（0 误差） |
| **改键与手势** | GUI 点选 · 隐藏长按 · `F11` 失效 | **`2–3 ms` CLI / YAML 一键切** · 解锁 **5 键 600ms 长按** · 修 **`F11` / App Exposé** |
| **官方依赖** | 绑定大客户端与闭源驱动 | **0 字节官方软件与驱动依赖** · 写后强制回读校验 |
| **官方固件 OTA 更新** | ✅ 支持 | **❌ 暂不支持**（需升官方固件时临时用官方安装包即可） |

---

## 开箱预设：`vibe-coding`（通用 / 左手 / 右手）

![Vibe Coding Left-Hand Keymap](assets/vibe-coding-left-keymap.png)

<details>
<summary><b>展开查看右手握持键位图（<code>vibe-coding-right.yaml</code>）</b></summary>

![Vibe Coding Right-Hand Keymap](assets/vibe-coding-right-keymap.png)

</details>

仓库内置三套开箱即用的 macOS 预设（均支持 100% 纯硬件 Flash 持久化，写完即脱机生效）：

| 预设文件 | 适用握姿 | 核心差异 |
|---|---|---|
| [`profiles/vibe-coding.yaml`](profiles/vibe-coding.yaml) | 通用均衡 | 空中 + 地面双模式开箱预设 |
| [`profiles/vibe-coding-left.yaml`](profiles/vibe-coding-left.yaml) | **左手握持**（梯度终版 · 禁用顶滑） | 实体键右上按住语音/双击 `Enter`、左侧清整行/撤销/长按 `Esc`；中部切左/右空间；上部粘贴/复制/全屏截屏；下部右键/调度中心 |
| [`profiles/vibe-coding-right.yaml`](profiles/vibe-coding-right.yaml) | **右手握持**（梯度终版 · 禁用顶滑） | 实体键右上按住语音/双击 `Enter`、左侧**鼠标右键**/撤销/长按 `Esc`；中部切左/右空间；上部清整行/粘贴/全屏截屏；下部退格/调度中心 |

---

## 零官方依赖架构

![Architecture](assets/architecture.svg)

---

## 30 秒极速安装

前置：Apple Silicon Mac（macOS 14+）、Swift 6 / Xcode Command Line Tools，且已在系统蓝牙配对 CheerVibe（如曾运行官方 App 请先退出）。

```bash
git clone https://github.com/Alenryuichi/cheervibe-cli.git && cd cheervibe-cli
./install.sh --with-driver          # 编译安装 cv + cvd + 44 KB 开源驱动 CVMic.driver（仅改键可去掉 --with-driver）
cv daemon install && cv daemon start && cv doctor
```

> 首次运行请在 **「系统设置 → 隐私与安全性 → 蓝牙」** 放行终端与 `~/.local/bin/cvd`，并确保 `~/.local/bin` 在 `PATH` 中。

**日常 4 条高频命令：**

```bash
cv status                           # 2–3 ms 查看电量、固件、DPI 与连接状态
cv profile use vibe-coding          # 一键刷入预设（也可选 vibe-coding-left / vibe-coding-right）
cv profile use -                    # 在两套预设间一键往返切换
cv set params.dpi 53                # 原子速改单参数或单槽（如 keys.side_left.double hid:app_expose）
```

---

<details>
<summary><b>手动分步编译与驱动卸载</b></summary>

```bash
# 1) 单独编译/安装/卸载 44 KB 开源驱动 CVMic.driver
./Driver/CVMic/build.sh
sudo ./Driver/CVMic/install.sh
# sudo ./Driver/CVMic/uninstall.sh

# 2) 手动编译安装 cv 与 cvd
swift build -c release -Xswiftc -Osize
mkdir -p ~/.local/bin ~/.config/cheervibe/profiles
cp .build/release/cv  ~/.local/bin/cv
cp .build/release/cvd ~/.local/bin/cvd
strip -x ~/.local/bin/cv ~/.local/bin/cvd
codesign --force --sign - ~/.local/bin/cv ~/.local/bin/cvd
cp profiles/*.yaml ~/.config/cheervibe/profiles/
```

</details>

<details>
<summary><b>AI Agent 友好契约（--json / --dry-run / 退出码）</b></summary>

- **纯净 JSON 信封**：`--json`（非 TTY 自动启用）成功写 `stdout`（`{"ok":true,...}`），错误写 `stderr`（`{"ok":false,"error":{"type","subtype","code","message","hint"}}`），零噪声污染。
- **离线自举 Schema**：`cv schema slots --json` / `actions` / `params` 提供槽位与合法动作的单一事实源。
- **预演与门禁**：所有写操作支持 `--dry-run`；高风险操作（`profile reset`、`raw send`、`daemon uninstall`）缺 `--yes` 时返回 **`exit 10`** 与 `confirmation_required`。
- **语义退出码**：`0` 成功 · `2` 参数/Schema 错误 · `3` 蓝牙/TCC/官方 App 冲突 · `4` BLE 超时/拒收/回读不一致 · `5` 协议不兼容 · `10` 高风险待确认。

</details>

<details>
<summary><b>仓库目录与本地测试（49/49 Swift + 100% C11 驱动）</b></summary>

```text
cheervibe-cli/
├── install.sh               # 一键编译安装（支持 --with-driver）
├── Driver/CVMic/            # 44 KB 纯 C11 开源 CoreAudio HAL 虚拟麦驱动 (3.33 ms / 25.4 ns)
├── Sources/
│   ├── CheerVibeWire/       # 零依赖 16B 协议帧、13B SlotConfig、CRC16-CCITT-FALSE
│   ├── CCheerVibeDSP/       # C11 + ARM64 NEON Telink-SBC (228.8 ns/包)、mmap SPSC、IOKit 电源
│   ├── CheerVibeCore/       # YAML Profile v1、macOS 0x24 HID 编译器、JSON 信封
│   ├── CheerVibeBLE/        # 原生 CoreBluetooth 传输 + UDS 代理客户端
│   ├── CheerVibeAudio/      # CoreAudio 虚拟麦输出 (<20 µs 并行开麦)、语音状态机、UDS 服务端
│   ├── cv/                  # 2.5 MB CLI 入口
│   └── cvd/                 # 685 KB 守护进程入口
├── Tests/                   # 49 项单元测试（Golden Vectors / 880/880 0-LSB SBC / UDS 回路）
├── profiles/                # vibe-coding / vibe-coding-left / vibe-coding-right 开箱预设
└── docs/                    # cli-spec / protocol / audio-daemon-spec / virtual-mic-driver-spec
```

```bash
swift test
./Driver/CVMic/build.sh && (cd Driver/CVMic && ./build/test_driver)
```

</details>

---

<div align="center">

<sub>第三方独立开源项目，与 CheerDots / CheerVibe 官方无关联 · 不提供固件 OTA 刷写以防变砖 · <a href="LICENSE">MIT License</a></sub>

</div>
