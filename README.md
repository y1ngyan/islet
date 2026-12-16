# Islet

[![Build](https://github.com/y1ngyan/islet/actions/workflows/build.yml/badge.svg)](https://github.com/y1ngyan/islet/actions/workflows/build.yml)

A floating Dynamic-Island-style system monitor for macOS. No notch required.

![Islet expanded](docs/expanded.png)

Islet sits at the top of the screen as a small black capsule. Hover to expand, drag it anywhere, click to pin.

## What it shows

| Card | Source |
|---|---|
| TEMP | SoC die temperature (max of `PMU tdie*`, read through IOHIDEventSystem) |
| CPU | `host_processor_info` deltas across all cores |
| GPU | `Device Utilization %` from `IOAccelerator` |
| MEM | active + wired + compressed pages, against total RAM |

Plus a 60-second sparkline per card, charge/discharge wattage from the battery gauge, and the top three CPU-hungry **applications** — helper and renderer processes are merged into their owning `.app`, the way Activity Monitor groups them.

## Why another one

[Stats](https://github.com/exelban/stats) exists, and [Atoll](https://github.com/Ebullioscopic/Atoll) already turns a MacBook notch into a panel. Both are good. Islet covers the case neither does:

- **No notch needed.** Atoll and friends require a notched MacBook. Islet is a floating window, so it works on any display.
- **It moves.** Drag it anywhere; the position survives restarts. Menu-bar monitors are stuck in the menu bar.
- **One file, no toolchain.** `main.swift` is the whole app — AppKit only, no Xcode project, no SwiftPM, no dependencies, no privileged helper. `./build.sh` and you have an .app.
- **Application-level CPU.** The process list merges helpers into the app that owns them.

## Install

**Download** — grab the latest `Islet-*.zip` from [Releases](https://github.com/y1ngyan/islet/releases), unzip, move `Islet.app` to `/Applications`, then clear the quarantine flag once:

```bash
xattr -d com.apple.quarantine /Applications/Islet.app
open /Applications/Islet.app
```

The build is ad-hoc signed, not notarized, so Gatekeeper blocks it until you do that (or right-click → Open).

**From source**:

```bash
git clone https://github.com/y1ngyan/islet.git
cd islet
./build.sh
open Islet.app
```

Requires macOS 14+ on Apple Silicon (developed on an A18 Pro / Mac17,5). No Xcode — the command line tools are enough.

## Usage

- **Hover** — expand the 2×2 panel; move away and it collapses.
- **Click** — pin it open.
- **Drag** — the island snaps to a small pill under the pointer and follows it. Position is saved.
- **Right-click** — refresh interval (1/2/5 s), launch at login, reset to top center, quit.

Uninstall:

```bash
./uninstall.sh
```

## How the numbers are read

Everything is sampled in-process, without sudo:

- **Temperature**: `IOHIDEventSystemClientCreate` → services with `PrimaryUsage = 5` → `IOHIDEventGetFloatValue(..., 15 << 16)`. These are IOKit SPI symbols, so the app resolves them with `dlopen`/`dlsym` instead of linking headers.
- **CPU**: `host_processor_info(PROCESSOR_CPU_LOAD_INFO)`, diffed between samples.
- **GPU**: `IOServiceMatching("IOAccelerator")` → `PerformanceStatistics["Device Utilization %"]`.
- **Memory**: `host_statistics64(HOST_VM_INFO64)`.
- **Power**: `AppleSmartBattery` `InstantAmperage` × `AppleRawBatteryVoltage`. When plugged in this is charge power, not system draw.
- **Top apps**: `/bin/ps -Ao pcpu=,pid=,ppid=,comm= -r`; each process walks up its parent chain until it reaches a running `.app`, with the outermost `.app` in the executable path as a fallback.

Live state is also written to `~/Library/Logs/Islet.state.json` — handy for scripting or debugging without looking at the panel.

## Caveats

- The temperature path uses a private IOKit API. It works on every macOS release this has run on, but Apple can change it. If it breaks, the TEMP card shows `—` and everything else keeps working.
- CPU percentages can exceed 100% — they are per-core sums, same as Activity Monitor.
- No fan RPM: the development machine is fanless. The field is absent by design.
- The panel is always dark, like the iPhone Dynamic Island. It does not follow light mode.
- Ad-hoc signed. If you download someone else's build, Gatekeeper will complain.

## 中文

Islet 是一个仿灵动岛的 macOS 悬浮系统监视器：顶部一条黑色胶囊，悬停展开温度 / CPU / GPU / 内存四张卡片（各带 60 秒曲线）、功耗和「最吃 CPU 的应用」，点按钉住，可拖到任意位置并记住。

不依赖刘海、不需要 Xcode、无第三方库、不需要 root，数据全部走 IOKit / Mach 直读。

```bash
./build.sh && open Islet.app
```

卸载：`./uninstall.sh`。右键胶囊可切换刷新频率、开机自启、复位位置或退出。

## License

MIT. See [LICENSE](LICENSE).
