# Changelog

Newest first. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versions before 1.0.0 were not
numbered when they were written; the numbers were assigned afterwards from the dated copies.

## [1.0.0] - 2026-11-24

First public version. It joins the two lines that existed before: the fast engine with the undervolt readings
(0.4.0, 0.5.0) and the portable build that ran on a second PC (0.3.0).

### Added
- AMD / Intel graphics cards in the fast engine: load and VRAM from the Windows GPU counters, read through the
  same open query as everything else.
- `-Highlight <name>`: the GAME line and the yellow row for any process. The name is a regex; one that is not a
  valid regex is taken literally.
- `-Elevate`: asks for admin rights itself and carries on without the CPU sensors when declined.
- `install-deps.ps1` now fetches the sensor libraries from nuget.org into `lib\`, at pinned versions, and
  checks each package against a SHA256 before unpacking. `-LibOnly` does only this step.
- CI: parse check, PSScriptAnalyzer, one snapshot in PowerShell 7 and in Windows PowerShell 5.1.

### Changed
- No third-party library is part of the repository any more; `lib\` is created by `install-deps.ps1`.
- The sensor libraries need PowerShell 7.4 or newer (was 7.6): the installer picks the .NET 8, 9 or 10 build
  that matches the installed PowerShell.
- Log files go to `%TEMP%` when the script folder cannot be written to.
- Without a GPU reading the GPU line says so in yellow instead of reporting a missing NVIDIA card in red.
- `temp: n/a` when started as admin and no CPU temperature source answered; `temp: run as admin` otherwise.

### Removed
- The process name that was fixed in the script for the GAME line.

## [0.5.0] - 2026-11-21

### Added
- Undervolt readings, one line under the CPU name and one under the GPU name:
  GPU core voltage and what is limiting the clock (power, temperature, voltage, idle) through NVAPI; GPU memory
  clock, fan RPM, peak clock and peak power through NVML; CPU package power, VID and distance to TjMax from the
  LibreHardwareMonitor CPU sensors; Vcore when the board's sensor chip reports one; clock of the fastest core
  and a "throttled to N%" note from the Windows counters.
- ERR line: WHEA events and graphics driver errors in the System event log, counted since boot, with the time
  of the last one. Driver errors less than 10 s apart count as one.
- `sysmon-sensors.txt`: the sensors LibreHardwareMonitor found, written once per elevated start.
- Seven more columns at the end of the `-Log` CSV.

### Fixed
- `-Log`: the line that removed thousands separators also removed column separators. Values are now formatted
  without separators.

## [0.4.0] - 2026-11-09

### Changed
- Rewritten to cost as little as possible while a game runs. Every source is opened once and read in-process:
  one persistent PDH query instead of `Get-Counter` (which blocked a full second per refresh), NVML instead of
  one `nvidia-smi` process per refresh, one `NtQuerySystemInformation` call instead of `Get-Process`.
- Two cadences: bars every `-Interval` seconds; CPU temperature, process list and per-process VRAM every
  `-SlowInterval` seconds.
- The frame is drawn with one console write (ANSI colors) instead of one write per line.

### Fixed
- A sample with no value yet (NaN) made every refresh fail with a conversion error; it now counts as 0.
- A click inside the window started a text selection and froze the display: QuickEdit is switched off for the
  monitor's window.

## [0.3.0] - 2026-11-03

Portable build, tested on a second PC.

### Added
- Counters are added by their English names through PDH, so the script works on any Windows display language.
- Runs in Windows PowerShell 5.1 as well as PowerShell 7.
- AMD / Intel graphics cards: load and VRAM from the Windows GPU counters.
- `-Highlight`, `-Elevate`, `install-deps.ps1` (PowerShell 7 and the PawnIO driver), two `.bat` starters.
- Per-process VRAM values larger than the card are dropped (Windows sometimes reports them).

## [0.2.0] - 2026-11-01

### Added
- Layout that follows the window size: shared bar width, readings wrap, less important lines are dropped in a
  short window. `-Once -Width N` prints a snapshot for an N-column window.

## [0.1.0] - 2026-10-18

### Added
- First version: CPU, RAM, disk, GPU, VRAM bars with peaks, top processes with per-process VRAM, `-Log`, `-Once`.
- GPU fan speed per fan controller through NVML (`nvidia-smi` reports only the first).
- CPU temperature from LibreHardwareMonitorLib when elevated, else HWiNFO, else MSI Afterburner.
- One failed sample is written to `sysmon-errors.log` and the loop carries on.
