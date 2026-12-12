# MenuBarMonitor

A tiny macOS menu bar app (built as **System Monitor**) that shows live **CPU usage**, **memory usage**, **power draw (CPU / GPU / Neural Engine watts)** and **temperatures** (CPU and battery). It's a single Swift file with no dependencies, and power readings work **without `sudo`**.

```
CPU 12%  ↑34KB/s ↓1.2MB/s  8.5W
```

The menu bar shows CPU usage, network upload (↑) and download (↓) speed, and total system power draw.

Click the menu bar item to open the full panel:

| Metric | Source |
| --- | --- |
| CPU usage (%) | `host_processor_info` (Mach) |
| Memory used / total | `host_statistics64` (Mach) |
| CPU / GPU / ANE power (W) | `IOReport` "Energy Model" channels (private API) |
| Total system power (W) | `AppleSmartBattery` power telemetry (MacBooks); falls back to CPU + GPU + ANE otherwise |
| Network upload / download | `getifaddrs` byte counters on Wi-Fi / Ethernet (`en*`) interfaces |
| CPU temperature | IOHID temperature sensors (private API) |
| Battery temperature, charge, charging state | `AppleSmartBattery` IOKit registry entry |

Everything refreshes once per second.

## Logging (opt-in)

Nothing is logged by default. Open the panel, switch to the **Logs** tab, and turn on what you want to track:

| Log | What you get |
| --- | --- |
| Network | Top apps by data transferred (up + down), plus a chart of total traffic over time |
| CPU | Top apps by average CPU usage, plus a chart of total CPU over time |
| Power | Top apps by **estimated** power draw, plus a chart of CPU watts over time |

Logging runs until you switch it off. Per-app sampling only happens while a log is on, so there's no overhead otherwise. When you stop, the per-app totals are saved as a CSV in `~/Library/Application Support/MenuBarMonitor/Logs/` (use **Open Logs Folder** in the panel). The chart keeps roughly the last 10 minutes.

<!-- Add a screenshot here:
![MenuBarMonitor screenshot](screenshot.png)
-->

## Requirements

- macOS 13 (Ventura) or later
- Xcode or the Command Line Tools: `xcode-select --install`
- Apple Silicon (M1 or later) for power and CPU temperature readings. On Intel Macs, CPU and memory still work and the power section shows "unavailable".
- A MacBook for battery readings. On desktop Macs the battery row is hidden.

## Install

Clone the repo and run the build script. It compiles the app, packages it as `SystemMonitor.app`, signs it locally, copies it to `/Applications`, and launches it.

```bash
git clone https://github.com/eshaanmattoo/MenuBarMonitor.git
cd MenuBarMonitor
chmod +x build_app.sh
./build_app.sh
```

Once launched, you can close Terminal. The app keeps running because it's started through macOS rather than your shell.

### Start at login

System Settings → General → Login Items → click **+** under "Open at Login" → choose **System Monitor** from Applications.

### Quit / uninstall

- **Quit:** click the menu bar item and press **Quit**.
- **Uninstall:** quit the app, then delete `/Applications/SystemMonitor.app` and remove it from Login Items if you added it.

## Run without building an app

For quick testing you can compile and run the binary directly. It stops when you close the terminal.

```bash
swiftc -parse-as-library -O SystemMonitor.swift -o SystemMonitor
./SystemMonitor
```

## How it works

- **CPU:** compares per-core tick counts between samples and reports busy time as a share of total time.
- **Memory:** "used" is active + wired + compressed pages, which is close to (but not identical to) Activity Monitor's *Memory Used*.
- **Total system power:** reads the battery's power telemetry, which covers the whole machine (SoC, display, SSD, ports and so on), not just the chip. On Macs without a battery the menu bar falls back to CPU + GPU + ANE watts.
- **Network:** sums the byte counters of active `en*` interfaces and divides the change by elapsed time. VPN and virtual interfaces are excluded to avoid double counting.
- **Per-app network:** streams the system `nettop` tool (per-process mode, one-second deltas) and groups helper processes under their parent app.
- **Per-app CPU:** reads each process's CPU time through `libproc` and groups helper processes under their parent app.
- **Per-app power (estimate):** splits the measured CPU watts across apps by their share of CPU time. GPU and Neural Engine use isn't attributed to apps.
- **Power:** subscribes to the `Energy Model` group in `libIOReport`, takes the energy delta between two samples, and divides by elapsed time to get average watts.
- **CPU temperature:** reads the hottest die sensor from the IOHID event system, so it will read slightly higher than an average across sensors.
- **App bundle:** `build_app.sh` creates the `.app` folder structure and an `Info.plist` with `LSUIElement` set, so the app lives only in the menu bar with no Dock icon.

## Limitations

- **Private APIs:** `IOReport` and the IOHID temperature sensors are undocumented and unsupported by Apple. A future macOS update could change or break them. If that happens, the affected readings simply show as unavailable. This also means the app is not suitable for the Mac App Store.
- **Chip differences:** sensor and channel names vary between M-series generations. If a reading is missing or looks wrong on your chip, please open an issue with your Mac model and macOS version.
- **Ad-hoc signing:** the app is signed locally only, which is fine for running on the Mac that built it.

## Troubleshooting

| Problem | Fix |
| --- | --- |
| `swiftc: command not found` | Run `xcode-select --install` |
| Power shows `0.00 W` or "unavailable" | You're likely on an Intel Mac, or the private API changed on your macOS version |
| Network log stops right away or stays empty | `nettop` may behave differently on your macOS version. Open an issue with your macOS version |
| Some apps are missing from the CPU log | Only processes your user can inspect are counted, so some system daemons won't appear |
| No CPU temperature shown | The sensors weren't found on your chip. Battery temp is unaffected |
| New build doesn't seem to update | Quit the running copy from its menu bar item, then rerun `./build_app.sh` |

## Project layout

```
MenuBarMonitor/
├── SystemMonitor.swift   # the whole app (SwiftUI MenuBarExtra)
├── build_app.sh          # builds, signs, installs and launches SystemMonitor.app
└── README.md
```

## Acknowledgements

The IOReport approach for reading power without `sudo` is the same technique used by open-source tools such as [macmon](https://github.com/vladkens/macmon).

## License

Add a license of your choice (for example MIT) as a `LICENSE` file.