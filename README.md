# System Monitor

A live system monitor for Windows in a console window: CPU, RAM, disk, GPU, VRAM, temperatures, undervolt
readings, hardware error counts and the top processes with their VRAM. One PowerShell script, built to cost
next to nothing while a game runs.

<img src="docs/media/sysmon.webp" width="360" alt="System Monitor in a Windows Terminal window, idle desktop: CPU, RAM, disk, GPU, VRAM, error counts and top processes">

```text
System monitor   07:40:28   peaks since start in [ ]

CPU  [########################------]  80% [ 80]  max core  97%  4784 MHz   37 C [37]
     Intel Core i5-14600K
     fastest core 5291 MHz
RAM  [######################--------]  23.3 / 32 GB [23.3]  commit 46.2 / 50 GB
DISK read     0.0 MB/s   write     0.0 MB/s

GPU  [#############################-]  96% [ 98]  2820 MHz   71 C [71]    262 / 300 W  fan 44/43%
     RTX 5070 Ti
     0.940 V [0.940]   peak 2820 MHz / 262 W   mem 15004 MHz   limiter: power   fan 1625/1622 rpm
VRAM [############################--] 15,054 / 16,303 MiB (92%) [15,054]

ERR  CPU WHEA 0   GPU driver 0   since boot 11-23 03:21

GAME Cyberpunk2077 (pid 23856)   CPU  45.0%   RAM  3,412 MB   VRAM 13,521 MiB

    PID  Top processes                CPU %    RAM MB  VRAM MiB
  23856  Cyberpunk2077                 45.0     3,412    13,521
  20968  dwm                            0.6       156     1,141
  14780  explorer                       0.0       581       519
```

Example of `sysmon.ps1 -Once -Highlight Cyberpunk2077`, started without admin rights. The bars are colored
(green, yellow, red) in the live view.

## Why

Task Manager shows no CPU temperature, no GPU power or clock and no undervolt readings. This monitor shows
them in its own window, next to the game instead of inside it. It reads everything in-process from Windows and
the graphics driver and opens each source once, so a refresh costs a few direct calls.

## What it shows

| Line | Readings | Source |
|---|---|---|
| CPU | load, busiest core, clock, temperature, peaks | Windows performance counters (PDH); temperature see below |
| under CPU | package power, VID, Vcore, distance to TjMax (admin only); fastest core clock; "throttled to N%" | LibreHardwareMonitor sensors, PDH |
| RAM | used / installed, commit charge | PDH |
| DISK | read and write rate, all disks | PDH |
| GPU | load, clock, temperature, power / limit, fan % per fan controller | NVML (`nvml.dll`, part of the NVIDIA driver) |
| under GPU | core voltage, peak clock and power, memory clock, what limits the clock, fan RPM | NVAPI (`nvapi64.dll`, part of the driver), NVML |
| VRAM | used / total | NVML |
| ERR | WHEA events (CPU, memory) and graphics driver errors since boot, time of the last one | System event log |
| GAME | CPU, RAM and VRAM of the process named with `-Highlight` | see next row |
| Top processes | CPU %, RAM, VRAM per process | one `NtQuerySystemInformation` call; `GPU Process Memory` counters |

Values in `[ ]` are peaks since the monitor started. The ERR line is green at zero and red otherwise; an
undervolt that is too low usually shows up there first.

Everything is read from the operating system and the drivers. The monitor does not open, read or change any
other process, and it changes no setting: it only displays.

## Requirements

- Windows 10 or 11, 64-bit.
- Windows PowerShell 5.1 (part of Windows) or PowerShell 7. Nothing to install for the basic view.
- NVIDIA card: all GPU readings. AMD or Intel card: load and VRAM only, because Windows has no temperature,
  power, clock or fan counter for them.
- CPU temperature and the other CPU sensors are optional and need one of the sources under
  [CPU sensors](#cpu-sensors-optional).

## Start

1. Download the repository (Code > Download ZIP) and unpack the whole folder. Do not run it from inside the zip.
2. Double-click `Start System Monitor.bat`.
   - Windows may show "Windows protected your PC" for a downloaded `.bat`: More info > Run anyway.
   - It asks for admin rights. Yes: the CPU sensors are read too. No: it runs without them.
3. Ctrl+C or closing the window quits.

Or from a PowerShell window:

```powershell
.\sysmon.ps1                             # live view, 1 s refresh
.\sysmon.ps1 -Highlight Cyberpunk2077    # own GAME line for that process
.\sysmon.ps1 -Once                       # print one snapshot and exit
```

If PowerShell refuses to run the script ("running scripts is disabled on this system"), start it through
`Start System Monitor.bat` instead. The `.bat` sets the script policy for that one start only and changes no
system setting.

## Options

| Option | Default | Meaning |
|---|---|---|
| `-Interval <seconds>` | 1 | Refresh of the bars |
| `-SlowInterval <seconds>` | 2 | Refresh of CPU temperature, process list, per-process VRAM, ERR line |
| `-Top <n>` | 6 | Rows in the process list |
| `-Highlight <name>` | none | Process to show as the GAME line and in yellow. A regex on the process name without `.exe` |
| `-Elevate` | off | Ask for admin rights first; carries on without them if declined |
| `-Log` | off | Also append every sample to `sysmon-log-<date>.csv` next to the script |
| `-Once` | off | Print one snapshot as plain text and exit |
| `-Width <columns>` | 120 | Layout width for `-Once` |

Options can also follow the `.bat` name, in a shortcut for example:
`"Start System Monitor.bat" -Highlight Cyberpunk2077 -Log`.

The live view follows the window: in a narrow window the readings wrap, in a short one the less important
lines go first (blank lines, device names, undervolt and ERR lines, then processes from the bottom).

## CPU sensors (optional)

Windows has no CPU temperature reading of its own. The monitor tries three sources, in this order:

1. **LibreHardwareMonitorLib** in `lib\`, when the monitor runs as admin. This is the only source that also
   gives package power, VID, Vcore and distance to TjMax.
2. **HWiNFO64**, running, with the CPU Package sensor set to "Report value in Gadget". No admin needed.
3. **MSI Afterburner**, running, with CPU temperature enabled in its monitoring tab. No admin needed.

For source 1, double-click `Install Dependencies.bat` once. It installs what is missing and skips the rest:

| Step | What | From |
|---|---|---|
| 1 | PowerShell 7.4 or newer | winget, else the MSI from the PowerShell GitHub releases |
| 2 | PawnIO, the signed driver the library reads the sensors through | winget, else the setup from the PawnIO GitHub releases |
| 3 | Five library files into `lib\` | nuget.org, pinned versions, each package checked against a SHA256 in the script |

```powershell
.\install-deps.ps1 -CheckOnly   # report what is installed, change nothing
.\install-deps.ps1 -LibOnly     # only step 3; needs no admin rights and runs no installer
```

If the temperature still shows `temp: n/a` after the install, restart the PC once (new driver).
`sysmon-sensors.txt` next to the script lists what the library found on your PC at the last elevated start.

## Files it writes

All next to `sysmon.ps1`, or in `%TEMP%` if that folder is read-only. Nothing else is written anywhere.

| File | When |
|---|---|
| `sysmon-errors.log` | A sample failed; one line per failure, the loop carries on |
| `sysmon-sensors.txt` | Each elevated start with the sensor library present |
| `sysmon-log-<date>.csv` | Only with `-Log` |

## Start elevated without the prompt (optional)

The admin prompt on every start can be replaced by a scheduled task that runs with the highest privileges.
Run once in an elevated PowerShell, in the monitor's folder:

```powershell
$action    = New-ScheduledTaskAction -Execute (Join-Path (Get-Location) 'Start System Monitor.bat')
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName 'System Monitor (admin)' -Action $action -Principal $principal
```

Start it with `schtasks /run /tn "System Monitor (admin)"`, from a shortcut for example. Remove it with
`Unregister-ScheduledTask 'System Monitor (admin)'`.

Keep the script in a folder that only administrators can write to if you do this: whatever is in that file
runs with admin rights without asking.

## Uninstall

Delete the folder. If you ran the dependency installer: uninstall PawnIO and PowerShell 7 from Windows
Settings > Apps if you no longer want them, and remove the scheduled task if you created one. The monitor
itself leaves nothing else behind: no registry entries, no service, no autostart.

## Tested

| What | Status |
|---|---|
| Windows 11 24H2, PowerShell 7.6 and Windows PowerShell 5.1, Core i5-14600K, RTX 5070 Ti | Live view in PowerShell 7.6 and a snapshot in both shells checked, 2026-11-24 |
| NVIDIA readings, undervolt readings, ERR line | Seen live on the RTX 5070 Ti. Of the limiter states only `power` and `idle` have come up so far |
| AMD / Intel path (Windows GPU counters) | Checked by forcing that path on the NVIDIA PC. Not yet run on an AMD or Intel card |
| Dependency installer: download, SHA256 check, unpack | Checked 2026-11-24, including a wrong-hash case |
| CPU sensors with the library set from nuget.org (temperature, Vcore, VID, package power, distance to TjMax) | Checked 2026-11-24 on the Core i5-14600K, started as admin from `Start System Monitor.bat` |
| Scheduled-task start with the commands above | Not yet verified as written. The task on my PC was created by hand in Task Scheduler |
| A second PC | Version 0.3.0 ran on one. 1.0.0 has not been tried on a second PC yet |

## Known limits

- One graphics card: the first NVIDIA card, or on AMD / Intel the adapter using the most VRAM.
- 64-bit PowerShell only for the fast process list and NVAPI; a 32-bit PowerShell falls back to slower calls.
- The GPU "limiter" reading comes from NVAPI status calls that NVIDIA does not document publicly. They are
  read-only; on a driver that lacks them the reading is left out.
- Windows sometimes reports more VRAM for a process than the card has. Such values are shown as 0.

## Third-party software

Nothing from other authors is in this repository. `install-deps.ps1` downloads these on your PC, from their
official sources:

| Package | Version | Licence |
|---|---|---|
| [LibreHardwareMonitorLib](https://github.com/LibreHardwareMonitor/LibreHardwareMonitor) | 0.9.6 | MPL-2.0 |
| [HidSharp](https://www.nuget.org/packages/HidSharp) | 2.6.4 | Apache-2.0 |
| [DiskInfoToolkit](https://www.nuget.org/packages/DiskInfoToolkit) | 1.1.2 | MPL-2.0 |
| [RAMSPDToolkit-NDD](https://www.nuget.org/packages/RAMSPDToolkit-NDD) | 1.4.2 | MPL-2.0 |
| [BlackSharp.Core](https://www.nuget.org/packages/BlackSharp.Core) | 1.0.7 | MPL-2.0 |
| [PawnIO](https://pawnio.eu/) | latest | see its site |
| [PowerShell](https://github.com/PowerShell/PowerShell) | latest stable | MIT |

NVIDIA, HWiNFO and MSI Afterburner are named because the monitor can read values they provide. This project
is not affiliated with or endorsed by any of them.

## Licence

[MIT](LICENSE) for the scripts in this repository.

Built with AI assistance (Claude); designed, tested and maintained by me.
