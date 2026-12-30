<#
.SYNOPSIS
    显存管家 (VRAM Manager) v3.0
    - 直观可视化：顶部环形饼图 (Donut Chart) + macOS 风格分段显存条 + 表格行内占比条
    - 智能合并同名进程（可选展开单个 PID）
    - 后台异步采集：界面永不卡顿，刷新保持滚动位置
    - 单实例互斥锁 + 唤醒已有窗口 + 系统托盘常驻 + 一键管理员提权
    - 懒加载重启清模型：重启 MaaEnd/MAA 释放 ~2.3GB 显存并保留定时任务
#>

param(
    [switch]$SelfTest,
    [int]$WaitOldPid = 0
)

$ErrorActionPreference = 'SilentlyContinue'

if ($WaitOldPid -gt 0) {
    for ($i = 0; $i -lt 50; $i++) {
        if (-not (Get-Process -Id $WaitOldPid -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 100
    }
}

# ============================================================================
# 1. 单实例互斥锁 + 唤醒事件
# ============================================================================
$MutexName = "Local\VRAMManager_SingleInstance_v2"
$WakeEventName = "Local\VRAMManager_WakeEvent_v2"
$script:AppMutex = $null
$script:WakeEvent = $null

if (-not $SelfTest) {
    $createdNew = $false
    $script:AppMutex = New-Object System.Threading.Mutex($true, $MutexName, [ref]$createdNew)
    if (-not $createdNew) {
        try {
            $ev = [System.Threading.EventWaitHandle]::OpenExisting($WakeEventName)
            $ev.Set() | Out-Null
            $ev.Dispose()
        } catch {}
        if ($script:AppMutex) { $script:AppMutex.Dispose() }
        exit 0
    }
    $script:WakeEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, $WakeEventName)
}

# ============================================================================
# 2. 原生 C# 加速助手（DXGI 显卡枚举 + 微秒级进程路径 + 窗口前置）
# ============================================================================
$nativeCode = @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class GpuAdapterInfo {
    public string Name { get; set; }
    public uint VendorId { get; set; }
    public string LuidKey { get; set; }
    public long DedicatedMemoryMB { get; set; }
    public bool IsSoftware { get; set; }
}

public static class VramNativeHelper {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DXGI_ADAPTER_DESC1 {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string Description;
        public uint VendorId;
        public uint DeviceId;
        public uint SubSysId;
        public uint Revision;
        public UIntPtr DedicatedVideoMemory;
        public UIntPtr DedicatedSystemMemory;
        public UIntPtr SharedSystemMemory;
        public uint AdapterLuidLow;
        public int AdapterLuidHigh;
        public uint Flags;
    }

    [ComImport, Guid("29038f61-3839-4626-91fd-086879011a05"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDXGIAdapter1 {
        void SetPrivateData();
        void SetPrivateDataInterface();
        void GetPrivateData();
        void GetParent();
        void EnumOutputs();
        void GetDesc();
        void CheckInterfaceSupport();
        [PreserveSig]
        int GetDesc1(out DXGI_ADAPTER_DESC1 pDesc);
    }

    [ComImport, Guid("770aae78-f26f-4dba-a829-253c83d1b387"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDXGIFactory1 {
        void SetPrivateData();
        void SetPrivateDataInterface();
        void GetPrivateData();
        void GetParent();
        void EnumAdapters();
        void MakeWindowAssociation();
        void GetWindowAssociation();
        void CreateSwapChain();
        void CreateSoftwareAdapter();
        [PreserveSig]
        int EnumAdapters1(uint Adapter, out IDXGIAdapter1 ppAdapter);
    }

    [DllImport("dxgi.dll")]
    private static extern int CreateDXGIFactory1(ref Guid riid, out IDXGIFactory1 ppFactory);

    public static List<GpuAdapterInfo> GetAdapters() {
        var list = new List<GpuAdapterInfo>();
        Guid iid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
        IDXGIFactory1 factory;
        if (CreateDXGIFactory1(ref iid, out factory) != 0 || factory == null)
            return list;

        for (uint i = 0; ; i++) {
            IDXGIAdapter1 adapter;
            int hr = factory.EnumAdapters1(i, out adapter);
            if (hr != 0 || adapter == null) break;
            try {
                DXGI_ADAPTER_DESC1 desc;
                if (adapter.GetDesc1(out desc) == 0) {
                    string highHex = ((uint)desc.AdapterLuidHigh).ToString("X8");
                    string lowHex = desc.AdapterLuidLow.ToString("X8");
                    list.Add(new GpuAdapterInfo {
                        Name = desc.Description.Trim(),
                        VendorId = desc.VendorId,
                        LuidKey = string.Format("luid_0x{0}_0x{1}_phys_0", highHex, lowHex).ToLowerInvariant(),
                        DedicatedMemoryMB = (long)((ulong)desc.DedicatedVideoMemory / (1024UL * 1024UL)),
                        IsSoftware = (desc.Flags & 2) != 0
                    });
                }
            } finally {
                Marshal.ReleaseComObject(adapter);
            }
        }
        Marshal.ReleaseComObject(factory);
        return list;
    }

    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageName(IntPtr hProcess, int dwFlags, StringBuilder lpExeName, ref int lpdwSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    public static string GetProcessPathFast(int pid) {
        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return "";
        try {
            var sb = new StringBuilder(1024);
            int size = sb.Capacity;
            if (QueryFullProcessImageName(h, 0, sb, ref size)) {
                return sb.ToString();
            }
            return "";
        } finally {
            CloseHandle(h);
        }
    }

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@

if (-not ("VramNativeHelper" -as [type])) {
    Add-Type -TypeDefinition $nativeCode -Language CSharp
}

# ============================================================================
# 3. 全局常量与 GPU 信息初始化
# ============================================================================
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$RegGpuPrefsPath = "HKCU:\Software\Microsoft\DirectX\UserGpuPreferences"
$EndfieldPsoCache = Join-Path $env:USERPROFILE "AppData\LocalLow\Hypergryph\Endfield\vulkan_pso_cache.bin"
$ScriptFilePath = $MyInvocation.MyCommand.Path

$ProtectedProcesses = @(
    "dwm", "csrss", "winlogon", "wininit", "lsass", "services", "smss",
    "svchost", "explorer", "System", "Registry", "Idle", "sihost",
    "StartMenuExperienceHost", "ShellExperienceHost", "TextInputHost", "SearchHost"
)

# 仅包含 100% 安全的 2D 常驻软件（严禁加入壁纸软件、游戏、MaaEnd）
$RecommendedOffloadProcessNames = @(
    "msedge", "chrome", "QQ", "QQEX", "Weixin", "WeChat", "WeChatAppEx",
    "cloudmusic", "Antigravity", "Gemini", "Code", "FlClash", "steamwebhelper", "promecefpluginhost"
)

$allAdapters = [VramNativeHelper]::GetAdapters() | Where-Object { -not $_.IsSoftware }
$DGpuAdapter = $allAdapters | Where-Object { $_.VendorId -eq 0x10DE } | Sort-Object DedicatedMemoryMB -Descending | Select-Object -First 1
if (-not $DGpuAdapter) {
    $DGpuAdapter = $allAdapters | Sort-Object DedicatedMemoryMB -Descending | Select-Object -First 1
}
$IGpuAdapter = $allAdapters | Where-Object { $_.LuidKey -ne $DGpuAdapter.LuidKey } | Select-Object -First 1

$DGpuLuid  = if ($DGpuAdapter) { $DGpuAdapter.LuidKey } else { "" }
$DGpuName  = if ($DGpuAdapter) { $DGpuAdapter.Name } else { "NVIDIA GPU" }
$DGpuMemMB = if ($DGpuAdapter) { [int]$DGpuAdapter.DedicatedMemoryMB } else { 8192 }
$IGpuLuid  = if ($IGpuAdapter) { $IGpuAdapter.LuidKey } else { "" }
$IGpuName  = if ($IGpuAdapter) { $IGpuAdapter.Name } else { "未检测到核显" }

# ============================================================================
# 4. 后台异步采集脚本块
# ============================================================================
$CollectorScriptBlock = {
    param($dLuid, $iLuid, $dName, $iName, $defaultTotalMB, $regPath, $protectedList, $offloadList)
    $ErrorActionPreference = 'SilentlyContinue'

    $nvUsed = 0; $nvFree = 0; $nvTotal = $defaultTotalMB; $nvUtil = 0
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "nvidia-smi"
        $psi.Arguments = "--query-gpu=memory.used,memory.free,memory.total,utilization.gpu --format=csv,noheader,nounits"
        $psi.RedirectStandardOutput = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $out = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit(2000) | Out-Null
        if ($out) {
            $firstLine = ($out -split "`r?`n" | Where-Object { $_.Trim() -ne "" } | Select-Object -First 1)
            $parts = $firstLine -split ','
            if ($parts.Count -ge 4) {
                $nvUsed  = [int]($parts[0].Trim())
                $nvFree  = [int]($parts[1].Trim())
                $nvTotal = [int]($parts[2].Trim())
                $nvUtil  = [int]($parts[3].Trim())
            }
        }
    } catch {}

    $prefMap = @{}
    if (Test-Path $regPath) {
        $item = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
        if ($item) {
            foreach ($prop in $item.PSObject.Properties) {
                if ($prop.Name -notmatch '^PS' -and $prop.Name -ne 'DirectXUserGlobalSettings') {
                    $val = [string]$prop.Value
                    if ($val -match 'GpuPreference=(\d+)') {
                        $prefMap[$prop.Name.ToLowerInvariant()] = [int]$matches[1]
                    }
                }
            }
        }
    }

    $procNames = @{}
    foreach ($p in [System.Diagnostics.Process]::GetProcesses()) {
        $procNames[$p.Id] = $p.ProcessName
    }

    $samples = (Get-Counter '\GPU Process Memory(*)\Local Usage' -ErrorAction SilentlyContinue).CounterSamples
    $dgpuRows = New-Object System.Collections.ArrayList
    $igpuUsedMB = 0.0

    foreach ($s in $samples) {
        if ($s.CookedValue -lt 1048576) { continue }
        if ($s.InstanceName -match 'pid_(\d+)_(luid_0x[0-9a-fA-F]+_0x[0-9a-fA-F]+_phys_\d+)') {
            $procId = [int]$matches[1]
            $luid = $matches[2].ToLowerInvariant()
            $mb = [math]::Round($s.CookedValue / 1MB, 1)

            if ($iLuid -and $luid -eq $iLuid) {
                $igpuUsedMB += $mb
            }
            if ($dLuid -and $luid -eq $dLuid) {
                $pName = if ($procNames.ContainsKey($procId)) { $procNames[$procId] } else { "System/Elevated($procId)" }
                $pPath = [VramNativeHelper]::GetProcessPathFast($procId)
                $prefVal = 0
                if ($pPath -and $prefMap.ContainsKey($pPath.ToLowerInvariant())) {
                    $prefVal = $prefMap[$pPath.ToLowerInvariant()]
                }
                $prefLabel = switch ($prefVal) {
                    1 { "节能 (AMD核显)" }
                    2 { "高性能 (独显)" }
                    default { "系统默认" }
                }
                $isProt = $protectedList -contains $pName
                $tag = ""
                if ($pName -in @("MaaEnd", "MAA")) { $tag = "挂机助手(可重启清模型)" }
                elseif ($pName -match "wallpaper") { $tag = "动态壁纸(保持独显)" }
                elseif ($pName -in $offloadList) {
                    $tag = if ($prefVal -eq 1) { "已设核显(重启生效)" } else { "安全可移核显" }
                }
                elseif ($isProt) { $tag = "系统核心" }
                elseif ($pName -match "Endfield") { $tag = "游戏本体" }

                $pct = if ($nvTotal -gt 0) { [math]::Round(($mb / $nvTotal) * 100, 1) } else { 0 }
                $barW = [math]::Min(110, [math]::Max(2, [math]::Round(($mb / [math]::Max(1, $nvTotal)) * 180, 0)))

                [void]$dgpuRows.Add([PSCustomObject]@{
                    PID         = $procId
                    PidDisplay  = "$procId"
                    ProcessName = $pName
                    DisplayName = $pName
                    VRAM_MB     = $mb
                    PctText     = "$pct%"
                    BarWidth    = $barW
                    GpuPref     = $prefLabel
                    GpuPrefCode = $prefVal
                    Tag         = $tag
                    Path        = $pPath
                    IsProtected = $isProt
                    Pids        = @($procId)
                })
            }
        }
    }

    $sorted = @($dgpuRows | Sort-Object VRAM_MB -Descending)
    return [PSCustomObject]@{
        DGpuName    = $dName
        IGpuName    = $iName
        UsedMB      = $nvUsed
        FreeMB      = $nvFree
        TotalMB     = $nvTotal
        GpuUtil     = $nvUtil
        IGpuUsedMB  = [math]::Round($igpuUsedMB, 1)
        Processes   = $sorted
        Timestamp   = (Get-Date -Format 'HH:mm:ss')
    }
}

function Get-UserGpuPrefMap {
    $map = @{}
    if (Test-Path $RegGpuPrefsPath) {
        $item = Get-ItemProperty -Path $RegGpuPrefsPath -ErrorAction SilentlyContinue
        if ($item) {
            foreach ($prop in $item.PSObject.Properties) {
                if ($prop.Name -notmatch '^PS' -and $prop.Name -ne 'DirectXUserGlobalSettings') {
                    $val = [string]$prop.Value
                    if ($val -match 'GpuPreference=(\d+)') {
                        $map[$prop.Name.ToLowerInvariant()] = [int]$matches[1]
                    }
                }
            }
        }
    }
    return $map
}

function Set-AppGpuPreference([string]$ExePath, [int]$Preference) {
    if ([string]::IsNullOrWhiteSpace($ExePath) -or -not (Test-Path $ExePath)) { return $false }
    if (-not (Test-Path $RegGpuPrefsPath)) { New-Item -Path $RegGpuPrefsPath -Force | Out-Null }
    $existing = ""
    try { $existing = (Get-ItemPropertyValue -Path $RegGpuPrefsPath -Name $ExePath -ErrorAction Stop) } catch { $existing = "" }

    if ($Preference -eq 0) {
        $cleaned = ($existing -replace 'GpuPreference=\d+;?', '').Trim()
        if ([string]::IsNullOrWhiteSpace($cleaned)) {
            Remove-ItemProperty -Path $RegGpuPrefsPath -Name $ExePath -ErrorAction SilentlyContinue
        } else {
            Set-ItemProperty -Path $RegGpuPrefsPath -Name $ExePath -Value $cleaned -Type String
        }
    } else {
        if ($existing -match 'GpuPreference=\d+;?') {
            $updated = $existing -replace 'GpuPreference=\d+;?', "GpuPreference=$Preference;"
        } elseif ([string]::IsNullOrWhiteSpace($existing)) {
            $updated = "GpuPreference=$Preference;"
        } else {
            if (-not $existing.EndsWith(";")) { $existing += ";" }
            $updated = "${existing}GpuPreference=$Preference;"
        }
        Set-ItemProperty -Path $RegGpuPrefsPath -Name $ExePath -Value $updated -Type String
    }
    return $true
}

if ($SelfTest) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $snap = & $CollectorScriptBlock $DGpuLuid $IGpuLuid $DGpuName $IGpuName $DGpuMemMB $RegGpuPrefsPath $ProtectedProcesses $RecommendedOffloadProcessNames
    $sw.Stop()
    Write-Output "Collected in $($sw.ElapsedMilliseconds) ms | Admin: $IsAdmin"
    Write-Output "DGPU: $($snap.DGpuName) | Used: $($snap.UsedMB) MB / $($snap.TotalMB) MB (Free: $($snap.FreeMB) MB)"
    Write-Output "IGPU: $($snap.IGpuName) | Used: $($snap.IGpuUsedMB) MB"
    $snap.Processes | Select-Object -First 10 PID, ProcessName, VRAM_MB, GpuPref, Tag | Format-Table -AutoSize
    exit 0
}

# ============================================================================
# 5. WPF 界面（环形饼图 + macOS 分段显存条 + 行内占比条 + 系统托盘）
# ============================================================================
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$adminTag = if ($IsAdmin) { " [管理员]" } else { " [普通权限]" }

[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="显存管家 (VRAM Manager) v3.0$adminTag"
        Height="740" Width="1040" MinHeight="600" MinWidth="900"
        WindowStartupLocation="CenterScreen"
        Background="#10131A" Foreground="#E6EAF0" FontFamily="Microsoft YaHei UI">
    <Window.Resources>
        <Style TargetType="Button">
            <Setter Property="Background" Value="#232836"/>
            <Setter Property="Foreground" Value="#E6EAF0"/>
            <Setter Property="BorderBrush" Value="#343C4F"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="11,6"/>
            <Setter Property="Margin" Value="0,0,7,0"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bd" Property="Background" Value="#30374A"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="bd" Property="Background" Value="#1B202C"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="bd" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid Margin="15">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- 顶部可视化显存总览卡片（左：分段显存条+核显卡；右：彩色环形饼图+图例） -->
        <Border Grid.Row="0" Background="#171B26" BorderBrush="#283042" BorderThickness="1" CornerRadius="10" Padding="14" Margin="0,0,0,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="1.45*"/>
                    <ColumnDefinition Width="14"/>
                    <ColumnDefinition Width="1.25*"/>
                </Grid.ColumnDefinitions>

                <!-- 左侧：标题 + macOS风格多彩分段条 + 核显状态 -->
                <Grid Grid.Column="0">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <DockPanel Grid.Row="0" Margin="0,0,0,8">
                        <TextBlock x:Name="TxtDGpuName" Text="正在检测独显..." FontSize="15" FontWeight="Bold" Foreground="#FFFFFF"/>
                        <TextBlock x:Name="TxtVramStatus" Text="采集中..." FontSize="13" FontWeight="SemiBold" HorizontalAlignment="Right" Foreground="#94A3B8"/>
                    </DockPanel>

                    <!-- 多彩分段显存条 -->
                    <Border Grid.Row="1" Height="22" Background="#232938" CornerRadius="6" ClipToBounds="True" BorderBrush="#30384C" BorderThickness="1">
                        <Grid x:Name="GridStackedBar"/>
                    </Border>

                    <TextBlock Grid.Row="2" x:Name="TxtVramHint" Text="悬停上方色块或右侧饼图可看各软件具体占比。" FontSize="11.5" Foreground="#94A3B8" Margin="0,8,0,10" TextWrapping="Wrap"/>

                    <!-- 核显分流卡片 -->
                    <Border Grid.Row="3" Background="#121620" BorderBrush="#242C3E" BorderThickness="1" CornerRadius="8" Padding="12,8" VerticalAlignment="Bottom">
                        <DockPanel>
                            <StackPanel>
                                <TextBlock x:Name="TxtIGpuName" Text="AMD Radeon(TM) Graphics" FontSize="12" Foreground="#94A3B8"/>
                                <TextBlock Text="安全 2D 软件分流至此，独显专供游戏与壁纸" FontSize="11" Foreground="#64748B" Margin="0,2,0,0"/>
                            </StackPanel>
                            <TextBlock x:Name="TxtIGpuUsage" Text="-- MB" FontSize="16" FontWeight="Bold" Foreground="#38BDF8" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                        </DockPanel>
                    </Border>
                </Grid>

                <!-- 右侧：环形饼图 + 彩色图例 -->
                <Border Grid.Column="2" Background="#121620" BorderBrush="#242C3E" BorderThickness="1" CornerRadius="8" Padding="12,8">
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="154"/>
                            <ColumnDefinition Width="10"/>
                            <ColumnDefinition Width="*"/>
                        </Grid.ColumnDefinitions>

                        <!-- 矢量环形图 -->
                        <Grid Grid.Column="0" Width="148" Height="148" HorizontalAlignment="Center" VerticalAlignment="Center">
                            <Canvas x:Name="CanvasDonut" Width="148" Height="148"/>
                            <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False">
                                <TextBlock x:Name="TxtDonutFree" Text="-- GB" FontSize="19" FontWeight="Bold" Foreground="#4ADE80" HorizontalAlignment="Center"/>
                                <TextBlock Text="独显剩余" FontSize="11" Foreground="#94A3B8" HorizontalAlignment="Center"/>
                                <TextBlock x:Name="TxtDonutPct" Text="已用 --%" FontSize="10.5" Foreground="#64748B" HorizontalAlignment="Center" Margin="0,2,0,0"/>
                            </StackPanel>
                        </Grid>

                        <!-- 右侧图例 -->
                        <StackPanel Grid.Column="2" x:Name="PanelLegend" VerticalAlignment="Center"/>
                    </Grid>
                </Border>
            </Grid>
        </Border>

        <!-- 快捷场景工具栏 -->
        <Border Grid.Row="1" Background="#171B26" BorderBrush="#283042" BorderThickness="1" CornerRadius="8" Padding="9" Margin="0,0,0,8">
            <DockPanel LastChildFill="False">
                <Button x:Name="BtnRestartAssistants" Content="♻️ 重启助手清模型 (保定时)" Background="#0F766E" BorderBrush="#14B8A6" ToolTip="安全重启 MaaEnd / MAA：利用懒加载清空 ~2.3GB 模型显存，定时挂机保持有效"/>
                <Button x:Name="BtnOffloadCommon" Content="⚡ 日常2D软件切核显" Background="#1D4ED8" BorderBrush="#2563EB" ToolTip="仅将安全 2D 软件(Edge/QQ/微信/网易云等)设为核显，绝不碰动态壁纸和游戏"/>
                <Button x:Name="BtnClearAssistants" Content="🛑 仅关闭助手" ToolTip="直接关闭后台的 MaaEnd / MAA"/>
                <Button x:Name="BtnClearPsoCache" Content="🧹 清终末地着色器缓存" ToolTip="删除 vulkan_pso_cache.bin，换驱动或大版本更新后变卡时用"/>
                <Button x:Name="BtnRestoreCommon" Content="↩ 还原默认"/>
                <Button x:Name="BtnElevate" Content="🛡 管理员提权" Background="#92400E" BorderBrush="#D97706" DockPanel.Dock="Right" Margin="0" ToolTip="以管理员权限重新打开，便于控制管理员运行的 MaaEnd"/>
            </DockPanel>
        </Border>

        <!-- 搜索与视图控制栏 -->
        <DockPanel Grid.Row="2" Margin="0,0,0,8">
            <TextBlock Text="筛选：" VerticalAlignment="Center" Foreground="#94A3B8" Margin="2,0,6,0" FontSize="12"/>
            <TextBox x:Name="TxtFilter" Width="185" Height="26" VerticalContentAlignment="Center" Padding="6,0"
                     Background="#171B26" Foreground="#E6EAF0" BorderBrush="#343C4F" CaretBrush="#FFFFFF" FontSize="12"/>
            <Button x:Name="BtnClearFilter" Content="✕" Padding="7,2" Margin="5,0,14,0" FontSize="11"/>
            <CheckBox x:Name="ChkGroupByApp" Content="按软件合并同名进程" IsChecked="True" Foreground="#E2E8F0" VerticalAlignment="Center" FontSize="12" ToolTip="将多个同名子进程(如 Edge/WebView2)合并成一行显示总显存，更清爽直观"/>

            <StackPanel Orientation="Horizontal" DockPanel.Dock="Right" HorizontalAlignment="Right" VerticalAlignment="Center">
                <CheckBox x:Name="ChkMinimizeToTray" Content="关闭最小化到托盘" IsChecked="True" Foreground="#CBD5E1" VerticalAlignment="Center" Margin="0,0,12,0" FontSize="12"/>
                <CheckBox x:Name="ChkAutoRefresh" Content="自动刷新(4秒)" IsChecked="True" Foreground="#CBD5E1" VerticalAlignment="Center" Margin="0,0,10,0" FontSize="12"/>
                <Button x:Name="BtnRefresh" Content="🔄 立即刷新" Padding="10,4" Margin="0" FontSize="12"/>
            </StackPanel>
        </DockPanel>

        <!-- 进程显存列表（带行内直观占比条） -->
        <DataGrid Grid.Row="3" x:Name="GridProcs"
                  AutoGenerateColumns="False" IsReadOnly="True" SelectionMode="Single"
                  Background="#141822" Foreground="#E6EAF0" RowBackground="#141822" AlternatingRowBackground="#191E2B"
                  GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#23293A"
                  BorderBrush="#283042" BorderThickness="1" HeadersVisibility="Column"
                  RowHeight="31" FontSize="12.5" CanUserResizeRows="False"
                  EnableRowVirtualization="True" VirtualizingPanel.IsVirtualizing="True">
            <DataGrid.ColumnHeaderStyle>
                <Style TargetType="DataGridColumnHeader">
                    <Setter Property="Background" Value="#1C2130"/>
                    <Setter Property="Foreground" Value="#CBD5E1"/>
                    <Setter Property="FontWeight" Value="SemiBold"/>
                    <Setter Property="Padding" Value="10,7"/>
                    <Setter Property="BorderBrush" Value="#283042"/>
                    <Setter Property="BorderThickness" Value="0,0,1,1"/>
                </Style>
            </DataGrid.ColumnHeaderStyle>
            <DataGrid.CellStyle>
                <Style TargetType="DataGridCell">
                    <Setter Property="Padding" Value="8,0"/>
                    <Setter Property="BorderThickness" Value="0"/>
                    <Setter Property="VerticalAlignment" Value="Center"/>
                    <Style.Triggers>
                        <Trigger Property="IsSelected" Value="True">
                            <Setter Property="Background" Value="#263B5E"/>
                            <Setter Property="Foreground" Value="#FFFFFF"/>
                        </Trigger>
                    </Style.Triggers>
                </Style>
            </DataGrid.CellStyle>
            <DataGrid.Columns>
                <DataGridTextColumn Header="软件 / 进程" Binding="{Binding DisplayName}" Width="175"/>
                <DataGridTextColumn Header="PID" Binding="{Binding PidDisplay}" Width="72"/>
                <DataGridTemplateColumn Header="占用独显 (直观占比)" Width="210" SortMemberPath="VRAM_MB">
                    <DataGridTemplateColumn.CellTemplate>
                        <DataTemplate>
                            <Grid VerticalAlignment="Center">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="68"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="{Binding VRAM_MB, StringFormat={}{0:F1} MB}" FontWeight="SemiBold" Foreground="#F8FAFC" VerticalAlignment="Center"/>
                                <Border Grid.Column="1" Height="10" Background="#232938" CornerRadius="4" HorizontalAlignment="Left" Width="118" ClipToBounds="True">
                                    <Border Height="10" Width="{Binding BarWidth}" Background="#38BDF8" HorizontalAlignment="Left" CornerRadius="4"/>
                                </Border>
                            </Grid>
                        </DataTemplate>
                    </DataGridTemplateColumn.CellTemplate>
                </DataGridTemplateColumn>
                <DataGridTextColumn Header="Windows GPU 偏好" Binding="{Binding GpuPref}" Width="130"/>
                <DataGridTextColumn Header="状态 / 建议" Binding="{Binding Tag}" Width="155"/>
                <DataGridTextColumn Header="可执行文件路径" Binding="{Binding Path}" Width="*"/>
            </DataGrid.Columns>
        </DataGrid>

        <!-- 选中行操作栏 -->
        <DockPanel Grid.Row="4" Margin="0,10,0,6">
            <StackPanel Orientation="Horizontal">
                <TextBlock Text="对选中软件：" VerticalAlignment="Center" Foreground="#94A3B8" Margin="0,0,10,0"/>
                <Button x:Name="BtnSelIGpu" Content="设为节能 (AMD核显)"/>
                <Button x:Name="BtnSelDGpu" Content="设为高性能 (独显)"/>
                <Button x:Name="BtnSelDefault" Content="恢复系统默认"/>
                <Button x:Name="BtnSelKill" Content="结束进程释放显存" Background="#7F1D1D" BorderBrush="#B91C1C"/>
            </StackPanel>
            <Button x:Name="BtnExitApp" Content="彻底退出" DockPanel.Dock="Right" HorizontalAlignment="Right" Margin="0" Background="#1F2430"/>
        </DockPanel>

        <!-- 底部状态栏 -->
        <TextBlock Grid.Row="5" x:Name="TxtLog" Text="正在后台采集显存数据..." FontSize="11.5" Foreground="#94A3B8" TextTrimming="CharacterEllipsis"/>
    </Grid>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

$TxtDGpuName          = $window.FindName("TxtDGpuName")
$TxtVramStatus        = $window.FindName("TxtVramStatus")
$GridStackedBar       = $window.FindName("GridStackedBar")
$TxtVramHint          = $window.FindName("TxtVramHint")
$TxtIGpuName          = $window.FindName("TxtIGpuName")
$TxtIGpuUsage         = $window.FindName("TxtIGpuUsage")
$CanvasDonut          = $window.FindName("CanvasDonut")
$TxtDonutFree         = $window.FindName("TxtDonutFree")
$TxtDonutPct          = $window.FindName("TxtDonutPct")
$PanelLegend          = $window.FindName("PanelLegend")
$GridProcs            = $window.FindName("GridProcs")
$TxtLog               = $window.FindName("TxtLog")
$TxtFilter            = $window.FindName("TxtFilter")
$BtnClearFilter       = $window.FindName("BtnClearFilter")
$ChkGroupByApp        = $window.FindName("ChkGroupByApp")
$ChkAutoRefresh       = $window.FindName("ChkAutoRefresh")
$ChkMinimizeToTray    = $window.FindName("ChkMinimizeToTray")
$BtnRefresh           = $window.FindName("BtnRefresh")
$BtnOffloadCommon     = $window.FindName("BtnOffloadCommon")
$BtnRestartAssistants = $window.FindName("BtnRestartAssistants")
$BtnClearAssistants   = $window.FindName("BtnClearAssistants")
$BtnClearPsoCache     = $window.FindName("BtnClearPsoCache")
$BtnRestoreCommon     = $window.FindName("BtnRestoreCommon")
$BtnElevate           = $window.FindName("BtnElevate")
$BtnSelIGpu           = $window.FindName("BtnSelIGpu")
$BtnSelDGpu           = $window.FindName("BtnSelDGpu")
$BtnSelDefault        = $window.FindName("BtnSelDefault")
$BtnSelKill           = $window.FindName("BtnSelKill")
$BtnExitApp           = $window.FindName("BtnExitApp")

if ($IsAdmin) { $BtnElevate.Visibility = [Windows.Visibility]::Collapsed }

# ============================================================================
# 6. 饼图 / 环形图 + 分段条矢量绘制引擎
# ============================================================================
$ChartPalette = @(
    "#F43F5E", # 玫红 (Top 1)
    "#F59E0B", # 琥珀橙 (Top 2)
    "#3B82F6", # 科技蓝 (Top 3)
    "#A855F7", # 紫罗兰 (Top 4)
    "#06B6D4", # 青色 (Top 5)
    "#64748B"  # 灰蓝 (其余/驱动系统保留)
)
$FreeColorHex = "#22C55E" # 翡翠绿 (空闲可用)

function New-DonutSlicePath([double]$cx, [double]$cy, [double]$rOuter, [double]$rInner, [double]$startDeg, [double]$sweepDeg, [string]$colorHex, [string]$tooltipText) {
    if ($sweepDeg -le 0.4) { return $null }
    if ($sweepDeg -ge 359.9) { $sweepDeg = 359.8 }

    $startRad = ($startDeg - 90.0) * [Math]::PI / 180.0
    $endRad   = ($startDeg + $sweepDeg - 90.0) * [Math]::PI / 180.0

    $x1 = $cx + $rOuter * [Math]::Cos($startRad)
    $y1 = $cy + $rOuter * [Math]::Sin($startRad)
    $x2 = $cx + $rOuter * [Math]::Cos($endRad)
    $y2 = $cy + $rOuter * [Math]::Sin($endRad)
    $x3 = $cx + $rInner * [Math]::Cos($endRad)
    $y3 = $cy + $rInner * [Math]::Sin($endRad)
    $x4 = $cx + $rInner * [Math]::Cos($startRad)
    $y4 = $cy + $rInner * [Math]::Sin($startRad)

    $isLarge = ($sweepDeg -gt 180.0)

    $fig = New-Object Windows.Media.PathFigure
    $fig.StartPoint = New-Object Windows.Point($x1, $y1)
    $fig.IsClosed = $true

    $arcOuter = New-Object Windows.Media.ArcSegment
    $arcOuter.Point = New-Object Windows.Point($x2, $y2)
    $arcOuter.Size = New-Object Windows.Size($rOuter, $rOuter)
    $arcOuter.IsLargeArc = $isLarge
    $arcOuter.SweepDirection = [Windows.Media.SweepDirection]::Clockwise
    $fig.Segments.Add($arcOuter)

    $lineIn = New-Object Windows.Media.LineSegment((New-Object Windows.Point($x3, $y3)), $true)
    $fig.Segments.Add($lineIn)

    $arcInner = New-Object Windows.Media.ArcSegment
    $arcInner.Point = New-Object Windows.Point($x4, $y4)
    $arcInner.Size = New-Object Windows.Size($rInner, $rInner)
    $arcInner.IsLargeArc = $isLarge
    $arcInner.SweepDirection = [Windows.Media.SweepDirection]::Counterclockwise
    $fig.Segments.Add($arcInner)

    $geo = New-Object Windows.Media.PathGeometry
    $geo.Figures.Add($fig)

    $path = New-Object Windows.Shapes.Path
    $path.Data = $geo
    $brush = (New-Object Windows.Media.BrushConverter).ConvertFromString($colorHex)
    $path.Fill = $brush
    $path.Stroke = (New-Object Windows.Media.BrushConverter).ConvertFromString("#121620")
    $path.StrokeThickness = 1.2
    $path.ToolTip = $tooltipText
    return $path
}

function Get-GroupedProcesses($rawProcs, [int]$totalMB) {
    $groups = $rawProcs | Group-Object ProcessName
    $result = New-Object System.Collections.ArrayList
    foreach ($g in $groups) {
        $sumMB = [math]::Round(($g.Group | Measure-Object VRAM_MB -Sum).Sum, 1)
        $first = $g.Group | Sort-Object VRAM_MB -Descending | Select-Object -First 1
        $cnt = $g.Count
        $disp = if ($cnt -gt 1) { "$($g.Name) ($cnt)" } else { $g.Name }
        $pidDisp = if ($cnt -gt 1) { "${cnt}进程" } else { "$($first.PID)" }
        $pct = if ($totalMB -gt 0) { [math]::Round(($sumMB / $totalMB) * 100, 1) } else { 0 }
        $barW = [math]::Min(116, [math]::Max(3, [math]::Round(($sumMB / [math]::Max(1, $totalMB)) * 180, 0)))

        [void]$result.Add([PSCustomObject]@{
            PID         = $first.PID
            PidDisplay  = $pidDisp
            ProcessName = $g.Name
            DisplayName = $disp
            VRAM_MB     = $sumMB
            PctText     = "$pct%"
            BarWidth    = $barW
            GpuPref     = $first.GpuPref
            GpuPrefCode = $first.GpuPrefCode
            Tag         = $first.Tag
            Path        = $first.Path
            IsProtected = $first.IsProtected
            Pids        = @($g.Group | ForEach-Object { $_.PID })
        })
    }
    return @($result | Sort-Object VRAM_MB -Descending)
}

function Update-VisualCharts($snap, $groupedProcs) {
    $totalMB = [math]::Max(1, $snap.TotalMB)
    $usedMB  = [math]::Max(0, $snap.UsedMB)
    $freeMB  = [math]::Max(0, $snap.FreeMB)

    # 构建图表分段：Top 5 软件 + 其他/驱动保留 + 空闲可用
    $slices = New-Object System.Collections.ArrayList
    $top5 = @($groupedProcs | Select-Object -First 5)
    $top5Sum = 0.0
    for ($i = 0; $i -lt $top5.Count; $i++) {
        $mb = $top5[$i].VRAM_MB
        if ($mb -lt 5) { continue }
        $top5Sum += $mb
        [void]$slices.Add([PSCustomObject]@{
            Label = $top5[$i].ProcessName
            MB    = $mb
            Color = $ChartPalette[$i]
        })
    }

    $otherUsed = [math]::Round([math]::Max(0, $usedMB - $top5Sum), 1)
    if ($otherUsed -ge 10) {
        [void]$slices.Add([PSCustomObject]@{
            Label = "驱动/其他进程"
            MB    = $otherUsed
            Color = $ChartPalette[5]
        })
    }

    [void]$slices.Add([PSCustomObject]@{
        Label = "空闲可用"
        MB    = $freeMB
        Color = $FreeColorHex
    })

    $sumAll = ($slices | Measure-Object MB -Sum).Sum
    if ($sumAll -le 0) { $sumAll = $totalMB }

    # 1) 绘制顶部 macOS 风格分段显存条
    $GridStackedBar.Children.Clear()
    $GridStackedBar.ColumnDefinitions.Clear()
    $bc = New-Object Windows.Media.BrushConverter
    for ($i = 0; $i -lt $slices.Count; $i++) {
        $sl = $slices[$i]
        if ($sl.MB -le 0) { continue }
        $colDef = New-Object Windows.Controls.ColumnDefinition
        $colDef.Width = New-Object Windows.GridLength($sl.MB, [Windows.GridUnitType]::Star)
        $GridStackedBar.ColumnDefinitions.Add($colDef)

        $rect = New-Object Windows.Controls.Border
        $rect.Background = $bc.ConvertFromString($sl.Color)
        $rect.BorderBrush = $bc.ConvertFromString("#171B26")
        $rect.BorderThickness = New-Object Windows.Thickness(0, 0, 1, 0)
        $pct = [math]::Round(($sl.MB / $sumAll) * 100, 1)
        $gbText = if ($sl.MB -ge 1024) { "$([math]::Round($sl.MB/1024, 2)) GB" } else { "$($sl.MB) MB" }
        $rect.ToolTip = "$($sl.Label)：$gbText ($pct%)"
        [Windows.Controls.Grid]::SetColumn($rect, $GridStackedBar.ColumnDefinitions.Count - 1)
        [void]$GridStackedBar.Children.Add($rect)
    }

    # 2) 绘制右侧矢量环形饼图 + 彩色图例
    $CanvasDonut.Children.Clear()
    $PanelLegend.Children.Clear()
    $angle = 0.0
    foreach ($sl in $slices) {
        $sweep = ($sl.MB / $sumAll) * 360.0
        $pct = [math]::Round(($sl.MB / $sumAll) * 100, 1)
        $gbText = if ($sl.MB -ge 1024) { "$([math]::Round($sl.MB/1024, 2)) GB" } else { "$([math]::Round($sl.MB,0)) MB" }
        $p = New-DonutSlicePath 74 74 68 46 $angle $sweep $sl.Color "$($sl.Label)：$gbText ($pct%)"
        if ($p) { [void]$CanvasDonut.Children.Add($p) }
        $angle += $sweep

        # 图例行
        $row = New-Object Windows.Controls.DockPanel
        $row.Margin = New-Object Windows.Thickness(0, 2, 0, 2)

        $dot = New-Object Windows.Shapes.Ellipse
        $dot.Width = 9; $dot.Height = 9
        $dot.Fill = $bc.ConvertFromString($sl.Color)
        $dot.Margin = New-Object Windows.Thickness(0, 0, 7, 0)
        $dot.VerticalAlignment = [Windows.VerticalAlignment]::Center
        [void]$row.Children.Add($dot)

        $valTxt = New-Object Windows.Controls.TextBlock
        $valTxt.Text = $gbText
        $valTxt.FontSize = 11.5
        $valTxt.Foreground = $bc.ConvertFromString("#CBD5E1")
        $valTxt.HorizontalAlignment = [Windows.HorizontalAlignment]::Right
        [Windows.Controls.DockPanel]::SetDock($valTxt, [Windows.Controls.Dock]::Right)
        [void]$row.Children.Add($valTxt)

        $nameTxt = New-Object Windows.Controls.TextBlock
        $nameTxt.Text = $sl.Label
        $nameTxt.FontSize = 11.5
        $nameTxt.Foreground = $bc.ConvertFromString("#E2E8F0")
        $nameTxt.TextTrimming = [Windows.TextTrimming]::CharacterEllipsis
        $nameTxt.Margin = New-Object Windows.Thickness(0, 0, 8, 0)
        [void]$row.Children.Add($nameTxt)

        [void]$PanelLegend.Children.Add($row)
    }
}

# ============================================================================
# 7. 系统托盘图标
# ============================================================================
$script:ForceExit = $false
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$AppIconPath = Join-Path $PSScriptRoot "vram-manager.ico"
if (Test-Path $AppIconPath) {
    $notifyIcon.Icon = New-Object System.Drawing.Icon($AppIconPath)
    try { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create((New-Object System.Uri($AppIconPath))) } catch {}
} else {
    $notifyIcon.Icon = [System.Drawing.SystemIcons]::Application
}
$notifyIcon.Text = "显存管家 - 正在初始化..."
$notifyIcon.Visible = $true

function Show-MainWindow {
    $window.Show()
    if ($window.WindowState -eq [Windows.WindowState]::Minimized) {
        $window.WindowState = [Windows.WindowState]::Normal
    }
    $window.Activate() | Out-Null
    $window.Topmost = $true
    $window.Topmost = $false
    $window.Focus() | Out-Null
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle
        if ($hwnd -ne [IntPtr]::Zero) { [VramNativeHelper]::SetForegroundWindow($hwnd) | Out-Null }
    } catch {}
}

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miShow    = $trayMenu.Items.Add("打开显存管家")
$miRestart = $trayMenu.Items.Add("♻️ 重启助手清模型 (保定时)")
$trayMenu.Items.Add("-") | Out-Null
$miExit    = $trayMenu.Items.Add("彻底退出")

$miShow.Add_Click({ Show-MainWindow })
$miRestart.Add_Click({
    Show-MainWindow
    $BtnRestartAssistants.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
})
$miExit.Add_Click({ $script:ForceExit = $true; $window.Close() })
$notifyIcon.ContextMenuStrip = $trayMenu
$notifyIcon.Add_DoubleClick({ Show-MainWindow })

# ============================================================================
# 8. 后台异步采集与平滑刷新
# ============================================================================
$script:LastSnapshot = $null
$script:WorkerRunspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
$script:WorkerRunspace.Open()
$script:WorkerPS = $null
$script:WorkerAsync = $null
$script:IsRefreshing = $false

function Get-GridScrollViewer($obj) {
    if ($obj -is [Windows.Controls.ScrollViewer]) { return $obj }
    for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($obj); $i++) {
        $res = Get-GridScrollViewer ([Windows.Media.VisualTreeHelper]::GetChild($obj, $i))
        if ($res) { return $res }
    }
    return $null
}

function Apply-FilterToGrid {
    if (-not $script:LastSnapshot) { return }
    $sv = Get-GridScrollViewer $GridProcs
    $savedOffset = if ($sv) { $sv.VerticalOffset } else { 0 }
    $selectedKey = if ($GridProcs.SelectedItem) {
        if ($ChkGroupByApp.IsChecked) { $GridProcs.SelectedItem.ProcessName } else { "$($GridProcs.SelectedItem.PID)" }
    } else { $null }

    $source = if ($ChkGroupByApp.IsChecked) {
        Get-GroupedProcesses $script:LastSnapshot.Processes $script:LastSnapshot.TotalMB
    } else {
        $script:LastSnapshot.Processes
    }

    $kw = $TxtFilter.Text.Trim()
    $items = if ($kw) {
        @($source | Where-Object { $_.ProcessName -like "*$kw*" -or $_.Tag -like "*$kw*" })
    } else {
        $source
    }
    $GridProcs.ItemsSource = $items
    if ($selectedKey) {
        foreach ($row in $items) {
            $k = if ($ChkGroupByApp.IsChecked) { $row.ProcessName } else { "$($row.PID)" }
            if ($k -eq $selectedKey) { $GridProcs.SelectedItem = $row; break }
        }
    }
    if ($sv -and $savedOffset -gt 0) { $sv.ScrollToVerticalOffset($savedOffset) }
}

function Apply-SnapshotToUI($snap) {
    if (-not $snap) { return }
    $script:LastSnapshot = $snap

    $TxtDGpuName.Text = "$($snap.DGpuName)  (负载 $($snap.GpuUtil)%)"
    $usedGB  = [math]::Round($snap.UsedMB / 1024, 2)
    $totalGB = [math]::Round($snap.TotalMB / 1024, 2)
    $freeGB  = [math]::Round($snap.FreeMB / 1024, 2)
    $pct = if ($snap.TotalMB -gt 0) { [math]::Round(($snap.UsedMB / $snap.TotalMB) * 100, 1) } else { 0 }

    $TxtVramStatus.Text = "已用 $usedGB / $totalGB GB  |  剩余 $freeGB GB"
    $TxtDonutFree.Text = "$freeGB GB"
    $TxtDonutPct.Text = "已用 $pct%"

    if ($snap.FreeMB -lt 3500) {
        $TxtVramStatus.Foreground = [Windows.Media.Brushes]::Tomato
        $TxtDonutFree.Foreground  = [Windows.Media.Brushes]::Tomato
        $TxtVramHint.Text = "⚠️ 独显剩余偏低（仅 $freeGB GB），开 2K 游戏易爆显存！建议点「重启助手清模型」或分流日常软件。"
    } elseif ($snap.FreeMB -lt 5500) {
        $TxtVramStatus.Foreground = [Windows.Media.Brushes]::Orange
        $TxtDonutFree.Foreground  = [Windows.Media.Brushes]::Orange
        $TxtVramHint.Text = "提示：剩余 $freeGB GB（系统+驱动基础保留约占 0.8~1.2 GB 属正常），重启已设核显的软件可再腾出显存。"
    } else {
        $TxtVramStatus.Foreground = [Windows.Media.Brushes]::LightGreen
        $TxtDonutFree.Foreground  = [Windows.Media.Brushes]::LightGreen
        $TxtVramHint.Text = "✅ 独显非常充裕（剩余 $freeGB GB），可直接爽玩 2K《终末地》！"
    }

    $TxtIGpuName.Text = $snap.IGpuName
    $TxtIGpuUsage.Text = "$($snap.IGpuUsedMB) MB"

    $tip = "显存管家 | 独显剩余 ${freeGB}GB (已用${usedGB}GB)"
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
    $notifyIcon.Text = $tip

    $grouped = Get-GroupedProcesses $snap.Processes $snap.TotalMB
    Update-VisualCharts $snap $grouped
    Apply-FilterToGrid
}

function Start-AsyncRefresh {
    if ($script:IsRefreshing) { return }
    $script:IsRefreshing = $true
    try {
        $script:WorkerPS = [PowerShell]::Create()
        $script:WorkerPS.Runspace = $script:WorkerRunspace
        [void]$script:WorkerPS.AddScript($CollectorScriptBlock).
            AddArgument($DGpuLuid).
            AddArgument($IGpuLuid).
            AddArgument($DGpuName).
            AddArgument($IGpuName).
            AddArgument($DGpuMemMB).
            AddArgument($RegGpuPrefsPath).
            AddArgument($ProtectedProcesses).
            AddArgument($RecommendedOffloadProcessNames)
        $script:WorkerAsync = $script:WorkerPS.BeginInvoke()
    } catch {
        $script:IsRefreshing = $false
    }
}

$pollTimer = New-Object Windows.Threading.DispatcherTimer
$pollTimer.Interval = [TimeSpan]::FromMilliseconds(150)
$pollTimer.Add_Tick({
    if ($script:WakeEvent -and $script:WakeEvent.WaitOne(0)) {
        Show-MainWindow
        $TxtLog.Text = "显存管家已在运行，已唤醒主窗口（防止重复启动）。"
    }
    if ($script:IsRefreshing -and $script:WorkerAsync -and $script:WorkerAsync.IsCompleted) {
        try {
            $res = $script:WorkerPS.EndInvoke($script:WorkerAsync)
            if ($res -and $res.Count -gt 0) { Apply-SnapshotToUI $res[0] }
        } catch {} finally {
            if ($script:WorkerPS) { $script:WorkerPS.Dispose(); $script:WorkerPS = $null }
            $script:WorkerAsync = $null
            $script:IsRefreshing = $false
        }
    }
})

$script:TickCount = 0
$refreshTimer = New-Object Windows.Threading.DispatcherTimer
$refreshTimer.Interval = [TimeSpan]::FromSeconds(4)
$refreshTimer.Add_Tick({
    if (-not $ChkAutoRefresh.IsChecked) { return }
    $script:TickCount++
    if ($window.Visibility -ne [Windows.Visibility]::Visible -and ($script:TickCount % 3 -ne 0)) { return }
    Start-AsyncRefresh
})

# ============================================================================
# 9. 按钮交互
# ============================================================================
$TxtFilter.Add_TextChanged({ Apply-FilterToGrid })
$BtnClearFilter.Add_Click({ $TxtFilter.Text = "" })
$ChkGroupByApp.Add_Click({ Apply-FilterToGrid })

$BtnRefresh.Add_Click({
    Start-AsyncRefresh
    $TxtLog.Text = "正在后台刷新数据..."
})

$BtnElevate.Add_Click({
    try {
        $pwshExe = (Get-Process -Id $PID).Path
        $args = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File `"$ScriptFilePath`" -WaitOldPid $PID"
        Start-Process -FilePath $pwshExe -ArgumentList $args -Verb RunAs | Out-Null
        $script:ForceExit = $true
        $window.Close()
    } catch {
        $TxtLog.Text = "已取消管理员提权。"
    }
})

$BtnRestartAssistants.Add_Click({
    $assistants = Get-Process -Name "MaaEnd", "MAA" -ErrorAction SilentlyContinue
    if (-not $assistants) {
        [Windows.MessageBox]::Show("当前没有检测到正在运行的 MaaEnd 或 MAA 进程。", "提示", "OK", "Information") | Out-Null
        return
    }
    $launchList = @()
    foreach ($p in $assistants) {
        $exePath = [VramNativeHelper]::GetProcessPathFast($p.Id)
        if (-not $exePath -and $p.ProcessName -eq "MaaEnd") {
            $fallback = Join-Path (Split-Path $PSScriptRoot -Parent) "MaaEnd.exe"
            if (Test-Path $fallback) { $exePath = $fallback }
        }
        if (-not $exePath -and $p.ProcessName -eq "MAA") {
            if (Test-Path "C:\MAA-v6.18.0-win-x64\MAA.exe") { $exePath = "C:\MAA-v6.18.0-win-x64\MAA.exe" }
        }
        $launchList += [PSCustomObject]@{ Proc = $p; Name = $p.ProcessName; Id = $p.Id; ExePath = $exePath }
    }

    $info = ($launchList | ForEach-Object { "• $($_.Name) (PID $($_.Id))" }) -join "`n"
    $res = [Windows.MessageBox]::Show("即将重启以下助手释放 DirectML 模型显存（重启后不加载模型，且定时挂机保持有效）：`n`n$info`n`n确认它们当前没有在跑任务吗？", "重启清模型", "YesNo", "Question")
    if ($res -ne "Yes") { return }

    $failed = @(); $restarted = @()
    foreach ($item in $launchList) {
        $closed = $false
        try {
            $item.Proc.CloseMainWindow() | Out-Null
            if ($item.Proc.WaitForExit(2000)) { $closed = $true }
            else { Stop-Process -Id $item.Id -Force -ErrorAction Stop; $closed = $true }
        } catch {
            try { Stop-Process -Id $item.Id -Force -ErrorAction Stop; $closed = $true }
            catch { $failed += "$($item.Name) (PID $($item.Id))" }
        }
        if ($closed -and $item.ExePath -and (Test-Path $item.ExePath)) {
            Start-Sleep -Milliseconds 400
            $workDir = Split-Path $item.ExePath -Parent
            try { Start-Process -FilePath $item.ExePath -WorkingDirectory $workDir | Out-Null; $restarted += $item.Name } catch {}
        }
    }

    Start-AsyncRefresh
    if ($failed.Count -gt 0) {
        $TxtLog.Text = "⚠️ 需要管理员权限才能重启：$($failed -join ', ')，请点右上角「🛡 管理员提权」。"
        [Windows.MessageBox]::Show("以下进程是以管理员权限运行的，请点工具栏右侧「🛡 管理员提权」后再点一次：`n`n$($failed -join "`n")", "需要管理员权限", "OK", "Warning") | Out-Null
    } else {
        $TxtLog.Text = "♻️ 已重启 $($restarted -join ', ')！模型显存已释放，定时继续有效。"
    }
})

$BtnClearAssistants.Add_Click({
    $assistants = Get-Process -Name "MaaEnd", "MAA" -ErrorAction SilentlyContinue
    if (-not $assistants) {
        [Windows.MessageBox]::Show("当前没有正在运行的 MaaEnd 或 MAA。", "提示", "OK", "Information") | Out-Null
        return
    }
    $info = ($assistants | ForEach-Object { "• $($_.ProcessName) (PID $($_.Id))" }) -join "`n"
    $res = [Windows.MessageBox]::Show("确认直接关闭以下助手？（若想保留定时请改点『重启助手清模型』）`n`n$info", "关闭确认", "YesNo", "Warning")
    if ($res -ne "Yes") { return }

    $failed = @()
    foreach ($p in $assistants) {
        try {
            $p.CloseMainWindow() | Out-Null
            if (-not $p.WaitForExit(2000)) { Stop-Process -Id $p.Id -Force -ErrorAction Stop }
        } catch {
            try { Stop-Process -Id $p.Id -Force -ErrorAction Stop }
            catch { $failed += "$($p.ProcessName) (PID $($p.Id))" }
        }
    }
    Start-AsyncRefresh
    if ($failed.Count -gt 0) { $TxtLog.Text = "⚠️ 需管理员权限：$($failed -join ', ')，请点「🛡 管理员提权」。" }
    else { $TxtLog.Text = "🛑 已关闭闲置助手。" }
})

$BtnOffloadCommon.Add_Click({
    if (-not $script:LastSnapshot) { return }
    $targets = $script:LastSnapshot.Processes | Where-Object {
        ($_.ProcessName -in $RecommendedOffloadProcessNames) -and
        (-not [string]::IsNullOrWhiteSpace($_.Path)) -and
        ($_.GpuPrefCode -ne 1)
    } | Sort-Object Path -Unique

    if (-not $targets -or $targets.Count -eq 0) {
        [Windows.MessageBox]::Show("当前运行中的安全 2D 软件已经全部设为 AMD 核显（重启对应软件即可生效）。", "提示", "OK", "Information") | Out-Null
        return
    }
    $names = ($targets | ForEach-Object { "• $($_.ProcessName) ($($_.VRAM_MB) MB)" }) -join "`n"
    $res = [Windows.MessageBox]::Show("将以下安全 2D 软件设为「节能 (AMD 核显)」（绝不碰动态壁纸、游戏和 MaaEnd）：`n`n$names`n`n重启对应软件后生效。确认吗？", "一键分流核显", "YesNo", "Question")
    if ($res -ne "Yes") { return }

    $count = 0
    foreach ($t in $targets) { if (Set-AppGpuPreference -ExePath $t.Path -Preference 1) { $count++ } }
    Start-AsyncRefresh
    $TxtLog.Text = "✅ 已将 $count 个安全 2D 软件设为 AMD 核显，重启对应软件后生效。"
})

$BtnRestoreCommon.Add_Click({
    $prefMap = Get-UserGpuPrefMap
    $toRestore = @()
    foreach ($kv in $prefMap.GetEnumerator()) {
        $base = [System.IO.Path]::GetFileNameWithoutExtension($kv.Key)
        if ($base -in ($RecommendedOffloadProcessNames + @("MaaEnd", "MAA"))) { $toRestore += $kv.Key }
    }
    if ($toRestore.Count -eq 0) {
        [Windows.MessageBox]::Show("未发现通过本工具修改过的 GPU 偏好设置。", "提示", "OK", "Information") | Out-Null
        return
    }
    $res = [Windows.MessageBox]::Show("确定将 $($toRestore.Count) 个软件全部还原为「系统默认」吗？", "确认还原", "YesNo", "Question")
    if ($res -ne "Yes") { return }

    $item = Get-ItemProperty -Path $RegGpuPrefsPath -ErrorAction SilentlyContinue
    $restored = 0
    foreach ($prop in $item.PSObject.Properties) {
        if ($prop.Name.ToLowerInvariant() -in $toRestore) {
            if (Set-AppGpuPreference -ExePath $prop.Name -Preference 0) { $restored++ }
        }
    }
    Start-AsyncRefresh
    $TxtLog.Text = "↩ 已将 $restored 个软件还原为系统默认 GPU 偏好。"
})

$BtnClearPsoCache.Add_Click({
    if (Get-Process -Name "Endfield" -ErrorAction SilentlyContinue) {
        [Windows.MessageBox]::Show("检测到《终末地》正在运行，请先关闭游戏再清理缓存。", "无法清理", "OK", "Warning") | Out-Null
        return
    }
    if (-not (Test-Path $EndfieldPsoCache)) {
        [Windows.MessageBox]::Show("未找到 vulkan_pso_cache.bin（可能已清理）。", "提示", "OK", "Information") | Out-Null
        return
    }
    $sizeMB = [math]::Round((Get-Item $EndfieldPsoCache).Length / 1MB, 1)
    $res = [Windows.MessageBox]::Show("确定删除旧着色器缓存 vulkan_pso_cache.bin ($sizeMB MB) 吗？`n不会丢存档，下次进游戏会花 1~2 分钟重新预热编译。", "清理缓存", "YesNo", "Question")
    if ($res -ne "Yes") { return }
    Remove-Item -Path $EndfieldPsoCache -Force -ErrorAction SilentlyContinue
    $TxtLog.Text = "🧹 已清理旧 vulkan_pso_cache.bin ($sizeMB MB)。"
})

function Invoke-SelectedGpuPref([int]$Pref) {
    $sel = $GridProcs.SelectedItem
    if (-not $sel) { $TxtLog.Text = "请先点击选中一行软件。"; return }
    if ($sel.IsProtected) {
        [Windows.MessageBox]::Show("「$($sel.ProcessName)」是系统核心进程，已禁止修改。", "系统保护", "OK", "Warning") | Out-Null
        return
    }
    if ([string]::IsNullOrWhiteSpace($sel.Path)) {
        [Windows.MessageBox]::Show("无法获取「$($sel.ProcessName)」路径，请先点右上角「🛡 管理员提权」。", "无法设置", "OK", "Warning") | Out-Null
        return
    }
    if (Set-AppGpuPreference -ExePath $sel.Path -Preference $Pref) {
        Start-AsyncRefresh
        $label = switch ($Pref) { 1 { "节能 (AMD核显)" } 2 { "高性能 (独显)" } default { "系统默认" } }
        $TxtLog.Text = "✅ 已将「$($sel.ProcessName)」设为 $label，重启该软件后生效。"
    }
}

$BtnSelIGpu.Add_Click({ Invoke-SelectedGpuPref 1 })
$BtnSelDGpu.Add_Click({ Invoke-SelectedGpuPref 2 })
$BtnSelDefault.Add_Click({ Invoke-SelectedGpuPref 0 })

$BtnSelKill.Add_Click({
    $sel = $GridProcs.SelectedItem
    if (-not $sel) { $TxtLog.Text = "请先点击选中一行软件。"; return }
    if ($sel.IsProtected) {
        [Windows.MessageBox]::Show("「$($sel.ProcessName)」是系统核心进程，禁止结束！", "安全拦截", "OK", "Error") | Out-Null
        return
    }
    $pids = @($sel.Pids)
    $res = [Windows.MessageBox]::Show("确认结束「$($sel.DisplayName)」（共 $($pids.Count) 个进程，占显存 $($sel.VRAM_MB) MB）吗？", "结束进程", "YesNo", "Warning")
    if ($res -ne "Yes") { return }
    $fail = 0
    foreach ($id in $pids) {
        try { Stop-Process -Id $id -Force -ErrorAction Stop } catch { $fail++ }
    }
    Start-AsyncRefresh
    if ($fail -gt 0) { $TxtLog.Text = "⚠️ 部分进程需要管理员权限，请先点「🛡 管理员提权」。" }
    else { $TxtLog.Text = "已结束 $($sel.DisplayName)。" }
})

$BtnExitApp.Add_Click({ $script:ForceExit = $true; $window.Close() })

$window.Add_Loaded({
    $pollTimer.Start()
    $refreshTimer.Start()
    Start-AsyncRefresh
})

$window.Add_Closing({
    param($sender, $e)
    if (-not $script:ForceExit -and $ChkMinimizeToTray.IsChecked) {
        $e.Cancel = $true
        $window.Hide()
        $notifyIcon.ShowBalloonTip(1500, "显存管家已最小化到托盘", "双击托盘图标可随时唤醒，右键可一键重启助手或退出。", [System.Windows.Forms.ToolTipIcon]::Info)
    }
})

$window.Add_Closed({
    $pollTimer.Stop()
    $refreshTimer.Stop()
    if ($notifyIcon) { $notifyIcon.Visible = $false; $notifyIcon.Dispose() }
    try {
        if ($script:WorkerPS) { $script:WorkerPS.Stop(); $script:WorkerPS.Dispose() }
        if ($script:WorkerRunspace) { $script:WorkerRunspace.Close(); $script:WorkerRunspace.Dispose() }
    } catch {}
    if ($script:WakeEvent) { $script:WakeEvent.Dispose() }
    if ($script:AppMutex) {
        try { $script:AppMutex.ReleaseMutex() } catch {}
        $script:AppMutex.Dispose()
    }
})

$window.ShowDialog() | Out-Null
