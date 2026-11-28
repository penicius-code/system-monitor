<#
  sysmon.ps1 - real-time system monitor: CPU, RAM, GPU, VRAM, temps, top processes.
  Built to cost next to nothing while a game runs: every source is opened once and read in-process.
    - CPU/RAM/disk/per-process VRAM: one persistent PDH query (no Get-Counter, which re-opened the query and
      blocked a full second per refresh).
    - GPU, NVIDIA: NVML (nvml.dll, ships with the driver), initialized once (no nvidia-smi process per refresh).
      nvidia-smi is only used as a fallback when NVML can't be loaded.
    - GPU, AMD / Intel: load and VRAM from the Windows GPU counters in the same PDH query. Windows has no
      temperature, power, clock or fan reading for those cards, so these pieces are left out.
    - Processes: one NtQuerySystemInformation call (no Get-Process handle per process).
    - CPU temperature: LibreHardwareMonitorLib in .\lib when run as admin (it reads through the PawnIO driver;
      install-deps.ps1 fetches both), else HWiNFO with "Report value in Gadget" ticked, else MSI Afterburner's
      shared memory.
    - Undervolt readings (the line under each CPU / GPU name):
        GPU core voltage and the performance limiter: NVAPI (nvapi64.dll, part of the driver), the same read-only
        status calls Afterburner graphs; Afterburner doesn't have to run. Memory clock and fan RPM: NVML.
        CPU package power, VID and distance to TjMax: the LibreHardwareMonitor CPU sensors already read for the
        temperature (admin only). Vcore: the board's sensor chip, when LibreHardwareMonitor names one (admin only).
        Fastest core clock: PDH. What the admin run found is listed once per start in sysmon-sensors.txt.
    - ERR line: hardware error events in the System log, WHEA (CPU / memory) and NVIDIA driver errors, counted
      since boot. Read for the last 30 days at start, then only newer events every 30 s.
  Everything is read from the operating system and the drivers: no other process is opened or modified.
  Bars refresh every -Interval seconds; CPU temperature, the process list and per-process VRAM every
  -SlowInterval seconds. The frame is drawn with one console write.
  Errors in a sample go to sysmon-errors.log next to this script (or in %TEMP% when that folder is read-only).

  Runs on Windows 10 / 11, in Windows PowerShell 5.1 or PowerShell 7, on any Windows display language (the
  counters are added by their English names).

  Usage:
    sysmon.ps1                  live view, refresh every 1 s, Ctrl+C to quit
    sysmon.ps1 -Interval 2      refresh every 2 s
    sysmon.ps1 -SlowInterval 5  temps / processes every 5 s (default 2)
    sysmon.ps1 -Top 10          ten rows in the process list (default 6)
    sysmon.ps1 -Highlight Cyberpunk2077   show that process as its own GAME line, in yellow (a regex on the name)
    sysmon.ps1 -Elevate         ask for admin (UAC) first, for the CPU sensors; carries on without it if declined
    sysmon.ps1 -Log             also append samples to sysmon-log-<date>.csv next to this script
    sysmon.ps1 -Once            print one snapshot and exit
    sysmon.ps1 -Once -Width 48  print it laid out for a 48-column window
#>
param(
    [double]$Interval = 1,
    [double]$SlowInterval = 2,
    [int]$Top = 6,
    [string]$Highlight = '',
    [switch]$Elevate,
    [switch]$Log,
    [switch]$Once,
    [int]$Width = 120
)

$ErrorActionPreference = 'SilentlyContinue'
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if ($Elevate -and -not $IsAdmin) {
    # the same PowerShell, the same arguments, in a new elevated window
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") +
        @($PSBoundParameters.GetEnumerator() | Where-Object Key -ne 'Elevate' | ForEach-Object {
            if ($_.Value -is [switch]) { if ($_.Value) { "-$($_.Key)" } } else { "-$($_.Key)"; "`"$($_.Value)`"" } })
    try {
        Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList $argList -ErrorAction Stop
        return
    }
    catch { Write-Host 'No admin rights given: running without the CPU sensors.' -ForegroundColor DarkYellow; Start-Sleep 2 }
}

if ($Interval -lt 0.1) { $Interval = 0.1 }
# -Highlight is a regex on the process name. A pattern that isn't a valid regex is taken literally; none at all
# becomes a pattern that matches nothing (an empty -match pattern would match every process).
if ($Highlight) { try { $null = [regex]::new($Highlight) } catch { $Highlight = [regex]::Escape($Highlight) } }
$HighlightRx = if ($Highlight) { $Highlight } else { '^$' }
# log files go next to the script, or to %TEMP% when that folder can't be written to
$LogDir = $PSScriptRoot
try {
    $probe = Join-Path $LogDir ".sysmon-write-test-$PID"
    [IO.File]::WriteAllText($probe, '')
    Remove-Item -LiteralPath $probe -Force
}
catch { $LogDir = $env:TEMP }
$CpuName = ((Get-CimInstance Win32_Processor).Name -replace '\(R\)|\(TM\)|CPU|\s+@.*', '' -replace '\s+', ' ').Trim()
$RamTotalMB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB)
$BaseMHz = (Get-CimInstance Win32_Processor).MaxClockSpeed

# ---------------------------------------------------------------------------------------------------------------
# Native helpers, compiled once at start (~1 s), then every refresh is a handful of direct calls.
# ---------------------------------------------------------------------------------------------------------------
Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

public static class SysmonConsole {
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint m);
    // Lets a classic console window understand the color/cursor escape codes the frame is drawn with.
    public static void EnableVirtualTerminal() {
        IntPtr h = GetStdHandle(-11);
        uint m;
        if (GetConsoleMode(h, out m)) SetConsoleMode(h, m | 0x0004);
    }
    // Turns off QuickEdit for this window only, so a click inside it no longer starts a text selection
    // ("Select" in the title), which freezes the console and with it every refresh. 0x40 = QuickEdit,
    // 0x80 = extended flags (needed for the QuickEdit bit to take effect).
    public static void DisableQuickEdit() {
        IntPtr h = GetStdHandle(-10);
        uint m;
        if (GetConsoleMode(h, out m)) SetConsoleMode(h, (m & ~0x0040u) | 0x0080u);
    }
}

// One PDH query kept open for the whole run. Collect() once per refresh, then read values.
public sealed class SysmonPdh : IDisposable {
    const uint FMT = 0x00000200 | 0x00008000;   // PDH_FMT_DOUBLE | PDH_FMT_NOCAP100
    const int PDH_MORE_DATA = unchecked((int)0x800007D2);
    [StructLayout(LayoutKind.Explicit)] struct Value { [FieldOffset(0)] public uint Status; [FieldOffset(8)] public double D; }
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)] static extern int PdhOpenQueryW(string src, IntPtr user, out IntPtr q);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)] static extern int PdhAddEnglishCounterW(IntPtr q, string path, IntPtr user, out IntPtr c);
    [DllImport("pdh.dll")] static extern int PdhCollectQueryData(IntPtr q);
    [DllImport("pdh.dll")] static extern int PdhGetFormattedCounterValue(IntPtr c, uint fmt, IntPtr type, out Value v);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)] static extern int PdhGetFormattedCounterArrayW(IntPtr c, uint fmt, ref uint size, out uint count, IntPtr buf);
    [DllImport("pdh.dll")] static extern int PdhCloseQuery(IntPtr q);

    IntPtr query;
    readonly List<IntPtr> counters = new List<IntPtr>();
    IntPtr buf = IntPtr.Zero;
    uint bufSize = 0;
    static readonly Dictionary<string, Regex> regexCache = new Dictionary<string, Regex>();
    static readonly Regex PidRe = new Regex(@"^pid_(\d+)_");

    public SysmonPdh() {
        if (PdhOpenQueryW(null, IntPtr.Zero, out query) != 0) throw new Exception("PdhOpenQuery failed");
    }

    public int Add(string path) {
        IntPtr c;
        counters.Add(PdhAddEnglishCounterW(query, path, IntPtr.Zero, out c) == 0 ? c : IntPtr.Zero);
        return counters.Count - 1;
    }

    public bool Collect() { return PdhCollectQueryData(query) == 0; }

    public double Get(int i) {
        IntPtr c = counters[i];
        Value v;
        if (c == IntPtr.Zero || PdhGetFormattedCounterValue(c, FMT, IntPtr.Zero, out v) != 0 || v.Status > 1) return double.NaN;
        return v.D;
    }

    // Wildcard counter: every instance name and value.
    public int GetArray(int i, out string[] names, out double[] values) {
        names = new string[0]; values = new double[0];
        IntPtr c = counters[i];
        if (c == IntPtr.Zero) return 0;
        uint size = bufSize, count;
        int r = PdhGetFormattedCounterArrayW(c, FMT, ref size, out count, buf);
        if (r == PDH_MORE_DATA) {
            if (buf != IntPtr.Zero) Marshal.FreeHGlobal(buf);
            bufSize = size + 8192;
            buf = Marshal.AllocHGlobal((int)bufSize);
            size = bufSize;
            r = PdhGetFormattedCounterArrayW(c, FMT, ref size, out count, buf);
        }
        if (r != 0) return 0;
        names = new string[count]; values = new double[count];
        // PDH_FMT_COUNTERVALUE_ITEM_W: name pointer, then the 16-byte value (8-aligned): 24 bytes either bitness
        for (int k = 0; k < count; k++) {
            IntPtr item = IntPtr.Add(buf, k * 24);
            names[k] = Marshal.PtrToStringUni(Marshal.ReadIntPtr(item));
            uint status = (uint)Marshal.ReadInt32(item, 8);
            values[k] = status <= 1 ? BitConverter.Int64BitsToDouble(Marshal.ReadInt64(item, 16)) : double.NaN;
        }
        return (int)count;
    }

    public double MaxOfInstances(int i, string pattern) {
        Regex re;
        if (!regexCache.TryGetValue(pattern, out re)) { re = new Regex(pattern); regexCache[pattern] = re; }
        string[] n; double[] v;
        int count = GetArray(i, out n, out v);
        double m = double.NaN;
        for (int k = 0; k < count; k++)
            if (re.IsMatch(n[k]) && !double.IsNaN(v[k]) && (double.IsNaN(m) || v[k] > m)) m = v[k];
        return m;
    }

    // "GPU Process Memory(pid_1234_luid_...)" summed per process. Values above maxBytes are bogus
    // (Windows sometimes reports more than the card has) and become 0.
    public Dictionary<int, double> SumByPid(int i, double maxBytes) {
        var result = new Dictionary<int, double>();
        string[] n; double[] v;
        int count = GetArray(i, out n, out v);
        for (int k = 0; k < count; k++) {
            if (double.IsNaN(v[k])) continue;
            Match mt = PidRe.Match(n[k]);
            if (!mt.Success) continue;
            int pid = int.Parse(mt.Groups[1].Value);
            double cur;
            result.TryGetValue(pid, out cur);
            result[pid] = cur + v[k];
        }
        if (maxBytes > 0)
            foreach (int key in new List<int>(result.Keys)) if (result[key] > maxBytes) result[key] = 0;
        return result;
    }

    // "GPU Adapter Memory(luid_0x..._0x..._phys_0)" and "GPU Engine(pid_1_luid_0x..._0x..._phys_0_eng_0_engtype_3D)"
    // summed per adapter (the luid part). nameFilter, when given, keeps only the instances that match it.
    static readonly Regex LuidRe = new Regex(@"luid_0x[0-9a-fA-F]+_0x[0-9a-fA-F]+");
    public Dictionary<string, double> SumByLuid(int i, string nameFilter) {
        var result = new Dictionary<string, double>();
        Regex filter = null;
        if (!string.IsNullOrEmpty(nameFilter) && !regexCache.TryGetValue(nameFilter, out filter)) {
            filter = new Regex(nameFilter); regexCache[nameFilter] = filter;
        }
        string[] n; double[] v;
        int count = GetArray(i, out n, out v);
        for (int k = 0; k < count; k++) {
            if (double.IsNaN(v[k]) || n[k] == null) continue;
            if (filter != null && !filter.IsMatch(n[k])) continue;
            Match mt = LuidRe.Match(n[k]);
            if (!mt.Success) continue;
            string key = mt.Value.ToLowerInvariant();
            double cur;
            result.TryGetValue(key, out cur);
            result[key] = cur + v[k];
        }
        return result;
    }

    public void Dispose() {
        if (query != IntPtr.Zero) { PdhCloseQuery(query); query = IntPtr.Zero; }
        if (buf != IntPtr.Zero) { Marshal.FreeHGlobal(buf); buf = IntPtr.Zero; }
    }
}

// NVIDIA GPU through NVML, initialized once. Same readings nvidia-smi gave, without starting a process.
public sealed class SysmonGpu {
    [DllImport("nvml.dll")] static extern int nvmlInit_v2();
    [DllImport("nvml.dll")] static extern int nvmlShutdown();
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetHandleByIndex_v2(uint i, out IntPtr d);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetName(IntPtr d, byte[] name, uint len);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetMemoryInfo(IntPtr d, out MemV1 m);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetMemoryInfo_v2(IntPtr d, ref MemV2 m);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetUtilizationRates(IntPtr d, out UtilRates u);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetTemperature(IntPtr d, int sensor, out uint t);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetPowerUsage(IntPtr d, out uint mw);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetPowerManagementLimit(IntPtr d, out uint mw);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetEnforcedPowerLimit(IntPtr d, out uint mw);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetClockInfo(IntPtr d, int type, out uint mhz);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetNumFans(IntPtr d, out uint n);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetFanSpeed_v2(IntPtr d, uint fan, out uint pct);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetFanSpeed(IntPtr d, out uint pct);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetFanSpeedRPM(IntPtr d, ref FanRpmInfo f);
    [DllImport("nvml.dll")] static extern int nvmlDeviceGetCurrentClocksThrottleReasons(IntPtr d, out ulong reasons);
    [StructLayout(LayoutKind.Sequential)] struct MemV1 { public ulong Total, Free, Used; }
    [StructLayout(LayoutKind.Sequential)] struct MemV2 { public uint Version; public ulong Total, Reserved, Free, Used; }
    [StructLayout(LayoutKind.Sequential)] struct UtilRates { public uint Gpu, Memory; }
    [StructLayout(LayoutKind.Sequential)] struct FanRpmInfo { public uint Version, Fan, Speed; }

    IntPtr dev = IntPtr.Zero;
    bool memV2 = true, rpmOk = true, reasonsOk = true;
    SysmonNvapi nvapi;
    public bool Ok;
    public string Name = "";
    public double UsedMiB, TotalMiB, Util, Temp, Power, PowerLimit, MilliVolt;
    public uint Clock, MemClock;
    public string Fan = "", FanRpm = "", Limit = "";

    public SysmonGpu() {
        try {
            if (nvmlInit_v2() != 0 || nvmlDeviceGetHandleByIndex_v2(0, out dev) != 0) return;
            var b = new byte[96];
            if (nvmlDeviceGetName(dev, b, (uint)b.Length) == 0) {
                int len = Array.IndexOf(b, (byte)0);
                Name = Encoding.ASCII.GetString(b, 0, len < 0 ? b.Length : len);
            }
            Ok = true;
        }
        catch (Exception) { Ok = false; }   // no NVIDIA driver: DllNotFoundException
        if (Ok) { nvapi = new SysmonNvapi(); if (!nvapi.Ok) nvapi = null; }
    }

    public bool Update() {
        if (!Ok) return false;
        bool haveMem = false;
        if (memV2) {
            var m2 = new MemV2();
            m2.Version = (uint)Marshal.SizeOf(typeof(MemV2)) | (2u << 24);
            if (nvmlDeviceGetMemoryInfo_v2(dev, ref m2) == 0) {
                UsedMiB = m2.Used / 1048576.0; TotalMiB = m2.Total / 1048576.0; haveMem = true;
            }
            else memV2 = false;
        }
        if (!haveMem) {
            MemV1 m1;
            if (nvmlDeviceGetMemoryInfo(dev, out m1) != 0) return false;
            UsedMiB = m1.Used / 1048576.0; TotalMiB = m1.Total / 1048576.0;
        }
        UtilRates u; Util = nvmlDeviceGetUtilizationRates(dev, out u) == 0 ? u.Gpu : 0;
        uint t; Temp = nvmlDeviceGetTemperature(dev, 0, out t) == 0 ? t : 0;
        uint mw; Power = nvmlDeviceGetPowerUsage(dev, out mw) == 0 ? mw / 1000.0 : 0;
        if (nvmlDeviceGetPowerManagementLimit(dev, out mw) == 0 || nvmlDeviceGetEnforcedPowerLimit(dev, out mw) == 0)
            PowerLimit = mw / 1000.0;
        uint c; Clock = nvmlDeviceGetClockInfo(dev, 0, out c) == 0 ? c : 0;   // NVML_CLOCK_GRAPHICS
        // Every fan controller (nvidia-smi only shows fan 0; cards with more than one controller report each).
        // Shows 0 at idle on cards whose fans stop below a zero-RPM temperature.
        var fans = new List<string>();
        uint n;
        if (nvmlDeviceGetNumFans(dev, out n) != 0) n = 0;
        for (uint f = 0; f < n; f++) { uint s; if (nvmlDeviceGetFanSpeed_v2(dev, f, out s) == 0) fans.Add(s.ToString()); }
        if (fans.Count == 0) { uint s; if (nvmlDeviceGetFanSpeed(dev, out s) == 0) fans.Add(s.ToString()); }
        Fan = string.Join("/", fans);

        // Undervolt readings. Each is optional: an older driver without the call just leaves it empty.
        uint mc; MemClock = nvmlDeviceGetClockInfo(dev, 2, out mc) == 0 ? mc : 0;   // NVML_CLOCK_MEM
        var rpm = new List<string>();
        if (rpmOk) {
            try {
                for (uint f = 0; f < n; f++) {
                    var fi = new FanRpmInfo { Version = 12u | (1u << 24), Fan = f };
                    if (nvmlDeviceGetFanSpeedRPM(dev, ref fi) == 0) rpm.Add(fi.Speed.ToString());
                }
            }
            catch (EntryPointNotFoundException) { rpmOk = false; }
        }
        FanRpm = string.Join("/", rpm);
        MilliVolt = nvapi != null ? nvapi.MilliVolt() : 0;

        // What is holding the clock down right now. NVAPI's limiter bits are the ones Afterburner graphs as
        // "Power limit / Temp limit / Voltage limit / No load limit"; NVML's documented throttle reasons back
        // them up (and stand in when NVAPI is missing), except for "voltage", which only NVAPI reports.
        ulong reasons = 0;
        bool haveReasons = false;
        if (reasonsOk) {
            try { haveReasons = nvmlDeviceGetCurrentClocksThrottleReasons(dev, out reasons) == 0; }
            catch (EntryPointNotFoundException) { reasonsOk = false; }
        }
        if (!haveReasons) reasons = 0;
        int perf = nvapi != null ? nvapi.PerfLimit() : -1;
        if (perf < 0 && !haveReasons) Limit = "";
        else {
            if (perf < 0) perf = 0;
            var lim = new List<string>();
            if ((perf & 1) != 0 || (reasons & 0x04) != 0) lim.Add("power");        // SwPowerCap
            if ((perf & 2) != 0 || (reasons & 0x60) != 0) lim.Add("temp");         // Sw / Hw thermal slowdown
            if ((perf & 4) != 0) lim.Add("voltage");                               // top of the voltage curve
            if ((reasons & 0x88) != 0) lim.Add("hw slowdown");                     // HwSlowdown, power brake
            if ((perf & 16) != 0 || (reasons & 0x01) != 0) lim.Add("idle");        // no load
            Limit = lim.Count == 0 ? "none" : string.Join("+", lim);
        }
        return TotalMiB > 0;
    }

    public void Close() { if (Ok) { try { nvmlShutdown(); } catch (Exception) { } Ok = false; } }
}

// GPU core voltage and the performance limiter through NVAPI (nvapi64.dll, installed with the driver): the
// read-only status calls MSI Afterburner graphs, which NVML does not have. Opened once, buffers reused.
// 64-bit only; anything missing leaves Ok false or the reading empty.
public sealed class SysmonNvapi {
    [DllImport("nvapi64.dll", EntryPoint = "nvapi_QueryInterface", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr QueryInterface(uint id);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int InitFn();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int EnumFn(IntPtr handles, out int count);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int StatusFn(IntPtr gpu, IntPtr data);

    const int VoltSize = 76, PerfSize = 1360;   // struct sizes; the first field is size | version << 16
    IntPtr gpu = IntPtr.Zero, voltBuf = IntPtr.Zero, perfBuf = IntPtr.Zero;
    StatusFn voltFn, perfFn;
    public bool Ok;

    public SysmonNvapi() {
        try {
            IntPtr p = QueryInterface(0x0150E828);                                  // NvAPI_Initialize
            if (p == IntPtr.Zero || ((InitFn)Marshal.GetDelegateForFunctionPointer(p, typeof(InitFn)))() != 0) return;
            p = QueryInterface(0xE5AC921F);                                         // NvAPI_EnumPhysicalGPUs
            if (p == IntPtr.Zero) return;
            IntPtr handles = Marshal.AllocHGlobal(64 * IntPtr.Size);
            try {
                int n;
                if (((EnumFn)Marshal.GetDelegateForFunctionPointer(p, typeof(EnumFn)))(handles, out n) != 0 || n < 1) return;
                gpu = Marshal.ReadIntPtr(handles);
            }
            finally { Marshal.FreeHGlobal(handles); }
            voltFn = Status(0x465F9BCF);                                            // NvAPI_GPU_ClientVoltRailsGetStatus
            perfFn = Status(0x3D358A0C);                                            // NvAPI_GPU_PerfPoliciesGetStatus
            voltBuf = Zeroed(VoltSize);
            perfBuf = Zeroed(PerfSize);
            Ok = voltFn != null || perfFn != null;
        }
        catch (Exception) { Ok = false; }   // no nvapi64.dll, or a 32-bit PowerShell
    }

    static StatusFn Status(uint id) {
        IntPtr p = QueryInterface(id);
        return p == IntPtr.Zero ? null : (StatusFn)Marshal.GetDelegateForFunctionPointer(p, typeof(StatusFn));
    }

    static IntPtr Zeroed(int size) {
        IntPtr b = Marshal.AllocHGlobal(size);
        for (int i = 0; i < size; i += 4) Marshal.WriteInt32(b, i, 0);
        return b;
    }

    // Core voltage in mV (the value is in microvolts at offset 40), 0 when it can't be read.
    public double MilliVolt() {
        if (!Ok || voltFn == null) return 0;
        Marshal.WriteInt32(voltBuf, 0, VoltSize | (1 << 16));
        Marshal.WriteInt32(voltBuf, 4, 0);
        if (voltFn(gpu, voltBuf) != 0) return 0;
        return (uint)Marshal.ReadInt32(voltBuf, 40) / 1000.0;
    }

    // Limiter bits (offset 16): 1 power, 2 temperature, 4 voltage, 16 no load. -1 when it can't be read.
    public int PerfLimit() {
        if (!Ok || perfFn == null) return -1;
        Marshal.WriteInt32(perfBuf, 0, PerfSize | (1 << 16));
        Marshal.WriteInt32(perfBuf, 4, 0);
        if (perfFn(gpu, perfBuf) != 0) return -1;
        return Marshal.ReadInt32(perfBuf, 16) & 0xFF;
    }
}

public sealed class SysmonProcRow {
    public int Pid; public string Name; public double Cpu; public double RamMB; public double VramMB;
}

// All processes from one NtQuerySystemInformation call (CPU time, working set, name), CPU % from the
// difference between calls. 64-bit only (x64 structure offsets).
public sealed class SysmonProcs {
    [DllImport("ntdll.dll")] static extern int NtQuerySystemInformation(int cls, IntPtr buf, int len, out int ret);
    struct Prev { public long Create, Time; }

    IntPtr buf = IntPtr.Zero;
    int bufLen = 0;
    long prevStamp = 0;
    Dictionary<int, Prev> prev = new Dictionary<int, Prev>();
    readonly int cores = Environment.ProcessorCount;
    Regex highlight;
    string highlightPattern;

    public SysmonProcRow[] Top = new SysmonProcRow[0];
    public SysmonProcRow Game;
    public static bool Supported { get { return IntPtr.Size == 8; } }

    public bool Update(Dictionary<int, double> vramBytes, int top, string highlightRegex) {
        if (!Supported) return false;
        int ret;
        for (int tries = 0; ; tries++) {
            if (buf == IntPtr.Zero) { bufLen = Math.Max(bufLen, 1 << 20); buf = Marshal.AllocHGlobal(bufLen); }
            int st = NtQuerySystemInformation(5, buf, bufLen, out ret);   // SystemProcessInformation
            if (st == unchecked((int)0xC0000004) && tries < 5) {          // STATUS_INFO_LENGTH_MISMATCH
                Marshal.FreeHGlobal(buf); buf = IntPtr.Zero;
                bufLen = Math.Max(bufLen * 2, ret + 65536);
                continue;
            }
            if (st != 0) return false;
            break;
        }
        if (highlightPattern != highlightRegex) {
            highlightPattern = highlightRegex;
            highlight = string.IsNullOrEmpty(highlightRegex) ? null : new Regex(highlightRegex, RegexOptions.IgnoreCase);
        }

        long now = Stopwatch.GetTimestamp();
        double dt = prevStamp == 0 ? 0 : (now - prevStamp) / (double)Stopwatch.Frequency;
        var cur = new Dictionary<int, Prev>(prev.Count + 32);
        var rows = new List<SysmonProcRow>(prev.Count + 32);
        int off = 0;
        while (true) {
            IntPtr p = IntPtr.Add(buf, off);
            int next = Marshal.ReadInt32(p, 0);
            long create = Marshal.ReadInt64(p, 32);
            long time = Marshal.ReadInt64(p, 40) + Marshal.ReadInt64(p, 48);   // user + kernel, 100 ns
            int pid = (int)Marshal.ReadInt64(p, 80);
            if (pid != 0) {                                                     // 0 = Idle: its time is idle time
                int nameLen = Marshal.ReadInt16(p, 56) & 0xFFFF;
                IntPtr namePtr = Marshal.ReadIntPtr(p, 64);
                string name = namePtr == IntPtr.Zero ? "" : Marshal.PtrToStringUni(namePtr, nameLen / 2);
                if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) name = name.Substring(0, name.Length - 4);
                double cpu = 0;
                Prev pv;
                if (dt > 0 && prev.TryGetValue(pid, out pv) && pv.Create == create && time >= pv.Time)
                    cpu = (time - pv.Time) / 1e7 / dt / cores * 100.0;
                cur[pid] = new Prev { Create = create, Time = time };
                double vram = 0;
                if (vramBytes != null) vramBytes.TryGetValue(pid, out vram);
                rows.Add(new SysmonProcRow {
                    Pid = pid, Name = name, Cpu = cpu,
                    RamMB = Marshal.ReadInt64(p, 144) / 1048576.0,                   // WorkingSetSize
                    VramMB = vram / 1048576.0
                });
            }
            if (next == 0) break;
            off += next;
        }
        prev = cur;
        prevStamp = now;

        Game = null;
        if (highlight != null) foreach (var r in rows) if (highlight.IsMatch(r.Name)) { Game = r; break; }
        rows.Sort((a, b) => (b.Cpu + b.VramMB / 100).CompareTo(a.Cpu + a.VramMB / 100));
        Top = rows.GetRange(0, Math.Min(top, rows.Count)).ToArray();
        return true;
    }
}
'@

$Pdh = [SysmonPdh]::new()
$cUtil      = $Pdh.Add('\Processor Information(_Total)\% Processor Utility')
$cPerf      = $Pdh.Add('\Processor Information(_Total)\% Processor Performance')
$cCoreUtil  = $Pdh.Add('\Processor Information(*)\% Processor Utility')
$cAvailMB   = $Pdh.Add('\Memory\Available MBytes')
$cCommit    = $Pdh.Add('\Memory\Committed Bytes')
$cCommitLim = $Pdh.Add('\Memory\Commit Limit')
$cDiskR     = $Pdh.Add('\PhysicalDisk(_Total)\Disk Read Bytes/sec')
$cDiskW     = $Pdh.Add('\PhysicalDisk(_Total)\Disk Write Bytes/sec')
$cCorePerf  = $Pdh.Add('\Processor Information(*)\% Processor Performance')
$cPerfLimit = $Pdh.Add('\Processor Information(_Total)\% Performance Limit')
# Per-process VRAM enumerates every GPU allocation, so it has its own query, read on the slow cadence only.
$PdhSlow = [SysmonPdh]::new()
$cVram = $PdhSlow.Add('\GPU Process Memory(*)\Dedicated Usage')

$Gpu = [SysmonGpu]::new()
$Procs = if ([SysmonProcs]::Supported) { [SysmonProcs]::new() } else { $null }

# No NVIDIA driver (AMD / Intel card, or none): load and VRAM come from the Windows GPU counters instead. The
# counters are added to the open query only in that case; they enumerate every GPU engine of every process.
$HasNvidiaSmi = $false; $cGpuEngine = -1; $cGpuMem = -1; $Adapter = $null
if (-not $Gpu.Ok) {
    $HasNvidiaSmi = [bool](Get-Command nvidia-smi -ErrorAction SilentlyContinue)
    if (-not $HasNvidiaSmi) {
        $cGpuEngine = $Pdh.Add('\GPU Engine(*)\Utilization Percentage')
        $cGpuMem = $Pdh.Add('\GPU Adapter Memory(*)\Dedicated Usage')
        # Name and dedicated memory size of the biggest display adapter, from the driver's registry key
        Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' |
            ForEach-Object {
                $p = Get-ItemProperty $_.PSPath
                $size = $p.'HardwareInformation.qwMemorySize'
                if (-not $size) { $size = $p.'HardwareInformation.MemorySize' }
                if ($size -is [byte[]]) { $size = if ($size.Length -ge 8) { [BitConverter]::ToUInt64($size, 0) } else { [BitConverter]::ToUInt32($size, 0) } }
                if ($size -and $p.DriverDesc -and (-not $Adapter -or [double]$size -gt $Adapter.Bytes)) {
                    $Adapter = @{ Name = [string]$p.DriverDesc; Bytes = [double]$size }
                }
            }
    }
}

function Get-Bar([double]$frac, [int]$width = 30) {
    if ([double]::IsNaN($frac) -or [double]::IsInfinity($frac)) { $frac = 0 }
    $n = [int][math]::Max(0, [math]::Min($width, [math]::Round($frac * $width)))
    ('#' * $n) + ('-' * ($width - $n))
}

function Get-Level([double]$frac, [double]$warn = 0.75, [double]$crit = 0.9) {
    if ($frac -ge $crit) { 'Red' } elseif ($frac -ge $warn) { 'DarkYellow' } else { 'Green' }
}

# HWiNFO shared values ("Report value in Gadget"): HKCU\Software\HWiNFO64\VSB, LabelN / ValueRawN
function Get-HwinfoTemps {
    $k = Get-ItemProperty 'HKCU:\Software\HWiNFO64\VSB'
    if (-not $k) { return $null }
    $r = @{}
    for ($i = 0; $i -lt 200; $i++) {
        $label = $k."Label$i"
        if ($null -eq $label) { break }
        $r[$label] = $k."ValueRaw$i"
    }
    $r
}

# MSI Afterburner shared memory (MAHM 2.0), readable without admin while Afterburner runs.
# Header: signature 'MAHM', version, headerSize, numEntries, entrySize. Entry: 5x char[260] names, then float data.
function Get-AfterburnerCpuTemp {
    $mmf = $null; $view = $null
    try {
        $mmf = [System.IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting('MAHMSharedMemory', [System.IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $view = $mmf.CreateViewAccessor(0, 0, [System.IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        if ($view.ReadUInt32(0) -ne 0x4D41484D) { return $null }
        $hdr = $view.ReadUInt32(8); $n = $view.ReadUInt32(12); $size = $view.ReadUInt32(16)
        $buf = [byte[]]::new(260)
        $best = $null
        for ($i = 0; $i -lt $n; $i++) {
            $off = $hdr + $i * $size
            $null = $view.ReadArray($off, $buf, 0, 260)
            $name = [Text.Encoding]::ASCII.GetString($buf).Split([char]0)[0]
            # "CPU temperature" is the package/max value; per-core entries are "CPU1 temperature" etc.
            if ($name -eq 'CPU temperature') { return [double]$view.ReadSingle($off + 1300) }
            if ($name -match '^CPU\d+ temperature$') { $best = [math]::Max([double]$best, $view.ReadSingle($off + 1300)) }
        }
        $best
    }
    catch { $null }
    finally { if ($view) { $view.Dispose() }; if ($mmf) { $mmf.Dispose() } }
}

# LibreHardwareMonitorLib in .\lib (put there by install-deps.ps1) reads the CPU sensors through the PawnIO
# driver. It needs admin; unelevated it returns empty sensors, so it is only opened when elevated. Without the
# library or the driver the try block fails quietly and the HWiNFO / Afterburner readings are used instead.
$Lhm = $null; $LhmCpu = $null; $LhmSensor = $null; $LhmBoard = $null; $LhmVcore = $null; $LhmX = $null
$LhmDll = Join-Path $PSScriptRoot 'lib\LibreHardwareMonitorLib.dll'
if ($IsAdmin -and (Test-Path -LiteralPath $LhmDll)) {
    try {
        # files unpacked from a downloaded zip carry the "from the internet" mark; .NET then refuses to load them
        Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'lib') -Filter *.dll -File | Unblock-File
        Add-Type -Path $LhmDll -ErrorAction Stop
        $Lhm = [LibreHardwareMonitor.Hardware.Computer]::new()
        $Lhm.IsCpuEnabled = $true
        $Lhm.Open()
        $LhmCpu = $Lhm.Hardware | Where-Object HardwareType -eq 'Cpu' | Select-Object -First 1
    }
    catch { $Lhm = $null; $LhmCpu = $null }

    # Vcore, the voltage the CPU really gets (what an undervolt changes), comes from the board's sensor chip. The
    # chip stays switched on only when it has a reading named like Vcore; otherwise it is closed again and costs
    # nothing. What was found goes to sysmon-sensors.txt once per start, to check the names against.
    if ($LhmCpu) {
        $dump = [System.Collections.Generic.List[string]]::new()
        $sensorLine = { param($s) '    {0,-12} {1,-32} {2}' -f $s.SensorType, $s.Name, $s.Value }
        try {
            $LhmCpu.Update()
            $dump.Add("$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $($LhmCpu.Name)")
            foreach ($s in $LhmCpu.Sensors) { if ("$($s.SensorType)" -ne 'Load') { $dump.Add((& $sensorLine $s)) } }
        }
        catch {}
        try {
            $Lhm.IsMotherboardEnabled = $true
            :board foreach ($hw in @($Lhm.Hardware | Where-Object HardwareType -eq 'Motherboard')) {
                $dump.Add("$($hw.Name)")
                foreach ($sub in $hw.SubHardware) {
                    $sub.Update()
                    $dump.Add("  $($sub.Name)")
                    foreach ($s in $sub.Sensors) { $dump.Add((& $sensorLine $s)) }
                    $v = $sub.Sensors | Where-Object { "$($_.SensorType)" -eq 'Voltage' -and $_.Name -match '^(Vcore|CPU V?core)$' } | Select-Object -First 1
                    if ($v -and -not $LhmVcore) { $LhmBoard = $sub; $LhmVcore = $v }
                }
            }
            if (-not $LhmVcore) { $Lhm.IsMotherboardEnabled = $false; $dump.Add('  no Vcore reading on the board chip: board sensors switched off again') }
        }
        catch { $LhmBoard = $null; $LhmVcore = $null; $dump.Add("  board sensors failed: $($_.Exception.Message)") }
        try { $dump | Set-Content (Join-Path $LogDir 'sysmon-sensors.txt') -Encoding UTF8 } catch {}
    }
}

function Get-LhmCpuTemp {
    if (-not $LhmCpu) { return $null }
    $LhmCpu.Update()
    if (-not $script:LhmSensor) {
        # found once; the sensor list doesn't change after the first update
        $t = $LhmCpu.Sensors | Where-Object SensorType -eq 'Temperature'
        foreach ($name in 'CPU Package', 'Core Max', 'Core (Tctl/Tdie)') {
            $s = $t | Where-Object Name -eq $name | Select-Object -First 1
            if ($s -and $null -ne $s.Value) { $script:LhmSensor = $s; break }
        }
    }
    if ($script:LhmSensor) { $v = $script:LhmSensor.Value; if ($null -ne $v) { return [double]$v } }
    $null
}

# Package power, VID, distance to TjMax and Vcore from the sensors Get-LhmCpuTemp has just updated (admin only).
# Call it after Get-CpuTemp. The sensor objects are looked up once.
function Get-LhmCpuExtras {
    if (-not $script:LhmSensor) { return $null }
    if (-not $script:LhmX) {
        $all = @($LhmCpu.Sensors)
        $volts = @($all | Where-Object { "$($_.SensorType)" -eq 'Voltage' })
        $vid = $volts | Where-Object Name -eq 'CPU Core' | Select-Object -First 1
        if (-not $vid) { $vid = $volts | Select-Object -First 1 }
        $script:LhmX = @{
            Vid  = $vid
            Watt = $all | Where-Object { "$($_.SensorType)" -eq 'Power' -and $_.Name -eq 'CPU Package' } | Select-Object -First 1
            Dist = @($all | Where-Object { "$($_.SensorType)" -eq 'Temperature' -and $_.Name -like '*Distance to TjMax' })
        }
    }
    $x = @{ Vcore = $null; Vid = $null; Watt = $null; TjDist = $null }
    if ($LhmBoard) {
        $LhmBoard.Update()
        $v = $LhmVcore.Value
        if ($null -ne $v -and $v -gt 0.3 -and $v -lt 2) { $x.Vcore = [double]$v }
    }
    if ($script:LhmX.Vid) { $v = $script:LhmX.Vid.Value; if ($null -ne $v -and $v -gt 0.3 -and $v -lt 2) { $x.Vid = [double]$v } }
    if ($script:LhmX.Watt) { $v = $script:LhmX.Watt.Value; if ($null -ne $v -and $v -gt 0) { $x.Watt = [double]$v } }
    foreach ($d in $script:LhmX.Dist) {
        $v = $d.Value
        if ($null -ne $v -and ($null -eq $x.TjDist -or $v -lt $x.TjDist)) { $x.TjDist = [double]$v }
    }
    $x
}

# Hardware error events in the System log, the trail an unstable undervolt leaves:
#   WHEA-Logger (warning or worse): corrected or fatal CPU / memory / PCIe errors, the first sign of a CPU undervolt
#   that is too low. Each event counts.
#   nvlddmkm errors and Display 4101 ("display driver stopped responding"): GPU faults and driver resets. One crash
#   logs a burst of them, so events less than 10 s apart count as one.
# Read once for the last 30 days, then only what is newer, every 30 s. No admin needed.
$BootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
if (-not $BootTime) { $BootTime = Get-Date }
$Evt = @{
    Read = $false; Since = (Get-Date).AddDays(-30); Next = [datetime]::MinValue; Text = $null; Bad = $false
    Whea = [System.Collections.Generic.List[datetime]]::new(); Gpu = [System.Collections.Generic.List[datetime]]::new()
}
function Update-HardwareErrors {
    if ((Get-Date) -lt $Evt.Next) { return }
    $Evt.Next = (Get-Date).AddSeconds(30)
    $rd = $null
    try {
        $prev = $Evt.Since
        $xpath = "*[System[((Provider[@Name='Microsoft-Windows-WHEA-Logger'] and (Level=1 or Level=2 or Level=3)) or " +
            "(Provider[@Name='nvlddmkm'] and (Level=1 or Level=2)) or (Provider[@Name='Display'] and EventID=4101)) and " +
            "TimeCreated[@SystemTime>'$($prev.ToUniversalTime().ToString('o'))']]]"
        $q = [System.Diagnostics.Eventing.Reader.EventLogQuery]::new('System', [System.Diagnostics.Eventing.Reader.PathType]::LogName, $xpath)
        $rd = [System.Diagnostics.Eventing.Reader.EventLogReader]::new($q)
        while ($e = $rd.ReadEvent()) {
            $t = $e.TimeCreated
            # the time filter can round, so an event already counted is skipped here
            if ($t -and $t -gt $prev) {
                if ($e.ProviderName -eq 'Microsoft-Windows-WHEA-Logger') { $Evt.Whea.Add($t) } else { $Evt.Gpu.Add($t) }
                if ($t -gt $Evt.Since) { $Evt.Since = $t }
            }
            $e.Dispose()
        }
        $Evt.Read = $true
    }
    catch {}
    finally { if ($rd) { $rd.Dispose() } }
    if (-not $Evt.Read) { return }

    $whea = 0
    foreach ($t in $Evt.Whea) { if ($t -ge $BootTime) { $whea++ } }
    $gpu = 0; $last = [datetime]::MinValue
    foreach ($t in $Evt.Gpu) {
        if ($t -ge $BootTime -and ($t - $last).TotalSeconds -gt 10) { $gpu++ }
        $last = $t
    }
    $stamp = { param([datetime]$t) if ($t.Date -eq (Get-Date).Date) { $t.ToString('HH:mm') } else { $t.ToString('MM-dd HH:mm') } }
    $parts = @("CPU WHEA $whea", "GPU driver $gpu", "since boot $(& $stamp $BootTime)")
    if ($Evt.Whea.Count) { $t = $Evt.Whea[$Evt.Whea.Count - 1]; $parts += "last WHEA $(& $stamp $t)" }
    if ($Evt.Gpu.Count) { $t = $Evt.Gpu[$Evt.Gpu.Count - 1]; $parts += "last GPU error $(& $stamp $t)" }
    $Evt.Text = $parts
    $Evt.Bad = ($whea + $gpu) -gt 0
}

function Get-CpuTemp {
    $lt = Get-LhmCpuTemp
    if ($null -ne $lt) { return $lt }
    $hw = Get-HwinfoTemps
    if ($hw) {
        foreach ($name in 'CPU Package', 'Core Max', 'CPU (Tctl/Tdie)', 'CPU') {
            $key = $hw.Keys | Where-Object { $_ -like "$name*" } | Select-Object -First 1
            if ($key) { return [double]($hw[$key] -replace ',', '.') }
        }
    }
    Get-AfterburnerCpuTemp
}

function Get-GpuInfo {
    if ($Gpu.Ok) {
        if (-not $Gpu.Update()) { return $null }
        return [pscustomobject]@{
            Name = ($Gpu.Name -replace 'NVIDIA |GeForce ', ''); Used = $Gpu.UsedMiB; Total = $Gpu.TotalMiB
            Util = $Gpu.Util; Temp = $Gpu.Temp; Power = $Gpu.Power; PowerLimit = $Gpu.PowerLimit
            Clock = $Gpu.Clock; Fan = $Gpu.Fan
            MilliVolt = $Gpu.MilliVolt; MemClock = $Gpu.MemClock; FanRpm = $Gpu.FanRpm; Limit = $Gpu.Limit
        }
    }
    if (-not $HasNvidiaSmi) {
        # AMD / Intel: 3D engine load and dedicated memory per adapter. The adapter using the most VRAM is shown.
        # Fields Windows has no reading for stay $null and are left out of the display.
        if (-not $Adapter) { return $null }
        $mem = $Pdh.SumByLuid($cGpuMem, $null)
        if (-not $mem.Count) { return $null }
        $luid = ($mem.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1).Key
        $util = $Pdh.SumByLuid($cGpuEngine, 'engtype_3D$')
        $load = 0.0
        if ($util.ContainsKey($luid)) { $load = [math]::Min(100.0, [double]$util[$luid]) }
        return [pscustomobject]@{
            Name = ($Adapter.Name -replace 'NVIDIA |GeForce |AMD |\(R\)|\(TM\)', '' -replace '\s+', ' ').Trim()
            Used = $mem[$luid] / 1MB; Total = $Adapter.Bytes / 1MB
            Util = $load; Temp = $null; Power = $null; PowerLimit = $null; Clock = $null; Fan = $null
            MilliVolt = 0; MemClock = 0; FanRpm = ''; Limit = ''
        }
    }
    # NVIDIA driver present but NVML couldn't be loaded: one nvidia-smi run per refresh (the old, heavier way)
    $line = & nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu,temperature.gpu,power.draw,power.limit,clocks.gr,fan.speed --format=csv,noheader,nounits 2>$null |
        Select-Object -First 1
    if (-not $line) { return $null }
    $f = $line -split ',\s*'
    if ($f.Count -lt 9) { return $null }
    $num = { param($x) $d = 0.0; $null = [double]::TryParse($x, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d); $d }
    $total = & $num $f[2]
    if ($total -le 0) { return $null }
    [pscustomobject]@{
        Name = ($f[0] -replace 'NVIDIA |GeForce ', ''); Used = (& $num $f[1]); Total = $total
        Util = (& $num $f[3]); Temp = (& $num $f[4]); Power = (& $num $f[5]); PowerLimit = (& $num $f[6])
        Clock = $f[7]; Fan = $f[8]
        MilliVolt = 0; MemClock = 0; FanRpm = ''; Limit = ''
    }
}

# Fallback for a 32-bit PowerShell only (SysmonProcs reads x64 structures): Get-Process, as before.
$prevCpu = @{}
function Get-ProcsFallback($vramByPid) {
    $now = Get-Date
    $seen = @{}
    $list = Get-Process | ForEach-Object {
        $key = $_.Id
        $t = $_.TotalProcessorTime
        $cpuPct = 0
        if ($null -ne $t -and $prevCpu.ContainsKey($key) -and $null -ne $prevCpu[$key].Cpu) {
            $dt = ($now - $prevCpu[$key].T).TotalSeconds
            if ($dt -gt 0) { $cpuPct = ($t - $prevCpu[$key].Cpu).TotalSeconds / $dt / [Environment]::ProcessorCount * 100 }
        }
        $seen[$key] = @{ T = $now; Cpu = $t }
        [pscustomobject]@{ Pid = $key; Name = $_.ProcessName; Cpu = $cpuPct; RamMB = $_.WorkingSet64 / 1MB; VramMB = $vramByPid[$key] / 1MB }
    }
    $script:prevCpu = $seen
    @{
        Top = $list | Sort-Object { $_.Cpu + $_.VramMB / 100 } -Descending | Select-Object -First $Top
        Game = $list | Where-Object Name -match $HighlightRx | Select-Object -First 1
    }
}

$peak = @{ Cpu = 0.0; Ram = 0.0; Gpu = 0.0; Vram = 0.0; CpuT = 0.0; GpuT = 0.0; CpuV = 0.0; CpuW = 0.0; GpuV = 0.0; GpuW = 0.0; GpuMhz = 0.0 }
$slowEvery = [math]::Max(1, [int][math]::Round($SlowInterval / $Interval))
$tick = 0
$slowCache = @{ CpuT = $null; CpuX = $null; Procs = @(); Game = $null }

function Get-Snapshot {
    $script:tick++
    $null = $Pdh.Collect()
    # 100.0, not 100: an int first argument made [math]::Min pick the Int32 overload and throw on a NaN sample
    $cpu = [math]::Min(100.0, $Pdh.Get($cUtil))
    $mhz = [math]::Round($BaseMHz * $Pdh.Get($cPerf) / 100)
    $coreMax = [math]::Min(100.0, $Pdh.MaxOfInstances($cCoreUtil, '^\d+,\d+$'))
    # a NaN sample (first read, counter hiccup) would otherwise stick in the peak forever
    if ([double]::IsNaN($cpu)) { $cpu = 0.0 }
    if ([double]::IsNaN($coreMax)) { $coreMax = 0.0 }
    # clock of the fastest core, and how far Windows / the firmware is holding the CPU back (100 = not at all)
    $coreMhz = $BaseMHz * $Pdh.MaxOfInstances($cCorePerf, '^\d+,\d+$') / 100
    if ([double]::IsNaN($coreMhz)) { $coreMhz = 0.0 }
    $perfLimit = $Pdh.Get($cPerfLimit)
    if ([double]::IsNaN($perfLimit)) { $perfLimit = 100.0 }
    $ramUsed = $RamTotalMB - $Pdh.Get($cAvailMB)
    $commit = $Pdh.Get($cCommit) / 1GB
    $commitLimit = $Pdh.Get($cCommitLim) / 1GB
    $diskR = $Pdh.Get($cDiskR) / 1MB
    $diskW = $Pdh.Get($cDiskW) / 1MB

    $g = Get-GpuInfo

    # Temperature, processes and per-process VRAM: the first two samples (they prime the CPU deltas), then every
    # -SlowInterval seconds. The bars above stay on the fast cadence.
    if ($Once -or $script:tick -le 2 -or ($script:tick % $slowEvery) -eq 0) {
        $null = $PdhSlow.Collect()
        $maxVram = if ($g -and $g.Total -gt 0) { $g.Total * 1MB } else { 0 }
        $vramByPid = $PdhSlow.SumByPid($cVram, $maxVram)
        $slowCache.CpuT = Get-CpuTemp
        # the extras never cost a frame: a failure just leaves their line out
        try { $slowCache.CpuX = Get-LhmCpuExtras } catch { $slowCache.CpuX = $null }
        try { Update-HardwareErrors } catch {}
        if ($Procs -and $Procs.Update($vramByPid, $Top, $Highlight)) {
            $slowCache.Procs = $Procs.Top; $slowCache.Game = $Procs.Game
        }
        elseif (-not $Procs) {
            $fb = Get-ProcsFallback $vramByPid
            $slowCache.Procs = $fb.Top; $slowCache.Game = $fb.Game
        }
    }
    $cpuT = $slowCache.CpuT

    $peak.Cpu = [math]::Max($peak.Cpu, $cpu); $peak.Ram = [math]::Max($peak.Ram, $ramUsed)
    if ($cpuT) { $peak.CpuT = [math]::Max($peak.CpuT, $cpuT) }
    $cpuX = $slowCache.CpuX
    if ($cpuX) {
        # the voltage peak follows Vcore when the board has it, else the VID
        $v = if ($null -ne $cpuX.Vcore) { $cpuX.Vcore } else { $cpuX.Vid }
        if ($null -ne $v) { $peak.CpuV = [math]::Max($peak.CpuV, $v) }
        if ($null -ne $cpuX.Watt) { $peak.CpuW = [math]::Max($peak.CpuW, $cpuX.Watt) }
    }
    if ($g) {
        $peak.Gpu = [math]::Max($peak.Gpu, $g.Util); $peak.Vram = [math]::Max($peak.Vram, $g.Used)
        # temperature, power and clock are $null on an AMD / Intel card
        if ($null -ne $g.Temp) { $peak.GpuT = [math]::Max($peak.GpuT, [double]$g.Temp) }
        $peak.GpuV = [math]::Max($peak.GpuV, [double]$g.MilliVolt)
        if ($null -ne $g.Power) { $peak.GpuW = [math]::Max($peak.GpuW, [double]$g.Power) }
        if ($null -ne $g.Clock) { $peak.GpuMhz = [math]::Max($peak.GpuMhz, [double]$g.Clock) }
    }

    [pscustomobject]@{
        Cpu = $cpu; Mhz = $mhz; CoreMax = $coreMax; CpuT = $cpuT; CoreMhz = $coreMhz; PerfLimit = $perfLimit; CpuX = $cpuX
        RamUsed = $ramUsed; Commit = $commit; CommitLimit = $commitLimit
        DiskR = $diskR; DiskW = $diskW; Gpu = $g
        Procs = $slowCache.Procs
        Game = $slowCache.Game
    }
}

# $first, then each of $parts on the same line while it fits in $w, wrapping the rest onto indented lines
function Join-Wrapped([string]$first, [string[]]$parts, [int]$w, [string]$sep = '  ') {
    $line = $first
    foreach ($part in $parts) {
        if (($line.Length + $sep.Length + $part.Length) -le $w) { $line += $sep + $part }
        else { $line; $line = '     ' + $part.Trim() }
    }
    $line
}

# One bar with its readings, as a hashtable for Format-Meter. Pieces of $details are what may wrap onto their own lines.
function New-Meter([string]$label, [double]$frac, $col, [string]$value, [string[]]$details, [string]$sep = '  ') {
    @{ Label = $label; Frac = $frac; Col = $col; Value = $value; Details = $details; Sep = $sep }
}

# All bars share one width so they line up. It is 30 when the window allows, then shrinks to keep each meter on one
# line (12 at least), then to keep each value beside its bar with the details wrapped (10 at least); below that the
# bar gets the whole row and the value wraps too.
function Get-BarWidth($meters, [int]$w) {
    $bar = $w - 8 - ($meters | ForEach-Object { (@($_.Value) + $_.Details -join $_.Sep).Length } | Measure-Object -Maximum).Maximum
    if ($bar -lt 12) { $bar = $w - 8 - ($meters | ForEach-Object { $_.Value.Length } | Measure-Object -Maximum).Maximum }
    if ($bar -lt 10) { $bar = $w - 7 }
    [math]::Min(30, $bar)
}

function Format-Meter($m, [int]$bar, [int]$w) {
    $head = '{0,-4} [{1}]' -f $m.Label, (Get-Bar $m.Frac $bar)
    if ($head.Length + 1 + $m.Value.Length -le $w) { Join-Wrapped "$head $($m.Value)" $m.Details $w $m.Sep }
    else { Join-Wrapped $head (@($m.Value) + $m.Details) $w $m.Sep }
}

function Format-Snapshot($s, [int]$w) {
    # returns @(text, color, priority) triples; priority > 0 marks lines that can go when the window is too short
    $L = [System.Collections.Generic.List[object]]::new()
    $add = { param($t, $col = 'Gray', $prio = 0) $L.Add(@($t, $col, $(if ($t) { $prio } else { 3 }))) }
    $addAll = { param($lines, $col = 'Gray') foreach ($t in $lines) { & $add $t $col } }
    $addMeter = { param($m) & $addAll (Format-Meter $m $barW $w) $m.Col }
    # the undervolt readings under a CPU / GPU name: indented like the name, wrapped when the window is narrow
    $addDetail = {
        param([string[]]$parts, $col = 'Gray')
        if ($parts) { foreach ($t in (Join-Wrapped ('     ' + $parts[0]) @($parts | Select-Object -Skip 1) $w '   ')) { & $add $t $col 4 } }
    }

    $time = Get-Date -Format 'HH:mm:ss'
    $title = "System monitor   $time   peaks since start in [ ]", "System monitor   $time   [ ] = peak", "System monitor   $time", "Sysmon  $time" |
        Where-Object Length -le $w | Select-Object -First 1
    & $add $title 'DarkGray'
    & $add ''
    $g = $s.Gpu
    $rf = $s.RamUsed / $RamTotalMB
    $tTxt = if ($null -ne $s.CpuT) { '{0,3:N0} C [{1:N0}]' -f $s.CpuT, $peak.CpuT } elseif ($IsAdmin) { 'temp: n/a' } else { 'temp: run as admin' }
    $mCpu = New-Meter 'CPU' ($s.Cpu / 100) (Get-Level ($s.Cpu / 100) 0.7 0.9) ('{0,3:N0}% [{1,3:N0}]' -f $s.Cpu, $peak.Cpu) @(('max core {0,3:N0}%' -f $s.CoreMax), ('{0,4} MHz' -f $s.Mhz), $tTxt)
    $mRam = New-Meter 'RAM' $rf (Get-Level $rf 0.8 0.92) ('{0,5:N1} / {1:N0} GB [{2:N1}]' -f ($s.RamUsed / 1024), ($RamTotalMB / 1024), ($peak.Ram / 1024)) @('commit {0:N1} / {1:N0} GB' -f $s.Commit, $s.CommitLimit)
    $meters = @($mCpu, $mRam)
    if ($g) {
        $vf = $g.Used / $g.Total
        # an AMD / Intel card has no clock, temperature, power or fan reading: those pieces are left out, and the
        # bar is colored by load instead of temperature
        $gDetails = @(
            if ($null -ne $g.Clock) { '{0,4} MHz' -f $g.Clock }
            if ($null -ne $g.Temp) { '{0,3:N0} C [{1:N0}]' -f $g.Temp, $peak.GpuT }
            if ($null -ne $g.Power) { '{0,5:N0} / {1:N0} W' -f $g.Power, $g.PowerLimit }
            if ($null -ne $g.Fan -and "$($g.Fan)" -ne '') { "fan $($g.Fan)%" }
        )
        $gLevel = if ($null -ne $g.Temp) { Get-Level ($g.Temp / 100) 0.75 0.83 } else { Get-Level ($g.Util / 100) 0.9 0.98 }
        $mGpu = New-Meter 'GPU' ($g.Util / 100) $gLevel ('{0,3:N0}% [{1,3:N0}]' -f $g.Util, $peak.Gpu) $gDetails
        $mVram = New-Meter 'VRAM' $vf (Get-Level $vf) ('{0,5:N0} / {1:N0} MiB' -f $g.Used, $g.Total) @(('({0:P0})' -f $vf), ('[{0:N0}]' -f $peak.Vram)) ' '
        $meters += $mGpu, $mVram
    }
    $barW = Get-BarWidth $meters $w
    & $addMeter $mCpu
    & $add ("     $CpuName") 'DarkGray' 2
    $cd = @()
    $x = $s.CpuX
    if ($x) {
        if ($null -ne $x.Vcore) { $cd += 'Vcore {0:N3} V [{1:N3}]' -f $x.Vcore, $peak.CpuV }
        if ($null -ne $x.Vid -and $null -ne $x.Vcore) { $cd += 'VID {0:N3} V' -f $x.Vid }
        elseif ($null -ne $x.Vid) { $cd += 'VID {0:N3} V [{1:N3}]' -f $x.Vid, $peak.CpuV }
        if ($null -ne $x.Watt) { $cd += '{0,3:N0} W [{1:N0}]' -f $x.Watt, $peak.CpuW }
        if ($null -ne $x.TjDist) { $cd += '{0,2:N0} C to TjMax' -f $x.TjDist }
    }
    if ($s.CoreMhz -gt 0) { $cd += 'fastest core {0,4:0} MHz' -f $s.CoreMhz }
    if ($s.PerfLimit -lt 99.5) { $cd += 'throttled to {0:N0}%' -f $s.PerfLimit }
    & $addDetail $cd
    & $addMeter $mRam
    & $addAll (Join-Wrapped ('DISK read {0,7:N1} MB/s' -f $s.DiskR) @('write {0,7:N1} MB/s' -f $s.DiskW) $w '   ')
    & $add ''
    if ($g) {
        & $addMeter $mGpu
        & $add ("     $($g.Name)") 'DarkGray' 2
        $gd = @()
        if ($g.MilliVolt -gt 0) { $gd += '{0:N3} V [{1:N3}]' -f ($g.MilliVolt / 1000), ($peak.GpuV / 1000) }
        if ($peak.GpuMhz -gt 0 -or $peak.GpuW -gt 0) { $gd += 'peak {0,4:0} MHz / {1,3:0} W' -f $peak.GpuMhz, $peak.GpuW }
        if ($g.MemClock) { $gd += 'mem {0} MHz' -f $g.MemClock }
        if ($g.Limit) { $gd += "limiter: $($g.Limit)" }
        if ($g.FanRpm) { $gd += "fan $($g.FanRpm) rpm" }
        & $addDetail $gd
        & $addMeter $mVram
    }
    else { & $add 'GPU  no readings (no NVIDIA driver and no Windows GPU counters)' 'DarkYellow' }
    & $add ''
    if ($Evt.Text) {
        foreach ($t in (Join-Wrapped "ERR  $($Evt.Text[0])" @($Evt.Text | Select-Object -Skip 1) $w '   ')) {
            & $add $t $(if ($Evt.Bad) { 'Red' } else { 'Green' }) 4
        }
        & $add ''
    }
    if ($s.Game) {
        & $addAll (Join-Wrapped ('GAME {0} (pid {1})' -f $s.Game.Name, $s.Game.Pid) @(('CPU {0,5:N1}%' -f $s.Game.Cpu), ('RAM {0,6:N0} MB' -f $s.Game.RamMB), ('VRAM {0,6:N0} MiB' -f $s.Game.VramMB)) $w '   ') 'Yellow'
        & $add ''
    }
    # the columns go in the order PID, VRAM, RAM as the window narrows; the name gets what is left, 26 at most
    $showPid = $w -ge 53; $showVram = $w -ge 40; $showRam = $w -ge 30
    $nameW = [math]::Min(26, $w - 8 - $(if ($showPid) { 9 }) - $(if ($showRam) { 10 }) - $(if ($showVram) { 10 }))
    $row = {
        param($id, $name, $cpu, $ram, $vram)
        $(if ($showPid) { '{0,7}  ' -f $id }) + "$name".PadRight($nameW).Substring(0, $nameW) + (' {0,7}' -f $cpu) +
            $(if ($showRam) { ' {0,9}' -f $ram }) + $(if ($showVram) { ' {0,9}' -f $vram })
    }
    & $add (& $row 'PID' 'Top processes' 'CPU %' 'RAM MB' 'VRAM MiB') 'DarkGray'
    foreach ($p in $s.Procs) {
        $col = if ($p.Name -match $HighlightRx) { 'Yellow' } else { 'Gray' }
        & $add (& $row $p.Pid $p.Name ('{0:N1}' -f $p.Cpu) ('{0:N0}' -f $p.RamMB) ('{0:N0}' -f $p.VramMB)) $col 1
    }
    $L
}

# Cuts the lines down to $max: blank lines first, then the CPU/GPU names, then the undervolt and ERR lines, then
# processes from the bottom
function Limit-Lines($lines, [int]$max) {
    $kept = [System.Collections.Generic.List[object]]::new($lines)
    foreach ($prio in 3, 2, 4, 1) {
        for ($i = $kept.Count - 1; $i -ge 0 -and $kept.Count -gt $max; $i--) {
            if ($kept[$i][2] -eq $prio) { $kept.RemoveAt($i) }
        }
    }
    $kept | Select-Object -First $max
}

# Console colors as ANSI codes, so a whole frame goes out in one write (cheaper locally and over SSH).
$Ansi = @{
    Black = 30; DarkRed = 31; DarkGreen = 32; DarkYellow = 33; DarkBlue = 34; DarkMagenta = 35; DarkCyan = 36; Gray = 37
    DarkGray = 90; Red = 91; Green = 92; Yellow = 93; Blue = 94; Magenta = 95; Cyan = 96; White = 97
}
$Esc = [char]27

# Draws a sample to fit the window. Every row is positioned, so nothing can scroll, and rows below the text are blanked.
$frameW = 0; $frameH = 0
function Show-Frame($s) {
    $w = [math]::Max(20, [Console]::WindowWidth - 1)
    $h = [math]::Max(2, [Console]::WindowHeight)
    if ($w -ne $frameW -or $h -ne $frameH) { Clear-Host; $script:frameW = $w; $script:frameH = $h }
    $lines = @(Limit-Lines (Format-Snapshot $s $w) ($h - 1))
    $footer = [math]::Min($lines.Count + 1, $h - 1)
    $sb = [System.Text.StringBuilder]::new(($w + 12) * $h)
    for ($y = 0; $y -lt $h; $y++) {
        $text = ''; $col = 'Gray'
        if ($y -lt $lines.Count) { $text = [string]$lines[$y][0]; $col = $lines[$y][1] }
        elseif ($y -eq $footer) { $text = 'Ctrl+C to quit'; $col = 'DarkGray' }
        $code = $Ansi["$col"]; if (-not $code) { $code = 37 }
        $null = $sb.Append("$Esc[$($y + 1);1H$Esc[$($code)m").Append($text.PadRight($w).Substring(0, $w))
    }
    $null = $sb.Append("$Esc[0m")
    [Console]::Out.Write($sb.ToString())
    [Console]::Out.Flush()
}

function Close-Sources {
    if ($Lhm) { $Lhm.Close() }
    $Gpu.Close()
    $Pdh.Dispose(); $PdhSlow.Dispose()
}

# first sample primes the rate counters and the per-process CPU deltas
$null = Get-Snapshot
Start-Sleep -Milliseconds 500

if ($Once) {
    try { Format-Snapshot (Get-Snapshot) $Width | ForEach-Object { $_[0] } }
    finally { Close-Sources }
    return
}

$logFile = $null
if ($Log) {
    $logHeader = 'time,cpu_pct,cpu_core_max,cpu_mhz,cpu_temp,ram_used_mb,commit_gb,disk_read_mbs,gpu_pct,gpu_temp,gpu_w,vram_mib,game_cpu,game_ram_mb,game_vram_mib,gpu_mhz,gpu_mv,gpu_limiter,cpu_vcore,cpu_vid,cpu_w,cpu_core_mhz'
    $logFile = Join-Path $LogDir ("sysmon-log-{0}.csv" -f (Get-Date -Format 'yyyy-MM-dd'))
    # a file from the same day with the older, shorter header is left alone
    if ((Test-Path $logFile) -and (Get-Content $logFile -TotalCount 1) -ne $logHeader) { $logFile = $logFile -replace '\.csv$', '-uv.csv' }
    if (-not (Test-Path $logFile)) { $logHeader | Out-File $logFile -Encoding utf8 }
}

$Host.UI.RawUI.WindowTitle = 'System monitor'
[SysmonConsole]::EnableVirtualTerminal()
[SysmonConsole]::DisableQuickEdit()
try { [Console]::CursorVisible = $false } catch {}
$errFile = Join-Path $LogDir 'sysmon-errors.log'
try {
    while ($true) {
        $t0 = Get-Date
        # one bad sample is logged and the loop carries on
        try {
            $s = Get-Snapshot
            Show-Frame $s

            if ($logFile) {
                $g = $s.Gpu
                # no thousands separators in any format: a comma in a value would shift the columns
                '{0},{1:0.0},{2:0.0},{3},{4:0.#},{5:0},{6:0.00},{7:0.0},{8},{9},{10:0.0},{11:0},{12:0.0},{13:0},{14:0},{15},{16:0},{17},{18:0.000},{19:0.000},{20:0.0},{21:0}' -f (Get-Date -Format 'HH:mm:ss'),
                    $s.Cpu, $s.CoreMax, $s.Mhz, $s.CpuT, $s.RamUsed, $s.Commit, $s.DiskR, $g.Util, $g.Temp, $g.Power, $g.Used,
                    $s.Game.Cpu, $s.Game.RamMB, $s.Game.VramMB, $g.Clock, $g.MilliVolt, $g.Limit, $s.CpuX.Vcore, $s.CpuX.Vid,
                    $s.CpuX.Watt, $s.CoreMhz | Add-Content $logFile
            }
        }
        catch {
            '{0}  line {1}: {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $_.InvocationInfo.ScriptLineNumber, $_.Exception.Message |
                Add-Content $errFile
        }

        # a resize redraws the last sample right away instead of waiting for the next one
        while (($left = $Interval - ((Get-Date) - $t0).TotalSeconds) -gt 0) {
            Start-Sleep -Milliseconds ([int][math]::Min(250, [math]::Ceiling($left * 1000)))
            if ([math]::Max(20, [Console]::WindowWidth - 1) -ne $frameW -or [math]::Max(2, [Console]::WindowHeight) -ne $frameH) {
                try { Show-Frame $s } catch {}
            }
        }
    }
}
finally {
    try { [Console]::CursorVisible = $true } catch {}
    Close-Sources
    Write-Host ''
}
