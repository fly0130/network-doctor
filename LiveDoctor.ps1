# =====================================================================
#  CNTR（原 LiveDoctor）
#  网络 / 音视频 / 直播环境 一键体检 + 可执行修复
#  兼容 Windows PowerShell 5.1 与 PowerShell 7
#  用法：双击「启动.bat」，或 powershell -ExecutionPolicy Bypass -File LiveDoctor.ps1
#       命令行报告模式：powershell -ExecutionPolicy Bypass -File LiveDoctor.ps1 -Cli
#       命令行诊断模式：LiveDoctor.exe -diag ping|tcping|http|trace|dns|port|ssl|header|conn|lan|mtu|hijack
# =====================================================================
param([switch]$Cli, [string]$Panel = '', [string]$Diag = '', [string]$Target = '', [int]$Dport = 0, [int]$Dcount = 0, [string]$Dtype = '')

$ErrorActionPreference = 'Continue'
Set-StrictMode -Off

# 被 exe 内嵌运行时，脚本本身没有文件路径，由宿主通过环境变量注入工作目录与参数
if ($env:LIVEDOCTOR_ROOT) { $Script:Root = $env:LIVEDOCTOR_ROOT }
elseif ($PSScriptRoot) { $Script:Root = $PSScriptRoot }
else { $Script:Root = Split-Path -Parent $MyInvocation.MyCommand.Definition }
if (-not $Script:Root) { $Script:Root = (Get-Location).Path }
# 版本号：改功能就往上加。只改文案/修小 bug 加第三位（1.0.0 → 1.0.1），加新功能加第二位（→ 1.1.0）。
$Script:Version = '1.12.0'
$Script:AppName = 'CNTR'
if ($env:LIVEDOCTOR_CLI -eq '1') { $Cli = $true }
if ($env:LIVEDOCTOR_PANEL) { $Panel = $env:LIVEDOCTOR_PANEL }
if ($env:LIVEDOCTOR_DIAG) { $Diag = $env:LIVEDOCTOR_DIAG }
if ($env:LIVEDOCTOR_TARGET) { $Target = $env:LIVEDOCTOR_TARGET }
if ($env:LIVEDOCTOR_DPORT) { $Dport = [int]$env:LIVEDOCTOR_DPORT }
if ($env:LIVEDOCTOR_DCOUNT) { $Dcount = [int]$env:LIVEDOCTOR_DCOUNT }
if ($env:LIVEDOCTOR_DTYPE) { $Dtype = $env:LIVEDOCTOR_DTYPE }
if ($Diag) { $Cli = $true }
$Script:DiagMode = 'ping'
$Script:Results = New-Object System.Collections.ArrayList
$Script:Fixes = @{}
$Script:WasapiReady = $false
$Script:IsAdmin = $false
$Script:PrimaryAdapterName = $null
$Script:LastRunText = ''
$Script:LastScanMode = 'all'
# 列表排序：-1 = 保持扫描顺序；0 状态 / 1 模块 / 2 检查项 / 3 检测结果
$Script:ListSortCol = -1
$Script:ListSortAsc = $true
$Script:SysLoaded = $false
$Script:SysRows = @()
$Script:NetLoaded = $false
$Script:NetRows = @()
$Script:Log = New-Object System.Collections.ArrayList

try {
    $wid = [Security.Principal.WindowsIdentity]::GetCurrent()
    $wp = New-Object Security.Principal.WindowsPrincipal($wid)
    $Script:IsAdmin = $wp.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { $Script:IsAdmin = $false }

# ===================== 基础工具函数 =====================
function Add-Log {
    param([string]$Text)
    $stamp = (Get-Date).ToString('HH:mm:ss')
    [void]$Script:Log.Add("[$stamp] $Text")
}

function New-Check {
    param(
        [string]$Module,
        [string]$Id,
        [string]$Name,
        [ValidateSet('OK','WARN','FAIL','INFO')][string]$Status,
        [string]$Detail,
        [string]$FixLabel = '',
        [string]$FixCode = '',
        [string]$FixDesc = '',
        [bool]$NeedAdmin = $false
    )
    [void]$Script:Results.Add([pscustomobject]@{
        Module = $Module
        Id     = $Id
        Name   = $Name
        Status = $Status
        Detail = $Detail
    })
    # 状态正常就不注册修复动作：正常项上出现修复按钮会误导人以为这里还有问题，
    # 点下去也只能做无用功，还容易撞上别的毛病。
    if ($FixCode -ne '' -and $Status -ne 'OK') {
        $Script:Fixes[$Id] = [pscustomobject]@{
            Label     = $FixLabel
            Code      = $FixCode
            Desc      = $FixDesc
            NeedAdmin = $NeedAdmin
            ItemName  = $Name
        }
    }
}

# ===================== 真修复动作（不只是打开面板） =====================

# 启用被禁用的网卡（不是拔线，是真被禁用那种）
function Repair-DisabledAdapters {
    $d = @()
    try { $d = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Disabled' }) } catch {
        return '读不到网卡列表，请打开网络连接面板手动启用'
    }
    if ($d.Count -eq 0) {
        return '没有发现被禁用的网卡。网卡可能是没有插网线或路由器没通电，请先检查线缆和设备指示灯'
    }
    $ok = 0
    $fail = 0
    foreach ($a in $d) {
        try {
            Enable-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction Stop
            $ok++
        } catch { $fail++ }
    }
    $txt = ('已启用 {0} 个被禁用的网卡' -f $ok)
    if ($fail -gt 0) { $txt += ('，{0} 个启用失败，请打开网络连接面板手动启用' -f $fail) }
    $txt += '，等几秒网卡才能重新连上'
    return $txt
}

# 音频服务：没跑就启动，跑着就重启
function Repair-AudioService {
    $done = @()
    $bad2 = @()
    foreach ($n in @('AudioEndpointBuilder', 'Audiosrv')) {
        try {
            Set-Service -Name $n -StartupType Automatic -ErrorAction SilentlyContinue
            $s = Get-Service -Name $n -ErrorAction Stop
            if ($s.Status -ne 'Running') {
                Start-Service -Name $n -ErrorAction Stop
            } else {
                Restart-Service -Name $n -Force -ErrorAction Stop
            }
            $done += $n
        } catch {
            $bad2 += ($n + '（' + $_.Exception.Message + '）')
        }
    }
    if ($bad2.Count -gt 0) {
        return ('音频服务有 {0} 个没起来：{1}。请确认是以管理员身份运行' -f $bad2.Count, ($bad2 -join '；'))
    }
    return ('音频服务已就绪并设为自动启动：' + ($done -join '、'))
}

# 麦克风隐私开关：直接把 ConsentStore 里的总开关和桌面应用开关写成 Allow
function Repair-MicPrivacy {
    $roots = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone\NonPackaged'
    )
    $ok = 0
    $bad = @()
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        try {
            Set-ItemProperty -LiteralPath $r -Name 'Value' -Value 'Allow' -ErrorAction Stop
            $ok++
        } catch { $bad += $r }
    }
    if ($ok -eq 0) {
        return '没能改到麦克风权限，请手动在「设置 → 隐私和安全性 → 麦克风」里打开'
    }
    $txt = ('已把麦克风访问权限设为允许（{0} 处）' -f $ok)
    if ($bad.Count -gt 0) { $txt += '，另有 1 处没权限改，可手动确认' }
    $txt += '。要把直播软件、浏览器关掉重开才生效'
    return $txt
}

# 判断一个 PnP 设备到底算不算「有故障」。
# 坑：Get-PnpDevice 的 Status 有 OK / Error / Unknown / Unpresent / Disabled 几种，
# 直接写 -ne 'OK' 会把蓝牙耳机、HDMI 声卡、虚拟声卡这些「当前不在位」的设备也算进来；
# 那些设备只要没插上就永远是 Unpresent，修复一百次也变不成 OK，于是每次体检都红。
# 这里改成按 Problem 码判：只认被禁用、启动失败、需要重装这类真故障。
function Test-DevTrouble {
    param($Dev)
    $st = ''; $pr = ''
    try { $st = [string]$Dev.Status } catch { }
    try { $pr = [string]$Dev.Problem } catch { }
    $present = $true
    try { if ($null -ne $Dev.Present) { $present = [bool]$Dev.Present } } catch { }

    # 幽灵设备、设备不在位：不算故障
    if ($pr -eq 'CM_PROB_PHANTOM' -or $pr -eq 'CM_PROB_DEVICE_NOT_THERE') { return $false }
    if (-not $present) { return $false }
    # 被禁用
    if ($st -eq 'Disabled' -or $pr -eq 'CM_PROB_DISABLED') { return $true }
    # 明确报错，或 Problem 说明驱动没起来
    if ($st -eq 'Error') { return $true }
    if (@('CM_PROB_FAILED_START','CM_PROB_FAILED_POST_START','CM_PROB_REINSTALL','CM_PROB_FAILED_INSTALL','CM_PROB_NEED_RESTART','CM_PROB_NOT_CONFIGURED','CM_PROB_FAILED_ADD','CM_PROB_OUT_OF_MEMORY') -contains $pr) { return $true }
    # Status=Unknown 但 Problem 是 CM_PROB_NONE：只是状态读不出来，不是坏
    return $false
}

# 这个故障能不能靠命令行的「禁用 → 启用 → 重扫」修好。
# 缺驱动 / 装失败 / 没配置，命令行重载没用，得去设备管理器装驱动，所以按不可自动修处理。
function Test-DevAutoFixable {
    param($Dev)
    $pr = ''
    try { $pr = [string]$Dev.Problem } catch { }
    if (@('CM_PROB_REINSTALL','CM_PROB_FAILED_INSTALL','CM_PROB_NOT_CONFIGURED','CM_PROB_FAILED_ADD') -contains $pr) { return $false }
    return $true
}

# 设备列表里「不算故障但状态不是 OK」的那些，用来在详情里补一句说明，避免用户以为漏报了
function Get-DevIdleNames {
    param($Devs)
    $n = @()
    foreach ($d in @($Devs)) {
        try { if ([string]$d.Status -ne 'OK') { $n += [string]$d.FriendlyName } } catch { }
    }
    return $n
}

# 启用被禁用的音频端点：走 PnP 接口。实测 MMDevices 注册表归 SYSTEM 所有，
# 管理员也写不进去，所以只能靠 Enable-PnpDevice（已实测禁用→启用闭环成立）
function Repair-AudioEndpoints {
    $ids = @()
    try { if ($Script:BadAudioEndpoints) { $ids = @($Script:BadAudioEndpoints) } } catch { }
    if ($ids.Count -eq 0) {
        try { $ids = @(Get-PnpDevice -Class AudioEndpoint -ErrorAction Stop | Where-Object { Test-DevTrouble $_ } | ForEach-Object { $_.InstanceId }) } catch { }
    }
    if ($ids.Count -eq 0) { return '没有找到被禁用的音频设备，可能已经恢复正常' }

    $ok = 0
    $fail = 0
    $failNames = @()
    foreach ($id in $ids) {
        $nm = ''
        try { $nm = [string](Get-PnpDevice -InstanceId $id -ErrorAction Stop).FriendlyName } catch { }
        $done = $false
        # 第一步：直接启用，对被禁用的设备这一步就够了
        try {
            Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction Stop
            $done = $true
        } catch {
            # 第二步：有些驱动必须先禁用再启用才会重新加载
            try {
                Disable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction Stop
                Start-Sleep -Milliseconds 700
                Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction Stop
                $done = $true
            } catch { }
        }
        if ($done) { $ok++ } else { $fail++; if ($nm -ne '') { $failNames += $nm } }
    }

    # 让改动生效：重启端点构建器，失败再退到音频服务
    $restartOk = $false
    try { Restart-Service -Name AudioEndpointBuilder -Force -ErrorAction Stop; $restartOk = $true } catch {
        try { Restart-Service -Name Audiosrv -Force -ErrorAction Stop; $restartOk = $true } catch { }
    }

    $txt = ('已启用 {0} 个音频设备' -f $ok)
    if ($fail -gt 0) {
        $txt += ('，{0} 个没能自动启用' -f $fail)
        if ($failNames.Count -gt 0) { $txt += ('（' + ($failNames -join '、') + '）') }
        $txt += '，请到设备管理器「音频输入和输出」里右键启用'
    }
    if ($restartOk) { $txt += '，音频服务已重启' } else { $txt += '，但音频服务重启失败，改动可能要重启电脑才生效' }

    # 别只报「已执行」，等端点重新枚举完再回读一次，给的是真实结果
    Start-Sleep -Seconds 5
    $left = @()
    try { $left = @(Get-PnpDevice -Class AudioEndpoint -ErrorAction Stop | Where-Object { Test-DevTrouble $_ }) } catch { }
    if ($left.Count -eq 0) {
        $txt += '。回读确认：被禁用的音频设备已全部恢复，可以再体检复核'
    } else {
        $names = ($left | ForEach-Object { $_.FriendlyName + '(' + [string]$_.Status + '/' + [string]$_.Problem + ')' }) -join '；'
        $txt += ('。回读确认：仍有 ' + $left.Count + ' 个没能恢复（' + $names + '）。这类多半是驱动没装好，请到设备管理器「音频输入和输出」里右键该设备 → 更新驱动程序')
    }
    return $txt
}

# 声卡驱动异常：按设备当前真实状态决定怎么修——被禁用的直接启用，报错的禁用再启用（等于重载驱动），
# 然后触发一次硬件重扫、重启音频服务，最后等设备枚举稳定再回读确认。
# 关键：以前这版只报「已重新加载 N 个」就结束，用户回去体检还是红，现在必须回读给真实结论。
function Repair-MediaDevice {
    $live = @()
    $badIds = @()
    try { if ($Script:BadMediaDevices) { $badIds = @($Script:BadMediaDevices) } } catch { }
    try {
        $live = @(Get-PnpDevice -Class MEDIA -ErrorAction Stop | Where-Object { Test-DevTrouble $_ })
    } catch { }
    if ($live.Count -eq 0 -and $badIds.Count -gt 0) {
        # 体检时的缓存可能已经过期，按设备号重新查一遍当前状态
        foreach ($id in $badIds) {
            try {
                $d = Get-PnpDevice -InstanceId $id -ErrorAction Stop
                if (Test-DevTrouble $d) { $live += $d }
            } catch { }
        }
    }
    if ($live.Count -eq 0) { return '现在没有处于异常状态的声卡设备（当前不在位、没插上的设备不算异常），这一项已经正常，不用再修' }

    $auto = @($live | Where-Object { Test-DevAutoFixable $_ })
    $manual = @($live | Where-Object { -not (Test-DevAutoFixable $_) })
    $ok = 0; $fail = 0; $failNames = @()

    foreach ($d in $auto) {
        $id = [string]$d.InstanceId
        $nm = [string]$d.FriendlyName
        $pr = [string]$d.Problem
        $st = [string]$d.Status
        $done = $false
        if ($st -eq 'Disabled' -or $pr -eq 'CM_PROB_DISABLED') {
            try { Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction Stop; $done = $true } catch { }
        }
        if (-not $done) {
            try {
                Disable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction Stop
                Start-Sleep -Milliseconds 1000
                Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction Stop
                $done = $true
            } catch { }
        }
        if ($done) { $ok++ } else { $fail++; if ($nm -ne '') { $failNames += $nm } }
        Start-Sleep -Milliseconds 400
    }

    # 让系统重新扫一遍硬件，把驱动重新加载一次（比单纯禁用启用更接近「重装驱动」）
    $scanMsg = ''
    try {
        $null = & pnputil.exe /scan-devices 2>$null
        if ($LASTEXITCODE -eq 0) { $scanMsg = '，已触发硬件重扫' } else { $scanMsg = ('，硬件重扫没成功（退出码 ' + $LASTEXITCODE + '）') }
    } catch { $scanMsg = '，硬件重扫命令在本机不可用（老版本系统没有这个命令）' }

    # 端点构建器会重建所有音频端点；它重启后 Audiosrv 可能跟着停，所以再确认一次
    $svcMsg = ''
    try {
        Restart-Service -Name AudioEndpointBuilder -Force -ErrorAction Stop
        try {
            $s = Get-Service -Name Audiosrv -ErrorAction Stop
            if ($s.Status -ne 'Running') { Start-Service -Name Audiosrv -ErrorAction Stop }
        } catch { }
        $svcMsg = '，音频服务已重启'
    } catch {
        try { Restart-Service -Name Audiosrv -Force -ErrorAction Stop; $svcMsg = '，音频服务已重启' } catch { $svcMsg = '，音频服务重启失败，改动可能要重启电脑才生效' }
    }

    $txt = ('已重新加载 {0} 个声卡设备' -f $ok)
    if ($fail -gt 0) {
        $txt += ('，{0} 个重载失败' -f $fail)
        if ($failNames.Count -gt 0) { $txt += ('（' + ($failNames -join '、') + '）') }
    }
    $txt += $scanMsg + $svcMsg

    # 回读：等枚举稳定下来再判一次，给的是真实结论
    Start-Sleep -Seconds 6
    $after = @()
    try { $after = @(Get-PnpDevice -Class MEDIA -ErrorAction Stop | Where-Object { Test-DevTrouble $_ }) } catch { }
    if ($after.Count -eq 0) {
        $txt += '。回读确认：这些声卡设备状态已恢复正常，可以再体检复核'
    } else {
        $names = ($after | ForEach-Object { $_.FriendlyName + '(' + [string]$_.Status + '/' + [string]$_.Problem + ')' }) -join '；'
        $txt += ('。回读确认：仍有 ' + $after.Count + ' 个是异常状态（' + $names + '），命令行重载修不好这类问题，')
        $txt += '说明驱动没装好或已损坏：到设备管理器 →「声音、视频和游戏控制器」→ 右键该设备 → 更新驱动程序（不行就先卸载再重启让系统重装）；主板声卡建议用主板厂商的音频驱动包覆盖安装一次'
    }
    if ($manual.Count -gt 0) {
        $mn = ($manual | ForEach-Object { $_.FriendlyName }) -join '、'
        $txt += ('。另有 ' + $manual.Count + ' 个属于缺驱动/安装失败（' + $mn + '），命令行修不了，必须在设备管理器里更新或重装驱动')
    }
    return $txt
}

# 关闭网卡节能：执行后一定回读，没生效就直说，不假装成功
function Repair-AdapterPowerManagement {
    $n = $Script:PrimaryAdapterName
    if (-not $n) {
        try { $n = [string](Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1).Name } catch { }
    }
    if (-not $n -or $n -eq '') { return '没找到正在使用的网卡，这一项需要先确认网卡正常连接' }

    $err = ''
    try { Disable-NetAdapterPowerManagement -Name $n -NoRestart -Confirm:$false -ErrorAction Stop } catch { $err = $_.Exception.Message }
    Start-Sleep -Milliseconds 600

    $after = ''
    try { $after = [string](Get-NetAdapterPowerManagement -Name $n -ErrorAction Stop).AllowComputerToTurnOffDevice } catch { }

    if ($after -eq '') {
        $t = '命令已经执行，但读不到这块网卡的电源管理状态，无法确认是否生效。'
        if ($err -ne '') { $t += ('系统返回：' + $err + '。') }
        $t += '请到设备管理器 → 网络适配器 → 右键这块网卡 → 属性 →「电源管理」页，手动确认「允许计算机关闭此设备以节约电源」已取消勾选。'
        return $t
    }

    if ($after -match '^1$|Enabled|启用|True') {
        $t = ('命令已执行，但网卡「允许关闭此设备」仍是 {0}，没能生效。' -f $after)
        if ($err -ne '') { $t += ('系统返回：' + $err + '。') }
        $t += '这块网卡的驱动可能不支持命令行关闭，请到设备管理器 → 网络适配器 → 右键该网卡 → 属性 → 「电源管理」页，取消勾选「允许计算机关闭此设备以节约电源」后确定。'
        return $t
    }
    return ('已关闭网卡节能，当前 AllowComputerToTurnOffDevice = {0}' -f $after)
}

# ===================== WASAPI 音频接口（读取音量/静音/实时电平） =====================
$Script:WasapiSource = @'
using System;
using System.Runtime.InteropServices;

namespace LiveDoc
{
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    public class MMDeviceEnumeratorComObject
    {
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("A95664D2-9614-4F35-A746-DE8DB63617E6")]
    public interface IMMDeviceEnumerator
    {
        int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
        int GetDefaultAudioEndpoint(int dataFlow, int role, [MarshalAs(UnmanagedType.Interface)] out IMMDevice device);
        int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, [MarshalAs(UnmanagedType.Interface)] out IMMDevice device);
        int RegisterEndpointNotificationCallback(IntPtr client);
        int UnregisterEndpointNotificationCallback(IntPtr client);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("D666063F-1587-4E43-81F1-B948E807363F")]
    public interface IMMDevice
    {
        int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
        int OpenPropertyStore(int access, out IntPtr store);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        int GetState(out int state);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("5CDF2C82-841E-4546-9722-0CF74078229A")]
    public interface IAudioEndpointVolume
    {
        int RegisterControlChangeNotify(IntPtr n);
        int UnregisterControlChangeNotify(IntPtr n);
        int GetChannelCount(out int count);
        int SetMasterVolumeLevel(float level, IntPtr ctx);
        int SetMasterVolumeLevelScalar(float level, IntPtr ctx);
        int GetMasterVolumeLevel(out float level);
        int GetMasterVolumeLevelScalar(out float level);
        int SetChannelVolumeLevel(int ch, float level, IntPtr ctx);
        int SetChannelVolumeLevelScalar(int ch, float level, IntPtr ctx);
        int GetChannelVolumeLevel(int ch, out float level);
        int GetChannelVolumeLevelScalar(int ch, out float level);
        int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, IntPtr ctx);
        int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064")]
    public interface IAudioMeterInformation
    {
        int GetPeakValue(out float peak);
        int GetMeteringChannelCount(out int count);
        int GetChannelsPeakValues(int channelCount, [Out] float[] peakValues);
        int QueryHardwareSupport(out int mask);
    }

    public static class Api
    {
        private const int CLSCTX_ALL = 23;
        private static readonly Guid IID_Meter = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064");
        private static readonly Guid IID_Volume = new Guid("5CDF2C82-841E-4546-9722-0CF74078229A");

        private static IMMDevice GetDefault(int flow)
        {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
            IMMDevice dev = null;
            int hr = en.GetDefaultAudioEndpoint(flow, 0, out dev);
            if (hr != 0 || dev == null)
            {
                hr = en.GetDefaultAudioEndpoint(flow, 1, out dev);
            }
            if (hr != 0) return null;
            return dev;
        }

        private static object Activate(object obj, Guid iid)
        {
            IMMDevice dev = (IMMDevice)obj;
            Guid g = iid;
            object iface = null;
            int hr = dev.Activate(ref g, CLSCTX_ALL, IntPtr.Zero, out iface);
            if (hr != 0) return null;
            return iface;
        }

        public static int GetDeviceState(int flow)
        {
            try
            {
                IMMDevice dev = GetDefault(flow);
                if (dev == null) return -1;
                int st = 0;
                int hr = dev.GetState(out st);
                if (hr != 0) return -1;
                return st;
            }
            catch { return -1; }
        }

        public static int GetMuteState(int flow)
        {
            try
            {
                IMMDevice dev = GetDefault(flow);
                if (dev == null) return -1;
                object o = Activate(dev, IID_Volume);
                if (o == null) return -1;
                bool m = false;
                int hr = ((IAudioEndpointVolume)o).GetMute(out m);
                if (hr != 0) return -1;
                return m ? 1 : 0;
            }
            catch { return -1; }
        }

        public static double GetVolumePercent(int flow)
        {
            try
            {
                IMMDevice dev = GetDefault(flow);
                if (dev == null) return -1.0;
                object o = Activate(dev, IID_Volume);
                if (o == null) return -1.0;
                float v = 0f;
                int hr = ((IAudioEndpointVolume)o).GetMasterVolumeLevelScalar(out v);
                if (hr != 0) return -1.0;
                return v * 100.0;
            }
            catch { return -1.0; }
        }

        public static int SetMuteState(int flow, int mute)
        {
            try
            {
                IMMDevice dev = GetDefault(flow);
                if (dev == null) return -1;
                object o = Activate(dev, IID_Volume);
                if (o == null) return -2;
                int hr = ((IAudioEndpointVolume)o).SetMute(mute == 1, IntPtr.Zero);
                return hr == 0 ? 0 : -3;
            }
            catch { return -9; }
        }

        public static int SetVolumePercent(int flow, int pct)
        {
            try
            {
                IMMDevice dev = GetDefault(flow);
                if (dev == null) return -1;
                object o = Activate(dev, IID_Volume);
                if (o == null) return -2;
                float v = pct / 100f;
                int hr = ((IAudioEndpointVolume)o).SetMasterVolumeLevelScalar(v, IntPtr.Zero);
                return hr == 0 ? 0 : -3;
            }
            catch { return -9; }
        }

        public static double GetPeak(int flow)
        {
            try
            {
                IMMDevice dev = GetDefault(flow);
                if (dev == null) return -1.0;
                object o = Activate(dev, IID_Meter);
                if (o == null) return -1.0;
                float p = 0f;
                int hr = ((IAudioMeterInformation)o).GetPeakValue(out p);
                if (hr != 0) return -1.0;
                return p;
            }
            catch { return -1.0; }
        }
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2")]
    public interface IAudioClient
    {
        int Initialize(int shareMode, uint streamFlags, long hnsBufferDuration, long hnsPeriodicity, IntPtr format, IntPtr sessionGuid);
        int GetBufferSize(out uint frames);
        int GetStreamLatency(out long latency);
        int GetCurrentPadding(out uint frames);
        int IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);
        int GetMixFormat(out IntPtr format);
        int GetDevicePeriod(out long defaultPeriod, out long minimumPeriod);
        int Start();
        int Stop();
        int Reset();
        int SetEventHandle(IntPtr handle);
        int GetService(ref Guid iid, out IntPtr ppv);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317")]
    public interface IAudioCaptureClient
    {
        int GetBuffer(out IntPtr data, out uint frames, out uint flags, out ulong devicePosition, out ulong qpcPosition);
        int ReleaseBuffer(uint frames);
        int GetNextPacketSize(out uint frames);
    }

    public class MicMeter
    {
        private IAudioClient client;
        private IAudioCaptureClient cap;
        private int channels = 2;
        private int bits = 32;
        private bool isFloat = true;
        private bool started = false;
        private string err = "";
        public int LastFramesRead = 0;

        public string LastError { get { return err; } }
        public bool IsOpen { get { return started; } }

        public bool Open(int flow)
        {
            try
            {
                IMMDeviceEnumerator en = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
                IMMDevice dev = null;
                int hr = en.GetDefaultAudioEndpoint(flow, 0, out dev);
                if (hr != 0 || dev == null) hr = en.GetDefaultAudioEndpoint(flow, 1, out dev);
                if (hr != 0 || dev == null) { err = "找不到默认设备"; return false; }

                Guid iidClient = new Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2");
                object o = null;
                hr = dev.Activate(ref iidClient, 23, IntPtr.Zero, out o);
                if (hr != 0 || o == null) { err = "无法激活音频会话 (HRESULT=0x" + hr.ToString("X8") + ")"; return false; }
                client = (IAudioClient)o;

                IntPtr fmt;
                hr = client.GetMixFormat(out fmt);
                if (hr != 0 || fmt == IntPtr.Zero) { err = "读不到设备音频格式"; return false; }

                int tag = (ushort)Marshal.ReadInt16(fmt, 0);
                channels = Marshal.ReadInt16(fmt, 2);
                bits = Marshal.ReadInt16(fmt, 14);
                if (channels <= 0) channels = 1;

                if (tag == 3) isFloat = true;
                else if (tag == 1) isFloat = false;
                else if (tag == 0xFFFE)
                {
                    int sub = (ushort)Marshal.ReadInt16(fmt, 24);
                    isFloat = (sub == 3);
                }

                hr = client.Initialize(0, 0, 5000000L, 0L, fmt, IntPtr.Zero);
                if (hr != 0)
                {
                    err = (hr == unchecked((int)0x8889000A) || hr == unchecked((int)0x88890017))
                        ? "设备被独占占用（直播软件开了独占模式），先在软件里改成共享模式"
                        : "打开录音流失败 (HRESULT=0x" + hr.ToString("X8") + ")";
                    client = null;
                    return false;
                }

                Guid iidCap = new Guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317");
                IntPtr pCap;
                hr = client.GetService(ref iidCap, out pCap);
                if (hr != 0 || pCap == IntPtr.Zero) { err = "拿不到采集接口"; return false; }
                cap = (IAudioCaptureClient)Marshal.GetObjectForIUnknown(pCap);
                Marshal.Release(pCap);

                hr = client.Start();
                if (hr != 0) { err = "启动采集失败 (HRESULT=0x" + hr.ToString("X8") + ")"; return false; }

                started = true;
                return true;
            }
            catch (Exception ex)
            {
                err = ex.Message;
                return false;
            }
        }

        public float ReadPeak()
        {
            if (!started) return -1f;
            float peak = 0f;
            LastFramesRead = 0;
            try
            {
                int guard = 0;
                while (guard < 300)
                {
                    guard++;
                    uint next = 0;
                    if (cap.GetNextPacketSize(out next) != 0) break;
                    if (next == 0) break;

                    IntPtr data; uint frames; uint flags; ulong dp; ulong qp;
                    if (cap.GetBuffer(out data, out frames, out flags, out dp, out qp) != 0) break;

                    if (frames > 0 && data != IntPtr.Zero && (flags & 2) == 0)
                    {
                        int n = (int)frames * channels;
                        if (isFloat)
                        {
                            float[] buf = new float[n];
                            Marshal.Copy(data, buf, 0, n);
                            for (int i = 0; i < n; i++) { float a = buf[i]; if (a < 0) a = -a; if (a > peak) peak = a; }
                        }
                        else if (bits == 16)
                        {
                            short[] buf = new short[n];
                            Marshal.Copy(data, buf, 0, n);
                            for (int i = 0; i < n; i++) { float a = buf[i] / 32768f; if (a < 0) a = -a; if (a > peak) peak = a; }
                        }
                        else
                        {
                            int[] buf = new int[n];
                            Marshal.Copy(data, buf, 0, n);
                            for (int i = 0; i < n; i++) { float a = buf[i] / 2147483648f; if (a < 0) a = -a; if (a > peak) peak = a; }
                        }
                        LastFramesRead += (int)frames;
                    }
                    cap.ReleaseBuffer(frames);
                }
                if (peak > 1f) peak = 1f;
            }
            catch { }
            return peak;
        }

        public void Close()
        {
            try { if (client != null && started) client.Stop(); } catch { }
            started = false;
            try { if (cap != null) Marshal.ReleaseComObject(cap); } catch { }
            cap = null;
            try { if (client != null) Marshal.ReleaseComObject(client); } catch { }
            client = null;
        }
    }

    public static class WinInfo
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

        [DllImport("user32.dll")]
        private static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
        [DllImport("user32.dll")]
        private static extern bool IsZoomed(IntPtr hWnd);
        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);

        public static int[] GetRect(IntPtr h)
        {
            try
            {
                RECT r = new RECT();
                if (!GetWindowRect(h, out r)) return null;
                return new int[] { r.Left, r.Top, r.Right, r.Bottom };
            }
            catch { return null; }
        }

        public static int GetState(IntPtr h)
        {
            try
            {
                if (IsIconic(h)) return 2;
                if (IsZoomed(h)) return 1;
                return 0;
            }
            catch { return 0; }
        }
    }
}
'@

function Initialize-Wasapi {
    if ($Script:WasapiReady) { return $true }
    try {
        Add-Type -TypeDefinition $Script:WasapiSource -Language CSharp -ErrorAction Stop
        $Script:WasapiReady = $true
        Add-Log '音频接口初始化成功（可读写音量/静音/电平）'
        return $true
    } catch {
        # 类型已存在时也会走到这里
        try {
            $t = [LiveDoc.Api]
            $Script:WasapiReady = $true
            return $true
        } catch {
            $Script:WasapiReady = $false
            Add-Log ('音频接口初始化失败：' + $_.Exception.Message)
            return $false
        }
    }
}

# ===================== 网络检测 =====================
function Test-PingStats {
    param([string]$Target, [int]$Count = 4, [int]$TimeoutMs = 2000)
    $sent = 0; $recv = 0; $times = @()
    $ping = $null
    try { $ping = New-Object System.Net.NetworkInformation.Ping } catch { return $null }
    for ($i = 0; $i -lt $Count; $i++) {
        $sent++
        try {
            $reply = $ping.Send($Target, $TimeoutMs)
            if ($reply -and $reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                $recv++
                $times += $reply.RoundtripTime
            }
        } catch { }
    }
    $avg = $null; $max = $null
    if ($times.Count -gt 0) {
        $avg = [int](($times | Measure-Object -Average).Average)
        $max = [int](($times | Measure-Object -Maximum).Maximum)
    }
    $loss = [int]([math]::Round((($sent - $recv) / $sent) * 100, 0))
    return [pscustomobject]@{ Target = $Target; Sent = $sent; Recv = $recv; Loss = $loss; Avg = $avg; Max = $max }
}

function Test-TcpPort {
    param([string]$TargetHost, [int]$Port = 443, [int]$TimeoutMs = 3000)
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect($TargetHost, $Port, $null, $null)
        $done = $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($done -and $client.Connected) {
            try { $client.EndConnect($ar) } catch { }
            $client.Close()
            return $true
        }
        $client.Close()
        return $false
    } catch {
        if ($client) { try { $client.Close() } catch { } }
        return $false
    }
}

function Get-PrimaryGateway {
    try {
        $cfg = Get-NetIPConfiguration -ErrorAction Stop | Where-Object { $_.IPv4DefaultGateway -ne $null }
        foreach ($c in $cfg) {
            $gw = $c.IPv4DefaultGateway.NextHop
            if ($gw) { return $gw }
        }
    } catch { }
    return $null
}

function Get-IpPrefix {
    # 取网段前缀做匹配：IPv4 比前 3 字节，IPv6 比前 8 字节（/64）。
    # 用途：把"你此刻在连的 IP"归到"哪个平台域名的解析结果"上——CDN 地址没有反向域名，只能这么认。
    param([string]$Ip)
    try {
        $addr = [System.Net.IPAddress]::Parse($Ip)
        $bytes = $addr.GetAddressBytes()
        if ($addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
            return ('v4:' + (($bytes[0..2]) -join '.'))
        }
        return ('v6:' + (($bytes[0..7]) -join '.'))
    } catch { return $null }
}

# =====================================================================
#  诊断修复：在线 ping / 在线 tcping / 网站测速 / 路由追踪 MTR / DNS 记录查询
#  这五个函数既给界面用，也给命令行用（exe -diag ping -target xxx）
# =====================================================================

function Diag-UiPump {
    param($On)
    if ($On) { try { [System.Windows.Forms.Application]::DoEvents() } catch { } }
}

function Diag-CleanTarget {
    # 把 https://live.douyin.com/xxx 这种网址剥成主机名；带 :端口 的也剥掉端口
    param([string]$Target)
    $t = ($Target + '').Trim()
    if (-not $t) { return '' }
    $t = $t -replace '^(?i)(https?|tcp|rtmp|rtmps)://', ''
    $t = $t -replace '^//', ''
    $t = $t -replace '/.*$', ''
    if ($t -match '^\[(.+)\]:\d+$') { return $Matches[1] }
    if ($t -match '^([^:]+):\d+$') { return $Matches[1] }
    return $t
}

function Invoke-DiagPing {
    param([string]$Target, [int]$Count = 6, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $dst = Diag-CleanTarget $Target
    if (-not $dst) {
        [void]$out.Add('先在「目标」里填个 IP 或域名，比如 223.5.5.5，或者 live.douyin.com')
        return $out
    }
    if ($Count -lt 1) { $Count = 6 }
    if ($Count -gt 30) { $Count = 30 }

    $addrs = @()
    try { $addrs = @([System.Net.Dns]::GetHostAddresses($dst)) } catch { }
    if ($addrs.Count -eq 0) {
        [void]$out.Add('解析失败：' + $dst + ' 没解析出 IP。检查拼写；如果这台机器连域名都解析不了，先看 DNS 那一项。')
        return $out
    }
    $addrAll = @($addrs | ForEach-Object { $_.IPAddressToString })
    $addrShow = (($addrAll | Select-Object -First 3) -join '、')
    if ($addrAll.Count -gt 3) { $addrShow = $addrShow + ' 等共 ' + $addrAll.Count + ' 个地址' }
    [void]$out.Add('目标：' + $dst + '   →   ' + $addrShow)
    [void]$out.Add('发 ' + $Count + ' 个包，每个超时 1500ms')
    [void]$out.Add('')

    $p = New-Object System.Net.NetworkInformation.Ping
    $rtts = @()
    $lost = 0
    $t0 = Get-Date
    for ($i = 1; $i -le $Count; $i++) {
        $rep = $null
        try { $rep = $p.Send($dst, 1500) } catch { }
        if ($rep -ne $null -and $rep.Status -eq 'Success') {
            $ms = [int]$rep.RoundtripTime
            $rtts += $ms
            [void]$out.Add(('  第 ' + $i.ToString().PadLeft(2) + ' 包   来自 ' + $rep.Address.IPAddressToString.PadRight(16) + '  ' + $ms.ToString().PadLeft(4) + ' ms'))
        } else {
            $lost++
            $why = '超时'
            if ($rep -ne $null) { $why = $rep.Status.ToString() }
            [void]$out.Add(('  第 ' + $i.ToString().PadLeft(2) + ' 包   无响应（' + $why + '）'))
        }
        Diag-UiPump $Yield
        if ($i -lt $Count) { Start-Sleep -Milliseconds 200 }
    }
    $used = ((Get-Date) - $t0).TotalMilliseconds

    [void]$out.Add('')
    $ok = $Count - $lost
    if ($ok -gt 0) {
        $mn = ($rtts | Measure-Object -Minimum).Minimum
        $mx = ($rtts | Measure-Object -Maximum).Maximum
        $av = [int](($rtts | Measure-Object -Average).Average)
        $jit = 0
        if ($rtts.Count -ge 2) {
            $sum = 0
            for ($k = 1; $k -lt $rtts.Count; $k++) { $sum += [Math]::Abs($rtts[$k] - $rtts[$k - 1]) }
            $jit = [int]($sum / ($rtts.Count - 1))
        }
        $lossPct = [int](100 * $lost / $Count)
        [void]$out.Add(('结果：收到 ' + $ok + '/' + $Count + '    丢包 ' + $lossPct + '%'))
        [void]$out.Add(('延迟：最快 ' + $mn + ' ms    平均 ' + $av + ' ms    最慢 ' + $mx + ' ms    抖动 ' + $jit + ' ms'))
        $verdict = ''
        if ($lossPct -ge 20 -or $av -ge 200) { $verdict = '差 —— 直播会卡、掉帧，优先查这一跳和 WiFi' }
        elseif ($lossPct -ge 5 -or $av -ge 100) { $verdict = '一般 —— 能开播，但高峰期容易掉帧' }
        elseif ($av -ge 60) { $verdict = '及格 —— 720p 没问题，1080p 若还开高码率会有压力' }
        else { $verdict = '好 —— 这个延迟和丢包对直播很友好' }
        [void]$out.Add('判断：' + $verdict)
        if ($jit -ge 30) { [void]$out.Add('注意：抖动偏大（' + $jit + ' ms），说明链路不稳，别人的网络波动会直接爬到你的画面上') }
    } else {
        [void]$out.Add('结果：全丢。这台机器现在 ping 不通 ' + $dst + '（也许对方禁 ping，也许本地断网）')
    }
    [void]$out.Add(('本次用时 ' + [int]($used / 1000) + ' 秒'))
    return $out
}

function Invoke-DiagTcping {
    param([string]$Target, [int]$Port = 0, [int]$Count = 6, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $raw = ($Target + '').Trim()
    $raw = $raw -replace '^(?i)(https?|tcp|rtmp|rtmps)://', ''
    $raw = $raw -replace '/.*$', ''
    $dst = $raw
    if ($raw -match '^\[(.+)\]:(\d+)$') { $dst = $Matches[1]; if ($Port -le 0) { $Port = [int]$Matches[2] } }
    elseif ($raw -match '^([^:]+):(\d+)$') { $dst = $Matches[1]; if ($Port -le 0) { $Port = [int]$Matches[2] } }
    if (-not $dst) {
        [void]$out.Add('先在「目标」里填个 IP 或域名，比如 live.douyin.com，端口填 443 或 1935')
        return $out
    }
    if ($Port -le 0) { $Port = 443 }
    if ($Count -lt 1) { $Count = 6 }
    if ($Count -gt 30) { $Count = 30 }

    [void]$out.Add('目标：' + $dst + ':' + $Port + '   （测 TCP 能不能连上、握手多久）')
    if ($Port -eq 1935) { [void]$out.Add('端口 1935 是 RTMP 推流口，连不上说明推流服务器或本地防火墙有问题') }
    if ($Port -eq 443) { [void]$out.Add('端口 443 是 HTTPS，网页开播、抖音后台走这个口') }
    [void]$out.Add('')

    $rtts = @()
    $fail = 0
    for ($i = 1; $i -le $Count; $i++) {
        $c = New-Object System.Net.Sockets.TcpClient
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $ok = $false
        $err = ''
        try {
            $c.NoDelay = $true
            $task = $c.ConnectAsync($dst, $Port)
            $ok = $task.Wait(3000)
            if (-not $ok) { $err = '连接超时（3 秒）' }
        } catch {
            $ok = $false
            $err = $_.Exception.Message
            if ($err -match '拒绝|refused') { $err = '端口拒绝连接（对方没开这个端口，或被防火墙挡了）' }
        }
        $sw.Stop()
        $ms = [int]$sw.Elapsed.TotalMilliseconds
        try { $c.Close() } catch { }

        if ($ok) {
            $rtts += $ms
            [void]$out.Add(('  第 ' + $i.ToString().PadLeft(2) + ' 次   连接成功   ' + $ms.ToString().PadLeft(5) + ' ms'))
        } else {
            $fail++
            [void]$out.Add(('  第 ' + $i.ToString().PadLeft(2) + ' 次   失败：' + $err))
        }
        Diag-UiPump $Yield
        if ($i -lt $Count) { Start-Sleep -Milliseconds 200 }
    }

    [void]$out.Add('')
    if ($rtts.Count -gt 0) {
        $mn = ($rtts | Measure-Object -Minimum).Minimum
        $mx = ($rtts | Measure-Object -Maximum).Maximum
        $av = [int](($rtts | Measure-Object -Average).Average)
        [void]$out.Add(('结果：成功 ' + $rtts.Count + '/' + $Count + '    最快 ' + $mn + ' ms    平均 ' + $av + ' ms    最慢 ' + $mx + ' ms'))
        if ($fail -gt 0) { [void]$out.Add('注意：有 ' + $fail + ' 次没连上，偶发失败比平均延迟更值得查（多半是路由器 / 运营商侧丢包）') }
        [void]$out.Add('说明：tcping 少了 DNS 解析这一步，比 ping 更接近「推流软件真的能连上服务器」的体验')
    } else {
        [void]$out.Add('结果：一次都没连上。检查：目标写对没、端口对不对、是不是被这台机器的防火墙或公司网络挡了')
    }
    return $out
}

function Invoke-DiagHttp {
    param([string]$Target, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $url = ($Target + '').Trim()
    if (-not $url) { $url = 'https://live.douyin.com/' }
    if ($url -notmatch '^(?i)https?://') { $url = 'https://' + $url }
    $uri = $null
    try { $uri = New-Object System.Uri($url) } catch { }
    if ($uri -eq $null -or -not $uri.Host) {
        [void]$out.Add('网址格式不对，写成 https://live.douyin.com/ 这种样子')
        return $out
    }
    $h = $uri.Host
    $p = $uri.Port
    $isSsl = $uri.Scheme -eq 'https'
    [void]$out.Add('网址：' + $uri.AbsoluteUri)
    [void]$out.Add('')

    # 1) DNS
    $dnsMs = -1
    $ips = @()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { $ips = @([System.Net.Dns]::GetHostAddresses($h)) } catch { }
    $sw.Stop()
    $dnsMs = [int]$sw.Elapsed.TotalMilliseconds
    if ($ips.Count -eq 0) {
        [void]$out.Add('DNS 解析失败（' + $dnsMs + ' ms）：这个域名在这台机器上解析不出来，先修 DNS')
        return $out
    }
    $ipAll = @($ips | ForEach-Object { $_.IPAddressToString })
    $ipShow = (($ipAll | Select-Object -First 3) -join '、')
    if ($ipAll.Count -gt 3) { $ipShow = $ipShow + ' 等共 ' + $ipAll.Count + ' 个地址' }
    [void]$out.Add(('  DNS 解析      ' + $dnsMs.ToString().PadLeft(6) + ' ms   → ' + $ipShow))
    Diag-UiPump $Yield

    # 2) TCP
    $tcpMs = -1
    $tcpOk = $false
    $tc = New-Object System.Net.Sockets.TcpClient
    try {
        $tc.NoDelay = $true
        $t0 = [System.Diagnostics.Stopwatch]::StartNew()
        $task = $tc.ConnectAsync($h, $p)
        $tcpOk = $task.Wait(4000)
        $t0.Stop()
        $tcpMs = [int]$t0.Elapsed.TotalMilliseconds
    } catch { }
    if (-not $tcpOk) {
        [void]$out.Add('  TCP 连接      失败：连不上 ' + $h + ':' + $p + '（端口被封、本机防火墙挡了，或者网络出口有问题）')
        try { $tc.Close() } catch { }
        return $out
    }
    [void]$out.Add(('  TCP 连接      ' + $tcpMs.ToString().PadLeft(6) + ' ms   → ' + $h + ':' + $p))
    Diag-UiPump $Yield

    # 3) TLS
    if ($isSsl) {
        $tlsMs = -1
        try {
            $cb = [System.Net.Security.RemoteCertificateValidationCallback] { param($s, $c, $ch, $e2) return $true }
            $ssl = New-Object System.Net.Security.SslStream($tc.GetStream(), $false, $cb)
            $t1 = [System.Diagnostics.Stopwatch]::StartNew()
            $ssl.AuthenticateAsClient($h)
            $t1.Stop()
            $tlsMs = [int]$t1.Elapsed.TotalMilliseconds
            $proto = $ssl.SslProtocol.ToString()
            if ($proto -eq 'Tls') { $proto = 'TLS 1.2（或更高）' }
            elseif ($proto -eq 'Ssl3') { $proto = 'SSL 3.0' }
            elseif ($proto -eq 'Tls11') { $proto = 'TLS 1.1' }
            elseif ($proto -eq 'Tls12') { $proto = 'TLS 1.2' }
            [void]$out.Add(('  TLS 握手      ' + $tlsMs.ToString().PadLeft(6) + ' ms   → ' + $proto + '，证书 ' + $ssl.RemoteCertificate.Subject))
            try { $ssl.Close() } catch { }
        } catch {
            [void]$out.Add('  TLS 握手      失败：' + $_.Exception.Message + '（证书校验或加密协商没通过，网页会打不开）')
        }
    }
    try { $tc.Close() } catch { }
    Diag-UiPump $Yield

    # 4) HTTP 请求（首字节 + 下载）
    $req = $null
    $resp = $null
    try {
        $req = [System.Net.WebRequest]::Create($url)
        $req.Method = 'GET'
        $req.Timeout = 12000
        $req.ReadWriteTimeout = 15000
        $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) LiveDoctor/' + $Script:Version
        $req.AllowAutoRedirect = $true
        $t2 = [System.Diagnostics.Stopwatch]::StartNew()
        $resp = $req.GetResponse()
        $t2.Stop()
        $ttfb = [int]$t2.Elapsed.TotalMilliseconds
        $status = ''
        try { $status = [int]$resp.StatusCode } catch { }
        [void]$out.Add(('  HTTP 首字节   ' + $ttfb.ToString().PadLeft(6) + ' ms   → 状态 ' + $status))

        $bytes = 0
        $stm = $resp.GetResponseStream()
        $buf = New-Object byte[] 8192
        $t3 = [System.Diagnostics.Stopwatch]::StartNew()
        $cap = 4000000
        while ($true) {
            $n = 0
            try { $n = $stm.Read($buf, 0, $buf.Length) } catch { break }
            if ($n -le 0) { break }
            $bytes += $n
            if ($bytes -ge $cap) { break }
            if ($t3.Elapsed.TotalSeconds -ge 6) { break }
            Diag-UiPump $Yield
        }
        $t3.Stop()
        $dlMs = [int]$t3.Elapsed.TotalMilliseconds
        if ($dlMs -lt 1) { $dlMs = 1 }
        $kb = [Math]::Round($bytes / 1024, 0)
        $kbs = [Math]::Round(($bytes / 1024) / ($dlMs / 1000), 0)
        $mbps = [Math]::Round(($bytes * 8 / 1000000) / ($dlMs / 1000), 2)
        [void]$out.Add(('  下载          ' + $dlMs.ToString().PadLeft(6) + ' ms   → 收到 ' + $kb + ' KB（只测这么多，不当下载器）'))
        [void]$out.Add(('  下载速度      ' + $kbs.ToString().PadLeft(6) + ' KB/s  ≈ ' + $mbps + ' Mbps'))
        [void]$out.Add('')
        $total = $dnsMs + $tcpMs
        if ($tlsMs -gt 0) { $total += $tlsMs }
        $total += $ttfb
        [void]$out.Add('打开这个网页大约要 ' + $total + ' ms（解析 + 连接 + 握手 + 首字节）')
        if ($mbps -ge 5) { [void]$out.Add('带宽参考：这次测到 ' + $mbps + ' Mbps，推 1080p（5~8 Mbps）够用') }
        elseif ($mbps -ge 2) { [void]$out.Add('带宽参考：这次测到 ' + $mbps + ' Mbps，推 720p 够用，1080p 会紧张') }
        else { [void]$out.Add('带宽参考：这次只有 ' + $mbps + ' Mbps，推流码率要压到 2 Mbps 以下，否则一定卡') }
        [void]$out.Add('说明：这是单个网页的实测，不等于你的上行带宽；要看真实上行，点「网页直播」里的上行推流速率那一项')
    } catch {
        [void]$out.Add('HTTP 请求失败：' + $_.Exception.Message)
        [void]$out.Add('常见原因：网站要登录/拦截脚本、证书不对、本机代理设置异常')
    } finally {
        try { if ($resp -ne $null) { $resp.Close() } } catch { }
    }
    return $out
}

function Invoke-DiagTrace {
    param([string]$Target, [int]$Samples = 3, [int]$MaxHop = 30, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $dst = Diag-CleanTarget $Target
    if (-not $dst) {
        [void]$out.Add('先在「目标」里填个 IP 或域名，比如 live.douyin.com')
        return $out
    }
    $addrObj = $null
    try {
        $all = @([System.Net.Dns]::GetHostAddresses($dst))
        foreach ($a in $all) { if ($a.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) { $addrObj = $a; break } }
        if ($addrObj -eq $null -and $all.Count -gt 0) { $addrObj = $all[0] }
    } catch { }
    if ($addrObj -eq $null) {
        [void]$out.Add('解析失败：' + $dst + ' 没解析出 IP')
        return $out
    }
    if ($Samples -lt 1) { $Samples = 3 }
    if ($Samples -gt 8) { $Samples = 8 }
    if ($MaxHop -lt 1) { $MaxHop = 30 }
    if ($MaxHop -gt 30) { $MaxHop = 30 }

    [void]$out.Add('路由追踪到 ' + $dst + '（' + $addrObj.IPAddressToString + '）')
    [void]$out.Add('每跳发 ' + $Samples + ' 个包，每包超时 1200ms，最多 ' + $MaxHop + ' 跳')
    [void]$out.Add('')
    [void]$out.Add('  跳  IP 地址                最快/平均/最慢 ms    丢包')

    $p = New-Object System.Net.NetworkInformation.Ping
    $buf = New-Object byte[] 32
    $dead = 0
    $reach = $false
    $usedHop = 0
    for ($ttl = 1; $ttl -le $MaxHop; $ttl++) {
        $rtts = @()
        $lost = 0
        $hopIp = ''
        $states = ''
        for ($s = 1; $s -le $Samples; $s++) {
            $rep = $null
            $st = ''
            try {
                $po = New-Object System.Net.NetworkInformation.PingOptions($ttl, $true)
                $rep = $p.Send($addrObj, 1200, $buf, $po)
            } catch { }
            if ($rep -ne $null) { $st = ([string]$rep.Status) }
            if ($st -eq 'Success') {
                $rtts += [int]$rep.RoundtripTime
                if ($rep.Address -ne $null) { $hopIp = $rep.Address.IPAddressToString }
                if ($hopIp -eq $addrObj.IPAddressToString) { $reach = $true }
            } elseif ($st -eq 'TtlExpired') {
                if ($rep.Address -ne $null) { $hopIp = $rep.Address.IPAddressToString }
                $rtts += [int]$rep.RoundtripTime
            } else {
                $lost++
                if ($states -eq '') { $states = $st } else { $states = $states + '/' + $st }
            }
            Diag-UiPump $Yield
            if ($s -lt $Samples) { Start-Sleep -Milliseconds 150 }
        }
        $usedHop = $ttl
        $probed = $false
        if ($rtts.Count -gt 0) {
            $mx0 = ($rtts | Measure-Object -Maximum).Maximum
            # TTL 超时回包的 RTT 在 Windows 上恒为 0，这样测不出真实延迟，所以对这一跳单独 ping 一次补真实数字
            if ($mx0 -le 0 -and $hopIp -ne '' -and $hopIp -ne $addrObj.IPAddressToString) {
                $probe = $null
                try { $probe = $p.Send($hopIp, 900) } catch { }
                if ($probe -ne $null -and ([string]$probe.Status) -eq 'Success') {
                    $rtts = @([int]$probe.RoundtripTime)
                    $probed = $true
                }
            }
            $mn = ($rtts | Measure-Object -Minimum).Minimum
            $mx = ($rtts | Measure-Object -Maximum).Maximum
            $av = [int](($rtts | Measure-Object -Average).Average)
            $mnS = [string]$mn; if ($mn -le 0) { $mnS = '<1' }
            $mxS = [string]$mx; if ($mx -le 0) { $mxS = '<1' }
            $avS = [string]$av; if ($av -le 0) { $avS = '<1' }
            $lp = [int](100 * $lost / $Samples)
            $lpS = $lp.ToString().PadLeft(3) + '%'
            if ($probed -and $lost -gt 0) { $lpS = '   -' }
            [void]$out.Add(('  ' + $ttl.ToString().PadLeft(2) + '  ' + $hopIp.PadRight(20) + ' ' + $mnS.PadLeft(4) + '/' + $avS.PadLeft(4) + '/' + $mxS.PadLeft(4) + ' ms    ' + $lpS))
            $dead = 0
        } else {
            [void]$out.Add(('  ' + $ttl.ToString().PadLeft(2) + '  *                       无响应（这一跳不回 ICMP，跳过，不代表断网）'))
            $dead++
            if ($dead -ge 10) {
                [void]$out.Add('')
                [void]$out.Add('连续 10 跳都没响应，停止。很多路由器/运营商不回 ICMP，这不等于网络断了；')
                [void]$out.Add('真正的判断看前面有响应的那几跳的延迟，以及 ping/tcping 能不能连上目标。')
                break
            }
        }
        if ($reach) { break }
    }
    [void]$out.Add('')
    [void]$out.Add('说明：丢包写「-」的跳，是它回的 TTL 超时包不带时间（Windows 已知现象），已单独 ping 补真实延迟，这跳的丢包率没意义就不算。')
    if ($reach) {
        [void]$out.Add('到达目标，共 ' + $usedHop + ' 跳。延迟主要看最后一跳的数字；哪一跳突然跳高，问题就出在那一段。')
    } else {
        [void]$out.Add('没走到目标就停了（' + $usedHop + ' 跳）。如果目标 ping / tcping 能连上，多半只是 ICMP 被挡，不影响直播。')
    }
    return $out
}

function Invoke-DiagDns {
    param([string]$Name, [string]$Type = '', $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $dst = Diag-CleanTarget $Name
    if (-not $dst) {
        [void]$out.Add('先在「目标」里填个域名，比如 live.douyin.com；类型留空就查 A / AAAA / CNAME / MX / TXT / NS')
        return $out
    }
    $types = @()
    if ($Type -and $Type.Trim()) {
        foreach ($x in $Type.Split(',')) { if ($x.Trim()) { $types += $x.Trim().ToUpper() } }
    } else {
        $types = @('A', 'AAAA', 'CNAME', 'MX', 'TXT', 'NS')
    }
    [void]$out.Add('查询域名：' + $dst + '    记录类型：' + ($types -join '、'))
    [void]$out.Add('')

    $hasCmd = $false
    try { if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) { $hasCmd = $true } } catch { }

    if ($hasCmd) {
        foreach ($ty in $types) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $recs = @()
            $err = ''
            try { $recs = @(Resolve-DnsName -Name $dst -Type $ty -ErrorAction Stop) } catch { $err = $_.Exception.Message }
            $sw.Stop()
            $ms = [int]$sw.Elapsed.TotalMilliseconds
            if ($recs.Count -eq 0) {
                [void]$out.Add(('  ' + $ty.PadRight(6) + ' 没有记录 / 查不到（' + $ms + ' ms）'))
            } else {
                $shown = 0
                foreach ($r in $recs) {
                    if (([string]$r.Type) -ne $ty) { continue }
                    $val = ''
                    if ($r.IPAddress) { $val = $r.IPAddress.ToString() }
                    elseif ($r.NameExchange) { $val = ($r.Preference.ToString() + '  ' + $r.NameExchange) }
                    elseif ($r.NameHost) { $val = $r.NameHost }
                    elseif ($r.Strings) { $val = ($r.Strings -join ' ') }
                    else { $val = ($r | Out-String).Trim() -replace "`r`n", ' ' }
                    $ttlTxt = ''
                    if ($r.TTL) { $ttlTxt = '   TTL ' + $r.TTL + 's' }
                    [void]$out.Add(('  ' + $ty.PadRight(6) + ' ' + $val + $ttlTxt))
                    $shown++
                }
                if ($shown -eq 0) {
                    [void]$out.Add(('  ' + $ty.PadRight(6) + ' 没有这种类型的记录'))
                }
            }
            Diag-UiPump $Yield
        }
    } else {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $ent = [System.Net.Dns]::GetHostEntry($dst)
            $sw.Stop()
            [void]$out.Add(('  A/AAAA  ' + (($ent.AddressList | ForEach-Object { $_.IPAddressToString }) -join '、') + '   （' + [int]$sw.Elapsed.TotalMilliseconds + ' ms）'))
        } catch {
            [void]$out.Add('  解析失败：' + $_.Exception.Message)
        }
    }
    [void]$out.Add('')
    [void]$out.Add('说明：这里查的是本机 DNS 服务器给出的记录，也就是你此刻真正会用的地址；')
    [void]$out.Add('如果某个平台解析出的 IP 和你在线连接的那个 IP 不在同一网段，说明你可能连到了别的地方。')
    return $out
}

function Test-DiagHostMatch {
    # 域名归并：忽略 www. 前缀，支持 a.com 与 b.a.com 这种父/子域匹配
    param([string]$A, [string]$B)
    $a = ($A + '').ToLower()
    $b = ($B + '').ToLower()
    if ($a.StartsWith('www.')) { $a = $a.Substring(4) }
    if ($b.StartsWith('www.')) { $b = $b.Substring(4) }
    if (-not $a -or -not $b) { return $false }
    if ($a -eq $b) { return $true }
    return ($a -like "*.$b" -or $b -like "*.$a")
}

function Resolve-DiagIPs {
    # 查 A/AAAA 记录；指定 Server 时走公共 DNS，否则走本机 DNS
    param([string]$Name, [string]$Server = '')
    $ips = New-Object System.Collections.Generic.List[string]
    $err = ''
    try {
        if ($Server) { $recs = @(Resolve-DnsName -Name $Name -Server $Server -Type A -ErrorAction Stop) }
        else { $recs = @(Resolve-DnsName -Name $Name -Type A -ErrorAction Stop) }
        foreach ($r in $recs) { if ($r.IPAddress) { [void]$ips.Add([string]$r.IPAddress) } }
    } catch { $err = $_.Exception.Message }
    try {
        if ($Server) { $recs6 = @(Resolve-DnsName -Name $Name -Server $Server -Type AAAA -ErrorAction Stop) }
        else { $recs6 = @(Resolve-DnsName -Name $Name -Type AAAA -ErrorAction Stop) }
        foreach ($r in $recs6) { if ($r.IPAddress) { [void]$ips.Add([string]$r.IPAddress) } }
    } catch { }
    return @{ Ips = @($ips | Sort-Object -Unique); Err = $err }
}

function Invoke-DiagHijack {
    # 域名劫持对照：hosts 写死 / 本机 DNS 与公共 DNS 都对不上 / HTTP 被跳转到陌生站点（只读）
    param([string]$Target, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $hname = Diag-CleanTarget $Target
    if (-not $hname) { $hname = 'live.douyin.com' }
    [void]$out.Add('目标域名：' + $hname)
    [void]$out.Add('对照：本机 DNS → 阿里 223.5.5.5 → 腾讯 119.29.29.29，再看 HTTP 有没有被跳转到陌生站点（只读，不改设置）')
    [void]$out.Add('')

    $fail = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]

    # 1. hosts 静态映射
    [void]$out.Add('① hosts 文件')
    $hostsHit = @()
    try {
        $hp = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
        if (Test-Path -LiteralPath $hp) {
            foreach ($hl in @(Get-Content -LiteralPath $hp -ErrorAction Stop)) {
                $line = $hl.Trim()
                if (-not $line -or $line.StartsWith('#')) { continue }
                $parts = $line -split '\s+'
                if ($parts.Count -ge 2) {
                    if (Test-DiagHostMatch $parts[1] $hname) { $hostsHit += ($parts[0] + '  ' + $parts[1]) }
                }
            }
        }
    } catch { }
    if ($hostsHit.Count -gt 0) {
        foreach ($h in $hostsHit) { [void]$out.Add('  命中  ' + $h) }
        [void]$fail.Add('hosts 把这个域名写死到了别的 IP，先看「系统修复 → 清 hosts 与可疑计划任务」')
    } else {
        [void]$out.Add('  没有 hosts 静态映射')
    }
    [void]$out.Add('')

    # 2. DNS 对照
    [void]$out.Add('② DNS 解析对照')
    $local = Resolve-DiagIPs $hname
    $ali = Resolve-DiagIPs $hname '223.5.5.5'
    $dnsp = Resolve-DiagIPs $hname '119.29.29.29'
    [void]$out.Add('  本机 DNS      → ' + $(if ($local.Ips.Count) { $local.Ips -join '、' } else { '解析失败：' + $local.Err }))
    [void]$out.Add('  阿里 DNS      → ' + $(if ($ali.Ips.Count) { $ali.Ips -join '、' } else { '不可用：' + $ali.Err }))
    [void]$out.Add('  腾讯 DNS      → ' + $(if ($dnsp.Ips.Count) { $dnsp.Ips -join '、' } else { '不可用：' + $dnsp.Err }))
    Diag-UiPump $Yield

    $pub = @($ali.Ips + $dnsp.Ips | Sort-Object -Unique)
    if ($local.Ips.Count -eq 0) {
        [void]$warn.Add('本机解析失败：先查本机 DNS 配置，或用「网络修复工具」刷 DNS 缓存')
    } elseif ($pub.Count -eq 0) {
        [void]$warn.Add('公共 DNS 对照没查通（出方向 53 端口可能被拦），这一步只能看本机解析')
    } else {
        $overlap = @($local.Ips | Where-Object { $pub -contains $_ })
        if ($overlap.Count -eq 0) {
            [void]$warn.Add('本机解析出的地址和两家公共 DNS 都对不上，疑似 DNS 劫持/污染；也可能是 CDN 就近节点差异，结合下面的跳转结果一起判断')
        } else {
            [void]$out.Add('  对照  本机地址与公共 DNS 有重合，解析方向基本一致')
        }
    }
    [void]$out.Add('')

    # 3. HTTP 跳转
    [void]$out.Add('③ HTTP 跳转')
    $url = 'https://' + $hname + '/'
    $resp = $null
    try {
        $req = [System.Net.WebRequest]::Create($url)
        $req.Method = 'GET'
        $req.Timeout = 8000
        $req.ReadWriteTimeout = 8000
        $req.AllowAutoRedirect = $false
        $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) LiveDoctor/' + $Script:Version
        $resp = $req.GetResponse()
        $code = 0
        try { $code = [int]$resp.StatusCode } catch { }
        $loc = ''
        try { $loc = [string]$resp.Headers['Location'] } catch { }
        [void]$out.Add('  状态  ' + $code + '    请求 ' + $url)
        if ($loc) {
            [void]$out.Add('  跳转  → ' + $loc)
            $locHost = ''
            try { $locHost = ([Uri]$loc).Host } catch { }
            if ($locHost -and -not (Test-DiagHostMatch $locHost $hname)) {
                [void]$fail.Add('HTTP 被跳转到陌生站点（' + $locHost + '），常见于运营商 DNS/HTTP 劫持或路由器被改')
            }
        } else {
            [void]$out.Add('  未发生 3xx 跳转，停留在原始域名')
        }
    } catch {
        [void]$out.Add('  请求失败：' + $_.Exception.Message)
        [void]$warn.Add('HTTPS 没探到，证书/403/超时都可能；可用「HTTP 头」「SSL 证书」再细看')
    } finally {
        try { if ($resp -ne $null) { $resp.Close() } } catch { }
    }
    [void]$out.Add('')

    # 4. 结论
    [void]$out.Add('④ 结论')
    if ($fail.Count -gt 0) {
        foreach ($f in $fail) { [void]$out.Add('  ✗ ' + $f) }
        [void]$out.Add('  说明：读 hosts、对照公共 DNS、抓跳转都是只读判断；真要清 hosts / 刷 DNS，去「系统修复」和「网络修复工具」里点对应按钮。')
    } elseif ($warn.Count -gt 0) {
        foreach ($w in $warn) { [void]$out.Add('  ! ' + $w) }
    } else {
        [void]$out.Add('  ✓ 解析一致、hosts 干净、无异常跳转，这一项暂未发现域名劫持迹象')
    }
    return $out
}

function Get-DiagPortName {
    param([int]$Port)
    switch ($Port) {
        21 { return 'FTP' }
        22 { return 'SSH' }
        23 { return 'Telnet' }
        25 { return 'SMTP' }
        53 { return 'DNS' }
        80 { return 'HTTP' }
        110 { return 'POP3' }
        143 { return 'IMAP' }
        443 { return 'HTTPS' }
        445 { return 'SMB 共享' }
        1433 { return 'SQL Server' }
        1935 { return 'RTMP 推流' }
        1936 { return 'RTMPS 推流' }
        3306 { return 'MySQL' }
        3389 { return '远程桌面' }
        3478 { return 'STUN/TURN 连麦' }
        5432 { return 'PostgreSQL' }
        6379 { return 'Redis' }
        8000 { return 'HTTP 备用' }
        8080 { return 'HTTP 代理/备用' }
        8443 { return 'HTTPS 备用' }
        9090 { return 'Web 管理面板' }
        default { return '' }
    }
}

function Invoke-DiagPort {
    # 端口扫描：一次并发测一串端口，看哪些开、哪些关
    param([string]$Target, [int]$Port = 0, [int]$TimeoutMs = 1200, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $dst = Diag-CleanTarget $Target
    if (-not $dst) { $dst = 'live.douyin.com' }
    $ports = @()
    if ($Port -gt 0) {
        $ports = @($Port)
    } else {
        $ports = @(21, 22, 25, 53, 80, 110, 143, 443, 445, 1433, 1935, 3306, 3389, 3478, 5432, 6379, 8000, 8080, 8443, 9090)
    }
    $ips = @()
    try { $ips = @([System.Net.Dns]::GetHostAddresses($dst)) } catch { }
    if ($ips.Count -eq 0) {
        [void]$out.Add('解析失败：' + $dst + ' 没解析出 IP，先查 DNS')
        return $out
    }
    [void]$out.Add('目标：' + $dst + '   →   ' + $ips[0].IPAddressToString)
    [void]$out.Add('测 ' + $ports.Count + ' 个端口，单个超时 ' + $TimeoutMs + ' ms（同时发起，总共约 1~2 秒）')
    [void]$out.Add('')

    $items = New-Object System.Collections.ArrayList
    foreach ($p in $ports) {
        $c = $null
        $ar = $null
        try {
            $c = New-Object System.Net.Sockets.TcpClient
            $c.NoDelay = $true
            $ar = $c.BeginConnect($dst, $p, $null, $null)
        } catch { $c = $null; $ar = $null }
        [void]$items.Add(@{ P = $p; C = $c; A = $ar; Ok = $false })
    }
    Diag-UiPump $Yield

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($it in $items) {
        if ($it.C -ne $null -and $it.A -ne $null) {
            $left = $TimeoutMs - [int]$sw.Elapsed.TotalMilliseconds
            if ($left -lt 60) { $left = 60 }
            if ($it.A.AsyncWaitHandle.WaitOne($left, $false)) {
                try {
                    $it.C.EndConnect($it.A)
                    if ($it.C.Connected) { $it.Ok = $true }
                } catch { }
            }
        }
        try { if ($it.C -ne $null) { $it.C.Close() } } catch { }
    }
    $sw.Stop()
    Diag-UiPump $Yield

    $openCount = 0
    foreach ($it in $items) {
        $name = Get-DiagPortName $it.P
        $tail = ''
        if ($name) { $tail = '  ' + $name }
        if ($it.Ok) {
            $openCount++
            [void]$out.Add('  ' + ([string]$it.P).PadRight(6) + '开放      ' + $tail)
        } else {
            [void]$out.Add('  ' + ([string]$it.P).PadRight(6) + '关闭/被挡  ' + $tail)
        }
    }
    [void]$out.Add('')
    [void]$out.Add('小结：' + $ports.Count + ' 个端口里开放 ' + $openCount + ' 个，总用时 ' + [int]$sw.Elapsed.TotalMilliseconds + ' ms')
    if ($Port -le 0) {
        if ($openCount -eq 0) {
            [void]$out.Add('一个都没开：目标可能限了来源 IP，或者本机出口被防火墙/代理挡住。先用「在线 TCPing」单测 443 复核')
        } else {
            [void]$out.Add('注意：CDN 节点一般只对外开 80/443，其他口显示「关闭」不代表有故障（1935 关闭也很正常）')
            [void]$out.Add('      判断推流能不能通，要用开播工具里那条 rtmp:// 推流地址单独测，别拿直播网页的域名测')
        }
    }
    return $out
}

function Test-DiagCertName {
    # 证书名匹配：支持 *.douyin.com 这种通配（只匹配一级）
    param([string]$Pattern, [string]$HostName)
    if (-not $Pattern) { return $false }
    if (-not $HostName) { return $false }
    $pt = $Pattern.Trim().ToLower()
    $hn = $HostName.Trim().ToLower()
    if ($pt -eq $hn) { return $true }
    if ($pt.StartsWith('*.')) {
        $suffix = $pt.Substring(1)
        if ($hn.EndsWith($suffix)) {
            $left = $hn.Substring(0, $hn.Length - $suffix.Length)
            if ($left.Length -gt 0) {
                if (-not $left.Contains('.')) { return $true }
            }
        }
    }
    return $false
}

function Invoke-DiagSsl {
    # SSL 证书检查：到期没有、发给谁、域名对不对得上
    param([string]$Target, [int]$Port = 0, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $dst = Diag-CleanTarget $Target
    if (-not $dst) { $dst = 'live.douyin.com' }
    if ($Port -le 0) { $Port = 443 }
    [void]$out.Add('检查：' + $dst + ':' + $Port)
    [void]$out.Add('')

    $tc = $null
    $ssl = $null
    try {
        $tc = New-Object System.Net.Sockets.TcpClient
        $tc.NoDelay = $true
        $t = $tc.ConnectAsync($dst, $Port)
        if (-not $t.Wait(5000)) {
            [void]$out.Add('连不上 ' + $dst + ':' + $Port + '（端口没开或被挡），证书就查不了')
            try { $tc.Close() } catch { }
            return $out
        }
        Diag-UiPump $Yield
        $cb = [System.Net.Security.RemoteCertificateValidationCallback] { param($s, $c, $ch, $e2) return $true }
        $ssl = New-Object System.Net.Security.SslStream($tc.GetStream(), $false, $cb)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $ssl.AuthenticateAsClient($dst)
        $sw.Stop()
        $proto = [string]$ssl.SslProtocol
        if ($proto -eq 'Tls') { $proto = 'TLS 1.2（或更高）' }
        elseif ($proto -eq 'Tls11') { $proto = 'TLS 1.1' }
        elseif ($proto -eq 'Tls12') { $proto = 'TLS 1.2' }
        elseif ($proto -eq 'Tls13') { $proto = 'TLS 1.3' }
        elseif ($proto -eq 'Ssl3') { $proto = 'SSL 3.0（不安全）' }
        [void]$out.Add('握手：' + $proto + '，用时 ' + [int]$sw.Elapsed.TotalMilliseconds + ' ms，加密套件 ' + [string]$ssl.CipherAlgorithm + '（' + $ssl.CipherStrength + ' 位）')

        $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)
        [void]$out.Add('')
        [void]$out.Add('主题  ' + $cert.Subject)
        [void]$out.Add('颁发  ' + $cert.Issuer)
        [void]$out.Add('生效  ' + $cert.NotBefore.ToString('yyyy-MM-dd HH:mm'))
        [void]$out.Add('到期  ' + $cert.NotAfter.ToString('yyyy-MM-dd HH:mm'))

        $now = Get-Date
        $left = [int]($cert.NotAfter - $now).TotalDays
        if ($left -lt 0) {
            [void]$out.Add('剩余  ！已过期 ' + [Math]::Abs($left) + ' 天')
        } elseif ($left -le 15) {
            [void]$out.Add('剩余  ！只剩 ' + $left + ' 天，该换证书了')
        } else {
            [void]$out.Add('剩余  ' + $left + ' 天')
        }

        $san = ''
        foreach ($ext in $cert.Extensions) {
            if ($ext.Oid -ne $null -and $ext.Oid.Value -eq '2.5.29.17') {
                $san = $ext.Format($false)
            }
        }
        $names = @()
        if ($san) {
            foreach ($m1 in [regex]::Matches($san, 'DNS Name=([^,\r\n]+)')) {
                $v1 = $m1.Groups[1].Value.Trim()
                if ($v1) { $names += $v1 }
            }
            if ($names.Count -eq 0) {
                foreach ($piece in ($san -split ',')) {
                    $v1 = $piece.Trim()
                    $v1 = $v1 -replace 'DNS Name=', ''
                    if ($v1) { $names += $v1 }
                }
            }
        }
        if ($names.Count -gt 0) { [void]$out.Add('域名  ' + ($names -join '  ')) }
        $hit = $false
        foreach ($nm in $names) {
            if (Test-DiagCertName -Pattern $nm -HostName $dst) { $hit = $true }
        }
        if (-not $hit) {
            $cn = ''
            if ($cert.Subject -match 'CN=([^,]+)') { $cn = $Matches[1] }
            if ($cn) { if (Test-DiagCertName -Pattern $cn -HostName $dst) { $hit = $true } }
        }
        if ($names.Count -gt 0) {
            if ($hit) { [void]$out.Add('匹配  ' + $dst + ' 在证书覆盖范围内，正常') }
            else { [void]$out.Add('匹配  ！证书里没有 ' + $dst + '，浏览器会报「证书与域名不符」') }
        } else {
            [void]$out.Add('匹配  证书里没读到域名列表，只能按主题里的 CN 判断')
        }
        [void]$out.Add('指纹  ' + $cert.Thumbprint)
        Diag-UiPump $Yield

        try {
            $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
            $chainOk = $chain.Build($cert)
            if ($chainOk) {
                [void]$out.Add('链验  通过（中间证书齐全，系统信任这家 CA）')
            } else {
                $why = @()
                foreach ($st in $chain.ChainStatus) { $why += ([string]$st.Status + '：' + $st.StatusInformation.Trim()) }
                [void]$out.Add('链验  ！没通过：' + (($why | Select-Object -First 3) -join '；'))
                [void]$out.Add('      常见原因：本机时间不对、系统根证书太旧、公司网络在做 HTTPS 拦截')
            }
        } catch { }

        [void]$out.Add('')
        if ($left -lt 0) { [void]$out.Add('结论：证书已过期，网页会直接打不开，必须让网站方换证书') }
        elseif (-not $hit -and $names.Count -gt 0) { [void]$out.Add('结论：证书域名对不上，多半是 CDN 配错或你在走代理，先关代理重试') }
        elseif ($left -le 15) { [void]$out.Add('结论：证书快到期了，虽然现在还能用，但直播中途过期会直接断') }
        else { [void]$out.Add('结论：证书正常，加密协商也没问题') }
    } catch {
        [void]$out.Add('检查失败：' + $_.Exception.Message)
        [void]$out.Add('常见原因：目标不是 HTTPS 端口、被中间设备拦截、本机 TLS 设置被改过')
    } finally {
        try { if ($ssl -ne $null) { $ssl.Close() } } catch { }
        try { if ($tc -ne $null) { $tc.Close() } } catch { }
    }
    return $out
}

function Invoke-DiagHeader {
    # HTTP 响应头：状态码、跳转、CDN 节点、服务端，排查「网页打不开/被劫持」
    param([string]$Target, [int]$Port = 0, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $url = ($Target + '').Trim()
    if (-not $url) { $url = 'https://live.douyin.com/' }
    if ($url -notmatch '^(?i)https?://') { $url = 'https://' + $url }
    if ($Port -gt 0 -and $Port -ne 80 -and $Port -ne 443) {
        try {
            $u0 = New-Object System.Uri($url)
            $url = $u0.Scheme + '://' + $u0.Host + ':' + $Port + $u0.PathAndQuery
        } catch { }
    }
    [void]$out.Add('请求：' + $url)
    [void]$out.Add('')

    $resp = $null
    try {
        $req = [System.Net.WebRequest]::Create($url)
        $req.Method = 'GET'
        $req.Timeout = 9000
        $req.ReadWriteTimeout = 9000
        $req.AllowAutoRedirect = $false
        $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) LiveDoctor/' + $Script:Version
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $resp = $req.GetResponse()
        $sw.Stop()
        $code = 0
        try { $code = [int]$resp.StatusCode } catch { }
        $desc = ''
        try { $desc = [string]$resp.StatusDescription } catch { }
        [void]$out.Add('状态  ' + $code + ' ' + $desc + '   用时 ' + [int]$sw.Elapsed.TotalMilliseconds + ' ms')
        $loc = ''
        try { $loc = [string]$resp.Headers['Location'] } catch { }
        if ($loc) {
            [void]$out.Add('跳转  → ' + $loc)
            if ($code -ge 300 -and $code -lt 400) { [void]$out.Add('      这是重定向，浏览器会自己跟过去；如果跳到了奇怪的域名，就是被劫持了') }
        }
        [void]$out.Add('')
        [void]$out.Add('响应头：')
        $keys = @($resp.Headers.AllKeys)
        $shown = 0
        foreach ($k in $keys) {
            if ($shown -ge 18) { break }
            $v = [string]$resp.Headers[$k]
            if ($v.Length -gt 110) { $v = $v.Substring(0, 110) + '…' }
            [void]$out.Add('  ' + $k + ': ' + $v)
            $shown++
        }
        if ($keys.Count -gt $shown) { [void]$out.Add('  …还有 ' + ($keys.Count - $shown) + ' 个头没显示') }

        [void]$out.Add('')
        $marks = @()
        $server = ''
        try { $server = [string]$resp.Headers['Server'] } catch { }
        if ($server) { $marks += ('服务端 ' + $server) }
        foreach ($cdnKey in @('CF-RAY', 'X-Cache', 'X-Swift-CacheTime', 'EagleId', 'Via', 'X-Amz-Cf-Id', 'X-CDN')) {
            $v2 = ''
            try { $v2 = [string]$resp.Headers[$cdnKey] } catch { }
            if ($v2) { $marks += ($cdnKey + '=' + $v2) }
        }
        if ($marks.Count -gt 0) { [void]$out.Add('识别  ' + ($marks -join '   ')) } else { [void]$out.Add('识别  没看到明显的 CDN 标记，可能直连源站') }
        if ($code -eq 403) { [void]$out.Add('提示  403：网站拒绝了这台机器的请求，常见是 IP 被风控、代理/加速器在中间、UA 被拦') }
        if ($code -eq 404) { [void]$out.Add('提示  404：这个地址不存在，检查网址拼写') }
        if ($code -ge 500) { [void]$out.Add('提示  5xx：对方服务器自己出问题了，不是你这边的事，等平台恢复') }
    } catch {
        $msg = $_.Exception.Message
        [void]$out.Add('请求失败：' + $msg)
        if ($msg -match '40[34]') { [void]$out.Add('提示  被拦了（403/404）：检查代理、加速器、hosts 有没有写错') }
        elseif ($msg -match 'timed out|超时') { [void]$out.Add('提示  超时：链路或对方服务器没响应，先用「在线 Ping」看看通不通') }
        else { [void]$out.Add('提示  先确认这个网址在浏览器里能不能打开') }
    } finally {
        try { if ($resp -ne $null) { $resp.Close() } } catch { }
    }
    return $out
}

function Invoke-DiagConn {
    # 本机连接与端口占用：看谁在连、连到哪、哪个进程占着端口
    param($Yield = $false)
    $out = New-Object System.Collections.ArrayList
    [void]$out.Add('本机 TCP 连接与端口占用（只读，不改任何东西）')
    [void]$out.Add('')

    $conns = @()
    try { $conns = @(Get-NetTCPConnection -ErrorAction Stop) } catch { }
    if ($conns.Count -eq 0) {
        [void]$out.Add('没读到连接表（Get-NetTCPConnection 不可用），改用 netstat 也读不到时请以管理员身份重试')
        return $out
    }
    $est = @($conns | Where-Object { $_.State -eq 'Established' })
    $lis = @($conns | Where-Object { $_.State -eq 'Listen' })
    [void]$out.Add('已建立连接 ' + $est.Count + ' 条，监听端口 ' + $lis.Count + ' 个')
    Diag-UiPump $Yield

    # 按进程统计谁连接最多
    $byProc = @{}
    foreach ($c in $est) {
        $pid1 = 0
        try { $pid1 = [int]$c.OwningProcess } catch { }
        if ($pid1 -le 0) { continue }
        if ($byProc.ContainsKey($pid1)) { $byProc[$pid1] = $byProc[$pid1] + 1 } else { $byProc[$pid1] = 1 }
    }
    [void]$out.Add('')
    [void]$out.Add('连接最多的进程：')
    $rows = @()
    foreach ($k in $byProc.Keys) {
        $nm = ''
        try { $nm = (Get-Process -Id $k -ErrorAction Stop).ProcessName } catch { $nm = '(已退出)' }
        $rows += [pscustomobject]@{ Id = $k; Name = $nm; N = $byProc[$k] }
    }
    $top = @($rows | Sort-Object N -Descending | Select-Object -First 8)
    foreach ($r in $top) {
        [void]$out.Add('  ' + $r.Name.PadRight(22) + ([string]$r.N).PadLeft(4) + ' 条连接   pid ' + $r.Id)
    }

    # 直播相关进程的连接明细
    [void]$out.Add('')
    [void]$out.Add('直播相关进程的连接：')
    $livePids = @()
    try {
        $livePids = @(Get-Process -ErrorAction Stop | Where-Object { $_.ProcessName -match '(?i)douyin|live|obs|直播|chrome|msedge|firefox' })
    } catch { }
    $found = 0
    if ($livePids.Count -gt 0) {
        foreach ($p in ($livePids | Select-Object -First 6)) {
            $mine = @($est | Where-Object { $_.OwningProcess -eq $p.Id })
            if ($mine.Count -eq 0) { continue }
            $found++
            [void]$out.Add('  ' + $p.ProcessName + '（pid ' + $p.Id + '）' + $mine.Count + ' 条：')
            foreach ($m in ($mine | Select-Object -First 4)) {
                $remote = ([string]$m.RemoteAddress) + ':' + $m.RemotePort
                [void]$out.Add('      → ' + $remote.PadRight(28) + '本地 ' + $m.LocalPort)
            }
        }
    }
    if ($found -eq 0) { [void]$out.Add('  没发现直播软件/浏览器的活动连接（没开播、或者已经连上但在别的进程里）') }

    # 关键端口是否在监听
    [void]$out.Add('')
    [void]$out.Add('本机监听的关键端口：')
    $watch = @(1935, 443, 8000, 8080, 445, 3389)
    $anyListen = $false
    foreach ($w in $watch) {
        $hit = @($lis | Where-Object { $_.LocalPort -eq $w })
        if ($hit.Count -gt 0) {
            $anyListen = $true
            $nm2 = Get-DiagPortName $w
            [void]$out.Add('  ' + ([string]$w).PadRight(6) + '在监听  ' + $nm2 + '  （' + $hit.Count + ' 个地址上）')
        }
    }
    if (-not $anyListen) { [void]$out.Add('  以上关键端口都没有本机程序在监听，说明这台机器只是「客户端」，正常') }
    [void]$out.Add('')
    [void]$out.Add('说明：本机主动去连别人（客户端）才叫正常开播；如果发现本机在监听 1935 却在推流给平台，多半是本地测试服占用了端口')
    return $out
}

function Invoke-DiagLan {
    # 内网扫描：本网段有谁在线、MAC 是多少（查 IP 冲突、ARP 异常、谁在抢带宽）
    param($Yield = $false)
    $out = New-Object System.Collections.ArrayList
    [void]$out.Add('内网扫描：并发探测本网段，再读 ARP 表拿 MAC（约 3 秒）')
    [void]$out.Add('')

    $ipa = @()
    try { $ipa = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' }) } catch { }
    if ($ipa.Count -eq 0) {
        [void]$out.Add('没读到本机 IPv4 地址，先确认网卡连上了')
        return $out
    }
    $self = $ipa[0]
    $ip = [string]$self.IPAddress
    $prefix = 24
    try { $prefix = [int]$self.PrefixLength } catch { $prefix = 24 }
    $gw = Get-PrimaryGateway
    [void]$out.Add('本机 ' + $ip + '/' + $prefix + '    网关 ' + $(if ($gw) { $gw } else { '未读到' }))
    if ($prefix -lt 24) {
        [void]$out.Add('网段比 /24 大（实际 /' + $prefix + '），只扫你所在最后一段 /24，避免扫太久')
        $prefix = 24
    }
    $b = $ip.Split('.')
    $me = [int]$b[3]
    $base = $b[0] + '.' + $b[1] + '.' + $b[2] + '.'
    [void]$out.Add('')

    $targets = @()
    $tasks = @()
    $pings = @()
    for ($i = 1; $i -le 254; $i++) {
        if ($i -eq $me) { continue }
        $t2 = $base + $i
        $targets += $t2
        $pg1 = New-Object System.Net.NetworkInformation.Ping
        $pings += $pg1
        $tasks += $pg1.SendPingAsync($t2, 900)
    }
    $deadline = (Get-Date).AddSeconds(3.2)
    while ((Get-Date) -lt $deadline) {
        $done = 0
        foreach ($t in $tasks) { if ($t.IsCompleted) { $done++ } }
        if ($done -ge $tasks.Count) { break }
        Start-Sleep -Milliseconds 120
        Diag-UiPump $Yield
    }

    $alive = @()
    for ($i = 0; $i -lt $tasks.Count; $i++) {
        $t = $tasks[$i]
        if (-not $t.IsCompleted) { continue }
        try {
            $rep = $t.Result
            if ($rep -ne $null -and $rep.Status -eq 'Success') {
                $alive += [pscustomobject]@{ Ip = $targets[$i]; Ms = [int]$rep.RoundtripTime }
            }
        } catch { }
    }
    foreach ($pg1 in $pings) { try { $pg1.Dispose() } catch { } }

    # 读 ARP 表补 MAC
    $arpMap = @{}
    try {
        $arpOut = @(arp -a 2>$null)
        foreach ($line in $arpOut) {
            if ($line -match '^\s+(\d+\.\d+\.\d+\.\d+)\s+([0-9a-fA-F]{2}[-:][0-9a-fA-F]{2}[-:][0-9a-fA-F]{2}[-:][0-9a-fA-F]{2}[-:][0-9a-fA-F]{2}[-:][0-9a-fA-F]{2})') {
                $arpMap[$Matches[1]] = $Matches[2]
            }
        }
    } catch { }

    [void]$out.Add('在线设备 ' + $alive.Count + ' 台：')
    foreach ($a in ($alive | Sort-Object { [int]($_.Ip.Split('.')[3]) })) {
        $mac = '-'
        if ($arpMap.ContainsKey($a.Ip)) { $mac = $arpMap[$a.Ip] }
        $tag = ''
        if ($gw -and $a.Ip -eq $gw) { $tag = '  ← 网关' }
        if ($a.Ip -eq $ip) { $tag = '  ← 本机' }
        [void]$out.Add('  ' + $a.Ip.PadRight(16) + ([string]$a.Ms).PadLeft(4) + ' ms   ' + $mac + $tag)
    }
    [void]$out.Add('')
    [void]$out.Add('ARP 表里已知条目 ' + $arpMap.Count + ' 条（含没回 ping 的设备）')
    if ($alive.Count -ge 20) {
        [void]$out.Add('提示：在线 ' + $alive.Count + ' 台，属于共享/办公网络的量级；如果是自己家宽带，检查有没有人蹭网')
    } elseif ($alive.Count -le 1) {
        [void]$out.Add('提示：只探到 0~1 台，可能是路由器开了「AP 隔离」，或者这台机器不在正常局域网里')
    } else {
        [void]$out.Add('提示：设备数量正常，没看到异常')
    }
    return $out
}

function Invoke-DiagMtu {
    # MTU 探测：二分找最大不分片包，大包过不去会表现为「网页能开、推流卡」
    param([string]$Target, $Yield = $false)
    $out = New-Object System.Collections.ArrayList
    $dst = Diag-CleanTarget $Target
    if (-not $dst) { $dst = 'live.douyin.com' }
    [void]$out.Add('探测 ' + $dst + ' 的最大不分片包（二分查找，约 20 秒）')
    [void]$out.Add('')

    $pingExe = Join-Path $env:SystemRoot 'System32\ping.exe'
    if (-not (Test-Path -LiteralPath $pingExe)) { $pingExe = 'ping.exe' }

    # 先确认能通；优先走 IPv4（直播链路上行基本都在 IPv4 上，MTU 上限 1472）
    $useV4 = $true
    $probe = @('-n', '1', '-w', '1500', '-4', $dst)
    $r0 = & $pingExe @probe 2>&1
    $txt0 = ($r0 | Out-String)
    $reach = ($txt0 -match 'Received = 1' -or $txt0 -match '已接收 = 1' -or $txt0 -match 'TTL=' -or $txt0 -match '(?i)time=')
    if (-not $reach) {
        $probe2 = @('-n', '1', '-w', '1500', $dst)
        $r0 = & $pingExe @probe2 2>&1
        $txt0 = ($r0 | Out-String)
        $reach = ($txt0 -match 'Received = 1' -or $txt0 -match '已接收 = 1' -or $txt0 -match 'TTL=' -or $txt0 -match '(?i)time=')
        if ($reach) { $useV4 = $false }
    }
    if (-not $reach) {
        [void]$out.Add('连目标都 ping 不通，先查网络：')
        [void]$out.Add('  ' + ($txt0.Trim() -replace "`r`n", ' / '))
        return $out
    }
    if ($useV4) { [void]$out.Add('路径：IPv4（最大负载 1472 字节 = MTU 1500）') }
    else { [void]$out.Add('路径：IPv6（最大负载 1452 字节 = MTU 1500）') }
    [void]$out.Add('')
    Diag-UiPump $Yield

    $high = 1472
    if (-not $useV4) { $high = 1452 }
    $low = 0
    $best = 0
    $tries = 0
    while (($high - $low) -gt 1 -and $tries -lt 12) {
        $mid = [int][Math]::Floor(($low + $high) / 2)
        $args1 = @('-n', '1', '-f', '-l', [string]$mid, '-w', '1800', $dst)
        if ($useV4) { $args1 = @('-n', '1', '-f', '-l', [string]$mid, '-w', '1800', '-4', $dst) }
        $ok = $false
        $why = '不通'
        $rr = 0
        while ($rr -lt 2 -and -not $ok) {
            $r1 = & $pingExe @args1 2>&1
            $txt1 = ($r1 | Out-String)
            $got = ($txt1 -match 'Received = 1' -or $txt1 -match '已接收 = 1' -or $txt1 -match 'TTL=' -or $txt1 -match '(?i)time=')
            $unreach = ($txt1 -match '(?i)unreachable|无法访问|General failure|一般故障')
            if ($got -and -not $unreach) { $ok = $true; break }
            if ($txt1 -match '拆分|fragmented|DF') { $why = '需要分片（DF 被拒）' }
            elseif ($txt1 -match '超时|timed out|100%') { $why = '超时' }
            $rr++
        }
        if ($ok) {
            $best = $mid
            $low = $mid
            [void]$out.Add('  ' + ([string]$mid).PadRight(6) + ' 字节  通')
        } else {
            $high = $mid
            [void]$out.Add('  ' + ([string]$mid).PadRight(6) + ' 字节  ' + $why)
        }
        $tries++
        Diag-UiPump $Yield
    }

    $mtu = $best + 28
    if (-not $useV4) { $mtu = $best + 48 }
    [void]$out.Add('')
    [void]$out.Add('最大不分片负载 ' + $best + ' 字节   →   推算 MTU ' + $mtu + ' 字节')
    if ($mtu -ge 1460) {
        [void]$out.Add('结论：MTU 正常（' + $mtu + '，接近标准的 1500），大包不会被拆，推流不受这一项影响')
    } elseif ($mtu -ge 1400) {
        [void]$out.Add('结论：MTU 只有 ' + $mtu + '，线路在走 PPPoE / VPN / 隧道（宽带拨号、加速器、公司专线都这样）')
        [void]$out.Add('      影响：网页能开，但上传大文件、推流容易「卡在 99%」或中途断。可在路由器把 MTU 调到 ' + $mtu + '，或关掉加速器复测')
    } else {
        [void]$out.Add('结论：MTU 明显偏低（' + $mtu + '），这条链路有问题（隧道叠加、运营商异常、或被中间设备掐包）')
        [void]$out.Add('      建议：先关掉 VPN/加速器复测一次；还是这么低就联系运营商')
    }
    return $out
}

function Invoke-DiagRun {
    param([string]$Mode = 'ping', [string]$Target = '', [int]$Port = 0, [int]$Count = 0, [string]$Dtype = '', $Yield = $false)
    switch ($Mode) {
        'ping' { return (Invoke-DiagPing -Target $Target -Count $Count -Yield $Yield) }
        'tcping' { return (Invoke-DiagTcping -Target $Target -Port $Port -Count $Count -Yield $Yield) }
        'http' { return (Invoke-DiagHttp -Target $Target -Yield $Yield) }
        'trace' { if ($Count -le 0) { $Count = 3 }; return (Invoke-DiagTrace -Target $Target -Samples $Count -Yield $Yield) }
        'dns' { return (Invoke-DiagDns -Name $Target -Type $Dtype -Yield $Yield) }
        'port' { return (Invoke-DiagPort -Target $Target -Port $Port -Yield $Yield) }
        'ssl' { return (Invoke-DiagSsl -Target $Target -Port $Port -Yield $Yield) }
        'header' { return (Invoke-DiagHeader -Target $Target -Port $Port -Yield $Yield) }
        'conn' { return (Invoke-DiagConn -Yield $Yield) }
        'lan' { return (Invoke-DiagLan -Yield $Yield) }
        'mtu' { return (Invoke-DiagMtu -Target $Target -Yield $Yield) }
        'hijack' { return (Invoke-DiagHijack -Target $Target -Yield $Yield) }
        default {
            $o = New-Object System.Collections.ArrayList
            [void]$o.Add('未知的诊断类型：' + $Mode + '（可选 ping / tcping / http / trace / dns / port / ssl / header / conn / lan / mtu / hijack）')
            return $o
        }
    }
}

function Invoke-NetworkChecks {
    $M = '网络'

    # ---------- 1. 网卡连接 ----------
    $adapters = @()
    try { $adapters = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' }) } catch { $adapters = @() }
    $phys = @($adapters | Where-Object { $_.Virtual -ne $true })
    if ($phys.Count -eq 0) { $phys = @($adapters) }

    if ($phys.Count -eq 0) {
        New-Check -Module $M -Id 'net.noadapter' -Name '网卡连接状态' -Status 'FAIL' `
            -Detail '没有处于「已连接」状态的网卡，直播必然中断。请检查网线是否插好、Wi-Fi 是否连上。' `
            -FixLabel '启用被禁用的网卡' `
            -FixCode 'Repair-DisabledAdapters' `
            -FixDesc '如果网卡是被禁用掉的，这一下直接启用它；如果只是没插线，会提示你检查线缆（需管理员）' -NeedAdmin $true
    } else {
        $Script:PrimaryAdapterName = $phys[0].Name
        $names = ($phys | ForEach-Object { $_.Name + '(' + $_.LinkSpeed + ')' }) -join '、'
        $speedText = [string]$phys[0].LinkSpeed
        $is100 = $false
        if ($speedText -match '100\s*(Mbps|Mb/s)') { $is100 = $true }

        if ($phys.Count -gt 1) {
            New-Check -Module $M -Id 'net.multi' -Name '多网卡同时在线' -Status 'WARN' `
                -Detail ("当前有 {0} 个网卡同时连通：{1}。多网卡可能让推流走错线路，导致「能上网但直播卡」。" -f $phys.Count, $names) `
                -FixLabel '打开网络连接设置' -FixCode 'Start-Process "ncpa.cpl"' -FixDesc '建议只保留一条上网线路，其余禁用'
        } elseif ($is100) {
            New-Check -Module $M -Id 'net.speed100' -Name '网卡协商速率' -Status 'WARN' `
                -Detail ("当前网卡协商速率只有 {0}，百兆口上行一般够 1080p 但开高清+多路会吃紧。可检查网线是否 Cat5e 以上、路由器/交换机端口是否千兆。" -f $speedText)
        } else {
            New-Check -Module $M -Id 'net.adapter' -Name '网卡连接状态' -Status 'OK' `
                -Detail ("已连接：{0}，协商速率 {1}。" -f $phys[0].Name, $speedText)
        }
    }

    # ---------- 2. Wi-Fi 质量 ----------
    $wifi = @($adapters | Where-Object { $_.InterfaceDescription -match 'Wireless|Wi-Fi|WLAN|802.11' })
    if ($wifi.Count -gt 0) {
        $wout = @()
        try { $wout = @(netsh wlan show interfaces 2>$null) } catch { }
        $ssid = ''; $signal = $null; $rate = $null
        foreach ($line in $wout) {
            if ($line -match '^\s+SSID\s*:\s*(.+)') { if ($ssid -eq '') { $ssid = $Matches[1].Trim() } }
            if ($null -eq $signal -and $line -match '(\d+)%') { $signal = [int]$Matches[1] }
            if ($null -eq $rate -and $line -match '(Mbps)') {
                if ($line -match ':') { $rate = $line.Split(':')[-1].Trim() }
            }
        }
        if ($signal -ne $null -and $signal -lt 55) {
            New-Check -Module $M -Id 'net.wifi.weak' -Name 'Wi-Fi 信号强度' -Status 'FAIL' `
                -Detail ("Wi-Fi 信号只有 {0}%（SSID：{1}）。信号弱是直播卡顿/掉线的头号原因，强烈建议直播改用有线网。" -f $signal, $ssid) `
                -FixLabel '打开网络连接设置' -FixCode 'Start-Process "ncpa.cpl"' -FixDesc '改用网线连接，或靠近路由器'
        } elseif ($signal -ne $null) {
            New-Check -Module $M -Id 'net.wifi' -Name 'Wi-Fi 信号强度' -Status 'WARN' `
                -Detail ("当前走 Wi-Fi：SSID {0}，信号 {1}%，协商速率 {2}。无线链路抖动比有线大，正式开播建议插网线。" -f $ssid, $signal, $rate)
        } else {
            New-Check -Module $M -Id 'net.wifi' -Name 'Wi-Fi 连接' -Status 'WARN' -Detail '当前通过 Wi-Fi 上网，正式开播建议改用有线。'
        }
    }

    # ---------- 3. 代理/VPN ----------
    $proxyIssue = $false
    $proxyDetail = ''
    try {
        $ie = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
        if ($ie.ProxyEnable -eq 1) {
            $proxyIssue = $true
            $proxyDetail = '系统 HTTP 代理已开启：' + $ie.ProxyServer
        }
    } catch { }
    foreach ($v in @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY')) {
        $val = [Environment]::GetEnvironmentVariable($v)
        if ($val) { $proxyIssue = $true; $proxyDetail += (' 环境变量 ' + $v + '=' + $val) }
    }
    if ($proxyIssue) {
        New-Check -Module $M -Id 'net.proxy' -Name '系统代理设置' -Status 'WARN' `
            -Detail ($proxyDetail + '。代理/VPN 会让推流端口被接管或走境外线路，是「能上网但直播掉线」的常见原因，排查期建议先关闭。') `
            -FixLabel '一键关闭系统代理' `
            -FixCode 'Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings" -Name ProxyEnable -Value 0; Write-Output "系统代理已关闭，请重开直播软件与浏览器生效"' `
            -FixDesc '把 Windows 系统代理关闭（不改动你的 VPN 软件本身）'
    } else {
        New-Check -Module $M -Id 'net.proxy' -Name '系统代理设置' -Status 'OK' -Detail '未检测到系统代理或代理环境变量。'
    }

    # ---------- 4. DNS 解析 ----------
    # 原来写死只测 www.douyin.com 和 www.baidu.com，命中一个就 break，所以永远只显示抖音，跟你在看哪个站没关系。
    # 现在改成：把几个常用直播平台主域名全部解析一遍，再用「你此刻真实在连的 IP」按网段匹配，
    # 指认你现在连的是哪一家。浏览器地址栏里的具体域名本机读不到（不碰浏览器数据），所以用网段匹配替代。
    $dnsSites = @(
        @('www.douyin.com', '抖音'),
        @('live.douyin.com', '抖音直播'),
        @('www.kuaishou.com', '快手'),
        @('live.kuaishou.com', '快手直播'),
        @('www.bilibili.com', 'B 站'),
        @('www.baidu.com', '百度')
    )
    $dnsOk = @(); $dnsBad = @(); $dnsPrefix = @{}
    foreach ($site in $dnsSites) {
        try {
            $sip = @([System.Net.Dns]::GetHostAddresses($site[0]))
            if ($sip.Count -eq 0) { $dnsBad += $site[1]; continue }
            $dnsOk += $site[1]
            $firstIp = $sip[0].IPAddressToString
            foreach ($one in $sip) {
                $pk = Get-IpPrefix $one.IPAddressToString
                if ($pk) {
                    if (-not $dnsPrefix.ContainsKey($pk)) { $dnsPrefix[$pk] = @() }
                    $dnsPrefix[$pk] += ($site[1] + '·' + $site[0] + '·' + $firstIp)
                }
            }
        } catch { $dnsBad += $site[1] }
    }

    $liveIps = @()
    try {
        $liveIps = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
                     Where-Object { $_.RemotePort -in @(443, 80) -and $_.RemoteAddress -notmatch '^127\.|^::1|^0\.0\.0\.0' } |
                     Group-Object RemoteAddress | Sort-Object Count -Descending | Select-Object -First 5 |
                     ForEach-Object { [pscustomobject]@{ Ip = [string]$_.Name; Count = $_.Count } })
    } catch { }
    $matchSite = ''
    $matchDom = ''
    foreach ($li in $liveIps) {
        $pk = Get-IpPrefix $li.Ip
        if ($pk -and $dnsPrefix.ContainsKey($pk)) {
            $hit = ($dnsPrefix[$pk][0] -split '·')
            $matchSite = $hit[0]; $matchDom = $hit[1]
            break
        }
    }

    $siteText = ('这次逐个解析了 {0} 个常用直播平台主域名：{1}，全部正常。' -f $dnsSites.Count, ($dnsOk -join '、'))
    if ($dnsBad.Count -gt 0) {
        $siteText = ('这次逐个解析了 {0} 个常用直播平台主域名，正常的有：{1}；解析不了的有：{2}。' -f $dnsSites.Count, ($dnsOk -join '、'), ($dnsBad -join '、'))
    }
    $liveText = ''
    if ($liveIps.Count -gt 0) {
        $liveText = ('你此刻在连的服务地址：' + (($liveIps | ForEach-Object { '{0}（{1} 条）' -f $_.Ip, $_.Count }) -join '、') + '。')
    }
    $howText = '（浏览器地址栏里的具体域名本机读不到，工具不碰你的浏览器数据，所以用「你连的地址落在哪个平台网段」来指认。）'

    if ($dnsBad.Count -eq 0) {
        $extra = ''
        if ($matchSite -ne '') {
            $extra = ('你现在连的就是{0}这一家——你连的地址和 {1} 的解析结果落在同一网段，说明你正在用的站解析没问题。' -f $matchSite, $matchDom)
        } elseif ($liveIps.Count -gt 0) {
            $extra = '你的连接是通的，但这几个地址都不在上面那几家的常用网段里——很多平台用自建 CDN 或第三方云，域名解析出来的地址和你实际连的地址本来就可以不在同一段，这不算异常。'
        }
        # 全部正常时用 INFO 而不是 OK：不是为了报警，是为了挂一个「测我自己的域名」按钮——
        # 想知道自己正在看的那个站解析行不行，只有你自己把域名填进来才查得准。
        New-Check -Module $M -Id 'net.dns' -Name 'DNS 域名解析' -Status 'INFO' `
            -Detail ($extra + $siteText + $liveText + $howText + '想确认你正在看的那个站？点右边「测我自己的域名」，把地址栏里的域名填进去，当场告诉你解析到哪个 IP、通不通。') `
            -FixLabel '测我自己的域名' `
            -FixCode 'Add-Type -AssemblyName Microsoft.VisualBasic; $dom = [Microsoft.VisualBasic.Interaction]::InputBox("输入你要查的域名（浏览器地址栏里那一串，例如 live.xxx.com）", "自定义域名解析测试", ""); if ([string]::IsNullOrWhiteSpace($dom)) { Write-Output "已取消" } else { $dom = $dom.Trim(); try { $ips = @([System.Net.Dns]::GetHostAddresses($dom)); if ($ips.Count -gt 0) { Write-Output ("解析正常：" + $dom + " → " + (($ips | ForEach-Object { $_.IPAddressToString }) -join ", ")); Write-Output "能解析出地址，说明域名解析这一环没问题；页面还打不开就往网络连接、代理、防火墙那边查。" } else { Write-Output ("解析结果为空：" + $dom) } } catch { Write-Output ("解析失败：" + $dom + "。原因：" + $_.Exception.Message); Write-Output "解析不出来时依次看：DNS 服务器地址对不对、路由器 DNS 有没有被改、hosts 文件有没有写死、域名是不是拼错了。" } }' `
            -FixDesc '弹一个输入框，填入你正在看的站的域名，当场解析给你看（只读查询，不改任何设置）'
    } elseif ($dnsOk.Count -gt 0) {
        New-Check -Module $M -Id 'net.dns' -Name 'DNS 域名解析' -Status 'WARN' `
            -Detail ($siteText + $liveText + '常见原因：运营商 DNS 污染、路由器里 DNS 填错、hosts 文件写死了旧 IP。' + $howText) `
            -FixLabel '刷新 DNS 缓存并复测' `
            -FixCode 'Clear-DnsClientCache; Write-Output "DNS 缓存已刷新，正在复测 5 个平台域名…"; $ok = 0; foreach ($d in @("www.douyin.com","live.douyin.com","www.kuaishou.com","www.bilibili.com","www.baidu.com")) { try { $ips = [System.Net.Dns]::GetHostAddresses($d); if ($ips.Count -gt 0) { $ok++; Write-Output ("  " + $d + " 解析正常 → " + $ips[0].IPAddressToString) } else { Write-Output ("  " + $d + " 解析结果为空") } } catch { Write-Output ("  " + $d + " 解析失败") } }; Write-Output ("复测完成：" + $ok + " / 5 正常"); if ($ok -eq 5) { Write-Output "现在全好了，回浏览器按 Ctrl+F5 刷新页面即可" } else { Write-Output "仍有个别域名解析不了，这不是本机缓存的事：去查路由器里的 DNS、运营商污染，以及 C:\Windows\System32\drivers\etc\hosts 有没有写死旧地址" }' `
            -FixDesc '清空本机 DNS 缓存后立刻重测 5 个平台域名，直接告诉你哪些恢复、哪些还是不通'
    } else {
        New-Check -Module $M -Id 'net.dns' -Name 'DNS 域名解析' -Status 'FAIL' `
            -Detail ('所有平台域名都解析不了。DNS 坏了会表现为「QQ 能登、网页打不开、直播连不上」。' + $liveText + $howText) `
            -FixLabel '刷新 DNS 缓存' -FixCode 'ipconfig /flushdns | Out-String' -FixDesc '清空本机 DNS 解析缓存并重新解析'
    }

    # ---------- 5. 网关连通性 ----------
    $gw = Get-PrimaryGateway
    if ($gw) {
        $st = Test-PingStats -Target $gw -Count 4
        if ($st -and $st.Loss -eq 0) {
            New-Check -Module $M -Id 'net.gw' -Name '到路由器（网关）' -Status 'OK' `
                -Detail ('网关 {0}：丢包 0%，平均延迟 {1}ms，最大 {2}ms。' -f $gw, $st.Avg, $st.Max)
        } elseif ($st -and $st.Loss -le 25) {
            New-Check -Module $M -Id 'net.gw' -Name '到路由器（网关）' -Status 'WARN' `
                -Detail ('网关 {0}：丢包 {1}%，平均延迟 {2}ms。局域网内就丢包，先查网线/路由器/无线干扰。' -f $gw, $st.Loss, $st.Avg) `
                -FixLabel '打开网络连接设置' -FixCode 'Start-Process "ncpa.cpl"' -FixDesc '打开网络适配器面板，可把网卡禁用再启用、或换一个网口试试'
        } else {
            New-Check -Module $M -Id 'net.gw' -Name '到路由器（网关）' -Status 'FAIL' `
                -Detail ('ping 网关 {0} 严重丢包或不通（丢包率 {1}%）。问题在本地链路，不在运营商。' -f $gw, $st.Loss) `
                -FixLabel '重启本机网卡' `
                -FixCode 'if ($Script:PrimaryAdapterName) { Disable-NetAdapter -Name $Script:PrimaryAdapterName -Confirm:$false; Start-Sleep -Seconds 3; Enable-NetAdapter -Name $Script:PrimaryAdapterName -Confirm:$false; Write-Output "网卡已重启" } else { Write-Output "未找到网卡" }' `
            -FixDesc '禁用 3 秒后重新启用主网卡（会短暂断网，需管理员）' -NeedAdmin $true
        }
    } else {
        New-Check -Module $M -Id 'net.gw' -Name '到路由器（网关）' -Status 'WARN' -Detail '未读取到默认网关地址，无法测试链路。'
    }

    # ---------- 6. 外网延迟/丢包 ----------
    $inet = $null
    foreach ($target in @('223.5.5.5','114.114.114.114')) {
        $st = Test-PingStats -Target $target -Count 4
        if ($st -and $st.Recv -gt 0) { $inet = $st; break }
    }
    if ($inet) {
        if ($inet.Loss -eq 0 -and $inet.Avg -lt 80) {
            New-Check -Module $M -Id 'net.inet' -Name '公网延迟与丢包' -Status 'OK' `
                -Detail ('{0}：丢包 0%，平均延迟 {1}ms，最大 {2}ms。' -f $inet.Target, $inet.Avg, $inet.Max)
        } elseif ($inet.Loss -eq 0 -and $inet.Avg -lt 150) {
            New-Check -Module $M -Id 'net.inet' -Name '公网延迟与丢包' -Status 'WARN' `
                -Detail ('{0}：不丢包但平均延迟 {1}ms，偏高。高延迟推流容易掉帧/缓冲，建议错峰或用专线。' -f $inet.Target, $inet.Avg)
        } else {
            New-Check -Module $M -Id 'net.inet' -Name '公网延迟与丢包' -Status 'FAIL' `
                -Detail ('{0}：丢包 {1}%，平均延迟 {2}ms。公网链路质量差，直播卡顿基本由此造成。' -f $inet.Target, $inet.Loss, $inet.Avg)
        }
    } else {
        New-Check -Module $M -Id 'net.inet' -Name '公网延迟与丢包' -Status 'FAIL' -Detail 'ping 不通任何公共 DNS，本机没有真正连上互联网。' `
            -FixLabel '打开网络连接设置' -FixCode 'Start-Process "ncpa.cpl"' -FixDesc '检查路由器/宽带是否断线'
    }

    # ---------- 7. 推流端口连通 ----------
    $tcpOK = Test-TcpPort -TargetHost 'www.douyin.com' -Port 443
    $tcpOK2 = Test-TcpPort -TargetHost 'www.baidu.com' -Port 443
    if ($tcpOK -or $tcpOK2) {
        New-Check -Module $M -Id 'net.tcp' -Name 'HTTPS 端口连通' -Status 'OK' -Detail '到直播平台/常用站点的 443 端口可正常建立 TCP 连接。'
    } else {
        New-Check -Module $M -Id 'net.tcp' -Name 'HTTPS 端口连通' -Status 'FAIL' `
            -Detail '能 ping 但不通 443 端口。多半是防火墙/安全软件/路由器策略拦截，或网卡 DNS 被劫持。' `
            -FixLabel '打开防火墙设置' -FixCode 'Start-Process "control.exe" -ArgumentList "firewall.cpl"' -FixDesc '检查是否有规则拦截浏览器/直播软件' -NeedAdmin $false
    }

    # ---------- 8. 系统时间偏差 ----------
    $timeSkew = $null
    try {
        $resp = Invoke-WebRequest -Uri 'http://www.baidu.com' -Method Head -TimeoutSec 3 -UseBasicParsing -ErrorAction Stop
        $dateStr = $resp.Headers['Date']
        if ($dateStr) {
            $netTime = [DateTime]::Parse($dateStr, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
            $skew = [math]::Abs(((Get-Date).ToUniversalTime() - $netTime).TotalSeconds)
            $timeSkew = [int]$skew
        }
    } catch { }
    if ($timeSkew -ne $null) {
        if ($timeSkew -gt 300) {
            New-Check -Module $M -Id 'net.time' -Name '系统时间准确性' -Status 'FAIL' `
                -Detail ('本机时间与网络时间相差 {0} 秒。时间不对会导致 HTTPS 证书校验失败，直播软件登录/推流直接报错。' -f $timeSkew) `
                -FixLabel '打开时间设置' -FixCode 'Start-Process "ms-settings:dateandtime"' -FixDesc '开启「自动设置时间」并立即同步'
        } else {
            New-Check -Module $M -Id 'net.time' -Name '系统时间准确性' -Status 'OK' -Detail ('与网络时间相差 {0} 秒，正常。' -f $timeSkew)
        }
    }

    # ---------- 9. 防火墙（直接读注册表，比 CIM 查询快一到两秒） ----------
    $fwOn = @(); $fwOff = @()
    foreach ($pf in @(@('Domain', '域'), @('Standard', '专用'), @('Public', '公用'))) {
        $kp = 'HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\' + $pf[0] + 'Profile'
        try {
            $en = (Get-ItemProperty -LiteralPath $kp -Name EnableFirewall -ErrorAction Stop).EnableFirewall
            if ($en -eq 1) { $fwOn += $pf[1] } else { $fwOff += $pf[1] }
        } catch { }
    }
    if ($fwOn.Count -gt 0) {
        New-Check -Module $M -Id 'net.fw' -Name 'Windows 防火墙' -Status 'INFO' `
            -Detail ('已开启的配置：' + ($fwOn -join '、') + '。防火墙开着是正常的，但如果直播软件连不上服务器，需要给它放行。') `
            -FixLabel '打开防火墙设置' -FixCode 'Start-Process "control.exe" -ArgumentList "firewall.cpl"' -FixDesc '在允许应用列表里勾选直播软件'
    } elseif ($fwOff.Count -gt 0) {
        New-Check -Module $M -Id 'net.fw' -Name 'Windows 防火墙' -Status 'INFO' -Detail '防火墙全部关闭，一般不影响推流。'
    }

    # ---------- 10. 网卡节能 ----------
    $pmText = $null; $powerOff = $null
    if ($Script:PrimaryAdapterName) {
        try {
            $pm = Get-NetAdapterPowerManagement -Name $Script:PrimaryAdapterName -ErrorAction Stop
            $powerOff = [string]$pm.AllowComputerToTurnOffDevice
            $pmText = 'AllowComputerToTurnOffDevice = ' + $powerOff
        } catch { }
    }
    if ($powerOff -ne $null) {
        if ($powerOff -match '1|Enabled|启用') {
            New-Check -Module $M -Id 'net.pm' -Name '网卡节能（断流高发点）' -Status 'WARN' `
                -Detail ('系统允许「为节约电源关闭此设备」（' + $pmText + '）。直播长时间运行中途掉线、画面卡死，很多是这个原因。') `
                -FixLabel '关闭网卡节能' `
                -FixCode 'Repair-AdapterPowerManagement' `
            -FixDesc '关闭网卡「允许计算机关闭此设备以节约电源」，执行后会回读确认是否真的生效（需管理员）' -NeedAdmin $true
        } else {
            New-Check -Module $M -Id 'net.pm' -Name '网卡节能（断流高发点）' -Status 'OK' -Detail ('网卡节能已关闭或设备不支持（' + $pmText + '）。')
        }
    }

    # ---------- 11. 电源计划（powercfg 比 CIM 查询快得多） ----------
    $planName = $null
    try {
        $pcOut = (powercfg /getactivescheme 2>$null | Out-String)
        $pm2 = [regex]::Match($pcOut, '\(([^\)]*)\)')
        if ($pm2.Success) { $planName = $pm2.Groups[1].Value }
    } catch { }
    if ($planName) {
        if ($planName -match '节能|Power saver') {
            New-Check -Module $M -Id 'pp.saver' -Name '电源计划' -Status 'WARN' `
                -Detail ('当前电源计划：{0}。节能模式会压低 CPU 频率，编码器直接掉帧、视频卡顿。' -f $planName) `
                -FixLabel '切换到高性能' -FixCode 'powercfg -setactive SCHEME_MIN; Write-Output "已切换到高性能电源计划"' -FixDesc '切换为高性能电源计划（笔记本会更耗电）'
        } else {
            New-Check -Module $M -Id 'pp.plan' -Name '电源计划' -Status 'OK' -Detail ('当前电源计划：' + $planName)
        }
    }
}

# ===================== 音频检测 =====================
function Invoke-AudioChecks {
    $M = '音频'
    $apiOK = Initialize-Wasapi

    # ---------- 1. 音频服务 ----------
    $svcBad = @()
    $svcText = @()
    foreach ($n in @('Audiosrv','AudioEndpointBuilder')) {
        try {
            $s = Get-Service -Name $n -ErrorAction Stop
            $svcText += ($n + '=' + $s.Status)
            if ($s.Status -ne 'Running') { $svcBad += $n }
        } catch { $svcBad += ($n + '(不存在)') }
    }
    if ($svcBad.Count -gt 0) {
        New-Check -Module $M -Id 'audio.svc' -Name 'Windows 音频服务' -Status 'FAIL' `
            -Detail ('音频服务未运行：' + ($svcBad -join '、') + '。服务挂了，所有软件都没有声音、麦克风也进不来。') `
            -FixLabel '重启音频服务' `
            -FixCode 'Repair-AudioService' `
            -FixDesc '把 AudioEndpointBuilder 和 Audiosrv 设为自动启动，没跑就拉起来、跑着就重启（需管理员）' -NeedAdmin $true
    } else {
        New-Check -Module $M -Id 'audio.svc' -Name 'Windows 音频服务' -Status 'OK' -Detail ('服务正常（' + ($svcText -join '，') + '）')
    }

    # ---------- 2. 默认播放设备（背景音乐/系统声音走这里） ----------
    $renderState = -1
    if ($apiOK) { $renderState = [LiveDoc.Api]::GetDeviceState(0) }
    if ($renderState -eq -1 -and $apiOK) {
        New-Check -Module $M -Id 'audio.render' -Name '默认播放设备' -Status 'FAIL' `
            -Detail '系统中没有可用的默认播放设备（扬声器/耳机）。直播里的「背景音乐、系统声音」都从这里出，设备没了就必然没有背景音乐。' `
            -FixLabel '打开声音设置' -FixCode 'Start-Process "ms-settings:sound"' -FixDesc '在「输出」里选择一个扬声器并设为默认'
    } elseif ($renderState -ne -1) {
        if ($renderState -eq 1) {
            New-Check -Module $M -Id 'audio.render' -Name '默认播放设备' -Status 'OK' -Detail '默认播放设备存在且已启用（ACTIVE）。'
        } elseif ($renderState -eq 8) {
            New-Check -Module $M -Id 'audio.render' -Name '默认播放设备' -Status 'WARN' `
                -Detail '默认播放设备处于「未插入」状态（耳机/音箱孔没插东西），部分机器会因此把系统声音送进不存在的通道。' `
                -FixLabel '打开声音设置' -FixCode 'Start-Process "ms-settings:sound"' -FixDesc '换一个可用的输出设备'
        } else {
            New-Check -Module $M -Id 'audio.render' -Name '默认播放设备' -Status 'WARN' -Detail ('默认播放设备状态异常（state=' + $renderState + '），可能被禁用或驱动异常。')
        }
    }

    # ---------- 3. 默认录音设备 ----------
    $capState = -1
    if ($apiOK) { $capState = [LiveDoc.Api]::GetDeviceState(1) }
    if ($capState -eq -1 -and $apiOK) {
        New-Check -Module $M -Id 'audio.capture' -Name '默认麦克风设备' -Status 'FAIL' `
            -Detail '系统中没有可用的默认录音设备。麦克风没声音最常见的原因就是这个——设备被禁用，或驱动没装上。' `
            -FixLabel '打开录音设备面板' -FixCode 'Start-Process "rundll32.exe" -ArgumentList "shell32.dll,Control_RunDLL mmsys.cpl,,1"' -FixDesc '在「录制」页右键空白处勾选「显示已禁用的设备」再启用'
    } elseif ($capState -ne -1) {
        if ($capState -eq 1) {
            New-Check -Module $M -Id 'audio.capture' -Name '默认麦克风设备' -Status 'OK' -Detail '默认麦克风存在且已启用（ACTIVE）。'
        } elseif ($capState -eq 8) {
            New-Check -Module $M -Id 'audio.capture' -Name '默认麦克风设备' -Status 'WARN' `
                -Detail '默认麦克风处于「未插入」状态（3.5mm 插头没插好，或 USB 麦克风没接）。' `
                -FixLabel '打开录音设备面板' -FixCode 'Start-Process "rundll32.exe" -ArgumentList "shell32.dll,Control_RunDLL mmsys.cpl,,1"' -FixDesc '重新插拔麦克风后在此确认设备状态'
        } else {
            New-Check -Module $M -Id 'audio.capture' -Name '默认麦克风设备' -Status 'WARN' -Detail ('默认麦克风状态异常（state=' + $capState + '），可能被禁用。')
        }
    }

    # ---------- 4. 播放音量/静音 ----------
    if ($apiOK) {
        $muteR = [LiveDoc.Api]::GetMuteState(0)
        $volR = [LiveDoc.Api]::GetVolumePercent(0)
        if ($muteR -eq 1) {
            New-Check -Module $M -Id 'audio.render.mute' -Name '播放设备静音状态' -Status 'FAIL' `
                -Detail ('系统输出（扬声器）当前被静音' + $(if ($volR -ge 0) { '（音量 ' + [math]::Round($volR, 0) + '%）' } else { '' }) + '。这就是「没有背景音乐」的直接原因。') `
                -FixLabel '取消静音并调到 80%' -FixCode 'if ($Script:WasapiReady) { [LiveDoc.Api]::SetMuteState(0,0) | Out-Null; [LiveDoc.Api]::SetVolumePercent(0,80) | Out-Null; Write-Output "已取消静音并设置音量 80%" } else { Write-Output "音频接口没加载成功，没法自动改。请点任务栏右下角的音量图标，把扬声器静音取消、音量拉到 80%" }' -FixDesc '直接解除系统输出静音，音量设为 80%'
        } elseif ($volR -ge 0 -and $volR -lt 10) {
            New-Check -Module $M -Id 'audio.render.vol' -Name '播放设备音量' -Status 'WARN' `
                -Detail ('系统输出音量只有 {0}%，几乎等于没声音。' -f [math]::Round($volR, 0)) `
                -FixLabel '音量调到 80%' -FixCode 'if ($Script:WasapiReady) { [LiveDoc.Api]::SetVolumePercent(0,80) | Out-Null; Write-Output "系统音量已设为 80%" } else { Write-Output "音频接口没加载成功，没法自动改。请点任务栏右下角的音量图标手动拉到 80%" }' -FixDesc '把系统输出音量设为 80%'
        } elseif ($volR -ge 0) {
            New-Check -Module $M -Id 'audio.render.vol' -Name '播放设备音量' -Status 'OK' -Detail ('未静音，音量 {0}%。' -f [math]::Round($volR, 0))
        }
    }

    # ---------- 5. 麦克风音量/静音 ----------
    if ($apiOK) {
        $muteC = [LiveDoc.Api]::GetMuteState(1)
        $volC = [LiveDoc.Api]::GetVolumePercent(1)
        if ($muteC -eq 1) {
            New-Check -Module $M -Id 'audio.capture.mute' -Name '麦克风静音状态' -Status 'FAIL' `
                -Detail '麦克风被静音了。系统音量合成器里麦克风的静音勾上了，直播软件收到的永远是空轨。' `
                -FixLabel '取消麦克风静音并调到 80%' -FixCode 'if ($Script:WasapiReady) { [LiveDoc.Api]::SetMuteState(1,0) | Out-Null; [LiveDoc.Api]::SetVolumePercent(1,80) | Out-Null; Write-Output "麦克风已取消静音，音量 80%" } else { Write-Output "音频接口没加载成功，没法自动改。请在声音设置 → 录制设备里手动取消静音" }' -FixDesc '解除麦克风静音并把输入音量设为 80%'
        } elseif ($volC -ge 0 -and $volC -lt 15) {
            New-Check -Module $M -Id 'audio.capture.vol' -Name '麦克风输入音量' -Status 'WARN' `
                -Detail ('麦克风输入音量只有 {0}%，观众会听不清。' -f [math]::Round($volC, 0)) `
                -FixLabel '输入音量调到 80%' -FixCode 'if ($Script:WasapiReady) { [LiveDoc.Api]::SetVolumePercent(1,80) | Out-Null; Write-Output "麦克风音量已设为 80%" } else { Write-Output "音频接口没加载成功，没法自动改。请在声音设置 → 录制设备里手动拉到 80%" }' -FixDesc '把麦克风输入电平设为 80%'
        } elseif ($volC -ge 0) {
            New-Check -Module $M -Id 'audio.capture.vol' -Name '麦克风输入音量' -Status 'OK' -Detail ('未静音，输入音量 {0}%。' -f [math]::Round($volC, 0))
        }
    }

    if (-not $apiOK) {
        New-Check -Module $M -Id 'audio.api' -Name '音频接口读取' -Status 'INFO' -Detail '本机无法加载底层音频读取接口（不影响使用，只是无法显示具体音量数值）。'
    }

    # ---------- 6. 麦克风隐私权限（Win10/11 高频坑） ----------
    $consent = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone'
    $globalDeny = $false; $desktopDeny = $false; $consentText = ''
    try {
        $g = (Get-ItemProperty -Path $consent -Name Value -ErrorAction SilentlyContinue).Value
        $consentText = '应用访问麦克风=' + $g
        if ($g -eq 'Deny') { $globalDeny = $true }
        $d = (Get-ItemProperty -Path ($consent + '\NonPackaged') -Name Value -ErrorAction SilentlyContinue).Value
        $consentText += '，桌面应用（OBS/YY/直播伴侣）=' + $d
        if ($d -eq 'Deny') { $desktopDeny = $true }
    } catch { }
    if ($desktopDeny) {
        New-Check -Module $M -Id 'audio.privacy' -Name '麦克风隐私权限（桌面应用）' -Status 'FAIL' `
            -Detail 'Windows 隐私设置里「允许桌面应用访问麦克风」被关闭。OBS、YY、直播伴侣都属于桌面应用，它们拿不到音频设备，表现就是完全没有麦。' `
            -FixLabel '一键打开麦克风权限' `
            -FixCode 'Repair-MicPrivacy' `
            -FixDesc '直接把桌面应用的麦克风访问权限改成允许，改完要把直播软件、浏览器关掉重开'
    } elseif ($globalDeny) {
        New-Check -Module $M -Id 'audio.privacy' -Name '麦克风隐私权限' -Status 'WARN' `
            -Detail ('麦克风的整体访问权限被关闭（' + $consentText + '）。') `
            -FixLabel '一键打开麦克风权限' `
            -FixCode 'Repair-MicPrivacy' `
            -FixDesc '把麦克风访问权限总开关改成允许，改完要把直播软件、浏览器关掉重开'
    } else {
        New-Check -Module $M -Id 'audio.privacy' -Name '麦克风隐私权限' -Status 'OK' -Detail ('隐私权限正常（' + $consentText + '）。')
    }

    # ---------- 7. 被禁用/异常的音频设备 ----------
    # 只认真被禁用/报错的，不算「不在位」的设备（HDMI 没接、蓝牙没连都会让端点变成 Unpresent，
    # 那种设备永远不会变回 OK，报成故障会让人以为一直修不好）
    $badEndpoints = @()
    $idleEndpoints = @()
    try {
        $eps = @(Get-PnpDevice -Class AudioEndpoint -ErrorAction Stop)
        $badEndpoints = @($eps | Where-Object { Test-DevTrouble $_ })
        $idleEndpoints = @($eps | Where-Object { -not (Test-DevTrouble $_) -and ([string]$_.Status -ne 'OK') })
    } catch { }
    $Script:BadAudioEndpoints = @($badEndpoints | ForEach-Object { $_.InstanceId })

    if ($badEndpoints.Count -gt 0) {
        # 把错误码一起显示出来：CM_PROB_DISABLED 是被禁用，其它多半是驱动问题，两者处理方式不同
        $list = ($badEndpoints | ForEach-Object {
                $pb2 = ''
                try {
                    if ($_.Problem -and $_.Problem -ne 'CM_PROB_NONE' -and $_.Problem -ne 'CM_PROB_PHANTOM') { $pb2 = '，' + $_.Problem }
                } catch { }
                $_.FriendlyName + '(' + $_.Status + $pb2 + ')'
            }) -join '；'
        $idleNote = ''
        if ($idleEndpoints.Count -gt 0) { $idleNote = ('。另有 {0} 个端点当前不在位/不活动（HDMI 没接、蓝牙没连这类），不算故障' -f $idleEndpoints.Count) }
        New-Check -Module $M -Id 'audio.badnode' -Name '被禁用的音频设备' -Status 'WARN' `
            -Detail ('发现 {0} 个状态异常的音频端点：{1}。如果直播软件选中的正是这些设备，就会没声音。' -f $badEndpoints.Count, $list + $idleNote) `
            -FixLabel '启用被禁用的音频设备' `
            -FixCode 'Repair-AudioEndpoints' `
            -FixDesc '通过系统设备接口把这些音频设备重新启用，再重启音频服务让它们回到列表，最后回读确认（需管理员）' -NeedAdmin $true
    } else {
        $okNote = '所有音频端点状态正常。'
        if ($idleEndpoints.Count -gt 0) { $okNote = ('没有需要修复的音频端点；另有 {0} 个端点当前不在位/不活动（未接 HDMI、蓝牙未连），正常现象。' -f $idleEndpoints.Count) }
        New-Check -Module $M -Id 'audio.badnode' -Name '被禁用的音频设备' -Status 'OK' -Detail $okNote
    }

    # ---------- 8. 声卡驱动 ----------
    # 同上的坑：以前用 Status -ne 'OK' 判定，蓝牙/HDMI/虚拟声卡这些「不在位」的设备永远不合格，
    # 于是修复完再体检还是红的。现在按 Problem 码判，并把「缺驱动、命令行修不了」单独标出来。
    $mediaBad = @()
    $mediaIdle = @()
    try {
        $med = @(Get-PnpDevice -Class MEDIA -ErrorAction Stop)
        $mediaBad = @($med | Where-Object { Test-DevTrouble $_ })
        $mediaIdle = @($med | Where-Object { -not (Test-DevTrouble $_) -and ([string]$_.Status -ne 'OK') })
    } catch { }
    $Script:BadMediaDevices = @($mediaBad | ForEach-Object { $_.InstanceId })
    if ($mediaBad.Count -gt 0) {
        $list = ($mediaBad | ForEach-Object { $_.FriendlyName + '(' + [string]$_.Status + '/' + [string]$_.Problem + ')' }) -join '；'
        $idleNote = ''
        if ($mediaIdle.Count -gt 0) { $idleNote = ('。另有 {0} 个声卡设备当前不在位/未启用（例如没插的 USB 声卡、未连接的蓝牙音频），这类不算故障' -f $mediaIdle.Count) }
        $fixable = @($mediaBad | Where-Object { Test-DevAutoFixable $_ })
        if ($fixable.Count -gt 0) {
            New-Check -Module $M -Id 'audio.media' -Name '声卡驱动状态' -Status 'FAIL' -Detail ('声卡设备异常：' + $list + '。驱动没起来，麦克风和扬声器都会消失。' + $idleNote) `
                -FixLabel '重新加载声卡驱动' `
                -FixCode 'Repair-MediaDevice' `
                -FixDesc '按设备状态重载驱动（被禁用的直接启用，报错的禁用再启用），再重扫硬件、重启音频服务，最后回读确认是否真的恢复（需管理员）' -NeedAdmin $true
        } else {
            New-Check -Module $M -Id 'audio.media' -Name '声卡驱动状态' -Status 'FAIL' -Detail ('声卡设备异常：' + $list + '。这属于驱动没装好/装失败，命令行重载修不好，需要在设备管理器里更新或重装驱动。' + $idleNote) `
                -FixLabel '打开设备管理器' `
                -FixCode 'Start-Process devmgmt.msc' `
                -FixDesc '到「声音、视频和游戏控制器」里右键该设备 → 更新驱动程序；不行就先卸载，重启后让系统自动重装'
        }
    } else {
        $okNote = '主板/USB 声卡驱动加载正常。'
        if ($mediaIdle.Count -gt 0) { $okNote = ('声卡驱动加载正常；另有 {0} 个设备当前不在位/未启用（未接的 USB 声卡、未连接的蓝牙音频等），不算故障。' -f $mediaIdle.Count) }
        New-Check -Module $M -Id 'audio.media' -Name '声卡驱动状态' -Status 'OK' -Detail $okNote
    }

    # ---------- 9. 立体声混音（采集系统声音的老方案） ----------
    $stereo = @()
    try {
        $eps2 = @(Get-PnpDevice -Class AudioEndpoint -ErrorAction Stop | Where-Object { $_.FriendlyName -match '立体声|Stereo|混音|Mix' })
        $stereo = $eps2
    } catch { }
    if ($stereo.Count -gt 0) {
        New-Check -Module $M -Id 'audio.stereo' -Name '立体声混音设备' -Status 'INFO' `
            -Detail ('检测到混音/立体声设备：' + (($stereo | ForEach-Object { $_.FriendlyName }) -join '、') + '。如果直播软件用「音频输出采集」抓不到背景音乐，可以改选这个设备。')
    } else {
        New-Check -Module $M -Id 'audio.stereo' -Name '立体声混音设备' -Status 'INFO' `
            -Detail '未检测到「立体声混音」设备。多数声卡默认隐藏它——直播软件请不要靠它抓系统声音，改用「音频输出采集 / 应用程序音频采集」。'
    }
}

# ===================== 直播环境检测 =====================
function Invoke-AppChecks {
    $M = '环境'

    # ---------- 1. 直播软件进程 ----------
    $known = @()
    $procs = @()
    try { $procs = @(Get-Process -ErrorAction Stop) } catch { }
    $pat = 'obs|yy|live|douyin|kuaishou|bilibili|直播|伴侣|mumu|streamlabs'
    $hit = @($procs | Where-Object { $_.ProcessName -match $pat })
    $grouped = @($hit | Group-Object -Property ProcessName)
    foreach ($g in $grouped) {
        $mb = 0
        try { $mb = [math]::Round((($g.Group | Measure-Object -Property WorkingSet64 -Sum).Sum) / 1MB, 0) } catch { }
        if ($g.Count -gt 1) {
            $known += ('{0} × {1}（合计 {2}MB）' -f $g.Name, $g.Count, $mb)
        } else {
            $known += ('{0}（{1}MB）' -f $g.Name, $mb)
        }
    }
    if ($known.Count -gt 0) {
        New-Check -Module $M -Id 'app.proc' -Name '直播软件运行状态' -Status 'INFO' -Detail ('正在运行：' + ($known -join '、'))
    } else {
        New-Check -Module $M -Id 'app.proc' -Name '直播软件运行状态' -Status 'INFO' `
            -Detail '当前没有检测到 OBS / YY / 抖音直播伴侣 等直播软件在运行。要边开播边体检，请先开软件再来查。'
    }

    # ---------- 2. CPU/内存占用前五 ----------
    $top = @()
    try {
        $top = @(Get-Process | Where-Object { $_.ProcessName -notmatch '^(System|Idle|Registry|Memory Compression)$' -and $_.CPU -ne $null } |
            Sort-Object -Property CPU -Descending | Select-Object -First 5)
    } catch { }
    $topNames = @()
    foreach ($p in $top) {
        if ($p.CPU -ne $null) { $topNames += ('{0}({1}s)' -f $p.ProcessName, [math]::Round($p.CPU, 0)) }
    }
    if ($topNames.Count -gt 0) {
        New-Check -Module $M -Id 'app.cpu' -Name 'CPU 占用前五' -Status 'INFO' `
            -Detail ('按累计 CPU 时间排序：' + ($topNames -join '、') + '。若浏览器/游戏占用很高，先关掉再开播，编码器需要 CPU。')
    }

    # ---------- 3. 硬件加速 GPU 计划 ----------
    $hwsch = $null
    try { $hwsch = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name HwSchMode -ErrorAction Stop).HwSchMode } catch { }
    if ($hwsch -ne $null) {
        if ($hwsch -eq 2) {
            New-Check -Module $M -Id 'app.hwsch' -Name '硬件加速 GPU 计划' -Status 'OK' -Detail '已开启（HwSchMode=2），OBS 硬件编码性能更好。'
        } else {
            New-Check -Module $M -Id 'app.hwsch' -Name '硬件加速 GPU 计划' -Status 'INFO' -Detail ('未开启（HwSchMode=' + $hwsch + '）。如果 OBS 编码吃满 CPU，可以在「设置-系统-屏幕-显示卡」里打开硬件加速 GPU 计划。')
        }
    } else {
        New-Check -Module $M -Id 'app.hwsch' -Name '硬件加速 GPU 计划' -Status 'INFO' -Detail '未配置（默认值）。'
    }

    # ---------- 4. 显卡与驱动 ----------
    $gpuText = ''
    try {
        $vc = @(Get-CimInstance Win32_VideoController -ErrorAction Stop)
        foreach ($g in $vc) {
            $gpuText += ('{0}（驱动 {1}）; ' -f $g.Name, $g.DriverVersion)
        }
    } catch { }
    if ($gpuText -ne '') {
        New-Check -Module $M -Id 'app.gpu' -Name '显卡与驱动' -Status 'INFO' -Detail $gpuText.TrimEnd('; ')
    } else {
        New-Check -Module $M -Id 'app.gpu' -Name '显卡与驱动' -Status 'INFO' -Detail '未能读取显卡信息。'
    }

    # ---------- 5. 磁盘剩余空间 ----------
    try {
        $d = Get-PSDrive -Name C -ErrorAction Stop
        $freeGB = [math]::Round($d.Free / 1GB, 1)
        if ($freeGB -lt 5) {
            New-Check -Module $M -Id 'app.disk' -Name 'C 盘剩余空间' -Status 'WARN' `
                -Detail ('C 盘只剩 {0} GB。OBS 录制/缓存、系统临时文件都会卡，建议清一下。' -f $freeGB) `
                -FixLabel '打开磁盘清理' -FixCode 'Start-Process "cleanmgr.exe"' -FixDesc '打开 Windows 磁盘清理工具'
        } elseif ($freeGB -lt 20) {
            New-Check -Module $M -Id 'app.disk' -Name 'C 盘剩余空间' -Status 'WARN' -Detail ('C 盘剩余 {0} GB，录屏时偏紧张。' -f $freeGB)
        } else {
            New-Check -Module $M -Id 'app.disk' -Name 'C 盘剩余空间' -Status 'OK' -Detail ('C 盘剩余 {0} GB。' -f $freeGB)
        }
    } catch { }

    # ---------- 6. 游戏模式 / GameDVR ----------
    $dvr = $null
    try { $dvr = (Get-ItemProperty -Path 'HKCU:\System\GameConfigStore' -Name GameDVR_Enabled -ErrorAction Stop).GameDVR_Enabled } catch { }
    if ($dvr -ne $null -and $dvr -eq 1) {
        New-Check -Module $M -Id 'app.dvr' -Name '后台录制（GameDVR）' -Status 'WARN' `
            -Detail 'Windows 后台游戏录制是开启的，它会在你直播时再抢一份 GPU 编码资源，造成掉帧。' `
            -FixLabel '关闭后台录制' `
            -FixCode 'Set-ItemProperty -Path "HKCU:\System\GameConfigStore" -Name GameDVR_Enabled -Value 0; Write-Output "已关闭 GameDVR 后台录制"' `
            -FixDesc '关闭 Windows 后台游戏录制（不影响直播软件自己录制）'
    } elseif ($dvr -ne $null) {
        New-Check -Module $M -Id 'app.dvr' -Name '后台录制（GameDVR）' -Status 'OK' -Detail '后台录制已关闭，不会抢 GPU 编码资源。'
    }

    # ---------- 7. OBS 日志与崩溃 ----------
    $obsDir = Join-Path $env:APPDATA 'obs-studio'
    if (Test-Path -LiteralPath $obsDir) {
        $logDir = Join-Path $obsDir 'logs'
        $crashes = @()
        if (Test-Path -LiteralPath $logDir) {
            $crashes = @(Get-ChildItem -LiteralPath $logDir -Filter '*crash*' -ErrorAction SilentlyContinue)
        }
        if ($crashes.Count -gt 0) {
            New-Check -Module $M -Id 'app.obslog' -Name 'OBS 崩溃记录' -Status 'WARN' `
                -Detail ('OBS 日志目录里有 {0} 个崩溃记录。频繁崩溃时优先怀疑显卡驱动和编码器设置。' -f $crashes.Count) `
                -FixLabel '打开 OBS 日志目录' -FixCode 'Start-Process explorer.exe -ArgumentList $env:APPDATA\obs-studio\logs' -FixDesc '打开日志目录，可查看崩溃时间与错误码'
        } else {
            New-Check -Module $M -Id 'app.obslog' -Name 'OBS 崩溃记录' -Status 'OK' -Detail '未发现 OBS 崩溃日志。'
        }
    }

    # ---------- 8. 虚拟机/远程桌面提示 ----------
    if ($Script:IsAdmin -eq $false) {
        New-Check -Module $M -Id 'app.admin' -Name '当前权限' -Status 'INFO' `
            -Detail '当前以普通用户运行，部分修复（重启音频服务、关闭网卡节能、重启网卡）需要管理员权限。可用目录里的「以管理员启动.bat」。'
    } else {
        New-Check -Module $M -Id 'app.admin' -Name '当前权限' -Status 'OK' -Detail '已以管理员身份运行，全部修复动作可用。'
    }
}

# ===================== 系统故障修复（能开机的常见故障）=====================

# 常见蓝屏码对照：告诉人「这次是谁的锅」，而不是只丢一串十六进制
function Get-BugCheckName {
    param([string]$Code)
    $map = @{
        '0xA' = 'IRQL_NOT_LESS_OR_EQUAL：驱动或内存访问了不该访问的地址'
        '0x1E' = 'KMODE_EXCEPTION_NOT_HANDLED：驱动抛了没接住的异常'
        '0x3B' = 'SYSTEM_SERVICE_EXCEPTION：常见于显卡驱动或系统文件损坏'
        '0x50' = 'PAGE_FAULT_IN_NONPAGED_AREA：内存条或驱动读写了失效的内存页'
        '0x7E' = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED：某个驱动线程崩了'
        '0xD1' = 'DRIVER_IRQL_NOT_LESS_OR_EQUAL：网卡/显卡/杀软驱动冲突'
        '0x9F' = 'DRIVER_POWER_STATE_FAILURE：睡眠唤醒时驱动没响应'
        '0x124' = 'WHEA_UNCORRECTABLE_ERROR：硬件级错误，重点查 CPU 供电、内存、散热'
        '0x116' = 'VIDEO_TDR_FAILURE：显卡驱动超时，超频或驱动版本问题'
        '0xC2' = 'BAD_POOL_CALLER：驱动错误地释放了内存池'
        '0xEF' = 'CRITICAL_PROCESS_DIED：关键系统进程挂了，查系统文件和硬盘'
        '0x101' = 'CLOCK_WATCHDOG_TIMEOUT：CPU 卡死，多为核心降压/散热/供电'
        '0x139' = 'KERNEL_SECURITY_CHECK_FAILURE：内存或驱动破坏了内核结构'
        '0x7A' = 'KERNEL_DATA_INPAGE_ERROR：硬盘坏道或内存读不出来'
        '0x1000007E' = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED：驱动异常'
    }
    $k = $Code.Trim().ToUpperInvariant()
    $kk = $k -replace '^0X0*', '0x'
    if ($map.ContainsKey($kk)) { return $map[$kk] }
    if ($map.ContainsKey($k)) { return $map[$k] }
    return '这个代码不在常见对照表里，需要看 dump 文件定位'
}

# 从系统日志里捞最近的 BugCheck(1001) 与意外关机(41/6008)
function Get-BugCheckEvents {
    $out = @()
    try {
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1001 } -MaxEvents 40 -ErrorAction Stop)
        foreach ($e in $ev) {
            $msg = [string]$e.Message
            if ($msg -notmatch 'BugCheck') { continue }
            $code = ''
            $m = [regex]::Match($msg, '0x[0-9A-Fa-f]{8,16}')
            if ($m.Success) { $code = $m.Value }
            $out += [pscustomobject]@{ Time = $e.TimeCreated; Code = $code }
        }
    } catch { }
    return @($out | Sort-Object -Property Time -Descending)
}

# ===================== 网页直播检测 =====================
function Get-FtTicks {
    param($Raw)
    if ($null -eq $Raw) { return -1 }
    try {
        if ($Raw -is [byte[]]) {
            if ($Raw.Length -lt 8) { return -1 }
            return [BitConverter]::ToInt64($Raw, 0)
        }
        if ($Raw -is [string]) {
            $s = ([string]$Raw).Trim()
            if ($s -match '^\d+$') { return [int64]$s }
            return -1
        }
        return [int64]$Raw
    } catch { return -1 }
}

function Convert-FtValue {
    param($Raw)
    $ticks = Get-FtTicks $Raw
    if ($ticks -le 0) { return $null }
    try { return [DateTime]::FromFileTime($ticks) } catch { return $null }
}

# 读取 Windows 隐私权限里"哪个程序在用麦克风/摄像头"
# 位置：HKCU\...\CapabilityAccessManager\ConsentStore\<mic|camera>\NonPackaged\<把路径的 \ 换成 #>
# LastUsedTimeStart 有值、LastUsedTimeStop 为 0（或早于 Start）时，说明该程序正在占用
function Get-CapabilityUse {
    param([string]$Category)
    $out = @()
    $root = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\' + $Category + '\NonPackaged'
    if (-not (Test-Path -LiteralPath $root)) { return $out }
    foreach ($k in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
        try {
            $keyName = $k.PSChildName
            $full = $keyName.Replace('#', '\')
            $exe = [IO.Path]::GetFileName($full)
            $startRaw = $null
            $stopRaw = $null
            try { $startRaw = (Get-ItemProperty -LiteralPath $k.PSPath -Name 'LastUsedTimeStart' -ErrorAction Stop).LastUsedTimeStart } catch { }
            try { $stopRaw = (Get-ItemProperty -LiteralPath $k.PSPath -Name 'LastUsedTimeStop' -ErrorAction Stop).LastUsedTimeStop } catch { }
            $st = Get-FtTicks $startRaw
            $sp = Get-FtTicks $stopRaw
            $inUse = $false
            if ($st -gt 0) {
                if ($sp -lt 0) { $inUse = $true }
                elseif ($sp -le $st) { $inUse = $true }
            }
            if ($st -gt 0) {
                $out += [pscustomobject]@{
                    Exe   = $exe
                    Full  = $full
                    Start = (Convert-FtValue $startRaw)
                    InUse = $inUse
                    Ticks = $st
                }
            }
        } catch { }
    }
    return $out
}

function Invoke-WebChecks {
    # 网页直播查的是「这台机器上的浏览器与设备就绪度」，本质属于环境，归到环境模块里一起看
    $M = '环境'

    $browserMap = @{
        'chrome'        = 'Google Chrome'
        'msedge'        = 'Microsoft Edge'
        'firefox'       = 'Firefox'
        '360se'         = '360 安全浏览器'
        '360chrome'     = '360 极速浏览器'
        'QQBrowser'     = 'QQ 浏览器'
        'opera'         = 'Opera'
        'brave'         = 'Brave'
        'sogouexplorer' = '搜狗浏览器'
    }

    $browserProcs = @()
    $browserDescs = @()
    $browserPids = @()
    $browserExes = @()
    $totalWin = 0
    foreach ($k in @($browserMap.Keys)) {
        $ps = @(Get-Process -Name $k -ErrorAction SilentlyContinue)
        if ($ps.Count -gt 0) {
            $browserProcs += $ps
            foreach ($p in $ps) { $browserPids += $p.Id }
            $browserExes += ($k + '.exe')
            $mb = 0
            try { $mb = [math]::Round((($ps | Measure-Object -Property WorkingSet64 -Sum).Sum) / 1MB, 0) } catch { }
            $winCount = @($ps | Where-Object { $_.MainWindowTitle -ne '' }).Count
            $totalWin += $winCount
            $browserDescs += ('{0}（{1} 个进程，占 {2}MB，{3} 个窗口）' -f $browserMap[$k], $ps.Count, $mb, $winCount)
        }
    }

    $pidSet = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($id in $browserPids) { [void]$pidSet.Add([int]$id) }

    # ---------- 1. 浏览器（网页直播的"直播软件"） ----------
    if ($browserDescs.Count -gt 0 -and $totalWin -gt 0) {
        New-Check -Module $M -Id 'web.proc' -Name '网页·浏览器状态' -Status 'OK' `
            -Detail ('网页直播用的浏览器正在使用中：' + ($browserDescs -join '、') + '。网页开播靠的就是浏览器，它卡住整个直播就卡。')
    } elseif ($browserDescs.Count -gt 0) {
        New-Check -Module $M -Id 'web.proc' -Name '网页·浏览器状态' -Status 'INFO' `
            -Detail ('浏览器进程在后台驻留着（' + ($browserDescs -join '、') + '），但没有打开的窗口，说明这会没在用它。要查网页直播，请先打开浏览器、进入开播页面再体检。')
    } else {
        New-Check -Module $M -Id 'web.proc' -Name '网页·浏览器状态' -Status 'INFO' `
            -Detail '当前没有检测到 Chrome / Edge / Firefox / 360 / QQ 浏览器在运行。如果你用的是网页版开播，请先打开浏览器并进入开播页面再体检。'
    }

    # ---------- 2. 画面尺寸（屏幕分辨率 / 缩放 / 浏览器窗口） ----------
    $screenW = 0
    $screenH = 0
    $scalePct = 0
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $bd = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $screenW = $bd.Width
        $screenH = $bd.Height
    } catch { }
    try {
        $apd = (Get-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name 'AppliedDPI' -ErrorAction Stop).AppliedDPI
        if ($apd -ne $null) { $scalePct = [math]::Round([double]$apd / 96 * 100, 0) }
    } catch { }
    if ($scalePct -eq 0) {
        try {
            $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
            $dx = $g.DpiX
            $g.Dispose()
            if ($dx -gt 0) { $scalePct = [math]::Round([double]$dx / 96 * 100, 0) }
        } catch { }
    }

    $winPart = ''
    $mainProc = $null
    foreach ($p in $browserProcs) {
        try {
            if ($p.MainWindowHandle.ToInt64() -gt 0 -and $p.MainWindowTitle -ne '') { $mainProc = $p; break }
        } catch { }
    }
    if ($mainProc -ne $null) {
        try {
            $hwnd = $mainProc.MainWindowHandle
            $rc = [LiveDoc.WinInfo]::GetRect($hwnd)
            $stt = [LiveDoc.WinInfo]::GetState($hwnd)
            if ($rc -ne $null -and $rc.Length -ge 4) {
                $ww = $rc[2] - $rc[0]
                $wh = $rc[3] - $rc[1]
                $stateText = '普通窗口'
                if ($stt -eq 1) { $stateText = '已最大化' }
                elseif ($stt -eq 2) { $stateText = '已最小化（画面不会被采集）' }
                $winPart = ('当前窗口 {0}×{1}，{2}；标题「{3}」' -f $ww, $wh, $stateText, $mainProc.MainWindowTitle)
                if ($stt -eq 1 -and $screenW -gt 0) {
                    $winPart += ('，最大化后实际可用画面就是屏幕的 {0}×{1}' -f $screenW, $screenH)
                }
            }
        } catch { }
    }

    if ($screenW -gt 0) {
        $scText = ('显示器 {0}×{1}' -f $screenW, $screenH)
        if ($scalePct -gt 0) { $scText += ('，系统缩放 {0}%' -f $scalePct) }
        if ($winPart -ne '') { $scText += '；' + $winPart }
        $note = '网页直播的画面尺寸由「浏览器窗口 × 页面里的开播设置」共同决定：浏览器窗口没最大化、或页面选了较低的分辨率，观众看到的就糊。'
        if ($screenW -ge 1920) { $note += ' 本机屏幕够 1080P，开播时把浏览器窗口最大化、页面分辨率选 1920×1080 最合适。' }
        New-Check -Module $M -Id 'web.screen' -Name '网页·画面与窗口' -Status 'INFO' -Detail ($scText + '。' + $note)
    } else {
        New-Check -Module $M -Id 'web.screen' -Name '网页·画面与窗口' -Status 'INFO' -Detail '未能读取显示器分辨率。'
    }

    # ---------- 3. 浏览器是否在采集麦克风 ----------
    $micAll = @(Get-CapabilityUse 'microphone')
    $micBrowser = @($micAll | Where-Object { $browserExes -contains $_.Exe })
    $micUsing = @($micBrowser | Where-Object { $_.InUse })
    $micName = ''
    try {
        $eps = @(Get-PnpDevice -Class AudioEndpoint -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'OK' })
        $mm = @($eps | Where-Object { $_.FriendlyName -match 'Microphone|麦克风|Mic' })
        if ($mm.Count -gt 0) { $micName = $mm[0].FriendlyName }
    } catch { }

    if ($micUsing.Count -gt 0) {
        $who = ($micUsing | ForEach-Object { $_.Exe + '（' + $_.Start.ToString('HH:mm:ss') + ' 开始）' }) -join '、'
        $txt = ('浏览器正在采集麦克风：{0}。说明网页确实拿到了你的声音。' -f $who)
        if ($micName -ne '') { $txt += (' 它用的就是系统默认录音设备：{0}，这个设备的音量/静音状态见「音频」模块。' -f $micName) }
        New-Check -Module $M -Id 'web.mic' -Name '网页麦克风占用' -Status 'OK' -Detail $txt
    } elseif ($micBrowser.Count -gt 0) {
        $last = ($micBrowser | Sort-Object -Property Ticks -Descending)[0]
        $lt = ''
        try { $lt = $last.Start.ToString('yyyy-MM-dd HH:mm:ss') } catch { }
        $devPart = ''
        if ($micName -ne '') { $devPart = ('本机录音设备是「{0}」，网页直播默认就用它。' -f $micName) }
        New-Check -Module $M -Id 'web.mic' -Name '网页麦克风占用' -Status 'INFO' `
            -Detail ('浏览器运行着，但当前没有在采集麦克风。最近一次占用是 {0}（{1}）。{2} 如果此时你正在网页开播、观众听不到你说话，那原因就在这：浏览器根本没拿到麦克风——检查网页里的麦克风授权弹窗，以及开播页里选的输入设备是不是它。' -f $last.Exe, $lt, $devPart)
    } else {
        New-Check -Module $M -Id 'web.mic' -Name '网页麦克风占用' -Status 'INFO' `
            -Detail '没有任何浏览器在采集麦克风（也没查到历史占用记录）。网页开播前请先在页面上点「允许」授权麦克风。'
    }

    # ---------- 4. 浏览器是否在采集摄像头 ----------
    # Windows 里这类占用记录放在 ConsentStore\webcam，不是 camera；键名写错会永远查不到"正在用摄像头"
    $camDevs = @()
    try { $camDevs = @(Get-PnpDevice -Class Camera -ErrorAction SilentlyContinue) } catch { }
    if ($camDevs.Count -eq 0) {
        try { $camDevs = @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object { $_.PNPClass -eq 'Camera' }) } catch { }
    }
    $hasCam = (@($camDevs | Where-Object { $_.Status -eq 'OK' }).Count -gt 0)
    $camBrowser = @(Get-CapabilityUse 'webcam' | Where-Object { $browserExes -contains $_.Exe })
    $camUsing = @($camBrowser | Where-Object { $_.InUse })
    if ($camUsing.Count -gt 0) {
        $who = ($camUsing | ForEach-Object { $_.Exe + '（' + $_.Start.ToString('HH:mm:ss') + ' 开始）' }) -join '、'
        New-Check -Module $M -Id 'web.cam' -Name '网页摄像头占用' -Status 'OK' `
            -Detail ('浏览器正在采集摄像头：{0}。摄像头被别的程序占着时，网页这边是抢不到的，现在没有冲突。' -f $who)
    } elseif (-not $hasCam) {
        New-Check -Module $M -Id 'web.cam' -Name '网页摄像头占用' -Status 'INFO' `
            -Detail '本机没有任何可用的摄像头设备（内置摄像头、USB 摄像头都没有），所以网页直播不可能出人像，工具查不到「正在占用」也是正常的。要出人像得先接一个摄像头，或用手机当电脑摄像头；如果这场直播本来只推屏幕 + 麦克风，这一项可以忽略。'
    } elseif ($camBrowser.Count -gt 0) {
        $last = ($camBrowser | Sort-Object -Property Ticks -Descending)[0]
        New-Check -Module $M -Id 'web.cam' -Name '网页摄像头占用' -Status 'INFO' `
            -Detail ('本机有摄像头，但浏览器当前没在使用它（最近一次是 {0} 的 {1}）。网页直播只用录屏/只用麦克风时可以忽略这一项；如果页面要出人像却没画面，就是页面没授权摄像头，或被其它软件（视频会议、相机 App）占着。' -f $last.Exe, $(try { $last.Start.ToString('yyyy-MM-dd HH:mm:ss') } catch { '' }))
    } else {
        New-Check -Module $M -Id 'web.cam' -Name '网页摄像头占用' -Status 'INFO' `
            -Detail '没有浏览器在使用摄像头。如果网页直播要出人像，请检查摄像头授权，以及是否被其它程序（如视频会议、相机 App）占用。'
    }

    # ---------- 5. 网页与服务器的连接 ----------
    $conns = @()
    if ($browserPids.Count -gt 0) {
        try {
            $conns = @(Get-NetTCPConnection -State Established -ErrorAction Stop | Where-Object { $pidSet.Contains([int]$_.OwningProcess) })
        } catch { }
    }
    if ($conns.Count -gt 0) {
        $c443 = @($conns | Where-Object { $_.RemotePort -eq 443 }).Count
        $api441 = @($conns | Where-Object { $_.RemotePort -eq 80 }).Count
        $hosts = @($conns | ForEach-Object { '{0}:{1}' -f $_.RemoteAddress, $_.RemotePort } | Sort-Object -Unique)
        $show = ($hosts | Select-Object -First 5) -join '、'
        if ($hosts.Count -gt 5) { $show += (' 等 {0} 个地址' -f $hosts.Count) }
        $stat = 'OK'
        $txt = ('浏览器共 {0} 条已建立连接，其中 443（HTTPS）{1} 条、80 端口 {2} 条。{3}' -f $conns.Count, $c443, $api441, $show)
        if ($c443 -eq 0) {
            $stat = 'WARN'
            $txt += ' 一条 443 连接都没有，说明网页跟服务器是断的——刷新页面重新进入开播页，或先查「网络」模块里的 HTTPS 端口与 DNS。'
        } else {
            $txt += ' 有 443 连接，说明网页和服务器之间是通的。'
        }
        if ($stat -eq 'OK') {
            # 连接本身就是好的，不给修复按钮——给了会让人以为这里还有问题，点了也只是白刷一次 DNS
            New-Check -Module $M -Id 'web.net' -Name '网页与服务器连接' -Status 'OK' -Detail $txt
        } else {
            New-Check -Module $M -Id 'web.net' -Name '网页与服务器连接' -Status $stat -Detail $txt `
                -FixLabel '刷新 DNS 并复测连接' -FixCode 'Clear-DnsClientCache; Write-Output "DNS 缓存已刷新，正在复测 www.douyin.com 的 443 端口…"; $t = (Test-NetConnection -ComputerName www.douyin.com -Port 443 -WarningAction SilentlyContinue).TcpTestSucceeded; if ($t) { Write-Output "复测通过：www.douyin.com:443 能连上。回浏览器按 Ctrl+F5 强制刷新开播页" } else { Write-Output "复测没通：还是连不上 www.douyin.com:443。这说明不是 DNS 缓存的事，去查代理/防火墙/本机网络，或确认平台是不是在维护" }' -FixDesc '清空本机 DNS 缓存，随后立即实测一次 443 端口：通则说明只是解析缓存过期，仍不通说明问题不在 DNS，需要按上面的提示查别的地方'
        }
    } elseif ($browserPids.Count -gt 0 -and $totalWin -gt 0) {
        New-Check -Module $M -Id 'web.net' -Name '网页与服务器连接' -Status 'WARN' `
            -Detail '浏览器开着窗口，但没有查到任何已建立的网络连接。如果此时页面是打不开/一直转圈，问题在网络层：先看「网络」模块的 DNS、代理、443 端口三项。' `
            -FixLabel '刷新 DNS 并复测连接' -FixCode 'Clear-DnsClientCache; Write-Output "DNS 缓存已刷新，正在复测 www.douyin.com 的 443 端口…"; $t = (Test-NetConnection -ComputerName www.douyin.com -Port 443 -WarningAction SilentlyContinue).TcpTestSucceeded; if ($t) { Write-Output "复测通过：www.douyin.com:443 能连上。回浏览器按 Ctrl+F5 强制刷新开播页" } else { Write-Output "复测没通：还是连不上 www.douyin.com:443。这说明不是 DNS 缓存的事，去查代理/防火墙/本机网络，或确认平台是不是在维护" }' -FixDesc '清空本机 DNS 缓存，随后立即实测一次 443 端口：通则说明只是解析缓存过期，仍不通说明问题不在 DNS，需要按上面的提示查别的地方'
    } elseif ($browserPids.Count -gt 0) {
        New-Check -Module $M -Id 'web.net' -Name '网页与服务器连接' -Status 'INFO' `
            -Detail '浏览器进程在，但没有打开的窗口，没有可检测的网页连接。进入开播页面后再体检才能看到连接情况。'
    } else {
        New-Check -Module $M -Id 'web.net' -Name '网页与服务器连接' -Status 'INFO' `
            -Detail '没有浏览器在运行，无法检测网页连接。请先打开网页开播页再体检。'
    }

    # ---------- 6. 上行带宽（判断是否真在推流） ----------
    # 坑：Get-NetAdapterStatistics 的 OutboundBytes 在 Realtek 等不少网卡驱动上恒为 0，
    # 只信它会把「明明在推流」误判成「没有上行」。这里优先用系统性能计数器 Bytes Sent/sec。
    $upRate = -1
    $upOn = ''
    try {
        $cs = @((Get-Counter -Counter '\Network Interface(*)\Bytes Sent/sec' -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop).CounterSamples)
        $real = @($cs | Where-Object { $_.InstanceName -notmatch 'loopback|isatap|teredo|6to4|pseudo|tunnel|vpn|bluetooth|wi-fi direct' })
        if ($real.Count -eq 0) { $real = $cs }
        $bestUp = ($real | Sort-Object -Property CookedValue -Descending)[0]
        if ($bestUp -ne $null -and $bestUp.CookedValue -ge 0) {
            $upRate = [math]::Round([double]$bestUp.CookedValue * 8 / 1MB, 2)
            $upOn = [string]$bestUp.InstanceName
        }
    } catch { }
    if ($upRate -lt 0) {
        # 兜底：按网卡累计字节算差值（只有部分驱动有数）
        try {
            $ups = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })
            if ($ups.Count -gt 0) {
                $s1 = 0
                foreach ($a in $ups) {
                    try { $s1 += [double](Get-NetAdapterStatistics -Name $a.Name -ErrorAction Stop).OutboundBytes } catch { }
                }
                Start-Sleep -Milliseconds 900
                $s2 = 0
                foreach ($a in $ups) {
                    try { $s2 += [double](Get-NetAdapterStatistics -Name $a.Name -ErrorAction Stop).OutboundBytes } catch { }
                }
                if ($s2 -gt $s1) { $upRate = [math]::Round((($s2 - $s1) / 0.9) * 8 / 1MB, 2) }
            }
        } catch { }
    }
    $upAdp = ''
    if ($upOn -ne '') {
        try {
            $adpM = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceDescription.ToLower() -eq $upOn })
            if ($adpM.Count -gt 0) { $upAdp = [string]$adpM[0].Name }
        } catch { }
    }

    if ($upRate -ge 0) {
        $onPart = ''
        if ($upAdp -ne '') { $onPart = ('（网卡「{0}」）' -f $upAdp) }
        $rateText = ('当前整机上行 {0} Mbps{1}' -f [math]::Round($upRate, 2), $onPart)
        if ($upRate -ge 2) {
            New-Check -Module $M -Id 'web.upload' -Name '网页·上行推流速率' -Status 'OK' `
                -Detail ($rateText + '。这个量已经达到直播推流的水平，说明画面/音频确实在往外发。网页直播一般 1.5~6 Mbps，太高会挤爆上行、引发卡顿和掉线。')
        } elseif ($upRate -ge 0.3) {
            New-Check -Module $M -Id 'web.upload' -Name '网页·上行推流速率' -Status 'INFO' `
                -Detail ($rateText + '。有上传但不算高：可能还没真正开播，或开播的分辨率/码率设得很低（画质会糊）。')
        } else {
            New-Check -Module $M -Id 'web.upload' -Name '网页·上行推流速率' -Status 'INFO' `
                -Detail ($rateText + '。基本没有上行流量。如果页面显示"正在直播"却只有这么点上传，多半是推流根本没发出去——回看「网页与服务器连接」这一项。')
        }
    } else {
        New-Check -Module $M -Id 'web.upload' -Name '网页·上行推流速率' -Status 'INFO' -Detail '未能读取网卡统计，跳过上行速率采样。'
    }
}

# ===================== 执行全部检测 =====================
function Invoke-AllChecks {
    $Script:Results.Clear()
    $Script:Fixes = @{}
    Add-Log '开始全面体检'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-AudioChecks
    Invoke-NetworkChecks
    Invoke-AppChecks
    Invoke-WebChecks
    $sw.Stop()
    $Script:LastRunText = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ('（耗时 {0} 秒）' -f [math]::Round($sw.Elapsed.TotalSeconds, 1))
    Add-Log ('体检完成，共 {0} 项，耗时 {1}s' -f $Script:Results.Count, [math]::Round($sw.Elapsed.TotalSeconds, 1))
}

# ===================== 报告导出 =====================
function Get-ReportText {
    param([string]$Scope = 'all')
    $scopeCn = @{ 'all' = '全项体检'; 'net' = '网络'; 'audio' = '音频'; 'app' = '环境'; 'web' = '网页直播' }
    $scopeName = $scopeCn[$Scope]
    if (-not $scopeName) { $scopeName = '全项体检' }
    $pick = @()
    $items = @($Script:Results)
    if ($Scope -eq 'net') { $pick = @('网络') }
    elseif ($Scope -eq 'audio') { $pick = @('音频') }
    elseif ($Scope -eq 'web') {
        # 网页直播这几项归在「环境」模块下，用 Id 前缀区分，避免把整个环境块一起导出去
        $items = @($items | Where-Object { [string]$_.Id -like 'web.*' })
    } elseif ($Scope -eq 'app') {
        $items = @($items | Where-Object { [string]$_.Module -like '*环境*' -and [string]$_.Id -notlike 'web.*' })
    }
    if ($pick.Count -gt 0) {
        $items = @($items | Where-Object {
                $m = [string]$_.Module
                $hit = $false
                foreach ($p in $pick) { if ($m -like ('*' + $p + '*')) { $hit = $true; break } }
                $hit
            })
    }
    $sb = New-Object System.Text.StringBuilder
    $failCount = @($items | Where-Object { $_.Status -eq 'FAIL' }).Count
    $warnCount = @($items | Where-Object { $_.Status -eq 'WARN' }).Count
    [void]$sb.AppendLine(('CNTR — 体检报告　v' + $Script:Version))
    [void]$sb.AppendLine('生成时间：' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
    [void]$sb.AppendLine('报告范围：' + $scopeName)
    [void]$sb.AppendLine('主机：' + $env:COMPUTERNAME + '  用户权限：' + $(if ($Script:IsAdmin) { '管理员' } else { '普通用户' }))
    if ($items.Count -eq 0) {
        [void]$sb.AppendLine('结论：本次还没有「' + $scopeName + '」的检测结果，请先在对应页面执行一次检测。')
        return $sb.ToString()
    }
    [void]$sb.AppendLine(('结论：异常 {0} 项，警告 {1} 项，共 {2} 项' -f $failCount, $warnCount, $items.Count))
    [void]$sb.AppendLine(''.PadRight(60, '='))
    $lastModule = ''
    foreach ($r in $items) {
        if ($r.Module -ne $lastModule) {
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine('【' + $r.Module + '】')
            $lastModule = $r.Module
        }
        [void]$sb.AppendLine(('[{0}] {1}' -f $r.Status, $r.Name))
        [void]$sb.AppendLine('      ' + $r.Detail)
        if ($Script:Fixes.ContainsKey($r.Id)) {
            [void]$sb.AppendLine('      修复建议：' + $Script:Fixes[$r.Id].Label)
        }
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(''.PadRight(60, '='))
    [void]$sb.AppendLine('说明：[OK] 正常  [WARN] 建议处理  [FAIL] 就是故障根源  [INFO] 仅供参考')
    return $sb.ToString()
}

function Get-DesktopDir {
    $d = ''
    try { $d = [Environment]::GetFolderPath([Environment+SpecialFolder]::Desktop) } catch { }
    if (-not $d -or -not (Test-Path -LiteralPath $d)) { $d = Join-Path $env:USERPROFILE 'Desktop' }
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    return $d
}

function Export-Report {
    param([string]$Scope = 'all')
    $scopeCn = @{ 'all' = '全项体检'; 'net' = '网络'; 'audio' = '音频'; 'app' = '环境'; 'web' = '网页直播' }
    $tag = $scopeCn[$Scope]
    if (-not $tag) { $tag = '全项体检' }
    # 默认直接落在桌面，点哪个功能页就只导那一项的结果
    $dir = Get-DesktopDir
    $file = Join-Path $dir ('CNTR报告_' + $tag + '_' + (Get-Date).ToString('yyyyMMdd_HHmmss') + '.txt')
    [IO.File]::WriteAllText($file, (Get-ReportText -Scope $Scope), (New-Object System.Text.UTF8Encoding($true)))
    Add-Log ('报告已导出到桌面：' + $file)
    return $file
}

# ===================== 命令行模式 =====================
function Show-CliReport {
    $failCount = @($Script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
    $warnCount = @($Script:Results | Where-Object { $_.Status -eq 'WARN' }).Count
    Write-Host ''
    Write-Host '==============================================' -ForegroundColor DarkGray
    Write-Host (' CNTR v' + $Script:Version + ' — 命令行体检') -ForegroundColor Cyan
    Write-Host (' 时间：' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) -ForegroundColor DarkGray
    Write-Host '==============================================' -ForegroundColor DarkGray
    foreach ($r in $Script:Results) {
        $color = 'Gray'
        switch ($r.Status) {
            'OK'   { $color = 'Green' }
            'WARN' { $color = 'Yellow' }
            'FAIL' { $color = 'Red' }
            'INFO' { $color = 'DarkCyan' }
        }
        Write-Host ('[' + $r.Status + '] ') -NoNewline -ForegroundColor $color
        Write-Host ($r.Module + ' / ' + $r.Name + ' — ' + $r.Detail)
        if ($Script:Fixes.ContainsKey($r.Id)) {
            Write-Host ('       → 修复：' + $Script:Fixes[$r.Id].Label) -ForegroundColor DarkYellow
        }
    }
    Write-Host ''
    Write-Host ('结论：异常 {0} 项，警告 {1} 项' -f $failCount, $warnCount) -ForegroundColor $(if ($failCount -gt 0) { 'Red' } elseif ($warnCount -gt 0) { 'Yellow' } else { 'Green' })
}

# ===================== 软件卸载：清单枚举与注册表访问（v1.9.4 起） =====================
# 说明：这几个函数放在 GUI 外面，命令行 -diag swlist 也调用同一套枚举逻辑，
#       保证「界面上看到的」和「命令行看到的」是同一份数据。
function Sw-Fmt {
    param($B)
    $b0 = [double]$B
    if ($b0 -le 0) { return '—' }
    if ($b0 -ge 1073741824) { return ('{0:N2} GB' -f ($b0 / 1073741824)) }
    if ($b0 -ge 1048576) { return ('{0:N1} MB' -f ($b0 / 1048576)) }
    if ($b0 -ge 1024) { return ('{0:N0} KB' -f ($b0 / 1024)) }
    return ('{0:N0} 字节' -f $b0)
}

function Sw-Bytes {
    param($Path)
    try {
        if (-not $Path) { return [double]0 }
        if ([IO.File]::Exists($Path)) { return [double](New-Object IO.FileInfo($Path)).Length }
        if (-not [IO.Directory]::Exists($Path)) { return [double]0 }
        $sum = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
        if ($null -eq $sum) { return [double]0 }
        return [double]$sum
    } catch { return [double]0 }
}

# 从显示名里挤出可用于「目录名 / 快捷方式名」匹配的关键词
function Get-SwKeyName {
    param($Name, $Pub)
    $n = [string]$Name
    if (-not $n) { return '' }
    $n = [regex]::Replace($n, '[（(][^)）]*[)）]', ' ')
    $n = [regex]::Replace($n, '(?i)(^|\s)(x64|x86|64-bit|32-bit|64位|32位)(\s|$)', ' ')
    $n = [regex]::Replace($n, '(?i)\b(v?\d+(\.\d+){1,3})\b', ' ')
    $n = $n -replace [string][char]0x2122, ''
    $n = $n -replace [string][char]0x00AE, ''
    $n = $n -replace [string][char]0x00A9, ''
    $n = ($n -replace '\s+', ' ').Trim()
    $n = $n.TrimEnd('-', '_', '.', ',', ' ')
    if ($n.Length -lt 3) { return ([string]$Name).Trim() }
    return $n
}

function Get-SwUninstallRoots {
    return @(
        [PSCustomObject]@{ Key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Hive = 'HKEY_LOCAL_MACHINE'; Sub = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = '64位'; View = '64' },
        [PSCustomObject]@{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Hive = 'HKEY_LOCAL_MACHINE'; Sub = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = '32位'; View = '32' },
        [PSCustomObject]@{ Key = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Hive = 'HKEY_CURRENT_USER'; Sub = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = '当前用户'; View = 'HKCU' }
    )
}

# 枚举本机已安装软件（三个注册表位置：HKLM 64 位 / HKLM 32 位 / HKCU）
# 过滤规则：没显示名、SystemComponent=1、带 ParentKeyName 的补丁子项、ReleaseType 是更新/补丁的，都不算「软件」
function Get-InstalledSoftware {
    param([switch]$IncludeSystem)
    $list = New-Object System.Collections.ArrayList
    $skipRel = @('Update', 'Hotfix', 'Security Update', 'Service Pack', 'Update Rollup', 'Hotfix Rollup', 'ServicePack')
    foreach ($rt in (Get-SwUninstallRoots)) {
        if (-not (Test-Path -LiteralPath $rt.Key)) { continue }
        $subs = @()
        try { $subs = @(Get-ChildItem -LiteralPath $rt.Key -ErrorAction SilentlyContinue) } catch { $subs = @() }
        foreach ($sk in $subs) {
            $p = $null
            try { $p = Get-ItemProperty -LiteralPath $sk.PSPath -ErrorAction Stop } catch { continue }
            $nm = ''
            try { $nm = [string]$p.DisplayName } catch { $nm = '' }
            if (-not $nm) { continue }
            if (-not $IncludeSystem) {
                $sc = 0
                try { if ($p.SystemComponent -ne $null) { $sc = [int]$p.SystemComponent } } catch { $sc = 0 }
                if ($sc -eq 1) { continue }
                $pk = ''
                try { $pk = [string]$p.ParentKeyName } catch { $pk = '' }
                if ($pk) { continue }
                $rel = ''
                try { $rel = [string]$p.ReleaseType } catch { $rel = '' }
                if ($rel -and ($skipRel -contains $rel)) { continue }
                # 微软自己的补丁子键（KB 名）也不算
                $kb = [string]$sk.PSChildName
                if ($kb -match '^KB\d{6,}') { continue }
            }
            $ver = ''
            try { $ver = [string]$p.DisplayVersion } catch { $ver = '' }
            $pub = ''
            try { $pub = [string]$p.Publisher } catch { $pub = '' }
            $loc = ''
            try { $loc = [string]$p.InstallLocation } catch { $loc = '' }
            $un = ''
            try { $un = [string]$p.UninstallString } catch { $un = '' }
            $qi = ''
            try { $qi = [string]$p.QuietUninstallString } catch { $qi = '' }
            # 系统 AppCompat 兼容性数据库（sdbinst）不是用户装的软件，别列出来
            if (-not $IncludeSystem) {
                if ($un -match '(?i)sdbinst\.exe') { continue }
            }
            $icon = ''
            try { $icon = [string]$p.DisplayIcon } catch { $icon = '' }
            $sz = 0
            try { if ($p.EstimatedSize -ne $null) { $sz = [long]$p.EstimatedSize } } catch { $sz = 0 }
            $dt = ''
            $dtSrc = ''
            # 安装时间优先取安装目录的创建时间（第一次落盘的日期）。
            # 原因：Edge / Chrome / Copilot 这类会自己更新的软件，会把注册表里的 InstallDate
            # 改写成"最近一次版本安装"的日期，于是天天显示"今天装的"，一看就不对。
            try {
                $probe = ([string]$loc).Trim().Trim('"')
                if ((-not $probe) -or (-not [IO.Directory]::Exists($probe))) {
                    $probe = ''
                    if ($icon) {
                        $ip = ([string]$icon).Split(',')[0].Trim().Trim('"')
                        if ($ip -and [IO.File]::Exists($ip)) { $probe = [IO.Path]::GetDirectoryName($ip) }
                    }
                }
                if ($probe -and [IO.Directory]::Exists($probe)) {
                    $cd = (Get-Item -LiteralPath $probe -ErrorAction Stop).CreationTime
                    if (($cd.Year -ge 2000) -and ($cd -le (Get-Date).AddDays(1))) {
                        $dt = $cd.ToString('yyyy-MM-dd')
                        $dtSrc = '安装目录创建时间'
                    }
                }
            } catch { }
            if (-not $dt) {
                try {
                    $raw = $p.InstallDate
                    if ($raw -ne $null) {
                        $s = [string]$raw
                        if ($s -match '^\d{8}$') { $dt = $s.Substring(0, 4) + '-' + $s.Substring(4, 2) + '-' + $s.Substring(6, 2); $dtSrc = '注册表 InstallDate' }
                        elseif ($s -match '^\d{4}-\d{2}-\d{2}') { $dt = $s.Substring(0, 10); $dtSrc = '注册表 InstallDate' }
                    }
                } catch { }
            }
            $regFull = $rt.Hive + '\' + $rt.Sub + '\' + $sk.PSChildName
            [void]$list.Add([PSCustomObject]@{
                    Name            = ([string]$nm).Trim()
                    Version         = ([string]$ver).Trim()
                    Publisher       = ([string]$pub).Trim()
                    SizeKB          = $sz
                    InstallDate     = $dt
                    InstallDateFrom = $dtSrc
                    Scope           = $rt.Scope
                    View            = $rt.View
                    RegFull         = $regFull
                    RegRoot         = $rt.Key
                    Uninstall       = ([string]$un).Trim()
                    Quiet           = ([string]$qi).Trim()
                    InstallLocation = ([string]$loc).Trim()
                    DisplayIcon     = ([string]$icon).Trim()
                    Keyword         = (Get-SwKeyName $nm $pub)
                })
        }
    }
    if ($list.Count -eq 0) { return @() }
    return @($list | Sort-Object -Property Name)
}

function Get-SwRegPath {
    param([string]$Full)
    return ('Registry::' + $Full)
}

function Test-SwRegKey {
    param([string]$Full)
    try { if (-not $Full) { return $false } return (Test-Path -LiteralPath (Get-SwRegPath $Full)) } catch { return $false }
}

# 列出某个卸载注册表项下的全部值（用来给用户看「这个软件在注册表里写了什么」）
function Get-SwRegValues {
    param([string]$Full)
    $out = New-Object System.Collections.ArrayList
    if (-not $Full) { return @() }
    try {
        $k = Get-Item -LiteralPath (Get-SwRegPath $Full) -ErrorAction Stop
        $names = @($k.GetValueNames())
        foreach ($n in $names) {
            $vn = [string]$n
            if (-not $vn) { $vn = '(默认)' }
            $v = ''
            try { $v = $k.GetValue($n) } catch { $v = '' }
            if ($v -is [array]) { $v = ($v -join '; ') }
            $v = [string]$v
            if ($v.Length -gt 400) { $v = $v.Substring(0, 400) + ' …' }
            $kind = ''
            try { $kind = [string]$k.GetValueKind($n) } catch { $kind = '' }
            [void]$out.Add([PSCustomObject]@{ Name = $vn; Value = $v; Kind = $kind })
        }
    } catch { }
    return @($out)
}

# 删一个注册表项（连子项），删完回读；返回 $true 表示确认已不存在
function Remove-SwRegKey {
    param([string]$Full)
    if (-not $Full) { return $true }
    $p = Get-SwRegPath $Full
    try {
        if (-not (Test-Path -LiteralPath $p)) { return $true }
        Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction Stop
        return (-not (Test-Path -LiteralPath $p))
    } catch {
        return $false
    }
}

# 这些目录永远不许被「清残留」删掉
function Get-SwProtectedPaths {
    $arr = @(
        'C:\', 'C:\Windows', 'C:\Windows\System32', 'C:\Program Files', 'C:\Program Files (x86)',
        'C:\ProgramData', 'C:\Users', 'C:\Users\Public',
        ($env:SystemDrive + '\'),
        ([Environment]::GetFolderPath('UserProfile')),
        ([Environment]::GetFolderPath('LocalApplicationData')),
        ([Environment]::GetFolderPath('ApplicationData')),
        ([Environment]::GetFolderPath('Desktop')),
        ([Environment]::GetFolderPath('ProgramFiles'))
    )
    return @($arr | Where-Object { $_ })
}

function Test-SwPathSafe {
    param([string]$Path)
    if (-not $Path) { return $false }
    $full = $Path.TrimEnd('\')
    if ($full.Length -lt 8) { return $false }
    foreach ($p in (Get-SwProtectedPaths)) {
        $pp = $p.TrimEnd('\')
        if ((-not $pp) -or ($pp.Length -lt 3)) { continue }
        if ($full -eq $pp) { return $false }
    }
    # 根目录（C:\）与 1 级目录（C:\Users 等）一律不许
    try {
        $seg = ($full -split '\\').Count
        if ($seg -le 2) { return $false }
    } catch { }
    if ($full -match '^[A-Za-z]:\\?$') { return $false }
    return $true
}

# 找「这个软件可能在哪些目录里留了东西」：安装目录 + Program Files / ProgramData / AppData / Local\Programs 下同名目录
function Get-SwDirCandidates {
    param($Sw)
    $res = New-Object System.Collections.ArrayList
    $seen = @{}
    $kw = [string]$Sw.Keyword
    if (-not $kw) { $kw = [string]$Sw.Name }
    if (-not $kw) { return @() }

    $push = {
        param($p)
        if (-not $p) { return }
        $s = [string]$p
        if ([string]::IsNullOrWhiteSpace($s)) { return }
        $s = $s.Trim().Trim('"').TrimEnd('\')
        if ($s.Length -lt 4) { return }
        if (-not [IO.Directory]::Exists($s)) { return }
        $k = $s.ToLower()
        if ($seen.ContainsKey($k)) { return }
        $seen[$k] = $true
        [void]$res.Add([PSCustomObject]@{ Path = $s; Why = '安装目录' })
    }

    & $push $Sw.InstallLocation

    $bases = @(
        'C:\Program Files',
        'C:\Program Files (x86)',
        $env:ProgramData,
        $env:LOCALAPPDATA,
        $env:APPDATA,
        (Join-Path $env:LOCALAPPDATA 'Programs')
    )
    foreach ($b in $bases) {
        if (-not $b) { continue }
        if (-not [IO.Directory]::Exists($b)) { continue }
        $dirs = @()
        try { $dirs = @(Get-ChildItem -LiteralPath $b -Directory -Force -ErrorAction SilentlyContinue) } catch { $dirs = @() }
        foreach ($d in $dirs) {
            $dn = [string]$d.Name
            $hit = $false
            if ($dn -eq $kw) { $hit = $true }
            elseif ($kw.Length -ge 4 -and $dn.StartsWith($kw, [System.StringComparison]::OrdinalIgnoreCase)) { $hit = $true }
            if (-not $hit) { continue }
            $s = [string]$d.FullName
            $k = $s.ToLower()
            if ($seen.ContainsKey($k)) { continue }
            $seen[$k] = $true
            [void]$res.Add([PSCustomObject]@{ Path = $s; Why = '同名目录（' + $d.Parent.Name + '）' })
        }
    }
    return @($res)
}

# 找开始菜单 / 桌面里这个软件的快捷方式
function Get-SwLinkCandidates {
    param($Sw)
    $res = New-Object System.Collections.ArrayList
    $seen = @{}
    $kw = [string]$Sw.Keyword
    if (-not $kw) { $kw = [string]$Sw.Name }
    if (-not $kw) { return @() }
    $roots = @(
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
        'C:\ProgramData\Microsoft\Windows\Start Menu\Programs',
        [Environment]::GetFolderPath('Desktop'),
        'C:\Users\Public\Desktop'
    )
    foreach ($rt in $roots) {
        if (-not $rt) { continue }
        if (-not [IO.Directory]::Exists($rt)) { continue }
        $files = @()
        try { $files = @(Get-ChildItem -LiteralPath $rt -Recurse -Force -File -Filter '*.lnk' -ErrorAction SilentlyContinue) } catch { $files = @() }
        foreach ($f in $files) {
            $bn = [IO.Path]::GetFileNameWithoutExtension($f.Name)
            $hit = $false
            if ($bn -eq $kw) { $hit = $true }
            elseif ($kw.Length -ge 4 -and $bn.StartsWith($kw, [System.StringComparison]::OrdinalIgnoreCase)) { $hit = $true }
            if (-not $hit) { continue }
            $s = [string]$f.FullName
            $k = $s.ToLower()
            if ($seen.ContainsKey($k)) { continue }
            $seen[$k] = $true
            [void]$res.Add([PSCustomObject]@{ Path = $s; Why = '快捷方式' })
        }
    }
    return @($res)
}

# 解析卸载命令：返回 @{Exe; Args; IsMsi}
function Split-SwCommand {
    param([string]$Cmd)
    $r = [PSCustomObject]@{ Exe = ''; Args = ''; IsMsi = $false }
    $c = [string]$Cmd
    if (-not $c) { return $r }
    $c = $c.Trim()
    if ($c.StartsWith('"')) {
        $i = $c.IndexOf('"', 1)
        if ($i -gt 0) {
            $r.Exe = $c.Substring(1, $i - 1).Trim()
            $r.Args = $c.Substring($i + 1).Trim()
        } else {
            $r.Exe = $c.Trim('"')
        }
    } elseif ($c -match '^(?i)(.+?msiexec(\.exe)?)\s+(.*)$') {
        $r.Exe = $Matches[1].Trim()
        $r.Args = $Matches[3].Trim()
    } elseif ($c -match '^(?i)(.+?\.exe)\s*(.*)$') {
        $r.Exe = $Matches[1].Trim()
        $r.Args = $Matches[2].Trim()
    } else {
        $r.Exe = $c
    }
    if ($r.Exe -match '(?i)msiexec') { $r.IsMsi = $true }
    if ($r.Exe -and -not $r.Exe.Contains('\') -and -not $r.Exe.Contains(':')) {
        # 只给了 exe 名字（如 MsiExec.exe），交给系统搜索
    }
    return $r
}

# 命令行：exe -diag swlist —— 打印已安装软件清单（和界面上那份走同一套枚举）
if ($Diag -eq 'swlist') {
    $swRows = @(Get-InstalledSoftware)
    Write-Host ('已安装软件：' + $swRows.Count + ' 个（64 位 / 32 位 / 当前用户 三处注册表）')
    foreach ($r in $swRows) {
        $line = '  ' + $r.Name
        if ($r.Version) { $line = $line + ' | ' + $r.Version }
        if ($r.Publisher) { $line = $line + ' | ' + $r.Publisher }
        $line = $line + ' | ' + $r.Scope + ' | ' + $r.RegFull
        Write-Host $line
    }
    return
}

# 命令行诊断模式：exe -diag ping -target live.douyin.com
if ($Diag) {
    $lines = @(Invoke-DiagRun -Mode $Diag -Target $Target -Port $Dport -Count $Dcount -Dtype $Dtype)
    foreach ($l in $lines) { Write-Host $l }
    return
}

# ===================== 图形界面 =====================
function Show-MainWindow {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $bgColor = [System.Drawing.Color]::FromArgb(15, 17, 21)
    $cardColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $accent = [System.Drawing.Color]::FromArgb(59, 130, 246)
    $fontMain = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    # ---- 按钮配色与排位：全局统一，所有带按钮的页都用这一套 ----
    # 深灰 = 只读 / 普通；绿 = 安全动作；红 = ⚠ 会改系统
    $btnGrayBg = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnGrayFg = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnGrayBd = [System.Drawing.Color]::FromArgb(38, 43, 53)
    $btnSafeBg = [System.Drawing.Color]::FromArgb(24, 38, 32)
    $btnSafeFg = [System.Drawing.Color]::FromArgb(74, 222, 128)
    $btnSafeBd = [System.Drawing.Color]::FromArgb(40, 84, 56)
    $btnDngBg = [System.Drawing.Color]::FromArgb(52, 26, 29)
    $btnDngFg = [System.Drawing.Color]::FromArgb(248, 113, 113)
    $btnDngBd = [System.Drawing.Color]::FromArgb(128, 46, 52)

    # 排位规则（全局）：同色连成一片、并且一律压在末尾（从后往前排），中间不许夹别的颜色。
    # Rank：0 深灰 / 1 绿 / 2 红 —— 传入按键顺序与每个键的 Rank，返回「键 → 格子序号(0 起)」。
    function Get-ColorPackPos {
        param($Keys, $Ranks)
        $pos = @{}
        $r0 = @(); $r1 = @(); $r2 = @()
        for ($q = 0; $q -lt $Keys.Count; $q++) {
            $rk = [int]$Ranks[$q]
            if ($rk -ge 2) { $r2 += $Keys[$q] }
            elseif ($rk -eq 1) { $r1 += $Keys[$q] }
            else { $r0 += $Keys[$q] }
        }
        $idx = 0
        foreach ($k in $r0) { $pos[[string]$k] = $idx; $idx = $idx + 1 }
        foreach ($k in $r1) { $pos[[string]$k] = $idx; $idx = $idx + 1 }
        foreach ($k in $r2) { $pos[[string]$k] = $idx; $idx = $idx + 1 }
        return $pos
    }


    # 修 bug（v1.11.5 补）：按钮禁用后由系统画灰、ForeColor 不起作用 →「执行中…」看不清。
    # 改为不禁用按钮，用忙标记防重入，运行中把底色换成亮蓝、字换成近白色，保证读得清。
    $Script:BusyTable = @{}

    function Enter-Busy {
        param($Btn, [string]$Cap)
        if ($null -eq $Btn) { return $false }
        $k = [string]$Btn.Tag + '|' + [string]$Btn.GetHashCode()
        if ($Script:BusyTable.ContainsKey($Btn)) { return $false }
        $Script:BusyTable[$Btn] = @{
            Bg = $Btn.BackColor
            Fg = $Btn.ForeColor
            Bd = $Btn.FlatAppearance.BorderColor
            Cursor = $Btn.Cursor
        }
        $Btn.BackColor = [System.Drawing.Color]::FromArgb(30, 58, 95)
        $Btn.ForeColor = [System.Drawing.Color]::FromArgb(191, 219, 254)
        $Btn.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
        $Btn.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $Btn.Text = '执行中…'
        [System.Windows.Forms.Application]::DoEvents()
        return $true
    }

    function Exit-Busy {
        param($Btn, [string]$Cap)
        if ($null -eq $Btn) { return }
        if ($Script:BusyTable.ContainsKey($Btn)) {
            $sv = $Script:BusyTable[$Btn]
            $Btn.BackColor = $sv.Bg
            $Btn.ForeColor = $sv.Fg
            $Btn.FlatAppearance.BorderColor = $sv.Bd
            $Btn.Cursor = $sv.Cursor
            $Script:BusyTable.Remove($Btn)
        }
        $Btn.Text = $Cap
    }


    if (-not ('DarkShellForm' -as [type])) {
        Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class DarkShellForm : Form {
    [DllImport("user32.dll")] static extern bool ReleaseCapture();
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int msg, int w, int l);
    [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] static extern int SetWindowTheme(IntPtr h, string a, string b);
    protected override void WndProc(ref Message m) {
        base.WndProc(ref m);
        if (m.Msg == 0x84) {
            long lp = m.LParam.ToInt64();
            int sx = (short)(lp & 0xFFFF);
            int sy = (short)((lp >> 16) & 0xFFFF);
            Point p = PointToClient(new Point(sx, sy));
            int g = 7, w = ClientSize.Width, h = ClientSize.Height;
            if (WindowState == FormWindowState.Normal) {
                bool L = p.X <= g, R = p.X >= w - g, T = p.Y <= g, B = p.Y >= h - g;
                if (T && L) m.Result = (IntPtr)13;
                else if (T && R) m.Result = (IntPtr)14;
                else if (B && L) m.Result = (IntPtr)16;
                else if (B && R) m.Result = (IntPtr)17;
                else if (L) m.Result = (IntPtr)10;
                else if (R) m.Result = (IntPtr)11;
                else if (T) m.Result = (IntPtr)12;
                else if (B) m.Result = (IntPtr)15;
            }
        }
    }
    public void BeginDrag() { ReleaseCapture(); SendMessage(Handle, 0xA1, 2, 0); }
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
    public static void Dark(IntPtr h) { try { SetWindowTheme(h, "DarkMode_Explorer", ""); } catch { } }
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    public static void HideHeader(IntPtr lv) {
        try {
            IntPtr hd = SendMessage(lv, 0x101F, 0, 0);
            if (hd != IntPtr.Zero) { SetWindowTheme(hd, "DarkMode_Explorer", ""); ShowWindow(hd, 0); }
        } catch { }
    }
    public static void DarkHeaderOf(IntPtr lv) {
        try {
            IntPtr hd = GetWindow(lv, 5);
            if (hd != IntPtr.Zero) {
                SetWindowTheme(hd, "DarkMode_ItemsView", "");
                SetWindowTheme(hd, "DarkMode_Explorer", "");
            }
        } catch { }
    }
}
'@
    }

    $form = New-Object DarkShellForm
    $form.Text = ('CNTR　v' + $Script:Version)
    $form.Size = New-Object System.Drawing.Size(1220, 780)
    $form.MinimumSize = New-Object System.Drawing.Size(1000, 680)
    $form.StartPosition = 'CenterScreen'
    $form.BackColor = $bgColor
    $form.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $form.Font = $fontMain
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    try {
        $exeSelf = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($exeSelf)
    } catch { }

    # ---- 自绘标题栏（替代 Windows 系统边框）----
    $header = New-Object System.Windows.Forms.Panel
    $header.Dock = 'Top'
    $header.Height = 62
    $header.BackColor = [System.Drawing.Color]::FromArgb(16, 18, 24)
    $header.Add_Paint({
            param($s, $e)
            try {
                $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(38, 43, 53), 1)
                $e.Graphics.DrawLine($pen, 0, $s.Height - 1, $s.Width, $s.Height - 1)
                $pen.Dispose()
            } catch { }
        })
    # 深色兜底：把所有还停留在浅色的容器 / 输入框统一压到深色，避免出现白斑
    function Test-IsLight {
        param($C)
        try {
            if ($C -eq [System.Drawing.Color]::Transparent) { return $false }
            $avg = ($C.R + $C.G + $C.B) / 3.0
            return ($avg -gt 110)
        } catch { return $false }
    }
    function Set-DarkUI {
        param($Root)
        $bgD = [System.Drawing.Color]::FromArgb(15, 17, 21)
        $cardD = [System.Drawing.Color]::FromArgb(23, 26, 33)
        $fieldD = [System.Drawing.Color]::FromArgb(29, 33, 41)
        if (-not ('CntrTheme' -as [type])) {
            try {
                Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class CntrTheme { [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] public static extern int SetWindowTheme(IntPtr h, string a, string b); }'
            } catch { }
        }
        foreach ($c in @($Root.Controls)) {
            try {
                if (Test-IsLight $c.BackColor) {
                    if ($c -is [System.Windows.Forms.ListView] -or $c -is [System.Windows.Forms.RichTextBox] -or $c -is [System.Windows.Forms.TextBox] -or $c -is [System.Windows.Forms.ComboBox] -or $c -is [System.Windows.Forms.NumericUpDown]) {
                        $c.BackColor = $fieldD
                    } elseif ($c -is [System.Windows.Forms.Button]) {
                        $c.BackColor = [System.Drawing.Color]::FromArgb(33, 38, 48)
                        try {
                            $c.FlatStyle = 'Flat'
                            $c.FlatAppearance.BorderSize = 1
                            $c.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(56, 63, 78)
                            $c.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(42, 48, 60)
                            if ($c.ForeColor.GetBrightness() -lt 0.5) { $c.ForeColor = [System.Drawing.Color]::FromArgb(226, 232, 240) }
                        } catch { }
                    } elseif ($c -is [System.Windows.Forms.Panel] -or $c -is [System.Windows.Forms.GroupBox] -or $c -is [System.Windows.Forms.TabControl] -or $c -is [System.Windows.Forms.SplitContainer]) {
                        $c.BackColor = $bgD
                    } else {
                        $c.BackColor = $bgD
                    }
                }
                if ($c -is [System.Windows.Forms.TextBox] -or $c -is [System.Windows.Forms.RichTextBox] -or $c -is [System.Windows.Forms.ListView]) {
                    try { if ($c.ForeColor.GetBrightness() -lt 0.5) { $c.ForeColor = [System.Drawing.Color]::FromArgb(216, 222, 232) } } catch { }
                    try { [void][CntrTheme]::SetWindowTheme($c.Handle, 'DarkMode_Explorer', 'DarkMode_Explorer') } catch { }
                }
                if ($c -is [System.Windows.Forms.Label]) {
                    try { if ($c.ForeColor.GetBrightness() -lt 0.38) { $c.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239) } } catch { }
                }
                if ($c -is [System.Windows.Forms.ListView]) {
                    try { $c.GridLines = $false; $c.BorderStyle = 'None' } catch { }
                }
                if ($c -is [System.Windows.Forms.ComboBox] -or $c -is [System.Windows.Forms.NumericUpDown]) {
                    try { $c.FlatStyle = 'Flat' } catch { }
                }
                if ($c -is [System.Windows.Forms.Button]) {
                    try { if ($c.BackColor.GetBrightness() -gt 0.75) { $c.BackColor = [System.Drawing.Color]::FromArgb(33, 38, 48) } } catch { }
                    # 纯文字按钮统一加一圈细边框，和诊断页那组 tab 按钮一个观感
                    try {
                        if ($c.FlatAppearance.BorderSize -eq 0 -and $c.BackColor.GetBrightness() -lt 0.35 -and $c.Name -notlike 'nav*' -and $c.Name -notlike 'win*') {
                            $c.FlatStyle = 'Flat'
                            $c.FlatAppearance.BorderSize = 1
                            $c.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(52, 58, 71)
                            $c.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(33, 38, 48)
                            $c.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(44, 49, 61)
                        }
                    } catch { }
                }
                if ($c.HasChildren) { Set-DarkUI $c }
            } catch { }
        }
    }

    # 把某个页面里所有 ListView 的表头统一换成自绘的（页面显示之后再调）
    function Apply-DarkHeadersIn {
        param($Page)
        try {
            $stack = New-Object System.Collections.Stack
            foreach ($c in @($Page.Controls)) { $stack.Push($c) }
            while ($stack.Count -gt 0) {
                $n = $stack.Pop()
                foreach ($ch in @($n.Controls)) {
                    if ($ch -is [System.Windows.Forms.ListView]) {
                        try { Add-DarkHeader $ch } catch { }
                        try { [DarkShellForm]::Dark($ch.Handle) } catch { }
                        try { [DarkShellForm]::HideHeader($ch.Handle) } catch { }
                    }
                    if ($ch.HasChildren) { $stack.Push($ch) }
                }
            }
        } catch { }
    }

    # 原生 ListView 表头没法换色（系统白底），改成自己画一条列头，再把原生表头藏起来
    function Add-DarkHeader {
        param($Lv, [int]$H = 28)
        try {
            if ($null -eq $Lv -or $null -eq $Lv.Parent) { return }
            if ($Lv.Dock -ne [System.Windows.Forms.DockStyle]::Fill -and $Lv.Dock -ne [System.Windows.Forms.DockStyle]::None) { return }
            $ph = $Lv.Parent
            foreach ($c0 in @($ph.Controls)) {
                if ($c0 -is [System.Windows.Forms.Panel] -and ($c0.Tag -eq $Lv)) { return }
            }
            $b = $Lv.Bounds
            # 列表本体也压成深底，否则自绘列头是深色、内容区还是白的
            try {
                if ($Lv.BackColor.GetBrightness() -gt 0.5) { $Lv.BackColor = [System.Drawing.Color]::FromArgb(19, 22, 28) }
                if ($Lv.ForeColor.GetBrightness() -lt 0.5) { $Lv.ForeColor = [System.Drawing.Color]::FromArgb(216, 222, 232) }
            } catch { }
            # 表格布局里的列表不能直接在单元格上叠控件（会多占一格把页面撑破），
            # 先在单元格里垫一个普通面板，列表和自绘列头都放进这个面板。
            if ($ph -is [System.Windows.Forms.TableLayoutPanel]) {
                $row = $ph.GetRow($Lv); $col = $ph.GetColumn($Lv)
                $wrap = New-Object System.Windows.Forms.Panel
                $wrap.Dock = [System.Windows.Forms.DockStyle]::Fill
                $wrap.Margin = $Lv.Margin
                $wrap.BackColor = [System.Drawing.Color]::FromArgb(19, 22, 28)
                $ph.Controls.Remove($Lv)
                $ph.Controls.Add($wrap, $col, $row)
                $wrap.Controls.Add($Lv)
                $b = New-Object System.Drawing.Rectangle(0, 0, $b.Width, [Math]::Max(120, $wrap.ClientSize.Height))
                $ph = $wrap
            }
            $Lv.HeaderStyle = [System.Windows.Forms.ColumnHeaderStyle]::None
            $Lv.Dock = [System.Windows.Forms.DockStyle]::None
            $Lv.Margin = New-Object System.Windows.Forms.Padding(0)
            $Lv.Anchor = ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right -bor [System.Windows.Forms.AnchorStyles]::Bottom)
            $Lv.Bounds = New-Object System.Drawing.Rectangle($b.X, ($b.Y + $H), $b.Width, [Math]::Max(60, ($b.Height - $H)))

            $hp = New-Object System.Windows.Forms.Panel
            $hp.Anchor = ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right)
            $hp.Bounds = New-Object System.Drawing.Rectangle($b.X, $b.Y, $b.Width, $H)
            $hp.BackColor = [System.Drawing.Color]::FromArgb(18, 21, 27)
            $hp.Tag = $Lv
            $ph.Controls.Add($hp)
            $hp.BringToFront()
            # 父容器一改尺寸就把列表重新贴到列头下面（不然列表会按旧高度溢出，盖住下面的输出框）
            $ph.Add_SizeChanged({
                    param($s, $e)
                    try {
                        $hdr = 28
                        $lvIn = $null
                        foreach ($cc in @($s.Controls)) {
                            if ($cc -is [System.Windows.Forms.ListView]) { $lvIn = $cc }
                            elseif ($cc -is [System.Windows.Forms.Panel] -and $cc.Tag -is [System.Windows.Forms.ListView]) { $hdr = [int]$cc.Height }
                        }
                        if ($null -ne $lvIn) {
                            $lvIn.SetBounds($lvIn.Left, $hdr, [Math]::Max(80, $s.ClientSize.Width - $lvIn.Left), [Math]::Max(60, $s.ClientSize.Height - $hdr))
                        }
                    } catch { }
                })

            $hp.Add_Paint({
                    param($s, $e)
                    try {
                        $g = $e.Graphics
                        $lvRef = $s.Tag
                        $g.Clear([System.Drawing.Color]::FromArgb(18, 21, 27))
                        $f = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
                        $br = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(158, 167, 181))
                        $brAct = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(96, 165, 250))
                        $x = 0
                        $ci = 0
                        foreach ($col in $lvRef.Columns) {
                            $label = [string]$col.Text
                            $route = ($lvRef.Name -eq 'mainlv')
                            $isSort = ($route -and $Script:ListSortCol -eq $ci)
                            if ($isSort) {
                                $arrow = [char]0x25B2
                                if (-not $Script:ListSortAsc) { $arrow = [char]0x25BC }
                                $g.DrawString(($label + ' ' + $arrow), $f, $brAct, [float]($x + 9), [float]6)
                            } else {
                                $g.DrawString($label, $f, $br, [float]($x + 9), [float]6)
                            }
                            $x = $x + $col.Width
                            $ci++
                        }
                        $br.Dispose()
                        $brAct.Dispose()
                        $f.Dispose()
                        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(38, 43, 53), 1)
                        $g.DrawLine($pen, 0, $s.Height - 1, $s.Width, $s.Height - 1)
                        $pen.Dispose()
                    } catch { }
                })

            # 点列头切换排序（只有主列表有这排按钮的语义：状态 / 模块 / 检查项 / 检测结果）
            $hp.Add_MouseUp({
                    param($s, $e)
                    try {
                        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
                        $lvRef = $s.Tag
                        if ($lvRef.Name -ne 'mainlv') { return }
                        $x = $e.X
                        $idx = -1
                        $acc = 0
                        foreach ($col in $lvRef.Columns) {
                            if ($x -ge $acc -and $x -lt ($acc + $col.Width)) { $idx = $col.Index; break }
                            $acc = $acc + $col.Width
                        }
                        if ($idx -lt 0) { return }
                        if ($Script:ListSortCol -eq $idx) { $Script:ListSortAsc = -not $Script:ListSortAsc }
                        else { $Script:ListSortCol = $idx; $Script:ListSortAsc = $true }
                        Update-List -Quiet
                        $s.Invalidate()
                    } catch {
                        try { Add-Content -LiteralPath (Join-Path $env:TEMP 'cntr-ui.log') -Value ('SORT ERR: ' + $_.Exception.Message) -Encoding UTF8 } catch { }
                    }
                })
            $hp.Add_MouseMove({
                    param($s, $e)
                    try { if ($s.Tag.Name -eq 'mainlv') { $s.Cursor = [System.Windows.Forms.Cursors]::Hand } } catch { }
                })

            $Lv.Add_Resize({
                    try {
                        foreach ($c2 in $this.Parent.Controls) { if ($c2.Tag -eq $this) { $c2.Invalidate() } }
                    } catch { }
                })
            $Lv.Add_ColumnWidthChanged({
                    try {
                        foreach ($c2 in $this.Parent.Controls) { if ($c2.Tag -eq $this) { $c2.Invalidate() } }
                    } catch { }
                })
        } catch { try { Add-Content -LiteralPath (Join-Path $env:TEMP 'cntr-ui.log') -Value ('ADHF: ' + $_.Exception.Message) -Encoding UTF8 } catch { } }
    }

    $form.Controls.Add($header)

    $picLogo = New-Object System.Windows.Forms.PictureBox
    $picLogo.Size = New-Object System.Drawing.Size(30, 30)
    $picLogo.Location = New-Object System.Drawing.Point(18, 15)
    $picLogo.SizeMode = 'Zoom'
    $picLogo.BackColor = [System.Drawing.Color]::Transparent
    try { $picLogo.Image = (New-Object System.Drawing.Icon($form.Icon, 30, 30)).ToBitmap() } catch { }
    $header.Controls.Add($picLogo)

    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.Text = 'CNTR'
    $lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(238, 241, 247)
    $lblTitle.BackColor = [System.Drawing.Color]::Transparent
    $lblTitle.Font = New-Object System.Drawing.Font('Segoe UI', 15, [System.Drawing.FontStyle]::Bold)
    $lblTitle.Location = New-Object System.Drawing.Point(58, 7)
    $lblTitle.AutoSize = $true
    $header.Controls.Add($lblTitle)

    $lblSub = New-Object System.Windows.Forms.Label
    $lblSub.Text = ('v' + $Script:Version + '　·　Computer Network Troubleshooting & Repair　·　计算机网络故障排查与修复')
    $lblSub.UseMnemonic = $false
    $lblSub.BackColor = [System.Drawing.Color]::Transparent
    $lblSub.ForeColor = [System.Drawing.Color]::FromArgb(122, 130, 145)
    $lblSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.2)
    $lblSub.Location = New-Object System.Drawing.Point(61, 36)
    $lblSub.AutoSize = $true
    $header.Controls.Add($lblSub)

    $lblSummary = New-Object System.Windows.Forms.Label
    $lblSummary.Text = '尚未体检 · 点左侧「本机体检」开始'
    $lblSummary.BackColor = [System.Drawing.Color]::Transparent
    $lblSummary.ForeColor = [System.Drawing.Color]::FromArgb(138, 146, 160)
    $lblSummary.TextAlign = 'MiddleRight'
    $lblSummary.AutoEllipsis = $true
    $lblSummary.AutoSize = $false
    $lblSummary.Dock = 'None'
    $lblSummary.Height = 62

    # 三个窗口按钮：最小化 / 最大化 / 关闭（自绘，紧贴右边缘，顺序 — □ ×）
    # 三颗窗口键：细线图标、无边框无底色，垂直居中排在右上
    $winBtns = @(
        @{ T = [char]0xE921; Act = 'min' },
        @{ T = [char]0xE922; Act = 'max' },
        @{ T = [char]0xE711; Act = 'close' }
    )
    $winBtnList = New-Object System.Collections.ArrayList
    foreach ($wb in $winBtns) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = [string]$wb.T
        $b.Name = 'winbtn'
        $b.Font = New-Object System.Drawing.Font('Segoe MDL2 Assets', 9)
        $b.Size = New-Object System.Drawing.Size(44, 32)
        $b.Dock = 'None'
        $b.FlatStyle = 'Flat'
        $b.TabStop = $false
        $b.Cursor = [System.Windows.Forms.Cursors]::Hand
        $b.BackColor = [System.Drawing.Color]::FromArgb(16, 18, 24)
        $b.ForeColor = [System.Drawing.Color]::FromArgb(196, 203, 214)
        $b.FlatAppearance.BorderSize = 0
        $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(16, 18, 24)
        $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(38, 43, 53)
        $b.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(50, 56, 68)
        $b.Tag = $wb.Act
        if ($wb.Act -eq 'close') {
            $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(196, 43, 43)
            $b.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(152, 32, 32)
            $b.ForeColor = [System.Drawing.Color]::FromArgb(210, 216, 226)
            $b.Add_MouseEnter({ $this.ForeColor = [System.Drawing.Color]::White })
            $b.Add_MouseLeave({ $this.ForeColor = [System.Drawing.Color]::FromArgb(210, 216, 226) })
        }
        $b.Add_Click({
                $a = [string]$this.Tag
                if ($a -eq 'min') { $form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized }
                elseif ($a -eq 'close') { $form.Close() }
                else {
                    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized) {
                        $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
                    } else {
                        $form.WindowState = [System.Windows.Forms.FormWindowState]::Maximized
                    }
                }
            })
        $header.Controls.Add($b)
        [void]$winBtnList.Add($b)
    }
    $header.Controls.Add($lblSummary)

    # 标题栏右侧统一排版：三颗窗口键贴最右（44 宽、间距 4、右边距 10），状态字在其左侧
    $layoutHeadRight = {
        try {
            $w = $header.ClientSize.Width
            $h = $header.ClientSize.Height
            if ($w -lt 200) { return }
            $bw = 44; $gap = 4; $right = 10
            $by = [int](($h - 32) / 2)
            if ($by -lt 0) { $by = 0 }
            for ($i = 0; $i -lt $winBtnList.Count; $i++) {
                $bx = $w - $right - $bw * (3 - $i) - $gap * (2 - $i)
                $winBtnList[$i].Location = New-Object System.Drawing.Point([int]$bx, $by)
                $winBtnList[$i].Size = New-Object System.Drawing.Size($bw, 32)
            }
            $rr = $w - ($right + $bw * 3 + $gap * 2) - 14
            $sw = [Math]::Max(120, [Math]::Min(380, $rr - 260))
            $lblSummary.Width = $sw
            $lblSummary.Height = $h
            $lblSummary.Location = New-Object System.Drawing.Point(($rr - $sw), 0)
        } catch { }
    }
    $header.Add_Resize({ & $layoutHeadRight })
    & $layoutHeadRight

    # 拖标题栏移动窗口；双击最大化 / 还原
    $tbDrag = {
        param($s, $e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized) {
                $ratio = ($e.X + $s.Left) / [double]$form.ClientSize.Width
                $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
                $form.Left = [int]([System.Windows.Forms.Cursor]::Position.X - $form.Width * $ratio)
                $form.Top = [int]([System.Windows.Forms.Cursor]::Position.Y - 30)
            }
            $form.BeginDrag()
        }
    }
    $tbDbl = {
        param($s, $e)
        if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized) {
            $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
        } else {
            $form.WindowState = [System.Windows.Forms.FormWindowState]::Maximized
        }
    }
    foreach ($c in @($header, $lblTitle, $lblSub, $picLogo)) {
        $c.Add_MouseDown($tbDrag)
    }
    foreach ($c in @($header, $lblTitle, $lblSub, $picLogo)) {
        $c.Add_MouseDoubleClick($tbDbl)
    }

    # ---- 左侧导航条：四组菜单，点组标题可以展开 / 收起 ----
    $nav = New-Object System.Windows.Forms.Panel
    $nav.Dock = 'Left'
    $nav.Width = 198
    $nav.BackColor = [System.Drawing.Color]::FromArgb(18, 21, 27)
    $nav.AutoScroll = $true
    $form.Controls.Add($nav)

    $navLine = New-Object System.Windows.Forms.Panel
    $navLine.Dock = 'Right'
    $navLine.Width = 1
    $navLine.BackColor = [System.Drawing.Color]::FromArgb(38, 43, 53)
    $nav.Controls.Add($navLine)

    $Script:NavGroups = New-Object System.Collections.ArrayList
    $Script:NavOpen = @{}
    $Script:NavActive = $null
    $Script:NavContentHeight = 0

    # 当前所在页面的左侧高亮条
    $navSelBar = New-Object System.Windows.Forms.Panel
    $navSelBar.Size = New-Object System.Drawing.Size(3, 34)
    $navSelBar.Location = New-Object System.Drawing.Point(10, -20)
    $navSelBar.BackColor = $accent
    $navSelBar.Visible = $false
    $nav.Controls.Add($navSelBar)

    function New-NavItem {
        param($Text, $Primary = $false, $H = 34)
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $Text
        $b.Location = New-Object System.Drawing.Point(22, 0)
        $b.Size = New-Object System.Drawing.Size(164, $H)
        $b.FlatStyle = 'Flat'
        $b.TextAlign = 'MiddleLeft'
        $b.Padding = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
        $b.Cursor = [System.Windows.Forms.Cursors]::Hand
        $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $b.Name = 'navItem'
        $b.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
        $b.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
        $b.FlatAppearance.BorderSize = 0
        $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(30, 34, 42)
        $b.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(36, 42, 54)
        if ($Primary) {
            $b.BackColor = $accent
            $b.ForeColor = [System.Drawing.Color]::White
            $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(47, 111, 224)
            $b.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(37, 99, 235)
            $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
        }
        $nav.Controls.Add($b)
        return $b
    }

    function Add-NavGroup {
        param($Key, $GroupTitle, $Tint = 'main', $Open = $false)
        # 深色版：六组色标统一收敛成同一抹蓝，只靠展开 / 折叠区分层级
        $barColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
        if ($Tint -eq 'audio') { $barColor = [System.Drawing.Color]::FromArgb(59, 130, 246) }
        if ($Tint -eq 'view') { $barColor = [System.Drawing.Color]::FromArgb(59, 130, 246) }
        if ($Tint -eq 'diag') { $barColor = [System.Drawing.Color]::FromArgb(59, 130, 246) }
        if ($Tint -eq 'cmd') { $barColor = [System.Drawing.Color]::FromArgb(59, 130, 246) }
        if ($Tint -eq 'sw') { $barColor = [System.Drawing.Color]::FromArgb(59, 130, 246) }

        $bar = New-Object System.Windows.Forms.Panel
        $bar.Size = New-Object System.Drawing.Size(3, 16)
        $bar.Location = New-Object System.Drawing.Point(10, 0)
        $bar.BackColor = $barColor
        $nav.Controls.Add($bar)

        $h = New-Object System.Windows.Forms.Button
        $h.Text = ('▼  ' + $GroupTitle)
        $h.Location = New-Object System.Drawing.Point(10, 0)
        $h.Size = New-Object System.Drawing.Size(176, 28)
        $h.FlatStyle = 'Flat'
        $h.TextAlign = 'MiddleLeft'
        $h.Padding = New-Object System.Windows.Forms.Padding(20, 0, 0, 0)
        $h.Cursor = [System.Windows.Forms.Cursors]::Hand
        $h.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
        $h.Name = 'navGroup'
        $h.BackColor = [System.Drawing.Color]::FromArgb(18, 21, 27)
        $h.ForeColor = [System.Drawing.Color]::FromArgb(122, 131, 146)
        $h.FlatAppearance.BorderSize = 0
        $h.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(30, 34, 42)
        $h.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(36, 42, 54)
        $h.Tag = $Key
        $h.Add_Click({
                $k = [string]$this.Tag
                $Script:NavOpen[$k] = -not [bool]$Script:NavOpen[$k]
                Layout-Nav
            })
        $nav.Controls.Add($h)

        $g = @{
            Key   = $Key
            Title = $GroupTitle
            Head  = $h
            Bar   = $bar
            Items = (New-Object System.Collections.ArrayList)
        }
        [void]$Script:NavGroups.Add($g)
        $Script:NavOpen[$Key] = [bool]$Open
        return $g
    }

    # 组标题颜色：展开是正常灰；折叠但组里装着当前页面时点成蓝色，收起状态下也知道自己在哪一组
    function Update-NavHeadTint {
        foreach ($g in $Script:NavGroups) {
            $open = [bool]$Script:NavOpen[$g.Key]
            $hasActive = $false
            if ($Script:NavActive -ne $null) {
                foreach ($b in $g.Items) {
                    if ([object]::ReferenceEquals($b, $Script:NavActive)) { $hasActive = $true; break }
                }
            }
            if ($open) {
                $g.Head.ForeColor = [System.Drawing.Color]::FromArgb(122, 131, 146)
            } elseif ($hasActive) {
                $g.Head.ForeColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
            } else {
                $g.Head.ForeColor = [System.Drawing.Color]::FromArgb(150, 161, 180)
            }
        }
    }

    function Layout-Nav {
        $y = 6
        foreach ($g in $Script:NavGroups) {
            $open = [bool]$Script:NavOpen[$g.Key]
            if ($open) {
                $g.Head.Text = ('▼  ' + $g.Title)
            } else {
                $g.Head.Text = ('▶  ' + $g.Title + '（' + $g.Items.Count + '）')
            }
            $g.Head.Top = $y
            $g.Bar.Top = $y + 6
            if ($open) {
                $y = $y + 28
            } else {
                $y = $y + 32
            }
            foreach ($b in $g.Items) {
                $b.Visible = $open
                if ($open) {
                    $b.Top = $y
                    $y = $y + 36
                }
            }
            $y = $y + 3
        }
        $Script:NavContentHeight = $y + 4
        try { $nav.AutoScrollMinSize = New-Object System.Drawing.Size(0, $Script:NavContentHeight) } catch { }
        try { Update-NavHeadTint } catch { }
        if ($Script:NavActive -ne $null) {
            if ($Script:NavActive.Visible) {
                $navSelBar.Top = $Script:NavActive.Top
                $navSelBar.Visible = $true
                $navSelBar.BringToFront()
            } else {
                $navSelBar.Visible = $false
            }
        }
    }

    function Set-NavActive {
        param($Btn)
        try { if ($null -ne $Script:PanelHome -and $Script:PanelHome.Visible) { $Script:PanelHome.Visible = $false } } catch { }
        if ($Script:NavActive -ne $null) {
            try {
                $Script:NavActive.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
                $Script:NavActive.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
                $Script:NavActive.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
            } catch { }
        }
        $Script:NavActive = $Btn
        if ($Btn -eq $null) {
            $navSelBar.Visible = $false
        } else {
            $Btn.BackColor = [System.Drawing.Color]::FromArgb(30, 42, 68)
            $Btn.ForeColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
            $Btn.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
            $navSelBar.Top = $Btn.Top
            $navSelBar.Visible = $Btn.Visible
            $navSelBar.BringToFront()
            try { Update-NavHeadTint } catch { }
        }
    }

    # 组一：本机体检（先确认这台机器本身没毛病，再往下查网络；网页直播也归到这一组）
    # 「全面体检」放在本机体检的最下面：先分块查、最后才是一键全查
    $gMain = Add-NavGroup 'main' '本机体检' 'main'
    $btnNet = New-NavItem '网络'
    [void]$gMain.Items.Add($btnNet)
    $btnAudio = New-NavItem '音频'
    [void]$gMain.Items.Add($btnAudio)
    $btnApp = New-NavItem '环境'
    [void]$gMain.Items.Add($btnApp)
    $btnScan = New-NavItem '全面体检' $true
    [void]$gMain.Items.Add($btnScan)

    # 组二：诊断修复（链路延迟 + 真执行修复）
    $gDiag = Add-NavGroup 'diag' '诊断修复' 'diag'
    $btnDiag = New-NavItem '延迟与连通测试'
    [void]$gDiag.Items.Add($btnDiag)
    $btnNetFix = New-NavItem '网络修复工具'
    [void]$gDiag.Items.Add($btnNetFix)
    $btnNetFix.Add_Click({ Show-FixView })
    $btnPrintFix = New-NavItem '共享打印修复'
    [void]$gDiag.Items.Add($btnPrintFix)
    $btnPrintFix.Add_Click({ Show-PrintView })
    $btnFixSys = New-NavItem '系统修复'
    [void]$gDiag.Items.Add($btnFixSys)
    $btnFixSys.Add_Click({ Show-RepairView })

    # 组三：音频测试
    $gAudio = Add-NavGroup 'audio' '音频测试' 'audio'
    $btnSndCheck = New-NavItem '声卡检测'
    [void]$gAudio.Items.Add($btnSndCheck)
    $btnSndCheck.Add_Click({ Show-SndView })
    $btnMicTest = New-NavItem '麦克风电平测试'
    [void]$gAudio.Items.Add($btnMicTest)
    $btnSpkTest = New-NavItem '系统声音测试'
    [void]$gAudio.Items.Add($btnSpkTest)

    # 组四：清理卸载（系统清理 + 软件管理合并成一组）
    $gClean = Add-NavGroup 'clean' '清理卸载' 'cmd'
    $btnClean = New-NavItem 'C盘垃圾清理'
    [void]$gClean.Items.Add($btnClean)
    $btnClean.Add_Click({ Show-CleanView })

    $btnSwUn = New-NavItem '软件卸载'
    [void]$gClean.Items.Add($btnSwUn)
    $btnSwUn.Add_Click({ Show-UninstView })

    # 组四：查看与导出
    $gView = Add-NavGroup 'view' '查看与导出' 'view'
    $btnSys = New-NavItem '本机配置'
    [void]$gView.Items.Add($btnSys)
    $btnNetInfo = New-NavItem '本机网络'
    [void]$gView.Items.Add($btnNetInfo)
    $btnReport = New-NavItem '导出报告'
    [void]$gView.Items.Add($btnReport)
    $btnUpd = New-NavItem '检查更新'
    [void]$gView.Items.Add($btnUpd)
    $btnUpd.Add_Click({ Show-UpdView })

    # 导航底部：提权
    $navFoot = New-Object System.Windows.Forms.Panel
    $navFoot.Dock = 'Bottom'
    $navFoot.Height = 54
    $navFoot.BackColor = $cardColor
    $nav.Controls.Add($navFoot)

    $btnElevate = New-Object System.Windows.Forms.Button
    $btnElevate.Text = '以管理员重启'
    $btnElevate.Location = New-Object System.Drawing.Point(10, 10)
    $btnElevate.Size = New-Object System.Drawing.Size(176, 34)
    $btnElevate.FlatStyle = 'Flat'
    $btnElevate.TextAlign = 'MiddleLeft'
    $btnElevate.Padding = New-Object System.Windows.Forms.Padding(20, 0, 0, 0)
    $btnElevate.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnElevate.Name = 'navFoot'
    $btnElevate.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnElevate.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnElevate.ForeColor = [System.Drawing.Color]::FromArgb(186, 195, 210)
    $btnElevate.FlatAppearance.BorderSize = 0
    $btnElevate.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(30, 34, 42)
    $navFoot.Controls.Add($btnElevate)

    Layout-Nav

    # 让标题栏先占满顶部整条宽度，导航条再占它下面的左侧，最后才是列表区
    $form.Controls.SetChildIndex($header, $form.Controls.Count - 1)

    # 窗口显示后统一压深色，并让所有 ListView 表头跟着走深色主题（否则表头还是一块白）
    $form.Add_Shown({
            try { Set-DarkUI $form } catch { }
            try {
                $stack = New-Object System.Collections.Stack
                $stack.Push($form)
                $lvAll = New-Object System.Collections.ArrayList
                while ($stack.Count -gt 0) {
                    $node = $stack.Pop()
                    foreach ($ch in @($node.Controls)) {
                        if ($ch -is [System.Windows.Forms.ListView]) { [void]$lvAll.Add($ch) }
                        if ($ch.HasChildren) { $stack.Push($ch) }
                    }
                }
                foreach ($l in $lvAll) {
                    if (-not $l.Visible) { continue }
                    try { Add-DarkHeader $l } catch { try { Add-Content -LiteralPath (Join-Path $env:TEMP 'cntr-ui.log') -Value ('ADH ERR: ' + $_.Exception.Message) -Encoding UTF8 } catch { } }
                    try { [DarkShellForm]::Dark($l.Handle) } catch { }
                    try { [DarkShellForm]::HideHeader($l.Handle) } catch { }
                }
                # 隐藏页面里的列表不能这时动（布局未完成，改了会撑破页面）；
                # 等那一页第一次显示出来再处理表头。
                foreach ($pg in @($panelSys, $panelNet, $panelDiag, $panelFix, $panelPrint, $panelSnd, $panelClean, $panelUninst, $panelUpd)) {
                    try {
                        if ($pg -ne $null) {
                            $pg.Add_VisibleChanged({
                                    if ($this.Visible) {
                                        $Script:PagePending = $this
                                        try { if ($null -ne $Script:PageDarkTimer) { $Script:PageDarkTimer.Stop() } } catch { }
                                        $Script:PageDarkTimer = New-Object System.Windows.Forms.Timer
                                        $Script:PageDarkTimer.Interval = 240
                                        $Script:PageDarkTimer.Add_Tick({
                                                $Script:PageDarkTimer.Stop()
                                                try { if ($null -ne $Script:PagePending) { Apply-DarkHeadersIn $Script:PagePending } } catch { }
                                            })
                                        $Script:PageDarkTimer.Start()
                                    }
                                })
                        }
                    } catch { }
                }
                try { Add-Content -LiteralPath (Join-Path $env:TEMP 'cntr-ui.log') -Value ('LV=' + $lvAll.Count + ' split=' + $split.SplitterDistance + ' p2h=' + $split.Panel2.Height) -Encoding UTF8 } catch { }
            } catch { }
            try { $form.MaximizedBounds = [System.Windows.Forms.Screen]::FromControl($form).WorkingArea } catch { }

        })

    # ---- 主体：左列表 右详情 ----
    $split = New-Object System.Windows.Forms.SplitContainer
    $split.Dock = 'Fill'
    $split.BackColor = [System.Drawing.Color]::FromArgb(38, 43, 53)
    # 左右分栏：左边体检表格，右边详情与修复动作（按用户要求改回右侧）
    $split.Orientation = [System.Windows.Forms.Orientation]::Vertical
    $split.FixedPanel = [System.Windows.Forms.FixedPanel]::Panel1
    $split.Add_SizeChanged({
            try {
                if ($this.Width -gt 700) {
                    $tgt = [int]($this.Width * 0.58)
                    if ([Math]::Abs($this.SplitterDistance - $tgt) -gt 6) { $this.SplitterDistance = $tgt }
                }
                try { Update-MainLvCols } catch { }
            } catch { }
        })
    $split.SplitterWidth = 6
    $split.Panel1.BackColor = $bgColor
    $split.Panel2.BackColor = $bgColor
    $form.Controls.Add($split)
    $form.Controls.SetChildIndex($split, 0)
    $split.Visible = $false

    # ---- 启动首页：没点导航之前只放品牌名，不铺空表格、不自动扫描 ----
    $panelHome = New-Object System.Windows.Forms.Panel
    $panelHome.Dock = 'Fill'
    $panelHome.BackColor = $bgColor
    $form.Controls.Add($panelHome)
    $form.Controls.SetChildIndex($panelHome, 0)
    $Script:PanelHome = $panelHome

    $homeTlp = New-Object System.Windows.Forms.TableLayoutPanel
    $homeTlp.Dock = 'Fill'
    $homeTlp.ColumnCount = 1
    $homeTlp.RowCount = 5
    $homeTlp.BackColor = $bgColor
    $homeTlp.CellBorderStyle = 'None'
    [void]$homeTlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$homeTlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 36)))
    [void]$homeTlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 78)))
    [void]$homeTlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 36)))
    [void]$homeTlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 34)))
    [void]$homeTlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 64)))
    $panelHome.Controls.Add($homeTlp)

    $lblHomeBrand = New-Object System.Windows.Forms.Label
    $lblHomeBrand.Text = 'CNTR'
    $lblHomeBrand.Dock = 'Fill'
    $lblHomeBrand.TextAlign = 'MiddleCenter'
    $lblHomeBrand.Font = New-Object System.Drawing.Font('Segoe UI', 44, [System.Drawing.FontStyle]::Bold)
    $lblHomeBrand.ForeColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
    $lblHomeBrand.BackColor = [System.Drawing.Color]::Transparent
    $homeTlp.Controls.Add($lblHomeBrand, 0, 1)

    $lblHomeEn = New-Object System.Windows.Forms.Label
    $lblHomeEn.Text = 'Computer Network Troubleshooting & Repair'
    $lblHomeEn.Dock = 'Fill'
    $lblHomeEn.TextAlign = 'MiddleCenter'
    $lblHomeEn.Font = New-Object System.Drawing.Font('Segoe UI', 13)
    $lblHomeEn.ForeColor = [System.Drawing.Color]::FromArgb(214, 221, 231)
    $lblHomeEn.BackColor = [System.Drawing.Color]::Transparent
    $lblHomeEn.UseMnemonic = $false
    $homeTlp.Controls.Add($lblHomeEn, 0, 2)

    # 只保留中文名，下面那行「从左侧导航选择…」的提示按用户要求去掉
    $lblHomeCn = New-Object System.Windows.Forms.Label
    $lblHomeCn.Text = '计算机网络故障排查与修复'
    $lblHomeCn.Dock = 'Fill'
    $lblHomeCn.TextAlign = 'MiddleCenter'
    $lblHomeCn.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 13)
    $lblHomeCn.ForeColor = [System.Drawing.Color]::FromArgb(158, 167, 181)
    $lblHomeCn.BackColor = [System.Drawing.Color]::Transparent
    $homeTlp.Controls.Add($lblHomeCn, 0, 3)

    # 剪贴板助手：exe 内 Runspace 线程默认是 MTA，直接调 Clipboard.SetText 会抛
    # 「在可以调用 OLE 之前，必须将当前线程设置为单线程单元(STA)模式」，
    # 所以复制一律走这个临时 STA 线程去写，四个复制按钮共用
    function Set-TextSafe {
        param([string]$Text)
        if (-not ('LdClip2' -as [type])) {
            Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
using System;
public class LdClip2 {
    public static void Set(string s) {
        Exception err = null;
        var th = new System.Threading.Thread(delegate() {
            try { System.Windows.Forms.Clipboard.SetText(s); } catch (Exception e) { err = e; }
        });
        th.SetApartmentState(System.Threading.ApartmentState.STA);
        th.IsBackground = true;
        th.Start();
        th.Join(2500);
        if (err != null) { throw err; }
    }
}
'@
        }
        [LdClip2]::Set($Text)
    }

    # ---- 本机配置视图：直接嵌在主窗口里，和体检列表共用一块地方，不再单独弹窗 ----
    $panelSys = New-Object System.Windows.Forms.Panel
    $panelSys.Dock = 'Fill'
    $panelSys.BackColor = $bgColor
    $panelSys.Visible = $false
    $form.Controls.Add($panelSys)
    $form.Controls.SetChildIndex($panelSys, 0)

    $sysHead = New-Object System.Windows.Forms.Label
    $sysHead.Visible = $false
    $sysHead.Dock = 'Top'
    $sysHead.Height = 44
    $sysHead.AutoSize = $false
    $sysHead.Padding = New-Object System.Windows.Forms.Padding(14, 10, 0, 0)
    $sysHead.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
    $sysHead.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $sysHead.Text = '这台电脑的硬件家底（只读，不改任何设置）'
    $panelSys.Controls.Add($sysHead)

    $sysFoot = New-Object System.Windows.Forms.Panel
    $sysFoot.Dock = 'Bottom'
    $sysFoot.Height = 50
    $sysFoot.BackColor = $cardColor
    $panelSys.Controls.Add($sysFoot)

    $sysLv = New-Object System.Windows.Forms.ListView
    $sysLv.Dock = 'Fill'
    $sysLv.View = 'Details'
    $sysLv.FullRowSelect = $true
    $sysLv.GridLines = $true
    $sysLv.HideSelection = $false
    $sysLv.MultiSelect = $true
    $sysLv.BorderStyle = 'None'
    $sysLv.BackColor = $cardColor
    $sysLv.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    [void]$sysLv.Columns.Add('项目', 150)
    [void]$sysLv.Columns.Add('配置', 880)
    $panelSys.Controls.Add($sysLv)
    $panelSys.Controls.SetChildIndex($sysLv, 0)

    $btnSysCopy = New-Object System.Windows.Forms.Button
    $btnSysCopy.Text = '复制全部'
    $btnSysCopy.Location = New-Object System.Drawing.Point(14, 9)
    $btnSysCopy.Size = New-Object System.Drawing.Size(104, 32)
    $btnSysCopy.FlatStyle = 'Flat'
    $btnSysCopy.BackColor = $accent
    $btnSysCopy.ForeColor = [System.Drawing.Color]::White
    $btnSysCopy.FlatAppearance.BorderColor = $accent
    $btnSysCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSysCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnSysCopy.Add_Click({
            try {
                $sb = New-Object System.Text.StringBuilder
                [void]$sb.AppendLine('本机硬件配置   ' + $env:COMPUTERNAME + '   ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
                [void]$sb.AppendLine(''.PadRight(50, '-'))
                foreach ($x in @($Script:SysRows)) {
                    [void]$sb.AppendLine($x.K + '：' + $x.V)
                }
                Set-TextSafe ($sb.ToString())
                $btnSysCopy.Text = '已复制'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $sysFoot.Controls.Add($btnSysCopy)

    $btnSysBack = New-Object System.Windows.Forms.Button
    $btnSysBack.Text = '返回体检列表'
    $btnSysBack.Location = New-Object System.Drawing.Point(124, 9)
    $btnSysBack.Size = New-Object System.Drawing.Size(110, 32)
    $btnSysBack.FlatStyle = 'Flat'
    $btnSysBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnSysBack.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnSysBack.FlatAppearance.BorderSize = 0
    $btnSysBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSysBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnSysBack.Add_Click({ Show-MainView })
    $sysFoot.Controls.Add($btnSysBack)

    $sysTip = New-Object System.Windows.Forms.Label
    $sysTip.Text = '对着配置核对直播软件里的编码设置；点「复制全部」可以整段发给别人看'
    $sysTip.Location = New-Object System.Drawing.Point(248, 17)
    $sysTip.AutoSize = $true
    $sysTip.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $sysFoot.Controls.Add($sysTip)

    # ---- 本机网络视图：同样嵌在主窗口里，和体检列表共用一块地方 ----
    $panelNet = New-Object System.Windows.Forms.Panel
    $panelNet.Dock = 'Fill'
    $panelNet.BackColor = $bgColor
    $panelNet.Visible = $false
    $form.Controls.Add($panelNet)
    $form.Controls.SetChildIndex($panelNet, 0)

    $netHead = New-Object System.Windows.Forms.Label
    $netHead.Visible = $false
    $netHead.Dock = 'Top'
    $netHead.Height = 44
    $netHead.AutoSize = $false
    $netHead.Padding = New-Object System.Windows.Forms.Padding(14, 10, 0, 0)
    $netHead.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
    $netHead.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $netHead.Text = '本机网络连接情况（内网地址 · 公网出口 · 网卡 / DNS / 代理，只读）'
    $panelNet.Controls.Add($netHead)

    $netFoot = New-Object System.Windows.Forms.Panel
    $netFoot.Dock = 'Bottom'
    $netFoot.Height = 50
    $netFoot.BackColor = $cardColor
    $panelNet.Controls.Add($netFoot)

    $netLv = New-Object System.Windows.Forms.ListView
    $netLv.Dock = 'Fill'
    $netLv.View = 'Details'
    $netLv.FullRowSelect = $true
    $netLv.GridLines = $true
    $netLv.HideSelection = $false
    $netLv.MultiSelect = $true
    $netLv.BorderStyle = 'None'
    $netLv.BackColor = $cardColor
    $netLv.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    [void]$netLv.Columns.Add('项目', 150)
    [void]$netLv.Columns.Add('情况', 880)
    $panelNet.Controls.Add($netLv)
    $panelNet.Controls.SetChildIndex($netLv, 0)

    $btnNetCopy = New-Object System.Windows.Forms.Button
    $btnNetCopy.Text = '复制全部'
    $btnNetCopy.Location = New-Object System.Drawing.Point(14, 9)
    $btnNetCopy.Size = New-Object System.Drawing.Size(104, 32)
    $btnNetCopy.FlatStyle = 'Flat'
    $btnNetCopy.BackColor = $accent
    $btnNetCopy.ForeColor = [System.Drawing.Color]::White
    $btnNetCopy.FlatAppearance.BorderColor = $accent
    $btnNetCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnNetCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnNetCopy.Add_Click({
            try {
                $sb = New-Object System.Text.StringBuilder
                [void]$sb.AppendLine('本机网络信息   ' + $env:COMPUTERNAME + '   ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
                [void]$sb.AppendLine(''.PadRight(50, '-'))
                $grp = ''
                foreach ($x in @($Script:NetRows)) {
                    if ($x.S -ne $grp) { $grp = $x.S; [void]$sb.AppendLine('[' + $grp + ']') }
                    [void]$sb.AppendLine('  ' + $x.K + '：' + $x.V)
                }
                Set-TextSafe ($sb.ToString())
                $btnNetCopy.Text = '已复制'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $netFoot.Controls.Add($btnNetCopy)

    $btnNetRefresh = New-Object System.Windows.Forms.Button
    $btnNetRefresh.Text = '重新检测'
    $btnNetRefresh.Location = New-Object System.Drawing.Point(124, 9)
    $btnNetRefresh.Size = New-Object System.Drawing.Size(96, 32)
    $btnNetRefresh.FlatStyle = 'Flat'
    $btnNetRefresh.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnNetRefresh.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnNetRefresh.FlatAppearance.BorderSize = 0
    $btnNetRefresh.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnNetRefresh.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnNetRefresh.Add_Click({
            $Script:NetLoaded = $false
            Show-NetInfoView
            $btnNetCopy.Text = '复制全部'
        })
    $netFoot.Controls.Add($btnNetRefresh)

    $btnNetBack = New-Object System.Windows.Forms.Button
    $btnNetBack.Text = '返回体检列表'
    $btnNetBack.Location = New-Object System.Drawing.Point(226, 9)
    $btnNetBack.Size = New-Object System.Drawing.Size(110, 32)
    $btnNetBack.FlatStyle = 'Flat'
    $btnNetBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnNetBack.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnNetBack.FlatAppearance.BorderSize = 0
    $btnNetBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnNetBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnNetBack.Add_Click({ Show-MainView })
    $netFoot.Controls.Add($btnNetBack)

    $netTip = New-Object System.Windows.Forms.Label
    $netTip.Text = '只读，不改任何设置。换了网络或路由器点「重新检测」；公网出口那几行要联网查，慢一点'
    $netTip.Location = New-Object System.Drawing.Point(346, 17)
    $netTip.AutoSize = $true
    $netTip.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $netFoot.Controls.Add($netTip)

    # ---- 诊断修复视图：在线 ping / tcping / 网站测速 / 路由追踪 MTR / DNS 记录 ----
    $panelDiag = New-Object System.Windows.Forms.Panel
    $panelDiag.Dock = 'Fill'
    $panelDiag.BackColor = $bgColor
    $panelDiag.Visible = $false
    $form.Controls.Add($panelDiag)
    $form.Controls.SetChildIndex($panelDiag, 0)

    $diagTop = New-Object System.Windows.Forms.Panel
    $diagTop.Dock = 'Top'
    $diagTop.Height = 152
    $diagTop.BackColor = $cardColor
    $panelDiag.Controls.Add($diagTop)

    $diagFoot = New-Object System.Windows.Forms.Panel
    $diagFoot.Dock = 'Bottom'
    $diagFoot.Height = 50
    $diagFoot.BackColor = $cardColor
    $panelDiag.Controls.Add($diagFoot)

    $diagOut = New-Object System.Windows.Forms.RichTextBox
    $diagOut.Dock = 'Fill'
    $diagOut.ReadOnly = $true
    $diagOut.BorderStyle = 'None'
    $diagOut.BackColor = $cardColor
    $diagOut.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $diagOut.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $diagOut.WordWrap = $false
    $diagOut.HideSelection = $false
    $diagOut.ScrollBars = 'Both'
    $panelDiag.Controls.Add($diagOut)
    # 停靠顺序：Fill 的控件要放到最底层，否则上下的条会盖在它身上（会遮掉前几行文字）
    $panelDiag.Controls.SetChildIndex($diagOut, 0)

    $Script:DiagBtns = @{}
    $Script:DiagMode = 'ping'
    $diagToolDef = @(
        @('ping', '在线 Ping'),
        @('tcping', '在线 TCPing'),
        @('http', '网站测速'),
        @('trace', '路由追踪'),
        @('dns', 'DNS 记录'),
        @('port', '端口扫描'),
        @('ssl', 'SSL 证书'),
        @('header', 'HTTP 头'),
        @('conn', '本机连接'),
        @('lan', '内网扫描'),
        @('mtu', 'MTU 探测'),
        @('hijack', '域名劫持')
    )
    $di = 0
    foreach ($d in $diagToolDef) {
        $col = $di
        $row = 0
        if ($di -ge 6) {
            $col = $di - 6
            $row = 1
        }
        $tb = New-Object System.Windows.Forms.Button
        $tb.Text = $d[1]
        $tb.Tag = $d[0]
        $tb.Location = New-Object System.Drawing.Point((14 + $col * 122), (8 + $row * 34))
        $tb.Size = New-Object System.Drawing.Size(118, 30)
        $tb.FlatStyle = 'Flat'
        $tb.Cursor = [System.Windows.Forms.Cursors]::Hand
        $tb.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $tb.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
        $tb.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
        $tb.FlatAppearance.BorderSize = 1
        $tb.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(38, 43, 53)
        $tb.Padding = New-Object System.Windows.Forms.Padding(0)
        $tb.Add_Click({ Set-DiagMode ([string]$this.Tag) })
        $Script:DiagBtns[$d[0]] = $tb
        $diagTop.Controls.Add($tb)
        $di = $di + 1
    }

    $diagFont = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    function New-DiagLabel {
        param($Text, $X, $Y)
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $Text
        $l.Location = New-Object System.Drawing.Point($X, $Y)
        $l.AutoSize = $true
        $l.ForeColor = [System.Drawing.Color]::FromArgb(138, 147, 162)
        $l.Font = $diagFont
        $diagTop.Controls.Add($l)
    }

    New-DiagLabel '目标' 16 92
    $tbTarget = New-Object System.Windows.Forms.TextBox
    $tbTarget.Location = New-Object System.Drawing.Point(56, 88)
    $tbTarget.Size = New-Object System.Drawing.Size(248, 26)
    $tbTarget.Text = 'live.douyin.com'
    $tbTarget.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $tbTarget.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $tbTarget.BorderStyle = 'FixedSingle'
    $tbTarget.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $diagTop.Controls.Add($tbTarget)

    New-DiagLabel '端口' 314 92
    $tbPort = New-Object System.Windows.Forms.TextBox
    $tbPort.Location = New-Object System.Drawing.Point(352, 88)
    $tbPort.Size = New-Object System.Drawing.Size(52, 26)
    $tbPort.Text = '443'
    $tbPort.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $tbPort.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $tbPort.BorderStyle = 'FixedSingle'
    $tbPort.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $tbPort.TextAlign = 'Center'
    $diagTop.Controls.Add($tbPort)

    New-DiagLabel '次数' 414 92
    $tbCount = New-Object System.Windows.Forms.TextBox
    $tbCount.Location = New-Object System.Drawing.Point(452, 88)
    $tbCount.Size = New-Object System.Drawing.Size(44, 26)
    $tbCount.Text = '6'
    $tbCount.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $tbCount.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $tbCount.BorderStyle = 'FixedSingle'
    $tbCount.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $tbCount.TextAlign = 'Center'
    $diagTop.Controls.Add($tbCount)

    New-DiagLabel 'DNS 类型' 508 92
    $tbDtype = New-Object System.Windows.Forms.TextBox
    $tbDtype.Location = New-Object System.Drawing.Point(578, 88)
    $tbDtype.Size = New-Object System.Drawing.Size(84, 26)
    $tbDtype.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $tbDtype.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $tbDtype.BorderStyle = 'FixedSingle'
    $tbDtype.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $tbDtype.TextAlign = 'Center'
    $diagTop.Controls.Add($tbDtype)

    $btnDiagRun = New-Object System.Windows.Forms.Button
    $btnDiagRun.Text = '开始测试'
    $btnDiagRun.Location = New-Object System.Drawing.Point(672, 84)
    $btnDiagRun.Size = New-Object System.Drawing.Size(104, 32)
    $btnDiagRun.FlatStyle = 'Flat'
    $btnDiagRun.BackColor = $accent
    $btnDiagRun.ForeColor = [System.Drawing.Color]::White
    $btnDiagRun.FlatAppearance.BorderColor = $accent
    $btnDiagRun.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnDiagRun.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $diagTop.Controls.Add($btnDiagRun)

    $lblDiagHint = New-Object System.Windows.Forms.Label
    $lblDiagHint.Text = 'Ping 看丢包和延迟；TCPing 看端口到底通不通；网站测速看打开网页快不快'
    $lblDiagHint.Location = New-Object System.Drawing.Point(16, 122)
    $lblDiagHint.AutoSize = $true
    $lblDiagHint.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $lblDiagHint.ForeColor = [System.Drawing.Color]::FromArgb(120, 130, 148)
    $diagTop.Controls.Add($lblDiagHint)

    function Set-DiagMode {
        param([string]$Mode, [switch]$Silent)
        if (-not $Mode) { $Mode = 'ping' }
        $Script:DiagMode = $Mode
        foreach ($k in @($Script:DiagBtns.Keys)) {
            $b = $Script:DiagBtns[$k]
            if ($k -eq $Mode) {
                $b.BackColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
                $b.ForeColor = [System.Drawing.Color]::White
                $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
            } else {
                $b.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
                $b.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
                $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
            }
        }
        $tbTarget.ReadOnly = $false
        $tbPort.ReadOnly = $true
        $tbCount.ReadOnly = $true
        $tbDtype.ReadOnly = $true
        foreach ($tbn in @($tbTarget, $tbPort, $tbCount, $tbDtype)) {
            $tbn.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
            $tbn.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
        }
        $hintText = ''
        switch ($Mode) {
            'ping' {
                if (-not $tbTarget.Text -or $tbTarget.Text -like 'https://*') { $tbTarget.Text = 'live.douyin.com' }
                if (-not $tbCount.Text) { $tbCount.Text = '6' }
                $tbCount.ReadOnly = $false
                $hintText = 'Ping：发几个 ICMP 包看丢包率和延迟抖动，最直观的「这条线稳不稳」'
            }
            'tcping' {
                if (-not $tbTarget.Text -or $tbTarget.Text -like 'https://*') { $tbTarget.Text = 'live.douyin.com' }
                if (-not $tbPort.Text) { $tbPort.Text = '443' }
                if (-not $tbCount.Text) { $tbCount.Text = '6' }
                $tbPort.ReadOnly = $false
                $tbCount.ReadOnly = $false
                $hintText = 'TCPing：直接测端口通不通、握手多久。推流口填 1935，网页/后台填 443'
            }
            'http' {
                if (-not $tbTarget.Text -or $tbTarget.Text -eq 'live.douyin.com') { $tbTarget.Text = 'https://live.douyin.com/' }
                $hintText = '网站测速：DNS / TCP / TLS / 首字节 / 下载速度分段计时，能看出是解析慢还是网慢'
            }
            'trace' {
                if (-not $tbTarget.Text -or $tbTarget.Text -like 'https://*') { $tbTarget.Text = 'live.douyin.com' }
                $tbCount.Text = '3'
                $tbCount.ReadOnly = $false
                $hintText = '路由追踪：逐跳看哪一段开始慢。次数是每跳发几个包（3 个就够，最多 8）'
            }
            'dns' {
                if (-not $tbTarget.Text -or $tbTarget.Text -like 'https://*') { $tbTarget.Text = 'live.douyin.com' }
                $tbDtype.ReadOnly = $false
                $hintText = 'DNS 记录：留空查全部（A / AAAA / CNAME / MX / TXT / NS），也可只填 A 或 MX'
            }
            'port' {
                if (-not $tbTarget.Text -or $tbTarget.Text -like 'https://*') { $tbTarget.Text = 'live.douyin.com' }
                $tbPort.Text = ''
                $tbPort.ReadOnly = $false
                $hintText = '端口扫描：端口留空就扫 20 个常用端口（80/443/1935/445 等），只填一个就只测那一个'
            }
            'ssl' {
                if (-not $tbTarget.Text -or $tbTarget.Text -like 'https://*') { $tbTarget.Text = 'live.douyin.com' }
                $tbPort.Text = '443'
                $tbPort.ReadOnly = $false
                $hintText = 'SSL 证书：看证书发给谁、什么时候到期、域名对不对得上、系统信不信任它'
            }
            'header' {
                if (-not $tbTarget.Text -or $tbTarget.Text -eq 'live.douyin.com') { $tbTarget.Text = 'https://live.douyin.com/' }
                $tbPort.Text = ''
                $tbPort.ReadOnly = $false
                $hintText = 'HTTP 头：看状态码、跳转到哪、服务端是谁、走的哪家 CDN（查打不开 / 被劫持）'
            }
            'conn' {
                $tbTarget.ReadOnly = $true
                $hintText = '本机连接：谁在连、连到哪个 IP、哪个进程占着端口。不用填目标，直接点开始'
            }
            'lan' {
                $tbTarget.ReadOnly = $true
                $hintText = '内网扫描：扫本网段在线设备与 MAC，查 IP 冲突、陌生设备、ARP 异常。约 3 秒'
            }
            'mtu' {
                if (-not $tbTarget.Text -or $tbTarget.Text -like 'https://*') { $tbTarget.Text = 'live.douyin.com' }
                $hintText = 'MTU 探测：二分找最大不分片包，约 20 秒。大包过不去时表现为「网页能开、推流卡」'
            }
            'hijack' {
                if (-not $tbTarget.Text -or $tbTarget.Text -like 'https://*') { $tbTarget.Text = 'live.douyin.com' }
                $tbPort.Text = ''
                $tbCount.Text = ''
                $tbDtype.Text = ''
                $hintText = '域名劫持：hosts 写死、本机 DNS 与公共 DNS 对不上、HTTP 被跳到陌生站点，三条一起查；填一个域名即可'
            }
        }
        $lblDiagHint.Text = $hintText
        foreach ($tbn in @($tbTarget, $tbPort, $tbCount, $tbDtype)) {
            if ($tbn.ReadOnly) {
                $tbn.BackColor = [System.Drawing.Color]::FromArgb(30, 34, 42)
                $tbn.ForeColor = [System.Drawing.Color]::FromArgb(150, 158, 172)
            } else {
                $tbn.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
                $tbn.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
            }
        }
        # 修 bug（v1.2.1）：切到下一个工具时，把上一次的结果清掉，
        # 否则下面还挂着上一个工具的输出，看着像「点了没反应、还停在原来那页」
        if (-not $Silent) {
            $name = $Mode
            if ($Script:DiagBtns.ContainsKey($Mode)) { $name = [string]$Script:DiagBtns[$Mode].Text }
            $diagOut.Clear()
            $diagOut.AppendText('已切到「' + $name + '」' + "`r`n")
            $diagOut.AppendText('  ' + $hintText + "`r`n`r`n")
            $diagOut.AppendText('填好上面的参数，点「开始测试」。' + "`r`n")
            $btnDiagCopy.Text = '复制结果'
        }
    }

    $btnDiagCopy = New-Object System.Windows.Forms.Button
    $btnDiagCopy.Text = '复制结果'
    $btnDiagCopy.Location = New-Object System.Drawing.Point(14, 9)
    $btnDiagCopy.Size = New-Object System.Drawing.Size(104, 32)
    $btnDiagCopy.FlatStyle = 'Flat'
    $btnDiagCopy.BackColor = $accent
    $btnDiagCopy.ForeColor = [System.Drawing.Color]::White
    $btnDiagCopy.FlatAppearance.BorderColor = $accent
    $btnDiagCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnDiagCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnDiagCopy.Add_Click({
            try {
                Set-TextSafe $diagOut.Text
                $btnDiagCopy.Text = '已复制'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $diagFoot.Controls.Add($btnDiagCopy)

    $btnDiagClear = New-Object System.Windows.Forms.Button
    $btnDiagClear.Text = '清空'
    $btnDiagClear.Location = New-Object System.Drawing.Point(124, 9)
    $btnDiagClear.Size = New-Object System.Drawing.Size(70, 32)
    $btnDiagClear.FlatStyle = 'Flat'
    $btnDiagClear.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnDiagClear.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnDiagClear.FlatAppearance.BorderSize = 0
    $btnDiagClear.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnDiagClear.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnDiagClear.Add_Click({
            $diagOut.Clear()
            $btnDiagCopy.Text = '复制结果'
        })
    $diagFoot.Controls.Add($btnDiagClear)

    $btnDiagBack = New-Object System.Windows.Forms.Button
    $btnDiagBack.Text = '返回体检列表'
    $btnDiagBack.Location = New-Object System.Drawing.Point(200, 9)
    $btnDiagBack.Size = New-Object System.Drawing.Size(110, 32)
    $btnDiagBack.FlatStyle = 'Flat'
    $btnDiagBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnDiagBack.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnDiagBack.FlatAppearance.BorderSize = 0
    $btnDiagBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnDiagBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnDiagBack.Add_Click({ Show-MainView })
    $diagFoot.Controls.Add($btnDiagBack)

    $diagTip = New-Object System.Windows.Forms.Label
    $diagTip.Text = '只读工具，不改任何设置。测出来的数字可以直接「复制结果」发给别人'
    $diagTip.Location = New-Object System.Drawing.Point(322, 17)
    $diagTip.AutoSize = $true
    $diagTip.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $diagFoot.Controls.Add($diagTip)


    # ===== 网络修复工具（v1.6.0 新增）：每个按钮都真执行 + 回读确认 =====
    $panelFix = New-Object System.Windows.Forms.Panel
    $panelFix.Dock = 'Fill'
    $panelFix.BackColor = $bgColor
    $panelFix.Visible = $false
    $form.Controls.Add($panelFix)
    $form.Controls.SetChildIndex($panelFix, 0)

    $fixTop = New-Object System.Windows.Forms.Panel
    $fixTop.Dock = 'Top'
    $fixTop.Height = 80
    $fixTop.BackColor = $cardColor
    $panelFix.Controls.Add($fixTop)

    $fixTitle = New-Object System.Windows.Forms.Label
    $fixTitle.Text = '网络修复工具　·　点一下真的执行，执行完回读真实状态'
    $fixTitle.Location = New-Object System.Drawing.Point(16, 8)
    $fixTitle.AutoSize = $true
    $fixTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $fixTitle.ForeColor = [System.Drawing.Color]::FromArgb(236, 239, 245)
    $fixTop.Controls.Add($fixTitle)

    $fixSub = New-Object System.Windows.Forms.Label
    $fixSub.Text = '全部是真执行（ipconfig / netsh / Restart-Service / Restart-NetAdapter），不是只给你一行命令自己敲；执行完自动回读。'
    $fixSub.Location = New-Object System.Drawing.Point(17, 36)
    $fixSub.AutoSize = $true
    $fixSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $fixSub.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $fixTop.Controls.Add($fixSub)

    $fixAdminTip = New-Object System.Windows.Forms.Label
    if ($Script:IsAdmin) {
        $fixAdminTip.Text = '当前：管理员权限 ✓ 所有动作都能执行'
        $fixAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
    } else {
        $fixAdminTip.Text = '当前：普通权限 ✗ 标「需管理员」的动作跑不了，点左下角「以管理员重启」再来'
        $fixAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
    }
    $fixAdminTip.Location = New-Object System.Drawing.Point(17, 57)
    $fixAdminTip.AutoSize = $true
    $fixAdminTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $fixTop.Controls.Add($fixAdminTip)

    $Script:FixLogPath = Join-Path $env:TEMP 'LiveDoctor-网络修复日志.txt'

    $fixGrid = New-Object System.Windows.Forms.TableLayoutPanel
    $fixGrid.Dock = 'Top'
    $fixGrid.Height = 268
    $fixGrid.BackColor = $bgColor
    $fixGrid.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 6)
    $fixGrid.ColumnCount = 3
    $fixGrid.RowCount = 5
    for ($fc = 0; $fc -lt 3; $fc++) { [void]$fixGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 33.34))) }
    for ($fr = 0; $fr -lt 5; $fr++) { [void]$fixGrid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 50))) }
    $panelFix.Controls.Add($fixGrid)
    # 停靠顺序：Dock 按 Controls 逆序计算，索引最大的先占位 → 把标题条挪到末尾，让它压在最上面
    $panelFix.Controls.SetChildIndex($fixTop, $panelFix.Controls.Count - 1)

    $fixOut = New-Object System.Windows.Forms.RichTextBox
    $fixOut.Dock = 'Fill'
    $fixOut.ReadOnly = $true
    $fixOut.BorderStyle = 'None'
    $fixOut.BackColor = $cardColor
    $fixOut.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $fixOut.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $fixOut.WordWrap = $true
    $fixOut.HideSelection = $false
    $fixOut.ScrollBars = 'Vertical'
    $fixOut.DetectUrls = $false
    $panelFix.Controls.Add($fixOut)
    $panelFix.Controls.SetChildIndex($fixOut, 0)

    $fixFoot = New-Object System.Windows.Forms.Panel
    $fixFoot.Dock = 'Bottom'
    $fixFoot.Height = 50
    $fixFoot.BackColor = $cardColor
    $panelFix.Controls.Add($fixFoot)

    # ---- 15 个动作的定义：Name 按钮文字 / Hint 具体命令 / Admin 需要管理员 / Danger 先确认 / Reboot 需重启 ----
    $Script:FixTools = [ordered]@{
        'dnsflush'       = @{ Name = '刷新 DNS 缓存'; Admin = $false; Danger = $false; Reboot = $false; Hint = 'ipconfig /flushdns + Clear-DnsClientCache'
            Run = {
                $out = @()
                $before = 0
                try { $before = @(Get-DnsClientCache -ErrorAction Stop).Count } catch { }
                & ipconfig.exe /flushdns 2>&1 | Out-Null
                try { Clear-DnsClientCache -ErrorAction SilentlyContinue } catch { }
                Start-Sleep -Milliseconds 400
                $after = 0
                try { $after = @(Get-DnsClientCache).Count } catch { }
                $out += '回读：DNS 客户端缓存条目 ' + $before + ' 条 → ' + $after + ' 条'
                if ($after -lt 30) { $out += '结论：缓存已清空 ✓ 改过 DNS、网站换了 IP 却还连老地址，现在重新打开网页 / 直播软件试' }
                else { $out += '结论：缓存已清，但仍有 ' + $after + ' 条（浏览器 / 直播软件在持续解析，属正常，不影响使用）' }
                $out
            }
        }
        'arpclear'       = @{ Name = '清 ARP 缓存'; Admin = $true; Danger = $false; Reboot = $false; Hint = 'netsh interface ip delete arpcache + arp -d *'
            Run = {
                $out = @()
                $before = 0
                try { $before = @(Get-NetNeighbor -AddressFamily IPv4 -ErrorAction Stop | Where-Object { $_.State -ne 'Unreachable' }).Count } catch { }
                & netsh.exe interface ip delete arpcache 2>&1 | Out-Null
                & arp.exe -d * 2>&1 | Out-Null
                Start-Sleep -Milliseconds 800
                $after = 0
                try { $after = @(Get-NetNeighbor -AddressFamily IPv4 | Where-Object { $_.State -ne 'Unreachable' }).Count } catch { }
                $out += '回读：ARP / 邻居表 ' + $before + ' 条 → ' + $after + ' 条（清完会重新学习网关和正在通信的设备）'
                $out += '结论：本机记住的 IP-MAC 对应关系已清掉。IP 冲突、ARP 欺骗、换了路由器还连旧网关时用这一项，清完可能要重新连一次网'
                $out
            }
        }
        'winhttp'        = @{ Name = '重置 WinHTTP 代理'; Admin = $true; Danger = $false; Reboot = $false; Hint = 'netsh winhttp reset proxy'
            Run = {
                $out = @()
                & netsh.exe winhttp reset proxy 2>&1 | Out-Null
                $code = $LASTEXITCODE
                $hit = 0
                try { $hit = @(Get-ChildItem -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\WinHttpAutoProxySvc' -ErrorAction SilentlyContinue).Count } catch { }
                $out += '回读：netsh 返回码 = ' + $code + '（0 表示已重置成功）'
                if ($code -eq 0) { $out += '结论：WinHTTP 已恢复直连（无代理）✓ 系统组件（Windows 更新 / 部分直播软件后台）走的就是 WinHTTP，被代理卡住时修这儿' }
                else { $out += '结论：重置没成功，通常是权限不够或组策略锁死了代理设置' }
                $out += '注意：这一项不动浏览器/系统代理，要一起关请点「关闭系统代理」'
                $out
            }
        }
        'sysproxy'       = @{ Name = '关闭系统代理'; Admin = $false; Danger = $false; Reboot = $false; Hint = 'HKCU\Internet Settings 里 ProxyEnable 改 0'
            Run = {
                $out = @()
                $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
                $old = -1
                try { $old = [int](Get-ItemProperty -Path $k -Name ProxyEnable -ErrorAction Stop).ProxyEnable } catch { }
                Set-ItemProperty -Path $k -Name ProxyEnable -Value 0 -Type DWord
                $now = [int](Get-ItemProperty -Path $k -Name ProxyEnable).ProxyEnable
                $srv = ''
                try { $srv = [string](Get-ItemProperty -Path $k -Name ProxyServer -ErrorAction Stop).ProxyServer } catch { $srv = '' }
                $out += '回读：ProxyEnable ' + $old + ' → ' + $now
                if ($now -eq 0) { $out += '结论：系统代理已关闭 ✓' + $(if ($srv) { '（原来指向 ' + $srv + '）' } else { '' }) + ' 浏览器 / 直播软件要重开才吃到这个改动' }
                else { $out += '结论：改完还是 1，可能有软件在持续写回代理设置（查一下安全软件或公司管控客户端）' }
                $out
            }
        }
        'autocfg'        = @{ Name = '清 PAC 自动代理'; Admin = $false; Danger = $false; Reboot = $false; Hint = '删掉 AutoConfigURL（自动配置脚本地址）'
            Run = {
                $out = @()
                $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
                $old = ''
                try { $old = [string](Get-ItemProperty -Path $k -Name AutoConfigURL -ErrorAction Stop).AutoConfigURL } catch { $old = '' }
                Remove-ItemProperty -Path $k -Name AutoConfigURL -ErrorAction SilentlyContinue
                $now = ''
                try { $now = [string](Get-ItemProperty -Path $k -Name AutoConfigURL -ErrorAction Stop).AutoConfigURL } catch { $now = '' }
                $out += '回读：AutoConfigURL ' + $(if ($old) { $old } else { '（空）' }) + ' → ' + $(if ($now) { $now } else { '（空）' })
                if (-not $now) { $out += '结论：PAC 自动代理已清掉 ✓ 被运营商或某些软件塞了 PAC 之后，网页会打开很慢、直播后台白屏，就是这一项' }
                else { $out += '结论：还在，说明有程序在写回，去 Internet 选项 → 连接 → 局域网设置 里手动关' }
                $out
            }
        }
        'dnsrestart'     = @{ Name = '重启 DNS 客户端'; Admin = $true; Danger = $false; Reboot = $false; Hint = 'Restart-Service Dnscache'
            Run = {
                $out = @()
                $ok = $false
                $msg = ''
                try { Restart-Service -Name 'Dnscache' -Force -ErrorAction Stop; $ok = $true } catch { $msg = $_.Exception.Message }
                $st = '未知'
                try { $st = [string](Get-Service -Name 'Dnscache').Status } catch { }
                $out += '回读：Dnscache 现在 ' + $st
                if ($ok -and $st -eq 'Running') { $out += '结论：DNS 客户端已重启并在运行 ✓ 解析卡住、DNS 请求超时的时候用这一项' }
                elseif ($st -eq 'Running') { $out += '结论：这个服务被系统托管、不允许停（属正常现象），它仍在运行；解析问题请用「刷新 DNS 缓存」，或「重启全部网卡」' + $(if ($msg) { '（' + $msg + '）' } else { '' }) }
                else { $out += '结论：服务没起来，系统 DNS 会全线失败，请在服务管理器里把 Dnscache 设为自动并启动' }
                $out
            }
        }
        'dhcp'           = @{ Name = '重启 DHCP 客户端'; Admin = $true; Danger = $false; Reboot = $false; Hint = 'Restart-Service Dhcp'
            Run = {
                $out = @()
                $ok = $false
                $msg = ''
                try { Restart-Service -Name 'Dhcp' -Force -ErrorAction Stop; $ok = $true } catch { $msg = $_.Exception.Message }
                $st = '未知'
                try { $st = [string](Get-Service -Name 'Dhcp').Status } catch { }
                $out += '回读：Dhcp 现在 ' + $st
                if ($ok -and $st -eq 'Running') { $out += '结论：DHCP 客户端已重启 ✓ IP 变成 169.254 开头、拿不到地址时，重启它再点「释放续租 IP」' }
                else { $out += '结论：重启失败或服务没运行' + $(if ($msg) { '（' + $msg + '）' } else { '' }) + '，请手动检查' }
                $out
            }
        }
        'netstack'       = @{ Name = '重启网络服务组'; Admin = $true; Danger = $false; Reboot = $false; Hint = '依次重启 Dnscache / Dhcp / NlaSvc / netprofm / WinHttpAutoProxySvc'
            Run = {
                $out = @()
                $list = @('Dnscache', 'Dhcp', 'NlaSvc', 'netprofm', 'WinHttpAutoProxySvc')
                $bad = 0
                foreach ($n in $list) {
                    $st = '未知'
                    $msg = ''
                    try { Restart-Service -Name $n -Force -ErrorAction Stop } catch { $msg = $_.Exception.Message }
                    try { $st = [string](Get-Service -Name $n).Status } catch { }
                    $out += '   ' + $n.PadRight(22) + $st + $(if ($msg) { '　（' + $msg + '）' } else { '' })
                    if ($st -ne 'Running') { $bad = $bad + 1 }
                }
                if ($bad -eq 0) { $out += '结论：5 个网络相关服务都已重启并在运行 ✓ 网络图标感叹号、显示「无 Internet 但能上网」这类怪现象，多半是这几个服务状态不对' }
                else { $out += '结论：有 ' + $bad + ' 个服务没跑起来，逐项看上面哪一行状态不对' }
                $out
            }
        }
        'mtu'            = @{ Name = 'MTU 复位 1500'; Admin = $true; Danger = $false; Reboot = $false; Hint = '每张已连接网卡 netsh interface ipv4 set subinterface mtu=1500'
            Run = {
                $out = @()
                $ifs = @()
                try { $ifs = @(Get-NetIPInterface -AddressFamily IPv4 -ConnectionState Connected -ErrorAction Stop | Where-Object { [string]$_.InterfaceAlias -notmatch 'Loopback|回环' }) } catch { }
                if ($ifs.Count -eq 0) { $out += '结论：没找到已连接的 IPv4 接口'; return $out }
                foreach ($i in $ifs) {
                    $a = [string]$i.InterfaceAlias
                    & netsh.exe interface ipv4 set subinterface "$a" mtu=1500 store=persistent 2>&1 | Out-Null
                }
                Start-Sleep -Milliseconds 500
                foreach ($i in $ifs) {
                    $a = [string]$i.InterfaceAlias
                    $m = 0
                    try { $m = [int](Get-NetIPInterface -InterfaceAlias $a -AddressFamily IPv4 -ErrorAction Stop).NlMtu } catch { }
                    $out += '   回读：' + $a.PadRight(24) + 'MTU = ' + $m
                }
                $out += '结论：MTU 已复位到 1500（以太网标准值）。之前为跑 VPN/加速器把 MTU 调小的，大包过不去会表现为「网页能开、推流卡」'
                $out
            }
        }
        'adapterrestart' = @{ Name = '重启全部网卡'; Admin = $true; Danger = $true; Reboot = $false; Hint = 'Restart-NetAdapter 每张已连接的物理网卡'
            Run = {
                $out = @()
                $names = @()
                try { $names = @(Get-NetAdapter -Physical | Where-Object { [string]$_.Status -eq 'Up' } | Select-Object -ExpandProperty Name) } catch { }
                if ($names.Count -eq 0) { $out += '结论：没有处于连接状态的物理网卡，不用重启'; return $out }
                $out += '执行：重启 ' + $names.Count + ' 张网卡（' + ($names -join '、') + '），期间会断网 5~15 秒'
                foreach ($n in $names) {
                    try { Restart-NetAdapter -Name $n -Confirm:$false -ErrorAction Stop } catch { $out += '   ' + $n + ' 重启失败：' + $_.Exception.Message }
                }
                Start-Sleep -Seconds 3
                $rows = @()
                try { $rows = @(Get-NetAdapter -Physical) } catch { }
                foreach ($r in $rows) {
                    $out += '   ' + ([string]$r.Name).PadRight(24) + [string]$r.Status + '　' + [string]$r.LinkSpeed
                }
                $out += '结论：网卡已重新初始化。上表 Status 应为 Up、LinkSpeed 应为 1Gbps（千兆口跑出 100Mbps 说明线或口是百兆，会直接压低推流上行）'
                $out
            }
        }
        'winsock'        = @{ Name = '重置 Winsock'; Admin = $true; Danger = $true; Reboot = $true; Hint = 'netsh winsock reset'
            Run = {
                $out = @()
                & netsh.exe winsock reset 2>&1 | Out-Null
                $code = $LASTEXITCODE
                $out += '回读：netsh 返回码 = ' + $code + '（0 表示已重置）'
                if ($code -eq 0) { $out += '结论：Winsock 目录已恢复系统默认 ✓ 装过 VPN / 加速器 / 抓包软件之后「能上网但软件连不上服务器」「端口连不通」，基本是 LSP 被改了，就是修这一项' }
                else { $out += '结论：重置失败，通常是没用管理员权限跑' }
                $out += '⚠ 必须重启电脑才完全生效，重启前网络可能短暂异常'
                $out
            }
        }
        'tcpip'          = @{ Name = '重置 TCP/IP 协议栈'; Admin = $true; Danger = $true; Reboot = $true; Hint = 'netsh int ip reset（IPv4 + IPv6 一起）'
            Run = {
                $out = @()
                $log = Join-Path $env:TEMP ('ld_ipreset_' + (Get-Date).ToString('HHmmss') + '.log')
                & netsh.exe int ip reset $log 2>&1 | Out-Null
                $code = $LASTEXITCODE
                $out += '回读：netsh 返回码 = ' + $code + '，重置日志 ' + $log
                $ips = @()
                try { $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike '127.*' } | ForEach-Object { [string]$_.InterfaceAlias + ' ' + [string]$_.IPAddress }) } catch { }
                $out += '回读：当前 IPv4 地址 → ' + $(if ($ips.Count) { $ips -join '；' } else { '（暂无）' })
                if ($code -eq 0) { $out += '结论：TCP/IP 栈已重置为默认 ✓ 地址还在说明没把 IP 配置清掉（DHCP 的机器重启后会正常重新获取）' }
                else { $out += '结论：重置没成功，检查是否管理员权限、或系统文件损坏（可配合 sfc /scannow）' }
                $out += '⚠ 必须重启电脑才完全生效'
                $out
            }
        }
        'dnsauto'        = @{ Name = 'DNS 改为自动获取'; Admin = $true; Danger = $true; Reboot = $false; Hint = 'netsh interface ip set dns <网卡> source=dhcp'
            Run = {
                $out = @()
                $ads = @()
                try { $ads = @(Get-NetAdapter -Physical | Where-Object { [string]$_.Status -eq 'Up' -and [string]$_.InterfaceDescription -notmatch 'VPN|TAP|虚拟' }) } catch { }
                if ($ads.Count -eq 0) { $out += '结论：没有已连接的物理网卡'; return $out }
                foreach ($a in $ads) {
                    & netsh.exe interface ip set dns "$([string]$a.Name)" source=dhcp 2>&1 | Out-Null
                    & netsh.exe interface ipv6 set dns "$([string]$a.Name)" source=dhcp 2>&1 | Out-Null
                }
                Start-Sleep -Milliseconds 500
                $rows = @()
                try { $rows = @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue) } catch { }
                foreach ($r in $rows) {
                    $srv = @($r.ServerAddresses)
                    $out += '   回读：' + ([string]$r.InterfaceAlias).PadRight(24) + $(if ($srv.Count) { $srv -join '、' } else { '（无，走 DHCP 下发）' })
                }
                $out += '结论：DNS 已交给路由器 / 运营商下发 ✓ 之前被改成陌生 DNS、或某个加速软件写死了 DNS 导致解析异常时用这一项'
                $out
            }
        }
        'renewip'        = @{ Name = '释放并续租 IP'; Admin = $true; Danger = $true; Reboot = $false; Hint = 'ipconfig /release + /renew（只对主网卡）'
            Run = {
                $out = @()
                $n = ''
                try { $n = [string]$Script:PrimaryAdapterName } catch { $n = '' }
                if (-not $n) {
                    try { $n = [string](@(Get-NetAdapter -Physical | Where-Object { [string]$_.Status -eq 'Up' })[0].Name) } catch { $n = '' }
                }
                if (-not $n) { $out += '结论：没找到已连接的网卡'; return $out }
                $old = @()
                try { $old = @(Get-NetIPAddress -InterfaceAlias $n -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.IPAddress }) } catch { }
                $out += '执行：对「' + $n + '」先释放再续租（期间断网 5~20 秒）'
                & ipconfig.exe /release "$n" 2>&1 | Out-Null
                Start-Sleep -Seconds 1
                & ipconfig.exe /renew "$n" 2>&1 | Out-Null
                Start-Sleep -Seconds 2
                $now = @()
                try { $now = @(Get-NetIPAddress -InterfaceAlias $n -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.IPAddress }) } catch { }
                $gw = @()
                try { $gw = @(Get-NetRoute -InterfaceAlias $n -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.NextHop }) } catch { }
                $out += '回读：地址 ' + $(if ($old.Count) { $old -join '、' } else { '（无）' }) + ' → ' + $(if ($now.Count) { $now -join '、' } else { '（没拿到地址）' })
                $out += '回读：默认网关 ' + $(if ($gw.Count) { $gw -join '、' } else { '（无）' })
                if ($now.Count -and ($now[0] -notlike '169.254.*')) { $out += '结论：已从 DHCP 拿到有效地址 ✓ 之前是 169.254 开头（链路本地、等于没网）时，这一步最常见能解决' }
                else { $out += '结论：还是没拿到有效地址，问题在路由器 DHCP 或物理链路，先查线、重启光猫/路由器' }
                $out
            }
        }
        'fwreset'        = @{ Name = '重置防火墙规则'; Admin = $true; Danger = $true; Reboot = $false; Hint = 'netsh advfirewall reset（会清掉自定义放行规则）'
            Run = {
                $out = @()
                & netsh.exe advfirewall reset 2>&1 | Out-Null
                $code = $LASTEXITCODE
                $rows = @()
                try { $rows = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue) } catch { }
                $out += '回读：netsh 返回码 = ' + $code
                foreach ($r in $rows) {
                    $out += '   ' + ([string]$r.Name).PadRight(12) + '启用=' + [string]$r.Enabled + '　默认入站=' + [string]$r.DefaultInboundAction
                }
                if ($code -eq 0) { $out += '结论：防火墙已回到 Windows 默认规则 ✓ 但你自己加过的放行规则（比如 OBS / 推流端口 1935）也被一起清掉了，需要重新放行' }
                else { $out += '结论：重置失败，多半是权限或组策略强制（公司电脑常见）' }
                $out
            }
        }
    }

    $Script:FixBtnMap = @{}
    $fi = 0
    $fixTip = New-Object System.Windows.Forms.ToolTip
    $fixTip.AutoPopDelay = 12000
    $fixTip.InitialDelay = 200
    # 排位规则同上：白（普通动作）→ 琥珀（需重启）→ 红（⚠ 危险），同色连成一片、红的压在最后
    $fixKeys = @($Script:FixTools.Keys)
    $fixPos = @{}
    $fk = 0
    foreach ($k1 in $fixKeys) {
        if (-not $Script:FixTools[$k1].Danger -and -not $Script:FixTools[$k1].Reboot) { $fixPos[$k1] = $fk; $fk = $fk + 1 }
    }
    foreach ($k1 in $fixKeys) {
        if (-not $Script:FixTools[$k1].Danger -and $Script:FixTools[$k1].Reboot) { $fixPos[$k1] = $fk; $fk = $fk + 1 }
    }
    $fk = $fixKeys.Count - @($fixKeys | Where-Object { $Script:FixTools[$_].Danger }).Count
    foreach ($k1 in $fixKeys) {
        if ($Script:FixTools[$k1].Danger) { $fixPos[$k1] = $fk; $fk = $fk + 1 }
    }
    foreach ($key in $fixKeys) {
        $t = $Script:FixTools[$key]
        $cap = [string]$t.Name
        if ($t.Reboot) { $cap = $cap + '（需重启）' }
        if ($t.Danger) { $cap = $cap + '　⚠' }
        $b2 = New-Object System.Windows.Forms.Button
        $b2.Text = $cap
        $b2.Tag = $key
        $b2.Dock = 'Fill'
        $b2.Margin = New-Object System.Windows.Forms.Padding(5, 4, 5, 4)
        $b2.FlatStyle = 'Flat'
        $b2.Cursor = [System.Windows.Forms.Cursors]::Hand
        $b2.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $b2.FlatAppearance.BorderSize = 1
        if ($t.Danger) {
            $b2.BackColor = $btnDngBg
            $b2.ForeColor = $btnDngFg
            $b2.FlatAppearance.BorderColor = $btnDngBd
        } elseif ($t.Reboot) {
            $b2.BackColor = [System.Drawing.Color]::FromArgb(42, 36, 24)
            $b2.ForeColor = [System.Drawing.Color]::FromArgb(150, 100, 20)
            $b2.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(240, 224, 190)
        } else {
            $b2.BackColor = $btnGrayBg
            $b2.ForeColor = $btnGrayFg
            $b2.FlatAppearance.BorderColor = $btnGrayBd
        }
        $fixTip.SetToolTip($b2, ('实际执行：' + $t.Hint + $(if ($t.Admin) { '　（需要管理员）' } else { '' })))
        $b2.Add_Click({ Invoke-FixTool ([string]$this.Tag) })
        $Script:FixBtnMap[$key] = $b2
        $fp = [int]$fixPos[$key]
        $fixGrid.Controls.Add($b2, ($fp % 3), [int][Math]::Floor($fp / 3))
        $fi = $fi + 1
    }

    function Add-FixText {
        param($Text, $Color)
        $p = $fixOut.TextLength
        $fixOut.AppendText($Text)
        if ($Color -ne $null) {
            $fixOut.Select($p, $Text.Length)
            $fixOut.SelectionColor = $Color
            $fixOut.SelectionLength = 0
        }
        $fixOut.SelectionStart = $fixOut.TextLength
        $fixOut.ScrollToCaret()
        try { [IO.File]::AppendAllText($Script:FixLogPath, $Text, (New-Object Text.UTF8Encoding($true))) } catch { }
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Invoke-FixTool {
        param([string]$Key)
        if (-not $Script:FixTools.Contains($Key)) { return }
        $t = $Script:FixTools[$Key]
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $C3 = [System.Drawing.Color]::FromArgb(74, 222, 128)
        $C4 = [System.Drawing.Color]::FromArgb(239, 107, 107)
        $C5 = [System.Drawing.Color]::FromArgb(180, 110, 10)
        if ($t.Admin -and -not $Script:IsAdmin) {
            Add-FixText ('✗ ' + $t.Name + '：这个动作要管理员权限。点左侧导航底部「以管理员重启」，重启后再点一次。' + "`r`n`r`n") $C4
            return
        }
        if ($t.Danger) {
            $msg = '「' + $t.Name + '」会直接改动系统网络设置。' + [char]13 + [char]10 + [char]13 + [char]10 + '实际执行：' + $t.Hint + [char]13 + [char]10 + [char]13 + [char]10 + '确定现在执行吗？'
            $r = [System.Windows.Forms.MessageBox]::Show($msg, '确认执行', 'YesNo', 'Warning', 'Button2')
            if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
                Add-FixText ('· 已取消：' + $t.Name + '（没有改任何东西）' + "`r`n`r`n") $C2
                return
            }
        }
        $btn = $Script:FixBtnMap[$Key]
        $cap = [string]$btn.Text
        if (-not (Enter-Busy $btn $cap)) { return }
        Add-FixText ('▶ ' + $t.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        Add-FixText ('   实际执行：' + $t.Hint + "`r`n") $C2
        try {
            $lines = @(& $t.Run)
            foreach ($l in $lines) { Add-FixText ('   ' + [string]$l + "`r`n") $(if ([string]$l -match '^结论：') { $C3 } else { $null }) }
            if ($t.Reboot) { Add-FixText ('   → 这一项要重启电脑才完全生效。' + "`r`n") $C5 }
        } catch {
            Add-FixText ('   ✗ 执行出错：' + $_.Exception.Message + "`r`n") $C4
        } finally {
            Exit-Busy $btn $cap
        }
        Add-FixText "`r`n"
    }

    $btnFixCopy = New-Object System.Windows.Forms.Button
    $btnFixCopy.Text = '复制结果'
    $btnFixCopy.Location = New-Object System.Drawing.Point(14, 9)
    $btnFixCopy.Size = New-Object System.Drawing.Size(104, 32)
    $btnFixCopy.FlatStyle = 'Flat'
    $btnFixCopy.BackColor = $accent
    $btnFixCopy.ForeColor = [System.Drawing.Color]::White
    $btnFixCopy.FlatAppearance.BorderColor = $accent
    $btnFixCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnFixCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnFixCopy.Add_Click({
            try {
                Set-TextSafe $fixOut.Text
                $btnFixCopy.Text = '已复制'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $fixFoot.Controls.Add($btnFixCopy)

    $btnFixClear = New-Object System.Windows.Forms.Button
    $btnFixClear.Text = '清空输出'
    $btnFixClear.Location = New-Object System.Drawing.Point(124, 9)
    $btnFixClear.Size = New-Object System.Drawing.Size(96, 32)
    $btnFixClear.FlatStyle = 'Flat'
    $btnFixClear.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnFixClear.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnFixClear.FlatAppearance.BorderSize = 0
    $btnFixClear.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnFixClear.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnFixClear.Add_Click({
            $fixOut.Clear()
            Show-FixIntro
        })
    $fixFoot.Controls.Add($btnFixClear)

    $btnFixSave = New-Object System.Windows.Forms.Button
    $btnFixSave.Text = '导出结果'
    $btnFixSave.Location = New-Object System.Drawing.Point(226, 9)
    $btnFixSave.Size = New-Object System.Drawing.Size(96, 32)
    $btnFixSave.FlatStyle = 'Flat'
    $btnFixSave.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnFixSave.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnFixSave.FlatAppearance.BorderSize = 0
    $btnFixSave.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnFixSave.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnFixSave.Add_Click({
            try {
                $dlg = New-Object System.Windows.Forms.SaveFileDialog
                $dlg.Filter = '文本文件 (*.txt)|*.txt'
                $dlg.FileName = ('网络修复记录_' + (Get-Date).ToString('yyyyMMdd_HHmm') + '.txt')
                if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                    [IO.File]::WriteAllText($dlg.FileName, $fixOut.Text, (New-Object Text.UTF8Encoding($true)))
                    $btnFixSave.Text = '已导出'
                }
            } catch {
                [System.Windows.Forms.MessageBox]::Show('导出失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $fixFoot.Controls.Add($btnFixSave)

    $btnFixBack = New-Object System.Windows.Forms.Button
    $btnFixBack.Text = '返回体检列表'
    $btnFixBack.Location = New-Object System.Drawing.Point(328, 9)
    $btnFixBack.Size = New-Object System.Drawing.Size(110, 32)
    $btnFixBack.FlatStyle = 'Flat'
    $btnFixBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnFixBack.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnFixBack.FlatAppearance.BorderSize = 0
    $btnFixBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnFixBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnFixBack.Add_Click({ Show-MainView })
    $fixFoot.Controls.Add($btnFixBack)

    $lblFixLog = New-Object System.Windows.Forms.Label
    $lblFixLog.Text = '执行记录同时写入「LiveDoctor-网络修复日志.txt」（在系统临时目录）'
    $lblFixLog.Location = New-Object System.Drawing.Point(452, 17)
    $lblFixLog.AutoSize = $true
    $lblFixLog.ForeColor = [System.Drawing.Color]::FromArgb(107, 115, 130)
    $lblFixLog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $fixFoot.Controls.Add($lblFixLog)

    function Show-FixIntro {
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        Add-FixText ('网络修复工具：下面 15 个按钮都是真执行，点完立刻改系统，执行完自动回读真实状态给你看结论。' + "`r`n`r`n") $C1
        Add-FixText ('  常用清理　　刷新 DNS 缓存 / 清 ARP 缓存 / 重置 WinHTTP 代理 / 关闭系统代理 / 清 PAC 自动代理' + "`r`n") $C2
        Add-FixText ('  服务与网卡　重启 DNS 客户端 / 重启 DHCP 客户端 / 重启网络服务组 / MTU 复位 1500' + "`r`n") $C2
        Add-FixText ('  协议栈重置　重启全部网卡 / 重置 Winsock / 重置 TCP/IP（这两项需重启） / DNS 改为自动 / 释放续租 IP / 重置防火墙' + "`r`n`r`n") $C2
        Add-FixText ('  · 标 ⚠ 的会先弹框确认（会断网或清掉你自定义的配置）；标「需重启」的要重启电脑才完全生效。' + "`r`n") $C2
        Add-FixText ('  · 需要管理员权限的动作，普通权限下会直接告诉你跑不了，不会假装执行。' + "`r`n") $C2
        Add-FixText ('  · 每一条都会写进下面的输出和日志文件，事后可以导出。' + "`r`n`r`n") $C2
    }

    function Show-FixView {
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        $panelFix.Visible = $true
        $panelFix.BringToFront()
        Set-NavActive $btnNetFix
        if ($fixOut.TextLength -eq 0) { Show-FixIntro }
        $fixOut.SelectionStart = 0
        $fixOut.ScrollToCaret()
    }


    $btnDiagRun.Add_Click({
            $mode = $Script:DiagMode
            $target = $tbTarget.Text
            $port = 0
            try { if ($tbPort.Text.Trim()) { $port = [int]$tbPort.Text.Trim() } } catch { $port = 0 }
            $count = 0
            try { if ($tbCount.Text.Trim()) { $count = [int]$tbCount.Text.Trim() } } catch { $count = 0 }
            $dtype = $tbDtype.Text

            if (-not (Enter-Busy $btnDiagRun '开始测试')) { return }
            $btnDiagRun.Text = '测试中…'
            $btnDiagCopy.Text = '复制结果'
            $diagOut.Clear()
            $diagOut.AppendText('正在测试，结果会一行一行出来，请稍等…' + "`r`n`r`n")
            $diagOut.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
            try {
                $lines = @(Invoke-DiagRun -Mode $mode -Target $target -Port $port -Count $count -Dtype $dtype -Yield $true)
                $diagOut.Clear()
                foreach ($l in $lines) {
                    $diagOut.AppendText([string]$l + "`r`n")
                }
                $diagOut.AppendText("`r`n")
                $diagOut.AppendText('—— 测试完成 ' + (Get-Date).ToString('HH:mm:ss') + ' ——' + "`r`n")
                $diagOut.SelectionStart = 0
                $diagOut.ScrollToCaret()
            } catch {
                $diagOut.AppendText("`r`n测试出错：" + $_.Exception.Message + "`r`n")
            } finally {
                Exit-Busy $btnDiagRun '开始测试'
            }
        })

    # ===== 共享打印修复（v1.9.0 新增）：先体检，再对着病根点修复；每一项都真执行 + 回读 =====
    $panelPrint = New-Object System.Windows.Forms.Panel
    $panelPrint.Dock = 'Fill'
    $panelPrint.BackColor = $bgColor
    $panelPrint.Visible = $false
    $form.Controls.Add($panelPrint)
    $form.Controls.SetChildIndex($panelPrint, 0)

    $printTop = New-Object System.Windows.Forms.Panel
    $printTop.Dock = 'Top'
    $printTop.Height = 80
    $printTop.BackColor = $cardColor
    $panelPrint.Controls.Add($printTop)

    $printTitle = New-Object System.Windows.Forms.Label
    $printTitle.Text = '共享打印修复　·　先体检一遍，再对着病根点修复'
    $printTitle.Location = New-Object System.Drawing.Point(16, 8)
    $printTitle.AutoSize = $true
    $printTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $printTitle.ForeColor = [System.Drawing.Color]::FromArgb(236, 239, 245)
    $printTop.Controls.Add($printTitle)

    $printSub = New-Object System.Windows.Forms.Label
    $printSub.Text = '打不出纸、找不到共享打印机、报 0x0000011b / 0x00000bc4 / 0x00000709，都在这页查'
    $printSub.Location = New-Object System.Drawing.Point(17, 36)
    $printSub.AutoSize = $true
    $printSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $printSub.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $printTop.Controls.Add($printSub)

    $printAdminTip = New-Object System.Windows.Forms.Label
    if ($Script:IsAdmin) {
        $printAdminTip.Text = '当前：管理员权限 ✓ 修复动作都能执行'
        $printAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
    } else {
        $printAdminTip.Text = '当前：普通权限 ✗ 修复动作跑不了，先点左下「以管理员重启」'
        $printAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
    }
    $printAdminTip.Location = New-Object System.Drawing.Point(17, 58)
    $printAdminTip.AutoSize = $true
    $printAdminTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $printTop.Controls.Add($printAdminTip)

    $printGrid = New-Object System.Windows.Forms.TableLayoutPanel
    $printGrid.Dock = 'Top'
    $printGrid.Height = 222
    $printGrid.BackColor = $bgColor
    $printGrid.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 6)
    $printGrid.ColumnCount = 3
    $printGrid.RowCount = 4
    $printGrid.CellBorderStyle = 'None'
    for ($ci = 0; $ci -lt 3; $ci++) { $printGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 33.3))) | Out-Null }
    for ($ri = 0; $ri -lt 4; $ri++) { $printGrid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 25))) | Out-Null }
    $panelPrint.Controls.Add($printGrid)

    $printOut = New-Object System.Windows.Forms.RichTextBox
    $printOut.Dock = 'Fill'
    $printOut.ReadOnly = $true
    $printOut.BorderStyle = 'None'
    $printOut.BackColor = $cardColor
    $printOut.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $printOut.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $printOut.WordWrap = $true
    $printOut.HideSelection = $false
    $printOut.ScrollBars = 'Vertical'
    $printOut.DetectUrls = $false
    $panelPrint.Controls.Add($printOut)
    $panelPrint.Controls.SetChildIndex($printOut, 0)

    $printFoot = New-Object System.Windows.Forms.Panel
    $printFoot.Dock = 'Bottom'
    $printFoot.Height = 50
    $printFoot.BackColor = $cardColor
    $panelPrint.Controls.Add($printFoot)

    $panelPrint.Controls.SetChildIndex($printTop, $panelPrint.Controls.Count - 1)

    $Script:PrintLogPath = Join-Path $env:TEMP 'LiveDoctor-共享打印修复日志.txt'

    function Print-RegValue {
        param($Path, $Name)
        try {
            $v = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
            $raw = $v.$Name
            if ($null -eq $raw) { return '（空）' }
            return [string]$raw
        } catch { return '（不存在）' }
    }

    function Print-TcpProbe {
        param($Ip, $Port, $TimeoutMs)
        try {
            $c = New-Object Net.Sockets.TcpClient
            $ok = $c.ConnectAsync([string]$Ip, [int]$Port).Wait([int]$TimeoutMs)
            $c.Close()
            return [bool]$ok
        } catch {
            try { $c.Close() } catch { }
            return $false
        }
    }

    # ---- 12 个动作：3 个诊断 + 9 个修复 ----
    $Script:PrintTools = [ordered]@{
        'printscan'    = @{ Name = '共享打印体检'; Admin = $false; Danger = $false; Reboot = $false; Hint = '只读：Spooler 状态 / 依赖服务 / 打印机与共享名 / 队列 / 防火墙 / 三个关键注册表值'
            Run = {
                $out = @()
                $sp = $null
                try { $sp = Get-Service -Name Spooler -ErrorAction Stop } catch { }
                if ($sp) {
                    $out += '回读：Print Spooler 打印后台 = ' + $sp.Status + '，启动类型 ' + $sp.StartType
                    if ($sp.Status -ne 'Running') { $out += '   ↑ 这就是病根：打印后台没跑，点什么都不出纸' }
                } else {
                    $out += '回读：找不到 Print Spooler 服务 —— 打印子系统被精简或破坏过'
                }
                foreach ($nm in @('RpcSs', 'LanmanServer', 'LanmanWorkstation')) {
                    $d = $null
                    try { $d = Get-Service -Name $nm -ErrorAction Stop } catch { }
                    if ($d) {
                        $out += '回读：依赖服务 ' + $nm + ' = ' + $d.Status
                        if ($nm -eq 'LanmanServer' -and $d.Status -ne 'Running') { $out += '   ↑ Server 服务停了，别人访问不到你共享出来的打印机' }
                    }
                }
                $pr = @()
                try { $pr = @(Get-Printer -ErrorAction Stop) } catch { }
                if ($pr.Count -eq 0) {
                    $out += '回读：本机没有安装打印机（共享端和使用端各要装一次）'
                } else {
                    $out += '回读：本机打印机 ' + $pr.Count + ' 台：'
                    foreach ($x in $pr) {
                        $sh = '未共享'
                        try { if ($x.Shared) { $sh = '已共享 → ' + $x.ShareName } } catch { }
                        $st = ''
                        try { $st = '　状态 ' + $x.PrinterStatus } catch { }
                        $out += '   ' + $x.Name + '　端口 ' + $x.PortName + '　' + $sh + $st
                    }
                }
                $jobs = 0
                try {
                    foreach ($p1 in @(Get-Printer -ErrorAction Stop)) {
                        $jobs += @(Get-PrintJob -PrinterName $p1.Name -ErrorAction SilentlyContinue).Count
                    }
                } catch { }
                $out += '回读：打印队列积压 ' + $jobs + ' 个任务'
                $g = @()
                $en = 0
                try {
                    $g = @(Get-NetFirewallRule -DisplayGroup '文件和打印机共享' -ErrorAction Stop)
                    $en = @($g | Where-Object { ([string]$_.Enabled) -eq 'True' -and ([string]$_.Direction) -eq 'Inbound' }).Count
                } catch { }
                $out += '回读：防火墙「文件和打印机共享」规则 ' + $g.Count + ' 条，其中入站已启用 ' + $en + ' 条'
                $out += '回读：RpcAuthnLevelPrivacyEnabled = ' + (Print-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Print' 'RpcAuthnLevelPrivacyEnabled') + '　（=1 时共享打印会报 0x0000011b）'
                $out += '回读：RestrictDriverInstallationToAdministrators = ' + (Print-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Print' 'RestrictDriverInstallationToAdministrators') + '　（=1 时连共享打印机报 0x00000bc4）'
                $out += '回读：LimitBlankPasswordUse（密码保护共享）= ' + (Print-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' 'LimitBlankPasswordUse') + '　（=1 表示开启，没账户密码的共享端就连不上）'
                $sh2 = @()
                try { $sh2 = @(Get-SmbShare -ErrorAction Stop | Where-Object { $_.Special -eq $false }) } catch { }
                if ($sh2.Count -gt 0) {
                    $out += '回读：本机共享文件夹 ' + $sh2.Count + ' 项（print$ 是系统自带的打印驱动共享，属正常）：'
                    foreach ($s1 in $sh2) { $out += '   \\' + $env:COMPUTERNAME + '\' + $s1.Name }
                }
                $bad = @()
                if ($sp -and $sp.Status -ne 'Running') { $bad += '打印后台没在运行' }
                if ($jobs -gt 0) { $bad += '队列积压 ' + $jobs + ' 个任务' }
                if ($g.Count -gt 0 -and $en -lt 2) { $bad += '防火墙没放通文件打印共享' }
                if ($bad.Count -eq 0) {
                    $out += '结论：本机共享打印链路看着是通的 ✓ 还打不出来，问题多半在共享端那台电脑或凭据上，去共享端也跑一遍这个体检'
                } else {
                    $out += '结论：发现 ' + $bad.Count + ' 项问题 → ' + ($bad -join '；') + '。按下面同色的修复按钮逐项点'
                }
                $out
            }
        }
        'printerlist'  = @{ Name = '列出打印机与共享'; Admin = $false; Danger = $false; Reboot = $false; Hint = '只读：Get-Printer 逐台列端口/驱动/共享名 + Get-SmbShare 列共享路径'
            Run = {
                $out = @()
                $out += '本机：' + $env:COMPUTERNAME
                $pr = @()
                try { $pr = @(Get-Printer -ErrorAction Stop) } catch { }
                if ($pr.Count -eq 0) { $out += '回读：一台打印机都没有' }
                foreach ($x in $pr) {
                    $out += '回读：' + $x.Name
                    $out += '   驱动 = ' + $x.DriverName
                    $out += '   端口 = ' + $x.PortName
                    try { $out += '   共享名 = ' + $(if ($x.Shared) { $x.ShareName } else { '（未共享）' }) } catch { }
                    try { $out += '   状态 = ' + $x.PrinterStatus } catch { }
                }
                $sh = @()
                try { $sh = @(Get-SmbShare -ErrorAction Stop | Where-Object { $_.Special -eq $false }) } catch { }
                if ($sh.Count -gt 0) {
                    $out += '回读：共享出来的项：'
                    foreach ($s1 in $sh) { $out += '   \\' + $env:COMPUTERNAME + '\' + $s1.Name + '　（' + [string]$s1.Path + '）' }
                } else {
                    $out += '回读：没有共享任何东西（共享端要先在打印机属性里勾「共享」）'
                }
                $out += '说明：上面 Get-SmbShare 只列「文件夹共享」；打印机的共享名看每台机器那段里的「共享名」'
                $out += '结论：给别人用时，路径就写 \\' + $env:COMPUTERNAME + '\打印机共享名；对方电脑上「添加打印机 → 按名称选」填这个就能连'
                $out
            }
        }
        'printlink'    = @{ Name = '测打印服务器连通'; Admin = $false; Danger = $false; Reboot = $false; Hint = '只读：从打印机名称与端口里取服务器地址，逐个测 445 端口'
            Run = {
                $out = @()
                $pr = @()
                try { $pr = @(Get-Printer -ErrorAction Stop) } catch { }
                $out += '回读：本机打印机 ' + $pr.Count + ' 台，逐台找「打印机在哪台服务器上」：'
                $src = @()
                foreach ($x in $pr) {
                    $comb = [string]$x.Name + ' | ' + [string]$x.PortName
                    foreach ($m in [regex]::Matches($comb, '(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})')) { $src += $m.Value }
                    foreach ($m in [regex]::Matches($comb, '\\\\([A-Za-z0-9_.\-]+)')) {
                        $h1 = $m.Groups[1].Value
                        if ($h1 -notmatch '^\d') { $src += $h1 }
                    }
                }
                $src = @($src | Where-Object { $_ } | Sort-Object -Unique)
                if ($src.Count -eq 0) {
                    $out += '回读：名称里没有 \\服务器，端口也是本地口（USB / WSD 名字里不带 IP）'
                    $out += '结论：这台是直连打印机，不用测服务器连通；插打印机那台（共享端）上跑这一项才有意义'
                } else {
                    $tgts = @()
                    $dead = @()
                    foreach ($s0 in $src) {
                        if ($s0 -match '^\d{1,3}(\.\d{1,3}){3}$') { $tgts += $s0 }
                        else {
                            $v4 = @()
                            try { $v4 = @([Net.Dns]::GetHostAddresses($s0) | Where-Object { $_.AddressFamily.ToString() -eq 'InterNetwork' }) } catch { }
                            if ($v4.Count -gt 0) { $tgts += ('主机 ' + $s0 + ' → ' + $v4[0].IPAddressToString) }
                            else { $dead += $s0 }
                        }
                    }
                    foreach ($dn in $dead) { $out += '回读：' + $dn + ' 这个主机名解析不出 IP → 直接填对方 IP，或先修 DNS' }
                    $allOk = $true
                    foreach ($t1 in $tgts) {
                        $ipx = $t1
                        if ($t1 -like '主机 *') { $ipx = ($t1 -split ' → ')[1] }
                        $ok445 = Print-TcpProbe $ipx 445 1500
                        $out += '回读：' + $t1 + ' 的 445（SMB 共享端口）= ' + $(if ($ok445) { '通 ✓' } else { '不通 ✗' })
                        if (-not $ok445) {
                            $allOk = $false
                            $out += '   ↑ 445 不通就别想连共享打印机：先看对方防火墙、Server 服务、两边是不是同一网段'
                        }
                    }
                    if ($tgts.Count -eq 0) {
                        $out += '结论：没拿到能探测的地址 → 按上面提示换成对方 IP 再试一次'
                    } elseif ($allOk) {
                        $out += '结论：共享打印服务器 445 全通 ✓ 剩下的问题就是凭据（对方账户密码）或打印机那头没勾共享'
                    } else {
                        $out += '结论：有服务器 445 不通 → 先修共享端（防火墙放通文件打印共享 / 启动 Server 服务 / 同一网段）'
                    }
                }
                $out
            }
        }
        'spoolrestart' = @{ Name = '重启打印后台'; Admin = $true; Danger = $false; Reboot = $false; Hint = 'Restart-Service Spooler -Force，回读状态'
            Run = {
                $out = @()
                $before = '（未知）'
                try { $before = (Get-Service -Name Spooler -ErrorAction Stop).Status } catch { }
                Restart-Service -Name Spooler -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 2
                $after = '（未知）'
                $ok = $false
                try {
                    $s = Get-Service -Name Spooler -ErrorAction Stop
                    $after = $s.Status
                    $ok = ($s.Status -eq 'Running')
                } catch { }
                $out += '回读：Print Spooler ' + $before + ' → ' + $after
                if ($ok) { $out += '结论：打印后台已重启并在跑 ✓ 卡住的任务、假脱机文件占用、点了没反应，这一步最常见能救回来' }
                else { $out += '结论：重启后仍不是 Running → 看事件日志里的「PrintService」，或点「修复后台启动项」把启动类型修回去' }
                $out
            }
        }
        'spoolfix'     = @{ Name = '修复后台启动项'; Admin = $true; Danger = $false; Reboot = $false; Hint = 'Set-Service Spooler 改 Automatic + 确保 RpcSs 在跑 + Start-Service'
            Run = {
                $out = @()
                $oldType = '（未知）'
                try { $oldType = (Get-Service -Name Spooler -ErrorAction Stop).StartType } catch { }
                try { Set-Service -Name Spooler -StartupType Automatic -ErrorAction Stop } catch { }
                $rpc = $null
                try { $rpc = Get-Service -Name RpcSs -ErrorAction Stop } catch { }
                if ($rpc -and $rpc.Status -ne 'Running') { try { Start-Service -Name RpcSs -ErrorAction Stop } catch { } }
                try { Start-Service -Name Spooler -ErrorAction Stop } catch { }
                Start-Sleep -Milliseconds 900
                $tv = '（未知）'
                $st = '（未知）'
                try { $s = Get-Service -Name Spooler -ErrorAction Stop; $tv = $s.StartType; $st = $s.Status } catch { }
                $out += '回读：启动类型 ' + $oldType + ' → ' + $tv + '，当前状态 ' + $st
                $out += '回读：RpcSs（远程过程调用）= ' + $(if ($rpc) { $rpc.Status } else { '（查不到）' })
                if ($st -eq 'Running' -and $tv -eq 'Automatic') { $out += '结论：打印后台已恢复自动启动并在跑 ✓ 被优化软件禁用过（Disabled/Manual）时，这一步能彻底修回来' }
                elseif ($st -eq 'Running') { $out += '结论：服务在跑，但启动类型没改成自动 —— 多半是组策略强制，重启后可能又变回原样' }
                else { $out += '结论：还是起不来 → 依赖或系统文件有问题，用 sfc /scannow 修系统文件后再来' }
                $out
            }
        }
        'queueclear'   = @{ Name = '清空卡住的队列'; Admin = $true; Danger = $true; Reboot = $false; Hint = '停 Spooler → 删 spool\PRINTERS 下残留 → 启 Spooler，回读队列条数'
            Run = {
                $out = @()
                $jobs = 0
                try {
                    foreach ($p1 in @(Get-Printer -ErrorAction Stop)) {
                        $jobs += @(Get-PrintJob -PrinterName $p1.Name -ErrorAction SilentlyContinue).Count
                    }
                } catch { }
                $out += '回读：清理前队列 ' + $jobs + ' 个任务'
                try { Stop-Service -Name Spooler -Force -ErrorAction Stop } catch { }
                Start-Sleep -Milliseconds 800
                $dir = Join-Path $env:SystemRoot 'System32\spool\PRINTERS'
                $n = 0
                if (Test-Path -LiteralPath $dir) {
                    try {
                        $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)
                        $n = $files.Count
                        foreach ($f in $files) { try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop } catch { } }
                    } catch { }
                }
                $out += '回读：清掉假脱机残留文件 ' + $n + ' 个（' + $dir + '）'
                try { Start-Service -Name Spooler -ErrorAction Stop } catch { }
                Start-Sleep -Seconds 2
                $after = 0
                try {
                    foreach ($p2 in @(Get-Printer -ErrorAction Stop)) {
                        $after += @(Get-PrintJob -PrinterName $p2.Name -ErrorAction SilentlyContinue).Count
                    }
                } catch { }
                $st = '（未知）'
                try { $st = (Get-Service -Name Spooler -ErrorAction Stop).Status } catch { }
                $out += '回读：清理后队列 ' + $after + ' 个任务，Spooler = ' + $st
                if ($after -eq 0 -and $st -eq 'Running') { $out += '结论：队列已清空、后台在跑 ✓ 卡住不动的任务（比如一个坏掉的 PDF）被清掉了，现在重新打一张试试' }
                else { $out += '结论：队列还有 ' + $after + ' 个或服务没起来 → 打开「设备和打印机」手动取消剩余任务，再点一次' }
                $out
            }
        }
        'rpcprint'     = @{ Name = '修复 0x0000011b'; Admin = $true; Danger = $true; Reboot = $false; Hint = '注册表 HKLM\SYSTEM\CurrentControlSet\Control\Print 下 RpcAuthnLevelPrivacyEnabled 设为 0'
            Run = {
                $out = @()
                $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print'
                $old = Print-RegValue $k 'RpcAuthnLevelPrivacyEnabled'
                try {
                    if (-not (Test-Path -LiteralPath $k)) { New-Item -Path $k -Force | Out-Null }
                    New-ItemProperty -LiteralPath $k -Name 'RpcAuthnLevelPrivacyEnabled' -Value 0 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
                } catch {
                    $out += '   ✗ 写注册表失败：' + $_.Exception.Message
                }
                $new = Print-RegValue $k 'RpcAuthnLevelPrivacyEnabled'
                $out += '回读：RpcAuthnLevelPrivacyEnabled ' + $old + ' → ' + $new
                if ($new -eq '0') { $out += '结论：已改成 0 ✓ 这是 Win10 21H2 之后共享打印机报「0x0000011b」的标准修法，注销或重启后生效，然后再连一次共享打印机' }
                else { $out += '结论：没写进去，通常是权限不足或被组策略/安全软件锁定' }
                $out += '注意：这项降低了打印 RPC 的隐私校验强度，只在自家局域网修共享打印时用，用完建议改回 1'
                $out
            }
        }
        'drvrestrict'  = @{ Name = '修复 0x00000bc4'; Admin = $true; Danger = $true; Reboot = $false; Hint = 'RestrictDriverInstallationToAdministrators 设为 0（允许普通用户装共享打印机驱动）'
            Run = {
                $out = @()
                $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print'
                $old = Print-RegValue $k 'RestrictDriverInstallationToAdministrators'
                try {
                    New-ItemProperty -LiteralPath $k -Name 'RestrictDriverInstallationToAdministrators' -Value 0 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
                } catch {
                    $out += '   ✗ 写注册表失败：' + $_.Exception.Message
                }
                $new = Print-RegValue $k 'RestrictDriverInstallationToAdministrators'
                $out += '回读：RestrictDriverInstallationToAdministrators ' + $old + ' → ' + $new
                if ($new -eq '0') { $out += '结论：已改成 0 ✓ 连共享打印机报「0x00000bc4 找不到打印机」时用这一项，改完再连一次' }
                else { $out += '结论：没写进去，检查权限或组策略' }
                $out += '注意：这等于放开驱动安装的权限限制，只在受控局域网里用'
                $out
            }
        }
        'sharedisc'    = @{ Name = '开启发现与共享'; Admin = $true; Danger = $true; Reboot = $false; Hint = '启用防火墙「文件和打印机共享」「网络发现」入站规则 + 启动 FDResPub/SSDPSRV/upnphost + 关闭密码保护共享'
            Run = {
                $out = @()
                $groups = @('文件和打印机共享', '网络发现')
                foreach ($gn in $groups) {
                    $before = 0
                    $after = 0
                    try {
                        $rules = @(Get-NetFirewallRule -DisplayGroup $gn -ErrorAction Stop)
                        $before = @($rules | Where-Object { ([string]$_.Enabled) -eq 'True' }).Count
                        foreach ($r in $rules) { try { if (-not $r.Enabled) { Enable-NetFirewallRule -Name $r.Name -ErrorAction Stop } } catch { } }
                        $rules2 = @(Get-NetFirewallRule -DisplayGroup $gn -ErrorAction Stop)
                        $after = @($rules2 | Where-Object { ([string]$_.Enabled) -eq 'True' }).Count
                    } catch { }
                    $out += '回读：防火墙「' + $gn + '」已启用规则 ' + $before + ' → ' + $after
                }
                foreach ($sv in @('FDResPub', 'SSDPSRV', 'upnphost')) {
                    $oldS = '（查不到）'
                    try {
                        $s = Get-Service -Name $sv -ErrorAction Stop
                        $oldS = $s.Status
                        if ($s.Status -ne 'Running') {
                            try { Set-Service -Name $sv -StartupType Automatic -ErrorAction Stop } catch { }
                            try { Start-Service -Name $sv -ErrorAction Stop } catch { }
                        }
                    } catch { }
                    $newS = '（查不到）'
                    try { $newS = (Get-Service -Name $sv -ErrorAction Stop).Status } catch { }
                    $out += '回读：' + $sv + ' = ' + $oldS + ' → ' + $newS
                }
                $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'
                $old = Print-RegValue $k 'LimitBlankPasswordUse'
                try { New-ItemProperty -LiteralPath $k -Name 'LimitBlankPasswordUse' -Value 0 -PropertyType DWord -Force -ErrorAction Stop | Out-Null } catch { }
                $new = Print-RegValue $k 'LimitBlankPasswordUse'
                $out += '回读：LimitBlankPasswordUse（密码保护共享）' + $old + ' → ' + $new
                if ($new -eq '0') { $out += '结论：网络发现和文件打印共享已打开、密码保护共享已关闭 ✓ 别人现在能看见你共享的打印机了；家庭/小办公室最常用这一步' }
                else { $out += '结论：注册表没写成，防火墙那几项可能已生效，但「密码保护共享」还是开着，共享端没密码时仍连不上' }
                $out += '注意：关掉密码保护共享意味着同网段任何人都能用你共享出来的资源，只在自家路由器后面这样干'
                $out
            }
        }
        'credclear'    = @{ Name = '清共享连接会话'; Admin = $true; Danger = $true; Reboot = $false; Hint = 'net use * /delete /y 断开所有 SMB 映射，回读剩余映射'
            Run = {
                $out = @()
                $before = 0
                try { $before = @(Get-SmbMapping -ErrorAction SilentlyContinue).Count } catch { }
                $out += '回读：当前 SMB 映射 ' + $before + ' 个'
                & net.exe use * /delete /y 2>&1 | Out-Null
                $code = $LASTEXITCODE
                Start-Sleep -Milliseconds 600
                $after = 0
                try { $after = @(Get-SmbMapping -ErrorAction SilentlyContinue).Count } catch { }
                $out += '回读：net use 返回码 = ' + $code + '，清理后映射 ' + $after + ' 个'
                if ($after -eq 0) { $out += '结论：已断开所有共享连接会话 ✓ 一直提示「需要凭据 / 密码错 / 拒绝访问」时，断掉旧会话再用正确账号连一次，多半就好了' }
                else { $out += '结论：还剩 ' + $after + ' 个映射没断（可能被占用），手动在资源管理器里断开，或用 net use \\服务器\打印机 /delete' }
                $out += '提示：已保存的账号密码在「控制面板 → 凭据管理器 → Windows 凭据」里，要换账号就从那儿删掉对应条目'
                $out
            }
        }
        'smbservice'   = @{ Name = '修复 SMB 共享服务'; Admin = $true; Danger = $false; Reboot = $false; Hint = 'LanmanServer + LanmanWorkstation 改 Automatic 并启动，回读状态'
            Run = {
                $out = @()
                foreach ($nm in @('LanmanServer', 'LanmanWorkstation')) {
                    $old = '（查不到）'
                    $new = '（查不到）'
                    $oldT = '（查不到）'
                    $newT = '（查不到）'
                    try {
                        $s = Get-Service -Name $nm -ErrorAction Stop
                        $old = $s.Status
                        $oldT = $s.StartType
                        try { Set-Service -Name $nm -StartupType Automatic -ErrorAction Stop } catch { }
                        if ($s.Status -ne 'Running') { try { Start-Service -Name $nm -ErrorAction Stop } catch { } }
                        Start-Sleep -Milliseconds 500
                        $s2 = Get-Service -Name $nm -ErrorAction Stop
                        $new = $s2.Status
                        $newT = $s2.StartType
                    } catch { }
                    $out += '回读：' + $nm + ' ' + $old + '(' + $oldT + ') → ' + $new + '(' + $newT + ')'
                }
                $srv2 = '（查不到）'
                try { $srv2 = (Get-Service -Name LanmanServer -ErrorAction Stop).Status } catch { }
                if ($srv2 -eq 'Running') { $out += '结论：SMB 共享服务已起来 ✓ Server 服务管「别人访问你」，Workstation 管「你访问别人」，两个都得是 Running' }
                else { $out += '结论：Server 服务还是没起来 → 检查「Server」服务是否被优化软件禁用，或被安全策略拦住' }
                $out
            }
        }
        'printsvcgroup' = @{ Name = '重启打印服务组'; Admin = $true; Danger = $true; Reboot = $false; Hint = '依次重启 Spooler / LanmanServer / LanmanWorkstation（共享会短暂中断），逐项回读'
            Run = {
                $out = @()
                foreach ($nm in @('Spooler', 'LanmanServer', 'LanmanWorkstation')) {
                    $old = '（查不到）'
                    try { $old = (Get-Service -Name $nm -ErrorAction Stop).Status } catch { }
                    try { Restart-Service -Name $nm -Force -ErrorAction SilentlyContinue } catch { }
                    Start-Sleep -Milliseconds 900
                    $new = '（查不到）'
                    try { $new = (Get-Service -Name $nm -ErrorAction Stop).Status } catch { }
                    $out += '回读：' + $nm + ' ' + $old + ' → ' + $new
                }
                $bad = 0
                foreach ($nm2 in @('Spooler', 'LanmanServer', 'LanmanWorkstation')) {
                    try { if ((Get-Service -Name $nm2 -ErrorAction Stop).Status -ne 'Running') { $bad++ } } catch { $bad++ }
                }
                if ($bad -eq 0) { $out += '结论：打印相关三个服务全部 Running ✓ 改完服务类设置、装完驱动后重启一遍，比单个重启更彻底' }
                else { $out += '结论：有 ' + $bad + ' 个服务没起来 → 再看上面每行回读，针对性点单项修复' }
                $out
            }
        }
    }

    $Script:PrintBtnMap = @{}
    $pi = 0
    $di = 0
    $printTip = New-Object System.Windows.Forms.ToolTip
    $printTip.AutoPopDelay = 12000
    $printTip.InitialDelay = 200
    $porder = @('printscan', 'printerlist', 'printlink', 'spoolrestart', 'spoolfix', 'smbservice', 'rpcprint', 'drvrestrict', 'sharedisc', 'queueclear', 'credclear', 'printsvcgroup')
    if ($porder.Count -ne @($Script:PrintTools.Keys).Count -or @($porder | Where-Object { -not $Script:PrintTools.Contains($_) }).Count -gt 0) { $porder = @($Script:PrintTools.Keys) }
    $printRank = @()
    foreach ($pkey0 in $porder) { if ($Script:PrintTools[$pkey0].Danger) { $printRank += 2 } else { $printRank += 0 } }
    $printPos = Get-ColorPackPos -Keys $porder -Ranks $printRank
    foreach ($pkey in $porder) {
        $pt = $Script:PrintTools[$pkey]
        $pcap = [string]$pt.Name
        if ($pt.Danger) { $pcap = $pcap + '　⚠' }
        $pb = New-Object System.Windows.Forms.Button
        $pb.Text = $pcap
        $pb.Tag = $pkey
        $pb.Dock = 'Fill'
        $pb.Margin = New-Object System.Windows.Forms.Padding(5, 4, 5, 4)
        $pb.FlatStyle = 'Flat'
        $pb.Cursor = [System.Windows.Forms.Cursors]::Hand
        $pb.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $pb.FlatAppearance.BorderSize = 1
        if ($pt.Danger) {
            $pb.BackColor = $btnDngBg
            $pb.ForeColor = $btnDngFg
            $pb.FlatAppearance.BorderColor = $btnDngBd
        } else {
            $pb.BackColor = $btnGrayBg
            $pb.ForeColor = $btnGrayFg
            $pb.FlatAppearance.BorderColor = $btnGrayBd
        }
        $printTip.SetToolTip($pb, ('实际执行：' + $pt.Hint + $(if ($pt.Admin) { '　（需要管理员）' } else { '' })))
        $pb.Add_Click({ Invoke-PrintTool ([string]$this.Tag) })
        $Script:PrintBtnMap[$pkey] = $pb
        # 全局排位规则：只读/安全在前、⚠ 红项压最后（同色连成一片）
        $pipos = [int]$printPos[$pkey]
        $printGrid.Controls.Add($pb, ($pipos % 3), [int][Math]::Floor($pipos / 3))
    }

    function Add-PrintText {
        param($Text, $Color)
        $p0 = $printOut.TextLength
        $printOut.AppendText($Text)
        if ($Color -ne $null) {
            $printOut.Select($p0, $Text.Length)
            $printOut.SelectionColor = $Color
            $printOut.SelectionLength = 0
        }
        $printOut.SelectionStart = $printOut.TextLength
        $printOut.ScrollToCaret()
        try { [IO.File]::AppendAllText($Script:PrintLogPath, $Text, (New-Object Text.UTF8Encoding($true))) } catch { }
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Invoke-PrintTool {
        param([string]$Key)
        if (-not $Script:PrintTools.Contains($Key)) { return }
        $pt = $Script:PrintTools[$Key]
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $C3 = [System.Drawing.Color]::FromArgb(74, 222, 128)
        $C4 = [System.Drawing.Color]::FromArgb(239, 107, 107)
        if ($pt.Admin -and -not $Script:IsAdmin) {
            Add-PrintText ('✗ ' + $pt.Name + '：这个动作要管理员权限。点左侧导航底部「以管理员重启」，重启后再点一次。' + "`r`n`r`n") $C4
            return
        }
        if ($pt.Danger) {
            $msg = '「' + $pt.Name + '」会直接改动系统共享/打印设置。' + [char]13 + [char]10 + [char]13 + [char]10 + '实际执行：' + $pt.Hint + [char]13 + [char]10 + [char]13 + [char]10 + '确定现在执行吗？'
            $r = [System.Windows.Forms.MessageBox]::Show($msg, '确认执行', 'YesNo', 'Warning', 'Button2')
            if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
                Add-PrintText ('· 已取消：' + $pt.Name + '（没有改任何东西）' + "`r`n`r`n") $C2
                return
            }
        }
        $pb = $Script:PrintBtnMap[$Key]
        $pcap = [string]$pb.Text
        if (-not (Enter-Busy $pb $pcap)) { return }
        Add-PrintText ('▶ ' + $pt.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        Add-PrintText ('   实际执行：' + $pt.Hint + "`r`n") $C2
        try {
            $lines = @(& $pt.Run)
            foreach ($l in $lines) { Add-PrintText ('   ' + [string]$l + "`r`n") $(if ([string]$l -match '^结论：') { $C3 } else { $null }) }
        } catch {
            Add-PrintText ('   ✗ 执行出错：' + $_.Exception.Message + "`r`n") $C4
        } finally {
            Exit-Busy $pb $pcap
        }
        Add-PrintText "`r`n"
    }

    $btnPrintCopy = New-Object System.Windows.Forms.Button
    $btnPrintCopy.Text = '复制结果'
    $btnPrintCopy.Location = New-Object System.Drawing.Point(14, 9)
    $btnPrintCopy.Size = New-Object System.Drawing.Size(104, 32)
    $btnPrintCopy.FlatStyle = 'Flat'
    $btnPrintCopy.BackColor = $accent
    $btnPrintCopy.ForeColor = [System.Drawing.Color]::White
    $btnPrintCopy.FlatAppearance.BorderColor = $accent
    $btnPrintCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnPrintCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnPrintCopy.Add_Click({
            try {
                Set-TextSafe $printOut.Text
                $btnPrintCopy.Text = '已复制'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $printFoot.Controls.Add($btnPrintCopy)

    $btnPrintClear = New-Object System.Windows.Forms.Button
    $btnPrintClear.Text = '清空输出'
    $btnPrintClear.Location = New-Object System.Drawing.Point(124, 9)
    $btnPrintClear.Size = New-Object System.Drawing.Size(96, 32)
    $btnPrintClear.FlatStyle = 'Flat'
    $btnPrintClear.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnPrintClear.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnPrintClear.FlatAppearance.BorderSize = 0
    $btnPrintClear.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnPrintClear.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnPrintClear.Add_Click({
            $printOut.Clear()
            Show-PrintIntro
        })
    $printFoot.Controls.Add($btnPrintClear)

    $btnPrintSave = New-Object System.Windows.Forms.Button
    $btnPrintSave.Text = '导出结果'
    $btnPrintSave.Location = New-Object System.Drawing.Point(226, 9)
    $btnPrintSave.Size = New-Object System.Drawing.Size(96, 32)
    $btnPrintSave.FlatStyle = 'Flat'
    $btnPrintSave.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnPrintSave.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnPrintSave.FlatAppearance.BorderSize = 0
    $btnPrintSave.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnPrintSave.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnPrintSave.Add_Click({
            try {
                $dlg = New-Object System.Windows.Forms.SaveFileDialog
                $dlg.Filter = '文本文件 (*.txt)|*.txt'
                $dlg.FileName = ('共享打印修复_' + (Get-Date).ToString('yyyyMMdd_HHmm') + '.txt')
                if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                    [IO.File]::WriteAllText($dlg.FileName, $printOut.Text, (New-Object Text.UTF8Encoding($true)))
                    $btnPrintSave.Text = '已导出'
                }
            } catch {
                [System.Windows.Forms.MessageBox]::Show('导出失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $printFoot.Controls.Add($btnPrintSave)

    $btnPrintBack = New-Object System.Windows.Forms.Button
    $btnPrintBack.Text = '返回体检列表'
    $btnPrintBack.Location = New-Object System.Drawing.Point(328, 9)
    $btnPrintBack.Size = New-Object System.Drawing.Size(110, 32)
    $btnPrintBack.FlatStyle = 'Flat'
    $btnPrintBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnPrintBack.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnPrintBack.FlatAppearance.BorderSize = 0
    $btnPrintBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnPrintBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnPrintBack.Add_Click({ Show-MainView })
    $printFoot.Controls.Add($btnPrintBack)

    $lblPrintLog = New-Object System.Windows.Forms.Label
    $lblPrintLog.Text = '执行记录同时写入「LiveDoctor-共享打印修复日志.txt」（在系统临时目录）'
    $lblPrintLog.Location = New-Object System.Drawing.Point(452, 17)
    $lblPrintLog.AutoSize = $true
    $lblPrintLog.ForeColor = [System.Drawing.Color]::FromArgb(107, 115, 130)
    $lblPrintLog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $printFoot.Controls.Add($lblPrintLog)

    function Show-PrintIntro {
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        Add-PrintText ('共享打印修复：12 个按钮，3 个是只读体检、9 个是真执行，点完立刻改系统并回读状态。' + "`r`n`r`n") $C1
        Add-PrintText ('  第 1 行（只读体检）　共享打印体检 / 列出打印机与共享 / 测打印服务器连通' + "`r`n") $C2
        Add-PrintText ('  第 2 行（后台与服务）　重启打印后台 / 修复后台启动项 / 修复 SMB 共享服务' + "`r`n") $C2
        Add-PrintText ('  第 3 行（报错码）　　　修复 0x0000011b ⚠ / 修复 0x00000bc4 ⚠ / 开启发现与共享 ⚠' + "`r`n") $C2
        Add-PrintText ('  第 4 行（会中断共享）　清空卡住的队列 ⚠ / 清共享连接会话 ⚠ / 重启打印服务组 ⚠' + "`r`n`r`n") $C2
        Add-PrintText ('  · 标 ⚠ 的会先弹框确认（会改注册表、断共享会话或放开共享权限）。' + "`r`n") $C2
        Add-PrintText ('  · 共享打印要两台机器都对：插打印机那台是「共享端」，要共享出去、开共享服务、放通防火墙；' + "`r`n") $C2
        Add-PrintText ('    连打印机那台是「使用端」，要连得上 445、有权限装驱动。哪台出问题就在哪台跑这页。' + "`r`n") $C2
        Add-PrintText ('  · 建议顺序：先点「共享打印体检」看结论 → 按结论里的问题点对应修复 → 再点一次体检复核。' + "`r`n`r`n") $C2
    }

    function Show-PrintView {
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        $panelPrint.Visible = $true
        $panelPrint.BringToFront()
        Set-NavActive $btnPrintFix
        if ($printOut.TextLength -eq 0) { Show-PrintIntro }
        $printOut.SelectionStart = 0
        $printOut.ScrollToCaret()
    }

    # ===== 系统修复（v1.11.5）：能开机状态下能用软件修的常见毛病。先体检，再对着病根点修复 =====
    $panelRepair = New-Object System.Windows.Forms.Panel
    $panelRepair.Dock = 'Fill'
    $panelRepair.BackColor = $bgColor
    $panelRepair.Visible = $false
    $form.Controls.Add($panelRepair)
    $form.Controls.SetChildIndex($panelRepair, 0)

    $repTop = New-Object System.Windows.Forms.Panel
    $repTop.Dock = 'Top'
    $repTop.Height = 80
    $repTop.BackColor = $cardColor
    $panelRepair.Controls.Add($repTop)

    $repTitle = New-Object System.Windows.Forms.Label
    $repTitle.Text = '系统修复　·　先体检一遍，再对着病灶点修复'
    $repTitle.Location = New-Object System.Drawing.Point(16, 8)
    $repTitle.AutoSize = $true
    $repTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $repTitle.ForeColor = [System.Drawing.Color]::FromArgb(236, 239, 245)
    $repTop.Controls.Add($repTitle)

    $repSub = New-Object System.Windows.Forms.Label
    $repSub.Text = '蓝屏、系统文件丢失、更新装不上、网页打不开、主页被篡改、弹窗频繁——能在开机状态下修的，都在这页'
    $repSub.Location = New-Object System.Drawing.Point(17, 36)
    $repSub.AutoSize = $true
    $repSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $repSub.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $repTop.Controls.Add($repSub)

    $repAdminTip = New-Object System.Windows.Forms.Label
    if ($Script:IsAdmin) {
        $repAdminTip.Text = '当前：管理员权限 ✓ 修复动作都能执行'
        $repAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
    } else {
        $repAdminTip.Text = '当前：普通权限 ✗ 修复动作跑不了，先点左下「以管理员重启」'
        $repAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
    }
    $repAdminTip.Location = New-Object System.Drawing.Point(17, 58)
    $repAdminTip.AutoSize = $true
    $repAdminTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $repTop.Controls.Add($repAdminTip)

    $repGrid = New-Object System.Windows.Forms.TableLayoutPanel
    $repGrid.Dock = 'Top'
    $repGrid.Height = 320
    $repGrid.BackColor = $bgColor
    $repGrid.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 6)
    $repGrid.ColumnCount = 3
    $repGrid.RowCount = 6
    $repGrid.CellBorderStyle = 'None'
    for ($ci = 0; $ci -lt 3; $ci++) { $repGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 33.3))) | Out-Null }
    for ($ri = 0; $ri -lt 6; $ri++) { $repGrid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 16.66))) | Out-Null }
    $panelRepair.Controls.Add($repGrid)

    $repOut = New-Object System.Windows.Forms.RichTextBox
    $repOut.Dock = 'Fill'
    $repOut.ReadOnly = $true
    $repOut.BorderStyle = 'None'
    $repOut.BackColor = $cardColor
    $repOut.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $repOut.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $repOut.WordWrap = $true
    $repOut.HideSelection = $false
    $repOut.ScrollBars = 'Vertical'
    $repOut.DetectUrls = $false
    $panelRepair.Controls.Add($repOut)
    $panelRepair.Controls.SetChildIndex($repOut, 0)

    $repFoot = New-Object System.Windows.Forms.Panel
    $repFoot.Dock = 'Bottom'
    $repFoot.Height = 50
    $repFoot.BackColor = $cardColor
    $panelRepair.Controls.Add($repFoot)
    $panelRepair.Controls.SetChildIndex($repTop, $panelRepair.Controls.Count - 1)

    $Script:RepairLogPath = Join-Path $env:TEMP 'CNTR-系统修复日志.txt'

    # ---- 9 项体检：返回每项的结论行，单项按钮和「一键体检」用同一套判断 ----
    function Repair-Diag {
        $R = @()

        # 1 系统文件完整性
        $need = @('System32\kernel32.dll', 'System32\ntdll.dll', 'System32\advapi32.dll', 'System32\user32.dll', 'System32\gdi32.dll', 'System32\shell32.dll', 'System32\rpcss.dll', 'System32\services.exe', 'System32\lsass.exe', 'System32\winlogon.exe', 'System32\csrss.exe', 'System32\win32k.sys', 'System32\drivers\ntfs.sys', 'System32\drivers\tcpip.sys', 'System32\drivers\ndis.sys', 'System32\drivers\disk.sys', 'System32\drivers\afd.sys', 'System32\drivers\http.sys', 'System32\drivers\kbdclass.sys')
        $miss = @()
        foreach ($f in $need) {
            if (-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot $f))) { $miss += (Split-Path $f -Leaf) }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'explorer.exe'))) { $miss += 'explorer.exe' }
        $L = @()
        $L += ('回读：检查了 ' + ($need.Count + 1) + ' 个关键文件，缺 ' + $miss.Count + ' 个')
        if ($miss.Count -gt 0) {
            $L += ('回读：缺的是 ' + ($miss -join '、'))
            $L += '结论：缺关键系统文件会出现「程序打不开 / 开机报错 / 蓝屏」，先点「修系统文件 sfc」跑一遍'
            $R += [pscustomobject]@{ Key = 'files'; Name = '系统文件完整性'; Status = 'FAIL'; Lines = $L }
        } else {
            $L += '结论：系统文件层面没缺东西 ✓ 程序打不开的事，问题不在文件完整性'
            $R += [pscustomobject]@{ Key = 'files'; Name = '系统文件完整性'; Status = 'OK'; Lines = $L }
        }

        # 2 蓝屏与崩溃记录
        $dmpDir = Join-Path $env:SystemRoot 'Minidump'
        $dmps = @()
        if (Test-Path -LiteralPath $dmpDir) { $dmps = @(Get-ChildItem -LiteralPath $dmpDir -Filter '*.dmp' -ErrorAction SilentlyContinue | Sort-Object -Property LastWriteTime -Descending) }
        $bcs = @(Get-BugCheckEvents)
        $recent = @($bcs | Where-Object { $_.Time -ne $null -and ((Get-Date) - $_.Time).TotalDays -le 30 })
        $L = @()
        $L += ('回读：小内存转储 ' + $dmps.Count + ' 个，30 天内蓝屏事件 ' + $recent.Count + ' 次')
        if ($bcs.Count -gt 0) {
            $L += ('回读：最近一次蓝屏 ' + $bcs[0].Time.ToString('yyyy-MM-dd HH:mm') + '，代码 ' + $bcs[0].Code + '　' + (Get-BugCheckName $bcs[0].Code))
        } else {
            $L += '回读：系统日志里没有 BugCheck 记录'
        }
        if ($recent.Count -gt 0 -or @($dmps | Where-Object { ((Get-Date) - $_.LastWriteTime).TotalDays -le 30 }).Count -gt 0) {
            $L += '结论：近期有蓝屏/崩溃记录 → 先点「关蓝屏自动重启」，下次能停住看到错误码，再按码查驱动或硬件'
            $R += [pscustomobject]@{ Key = 'bsod'; Name = '蓝屏与崩溃记录'; Status = 'WARN'; Lines = $L }
        } else {
            $L += '结论：最近 30 天没蓝屏也没新转储 ✓ 蓝屏多半是驱动或硬件，软件这侧只能留证据'
            $R += [pscustomobject]@{ Key = 'bsod'; Name = '蓝屏与崩溃记录'; Status = 'OK'; Lines = $L }
        }

        # 3 核心系统服务
        $L = @()
        $svcOff = @()
        $svcDis = @()
        foreach ($n in @('RpcSs', 'Winmgmt', 'EventLog', 'Schedule', 'CryptSvc', 'Dnscache')) {
            $stv = '（读不到）'
            $typ = ''
            try { $s = Get-Service -Name $n -ErrorAction Stop; $stv = $s.Status.ToString(); $typ = [string]$s.StartType } catch { }
            if ($typ -eq 'Disabled') { $svcDis += $n }
            elseif ($stv -ne 'Running') { $svcOff += ($n + '(' + $stv + '，' + $(if ($typ) { $typ } else { '未知' }) + ')') }
        }
        $bitsTxt = ''
        try { $bitsTxt = '（BITS 当前 ' + (Get-Service -Name 'BITS' -ErrorAction Stop).Status + '，手动触发型，停了不算故障）' } catch { }
        $L += ('回读：6 个核心服务，被禁用 ' + $svcDis.Count + ' 个，没在跑 ' + $svcOff.Count + ' 个' + $bitsTxt)
        if ($svcDis.Count -gt 0 -or $svcOff.Count -gt 0) {
            if ($svcDis.Count -gt 0) { $L += ('回读：被禁用的 → ' + ($svcDis -join '、')) }
            if ($svcOff.Count -gt 0) { $L += ('回读：没在跑的 → ' + ($svcOff -join '、')) }
            $L += '结论：RPC/WMI/事件日志这些停了会连带「程序报错、设置打不开、更新失败」→ 点「启用核心服务」'
            $R += [pscustomobject]@{ Key = 'svc'; Name = '核心系统服务'; Status = 'FAIL'; Lines = $L }
        } else {
            $L += '结论：核心服务都在运行 ✓'
            $R += [pscustomobject]@{ Key = 'svc'; Name = '核心系统服务'; Status = 'OK'; Lines = $L }
        }

        # 4 Windows 更新组件
        $L = @()
        $wuDis = @()
        $wuOff = @()
        foreach ($n in @('wuauserv', 'bits')) {
            $typ = ''
            $stv = '（读不到）'
            try { $s = Get-Service -Name $n -ErrorAction Stop; $typ = [string]$s.StartType; $stv = $s.Status.ToString() } catch { }
            if ($typ -eq 'Disabled') { $wuDis += $n }
            elseif ($stv -ne 'Running') { $wuOff += ($n + '(' + $typ + ')') }
        }
        $sdGB = 0
        $sdDir = Join-Path $env:SystemRoot 'SoftwareDistribution'
        if (Test-Path -LiteralPath $sdDir) {
            try {
                $sz = (Get-ChildItem -LiteralPath $sdDir -Recurse -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
                if ($sz) { $sdGB = [math]::Round($sz / 1GB, 2) }
            } catch { }
        }
        $L += ('回读：更新服务被禁用 ' + $wuDis.Count + ' 个，手动型未启动 ' + $wuOff.Count + ' 个，缓存目录 ' + $sdGB + ' GB')
        if ($wuDis.Count -gt 0) {
            $L += ('回读：被禁用的 → ' + ($wuDis -join '、'))
            $L += '结论：更新服务被禁用，补丁和驱动都装不进来，报「更新失败 / 0x8024」→ 点「重置更新组件」'
            $R += [pscustomobject]@{ Key = 'update'; Name = 'Windows 更新组件'; Status = 'FAIL'; Lines = $L }
        } elseif ($sdGB -ge 8) {
            $L += '结论：服务正常，但缓存堆到 8 GB 以上，检查更新会变慢 → 可以点「重置更新组件」清一遍缓存'
            $R += [pscustomobject]@{ Key = 'update'; Name = 'Windows 更新组件'; Status = 'WARN'; Lines = $L }
        } else {
            $L += '结论：更新组件正常 ✓ 服务是手动启动型，没在跑是常态，打开「更新」会自动拉起来'
            $R += [pscustomobject]@{ Key = 'update'; Name = 'Windows 更新组件'; Status = 'OK'; Lines = $L }
        }

        # 5 网络协议栈与代理
        $L = @()
        $netDis = @()
        $netOff = @()
        foreach ($n in @('Dhcp', 'Dnscache', 'NlaSvc', 'Netman')) {
            $typ = ''
            $stv = '（读不到）'
            try { $s = Get-Service -Name $n -ErrorAction Stop; $typ = [string]$s.StartType; $stv = $s.Status.ToString() } catch { }
            if ($typ -eq 'Disabled') { $netDis += $n }
            elseif ($stv -ne 'Running') { $netOff += ($n + '(' + $typ + ')') }
        }
        $proxyOn = 0
        $proxySrv = ''
        try {
            $ie = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
            if ($ie.ProxyEnable -eq 1) { $proxyOn = 1; $proxySrv = [string]$ie.ProxyServer }
        } catch { }
        $wsp = 0
        try {
            $cat = Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\WinSock2\Parameters\Protocol_Catalog9\Catalog_Entries' -ErrorAction SilentlyContinue
            $wsp = @($cat).Count
        } catch { }
        $L += ('回读：网络服务被禁用 ' + $netDis.Count + ' 个、手动型未启动 ' + $netOff.Count + ' 个；系统代理 ' + $(if ($proxyOn -eq 1) { '开着（' + $proxySrv + '）' } else { '没开' }) + '；Winsock 目录项 ' + $wsp + ' 条')
        if ($netDis.Count -gt 0) {
            $L += ('回读：被禁用的 → ' + ($netDis -join '、'))
            $L += '结论：症状是「网络图标感叹号 / WiFi 连上打不开网页 / 拿不到 IP」→ 到「诊断修复 → 网络修复工具」点「重置 Winsock」「重置 TCP/IP」，重启后生效'
            $R += [pscustomobject]@{ Key = 'net'; Name = '网络协议栈与服务'; Status = 'FAIL'; Lines = $L }
        } elseif ($proxyOn -eq 1) {
            $L += '结论：服务都正常，但系统代理开着 —— 浏览器打不开、QQ 能发消息就是这个 → 关掉代理再试'
            $R += [pscustomobject]@{ Key = 'net'; Name = '网络协议栈与服务'; Status = 'WARN'; Lines = $L }
        } elseif ($netOff.Count -gt 0) {
            $L += ('回读：没在跑的 → ' + ($netOff -join '、'))
            $L += '结论：不是被禁用，是手动启动型没拉起来；先上网试一次，能上就不用管，上不了再到「诊断修复 → 网络修复工具」点「重置 Winsock」「重置 TCP/IP」'
            $R += [pscustomobject]@{ Key = 'net'; Name = '网络协议栈与服务'; Status = 'WARN'; Lines = $L }
        } else {
            $L += '结论：协议栈和服务这一层没问题 ✓ 还连不上就往网线、路由器和 DNS 方向查'
            $R += [pscustomobject]@{ Key = 'net'; Name = '网络协议栈与服务'; Status = 'OK'; Lines = $L }
        }

        # 6 主页与浏览器劫持
        $L = @()
        $hij = @()
        foreach ($kv in @(@('HKCU:\Software\Microsoft\Internet Explorer\Main', 'Start Page'), @('HKLM:\SOFTWARE\Microsoft\Internet Explorer\Main', 'Start Page'))) {
            try {
                $v = [string](Get-ItemPropertyValue -Path $kv[0] -Name $kv[1] -ErrorAction Stop)
                if ($v -and $v -notmatch 'about:blank|microsoft\.com|bing\.com|msn\.com|baidu\.com|so\.com|google\.com|127\.0\.0\.1|localhost') { $hij += ('IE 主页被设成 ' + $v) }
            } catch { }
        }
        try {
            $wlShell = [string](Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -Name 'Shell' -ErrorAction Stop)
            if ($wlShell -and $wlShell.Trim().ToLowerInvariant() -ne 'explorer.exe') { $hij += ('登录 Shell 被改成 ' + $wlShell) }
        } catch { }
        $ifeoN = 0
        try {
            foreach ($k in @(Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options' -ErrorAction SilentlyContinue)) {
                try { $dbg = Get-ItemPropertyValue -Path $k.PSPath -Name 'Debugger' -ErrorAction Stop; if ($dbg) { $ifeoN++; $hij += ('IFEO 劫持：' + $k.PSChildName + ' → ' + $dbg) } } catch { }
            }
        } catch { }
        $L += ('回读：IE 主页 / 登录 Shell 检查过，IFEO 带 Debugger 的项 ' + $ifeoN + ' 个')
        if ($hij.Count -gt 0) {
            $L += ('回读：命中 ' + $hij.Count + ' 处 → ' + ($hij -join '；'))
            $L += '结论：这是典型的「主页被篡改」，浏览器一开就跳广告站 → 点「恢复主页与登录项」，原值会先备份'
            $R += [pscustomobject]@{ Key = 'hijack'; Name = '主页与浏览器劫持'; Status = 'FAIL'; Lines = $L }
        } else {
            $L += '结论：主页、登录 Shell、IFEO 都干净 ✓'
            $R += [pscustomobject]@{ Key = 'hijack'; Name = '主页与浏览器劫持'; Status = 'OK'; Lines = $L }
        }

        # 7 快捷方式被塞网址
        $L = @()
        $lnkBad = @()
        try {
            $wsh = New-Object -ComObject WScript.Shell
            foreach ($d in @((Join-Path ([Environment]::GetFolderPath('Desktop')) ''), (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'))) {
                if (-not (Test-Path -LiteralPath $d)) { continue }
                foreach ($lnkFile in @(Get-ChildItem -LiteralPath $d -Filter '*.lnk' -Force -ErrorAction SilentlyContinue)) {
                    try {
                        $sc = $wsh.CreateShortcut($lnkFile.FullName)
                        if ([string]$sc.Arguments -match 'http[s]?://') { $lnkBad += ($lnkFile.BaseName + ' → ' + [string]$sc.Arguments) }
                    } catch { }
                }
            }
        } catch { }
        $L += ('回读：桌面 + 任务栏快捷方式里，参数被塞网址的 ' + $lnkBad.Count + ' 个')
        if ($lnkBad.Count -gt 0) {
            $L += ('回读：' + (($lnkBad | Select-Object -First 4) -join '；'))
            $L += '结论：双击这些图标会先打开一个广告页再进软件 → 点「清快捷方式网址」，只清参数不删快捷方式'
            $R += [pscustomobject]@{ Key = 'lnk'; Name = '快捷方式被塞网址'; Status = 'FAIL'; Lines = $L }
        } else {
            $L += '结论：快捷方式参数干净 ✓'
            $R += [pscustomobject]@{ Key = 'lnk'; Name = '快捷方式被塞网址'; Status = 'OK'; Lines = $L }
        }

        # 8 弹窗与广告来源
        $L = @()
        $pop = @()
        foreach ($hive in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run')) {
            try {
                $it = Get-ItemProperty -Path $hive -ErrorAction Stop
                foreach ($pp in @($it.PSObject.Properties)) {
                    if ($pp.Name -like 'PS*') { continue }
                    $val = [string]$pp.Value
                    if ($val -match 'Temp\\|AppData\\Roaming\\.*(update|helper|ads|popup|assist|speed|booster)|http[s]?://') { $pop += ($pp.Name + ' → ' + $val) }
                }
            } catch { }
        }
        $taskBad = @()
        $taskSoft = @()
        try {
            foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
                if ([string]$t.TaskPath -like '\Microsoft\*') { continue }
                $exe = ''
                try { $exe = [string]$t.Actions[0].Execute } catch { }
                if (-not $exe) { continue }
                # Temp / 公共目录里跑任务 = 明显不对劲；用户目录下的多半是网盘、输入法的自动升级，只列出不动手
                if ($exe -match '\\Temp\\|\\Users\\Public\\|\\ProgramData\\Temp') { $taskBad += ($t.TaskName + ' → ' + $exe) }
                elseif ($exe -match '\\AppData\\') { $taskSoft += ($t.TaskName + ' → ' + $exe) }
            }
        } catch { }
        $hostsBad = @()
        $hostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
        if (Test-Path -LiteralPath $hostsPath) {
            try {
                foreach ($hLine in @(Get-Content -LiteralPath $hostsPath -ErrorAction Stop)) {
                    if ($hLine -match '^\s*#' -or $hLine -notmatch '\S') { continue }
                    if ($hLine -match '127\.0\.0\.1|localhost|::1') { continue }
                    $hostsBad += $hLine.Trim()
                }
            } catch { }
        }
        $L += ('回读：hosts 外挂条目 ' + $hostsBad.Count + ' 条；Temp/公共目录计划任务 ' + $taskBad.Count + ' 个；用户目录计划任务 ' + $taskSoft.Count + ' 个；可疑启动项 ' + $pop.Count + ' 条')
        if ($hostsBad.Count -gt 0 -or $taskBad.Count -gt 0) {
            if ($hostsBad.Count -gt 0) { $L += ('回读：hosts 被写进 ' + $hostsBad.Count + ' 条 → ' + (($hostsBad | Select-Object -First 3) -join '；')) }
            if ($taskBad.Count -gt 0) { $L += ('回读：Temp/公共目录任务 → ' + (($taskBad | Select-Object -First 3) -join '、')) }
            $L += '结论：这类东西就是「右下角隔一阵弹个窗」的常见来路 → 点「清 hosts 与可疑计划任务」，只动 Temp 与公共目录里的任务，用户目录里的只记录不停用'
            $R += [pscustomobject]@{ Key = 'popup'; Name = '弹窗与广告来源'; Status = 'FAIL'; Lines = $L }
        } elseif ($pop.Count -gt 0 -or $taskSoft.Count -gt 0) {
            if ($pop.Count -gt 0) { $L += ('回读：启动项里形迹可疑的 → ' + ($pop -join '；')) }
            if ($taskSoft.Count -gt 0) { $L += ('回读：用户目录下的计划任务 → ' + (($taskSoft | Select-Object -First 3) -join '、') + '（多半是网盘/输入法自带的升级任务，看着像自己装的就不用管）') }
            $L += '结论：还没到确认是广告的程度，先观察；确认是它就按名称去「任务管理器-启动应用」里禁用'
            $R += [pscustomobject]@{ Key = 'popup'; Name = '弹窗与广告来源'; Status = 'WARN'; Lines = $L }
        } else {
            $L += '结论：hosts、计划任务、启动项都没查到推广痕迹 ✓'
            $R += [pscustomobject]@{ Key = 'popup'; Name = '弹窗与广告来源'; Status = 'OK'; Lines = $L }
        }

        # 9 磁盘与文件系统
        $L = @()
        $volBad = $false
        $volTxt = ''
        try {
            $v = Get-Volume -DriveLetter C -ErrorAction Stop
            $volTxt = ('C 盘 ' + $v.FileSystemType + '，健康状态 ' + $v.HealthStatus)
            if ([string]$v.HealthStatus -ne 'Healthy') { $volBad = $true }
        } catch { $volTxt = '读不到卷健康状态' }
        $dirtyTxt = ''
        try {
            $dirty = (& (Join-Path $env:SystemRoot 'System32\fsutil.exe') dirty query C:) 2>$null | Out-String
            if ($dirty -match 'is Dirty|是脏的') { $dirtyTxt = 'C 盘被标记为「脏」'; $volBad = $true }
            elseif ($dirty -match 'NOT Dirty|不是脏的') { $dirtyTxt = 'C 盘没有脏标记' }
            else { $dirtyTxt = '磁盘检查标记读取失败（多半要管理员）' }
        } catch { $dirtyTxt = '磁盘检查标记读取失败' }
        $L += ('回读：' + $volTxt + '；' + $dirtyTxt)
        if ($volBad) {
            $L += '结论：文件系统有问题会出现「文件莫名损坏、系统文件丢失、开机先扫盘」→ 点「排队 chkdsk」，重启时检查'
            $R += [pscustomobject]@{ Key = 'disk'; Name = '磁盘与文件系统'; Status = 'FAIL'; Lines = $L }
        } else {
            $L += '结论：磁盘与文件系统正常 ✓'
            $R += [pscustomobject]@{ Key = 'disk'; Name = '磁盘与文件系统'; Status = 'OK'; Lines = $L }
        }

        return $R
    }

    # ---- 修复动作的脚本块 ----
    $Script:RepairFix = [ordered]@{
        'fixsfc'      = @{ Name = '修系统文件 sfc'; Admin = $true; Danger = $true; Hint = '跑 sfc /scannow（5-20 分钟），从组件存储把损坏的系统文件换回原版，跑完摘 CBS.log 的结论'
            Run = {
                $out = @()
                $cbs = Join-Path $env:SystemRoot 'Logs\CBS\CBS.log'
                $out += '开始：sfc /scannow 已启动，通常 5-20 分钟，期间别关窗口'
                $out += '提示：进度条卡在 30% 左右是正常的，它在逐个校验组件'
                try {
                    $p1 = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\sfc.exe') -ArgumentList '/scannow' -Wait -PassThru -WindowStyle Hidden
                    $out += ('回读：sfc 退出码 ' + $p1.ExitCode + '（0 = 没发现问题或已修好；其他码见下面日志摘要）')
                } catch {
                    $out += ('✗ sfc 启动失败：' + $_.Exception.Message)
                }
                if (Test-Path -LiteralPath $cbs) {
                    try {
                        $fs = New-Object IO.FileStream($cbs, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                        $len = $fs.Length
                        $take = [Math]::Min(120000, $len)
                        [void]$fs.Seek(-$take, [IO.SeekOrigin]::End)
                        $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
                        $tail = $sr.ReadToEnd()
                        $sr.Close(); $fs.Close()
                        $hit = @($tail -split "`r?`n" | Where-Object { $_ -match '修复|损坏|无法修复|repair|corrupt' })
                        if ($hit.Count -gt 0) {
                            $out += '日志摘要（CBS.log 末尾）：'
                            foreach ($h in @($hit | Select-Object -Last 6)) { $out += ('   ' + $h.Trim()) }
                        } else {
                            $out += '日志里没有出现修复 / 损坏记录 → 文件本身是好的，问题在别处'
                        }
                    } catch { $out += ('读 CBS.log 失败：' + $_.Exception.Message) }
                }
                $out += '结论：跑完这一步重启一次，再回来看「系统文件完整性」是否转成正常'
                $out
            }
        }
        'fixsvc'      = @{ Name = '启用核心服务'; Admin = $true; Danger = $false; Hint = '把 6 个核心服务设为自动并逐个启动，逐项回读状态（BITS 属手动型，不动它）'
            Run = {
                $out = @()
                $list = @('RpcSs', 'Winmgmt', 'EventLog', 'Schedule', 'CryptSvc', 'Dnscache')
                foreach ($n in $list) {
                    $old = '（查不到）'
                    try {
                        $s = Get-Service -Name $n -ErrorAction Stop
                        $old = $s.Status.ToString()
                        try { Set-Service -Name $n -StartupType Automatic -ErrorAction Stop } catch { }
                        if ($s.Status -ne 'Running') { try { Start-Service -Name $n -ErrorAction Stop } catch { } }
                        Start-Sleep -Milliseconds 400
                        $new = (Get-Service -Name $n -ErrorAction Stop).Status.ToString()
                    } catch { $new = '（失败）' }
                    $out += ('回读：' + $n + ' ' + $old + ' → ' + $new)
                }
                $bad = 0
                foreach ($n in $list) {
                    try { if ((Get-Service -Name $n -ErrorAction Stop).Status -ne 'Running') { $bad++ } } catch { $bad++ }
                }
                try { $out += ('留手：BITS 当前 ' + (Get-Service -Name 'BITS' -ErrorAction Stop).Status + '，手动触发型，没动它') } catch { }
                if ($bad -eq 0) { $out += '结论：六个核心服务全部 Running ✓' }
                else { $out += ('结论：还有 ' + $bad + ' 个没起来 → 多半被系统策略或优化软件锁住了，看上面哪一行没变绿') }
                $out
            }
        }
        'fixlnk'      = @{ Name = '清快捷方式网址'; Admin = $false; Danger = $false; Hint = '把桌面与任务栏快捷方式参数里的网址清空并保存，快捷方式本身保留'
            Run = {
                $out = @()
                $wsh = New-Object -ComObject WScript.Shell
                $n = 0
                foreach ($d in @((Join-Path ([Environment]::GetFolderPath('Desktop')) ''), (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'))) {
                    if (-not (Test-Path -LiteralPath $d)) { continue }
                    foreach ($l in @(Get-ChildItem -LiteralPath $d -Filter '*.lnk' -Force -ErrorAction SilentlyContinue)) {
                        try {
                            $sc = $wsh.CreateShortcut($l.FullName)
                            if ([string]$sc.Arguments -match 'http[s]?://') { $sc.Arguments = ''; $sc.Save(); $n++; $out += ('已清参数：' + $l.BaseName) }
                        } catch { }
                    }
                }
                $out += ('回读：共清理 ' + $n + ' 个快捷方式')
                if ($n -eq 0) { $out += '结论：没有需要清的，快捷方式本来就是干净的' } else { $out += '结论：清完了 ✓ 再双击图标就是直接进软件，不再先弹广告页' }
                $out
            }
        }
        'fixupdate'   = @{ Name = '重置更新组件'; Admin = $true; Danger = $true; Hint = '停更新服务 → SoftwareDistribution 与 catroot2 改名备份（不删）→ 重启服务'
            Run = {
                $out = @()
                $svc = @('wuauserv', 'bits', 'cryptsvc')
                foreach ($n in $svc) { try { Stop-Service -Name $n -Force -ErrorAction SilentlyContinue } catch { } }
                $stamp = (Get-Date).ToString('yyyyMMdd_HHmmss')
                foreach ($p1 in @((Join-Path $env:SystemRoot 'SoftwareDistribution'), (Join-Path $env:SystemRoot 'System32\catroot2'))) {
                    if (-not (Test-Path -LiteralPath $p1)) { continue }
                    try {
                        Rename-Item -LiteralPath $p1 -NewName ((Split-Path $p1 -Leaf) + '.old_' + $stamp) -Force -ErrorAction Stop
                        $out += ('回读：已改名备份 ' + (Split-Path $p1 -Leaf) + '.old_' + $stamp)
                    } catch { $out += ('✗ 改名失败 ' + (Split-Path $p1 -Leaf) + '：' + $_.Exception.Message) }
                }
                foreach ($n in $svc) {
                    try { Set-Service -Name $n -StartupType Automatic -ErrorAction SilentlyContinue; Start-Service -Name $n -ErrorAction Stop; $out += ('回读：' + $n + ' 已启动') } catch { $out += ('✗ ' + $n + ' 没起来：' + $_.Exception.Message) }
                }
                $out += '结论：更新组件已重建 ✓ 打开「设置-系统-Windows 更新」重新检查一次'
                $out += '想彻底清干净，确认没问题后可以把 SoftwareDistribution.old_* 删掉'
                $out
            }
        }
        'fixhijack'   = @{ Name = '恢复主页与登录项'; Admin = $true; Danger = $true; Hint = '先把原值写进备份文件，再把 IE 主页改回 about:blank、Shell 改回 explorer.exe、解除 IFEO'
            Run = {
                $out = @()
                $bk = Join-Path $env:TEMP ('cntr_hijack_backup_' + (Get-Date).ToString('yyyyMMdd_HHmmss') + '.txt')
                $lines = @()
                $out += ('备份文件：' + $bk)
                foreach ($mk in @('HKCU:\Software\Microsoft\Internet Explorer\Main', 'HKLM:\SOFTWARE\Microsoft\Internet Explorer\Main')) {
                    if (-not (Test-Path -LiteralPath $mk)) { continue }
                    try {
                        $old = [string](Get-ItemPropertyValue -Path $mk -Name 'Start Page' -ErrorAction SilentlyContinue)
                        if ($old) {
                            $lines += ($mk + ' Start Page = ' + $old)
                            Set-ItemProperty -Path $mk -Name 'Start Page' -Value 'about:blank' -ErrorAction Stop
                            $out += ('回读：' + $mk + ' 原值 ' + $old + ' → about:blank')
                        }
                    } catch { $out += ('✗ 改主页失败 ' + $mk + '：' + $_.Exception.Message) }
                }
                $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
                try {
                    $os1 = [string](Get-ItemPropertyValue -Path $wl -Name 'Shell' -ErrorAction SilentlyContinue)
                    if ($os1 -and $os1.Trim().ToLowerInvariant() -ne 'explorer.exe') {
                        $lines += ('Shell = ' + $os1)
                        Set-ItemProperty -Path $wl -Name 'Shell' -Value 'explorer.exe' -ErrorAction Stop
                        $out += ('回读：登录 Shell 原值 ' + $os1 + ' → explorer.exe')
                    } else { $out += '回读：登录 Shell 本来就是 explorer.exe' }
                } catch { $out += ('✗ 恢复 Shell 失败：' + $_.Exception.Message) }
                $n = 0
                try {
                    foreach ($k in @(Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options' -ErrorAction SilentlyContinue)) {
                        try {
                            $dbg = [string](Get-ItemPropertyValue -Path $k.PSPath -Name 'Debugger' -ErrorAction Stop)
                            if ($dbg) { $lines += ($k.PSChildName + ' = ' + $dbg); Remove-ItemProperty -Path $k.PSPath -Name 'Debugger' -ErrorAction Stop; $n++; $out += ('回读：已解除 IFEO 劫持 ' + $k.PSChildName) }
                        } catch { }
                    }
                } catch { }
                if ($n -eq 0) { $out += '回读：没有 IFEO 劫持项' }
                if ($lines.Count -gt 0) {
                    try { [IO.File]::WriteAllLines($bk, $lines, (New-Object Text.UTF8Encoding($false))); $out += '回读：原值已写入备份，改坏了照备份改回来' } catch { }
                }
                $out += '结论：主页与登录项已恢复 ✓ 浏览器重开一次才认新主页'
                $out
            }
        }
        'fixpopup'    = @{ Name = '清 hosts 与可疑计划任务'; Admin = $true; Danger = $true; Hint = '清掉 hosts 里被写入的条目（备份 hosts.bak_cntr）并停用 Temp / 公共目录里的计划任务；用户目录里的只记录不动'
            Run = {
                $out = @()
                $bk = Join-Path $env:TEMP ('cntr_popup_backup_' + (Get-Date).ToString('yyyyMMdd_HHmmss') + '.txt')
                $lines = @()
                $hp = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
                if (Test-Path -LiteralPath $hp) {
                    try {
                        $ht = @(Get-Content -LiteralPath $hp -ErrorAction Stop)
                        Copy-Item -LiteralPath $hp -Destination ($hp + '.bak_cntr') -Force -ErrorAction SilentlyContinue
                        $keep = @()
                        $drop = 0
                        foreach ($l in $ht) {
                            if ($l -match '^\s*#' -or $l -notmatch '\S' -or $l -match '127\.0\.0\.1|localhost|::1') { $keep += $l }
                            else { $lines += ('hosts: ' + $l); $drop++ }
                        }
                        if ($drop -gt 0) {
                            [IO.File]::WriteAllLines($hp, $keep, (New-Object Text.UTF8Encoding($false)))
                            $out += ('回读：hosts 清掉 ' + $drop + ' 条，原文件备份为 hosts.bak_cntr')
                        } else { $out += '回读：hosts 干净，没有额外条目' }
                    } catch { $out += ('✗ 改 hosts 失败（可能要管理员）：' + $_.Exception.Message) }
                }
                $n = 0
                try {
                    foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
                        if ([string]$t.TaskPath -like '\Microsoft\*') { continue }
                        $exe = ''
                        try { $exe = [string]$t.Actions[0].Execute } catch { }
                        if ($exe -and ($exe -match '\\Temp\\|\\Users\\Public\\|\\ProgramData\\Temp')) {
                            try {
                                Disable-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction Stop | Out-Null
                                $lines += ('计划任务: ' + $t.TaskPath + $t.TaskName + ' -> ' + $exe)
                                $n++
                                $out += ('回读：已停用计划任务 ' + $t.TaskPath + $t.TaskName)
                            } catch { }
                        } elseif ($exe -match '\\AppData\\') {
                            $out += ('留手：' + $t.TaskName + ' 跑在用户目录里（' + $exe + '），像是网盘/输入法自带的升级任务，没停用')
                        }
                    }
                } catch { }
                if ($n -eq 0) { $out += '回读：没有停用计划任务（都已停用或需要管理员）' }
                if ($lines.Count -gt 0) {
                    try { [IO.File]::WriteAllLines($bk, $lines, (New-Object Text.UTF8Encoding($false))); $out += ('回读：改动清单已记录 ' + $bk) } catch { }
                }
                $out += '结论：hosts 与可疑计划任务清完 ✓ 想恢复就按备份文件还原；启动项里可疑的没动，留给你自己判断'
                $out
            }
        }
        'fixbsod'     = @{ Name = '关蓝屏自动重启'; Admin = $true; Danger = $true; Hint = '关闭「系统失败时自动重新启动」并清掉 60 天前的旧转储文件'
            Run = {
                $out = @()
                $cr = 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'
                try {
                    $old = Get-ItemPropertyValue -Path $cr -Name AutoReboot -ErrorAction SilentlyContinue
                    Set-ItemProperty -Path $cr -Name AutoReboot -Value 0 -ErrorAction Stop
                    $out += ('回读：AutoReboot ' + $old + ' → 0（下次蓝屏会停在错误码页面，不闪一下重启）')
                } catch { $out += ('✗ 改自动重启失败：' + $_.Exception.Message) }
                $dir = Join-Path $env:SystemRoot 'Minidump'
                if (Test-Path -LiteralPath $dir) {
                    $cut = (Get-Date).AddDays(-60)
                    $n = 0
                    foreach ($f2 in @(Get-ChildItem -LiteralPath $dir -Filter '*.dmp' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cut })) {
                        try { Remove-Item -LiteralPath $f2.FullName -Force; $n++ } catch { }
                    }
                    $out += ('回读：已清理 60 天前的旧转储 ' + $n + ' 个')
                }
                $out += '结论：设置好了 ✓ 下次真蓝屏时把屏幕上的那一串 0x... 拍下来，回这页看对应原因'
                $out
            }
        }
        'fixchkdsk'   = @{ Name = '排队 chkdsk'; Admin = $true; Danger = $true; Hint = '把 chkdsk C: /f 排到下次重启执行，重启时先扫盘再进系统'
            Run = {
                $out = @()
                $out += '开始：正在把 C 盘检查排进重启队列'
                try {
                    $p1 = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\cmd.exe') -ArgumentList '/c echo Y| chkdsk C: /f' -Wait -PassThru -WindowStyle Hidden
                    $out += ('回读：chkdsk 已受理，退出码 ' + $p1.ExitCode)
                } catch { $out += ('✗ 提交失败：' + $_.Exception.Message) }
                try {
                    $d2 = (& (Join-Path $env:SystemRoot 'System32\fsutil.exe') dirty query C:) 2>$null | Out-String
                    $out += ('回读：' + $d2.Trim())
                } catch { }
                $out += '结论：已排队 ✓ 下次重启时 Windows 会先扫 C 盘（可能半小时以上，别中途断电）'
                $out
            }
        }
    }

    $Script:RepairCheckTools = [ordered]@{
        'diagall'   = '系统修复体检'
        'files'     = '系统文件完整性'
        'bsod'      = '蓝屏与崩溃记录'
        'svc'       = '核心系统服务'
        'update'    = 'Windows 更新组件'
        'net'       = '网络协议栈与服务'
        'hijack'    = '主页与浏览器劫持'
        'lnk'       = '快捷方式被塞网址'
        'popup'     = '弹窗与广告来源'
        'disk'      = '磁盘与文件系统'
    }

    $Script:RepairBtnMap = @{}
    $rsp = 0
    $rdi = 0
    $repTip = New-Object System.Windows.Forms.ToolTip
    $repTip.AutoPopDelay = 12000
    $repTip.InitialDelay = 200
    $repOrder = @('diagall', 'files', 'bsod', 'svc', 'update', 'net', 'hijack', 'lnk', 'popup', 'disk', 'fixsvc', 'fixlnk', 'fixsfc', 'fixupdate', 'fixhijack', 'fixpopup', 'fixbsod', 'fixchkdsk')
    # 排位规则：同一种颜色的按钮连成一片、并且一律压在末尾（从后往前排），中间不许夹别的颜色。
    # 深灰（只读）→ 绿（安全修复）→ 红（⚠ 改系统），三块各自连续，最后一格必须是红。
    $repRank = @()
    foreach ($k0 in $repOrder) {
        if ($Script:RepairFix.Contains($k0)) {
            if ($Script:RepairFix[$k0].Danger) { $repRank += 2 } else { $repRank += 1 }
        } else { $repRank += 0 }
    }
    $repPos = Get-ColorPackPos -Keys $repOrder -Ranks $repRank
    foreach ($rkey in $repOrder) {
        $isFix = $Script:RepairFix.Contains($rkey)
        if ($isFix) { $rt = $Script:RepairFix[$rkey] } else { $rt = $null }
        $rcap = ''
        if ($isFix) { $rcap = [string]$rt.Name } else { $rcap = [string]$Script:RepairCheckTools[$rkey] }
        if ($isFix -and $rt.Danger) { $rcap = $rcap + '　⚠' }
        $rb = New-Object System.Windows.Forms.Button
        $rb.Text = $rcap
        $rb.Tag = $rkey
        $rb.Dock = 'Fill'
        $rb.Margin = New-Object System.Windows.Forms.Padding(5, 4, 5, 4)
        $rb.FlatStyle = 'Flat'
        $rb.Cursor = [System.Windows.Forms.Cursors]::Hand
        $rb.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $rb.FlatAppearance.BorderSize = 1
        if ($isFix -and $rt.Danger) {
            $rb.BackColor = $btnDngBg
            $rb.ForeColor = $btnDngFg
            $rb.FlatAppearance.BorderColor = $btnDngBd
        } elseif ($isFix) {
            $rb.BackColor = $btnSafeBg
            $rb.ForeColor = $btnSafeFg
            $rb.FlatAppearance.BorderColor = $btnSafeBd
        } else {
            $rb.BackColor = $btnGrayBg
            $rb.ForeColor = $btnGrayFg
            $rb.FlatAppearance.BorderColor = $btnGrayBd
        }
        if ($isFix) {
            $repTip.SetToolTip($rb, ('实际执行：' + $rt.Hint + $(if ($rt.Admin) { '　（需要管理员）' } else { '' })))
        } else {
            $repTip.SetToolTip($rb, '只读体检：只读取状态并给结论，不改任何设置')
        }
        $rb.Add_Click({ Invoke-RepairTool ([string]$this.Tag) })
        $Script:RepairBtnMap[$rkey] = $rb
        $rp = [int]$repPos[$rkey]
        $repGrid.Controls.Add($rb, ($rp % 3), [int][Math]::Floor($rp / 3))
    }

    function Add-RepairText {
        param($Text, $Color)
        $p0 = $repOut.TextLength
        $repOut.AppendText($Text)
        if ($Color -ne $null) {
            $repOut.Select($p0, $Text.Length)
            $repOut.SelectionColor = $Color
            $repOut.SelectionLength = 0
        }
        $repOut.SelectionStart = $repOut.TextLength
        $repOut.ScrollToCaret()
        try { [IO.File]::AppendAllText($Script:RepairLogPath, $Text, (New-Object Text.UTF8Encoding($true))) } catch { }
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Invoke-RepairTool {
        param([string]$Key)
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $C3 = [System.Drawing.Color]::FromArgb(74, 222, 128)
        $C4 = [System.Drawing.Color]::FromArgb(239, 107, 107)
        $pb = $Script:RepairBtnMap[$Key]
        if (-not $pb) { return }

        # 体检类：跑 Repair-Diag，按 Key 取本项结论
        if (-not $Script:RepairFix.Contains($Key)) {
            $cap0 = [string]$pb.Text
            if (-not (Enter-Busy $pb '体检中…')) { return }
            if ($Key -eq 'diagall') { Add-RepairText ('▶ 系统修复体检　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1 }
            else { Add-RepairText ('▶ 体检：' + [string]$Script:RepairCheckTools[$Key] + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1 }
            try {
                $all = @(Repair-Diag)
                $pick2 = @($all)
                if ($Key -ne 'diagall') { $pick2 = @($all | Where-Object { $_.Key -eq $Key }) }
                $badN = 0
                $warnN = 0
                foreach ($it in $pick2) {
                    $tagColor = $C3
                    if ($it.Status -eq 'FAIL') { $tagColor = $C4; $badN++ }
                    elseif ($it.Status -eq 'WARN') { $tagColor = [System.Drawing.Color]::FromArgb(250, 204, 21); $warnN++ }
                    Add-RepairText ('  【' + [string]$it.Status + '】' + $it.Name + "`r`n") $tagColor
                    foreach ($ln in @($it.Lines)) { Add-RepairText ('     ' + [string]$ln + "`r`n") $(if ([string]$ln -match '^结论：') { $C3 } else { $C2 }) }
                }
                if ($Key -eq 'diagall') {
                    Add-RepairText ("`r`n") $null
                    if ($badN -eq 0 -and $warnN -eq 0) { Add-RepairText ('结论：9 项全过 ✓ 这台机器目前没有能在这页修的毛病' + "`r`n`r`n") $C3 }
                    else { Add-RepairText ('结论：异常 ' + $badN + ' 项、警告 ' + $warnN + ' 项 → 按上面每组结论点对应的修复按钮' + "`r`n`r`n") $C1 }
                } else {
                    Add-RepairText ("`r`n") $null
                }
            } catch {
                Add-RepairText ('  ✗ 执行出错：' + $_.Exception.Message + "`r`n`r`n") $C4
            } finally {
                Exit-Busy $pb $cap0
                [System.Windows.Forms.Application]::DoEvents()
            }
            return
        }

        # 修复类
        $rt = $Script:RepairFix[$Key]
        if ($rt.Admin -and -not $Script:IsAdmin) {
            Add-RepairText ('✗ ' + $rt.Name + '：这个动作要管理员权限。点左侧导航底部「以管理员重启」，重启后再点一次。' + "`r`n`r`n") $C4
            return
        }
        if ($rt.Danger) {
            $msg = '「' + $rt.Name + '」会直接改动系统设置。' + [char]13 + [char]10 + [char]13 + [char]10 + '实际执行：' + $rt.Hint + [char]13 + [char]10 + [char]13 + [char]10 + '确定现在执行吗？'
            $r = [System.Windows.Forms.MessageBox]::Show($msg, '确认执行', 'YesNo', 'Warning', 'Button2')
            if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
                Add-RepairText ('· 已取消：' + $rt.Name + '（没有改任何东西）' + "`r`n`r`n") $C2
                return
            }
        }
        $cap0 = [string]$pb.Text
        if (-not (Enter-Busy $pb $cap0)) { return }
        Add-RepairText ('▶ ' + $rt.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        Add-RepairText ('   实际执行：' + $rt.Hint + "`r`n") $C2
        try {
            foreach ($ln in @(& $rt.Run)) {
                $col = $null
                if ([string]$ln -match '^结论：') { $col = $C3 }
                elseif ([string]$ln -match '^✗') { $col = $C4 }
                Add-RepairText ('   ' + [string]$ln + "`r`n") $col
            }
        } catch {
            Add-RepairText ('   ✗ 执行出错：' + $_.Exception.Message + "`r`n") $C4
        } finally {
            Exit-Busy $pb $cap0
            [System.Windows.Forms.Application]::DoEvents()
        }
        Add-RepairText ("`r`n") $null
    }

    function Show-RepairIntro {
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        Add-RepairText ('系统修复 · 18 个按钮：10 深灰只读、2 绿安全修复、6 红 ⚠ 改系统；同色连成一片、红的压在最后两排。' + "`r`n`r`n") $C1
        Add-RepairText ('  · 只读体检：系统修复体检（一键全查）+ 9 项单项复查，只读状态、只给结论，不动设置。' + "`r`n") $C2
        Add-RepairText ('  · 安全修复：启用核心服务、清快捷方式网址 —— 把停掉的服务拉起来、把快捷方式参数里的网址清空。' + "`r`n") $C2
        Add-RepairText ('  · ⚠ 改系统：修系统文件 sfc / 重置更新组件 / 恢复主页与登录项 / 清 hosts 与可疑计划任务 / 关蓝屏自动重启。' + "`r`n") $C2
        Add-RepairText ('  · ⚠ 谨慎：排队 chkdsk —— 重启时扫盘，可能半小时以上，中途别断电。' + "`r`n`r`n") $C2
        Add-RepairText ('  · 都是「能开机状态下」能修的毛病，动手前后各回读一次状态，不靠猜。' + "`r`n") $C2
        Add-RepairText ('  · 改系统的动作一律先备份：hosts → hosts.bak_cntr、劫持原值 → %TEMP%\cntr_hijack_backup_*.txt、' + "`r`n") $C2
        Add-RepairText ('    更新缓存 → SoftwareDistribution.old_<时间>。' + "`r`n") $C2
        Add-RepairText ('  · 协议栈重置没放在这一页：跟「诊断修复 → 网络修复工具」里的「重置 Winsock / 重置 TCP/IP」是同一件事，重复了，只留那一处。' + "`r`n`r`n") $C2
    }

    $btnRepCopy = New-Object System.Windows.Forms.Button
    $btnRepCopy.Text = '复制结果'
    $btnRepCopy.Location = New-Object System.Drawing.Point(14, 9)
    $btnRepCopy.Size = New-Object System.Drawing.Size(104, 32)
    $btnRepCopy.FlatStyle = 'Flat'
    $btnRepCopy.BackColor = $accent
    $btnRepCopy.ForeColor = [System.Drawing.Color]::White
    $btnRepCopy.FlatAppearance.BorderColor = $accent
    $btnRepCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnRepCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnRepCopy.Add_Click({
            try { Set-TextSafe $repOut.Text; $btnRepCopy.Text = '已复制' } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $repFoot.Controls.Add($btnRepCopy)

    $btnRepClear = New-Object System.Windows.Forms.Button
    $btnRepClear.Text = '清空输出'
    $btnRepClear.Location = New-Object System.Drawing.Point(124, 9)
    $btnRepClear.Size = New-Object System.Drawing.Size(96, 32)
    $btnRepClear.FlatStyle = 'Flat'
    $btnRepClear.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnRepClear.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnRepClear.FlatAppearance.BorderSize = 0
    $btnRepClear.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnRepClear.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnRepClear.Add_Click({ $repOut.Clear(); Show-RepairIntro })
    $repFoot.Controls.Add($btnRepClear)

    $btnRepSave = New-Object System.Windows.Forms.Button
    $btnRepSave.Text = '导出结果'
    $btnRepSave.Location = New-Object System.Drawing.Point(226, 9)
    $btnRepSave.Size = New-Object System.Drawing.Size(96, 32)
    $btnRepSave.FlatStyle = 'Flat'
    $btnRepSave.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnRepSave.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnRepSave.FlatAppearance.BorderSize = 0
    $btnRepSave.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnRepSave.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnRepSave.Add_Click({
            try {
                $f = Join-Path (Get-DesktopDir) ('CNTR系统修复_' + (Get-Date).ToString('yyyyMMdd_HHmm') + '.txt')
                [IO.File]::WriteAllText($f, $repOut.Text, (New-Object Text.UTF8Encoding($true)))
                Add-Log ('系统修复结果已导出到桌面：' + $f)
                $btnRepSave.Text = '已导出'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('导出失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $repFoot.Controls.Add($btnRepSave)

    $btnRepBack = New-Object System.Windows.Forms.Button
    $btnRepBack.Text = '返回体检列表'
    $btnRepBack.Location = New-Object System.Drawing.Point(328, 9)
    $btnRepBack.Size = New-Object System.Drawing.Size(110, 32)
    $btnRepBack.FlatStyle = 'Flat'
    $btnRepBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnRepBack.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnRepBack.FlatAppearance.BorderSize = 0
    $btnRepBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnRepBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnRepBack.Add_Click({ Show-MainView })
    $repFoot.Controls.Add($btnRepBack)

    $lblRepLog = New-Object System.Windows.Forms.Label
    $lblRepLog.Text = '执行记录同时写入「CNTR-系统修复日志.txt」（在系统临时目录）'
    $lblRepLog.Location = New-Object System.Drawing.Point(452, 17)
    $lblRepLog.AutoSize = $true
    $lblRepLog.ForeColor = [System.Drawing.Color]::FromArgb(107, 115, 130)
    $lblRepLog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $repFoot.Controls.Add($lblRepLog)

    function Show-RepairView {
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        $panelRepair.Visible = $true
        $panelRepair.BringToFront()
        Set-NavActive $btnFixSys
        if ($repOut.TextLength -eq 0) { Show-RepairIntro }
        $repOut.SelectionStart = 0
        $repOut.ScrollToCaret()
    }


    # ===== 声卡检测与通道对齐（v1.9.7）：查输出/输入通道指向与格式，真改默认设备与端点格式 =====
    # 注：MMDevices 的端点属性键归 SYSTEM 所有，管理员也写不进（实测拒绝访问），
    # 所以这里全部走 AudioEndpointBuilder 的 COM 接口（IPolicyConfig / IMMDeviceEnumerator），
    # 读写都由 audiosrv 代做，不需要注册表写权限。
    if (-not ('ND.AudioProbe' -as [type])) {
        $sndSrc = @'
using System;
using System.Runtime.InteropServices;

namespace ND {
[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] public class MMDevEnum { }

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMMDevice {
    [PreserveSig] int Activate(IntPtr iid, int ctx, IntPtr pars, out IntPtr iface);
    [PreserveSig] int OpenPropertyStore(int access, out IntPtr store);
    [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    [PreserveSig] int GetState(out int state);
}

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMMDevEnum {
    [PreserveSig] int EnumAudioEndpoints(int flow, int mask, out IntPtr coll);
    [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice dev);
    [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice dev);
}

[ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")] public class CPolicyClient { }

[ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IPolicyCfg {
    [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr pp);
    [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, int def, out IntPtr pp);
    [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id);
    [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr ep, IntPtr mix);
    [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, int def, out long a, out long b);
    [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, ref long p);
    [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, out int m);
    [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, ref int m);
    [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr k, IntPtr v);
    [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr k, IntPtr v);
    [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role);
    [PreserveSig] int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string id, int vis);
}

public static class AudioProbe {
    public static string DefaultId(int flow, int role) {
        try {
            IMMDevEnum e = (IMMDevEnum)new MMDevEnum();
            IMMDevice d = null;
            int hr = e.GetDefaultAudioEndpoint(flow, role, out d);
            if (hr != 0 || d == null) return "";
            string id = null;
            if (d.GetId(out id) != 0) return "";
            return id == null ? "" : id;
        } catch { return ""; }
    }

    public static int DefaultState(int flow, int role) {
        try {
            IMMDevEnum e = (IMMDevEnum)new MMDevEnum();
            IMMDevice d = null;
            if (e.GetDefaultAudioEndpoint(flow, role, out d) != 0 || d == null) return -1;
            int st = -1;
            d.GetState(out st);
            return st;
        } catch { return -1; }
    }

    public static string SetDefault(string id, int role) {
        try {
            IPolicyCfg p = (IPolicyCfg)new CPolicyClient();
            int hr = p.SetDefaultEndpoint(id, role);
            return "0x" + hr.ToString("X8");
        } catch (Exception ex) { return "EX:" + ex.Message; }
    }

    public static string ResetFormat(string id) {
        try {
            IPolicyCfg p = (IPolicyCfg)new CPolicyClient();
            int hr = p.ResetDeviceFormat(id);
            return "0x" + hr.ToString("X8");
        } catch (Exception ex) { return "EX:" + ex.Message; }
    }

    public static string GetFormat(string id) {
        try {
            IPolicyCfg p = (IPolicyCfg)new CPolicyClient();
            IntPtr q = IntPtr.Zero;
            int hr = p.GetDeviceFormat(id, 0, out q);
            if (hr != 0) return "";
            short ch = Marshal.ReadInt16(q, 2);
            int rate = Marshal.ReadInt32(q, 4);
            short bits = Marshal.ReadInt16(q, 14);
            Marshal.FreeCoTaskMem(q);
            return ch + "|" + rate + "|" + bits;
        } catch { return ""; }
    }
}
}
'@
        Add-Type -TypeDefinition $sndSrc -Language CSharp
    }

    $panelSnd = New-Object System.Windows.Forms.Panel
    $panelSnd.Dock = 'Fill'
    $panelSnd.BackColor = $bgColor
    $panelSnd.Visible = $false
    $form.Controls.Add($panelSnd)
    $form.Controls.SetChildIndex($panelSnd, 0)

    $sndStack = New-Object System.Windows.Forms.TableLayoutPanel
    $sndStack.Dock = 'Fill'
    $sndStack.ColumnCount = 1
    $sndStack.RowCount = 5
    $sndStack.BackColor = $bgColor
    [void]$sndStack.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$sndStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 80)))
    [void]$sndStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 250)))
    [void]$sndStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 120)))
    [void]$sndStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$sndStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 50)))
    $panelSnd.Controls.Add($sndStack)

    $sndTop = New-Object System.Windows.Forms.Panel
    $sndTop.Dock = 'Fill'
    $sndTop.BackColor = $cardColor
    $sndStack.Controls.Add($sndTop, 0, 0)

    $sndTitle = New-Object System.Windows.Forms.Label
    $sndTitle.Text = '声卡检测　·　查输出/输入通道是不是指对了，格式是不是一致'
    $sndTitle.Location = New-Object System.Drawing.Point(16, 8)
    $sndTitle.AutoSize = $true
    $sndTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $sndTitle.ForeColor = [System.Drawing.Color]::FromArgb(236, 239, 245)
    $sndTop.Controls.Add($sndTitle)

    $sndSub = New-Object System.Windows.Forms.Label
    $sndSub.Text = '直播没声音、只有一边声道、麦克风进不去，多半是默认设备指错或端点格式被改乱了'
    $sndSub.Location = New-Object System.Drawing.Point(17, 36)
    $sndSub.AutoSize = $true
    $sndSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $sndSub.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $sndTop.Controls.Add($sndSub)

    $sndAdminTip = New-Object System.Windows.Forms.Label
    if ($Script:IsAdmin) {
        $sndAdminTip.Text = '当前：管理员权限 ✓ 改默认设备和重置格式都能执行'
        $sndAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
    } else {
        $sndAdminTip.Text = '当前：普通权限 ✗ 修复动作跑不了，先点左下「以管理员重启」'
        $sndAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
    }
    $sndAdminTip.Location = New-Object System.Drawing.Point(17, 58)
    $sndAdminTip.AutoSize = $true
    $sndAdminTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $sndTop.Controls.Add($sndAdminTip)

    $sndLiveTip = New-Object System.Windows.Forms.Label
    $sndLiveTip.Text = '· 自动跟随设备变化（2 秒一轮）：拔插耳机、换声卡后列表自己刷新'
    $sndLiveTip.Location = New-Object System.Drawing.Point(400, 58)
    $sndLiveTip.AutoSize = $true
    $sndLiveTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $sndLiveTip.ForeColor = [System.Drawing.Color]::FromArgb(107, 115, 130)
    $sndTop.Controls.Add($sndLiveTip)

    $sndList = New-Object System.Windows.Forms.ListView
    $sndList.Dock = 'Fill'
    $sndList.View = 'Details'
    $sndList.FullRowSelect = $true
    $sndList.GridLines = $true
    $sndList.HeaderStyle = 'Nonclickable'
    $sndList.MultiSelect = $false
    $sndList.BorderStyle = 'None'
    $sndList.BackColor = $cardColor
    $sndList.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $sndList.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    [void]$sndList.Columns.Add('方向', 56)
    [void]$sndList.Columns.Add('通道设备', 200)
    [void]$sndList.Columns.Add('型号 / 设备', 168)
    [void]$sndList.Columns.Add('连接', 62)
    [void]$sndList.Columns.Add('状态', 78)
    [void]$sndList.Columns.Add('声道', 52)
    [void]$sndList.Columns.Add('采样率', 76)
    [void]$sndList.Columns.Add('位深', 52)
    [void]$sndList.Columns.Add('默认', 54)
    $sndWrap = New-Object System.Windows.Forms.Panel
    $sndWrap.Dock = 'Fill'
    $sndWrap.BackColor = $cardColor
    $sndWrap.Padding = New-Object System.Windows.Forms.Padding(14, 6, 14, 0)
    $sndWrap.Controls.Add($sndList)
    $sndStack.Controls.Add($sndWrap, 0, 1)

    $sndGrid = New-Object System.Windows.Forms.TableLayoutPanel
    $sndGrid.Dock = 'Fill'
    $sndGrid.BackColor = $bgColor
    $sndGrid.Padding = New-Object System.Windows.Forms.Padding(12, 6, 12, 4)
    $sndGrid.ColumnCount = 4
    $sndGrid.RowCount = 2
    for ($ci = 0; $ci -lt 4; $ci++) { $sndGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 25))) | Out-Null }
    for ($ri = 0; $ri -lt 2; $ri++) { $sndGrid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 50))) | Out-Null }
    $sndStack.Controls.Add($sndGrid, 0, 2)

    $sndOut = New-Object System.Windows.Forms.RichTextBox
    $sndOut.Dock = 'Fill'
    $sndOut.ReadOnly = $true
    $sndOut.BorderStyle = 'None'
    $sndOut.BackColor = $cardColor
    $sndOut.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $sndOut.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $sndOut.WordWrap = $true
    $sndOut.HideSelection = $false
    $sndOut.ScrollBars = 'Vertical'
    $sndOut.DetectUrls = $false
    $sndWrap2 = New-Object System.Windows.Forms.Panel
    $sndWrap2.Dock = 'Fill'
    $sndWrap2.BackColor = $cardColor
    $sndWrap2.Padding = New-Object System.Windows.Forms.Padding(14, 8, 14, 0)
    $sndWrap2.Controls.Add($sndOut)
    $sndStack.Controls.Add($sndWrap2, 0, 3)

    $sndFoot = New-Object System.Windows.Forms.Panel
    $sndFoot.Dock = 'Fill'
    $sndFoot.BackColor = $cardColor
    $sndStack.Controls.Add($sndFoot, 0, 4)

    $Script:SndLogPath = Join-Path $env:TEMP 'LiveDoctor-声卡检测日志.txt'

    function Snd-StateText {
        param($State)
        if ($null -eq $State) { return '未知' }
        $v = [int]$State
        if ($v -lt 0) { return '未知' }
        switch ($v -band 0xF) {
            1 { return '可用' }
            2 { return '已禁用' }
            4 { return '未连接' }
            8 { return '未插线' }
            default { return '未知' }
        }
    }

    function Snd-NameOf {
        param($Flow, $Guid)
        try {
            $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(('SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\' + $Flow + '\' + $Guid + '\Properties'))
            if (-not $k) { return '' }
            $n = [string]$k.GetValue('{a45c254e-df1c-4efd-8020-67d146a850e0},2')
            $k.Close()
            if ($null -eq $n) { return '' }
            return $n
        } catch { return '' }
    }

    function Snd-DevOf {
        param($Flow, $Guid)
        $dev = ''; $bus = ''; $usb = ''
        try {
            $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(('SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\' + $Flow + '\' + $Guid + '\Properties'))
            if ($k) {
                $d = [string]$k.GetValue('{b3f8fa53-0004-438e-9003-51a46e139bfc},6')
                $b = [string]$k.GetValue('{a45c254e-df1c-4efd-8020-67d146a850e0},24')
                $inst = [string]$k.GetValue('{b3f8fa53-0004-438e-9003-51a46e139bfc},2')
                $k.Close()
                if ($d) { $dev = $d.Trim() }
                if ($b) { $bus = $b.Trim() }
                if ($inst -match 'VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})') { $usb = ($Matches[1] + ':' + $Matches[2]).ToUpper() }
            }
        } catch { }
        return @{ Dev = $dev; Bus = $bus; Usb = $usb }
    }

    function Snd-BusText {
        param($Bus)
        $b = [string]$Bus
        if ($b -eq '') { return '—' }
        if ($b -match '^USB') { return 'USB' }
        if ($b -match 'BTH|BLUETOOTH') { return '蓝牙' }
        if ($b -match 'HDAUDIO') { return '板载' }
        if ($b -match '^PCI') { return '板载' }
        if ($b -match '^SWD|^ROOT|VIRTUAL') { return '虚拟' }
        return $b
    }

    function Snd-RegFormat {
        param($Flow, $Guid)
        try {
            $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(('SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\' + $Flow + '\' + $Guid + '\Properties'))
            if (-not $k) { return $null }
            $b = $k.GetValue('{f19f064d-082c-4e27-bc73-6882a1bb8e4c},0')
            $k.Close()
            if (-not $b -or $b.Length -lt 26) { return $null }
            return @{ Ch = [int][BitConverter]::ToInt16($b, 10); Rate = [int][BitConverter]::ToInt32($b, 12); Bits = [int][BitConverter]::ToInt16($b, 22) }
        } catch { return $null }
    }

    function Get-SndEndpoints {
        $rows = New-Object System.Collections.ArrayList
        $defs = @{}
        foreach ($fo in @(@('Render', 0, '输出', '{0.0.0.00000000}.'), @('Capture', 1, '输入', '{0.0.1.00000000}.'))) {
            $d0 = [ND.AudioProbe]::DefaultId([int]$fo[1], 0)
            if ($d0 -ne '') { $defs[$fo[0]] = $d0 }
        }
        foreach ($fo in @(@('Render', 0, '输出', '{0.0.0.00000000}.'), @('Capture', 1, '输入', '{0.0.1.00000000}.'))) {
            $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\' + $fo[0]
            try { $keys = @(Get-ChildItem -LiteralPath $root -ErrorAction Stop) } catch { $keys = @() }
            foreach ($kk in $keys) {
                $gid = $kk.PSChildName
                $st = -1
                try { $st = [int](Get-ItemProperty -LiteralPath $kk.PSPath -Name DeviceState -ErrorAction Stop).DeviceState } catch { $st = -1 }
                $id = [string]$fo[3] + $gid
                $nm = Snd-NameOf $fo[0] $gid
                $dv = Snd-DevOf $fo[0] $gid
                $f = $null
                $raw = [ND.AudioProbe]::GetFormat($id)
                if ($raw -ne '') {
                    $p = $raw.Split('|')
                    $f = @{ Ch = [int]$p[0]; Rate = [int]$p[1]; Bits = [int]$p[2] }
                } else {
                    $f = Snd-RegFormat $fo[0] $gid
                }
                $isDef = ($defs.ContainsKey($fo[0]) -and $defs[$fo[0]] -eq $id)
                $ch = 0; $rate = 0; $bits = 0
                if ($f) { $ch = [int]$f.Ch; $rate = [int]$f.Rate; $bits = [int]$f.Bits }
                [void]$rows.Add([pscustomobject]@{
                        Flow = $fo[0]; Dir = $fo[2]; Guid = $gid; Id = $id; Name = $nm; State = $st
                        Dev = $dv.Dev; Bus = $dv.Bus; Usb = $dv.Usb
                        Ch = $ch; Rate = $rate; Bits = $bits; IsDefault = $isDef
                    })
            }
        }
        return @($rows)
    }

    function Format-SndFmt {
        param($Row)
        if ($null -eq $Row) { return '（读不到）' }
        if ([int]$Row.Ch -le 0) { return '（无格式）' }
        return ([string]$Row.Ch + '声道/' + [string]$Row.Rate + 'Hz/' + [string]$Row.Bits + 'bit')
    }

    function Snd-FitCols {
        try {
            $w = [int]$sndList.ClientSize.Width
            if ($w -lt 400) { return }
            $fixed = 56 + 62 + 78 + 52 + 76 + 52 + 54
            $left = $w - $fixed - 6
            if ($left -lt 260) { $left = 260 }
            $w1 = [int]($left * 0.55)
            $sndList.Columns[1].Width = $w1
            $sndList.Columns[2].Width = $left - $w1
        } catch { }
    }

    function Snd-SigOf {
        param($Rows)
        if ($null -eq $Rows) { return '' }
        $parts = New-Object System.Collections.ArrayList
        foreach ($r in $Rows) {
            [void]$parts.Add(([string]$r.Id + '|' + [string]$r.State + '|' + [string]$r.Ch + '|' + [string]$r.Rate + '|' + [string]$r.Bits + '|' + [string]$r.IsDefault))
        }
        return ($parts -join ';')
    }

    function Refresh-SndList {
        param($Rows)
        $selId = ''
        $top = -1
        try {
            if ($sndList.SelectedItems.Count -gt 0) { $selId = [string]$sndList.SelectedItems[0].Tag }
            if ($sndList.Items.Count -gt 0) { $top = $sndList.TopItem.Index }
        } catch { }
        if ($null -ne $Rows) { $rows = @($Rows) } else { $rows = @(Get-SndEndpoints) }
        $Script:SndRows = $rows
        $Script:SndSig = Snd-SigOf $rows
        $sndList.BeginUpdate()
        $sndList.Items.Clear()
        foreach ($r in $rows) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$r.Dir)
            if ($r.Name -ne '') { [void]$it.SubItems.Add([string]$r.Name) } else { [void]$it.SubItems.Add('（未命名）') }
            if ([string]$r.Dev -ne '') { [void]$it.SubItems.Add([string]$r.Dev) } else { [void]$it.SubItems.Add('（未识别型号）') }
            $bt = Snd-BusText $r.Bus
            if ([string]$r.Usb -ne '') { $bt = $bt + ' ' + $r.Usb }
            [void]$it.SubItems.Add($bt)
            [void]$it.SubItems.Add((Snd-StateText $r.State))
            if ([int]$r.Ch -gt 0) { [void]$it.SubItems.Add([string]$r.Ch) } else { [void]$it.SubItems.Add('-') }
            if ([int]$r.Rate -gt 0) { [void]$it.SubItems.Add([string]$r.Rate) } else { [void]$it.SubItems.Add('-') }
            if ([int]$r.Bits -gt 0) { [void]$it.SubItems.Add([string]$r.Bits) } else { [void]$it.SubItems.Add('-') }
            if ($r.IsDefault) { [void]$it.SubItems.Add('默认') } else { [void]$it.SubItems.Add('') }
            if ($r.IsDefault -and [int]$r.State -ne 1) { $it.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107) }
            elseif ([int]$r.State -eq 1 -and [int]$r.Ch -eq 1) { $it.ForeColor = [System.Drawing.Color]::FromArgb(176, 108, 8) }
            $it.Tag = [string]$r.Id
            [void]$sndList.Items.Add($it)
            if ($selId -ne '' -and [string]$r.Id -eq $selId) { $it.Selected = $true }
        }
        $sndList.EndUpdate()
        Snd-FitCols
        try { if ($top -gt 0 -and $top -lt $sndList.Items.Count) { $sndList.EnsureVisible($top) } } catch { }
        return $rows
    }

    function Add-SndText {
        param($Text, $Color)
        $p0 = $sndOut.TextLength
        $sndOut.AppendText($Text)
        if ($Color -ne $null) {
            $sndOut.Select($p0, $Text.Length)
            $sndOut.SelectionColor = $Color
            $sndOut.SelectionLength = 0
        }
        $sndOut.SelectionStart = $sndOut.TextLength
        $sndOut.ScrollToCaret()
        try { [IO.File]::AppendAllText($Script:SndLogPath, $Text, (New-Object Text.UTF8Encoding($true))) } catch { }
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Snd-BestOf {
        param($Rows, $Flow)
        $cand = @($Rows | Where-Object { $_.Flow -eq $Flow -and [int]$_.State -eq 1 })
        if ($cand.Count -eq 0) { return $null }
        $sorted = @($cand | Sort-Object -Property @{ Expression = { if ($_.Name -match '耳机|Headphone|扬声器|Speaker') { 0 } else { 1 } } }, @{ Expression = { [int]$_.Rate }; Descending = $true })
        return $sorted[0]
    }

    function Invoke-SndAlignDefault {
        param($Flow, $Label)
        $out = @()
        $rows = @(Get-SndEndpoints)
        $cur = @($rows | Where-Object { $_.Flow -eq $Flow -and $_.IsDefault })
        if ($cur.Count -gt 0) {
            $out += ('回读：当前默认' + $Label + ' = ' + $cur[0].Name + '（' + (Snd-StateText $cur[0].State) + '，' + (Format-SndFmt $cur[0]) + '）')
        } else {
            $out += ('回读：当前默认' + $Label + ' = 读不到（系统里可能没有任何' + $Label + '通道）')
        }
        if ($cur.Count -gt 0 -and [int]$cur[0].State -eq 1) {
            $out += ('结论：默认' + $Label + '已经指着正在用的设备，不需要改。若直播软件里还是不对，去软件里单独选设备')
            return @($out)
        }
        $best = Snd-BestOf $rows $Flow
        if ($null -eq $best) {
            $out += ('结论：没有任何可用的' + $Label + '设备（全部是未插线/未连接/已禁用）。先把线插上、或在设备管理器「音频输入和输出」里启用，再点一次')
            return @($out)
        }
        $out += ('准备把默认' + $Label + '切到：' + $best.Name + '（' + (Format-SndFmt $best) + '）')
        $fail = 0
        foreach ($role in @(0, 1, 2)) {
            $hr = [ND.AudioProbe]::SetDefault($best.Id, [int]$role)
            if ($hr -ne '0x00000000') { $fail++; $out += ('    role' + $role + ' 设置失败：' + $hr) }
        }
        Start-Sleep -Milliseconds 700
        $after = @(Get-SndEndpoints | Where-Object { $_.Flow -eq $Flow -and $_.IsDefault })
        if ($after.Count -gt 0 -and $after[0].Guid -eq $best.Guid) {
            $out += ('结论：默认' + $Label + '已切到 ' + $best.Name + '（' + (Snd-StateText $after[0].State) + '），回读一致 ✓')
        } else {
            $nm = '（空）'
            if ($after.Count -gt 0) { $nm = $after[0].Name }
            $out += ('结论：切换没生效，当前默认仍是 ' + $nm + '。' + $(if ($fail -gt 0) { '多半是被系统策略或第三方音频软件锁定了' } else { '可再点一次，或重启电脑后重试' }))
        }
        return @($out)
    }

    $Script:SndTools = [ordered]@{
        'sndscan'  = @{ Name = '声卡体检'; Admin = $false; Danger = $false
            Hint = '只读：枚举全部输出/输入通道 + 默认设备 + 声道/采样率/位深 + 音频服务，给出结论'
            Run = {
                $out = @()
                $rows = @(Refresh-SndList)
                $oAct = @($rows | Where-Object { $_.Flow -eq 'Render' -and [int]$_.State -eq 1 })
                $iAct = @($rows | Where-Object { $_.Flow -eq 'Capture' -and [int]$_.State -eq 1 })
                $oAll = @($rows | Where-Object { $_.Flow -eq 'Render' })
                $iAll = @($rows | Where-Object { $_.Flow -eq 'Capture' })
                $out += ('扫描完成：输出通道 ' + $oAll.Count + ' 个（可用 ' + $oAct.Count + '），输入通道 ' + $iAll.Count + ' 个（可用 ' + $iAct.Count + '）')

                $sd = @()
                try { $sd = @(Get-CimInstance Win32_SoundDevice -ErrorAction Stop) } catch { }
                if ($sd.Count -gt 0) {
                    $okCnt = @($sd | Where-Object { [int]$_.ConfigManagerErrorCode -eq 0 }).Count
                    $out += ('声卡硬件：' + $sd.Count + ' 个，其中 ' + $okCnt + ' 个状态正常（错误码 0）')
                    foreach ($d in $sd) { if ([int]$d.ConfigManagerErrorCode -ne 0) { $out += ('   ✗ ' + $d.Name + ' 错误码 ' + $d.ConfigManagerErrorCode) } }
                } else {
                    $out += '声卡硬件：读不到 Win32_SoundDevice（设备管理器可能整体异常）'
                }

                $svcOk = $true
                foreach ($sn in @('AudioEndpointBuilder', 'Audiosrv', 'RpcSs')) {
                    $s = $null
                    try { $s = Get-Service -Name $sn -ErrorAction Stop } catch { }
                    if ($s) {
                        $out += ('音频服务 ' + $sn + ' = ' + $s.Status + ' / ' + $s.StartType)
                        if ($s.Status -ne 'Running') { $svcOk = $false }
                    } else {
                        $out += ('音频服务 ' + $sn + ' = 不存在')
                        $svcOk = $false
                    }
                }

                foreach ($pair in @(@('Render', '输出'), @('Capture', '输入'))) {
                    $d = @($rows | Where-Object { $_.Flow -eq $pair[0] -and $_.IsDefault })
                    if ($d.Count -gt 0) {
                        $flag = '✗ 默认设备状态不正常'
                        if ([int]$d[0].State -eq 1) { $flag = '✓ 可用' }
                        $out += ('默认' + $pair[1] + '：' + $d[0].Name + '（' + (Format-SndFmt $d[0]) + '）' + $flag)
                    } else {
                        $out += ('默认' + $pair[1] + '：读不到')
                    }
                }

                $ro = 0; $ri = 0
                $do = @($rows | Where-Object { $_.Flow -eq 'Render' -and $_.IsDefault })
                $di = @($rows | Where-Object { $_.Flow -eq 'Capture' -and $_.IsDefault })
                if ($do.Count -gt 0) { $ro = [int]$do[0].Rate }
                if ($di.Count -gt 0) { $ri = [int]$di[0].Rate }
                if ($ro -gt 0 -and $ri -gt 0) {
                    if ($ro -eq $ri) {
                        $out += ('采样率一致性：输出 ' + $ro + 'Hz / 输入 ' + $ri + 'Hz，一致 ✓')
                    } else {
                        $out += ('采样率一致性：输出 ' + $ro + 'Hz / 输入 ' + $ri + 'Hz，不一致 ✗（直播混音容易爆音或没声，点「重置端点格式」让两边都回到设备默认，归一后再看）')
                    }
                }

                $devs = @{}
                foreach ($r in $rows) {
                    $key = [string]$r.Dev
                    if ($key -eq '') { $key = '（未识别型号）' }
                    if (-not $devs.ContainsKey($key)) {
                        $devs[$key] = @{ Bus = (Snd-BusText $r.Bus); Usb = [string]$r.Usb; O = 0; OAct = 0; I = 0; IAct = 0 }
                    }
                    if ($r.Flow -eq 'Render') {
                        $devs[$key]['O'] = $devs[$key]['O'] + 1
                        if ([int]$r.State -eq 1) { $devs[$key]['OAct'] = $devs[$key]['OAct'] + 1 }
                    } else {
                        $devs[$key]['I'] = $devs[$key]['I'] + 1
                        if ([int]$r.State -eq 1) { $devs[$key]['IAct'] = $devs[$key]['IAct'] + 1 }
                    }
                }
                $out += ('识别到的音频设备：' + $devs.Count + ' 个（型号与连接方式是系统自己报的，装了什么声卡、什么耳机就写什么）')
                foreach ($kk in @($devs.Keys | Sort-Object)) {
                    $v = $devs[$kk]
                    $ln = '   · ' + $kk + '（' + $v.Bus
                    if ([string]$v.Usb -ne '') { $ln = $ln + ' ' + $v.Usb }
                    $ln = $ln + '）'
                    $sg = @()
                    if ($v.O -gt 0) { $sg += ('输出 ' + $v.OAct + '/' + $v.O + ' 可用') }
                    if ($v.I -gt 0) { $sg += ('输入 ' + $v.IAct + '/' + $v.I + ' 可用') }
                    $out += ($ln + '：' + ($sg -join '，'))
                }

                $single = @($rows | Where-Object { [int]$_.State -eq 1 -and [int]$_.Ch -eq 1 })
                if ($single.Count -gt 0) {
                    $out += ('单声道通道：' + $single.Count + ' 个（' + (($single | ForEach-Object { $_.Name }) -join '、') + '）—— 立体声设备被当单声道用，会出现只有一边有声')
                }
                $dis = @($rows | Where-Object { [int]$_.State -eq 2 })
                if ($dis.Count -gt 0) {
                    $out += ('已禁用的通道：' + $dis.Count + ' 个（' + (($dis | ForEach-Object { $_.Name }) -join '、') + '）—— 点「一键修好声卡通道」会把它们启用')
                }

                $bad = 0
                if ($do.Count -eq 0 -or [int]$do[0].State -ne 1) { $bad++ }
                if ($di.Count -eq 0 -or [int]$di[0].State -ne 1) { $bad++ }
                if (-not $svcOk) { $bad++ }
                if ($oAct.Count -eq 0) { $bad++ }
                if ($ro -gt 0 -and $ri -gt 0 -and $ro -ne $ri) { $bad++ }
                if ($bad -eq 0) {
                    $out += '结论：默认输出/输入都指着可用设备，音频服务全部在跑，通道格式一致，这一块没毛病'
                    if ($single.Count -gt 0) { $out += ('　　补充：上面标橙的 ' + $single.Count + ' 个单声道通道是设备自身的默认格式（不是被改坏的），只要默认设备不是它们就不影响直播') }
                } else {
                    $out += ('结论：发现 ' + $bad + ' 处需要处理，按上面的提示点对应按钮；改完再点一次「声卡体检」复核')
                }
                return @($out)
            } }

        'sndefout' = @{ Name = '对齐默认输出'; Admin = $true; Danger = $false
            Hint = '把系统默认输出设备切到真正能出声的那个通道（优先名字带耳机/扬声器的可用设备），切完回读确认'
            Run = { return @(Invoke-SndAlignDefault 'Render' '输出') } }

        'sndefin'  = @{ Name = '对齐默认输入'; Admin = $true; Danger = $false
            Hint = '把系统默认录音设备切到真正能进声音的那个通道，切完回读确认'
            Run = { return @(Invoke-SndAlignDefault 'Capture' '输入') } }

        'sndreset' = @{ Name = '重置端点格式'; Admin = $true; Danger = $true
            Hint = '把每个可用通道的采样率/声道数重置为设备出厂默认值（不猜格式，硬件不支持的目标格式会被系统拒绝，所以这里用系统自己的默认值）'
            Run = {
                $out = @()
                $rows = @(Get-SndEndpoints)
                $act = @($rows | Where-Object { [int]$_.State -eq 1 })
                if ($act.Count -eq 0) {
                    $out += '结论：没有可用的通道（全部未插线/未连接/已禁用），先处理设备本身'
                    return @($out)
                }
                $out += ('准备重置 ' + $act.Count + ' 个可用通道的格式为设备默认值')
                $chg = 0
                foreach ($r in $act) {
                    $before = Format-SndFmt $r
                    $hr = [ND.AudioProbe]::ResetFormat($r.Id)
                    Start-Sleep -Milliseconds 200
                    $raw = [ND.AudioProbe]::GetFormat($r.Id)
                    $after = '（读不到）'
                    if ($raw -ne '') {
                        $p = $raw.Split('|')
                        $after = ([string]$p[0] + '声道/' + [string]$p[1] + 'Hz/' + [string]$p[2] + 'bit')
                    }
                    if ($hr -ne '0x00000000') {
                        $out += ('   ✗ ' + $r.Dir + '　' + $r.Name + '：重置失败 ' + $hr)
                    } else {
                        if ($before -ne $after) { $chg++ }
                        $out += ('   ✓ ' + $r.Dir + '　' + $r.Name + '：' + $before + ' → ' + $after)
                    }
                }
                if ($chg -eq 0) {
                    $out += '结论：所有通道本来就是设备默认格式，没发生变化'
                } else {
                    $out += ('结论：' + $chg + ' 个通道的格式已被改回设备默认值，回读确认生效')
                }
                return @($out)
            } }

        'sndsvc'   = @{ Name = '重启音频服务'; Admin = $true; Danger = $false
            Hint = '依次重启 AudioEndpointBuilder（端点构建器）和 Audiosrv（音频服务），让设备列表和格式改动立刻生效'
            Run = {
                $out = @()
                foreach ($sn in @('AudioEndpointBuilder', 'Audiosrv')) {
                    $s = $null
                    try { $s = Get-Service -Name $sn -ErrorAction Stop } catch { }
                    if (-not $s) { $out += ('✗ 服务 ' + $sn + ' 不存在，系统音频组件可能缺失'); continue }
                    $out += ('服务 ' + $sn + ' 原状态 = ' + $s.Status + ' / ' + $s.StartType)
                    try {
                        if ($s.StartType -ne 'Automatic') { Set-Service -Name $sn -StartupType Automatic -ErrorAction Stop }
                        Restart-Service -Name $sn -Force -ErrorAction Stop
                        Start-Sleep -Milliseconds 500
                    } catch {
                        $out += ('   ✗ 重启失败：' + $_.Exception.Message)
                        continue
                    }
                    $n = Get-Service -Name $sn
                    $out += ('   现在状态 = ' + $n.Status + ' / ' + $n.StartType)
                }
                Start-Sleep -Milliseconds 800
                $rows = @(Refresh-SndList)
                $o = @($rows | Where-Object { $_.Flow -eq 'Render' -and $_.IsDefault })
                $i = @($rows | Where-Object { $_.Flow -eq 'Capture' -and $_.IsDefault })
                $on = '（空）'; if ($o.Count -gt 0) { $on = $o[0].Name + '（' + (Snd-StateText $o[0].State) + '）' }
                $inn = '（空）'; if ($i.Count -gt 0) { $inn = $i[0].Name + '（' + (Snd-StateText $i[0].State) + '）' }
                $out += ('回读：默认输出 ' + $on + '；默认输入 ' + $inn)
                $allRun = $true
                foreach ($sn in @('AudioEndpointBuilder', 'Audiosrv')) {
                    $x = Get-Service -Name $sn -ErrorAction SilentlyContinue
                    if (-not $x -or $x.Status -ne 'Running') { $allRun = $false }
                }
                if ($allRun) { $out += '结论：音频服务全部 Running，通道列表已重新枚举 ✓' } else { $out += '结论：有服务没起来，请重启电脑再看' }
                return @($out)
            } }

        'sndall'   = @{ Name = '一键修好声卡通道'; Admin = $true; Danger = $true
            Hint = '依次执行：启用被禁用的音频设备 → 重置所有可用通道格式 → 对齐默认输出 → 对齐默认输入 → 重启音频服务 → 全量回读'
            Run = {
                $out = @()
                $out += '【1/5】启用被禁用的音频设备'
                try {
                    $r1 = Repair-AudioEndpoints
                    $out += ('   ' + $r1)
                } catch { $out += ('   ✗ 出错：' + $_.Exception.Message) }

                $out += '【2/5】重置所有可用通道的格式'
                $rows = @(Get-SndEndpoints)
                $act = @($rows | Where-Object { [int]$_.State -eq 1 })
                if ($act.Count -eq 0) {
                    $out += '   没有可用通道，跳过'
                } else {
                    foreach ($r in $act) {
                        $hr = [ND.AudioProbe]::ResetFormat($r.Id)
                        $out += ('   ' + $r.Dir + '　' + $r.Name + '：' + $(if ($hr -eq '0x00000000') { '已重置为设备默认' } else { '重置失败 ' + $hr }))
                    }
                }

                $out += '【3/5】对齐默认输出'
                foreach ($l in @(Invoke-SndAlignDefault 'Render' '输出')) { $out += ('   ' + $l) }
                $out += '【4/5】对齐默认输入'
                foreach ($l in @(Invoke-SndAlignDefault 'Capture' '输入')) { $out += ('   ' + $l) }

                $out += '【5/5】重启音频服务并全量回读'
                foreach ($sn in @('AudioEndpointBuilder', 'Audiosrv')) {
                    try { Restart-Service -Name $sn -Force -ErrorAction Stop } catch { }
                }
                Start-Sleep -Seconds 1
                $rows2 = @(Refresh-SndList)
                $oAct = @($rows2 | Where-Object { $_.Flow -eq 'Render' -and [int]$_.State -eq 1 })
                $iAct = @($rows2 | Where-Object { $_.Flow -eq 'Capture' -and [int]$_.State -eq 1 })
                $do2 = @($rows2 | Where-Object { $_.Flow -eq 'Render' -and $_.IsDefault })
                $di2 = @($rows2 | Where-Object { $_.Flow -eq 'Capture' -and $_.IsDefault })
                $out += ('   可用输出 ' + $oAct.Count + ' 个，可用输入 ' + $iAct.Count + ' 个')
                if ($do2.Count -gt 0) { $out += ('   默认输出 = ' + $do2[0].Name + '（' + (Snd-StateText $do2[0].State) + '，' + (Format-SndFmt $do2[0]) + '）') }
                if ($di2.Count -gt 0) { $out += ('   默认输入 = ' + $di2[0].Name + '（' + (Snd-StateText $di2[0].State) + '，' + (Format-SndFmt $di2[0]) + '）') }
                $good = ($oAct.Count -gt 0 -and $iAct.Count -gt 0 -and $do2.Count -gt 0 -and [int]$do2[0].State -eq 1)
                if ($good) {
                    $out += '结论：输入输出通道已对齐到可用设备，格式回到设备默认，可以再点「声卡体检」复核'
                } else {
                    $out += '结论：还有通道没恢复，多半是硬件没插好或驱动异常，去设备管理器「音频输入和输出」看有没有叹号设备'
                }
                return @($out)
            } }

        'sndpick'  = @{ Name = '设为默认（选中）'; Admin = $true; Danger = $true
            Hint = '把通道列表里选中的那一行设为系统默认（控制台/多媒体/通信三个角色一起设），设完回读确认'
            Run = {
                $out = @()
                if ($sndList.SelectedIndices.Count -eq 0) {
                    $out += '先在通道列表里点一行，再点这个按钮（点完会把它设成系统默认）'
                    return @($out)
                }
                $idx = [int]$sndList.SelectedIndices[0]
                if ($idx -lt 0 -or $idx -ge $Script:SndRows.Count) {
                    $out += '选中的行已经过期，先点一次「声卡体检」刷新列表'
                    return @($out)
                }
                $row = $Script:SndRows[$idx]
                $out += ('选中：' + $row.Dir + '　' + $row.Name + '（' + (Snd-StateText $row.State) + '，' + (Format-SndFmt $row) + '）')
                if ([int]$row.State -ne 1) { $out += '提示：这一行当前不是「可用」状态，设成默认后可能仍然出不了声' }
                $fail = 0
                foreach ($role in @(0, 1, 2)) {
                    $hr = [ND.AudioProbe]::SetDefault($row.Id, [int]$role)
                    if ($hr -ne '0x00000000') { $fail++; $out += ('    role' + $role + ' 设置失败：' + $hr) }
                }
                Start-Sleep -Milliseconds 700
                $after = @(Get-SndEndpoints | Where-Object { $_.Flow -eq $row.Flow -and $_.IsDefault })
                if ($after.Count -gt 0 -and $after[0].Guid -eq $row.Guid) {
                    $out += ('结论：已把默认' + $row.Dir + '设为 ' + $row.Name + '，回读一致 ✓')
                } elseif ($after.Count -gt 0) {
                    if ([int]$row.State -ne 1) {
                        $out += ('结论：没设上 —— 这一行是「' + (Snd-StateText $row.State) + '」，Windows 不接受不可用的设备当默认，系统自己退回了 ' + $after[0].Name + '。先把线插好或把设备启用，再设一次；也可以直接点「对齐默认输出」，它会帮你挑一个可用的')
                    } else {
                        $out += ('结论：没设上，当前默认还是 ' + $after[0].Name + '，可能是被第三方音频软件锁定了（声卡驱动的「自动切换设备」、虚拟声卡、直播软件的监听通道）')
                    }
                } else {
                    $out += '结论：设完了但读不到默认设备，点「重启音频服务」后再看'
                }
                [void](Refresh-SndList)
                return @($out)
            } }

        'sndopen'  = @{ Name = '打开声音设置'; Admin = $false; Danger = $false
            Hint = '打开 Windows 自带的「声音」控制面板，用来核对本程序和系统里的默认设备是不是同一个'
            Run = {
                $out = @()
                $ok = $false
                try { Start-Process 'control' -ArgumentList 'mmsys.cpl,,0'; $ok = $true } catch { }
                if (-not $ok) { try { Start-Process 'ms-settings:sound'; $ok = $true } catch { } }
                if ($ok) { $out += '已打开 Windows 声音控制面板，在「播放」「录制」标签里能看到各个通道和系统默认设备' } else { $out += '打不开声音控制面板，可以手动按 Win+R 输入 mmsys.cpl' }
                $out += '对照方法：这里标「默认」的那一行，应该和声音面板里打绿勾的设备是同一个'
                return @($out)
            } }
    }

    $Script:SndBtnMap = @{}
    $si = 0
    $sndTip = New-Object System.Windows.Forms.ToolTip
    $sndTip.AutoPopDelay = 12000
    $sndTip.InitialDelay = 200
    $sorder = @('sndscan', 'sndefout', 'sndefin', 'sndsvc', 'sndopen', 'sndreset', 'sndpick', 'sndall')
    if ($sorder.Count -ne @($Script:SndTools.Keys).Count -or @($sorder | Where-Object { -not $Script:SndTools.Contains($_) }).Count -gt 0) { $sorder = @($Script:SndTools.Keys) }
    # 版面：只读/安全项占前两行，三个 ⚠ 危险项统一放在第 3 行并排（6 列网格，跨 2 列或 3 列）
    $spos = @(
        @{ C = 0; R = 0; S = 1 }, @{ C = 1; R = 0; S = 1 }, @{ C = 2; R = 0; S = 1 }, @{ C = 3; R = 0; S = 1 },
        @{ C = 0; R = 1; S = 1 }, @{ C = 1; R = 1; S = 1 }, @{ C = 2; R = 1; S = 1 }, @{ C = 3; R = 1; S = 1 }
    )
    foreach ($skey in $sorder) {
        $st = $Script:SndTools[$skey]
        $scap = [string]$st.Name
        if ($st.Danger) { $scap = $scap + '　⚠' }
        $sb = New-Object System.Windows.Forms.Button
        $sb.Text = $scap
        $sb.Tag = $skey
        $sb.Dock = 'Fill'
        $sb.Margin = New-Object System.Windows.Forms.Padding(5, 4, 5, 4)
        $sb.FlatStyle = 'Flat'
        $sb.Cursor = [System.Windows.Forms.Cursors]::Hand
        $sb.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $sb.FlatAppearance.BorderSize = 1
        if ($st.Danger) {
            $sb.BackColor = $btnDngBg
            $sb.ForeColor = $btnDngFg
            $sb.FlatAppearance.BorderColor = $btnDngBd
        } else {
            $sb.BackColor = $btnGrayBg
            $sb.ForeColor = $btnGrayFg
            $sb.FlatAppearance.BorderColor = $btnGrayBd
        }
        $sndTip.SetToolTip($sb, ('实际执行：' + $st.Hint + $(if ($st.Admin) { '　（需要管理员）' } else { '' })))
        $sb.Add_Click({ Invoke-SndTool ([string]$this.Tag) })
        $Script:SndBtnMap[$skey] = $sb
        if ($si -lt $spos.Count) {
            $pp = $spos[$si]
            $sndGrid.SetColumnSpan($sb, [int]$pp.S)
            $sndGrid.Controls.Add($sb, [int]$pp.C, [int]$pp.R)
        } else {
            $sndGrid.SetColumnSpan($sb, 1)
            $sndGrid.Controls.Add($sb, (($si - $spos.Count) % 4), 1)
        }
        $si = $si + 1
    }

    function Invoke-SndTool {
        param([string]$Key)
        if (-not $Script:SndTools.Contains($Key)) { return }
        $st = $Script:SndTools[$Key]
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $C3 = [System.Drawing.Color]::FromArgb(74, 222, 128)
        $C4 = [System.Drawing.Color]::FromArgb(239, 107, 107)
        if ($st.Admin -and -not $Script:IsAdmin) {
            Add-SndText ('✗ ' + $st.Name + '：这个动作要管理员权限。点左侧导航底部「以管理员重启」，重启后再点一次。' + "`r`n`r`n") $C4
            return
        }
        if ($st.Danger) {
            $msg = '「' + $st.Name + '」会直接改动系统音频通道设置。' + [char]13 + [char]10 + [char]13 + [char]10 + '实际执行：' + $st.Hint + [char]13 + [char]10 + [char]13 + [char]10 + '确定现在执行吗？'
            $r = [System.Windows.Forms.MessageBox]::Show($msg, '确认执行', 'YesNo', 'Warning', 'Button2')
            if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
                Add-SndText ('· 已取消：' + $st.Name + '（没有改任何东西）' + "`r`n`r`n") $C2
                return
            }
        }
        $sb = $Script:SndBtnMap[$Key]
        $scap = [string]$sb.Text
        if (-not (Enter-Busy $sb $scap)) { return }
        $Script:SndBusy = $true
        [System.Windows.Forms.Application]::DoEvents()
        Add-SndText ('▶ ' + $st.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        Add-SndText ('   实际执行：' + $st.Hint + "`r`n") $C2
        try {
            $lines = @(& $st.Run)
            foreach ($l in $lines) { Add-SndText ('   ' + [string]$l + "`r`n") $(if ([string]$l -match '^结论：') { $C3 } else { $null }) }
        } catch {
            Add-SndText ('   ✗ 执行出错：' + $_.Exception.Message + "`r`n") $C4
        } finally {
            Exit-Busy $sb $scap
            $Script:SndBusy = $false
        }
        Add-SndText "`r`n"
    }

    $btnSndCopy = New-Object System.Windows.Forms.Button
    $btnSndCopy.Text = '复制结果'
    $btnSndCopy.Location = New-Object System.Drawing.Point(14, 9)
    $btnSndCopy.Size = New-Object System.Drawing.Size(104, 32)
    $btnSndCopy.FlatStyle = 'Flat'
    $btnSndCopy.BackColor = $accent
    $btnSndCopy.ForeColor = [System.Drawing.Color]::White
    $btnSndCopy.FlatAppearance.BorderColor = $accent
    $btnSndCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSndCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnSndCopy.Add_Click({
            try {
                Set-TextSafe $sndOut.Text
                $btnSndCopy.Text = '已复制'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $sndFoot.Controls.Add($btnSndCopy)

    $btnSndClear = New-Object System.Windows.Forms.Button
    $btnSndClear.Text = '清空输出'
    $btnSndClear.Location = New-Object System.Drawing.Point(124, 9)
    $btnSndClear.Size = New-Object System.Drawing.Size(96, 32)
    $btnSndClear.FlatStyle = 'Flat'
    $btnSndClear.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnSndClear.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnSndClear.FlatAppearance.BorderSize = 0
    $btnSndClear.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSndClear.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnSndClear.Add_Click({
            $sndOut.Clear()
            Show-SndIntro
        })
    $sndFoot.Controls.Add($btnSndClear)

    $lblSndLog = New-Object System.Windows.Forms.Label
    $lblSndLog.Text = '执行记录同时写入「LiveDoctor-声卡检测日志.txt」（在系统临时目录）'
    $lblSndLog.Location = New-Object System.Drawing.Point(236, 17)
    $lblSndLog.AutoSize = $true
    $lblSndLog.ForeColor = [System.Drawing.Color]::FromArgb(107, 115, 130)
    $lblSndLog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $sndFoot.Controls.Add($lblSndLog)

    # 自动跟随：每 2 秒比对一次端点签名（state / 声道 / 采样率 / 是否默认），有变化才重建列表，并保留选中行
    $Script:SndBusy = $false
    $sndTimer = New-Object System.Windows.Forms.Timer
    $sndTimer.Interval = 2000
    $sndTimer.Add_Tick({
            if ($Script:SndBusy) { return }
            try {
                if (-not $panelSnd.Visible) { return }
                if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) { return }
            } catch { return }
            try {
                $eps = @(Get-SndEndpoints)
                $sig = Snd-SigOf $eps
                if ($sig -eq $Script:SndSig) { return }
                $old = @($Script:SndRows)
                $oldIds = @($old | ForEach-Object { [string]$_.Id })
                $newIds = @($eps | ForEach-Object { [string]$_.Id })
                $addN = @($newIds | Where-Object { $oldIds -notcontains $_ }).Count
                $delN = @($oldIds | Where-Object { $newIds -notcontains $_ }).Count
                $chgN = 0
                foreach ($e in $eps) {
                    $pv = $old | Where-Object { [string]$_.Id -eq [string]$e.Id } | Select-Object -First 1
                    if ($pv -and ([int]$pv.State -ne [int]$e.State -or [int]$pv.Ch -ne [int]$e.Ch -or [int]$pv.Rate -ne [int]$e.Rate -or [int]$pv.Bits -ne [int]$e.Bits -or [bool]$pv.IsDefault -ne [bool]$e.IsDefault)) { $chgN++ }
                }
                [void](Refresh-SndList -Rows $eps)
                $pp = @()
                if ($addN -gt 0) { $pp += ('新增 ' + $addN + ' 个') }
                if ($delN -gt 0) { $pp += ('移除 ' + $delN + ' 个') }
                if ($chgN -gt 0) { $pp += ('状态变化 ' + $chgN + ' 处') }
                if ($pp.Count -eq 0) { $pp += '格式变化' }
                $sndLiveTip.Text = ('· 设备有变化（' + ($pp -join '、') + '），已自动刷新 ' + (Get-Date).ToString('HH:mm:ss'))
                $sndLiveTip.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
            } catch { }
        })
    try { $form.Add_FormClosed({ try { $sndTimer.Stop() } catch { } }) } catch { }
    $sndTimer.Start()

    function Show-SndIntro {
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        Add-SndText ('声卡检测：8 个按钮，2 个只读 + 6 个真执行，每个改完都立刻回读。' + "`r`n`r`n") $C1
        Add-SndText ('  第 1 行　声卡体检（只读） / 对齐默认输出 / 对齐默认输入 / 重启音频服务' + "`r`n") $C2
        Add-SndText ('  第 2 行　打开声音设置（只读） / 重置端点格式 ⚠ / 设为默认（选中）⚠ / 一键修好声卡通道 ⚠' + "`r`n") $C2
        Add-SndText ('  会动系统的三个 ⚠ 都排在同一排，红底一眼能认出来；别的按钮是灰底。' + "`r`n`r`n") $C2
        Add-SndText ('  · 列表每 2 秒自动跟一次：拔插耳机、换声卡、被别的软件抢走默认设备，都不用再手点刷新；正在执行动作时自动暂停。' + "`r`n") $C2
        Add-SndText ('  · 「对齐默认输出/输入」= 把系统的默认设备指到真正在用的那个通道（名字带耳机/扬声器的可用设备优先），' + "`r`n") $C2
        Add-SndText ('    解决直播软件压根拿不到声音、或者声音去了 HDMI 却没去耳机。' + "`r`n") $C2
        Add-SndText ('  · 「重置端点格式」= 把每个通道的采样率/声道数重置成设备出厂默认值。第三方软件把格式改成 1 声道 8kHz' + "`r`n") $C2
        Add-SndText ('    这类怪值后会出现「只有一边有声」「一说话就卡」，「重置端点格式」就是把它拉回正常。' + "`r`n") $C2
        Add-SndText ('  · 硬件不支持的格式系统会直接拒绝，所以这里不硬塞 48kHz，而是回到设备自己的默认值——这才是真正"跟电脑一致"。' + "`r`n") $C2
        Add-SndText ('  · 建议顺序：先「声卡体检」看结论 → 按结论点修复 → 再「声卡体检」复核。' + "`r`n`r`n") $C2
    }

    function Show-SndView {
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        $panelSnd.Visible = $true
        $panelSnd.BringToFront()
        Set-NavActive $btnSndCheck
        if ($sndOut.TextLength -eq 0) { Show-SndIntro }
        if ($sndList.Items.Count -eq 0) { try { [void](Refresh-SndList) } catch { } }
        $sndOut.SelectionStart = 0
        $sndOut.ScrollToCaret()
    }

    # ================= 系统清理（v1.9.3）：临时文件 + C 盘垃圾，全部真删 + 回读 =================
    $panelClean = New-Object System.Windows.Forms.Panel
    $panelClean.Dock = 'Fill'
    $panelClean.BackColor = $bgColor
    $panelClean.Visible = $false
    $form.Controls.Add($panelClean)
    $form.Controls.SetChildIndex($panelClean, 0)

    $cleanTop = New-Object System.Windows.Forms.Panel
    $cleanTop.Dock = 'Top'
    $cleanTop.Height = 80
    $cleanTop.BackColor = $cardColor
    $panelClean.Controls.Add($cleanTop)

    $cleanTitle = New-Object System.Windows.Forms.Label
    $cleanTitle.Text = '系统清理　·　临时文件与 C 盘垃圾，先扫再清，清完回读'
    $cleanTitle.Location = New-Object System.Drawing.Point(16, 8)
    $cleanTitle.AutoSize = $true
    $cleanTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $cleanTitle.ForeColor = [System.Drawing.Color]::FromArgb(236, 239, 245)
    $cleanTop.Controls.Add($cleanTitle)

    $cleanSub = New-Object System.Windows.Forms.Label
    $cleanSub.Text = '上面三行只看不删、或只清临时文件缓存；最下面一排带 ⚠ 的会删东西或改系统设置，绿的是只清临时文件的一键安全清理'
    $cleanSub.Location = New-Object System.Drawing.Point(17, 36)
    $cleanSub.AutoSize = $true
    $cleanSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $cleanSub.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $cleanTop.Controls.Add($cleanSub)

    $cleanAdminTip = New-Object System.Windows.Forms.Label
    if ($Script:IsAdmin) {
        $cleanAdminTip.Text = '当前：管理员权限 ✓ 全部清理动作都能执行'
        $cleanAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
    } else {
        $cleanAdminTip.Text = '当前：普通权限 ✗ Windows 目录与回收站清不了，先点左下「以管理员重启」'
        $cleanAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
    }
    $cleanAdminTip.Location = New-Object System.Drawing.Point(17, 58)
    $cleanAdminTip.AutoSize = $true
    $cleanAdminTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $cleanTop.Controls.Add($cleanAdminTip)

    $cleanGrid = New-Object System.Windows.Forms.TableLayoutPanel
    $cleanGrid.Dock = 'Fill'
    $cleanGrid.BackColor = $bgColor
    $cleanGrid.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 4)
    $cleanGrid.ColumnCount = 3
    $cleanGrid.RowCount = 3
    $cleanGrid.CellBorderStyle = 'None'
    for ($ci = 0; $ci -lt 3; $ci++) { $cleanGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 33.3))) | Out-Null }
    for ($ri = 0; $ri -lt 3; $ri++) { $cleanGrid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 33.3))) | Out-Null }
    # 上半：安全的清理动作（3 列）；下半：带 ⚠ / 一键安全（红绿同排）
    $cleanBtns = New-Object System.Windows.Forms.TableLayoutPanel
    $cleanBtns.Dock = 'Top'
    $cleanBtns.Height = 212
    $cleanBtns.ColumnCount = 1
    $cleanBtns.RowCount = 2
    $cleanBtns.BackColor = $bgColor
    $cleanBtns.CellBorderStyle = 'None'
    $cleanBtns.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$cleanBtns.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$cleanBtns.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 154)))
    [void]$cleanBtns.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 58)))
    $cleanBtns.Controls.Add($cleanGrid, 0, 0)

    $cleanDanger = New-Object System.Windows.Forms.TableLayoutPanel
    $cleanDanger.Dock = 'Fill'
    $cleanDanger.BackColor = $bgColor
    $cleanDanger.Padding = New-Object System.Windows.Forms.Padding(12, 2, 12, 8)
    $cleanDanger.ColumnCount = 5
    $cleanDanger.RowCount = 1
    $cleanDanger.CellBorderStyle = 'None'
    for ($ci = 0; $ci -lt 5; $ci++) { $cleanDanger.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 20))) | Out-Null }
    [void]$cleanDanger.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $cleanBtns.Controls.Add($cleanDanger, 0, 1)
    $panelClean.Controls.Add($cleanBtns)

    $cleanOut = New-Object System.Windows.Forms.RichTextBox
    $cleanOut.Dock = 'Fill'
    $cleanOut.ReadOnly = $true
    $cleanOut.BorderStyle = 'None'
    $cleanOut.BackColor = $cardColor
    $cleanOut.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $cleanOut.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $cleanOut.WordWrap = $true
    $cleanOut.HideSelection = $false
    $cleanOut.ScrollBars = 'Vertical'
    $cleanOut.DetectUrls = $false
    $panelClean.Controls.Add($cleanOut)
    $panelClean.Controls.SetChildIndex($cleanOut, 0)

    $cleanFoot = New-Object System.Windows.Forms.Panel
    $cleanFoot.Dock = 'Bottom'
    $cleanFoot.Height = 50
    $cleanFoot.BackColor = $cardColor
    $panelClean.Controls.Add($cleanFoot)

    $cleanTip = New-Object System.Windows.Forms.ToolTip
    $Script:CleanBtnMap = @{}
    # 日志不能放临时目录 —— 清理动作自己会把 TEMP 清空，连日志一起删掉
    $Script:CleanLogDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'NetworkDoctor'
    if (-not (Test-Path -LiteralPath $Script:CleanLogDir)) { try { New-Item -ItemType Directory -Path $Script:CleanLogDir -Force -ErrorAction Stop | Out-Null } catch { } }
    $Script:CleanLogPath = Join-Path $Script:CleanLogDir 'LiveDoctor-系统清理日志.txt'

    $panelClean.Controls.SetChildIndex($cleanTop, $panelClean.Controls.Count - 1)

    # ---- 通用工具：算大小、格式化、取磁盘、清目录 ----
    function Clean-Bytes {
        param($Path)
        try {
            if (-not $Path) { return [double]0 }
            if ([IO.File]::Exists($Path)) { return [double](New-Object IO.FileInfo($Path)).Length }
            if (-not [IO.Directory]::Exists($Path)) { return [double]0 }
            $sum = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
            if ($null -eq $sum) { return [double]0 }
            return [double]$sum
        } catch { return [double]0 }
    }

    function Clean-Fmt {
        param($B)
        $b0 = [double]$B
        if ($b0 -lt 0) { $b0 = 0 }
        if ($b0 -ge 1073741824) { return ('{0:N2} GB' -f ($b0 / 1073741824)) }
        if ($b0 -ge 1048576) { return ('{0:N1} MB' -f ($b0 / 1048576)) }
        if ($b0 -ge 1024) { return ('{0:N0} KB' -f ($b0 / 1024)) }
        return ('{0:N0} 字节' -f $b0)
    }

    function Clean-FreeSpace {
        try {
            $d = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction Stop
            return [double]$d.FreeSpace
        } catch { return [double]0 }
    }

    function Clean-TotalSpace {
        try {
            $d = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction Stop
            return [double]$d.Size
        } catch { return [double]0 }
    }

    # 删一个目录里的文件（可选按通配符只删某类），返回 删除数 / 字节 / 跳过数
    function Clean-PurgeDir {
        param($Dir, $Filter, $Recurse)
        $res = @{ N = 0; B = [double]0; S = 0; Miss = $true }
        if (-not $Dir) { return $res }
        if (-not (Test-Path -LiteralPath $Dir)) { return $res }
        $res.Miss = $false
        $res.Skip = ''
        $all = @()
        try { $all = @(Get-ChildItem -LiteralPath $Dir -Force -File -ErrorAction SilentlyContinue) } catch { }
        $files = $all
        if ($Filter) { $files = @($all | Where-Object { $_.Name -like $Filter }) }
        $i = 0
        foreach ($f in $files) {
            $i = $i + 1
            $len = [double]0
            try { $len = [double]$f.Length } catch { }
            try {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                $res.N = $res.N + 1
                $res.B = $res.B + $len
            } catch {
                $res.S = $res.S + 1
                if ($res.Skip -eq '') { $res.Skip = $f.Name }
            }
            if (($i % 200) -eq 0) { [System.Windows.Forms.Application]::DoEvents() }
        }
        if ($Recurse) {
            $dirs = @()
            try { $dirs = @(Get-ChildItem -LiteralPath $Dir -Force -Directory -ErrorAction SilentlyContinue) } catch { }
            foreach ($dd in $dirs) {
                try {
                    Remove-Item -LiteralPath $dd.FullName -Recurse -Force -ErrorAction Stop
                    $res.N = $res.N + 1
                } catch { $res.S = $res.S + 1 }
            }
        }
        return $res
    }

    function Clean-PurgeDeep {
        param($Dir)
        $res = @{ N = 0; B = [double]0; S = 0; Miss = $true }
        if (-not $Dir) { return $res }
        if (-not (Test-Path -LiteralPath $Dir)) { return $res }
        $res.Miss = $false
        $size = Clean-Bytes $Dir
        try {
            foreach ($x in @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue)) {
                try { Remove-Item -LiteralPath $x.FullName -Recurse -Force -ErrorAction Stop; $res.N = $res.N + 1 } catch { $res.S = $res.S + 1 }
            }
            $res.B = $size
        } catch { $res.S = $res.S + 1 }
        return $res
    }

    $Script:UserTemp = $env:TEMP
    if (-not $Script:UserTemp) { $Script:UserTemp = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp') }
    if ($Script:UserTemp -like '*~*') { $Script:UserTemp = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp') }
    $Script:WinTemp = Join-Path $env:SystemRoot 'Temp'
    $Script:WuDown = Join-Path $env:SystemRoot 'SoftwareDistribution\Download'
    $Script:ThumbDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\Windows\Explorer'
    $Script:PrefetchDir = Join-Path $env:SystemRoot 'Prefetch'
    $Script:DumpDir = Join-Path $env:SystemRoot 'Minidump'
    $Script:DoCache1 = Join-Path $env:SystemRoot 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache'
    $Script:DoCache2 = Join-Path $env:SystemRoot 'SoftwareDistribution\DeliveryOptimization'

    # ---- 14 个动作：3 个只读 + 9 个清理 + 1 个一键安全清理 ----
    $Script:CleanTools = [ordered]@{

        'cleancheck'    = @{ Name = 'C 盘空间概况'; Admin = $false; Danger = $false; Reboot = $false
            Hint = '只读：C 盘总量 / 可用 / 已用百分比、用户临时目录、Windows 临时目录、休眠文件大小'
            Run = {
                $out = @()
                $tot = Clean-TotalSpace
                $free = Clean-FreeSpace
                $used = $tot - $free
                $pct = 0
                if ($tot -gt 0) { $pct = [int]([Math]::Round(($used / $tot) * 100)) }
                $out += '回读：C 盘 容量 ' + (Clean-Fmt $tot) + '，可用 ' + (Clean-Fmt $free) + '，已用 ' + $pct + '%'
                $out += '回读：用户临时目录 ' + $Script:UserTemp + ' = ' + (Clean-Fmt (Clean-Bytes $Script:UserTemp))
                $out += '回读：Windows 临时目录 ' + $Script:WinTemp + ' = ' + (Clean-Fmt (Clean-Bytes $Script:WinTemp))
                $hb = [double]0
                if ([IO.File]::Exists('C:\hiberfil.sys')) { $hb = Clean-Bytes 'C:\hiberfil.sys' }
                if ($hb -gt 0) { $out += '回读：休眠文件 hiberfil.sys = ' + (Clean-Fmt $hb) + '（关掉休眠能立刻腾出这么多）' }
                else { $out += '回读：休眠文件 hiberfil.sys = 不存在（休眠已经是关的）' }
                if ($pct -ge 90) { $out += '结论：C 盘已经吃紧（已用 ' + $pct + '%），先点「扫描可清理项」看能腾多少' }
                elseif ($pct -ge 75) { $out += '结论：C 盘偏紧（已用 ' + $pct + '%），建议用「一键安全清理」走一轮' }
                else { $out += '结论：C 盘还有余量（已用 ' + $pct + '%），清理属于例行维护' }
                return $out
            } }

        'cleanscan'     = @{ Name = '扫描可清理项'; Admin = $false; Danger = $false; Reboot = $false
            Hint = '只读：逐项量出临时文件 / 更新缓存 / 回收站 / 缩略图 / 预读取 / 转储 / 分发缓存 / 浏览器缓存各占多少'
            Run = {
                $out = @()
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $out += '回读：开始逐项量积压，大目录（回收站、更新缓存）可能要十几秒'
                $items = @(
                    @{ N = '用户临时文件'; P = $Script:UserTemp; K = 'cleantemp' },
                    @{ N = 'Windows 临时文件'; P = $Script:WinTemp; K = 'cleantempwin' },
                    @{ N = 'Windows 更新缓存'; P = $Script:WuDown; K = 'cleanwu' },
                    @{ N = '回收站'; P = 'C:\$Recycle.Bin'; K = 'cleanrecycle' },
                    @{ N = '缩略图与图标缓存'; P = $Script:ThumbDir; K = 'cleanthumb' },
                    @{ N = '预读取 Prefetch'; P = $Script:PrefetchDir; K = 'cleanprefetch' },
                    @{ N = '内存转储文件'; P = $Script:DumpDir; K = 'cleandump' },
                    @{ N = '分发优化缓存'; P = $Script:DoCache1; K = 'cleandelivery' }
                )
                $sum = [double]0
                foreach ($it in $items) {
                    $b = Clean-Bytes $it.P
                    if ($b -gt 0 -and $it.K -ne 'cleandelivery') { $sum = $sum + $b }
                    $line = '   回读：' + $it.N + ' = ' + (Clean-Fmt $b)
                    if ($it.K -eq 'cleandelivery' -and $b -gt 0) { $line = $line + '　（多为 WinSxS 的硬链接，删掉实际腾出的空间会小得多）' }
                    elseif ($b -le 0) { $line = $line + '（没有东西可清，或读不到）' }
                    $out += $line
                    [System.Windows.Forms.Application]::DoEvents()
                }
                $edge = Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data\Default\Cache'
                $chro = Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data\Default\Cache'
                $bE = Clean-Bytes $edge
                $bC = Clean-Bytes $chro
                $out += '   回读：Edge 浏览器缓存 = ' + (Clean-Fmt $bE)
                $out += '   回读：Chrome 浏览器缓存 = ' + (Clean-Fmt $bC)
                $sum = $sum + $bE + $bC
                $dmp = Join-Path $env:SystemRoot 'MEMORY.DMP'
                if (Test-Path -LiteralPath $dmp) { $bD = Clean-Bytes $dmp; $out += '   回读：MEMORY.DMP = ' + (Clean-Fmt $bD); $sum = $sum + $bD }
                $hb = [double]0
                if ([IO.File]::Exists('C:\hiberfil.sys')) { $hb = Clean-Bytes 'C:\hiberfil.sys' }
                if ($hb -gt 0) { $out += '   回读：休眠文件 = ' + (Clean-Fmt $hb) + '（这项要关休眠才放得出来）' }
                $sw.Stop()
                $out += '回读：可清理合计约 ' + (Clean-Fmt $sum) + '（不含休眠文件），用时 ' + [int]$sw.Elapsed.TotalMilliseconds + ' ms'
                if ($sum -ge 1073741824) { $out += '结论：能腾出 1 GB 以上，建议先点「一键安全清理」，再按需清回收站和更新缓存' }
                elseif ($sum -ge 1048576) { $out += '结论：能腾出几百 MB，点「一键安全清理」就够，C 盘紧张时再加清更新缓存与回收站' }
                elseif ($sum -gt 0) { $out += '结论：可清理的东西不多，C 盘紧张的话问题不在垃圾，去看「大文件排行」' }
                else { $out += '结论：几乎没有可清理的东西 —— 这台机器的 C 盘占用主要不是临时文件造成的' }
                return $out
            } }

        'cleanbig'      = @{ Name = '大文件排行'; Admin = $false; Danger = $false; Reboot = $false
            Hint = '只读：扫 C 盘常见目录里 300 MB 以上的单个文件，按大小排前 12 名（限时 45 秒，扫到多少算多少）'
            Run = {
                $out = @()
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $out += '回读：开始扫 300 MB 以上的大文件（只扫用户目录与程序目录，限时 40 秒）'
                $roots = @('C:\Users', 'C:\ProgramData', 'C:\Program Files', 'C:\Program Files (x86)')
                $found = @()
                $seen = @{}
                $cut = $false
                foreach ($r in $roots) {
                    if (-not [IO.Directory]::Exists($r)) { continue }
                    try {
                        Get-ChildItem -LiteralPath $r -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object {
                            if ($sw.Elapsed.TotalSeconds -gt 40) { $cut = $true; break }
                            if ($_.Length -ge 314572800 -and -not $seen.ContainsKey($_.FullName)) {
                                $seen[$_.FullName] = $true
                                $found += $_
                            }
                        }
                    } catch { }
                    [System.Windows.Forms.Application]::DoEvents()
                    if ($cut) { break }
                }
                if ($cut) { $out += '   回读：到 40 秒上限，后面的目录没扫完，结果只含已扫到的部分' }
                $sw.Stop()
                if ($found.Count -eq 0) {
                    $out += '回读：没找到 300 MB 以上的大文件（用时 ' + [int]$sw.Elapsed.TotalSeconds + ' 秒）'
                    $out += '结论：C 盘占用是大量中小文件堆出来的，别指望删单个大文件解决'
                    return $out
                }
                $sorted = @($found | Sort-Object -Property Length -Descending)
                $out += '回读：找到 ' + $sorted.Count + ' 个 300 MB 以上的文件，前 ' + [Math]::Min(12, $sorted.Count) + ' 名：'
                $lim = 12
                if ($sorted.Count -lt $lim) { $lim = $sorted.Count }
                for ($i = 0; $i -lt $lim; $i++) {
                    $mk = ''
                    $nm = [string]$sorted[$i].Name
                    if ($nm -eq 'pagefile.sys' -or $nm -eq 'swapfile.sys' -or $nm -eq 'hiberfil.sys') { $mk = '　（系统文件，删不得）' }
                    $out += '   ' + (Clean-Fmt $sorted[$i].Length) + '　' + $sorted[$i].FullName + $mk
                }
                $sum = [double]0
                foreach ($x in $sorted) { $sum = $sum + [double]$x.Length }
                $out += '回读：这些大文件合计 ' + (Clean-Fmt $sum) + '，用时 ' + [int]$sw.Elapsed.TotalSeconds + ' 秒'
                if ([IO.File]::Exists('C:\hiberfil.sys')) {
                    $out += '   回读：另有休眠文件 C:\hiberfil.sys = ' + (Clean-Fmt (Clean-Bytes 'C:\hiberfil.sys')) + '（想腾出这块就点「关休眠释放休眠文件」）'
                }
                $out += '结论：自己判断哪些不要了 —— 视频/安装包/虚拟机镜像留着就占地方；系统目录里的大文件别乱删，先查清楚是什么'
                return $out
            } }

        'cleantemp'     = @{ Name = '清理临时文件（用户）'; Admin = $false; Danger = $false; Reboot = $false
            Hint = '真删：清空 ' + '%TEMP%' + ' 下的文件与子目录，被程序占用的自动跳过并计数'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $sz0 = Clean-Bytes $Script:UserTemp
                $out += '回读：清理前 ' + $Script:UserTemp + ' = ' + (Clean-Fmt $sz0)
                $r = Clean-PurgeDir $Script:UserTemp $null $true
                $after = Clean-FreeSpace
                $sz1 = Clean-Bytes $Script:UserTemp
                $out += '回读：删除 ' + $r.N + ' 项，跳过 ' + $r.S + ' 项（正在被程序占用，程序关掉再点一次就能清）'
                if ($r.S -gt 0) { $out += '   被占用的举例：' + $r.Skip + ' —— 关掉占着它的程序（浏览器/微信/代理工具）再点一次' }
                $out += '回读：目录 ' + (Clean-Fmt $sz0) + ' → ' + (Clean-Fmt $sz1) + '；C 盘可用 ' + (Clean-Fmt $before) + ' → ' + (Clean-Fmt $after)
                $out += '结论：释放约 ' + (Clean-Fmt ($after - $before)) + '（删掉 ' + (Clean-Fmt $r.B) + ' 的文件）'
                return $out
            } }

        'cleantempwin'  = @{ Name = '清理 Windows 临时'; Admin = $true; Danger = $false; Reboot = $false
            Hint = '真删：清空 C:\Windows\Temp 下的文件与子目录（装软件/更新留下的残渣），需管理员'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $sz0 = Clean-Bytes $Script:WinTemp
                $out += '回读：清理前 ' + $Script:WinTemp + ' = ' + (Clean-Fmt $sz0)
                $r = Clean-PurgeDir $Script:WinTemp $null $true
                $after = Clean-FreeSpace
                $out += '回读：删除 ' + $r.N + ' 项，跳过 ' + $r.S + ' 项（多在系统进程手里，跳过不影响使用）'
                $out += '回读：C 盘可用 ' + (Clean-Fmt $before) + ' → ' + (Clean-Fmt $after) + '（目录现在 ' + (Clean-Fmt (Clean-Bytes $Script:WinTemp)) + '）'
                $out += '结论：释放约 ' + (Clean-Fmt ($after - $before)) + '（删掉 ' + (Clean-Fmt $r.B) + ' 的文件）'
                return $out
            } }

        'cleanthumb'    = @{ Name = '清缩略图缓存'; Admin = $false; Danger = $false; Reboot = $false
            Hint = '真删：删 thumbcache_*.db / iconcache_*.db，被资源管理器占用的会跳过（系统会自动重建，首次看图慢一点）'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $sz0 = Clean-Bytes $Script:ThumbDir
                $r1 = Clean-PurgeDir $Script:ThumbDir 'thumbcache_*.db' $false
                $r2 = Clean-PurgeDir $Script:ThumbDir 'iconcache_*.db' $false
                $after = Clean-FreeSpace
                $out += '回读：缩略图缓存目录 ' + $Script:ThumbDir + ' = ' + (Clean-Fmt $sz0) + ' → ' + (Clean-Fmt (Clean-Bytes $Script:ThumbDir))
                $out += '回读：删除 ' + ($r1.N + $r2.N) + ' 个缓存文件（缩略图 ' + $r1.N + ' 个，图标 ' + $r2.N + ' 个），跳过 ' + ($r1.S + $r2.S) + ' 个'
                if (($r1.N + $r2.N) -eq 0) {
                    $out += '   回读：这个目录里没有 thumbcache_*.db / iconcache_*.db 可删（可能被系统清理过或版本不同）'
                }
                if (($r1.S + $r2.S) -gt 0) { $out += '   被占用的举例：' + $r1.Skip + ' / ' + $r2.Skip + ' —— 任务管理器里重启「Windows 资源管理器」，再点一次就能清掉' }
                $out += '结论：释放约 ' + (Clean-Fmt ($r1.B + $r2.B)) + '（C 盘可用 ' + (Clean-Fmt $before) + ' → ' + (Clean-Fmt $after) + '）'
                return $out
            } }

        'cleanprefetch' = @{ Name = '清预读取 Prefetch'; Admin = $true; Danger = $false; Reboot = $false
            Hint = '真删：删 C:\Windows\Prefetch 下的 .pf 预读取文件（系统会按使用习惯重建，前几次开机略慢）'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $sz0 = Clean-Bytes $Script:PrefetchDir
                $r = Clean-PurgeDir $Script:PrefetchDir '*.pf' $false
                $after = Clean-FreeSpace
                $out += '回读：Prefetch 目录 ' + (Clean-Fmt $sz0) + ' → ' + (Clean-Fmt (Clean-Bytes $Script:PrefetchDir))
                $out += '回读：删除 ' + $r.N + ' 个 .pf 文件，跳过 ' + $r.S + ' 个'
                if ($r.N -eq 0) { $out += '   回读：这台机器的 Prefetch 里没有可删的 .pf 文件（预读取可能已被系统或优化软件禁用），这项清不出东西' }
                $out += '结论：释放约 ' + (Clean-Fmt ($after - $before)) + '；刚清完的几次开机可能稍慢，是正常现象'
                return $out
            } }

        'cleandump'     = @{ Name = '清内存转储文件'; Admin = $true; Danger = $false; Reboot = $false
            Hint = '真删：删 C:\Windows\MEMORY.DMP 与 Minidump 下的蓝屏转储（动辄几 GB，留着只为排查蓝屏）'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $dmp = Join-Path $env:SystemRoot 'MEMORY.DMP'
                $n = 0
                $b = [double]0
                if (Test-Path -LiteralPath $dmp) {
                    $b0 = Clean-Bytes $dmp
                    try { Remove-Item -LiteralPath $dmp -Force -ErrorAction Stop; $n = $n + 1; $b = $b + $b0 } catch { $out += '   回读：MEMORY.DMP 删不掉 → ' + $_.Exception.Message }
                } else { $out += '   回读：没有 MEMORY.DMP（这台机器没留完整转储）' }
                $r = Clean-PurgeDir $Script:DumpDir '*.dmp' $false
                $b = $b + $r.B
                $after = Clean-FreeSpace
                $out += '回读：删除转储文件 ' + ($n + $r.N) + ' 个，跳过 ' + $r.S + ' 个'
                $out += '结论：释放约 ' + (Clean-Fmt ($before - $after)) + '（删掉 ' + (Clean-Fmt $b) + ' 的转储）'
                if (($n + $r.N) -eq 0) { $out += '   注：本来就没转储文件，这项在这台机器上没什么可清' }
                return $out
            } }

        'cleandelivery' = @{ Name = '清分发优化缓存'; Admin = $true; Danger = $false; Reboot = $false
            Hint = '真执行：停 DoSvc → 删 Windows 更新的分发优化缓存两份 → 启回 DoSvc，逐项回读'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $s0 = $null
                try { $s0 = (Get-Service -Name DoSvc -ErrorAction Stop).Status } catch { }
                $out += '回读：DoSvc 服务 调前 = ' + $(if ($s0) { [string]$s0 } else { '（找不到）' })
                try { Stop-Service -Name DoSvc -Force -ErrorAction Stop } catch { $out += '   回读：停 DoSvc 失败 → ' + $_.Exception.Message }
                $r1 = Clean-PurgeDeep $Script:DoCache1
                $r2 = Clean-PurgeDeep $Script:DoCache2
                try { Start-Service -Name DoSvc -ErrorAction Stop } catch { $out += '   回读：启 DoSvc 失败 → ' + $_.Exception.Message }
                $s1 = $null
                try { $s1 = (Get-Service -Name DoSvc -ErrorAction Stop).Status } catch { }
                $after = Clean-FreeSpace
                $out += '回读：DoSvc 服务 调后 = ' + $(if ($s1) { [string]$s1 } else { '（找不到）' })
                $out += '回读：两处缓存删掉 ' + ($r1.N + $r2.N) + ' 项，跳过 ' + ($r1.S + $r2.S) + ' 项'
                $out += '结论：释放约 ' + (Clean-Fmt ($before - $after)) + '（删掉 ' + (Clean-Fmt ($r1.B + $r2.B)) + '）'
                return $out
            } }

        'cleanrecycle'  = @{ Name = '清空回收站'; Admin = $true; Danger = $true; Reboot = $false
            Hint = '真删：清空 C 盘回收站，里面的文件彻底没了，清之前先确认没有还想要的东西'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $rb = 'C:\$Recycle.Bin'
                $sz0 = [double]0
                try { $sz0 = Clean-Bytes $rb } catch { }
                $out += '回读：清理前回收站占用 = ' + (Clean-Fmt $sz0)
                $okMsg = ''
                try {
                    Clear-RecycleBin -DriveLetter C -Force -ErrorAction Stop
                    $okMsg = 'Clear-RecycleBin 执行完成'
                } catch {
                    $out += '   回读：Clear-RecycleBin 报错 → ' + $_.Exception.Message + '（改用直接删回收站目录）'
                    try { Get-ChildItem -LiteralPath $rb -Force -Directory -ErrorAction SilentlyContinue | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
                }
                if ($okMsg) { $out += '   回读：' + $okMsg }
                $after = Clean-FreeSpace
                $out += '回读：回收站现在 ' + (Clean-Fmt (Clean-Bytes $rb)) + '；C 盘可用 ' + (Clean-Fmt $before) + ' → ' + (Clean-Fmt $after)
                $out += '结论：释放约 ' + (Clean-Fmt ($after - $before)) + '；回收站里的东西已经不可恢复'
                return $out
            } }

        'cleanwu'       = @{ Name = '清 Windows 更新缓存'; Admin = $true; Danger = $true; Reboot = $false
            Hint = '真执行：停 wuauserv → 删 SoftwareDistribution\Download 下已下载的补丁包 → 启回 wuauserv'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $s0 = $null
                try { $s0 = (Get-Service -Name wuauserv -ErrorAction Stop).Status } catch { }
                $out += '回读：Windows Update 服务 调前 = ' + $(if ($s0) { [string]$s0 } else { '（找不到）' })
                $sz0 = Clean-Bytes $Script:WuDown
                $out += '回读：Download 目录 ' + (Clean-Fmt $sz0)
                try { Stop-Service -Name wuauserv -Force -ErrorAction Stop } catch { $out += '   回读：停 wuauserv 失败 → ' + $_.Exception.Message }
                $r = Clean-PurgeDir $Script:WuDown $null $true
                try { Start-Service -Name wuauserv -ErrorAction Stop } catch { $out += '   回读：启 wuauserv 失败 → ' + $_.Exception.Message }
                $s1 = $null
                try { $s1 = (Get-Service -Name wuauserv -ErrorAction Stop).Status } catch { }
                $after = Clean-FreeSpace
                $out += '回读：Windows Update 服务 调后 = ' + $(if ($s1) { [string]$s1 } else { '（找不到）' })
                $out += '回读：删除 ' + $r.N + ' 项，跳过 ' + $r.S + ' 项；目录现在 ' + (Clean-Fmt (Clean-Bytes $Script:WuDown))
                $out += '结论：释放约 ' + (Clean-Fmt ($after - $before)) + '；下次检查更新会把需要的补丁重新下回来，不影响系统正常更新'
                return $out
            } }

        'cleanbrowser'  = @{ Name = '清浏览器缓存'; Admin = $false; Danger = $true; Reboot = $false
            Hint = '真删：删 Edge / Chrome / Firefox 的 Cache、Code Cache、GPUCache（不动 Cookies 和登录状态，但要先关浏览器）'
            Run = {
                $out = @()
                $run = @()
                foreach ($pn in @('msedge', 'chrome', 'firefox')) {
                    $c = @(Get-Process -Name $pn -ErrorAction SilentlyContinue).Count
                    if ($c -gt 0) { $run += ($pn + ' × ' + $c) }
                }
                if ($run.Count -gt 0) {
                    $out += '回读：这些浏览器还开着 → ' + ($run -join '、') + '；缓存文件被占用，大部分会被跳过'
                    $out += '   建议：先关掉浏览器再点这个按钮，能清的才清得干净'
                } else {
                    $out += '回读：Edge / Chrome / Firefox 都没在跑，可以放心清'
                }
                $before = Clean-FreeSpace
                $totN = 0
                $totS = 0
                $totB = [double]0
                $subs = @('Cache', 'Code Cache', 'GPUCache', 'ShaderCache', 'GrShaderCache')
                $roots = @(
                    @{ N = 'Edge'; P = (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data') },
                    @{ N = 'Chrome'; P = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data') }
                )
                foreach ($br in $roots) {
                    $profs = @('Default', 'Profile 1', 'Profile 2', 'Profile 3', 'Profile 4')
                    foreach ($pf in $profs) {
                        foreach ($s in $subs) {
                            $p = Join-Path (Join-Path $br.P $pf) $s
                            if (-not (Test-Path -LiteralPath $p)) { continue }
                            $b0 = Clean-Bytes $p
                            $r = Clean-PurgeDeep $p
                            $totN = $totN + $r.N
                            $totS = $totS + $r.S
                            $totB = $totB + $b0
                            [System.Windows.Forms.Application]::DoEvents()
                        }
                    }
                }
                $ffRoot = Join-Path $env:LOCALAPPDATA 'Mozilla\Firefox\Profiles'
                if (Test-Path -LiteralPath $ffRoot) {
                    foreach ($pf in @(Get-ChildItem -LiteralPath $ffRoot -Force -Directory -ErrorAction SilentlyContinue)) {
                        $p = Join-Path $pf.FullName 'cache2'
                        if (Test-Path -LiteralPath $p) {
                            $b0 = Clean-Bytes $p
                            $r = Clean-PurgeDeep $p
                            $totN = $totN + $r.N
                            $totS = $totS + $r.S
                            $totB = $totB + $b0
                        }
                    }
                }
                $after = Clean-FreeSpace
                $out += '回读：删掉 ' + $totN + ' 项缓存，跳过 ' + $totS + ' 项（占用中的）'
                $out += '回读：缓存体积 ' + (Clean-Fmt $totB) + '；C 盘可用 ' + (Clean-Fmt $before) + ' → ' + (Clean-Fmt $after)
                $out += '结论：释放约 ' + (Clean-Fmt ($after - $before)) + '；登录状态和收藏夹没动，只是首次打开网页慢一点'
                return $out
            } }

        'cleanhiber'    = @{ Name = '关休眠释放休眠文件'; Admin = $true; Danger = $true; Reboot = $false
            Hint = '真执行：powercfg /h off 关掉休眠，hiberfil.sys 立刻释放（一般等于内存大小）；关掉后不能休眠，快速启动也失效'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $hb = 'C:\hiberfil.sys'
                $sz0 = [double]0
                if ([IO.File]::Exists($hb)) { $sz0 = Clean-Bytes $hb }
                $out += '回读：关之前 hiberfil.sys = ' + $(if ($sz0 -gt 0) { Clean-Fmt $sz0 } else { '不存在（休眠本来就是关的）' })
                if ($sz0 -le 0) {
                    $out += '结论：休眠已经是关闭状态，这项没东西可释放'
                    return $out
                }
                try {
                    $p1 = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\powercfg.exe') -ArgumentList @('/h', 'off') -NoNewWindow -Wait -PassThru -ErrorAction Stop
                    $out += '回读：powercfg /h off 退出码 = ' + $p1.ExitCode
                } catch {
                    $out += '   回读：执行失败 → ' + $_.Exception.Message
                }
                Start-Sleep -Milliseconds 800
                $after = Clean-FreeSpace
                $still = [IO.File]::Exists($hb)
                $out += '回读：hiberfil.sys 现在 = ' + $(if ($still) { '还在（可能被系统占着，重启后再看）' } else { '已删除' })
                $out += '回读：C 盘可用 ' + (Clean-Fmt $before) + ' → ' + (Clean-Fmt $after)
                $out += '结论：释放约 ' + (Clean-Fmt ($after - $before)) + '；代价是这台机器不能再休眠、也没有快速启动了（想要回来执行 powercfg /h on）'
                return $out
            } }

        'cleanonesafe'  = @{ Name = '一键安全清理'; Admin = $false; Danger = $false; Reboot = $false
            Hint = '真删：连着清用户临时 + Windows 临时 + 缩略图 + 预读取 + 转储 + 分发缓存（不碰回收站、不碰浏览器、不动系统设置）'
            Run = {
                $out = @()
                $before = Clean-FreeSpace
                $out += '回读：开始一键安全清理，逐项执行并回读'
                $steps = @(
                    @{ N = '用户临时文件'; P = $Script:UserTemp; D = $true },
                    @{ N = 'Windows 临时文件'; P = $Script:WinTemp; D = $true },
                    @{ N = '缩略图与图标缓存'; P = $Script:ThumbDir; D = $false; F = @('thumbcache_*.db', 'iconcache_*.db') },
                    @{ N = '预读取 Prefetch'; P = $Script:PrefetchDir; D = $false; F = @('*.pf') },
                    @{ N = '内存转储'; P = $Script:DumpDir; D = $false; F = @('*.dmp') }
                )
                $nb = [double]0
                foreach ($s in $steps) {
                    if (-not (Test-Path -LiteralPath $s.P)) { $out += '   · ' + $s.N + '：目录不存在，跳过'; continue }
                    $b0 = Clean-Bytes $s.P
                    $rn = 0
                    $rs = 0
                    if ($s.D) {
                        $r = Clean-PurgeDir $s.P $null $true
                        $rn = $r.N
                        $rs = $r.S
                    } else {
                        foreach ($ft in @($s.F)) {
                            $r = Clean-PurgeDir $s.P $ft $false
                            $rn = $rn + $r.N
                            $rs = $rs + $r.S
                        }
                    }
                    $b1 = Clean-Bytes $s.P
                    $nb = $nb + ($b0 - $b1)
                    $out += '   · ' + $s.N + '：' + (Clean-Fmt $b0) + ' → ' + (Clean-Fmt $b1) + '（删 ' + $rn + ' 项，跳过 ' + $rs + ' 项）'
                    [System.Windows.Forms.Application]::DoEvents()
                }
                $dmp = Join-Path $env:SystemRoot 'MEMORY.DMP'
                if (Test-Path -LiteralPath $dmp) {
                    $b0 = Clean-Bytes $dmp
                    try { Remove-Item -LiteralPath $dmp -Force -ErrorAction Stop; $out += '   · MEMORY.DMP：' + (Clean-Fmt $b0) + ' → 已删除'; $nb = $nb + $b0 } catch { $out += '   · MEMORY.DMP：删不掉（权限）' }
                }
                if ($Script:IsAdmin) {
                    $b0 = Clean-Bytes $Script:DoCache1
                    $b1 = Clean-Bytes $Script:DoCache2
                    if (($b0 + $b1) -gt 0) {
                        Clean-PurgeDeep $Script:DoCache1 | Out-Null
                        Clean-PurgeDeep $Script:DoCache2 | Out-Null
                        $b2 = Clean-Bytes $Script:DoCache1
                        $b3 = Clean-Bytes $Script:DoCache2
                        $nb = $nb + (($b0 + $b1) - ($b2 + $b3))
                        $out += '   · 分发优化缓存：' + (Clean-Fmt ($b0 + $b1)) + ' → ' + (Clean-Fmt ($b2 + $b3)) + '（多与系统组件共享，实际腾出的可能小于此数）'
                    } else {
                        $out += '   · 分发优化缓存：本来就是空的，跳过'
                    }
                } else {
                    $out += '   · 分发优化缓存：需要管理员，这次跳过了（点左下「以管理员重启」再跑一遍能多清一些）'
                }
                $after = Clean-FreeSpace
                $out += '回读：C 盘可用 ' + (Clean-Fmt $before) + ' → ' + (Clean-Fmt $after)
                $out += '结论：一键安全清理完成，释放约 ' + (Clean-Fmt ($after - $before)) + '（各项目录体积减少合计约 ' + (Clean-Fmt $nb) + '）'
                $out += '   想再多腾点：点「清空回收站」「清 Windows 更新缓存」，还紧就去看「大文件排行」'
                return $out
            } }
    }

    function Show-CleanIntro {
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        Add-CleanText ('系统清理：只管两件事 —— 清临时文件、清 C 盘垃圾。每个按钮点下去都真删，删完回读「清前 → 清后」。' + "`r`n`r`n") $C1
        Add-CleanText ('推荐顺序' + "`r`n") $C1
        Add-CleanText ('  1) 先点「C 盘空间概况」看还剩多少，再点「扫描可清理项」看能腾多少' + "`r`n") $C2
        Add-CleanText ('  2) 不赶时间就点「一键安全清理」，它只碰临时文件和缓存，不动回收站、不改系统设置' + "`r`n") $C2
        Add-CleanText ('  3) 还不够就按需点下面几行：清空回收站、清更新缓存、清浏览器缓存、关休眠' + "`r`n") $C2
        Add-CleanText ('  4) 想找出是谁把 C 盘撑满的，点「大文件排行」' + "`r`n`r`n") $C2
        Add-CleanText ('注意事项' + "`r`n") $C1
        Add-CleanText ('  · 被程序占用的文件删不掉，会跳过并计数 —— 关掉对应程序再点一次就行' + "`r`n") $C2
        Add-CleanText ('  · 带 ⚠ 的会删掉不可恢复的东西（回收站）或改系统设置（关休眠），点之前会弹框确认' + "`r`n") $C2
        Add-CleanText ('  · Windows 目录、回收站、更新缓存这几项要管理员权限' + "`r`n") $C2
        Add-CleanText ('  · 执行记录同时写一份到 ' + $Script:CleanLogPath + "`r`n`r`n") $C2
    }

    function Add-CleanText {
        param($Text, $Color)
        $p0 = $cleanOut.TextLength
        $cleanOut.AppendText($Text)
        if ($Color -ne $null) {
            $cleanOut.Select($p0, $Text.Length)
            $cleanOut.SelectionColor = $Color
            $cleanOut.SelectionLength = 0
        }
        $cleanOut.SelectionStart = $cleanOut.TextLength
        $cleanOut.ScrollToCaret()
        try { [IO.File]::AppendAllText($Script:CleanLogPath, $Text, (New-Object Text.UTF8Encoding($true))) } catch { }
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Invoke-CleanTool {
        param([string]$Key)
        if (-not $Script:CleanTools.Contains($Key)) { return }
        $ct = $Script:CleanTools[$Key]
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $C3 = [System.Drawing.Color]::FromArgb(74, 222, 128)
        $C4 = [System.Drawing.Color]::FromArgb(239, 107, 107)
        if ($ct.Admin -and -not $Script:IsAdmin) {
            Add-CleanText ('✗ ' + $ct.Name + '：这个动作要管理员权限。点左侧导航底部「以管理员重启」，重启后再点一次。' + "`r`n`r`n") $C4
            return
        }
        if ($ct.Danger) {
            $msg = '「' + $ct.Name + '」会真的删掉文件或改系统设置，删了之后没法撤销。' + [char]13 + [char]10 + [char]13 + [char]10 + '实际执行：' + $ct.Hint + [char]13 + [char]10 + [char]13 + [char]10 + '确定现在执行吗？'
            $r = [System.Windows.Forms.MessageBox]::Show($msg, '确认执行', 'YesNo', 'Warning', 'Button2')
            if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
                Add-CleanText ('· 已取消：' + $ct.Name + '（没有删任何东西）' + "`r`n`r`n") $C2
                return
            }
        }
        $cb = $Script:CleanBtnMap[$Key]
        if ($cb -eq $null) { return }
        $ccap = [string]$cb.Text
        if (-not (Enter-Busy $cb $ccap)) { return }
        Add-CleanText ('▶ ' + $ct.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        Add-CleanText ('   实际执行：' + $ct.Hint + "`r`n") $C2
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            $lines = @(& $ct.Run)
            foreach ($l in $lines) {
                $col = $null
                if ([string]$l -match '^\s*结论：') { $col = $C3 }
                Add-CleanText ('   ' + [string]$l + "`r`n") $col
            }
        } catch {
            Add-CleanText ('   ✗ 执行出错：' + $_.Exception.Message + "`r`n") $C4
        } finally {
            $sw.Stop()
            Exit-Busy $cb $ccap
        }
        Add-CleanText ('   用时 ' + [int]$sw.Elapsed.TotalSeconds + ' 秒' + "`r`n`r`n") $C2
    }

    # 显式顺序：前 9 个（只读 + 安全清理）排进 3×3 网格；底下一行先绿（一键安全清理）、再 4 个红（⚠），红的一律压最右
    $corder = @('cleancheck', 'cleanscan', 'cleanbig', 'cleantemp', 'cleantempwin', 'cleanthumb', 'cleanprefetch', 'cleandump', 'cleandelivery', 'cleanonesafe', 'cleanrecycle', 'cleanwu', 'cleanbrowser', 'cleanhiber')
    if ($corder.Count -ne @($Script:CleanTools.Keys).Count -or @($corder | Where-Object { -not $Script:CleanTools.Contains($_) }).Count -gt 0) { $corder = @($Script:CleanTools.Keys) }
    $pi = 0
    foreach ($ckey in $corder) {
        $ct = $Script:CleanTools[$ckey]
        $ccap = [string]$ct.Name
        if ($ct.Danger) { $ccap = $ccap + '　⚠' }
        $cb = New-Object System.Windows.Forms.Button
        $cb.Text = $ccap
        $cb.Tag = $ckey
        $cb.Dock = 'Fill'
        $cb.Margin = New-Object System.Windows.Forms.Padding(5, 3, 5, 3)
        $cb.FlatStyle = 'Flat'
        $cb.Cursor = [System.Windows.Forms.Cursors]::Hand
        $cb.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $cb.FlatAppearance.BorderSize = 1
        if ($ckey -eq 'cleanonesafe') {
            $cb.BackColor = $btnSafeBg
            $cb.ForeColor = $btnSafeFg
            $cb.FlatAppearance.BorderColor = $btnSafeBd
        } elseif ($ct.Danger) {
            $cb.BackColor = $btnDngBg
            $cb.ForeColor = $btnDngFg
            $cb.FlatAppearance.BorderColor = $btnDngBd
        } else {
            $cb.BackColor = $btnGrayBg
            $cb.ForeColor = $btnGrayFg
            $cb.FlatAppearance.BorderColor = $btnGrayBd
        }
        $cleanTip.SetToolTip($cb, ('实际执行：' + $ct.Hint + $(if ($ct.Admin) { '　（需要管理员）' } else { '' })))
        $cb.Add_Click({ Invoke-CleanTool ([string]$this.Tag) })
        $Script:CleanBtnMap[$ckey] = $cb
        if ($pi -lt 9) {
            $cleanGrid.Controls.Add($cb, ($pi % 3), [int][Math]::Floor($pi / 3))
        } else {
            $cleanDanger.Controls.Add($cb, ($pi - 9), 0)
        }
        $pi = $pi + 1
    }

    $btnCleanCopy = New-Object System.Windows.Forms.Button
    $btnCleanCopy.Text = '复制结果'
    $btnCleanCopy.Location = New-Object System.Drawing.Point(14, 9)
    $btnCleanCopy.Size = New-Object System.Drawing.Size(104, 32)
    $btnCleanCopy.FlatStyle = 'Flat'
    $btnCleanCopy.BackColor = $accent
    $btnCleanCopy.ForeColor = [System.Drawing.Color]::White
    $btnCleanCopy.FlatAppearance.BorderColor = $accent
    $btnCleanCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnCleanCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnCleanCopy.Add_Click({
            try {
                Set-TextSafe $cleanOut.Text
                $btnCleanCopy.Text = '已复制'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $cleanFoot.Controls.Add($btnCleanCopy)

    $btnCleanClear = New-Object System.Windows.Forms.Button
    $btnCleanClear.Text = '清空输出'
    $btnCleanClear.Location = New-Object System.Drawing.Point(124, 9)
    $btnCleanClear.Size = New-Object System.Drawing.Size(96, 32)
    $btnCleanClear.FlatStyle = 'Flat'
    $btnCleanClear.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnCleanClear.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnCleanClear.FlatAppearance.BorderSize = 0
    $btnCleanClear.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnCleanClear.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnCleanClear.Add_Click({
            $cleanOut.Clear()
            Show-CleanIntro
        })
    $cleanFoot.Controls.Add($btnCleanClear)

    $btnCleanSave = New-Object System.Windows.Forms.Button
    $btnCleanSave.Text = '导出结果'
    $btnCleanSave.Location = New-Object System.Drawing.Point(226, 9)
    $btnCleanSave.Size = New-Object System.Drawing.Size(96, 32)
    $btnCleanSave.FlatStyle = 'Flat'
    $btnCleanSave.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnCleanSave.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnCleanSave.FlatAppearance.BorderSize = 0
    $btnCleanSave.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnCleanSave.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnCleanSave.Add_Click({
            try {
                $dlg = New-Object System.Windows.Forms.SaveFileDialog
                $dlg.Filter = '文本文件 (*.txt)|*.txt'
                $dlg.FileName = ('系统清理_' + (Get-Date).ToString('yyyyMMdd_HHmm') + '.txt')
                if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                    [IO.File]::WriteAllText($dlg.FileName, $cleanOut.Text, (New-Object Text.UTF8Encoding($true)))
                    $btnCleanSave.Text = '已导出'
                }
            } catch {
                [System.Windows.Forms.MessageBox]::Show('导出失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
        })
    $cleanFoot.Controls.Add($btnCleanSave)

    $btnCleanBack = New-Object System.Windows.Forms.Button
    $btnCleanBack.Text = '返回体检列表'
    $btnCleanBack.Location = New-Object System.Drawing.Point(328, 9)
    $btnCleanBack.Size = New-Object System.Drawing.Size(110, 32)
    $btnCleanBack.FlatStyle = 'Flat'
    $btnCleanBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnCleanBack.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnCleanBack.FlatAppearance.BorderSize = 0
    $btnCleanBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnCleanBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnCleanBack.Add_Click({ Show-MainView })
    $cleanFoot.Controls.Add($btnCleanBack)

    $cleanLogTip = New-Object System.Windows.Forms.Label
    $cleanLogTip.Text = '执行记录另存 [LiveDoctor-系统清理日志.txt]（用户目录 NetworkDoctor）'
    $cleanLogTip.Location = New-Object System.Drawing.Point(452, 16)
    $cleanLogTip.AutoSize = $true
    $cleanLogTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $cleanLogTip.ForeColor = [System.Drawing.Color]::FromArgb(150, 160, 178)
    $cleanFoot.Controls.Add($cleanLogTip)

    function Show-CleanView {
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        $panelClean.Visible = $true
        $panelClean.BringToFront()
        Set-NavActive $btnClean
        if ($cleanOut.TextLength -eq 0) { Show-CleanIntro }
        $cleanOut.SelectionStart = 0
        $cleanOut.ScrollToCaret()
    }

    # ===== 软件卸载（v1.9.4 新增）：列出本机全部软件 → 卸载 → 连它写的注册表与目录一起清 =====
    $Script:SwAll = @()
    $Script:SwSnap = @{}
    $Script:SwUnTime = @{}
    $Script:SwLogDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'NetworkDoctor'
    if (-not (Test-Path -LiteralPath $Script:SwLogDir)) { try { New-Item -ItemType Directory -Path $Script:SwLogDir -Force -ErrorAction Stop | Out-Null } catch { } }
    $Script:SwLogPath = Join-Path $Script:SwLogDir 'LiveDoctor-软件卸载日志.txt'

    $panelUninst = New-Object System.Windows.Forms.Panel
    $panelUninst.Dock = 'Fill'
    $panelUninst.BackColor = $bgColor
    $panelUninst.Visible = $false
    $form.Controls.Add($panelUninst)
    $form.Controls.SetChildIndex($panelUninst, 0)

    # 五段纵向布局（照 Geek Uninstaller 的观感）：标题条 / 软件清单（吃剩余）/ 输出 / 按钮区 / 搜索与状态
    $uninstStack = New-Object System.Windows.Forms.TableLayoutPanel
    $uninstStack.Dock = 'Fill'
    $uninstStack.ColumnCount = 1
    $uninstStack.RowCount = 5
    $uninstStack.BackColor = $bgColor
    $uninstStack.CellBorderStyle = 'None'
    $uninstStack.Margin = New-Object System.Windows.Forms.Padding(0)
    [void]$uninstStack.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$uninstStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 64)))
    [void]$uninstStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$uninstStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 150)))
    [void]$uninstStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 76)))
    [void]$uninstStack.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 84)))
    $panelUninst.Controls.Add($uninstStack)

    $uninstTopWrap = New-Object System.Windows.Forms.Panel
    $uninstTopWrap.Dock = 'Fill'
    $uninstTopWrap.Margin = New-Object System.Windows.Forms.Padding(0)
    $uninstTopWrap.BackColor = $cardColor
    $uninstStack.Controls.Add($uninstTopWrap, 0, 0)

    $uninstTitle = New-Object System.Windows.Forms.Label
    $uninstTitle.Text = '软件卸载　·　列出本机全部软件，卸载时连它写的注册表一起清'
    $uninstTitle.Location = New-Object System.Drawing.Point(16, 6)
    $uninstTitle.AutoSize = $true
    $uninstTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $uninstTitle.ForeColor = [System.Drawing.Color]::FromArgb(236, 239, 245)
    $uninstTopWrap.Controls.Add($uninstTitle)

    $uninstSub = New-Object System.Windows.Forms.Label
    $uninstSub.Text = '程序名称 / 大小 / 安装时间，选中一行再点下面的按钮：看注册表明细 → 卸载 → 扫残留 → 清残留'
    $uninstSub.Location = New-Object System.Drawing.Point(17, 32)
    $uninstSub.AutoSize = $true
    $uninstSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $uninstSub.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $uninstTopWrap.Controls.Add($uninstSub)

    $uninstAdminTip = New-Object System.Windows.Forms.Label
    if ($Script:IsAdmin) {
        $uninstAdminTip.Text = '管理员权限 ✓ 能卸 HKLM 里登记的软件、能删它的注册表项'
        $uninstAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
    } else {
        $uninstAdminTip.Text = '普通权限 ✗ 只能看和扫；卸载与清注册表要管理员，先点左下「以管理员重启」'
        $uninstAdminTip.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
    }
    $uninstAdminTip.Location = New-Object System.Drawing.Point(17, 47)
    $uninstAdminTip.AutoSize = $true
    $uninstAdminTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
    $uninstTopWrap.Controls.Add($uninstAdminTip)

    $swList = New-Object System.Windows.Forms.ListView
    $swList.Dock = 'Fill'
    $swList.Margin = New-Object System.Windows.Forms.Padding(12, 4, 12, 2)
    $swList.View = 'Details'
    $swList.FullRowSelect = $true
    $swList.MultiSelect = $false
    $swList.GridLines = $false
    $swList.HideSelection = $false
    $swList.BorderStyle = 'FixedSingle'
    $swList.HeaderStyle = 'Nonclickable'
    $swList.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    $swList.BackColor = [System.Drawing.Color]::White
    $swList.ForeColor = [System.Drawing.Color]::FromArgb(32, 40, 58)
    [void]$swList.Columns.Add('程序名称', 420)
    [void]$swList.Columns.Add('大小', 100)
    [void]$swList.Columns.Add('安装时间', 160)
    $Script:SwIconCache = @{}
    $ilSw = New-Object System.Windows.Forms.ImageList
    $ilSw.ImageSize = New-Object System.Drawing.Size(16, 16)
    $ilSw.ColorDepth = 'Depth32Bit'
    $swList.SmallImageList = $ilSw
    $uninstStack.Controls.Add($swList, 0, 1)

    $swList.Add_Resize({
            try {
                $w = $swList.ClientSize.Width - 288
                if ($w -lt 260) { $w = 260 }
                $swList.Columns[0].Width = $w
            } catch { }
        })

    $swOut = New-Object System.Windows.Forms.RichTextBox
    $swOut.Dock = 'Fill'
    $swOut.Margin = New-Object System.Windows.Forms.Padding(12, 2, 12, 0)
    $swOut.ReadOnly = $true
    $swOut.BorderStyle = 'None'
    $swOut.BackColor = $cardColor
    $swOut.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $swOut.Font = New-Object System.Drawing.Font('Consolas', 9)
    $swOut.WordWrap = $true
    $swOut.HideSelection = $false
    $swOut.ScrollBars = 'Vertical'
    $swOut.DetectUrls = $false
    $uninstStack.Controls.Add($swOut, 0, 2)

    $uninstGrid = New-Object System.Windows.Forms.TableLayoutPanel
    $uninstGrid.Dock = 'Fill'
    $uninstGrid.Margin = New-Object System.Windows.Forms.Padding(0)
    $uninstGrid.BackColor = $bgColor
    $uninstGrid.Padding = New-Object System.Windows.Forms.Padding(12, 4, 12, 2)
    $uninstGrid.ColumnCount = 3
    $uninstGrid.RowCount = 2
    $uninstGrid.CellBorderStyle = 'None'
    for ($ci = 0; $ci -lt 3; $ci++) { $uninstGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 33.3))) | Out-Null }
    for ($ri = 0; $ri -lt 2; $ri++) { $uninstGrid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 50))) | Out-Null }
    $uninstStack.Controls.Add($uninstGrid, 0, 3)

    $swBar = New-Object System.Windows.Forms.Panel
    $swBar.Dock = 'Fill'
    $swBar.Margin = New-Object System.Windows.Forms.Padding(0)
    $swBar.BackColor = $cardColor
    $uninstStack.Controls.Add($swBar, 0, 4)

    $lblSwSearch = New-Object System.Windows.Forms.Label
    $lblSwSearch.Text = '键入要查找的程序'
    $lblSwSearch.Location = New-Object System.Drawing.Point(18, 10)
    $lblSwSearch.AutoSize = $true
    $lblSwSearch.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $lblSwSearch.ForeColor = [System.Drawing.Color]::FromArgb(120, 132, 150)
    $swBar.Controls.Add($lblSwSearch)

    $tbSwSearch = New-Object System.Windows.Forms.TextBox
    $tbSwSearch.Location = New-Object System.Drawing.Point(150, 6)
    $tbSwSearch.Size = New-Object System.Drawing.Size(300, 26)
    $tbSwSearch.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $tbSwSearch.BorderStyle = 'FixedSingle'
    $swBar.Controls.Add($tbSwSearch)

    $btnSwRefresh = New-Object System.Windows.Forms.Button
    $btnSwRefresh.Text = '重新读取清单'
    $btnSwRefresh.Location = New-Object System.Drawing.Point(466, 4)
    $btnSwRefresh.Size = New-Object System.Drawing.Size(108, 28)
    $btnSwRefresh.FlatStyle = 'Flat'
    $btnSwRefresh.BackColor = $accent
    $btnSwRefresh.ForeColor = [System.Drawing.Color]::White
    $btnSwRefresh.FlatAppearance.BorderColor = $accent
    $btnSwRefresh.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSwRefresh.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $swBar.Controls.Add($btnSwRefresh)

    $lblSwCount = New-Object System.Windows.Forms.Label
    $lblSwCount.Text = '总计 0 个程序　占用空间 —'
    $lblSwCount.Location = New-Object System.Drawing.Point(588, 10)
    $lblSwCount.AutoSize = $true
    $lblSwCount.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $lblSwCount.ForeColor = [System.Drawing.Color]::FromArgb(70, 82, 104)
    $swBar.Controls.Add($lblSwCount)

    $uninstTip = New-Object System.Windows.Forms.ToolTip
    $Script:SwBtnMap = @{}

    $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
    $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $C3 = [System.Drawing.Color]::FromArgb(74, 222, 128)
    $C4 = [System.Drawing.Color]::FromArgb(239, 107, 107)

    function Add-SwText {
        param($Text, $Color)
        $p0 = $swOut.TextLength
        $swOut.AppendText($Text)
        if ($Color -ne $null) {
            $swOut.Select($p0, $Text.Length)
            $swOut.SelectionColor = $Color
            $swOut.SelectionLength = 0
        }
        $swOut.SelectionStart = $swOut.TextLength
        $swOut.ScrollToCaret()
        try { [IO.File]::AppendAllText($Script:SwLogPath, $Text, (New-Object Text.UTF8Encoding($true))) } catch { }
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Show-SwIntro {
        Add-SwText ('软件卸载：先把本机装了什么都列出来，再按「卸载 → 扫残留 → 清残留」的顺序处理。' + "`r`n`r`n") $C1
        Add-SwText ('怎么用' + "`r`n") $C1
        Add-SwText ('  1) 列表里搜出要卸的软件，点一行；点「查看详情」能看到它在注册表里写了什么' + "`r`n") $C2
        Add-SwText ('  2) 点「卸载选中」：调它自己的卸载程序，跟系统「应用和功能」里卸是同一个东西' + "`r`n") $C2
        Add-SwText ('  3) 卸完点「扫描残留」：查它的卸载注册表项、安装目录、AppData/ProgramData 同名目录、快捷方式还在不在' + "`r`n") $C2
        Add-SwText ('  4) 点「清理残留」：只删已卸载软件留下的东西，删除逐条回读确认' + "`r`n") $C2
        Add-SwText ('  5) 图省事就点绿色那个「一键卸载并清残留」：卸完自动扫、弹框确认、删、再回读' + "`r`n`r`n") $C2
        Add-SwText ('说明' + "`r`n") $C1
        Add-SwText ('  · 清单来自注册表三个位置：HKLM 64 位、HKLM\WOW6432Node 32 位、HKCU 当前用户' + "`r`n") $C2
        Add-SwText ('  · 微软补丁、组件子项（SystemComponent、ParentKeyName、KB 编号）不算软件，已经过滤掉' + "`r`n") $C2
        Add-SwText ('  · 应用商店 / MSIX 那一类不在这个清单里，去「设置 → 应用」卸就行，它们没有这类注册表残留' + "`r`n") $C2
        Add-SwText ('  · 「清理残留」只在软件已经卸掉之后才动，还装着的软件它不会碰，避免误删' + "`r`n") $C2
        Add-SwText ('  · 「安装时间」优先取安装目录的创建日期（首次落盘那天）；Edge / Chrome 这类自己更新的软件会把注册表里的' + "`r`n") $C2
        Add-SwText ('     InstallDate 改成最近一次版本更新的日期，直接用它就会天天显示"今天装的"，所以这里以目录日期为准' + "`r`n") $C2
        Add-SwText ('  · 执行记录同时写一份到 ' + $Script:SwLogPath + "`r`n`r`n") $C2
    }

    # 安装日期按 Geek Uninstaller 的样子写成 Nov 29, 2026
    function Sw-DateEn {
        param($d)
        $s = [string]$d
        if ($s -match '^(\d{4})-(\d{2})-(\d{2})$') {
            $ms = @('Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec')
            $mi = [int]$Matches[2]
            if ($mi -ge 1 -and $mi -le 12) { return ($ms[$mi - 1] + ' ' + ([int]$Matches[3]) + ', ' + $Matches[1]) }
        }
        return $s
    }

    # 从注册表 DisplayIcon / UninstallString 里摸出程序图标，摸不到就不显示图标
    function Get-SwIconIndex {
        param($Sw)
        try {
            $p = ''
            if ($Sw.DisplayIcon) { $p = ([string]$Sw.DisplayIcon).Split(',')[0].Trim().Trim('"') }
            if ((-not $p) -or (-not [IO.File]::Exists($p))) {
                if ($Sw.Uninstall) {
                    $sp = Split-SwCommand ([string]$Sw.Uninstall)
                    if ($sp.Exe -and [IO.File]::Exists($sp.Exe)) { $p = $sp.Exe }
                }
            }
            if ((-not $p) -or (-not [IO.File]::Exists($p))) { return -1 }
            $lk = $p.ToLower()
            if ($Script:SwIconCache.ContainsKey($lk)) { return [int]$Script:SwIconCache[$lk] }
            $ic = [System.Drawing.Icon]::ExtractAssociatedIcon($p)
            $bmp0 = $ic.ToBitmap()
            $size = New-Object System.Drawing.Size(16, 16)
            $bmp = New-Object System.Drawing.Bitmap -ArgumentList $bmp0, $size
            $ilSw.Images.Add($bmp)
            $idx = $ilSw.Images.Count - 1
            $Script:SwIconCache[$lk] = $idx
            return $idx
        } catch { return -1 }
    }

    # 底部状态行照 Geek：总计 N 个程序　占用空间 X
    function Update-SwCount {
        $shown = $swList.Items.Count
        $tot = @($Script:SwAll).Count
        $sum = 0
        foreach ($it in $swList.Items) {
            try { $kb = [long]$it.Tag.SizeKB; if ($kb -gt 0) { $sum = $sum + $kb } } catch { }
        }
        $f = ([string]$tbSwSearch.Text).Trim()
        $lbl = '总计 ' + $shown + ' 个程序　　占用空间 ' + (Sw-Fmt ([double]$sum * 1024))
        if ($f) { $lbl = $lbl + '　（筛选自 ' + $tot + ' 个）' }
        $lblSwCount.Text = $lbl
    }
    function Refresh-SwList {
        param([switch]$Silent, [switch]$NoScan)
        $keep = ''
        try { if ($swList.SelectedItems.Count -gt 0) { $keep = [string]$swList.SelectedItems[0].Tag.RegFull } } catch { $keep = '' }
        if (-not $Silent) {
            $lblSwCount.Text = '正在读取注册表…'
            [System.Windows.Forms.Application]::DoEvents()
        }
        $sww = [Diagnostics.Stopwatch]::StartNew()
        $rows = @()
        if ($NoScan) { $rows = @($Script:SwAll) } else { try { $rows = @(Get-InstalledSoftware) } catch { $rows = @() } }
        $sww.Stop()
        $Script:SwAll = $rows
        $filt = ([string]$tbSwSearch.Text).Trim()
        $swList.BeginUpdate()
        try { $swList.Items.Clear() } catch { }
        try {
            foreach ($r in $rows) {
                if ($filt) {
                    $hay = ([string]$r.Name) + ' ' + ([string]$r.Publisher) + ' ' + ([string]$r.Version) + ' ' + ([string]$r.InstallLocation)
                    if (-not ($hay -like ('*' + $filt + '*'))) { continue }
                }
                $it = New-Object System.Windows.Forms.ListViewItem([string]$r.Name)
                if ($r.SizeKB -gt 0) { [void]$it.SubItems.Add((Sw-Fmt ([double]$r.SizeKB * 1024))) } else { [void]$it.SubItems.Add('—') }
                if ($r.InstallDate) { [void]$it.SubItems.Add((Sw-DateEn $r.InstallDate)) } else { [void]$it.SubItems.Add('—') }
                $it.Tag = $r
                $it.ImageIndex = Get-SwIconIndex $r
                [void]$swList.Items.Add($it)
            }
        } catch { }
        $swList.EndUpdate()
        Update-SwCount
        if ($keep) {
            try {
                foreach ($it in $swList.Items) {
                    if ([string]$it.Tag.RegFull -eq $keep) { $it.Selected = $true; $it.Focused = $true; $swList.Focus(); break }
                }
            } catch { }
        }
        if (-not $Silent) {
            Add-SwText ('· 清单已读取：' + @($rows).Count + ' 个软件，用时 ' + [string][int]$sww.Elapsed.TotalSeconds + ' 秒' + "`r`n`r`n") $C2
        }
    }

    function Get-SwSel {
        try {
            if ($swList.SelectedItems.Count -gt 0) { return $swList.SelectedItems[0].Tag }
        } catch { }
        return $null
    }

    function Show-SwDetail {
        param($Sw)
        $v = Get-SwRegValues $Sw.RegFull
        Add-SwText ('▶ 软件详情　' + $Sw.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        Add-SwText ('   显示名　　　　' + $Sw.Name + "`r`n") $C2
        Add-SwText ('   版本　　　　　' + $(if ($Sw.Version) { $Sw.Version } else { '未登记' }) + "`r`n") $C2
        Add-SwText ('   发布者　　　　' + $(if ($Sw.Publisher) { $Sw.Publisher } else { '未登记' }) + "`r`n") $C2
        Add-SwText ('   安装日期　　　' + $(if ($Sw.InstallDate) { (Sw-DateEn $Sw.InstallDate) + '（来源：' + $(if ($Sw.InstallDateFrom) { $Sw.InstallDateFrom } else { '未知' }) + '）' } else { '未登记' }) + "`r`n") $C2
        if ($Sw.SizeKB -gt 0) {
            Add-SwText ('   登记体积　　　' + (Sw-Fmt ([double]$Sw.SizeKB * 1024)) + '（注册表 EstimatedSize）' + "`r`n") $C2
        }
        Add-SwText ('   登记位置　　　' + $Sw.Scope + "`r`n") $C2
        Add-SwText ('   注册表项　　　' + $Sw.RegFull + "`r`n") $C2
        $hasKey = Test-SwRegKey $Sw.RegFull
        if ($hasKey) { Add-SwText ('   注册表项状态　存在 ✓' + "`r`n") $C3 } else { Add-SwText ('   注册表项状态　已不存在（软件应该卸掉了）' + "`r`n") $C3 }
        Add-SwText ('   卸载命令　　　' + $(if ($Sw.Uninstall) { $Sw.Uninstall } else { '未登记（控制面板可能也卸不了）' }) + "`r`n") $C2
        if ($Sw.Quiet) { Add-SwText ('   静默卸载　　　' + $Sw.Quiet + "`r`n") $C2 }
        if ($Sw.InstallLocation) {
            $locOk = [IO.Directory]::Exists($Sw.InstallLocation)
            Add-SwText ('   安装目录　　　' + $Sw.InstallLocation + $(if ($locOk) { '（存在）' } else { '（目录已不存在）' }) + "`r`n") $(if ($locOk) { $C2 } else { $C3 })
        } else {
            Add-SwText ('   安装目录　　　未登记（只能靠卸载命令和同名目录判断）' + "`r`n") $C2
        }
        Add-SwText ("`r`n") $null
        Add-SwText ('   这个软件在注册表里写的值（共 ' + @($v).Count + ' 项）' + "`r`n") $C1
        if (@($v).Count -eq 0) {
            Add-SwText ('     （读不到，注册表项可能已经没了）' + "`r`n") $C2
        } else {
            foreach ($item in $v) {
                $vv = [string]$item.Value
                if ($vv.Length -gt 90) { $vv = $vv.Substring(0, 90) + '…' }
                Add-SwText ('     ' + [string]$item.Name + ' = ' + $vv + "`r`n") $C2
            }
        }
        $dirs = @(Get-SwDirCandidates $Sw)
        Add-SwText ("`r`n") $null
        if (@($dirs).Count -gt 0) {
            Add-SwText ('   磁盘上跟它同名的目录（' + @($dirs).Count + ' 个，清残留会逐条确认）' + "`r`n") $C1
            foreach ($d in $dirs) { Add-SwText ('     ' + $d.Path + '　' + $d.Why + "`r`n") $C2 }
        } else {
            Add-SwText ('   磁盘上没找到同名目录（多半装在别处或自定义路径）' + "`r`n") $C2
        }
        $lnks = @(Get-SwLinkCandidates $Sw)
        if (@($lnks).Count -gt 0) {
            Add-SwText ('   快捷方式（' + @($lnks).Count + ' 个）' + "`r`n") $C1
            foreach ($l in $lnks) { Add-SwText ('     ' + $l.Path + "`r`n") $C2 }
        }
        Add-SwText ("`r`n") $null
        if ($hasKey) {
            Add-SwText ('   结论：这个软件还装着（卸载注册表项在），要卸就点「卸载选中」。' + "`r`n`r`n") $C3
        } else {
            Add-SwText ('   结论：卸载注册表项已经没了，属于卸载后残留 —— 可以用「清理残留」把剩下的目录和快捷方式删掉。' + "`r`n`r`n") $C3
        }
    }

    # 返回 @{HasReg; Dirs} 之类的现场情况，供后续判断
    function Get-SwState {
        param($Sw)
        $hasReg = Test-SwRegKey $Sw.RegFull
        $dirs = @(Get-SwDirCandidates $Sw)
        $lnks = @(Get-SwLinkCandidates $Sw)
        return [PSCustomObject]@{ HasReg = $hasReg; Dirs = $dirs; Links = $lnks }
    }

    function Invoke-SwScan {
        param($Sw)
        $t0 = (Get-Date).ToString('HH:mm:ss')
        if ($Sw -eq $null) {
            Add-SwText ('▶ 全机卸载登记项核查　' + $t0 + "`r`n") $C1
            $all = @($Script:SwAll)
            if (@($all).Count -eq 0) { $all = @(Get-InstalledSoftware) }
            Add-SwText ('   登记项合计 ' + @($all).Count + ' 个' + "`r`n") $C2
            $bad = New-Object System.Collections.ArrayList
            foreach ($r in $all) {
                $why = ''
                if ($r.InstallLocation) {
                    if (-not [IO.Directory]::Exists($r.InstallLocation)) { $why = '登记目录已不存在' }
                }
                if (-not $why) {
                    if ($r.Uninstall -and -not ($r.Uninstall -match '(?i)msiexec')) {
                        $sp = Split-SwCommand $r.Uninstall
                        if ($sp.Exe -and $sp.Exe.Contains('\') -and -not [IO.File]::Exists($sp.Exe)) { $why = '卸载程序文件已不存在' }
                    }
                }
                if ($why) { [void]$bad.Add([PSCustomObject]@{ Sw = $r; Why = $why }) }
            }
            if ($bad.Count -eq 0) {
                Add-SwText ('   没发现「登记了但文件已经不在」的孤儿项，登记表是干净的。' + "`r`n") $C2
                Add-SwText ('   结论：全机 ' + @($all).Count + ' 个登记项，孤儿项 0 个' + "`r`n`r`n") $C3
            } else {
                Add-SwText ('   疑似孤儿项 ' + $bad.Count + ' 个（软件可能已删但注册表登记还在）：' + "`r`n") $C4
                $i = 0
                foreach ($b in $bad) {
                    $i = $i + 1
                    Add-SwText ('     ' + $i + '. ' + $b.Sw.Name + '　' + $b.Why + "`r`n") $C2
                    Add-SwText ('        注册表 ' + $b.Sw.RegFull + "`r`n") $C2
                    if ($b.Sw.InstallLocation) { Add-SwText ('        目录   ' + $b.Sw.InstallLocation + "`r`n") $C2 }
                }
                Add-SwText ('   处理办法：在列表里选中这些项，点「清理残留」——它会删掉这些空壳登记项（删前弹框给你看清单）。' + "`r`n") $C2
                Add-SwText ('   结论：疑似孤儿项 ' + $bad.Count + ' 个 / 登记项 ' + @($all).Count + ' 个' + "`r`n`r`n") $C3
            }
            return
        }
        $st = Get-SwState $Sw
        Add-SwText ('▶ 残留扫描　' + $Sw.Name + '　' + $t0 + "`r`n") $C1
        if ($st.HasReg) {
            Add-SwText ('   卸载注册表项：还在 → ' + $Sw.RegFull + "`r`n") $C4
            Add-SwText ('   这一项还在说明软件没卸干净（或者根本没卸）。先点「卸载选中」再回来扫。' + "`r`n") $C2
        } else {
            Add-SwText ('   卸载注册表项：已不存在 ✓' + "`r`n") $C3
        }
        if (@($st.Dirs).Count -gt 0) {
            Add-SwText ('   磁盘同名目录 ' + @($st.Dirs).Count + ' 个还在：' + "`r`n") $C4
            foreach ($d in $st.Dirs) { Add-SwText ('     ' + $d.Path + '　' + $d.Why + "`r`n") $C2 }
        } else {
            Add-SwText ('   磁盘同名目录：没找到（干净）' + "`r`n") $C3
        }
        if (@($st.Links).Count -gt 0) {
            Add-SwText ('   快捷方式 ' + @($st.Links).Count + ' 个还在：' + "`r`n") $C4
            foreach ($l in $st.Links) { Add-SwText ('     ' + $l.Path + "`r`n") $C2 }
        } else {
            Add-SwText ('   快捷方式：没找到残留' + "`r`n") $C3
        }
        $cnt = 0
        if ($st.HasReg) { $cnt = $cnt + 1 }
        $cnt = $cnt + @($st.Dirs).Count + @($st.Links).Count
        if ($cnt -eq 0) {
            Add-SwText ('   结论：干净，没有残留可清' + "`r`n`r`n") $C3
        } elseif ($st.HasReg) {
            Add-SwText ('   结论：软件还在（登记项在），先卸载；卸完再扫一次' + "`r`n`r`n") $C3
        } else {
            Add-SwText ('   结论：找到残留 ' + $cnt + ' 项，可以点「清理残留」删除（会弹框给你确认清单）' + "`r`n`r`n") $C3
        }
    }

    function Invoke-SwOpenDir {
        param($Sw)
        $cands = @(Get-SwDirCandidates $Sw)
        $target = ''
        if ($Sw.InstallLocation -and [IO.Directory]::Exists($Sw.InstallLocation)) { $target = $Sw.InstallLocation }
        elseif (@($cands).Count -gt 0) { $target = $cands[0].Path }
        if (-not $target) {
            Add-SwText ('· ' + $Sw.Name + '：注册表没登记安装目录，磁盘上也没找到同名目录，没有能打开的文件夹。' + "`r`n`r`n") $C2
            return
        }
        Add-SwText ('▶ 打开安装目录　' + $target + "`r`n") $C1
        try {
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $target + '"') | Out-Null
            Add-SwText ('   已交给资源管理器打开' + "`r`n`r`n") $C2
        } catch {
            Add-SwText ('   ✗ 打开失败：' + $_.Exception.Message + "`r`n`r`n") $C4
        }
    }

    # 真正执行卸载；返回 @{Ran; Code; HasRegAfter; DirsAfter; LinksAfter; Cmd}
    function Do-SwUninstall {
        param($Sw)
        $st0 = Get-SwState $Sw
        $Script:SwSnap[[string]$Sw.RegFull] = $st0
        try { $Script:SwUnTime[[string]$Sw.RegFull] = (Get-Date) } catch { }
        $cmd = [string]$Sw.Quiet
        if (-not $cmd) { $cmd = [string]$Sw.Uninstall }
        if (-not $cmd) {
            Add-SwText ('   ✗ 这个软件没有登记卸载命令（UninstallString 为空），只能去「设置 → 应用」或控制面板里手动卸。' + "`r`n") $C4
            return [PSCustomObject]@{ Ran = $false; HasRegAfter = $st0.HasReg; Dirs = $st0.Dirs; Links = $st0.Links; Cmd = '' }
        }
        $sp = Split-SwCommand $cmd
        $una = [string]$sp.Args
        if ($sp.IsMsi -and -not ($una -match '(?i)/(quiet|passive|qn)')) {
            $una = ($una + ' /passive /norestart').Trim()
        }
        Add-SwText ('   调用卸载程序：' + $sp.Exe + $(if ($una) { ' ' + $una } else { '' }) + "`r`n") $C2
        Add-SwText ('   （如果弹出卸载向导，就在那个窗口里点完；本页会等它结束）' + "`r`n") $C2
        $p = $null
        $w = [Diagnostics.Stopwatch]::StartNew()
        try {
            if ($una) {
                $p = Start-Process -FilePath $sp.Exe -ArgumentList $una -PassThru -ErrorAction Stop
            } else {
                $p = Start-Process -FilePath $sp.Exe -PassThru -ErrorAction Stop
            }
        } catch {
            Add-SwText ('   ✗ 卸载程序没启动起来：' + $_.Exception.Message + "`r`n") $C4
            return [PSCustomObject]@{ Ran = $false; HasRegAfter = $st0.HasReg; Dirs = $st0.Dirs; Links = $st0.Links; Cmd = $cmd }
        }
        $limit = 900
        $timedOut = $false
        while ($true) {
            $ex = $true
            try { $ex = $p.HasExited } catch { $ex = $true }
            if ($ex) { break }
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 300
            if ($w.Elapsed.TotalSeconds -gt $limit) { $timedOut = $true; break }
        }
        $code = -1
        try { $code = [int]$p.ExitCode } catch { $code = -1 }
        $w.Stop()
        if ($timedOut) {
            Add-SwText ('   ! 等待超过 ' + $limit + ' 秒还没结束，可能卸载向导在等你在窗口里点确认。请去那个窗口点完，再点「扫描残留」。' + "`r`n") $C4
        } else {
            Add-SwText ('   卸载程序已结束：退出码 ' + $code + '，用时 ' + [string][int]$w.Elapsed.TotalSeconds + ' 秒' + "`r`n") $C2
        }
        Add-SwText ('   等 3 秒让注册表写完，再回读现场…' + "`r`n") $C2
        for ($i = 0; $i -lt 6; $i++) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 500
        }
        $st1 = Get-SwState $Sw
        if ($st1.HasReg) {
            Add-SwText ('   回读：卸载注册表项仍在 → ' + $Sw.RegFull + "`r`n") $C4
            Add-SwText ('   说明：软件没卸掉，或者卸载只删了文件没清登记。可以先扫残留看看，或去控制面板再卸一次。' + "`r`n") $C2
        } else {
            Add-SwText ('   回读：卸载注册表项已消失 ✓' + "`r`n") $C3
        }
        if (@($st1.Dirs).Count -gt 0) {
            Add-SwText ('   回读：磁盘上还有 ' + @($st1.Dirs).Count + ' 个同名目录（残留）' + "`r`n") $C4
            foreach ($d in $st1.Dirs) { Add-SwText ('     ' + $d.Path + "`r`n") $C2 }
        } else {
            Add-SwText ('   回读：磁盘同名目录已清空 ✓' + "`r`n") $C3
        }
        if (@($st1.Links).Count -gt 0) {
            Add-SwText ('   回读：快捷方式还有 ' + @($st1.Links).Count + ' 个（残留）' + "`r`n") $C4
        } else {
            Add-SwText ('   回读：快捷方式没残留 ✓' + "`r`n") $C3
        }
        return [PSCustomObject]@{ Ran = (-not $timedOut); HasRegAfter = $st1.HasReg; Dirs = $st1.Dirs; Links = $st1.Links; Cmd = $cmd; Timeout = $timedOut }
    }

    # 清理残留：只清「已卸载」的（或刚卸完的）。返回 @{Del; Skip; Fail}
    function Do-SwClean {
        param($Sw, [switch]$Force)
        $res = [PSCustomObject]@{ Reg = 'skip'; Dirs = 0; DirFail = 0; Links = 0; LinkFail = 0; RegFail = 0 }
        $hasReg = Test-SwRegKey $Sw.RegFull
        $justUn = $false
        try {
            $rk = [string]$Sw.RegFull
            if ($Script:SwUnTime.ContainsKey($rk)) {
                if (((Get-Date) - [datetime]$Script:SwUnTime[$rk]).TotalMinutes -lt 30) { $justUn = $true }
            }
        } catch { }
        if ($hasReg -and -not $Force -and -not $justUn) {
            Add-SwText ('   ✗ 这个软件的卸载登记项还在（' + $Sw.RegFull + '），说明它还装着。' + "`r`n") $C4
            Add-SwText ('      为了不误删，这里不动它。要卸就先点「卸载选中」，卸完再清残留。' + "`r`n") $C2
            $res.Reg = 'skip'
            return $res
        }
        $dirs = @()
        if ($Force) { $dirs = @($Sw.Dirs) } else { $dirs = @(Get-SwDirCandidates $Sw) }
        $lnks = @()
        if ($Force) { $lnks = @($Sw.Links) } else { $lnks = @(Get-SwLinkCandidates $Sw) }

        # 先把清单摊给用户看
        $plan = New-Object System.Collections.ArrayList
        if ($hasReg) { [void]$plan.Add('注册表项　' + $Sw.RegFull) }
        foreach ($d in $dirs) {
            if (Test-SwPathSafe $d.Path) { [void]$plan.Add('目录　　　' + $d.Path + '　' + $d.Why) }
        }
        foreach ($l in $lnks) { [void]$plan.Add('快捷方式　' + $l.Path) }
        if ($plan.Count -eq 0) {
            Add-SwText ('   结论：没有需要清理的残留（注册表项在不在：' + $(if ($hasReg) { '在' } else { '不在' }) + '，目录/快捷方式也没找到）' + "`r`n`r`n") $C3
            return $res
        }
        Add-SwText ('   准备删除下列 ' + $plan.Count + ' 项（删完逐条回读）：' + "`r`n") $C1
        foreach ($x in $plan) { Add-SwText ('     ' + $x + "`r`n") $C2 }
        $prev = ''
        foreach ($x in $plan) { if ($prev.Length -lt 900) { $prev = $prev + [char]13 + [char]10 + $x } }
        $r = [System.Windows.Forms.MessageBox]::Show(('要删除 ' + $Sw.Name + ' 留下的 ' + $plan.Count + ' 项残留吗？删了没法撤销。' + [char]13 + [char]10 + [char]13 + [char]10 + '清单：' + $prev), '确认清理残留', 'YesNo', 'Warning', 'Button2')
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
            Add-SwText ('   · 已取消，没有删任何东西' + "`r`n`r`n") $C2
            $res.Reg = 'cancel'
            return $res
        }

        if ($hasReg) {
            $ok = Remove-SwRegKey $Sw.RegFull
            if ($ok -and (-not (Test-SwRegKey $Sw.RegFull))) {
                Add-SwText ('   ✓ 注册表项已删除并回读确认　' + $Sw.RegFull + "`r`n") $C3
                $res.Reg = 'ok'
            } else {
                Add-SwText ('   ✗ 注册表项删不掉（权限不够或已被占用）　' + $Sw.RegFull + "`r`n") $C4
                $res.Reg = 'fail'
                $res.RegFail = 1
            }
        } else {
            Add-SwText ('   · 注册表项本来就不在了，跳过' + "`r`n") $C2
        }

        foreach ($d in $dirs) {
            $path = [string]$d.Path
            if (-not (Test-SwPathSafe $path)) {
                Add-SwText ('   ! 跳过受保护路径　' + $path + "`r`n") $C4
                continue
            }
            if (-not [IO.Directory]::Exists($path)) {
                Add-SwText ('   · 目录已不存在，跳过　' + $path + "`r`n") $C2
                continue
            }
            $before = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue).Count
            try {
                Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
            } catch {
                Add-SwText ('   ! ' + $_.Exception.Message + "`r`n") $C2
            }
            if (-not [IO.Directory]::Exists($path)) {
                Add-SwText ('   ✓ 目录已删除并回读确认　' + $path + '（原有 ' + $before + ' 项）' + "`r`n") $C3
                $res.Dirs = $res.Dirs + 1
            } else {
                $left = @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue).Count
                Add-SwText ('   ✗ 目录没删干净，还剩 ' + $left + ' 项（多半有程序在占用）　' + $path + "`r`n") $C4
                $res.DirFail = $res.DirFail + 1
            }
            [System.Windows.Forms.Application]::DoEvents()
        }

        foreach ($l in $lnks) {
            $path = [string]$l.Path
            if (-not [IO.File]::Exists($path)) {
                Add-SwText ('   · 快捷方式已不存在，跳过　' + $path + "`r`n") $C2
                continue
            }
            try {
                Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            } catch {
                Add-SwText ('   ! ' + $_.Exception.Message + "`r`n") $C2
            }
            if ([IO.File]::Exists($path)) {
                Add-SwText ('   ✗ 快捷方式删不掉　' + $path + "`r`n") $C4
                $res.LinkFail = $res.LinkFail + 1
            } else {
                Add-SwText ('   ✓ 快捷方式已删除并回读确认　' + $path + "`r`n") $C3
                $res.Links = $res.Links + 1
            }
        }
        return $res
    }

    function Invoke-SwUninstall {
        param($Sw)
        Add-SwText ('▶ 卸载　' + $Sw.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        $o = Do-SwUninstall $Sw
        if (-not $o.Ran -and -not $o.Cmd) {
            Add-SwText ("`r`n") $null
            return
        }
        Add-SwText ("`r`n") $null
        if ($o.HasRegAfter) {
            if ($o.Ran) {
                Add-SwText ('   结论：卸载程序跑完了（退出码正常），但卸载登记项还在——很多软件卸完就是不删这条登记。' + "`r`n" + '   下一步：点「清理残留」，或绿色「一键卸载并清残留」，把登记项和剩余目录一起清掉。' + "`r`n`r`n") $C3
            } else {
                Add-SwText ('   结论：卸载程序没跑起来，登记项还在。可以在本页再点一次，或去控制面板卸。' + "`r`n`r`n") $C4
            }
        } elseif ((@($o.Dirs).Count -gt 0) -or (@($o.Links).Count -gt 0)) {
            Add-SwText ('   结论：软件已卸，但还剩 ' + (@($o.Dirs).Count + @($o.Links).Count) + ' 项残留。点「清理残留」或直接点绿色「一键卸载并清残留」。' + "`r`n`r`n") $C3
        } else {
            Add-SwText ('   结论：卸载完成，注册表项、目录、快捷方式都清干净了 ✓' + "`r`n`r`n") $C3
        }
        Refresh-SwList -Silent
    }

    function Invoke-SwClean {
        param($Sw)
        Add-SwText ('▶ 清理残留　' + $Sw.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        $r = Do-SwClean $Sw
        Add-SwText ("`r`n") $null
        if ($r.Reg -eq 'cancel') { Add-SwText ('   结论：已取消' + "`r`n`r`n") $C2; return }
        if ($r.Reg -eq 'skip') { Add-SwText ("`r`n") $null; return }
        $okc = 0
        $failc = 0
        if ($r.Reg -eq 'ok') { $okc = $okc + 1 }
        if ($r.Reg -eq 'fail') { $failc = $failc + 1 }
        $okc = $okc + $r.Dirs + $r.Links
        $failc = $failc + $r.DirFail + $r.LinkFail
        if (($okc -eq 0) -and ($failc -eq 0)) {
            Add-SwText ('   结论：没有残留可清' + "`r`n`r`n") $C3
        } elseif ($failc -eq 0) {
            Add-SwText ('   结论：清掉 ' + $okc + ' 项，全部回读确认，没有失败项 ✓' + "`r`n`r`n") $C3
        } else {
            Add-SwText ('   结论：清掉 ' + $okc + ' 项，失败 ' + $failc + ' 项（看上面标 ✗ 的行，关掉占用程序再试）' + "`r`n`r`n") $C4
        }
        Refresh-SwList -Silent
    }

    function Invoke-SwAio {
        param($Sw)
        Add-SwText ('▶ 一键卸载并清残留　' + $Sw.Name + '　' + (Get-Date).ToString('HH:mm:ss') + "`r`n") $C1
        $o = Do-SwUninstall $Sw
        if (-not $o.Cmd) { Add-SwText ("`r`n") $null; return }
        if (-not $o.Ran) {
            Add-SwText ('   卸载程序没跑起来，为避免误删，这里就停手、不清残留。' + "`r`n" + '   先解决卸载程序的问题（或去控制面板卸），卸掉之后再回来点「清理残留」。' + "`r`n`r`n") $C4
            return
        }
        if (@($o.Dirs).Count -eq 0 -and @($o.Links).Count -eq 0 -and (-not $o.HasRegAfter)) {
            Add-SwText ('   结论：卸载完成，注册表、目录、快捷方式都没残留 ✓' + "`r`n`r`n") $C3
            Refresh-SwList -Silent
            return
        }
        Add-SwText ('   接着清残留…' + "`r`n") $C2
        $fake = [PSCustomObject]@{
            Name = $Sw.Name; RegFull = $Sw.RegFull; Keyword = $Sw.Keyword
            InstallLocation = $Sw.InstallLocation
            Dirs = $o.Dirs; Links = $o.Links
        }
        $r = Do-SwClean $fake -Force
        Add-SwText ("`r`n") $null
        if ($r.Reg -eq 'cancel') { Add-SwText ('   结论：卸载已完成，残留清理被你取消了（可以之后单独点「清理残留」）' + "`r`n`r`n") $C2; Refresh-SwList -Silent; return }
        if ($r.Reg -eq 'skip') { Add-SwText ('   结论：卸载程序跑完了，但这次没动残留（原因见上一行）' + "`r`n`r`n") $C2; Refresh-SwList -Silent; return }
        $failc = $r.DirFail + $r.LinkFail + $(if ($r.Reg -eq 'fail') { 1 } else { 0 })
        $okc = $r.Dirs + $r.Links + $(if ($r.Reg -eq 'ok') { 1 } else { 0 })
        if ($failc -eq 0) {
            Add-SwText ('   结论：卸载 + 清理完成，清掉 ' + $okc + ' 项残留，全部回读确认 ✓' + "`r`n`r`n") $C3
        } else {
            Add-SwText ('   结论：清掉 ' + $okc + ' 项，失败 ' + $failc + ' 项（看上面标 ✗ 的行）' + "`r`n`r`n") $C4
        }
        Refresh-SwList -Silent
    }

    function Invoke-SwTool {
        param([string]$Key)
        if (-not $Script:SwTools.Contains($Key)) { return }
        $st = $Script:SwTools[$Key]
        if ($st.Admin -and -not $Script:IsAdmin) {
            Add-SwText ('✗ ' + $st.Name + '：这个动作要管理员权限。点左侧导航底部「以管理员重启」，重启后再点一次。' + "`r`n`r`n") $C4
            return
        }
        $sel = Get-SwSel
        $needSel = @('swdetail', 'swuninst', 'swclean', 'swaio', 'swopen')
        if (($needSel -contains $Key) -and ($sel -eq $null)) {
            Add-SwText ('· 先在列表里点一行软件，再点「' + $st.Name + '」。' + "`r`n`r`n") $C2
            return
        }
        if ($st.Danger -and $sel -ne $null) {
            $msg = '「' + $st.Name + '」会真的调用卸载程序、删掉注册表项和磁盘文件，删了之后没法撤销。' + [char]13 + [char]10 + [char]13 + [char]10 + '对象：' + $sel.Name + [char]13 + [char]10 + '注册表：' + $sel.RegFull + [char]13 + [char]10 + [char]13 + [char]10 + '确定现在执行吗？'
            $r = [System.Windows.Forms.MessageBox]::Show($msg, '确认执行', 'YesNo', 'Warning', 'Button2')
            if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
                Add-SwText ('· 已取消：' + $st.Name + '（' + $sel.Name + '，什么都没动）' + "`r`n`r`n") $C2
                return
            }
        }
        $b = $Script:SwBtnMap[$Key]
        if ($b -eq $null) { return }
        $cap = [string]$b.Text
        if (-not (Enter-Busy $b $cap)) { return }
        $sww = [Diagnostics.Stopwatch]::StartNew()
        [System.Windows.Forms.Application]::DoEvents()
        try {
            switch ($Key) {
                'swdetail' { Show-SwDetail $sel }
                'swscan' { Invoke-SwScan $sel }
                'swopen' { Invoke-SwOpenDir $sel }
                'swuninst' { Invoke-SwUninstall $sel }
                'swclean' { Invoke-SwClean $sel }
                'swaio' { Invoke-SwAio $sel }
            }
        } catch {
            Add-SwText ('   ✗ 执行出错：' + $_.Exception.Message + "`r`n`r`n") $C4
        } finally {
            $sww.Stop()
            Exit-Busy $b $cap
        }
        Add-SwText ('   用时 ' + [string][int]$sww.Elapsed.TotalSeconds + ' 秒' + "`r`n`r`n") $C2
    }

    # 顺序：第一行只读，第二行两红一绿（危险项统一排最下面那行）
    $Script:SwTools = [ordered]@{
        'swdetail' = @{ Name = '查看详情'; Hint = '显示选中软件的注册表项、写入的全部值、可能的残留目录与快捷方式，只读不动'; Admin = $false; Danger = $false }
        'swscan'   = @{ Name = '扫描残留'; Hint = '不选=核查全机登记项有没有孤儿；选中=查这一项还留着哪些目录/快捷方式/注册表，只读不动'; Admin = $false; Danger = $false }
        'swopen'   = @{ Name = '打开安装目录'; Hint = '打开选中软件的安装目录，找不到就打开同名目录，只读不动'; Admin = $false; Danger = $false }
        'swuninst' = @{ Name = '卸载选中'; Hint = '调用这个软件自己的卸载程序（静默命令优先），等它结束再回读注册表与目录'; Admin = $true; Danger = $true }
        'swclean'  = @{ Name = '清理残留'; Hint = '只清已卸载软件留下的注册表项、同名目录、快捷方式，逐条回读'; Admin = $true; Danger = $true }
        'swaio'    = @{ Name = '一键卸载并清残留'; Hint = '卸载 → 自动扫残留 → 弹框确认 → 删除 → 回读，一条龙'; Admin = $true; Danger = $true }
    }

    $sorder = @('swdetail', 'swscan', 'swopen', 'swaio', 'swuninst', 'swclean')
    $si = 0
    foreach ($sk in $sorder) {
        $st = $Script:SwTools[$sk]
        $cap = [string]$st.Name
        if ($st.Danger -and $sk -ne 'swaio') { $cap = $cap + '　⚠' }
        $sb = New-Object System.Windows.Forms.Button
        $sb.Text = $cap
        $sb.Tag = $sk
        $sb.Dock = 'Fill'
        $sb.Margin = New-Object System.Windows.Forms.Padding(5, 3, 5, 3)
        $sb.FlatStyle = 'Flat'
        $sb.Cursor = [System.Windows.Forms.Cursors]::Hand
        $sb.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $sb.FlatAppearance.BorderSize = 1
        if ($sk -eq 'swaio') {
            $sb.BackColor = $btnSafeBg
            $sb.ForeColor = $btnSafeFg
            $sb.FlatAppearance.BorderColor = $btnSafeBd
        } elseif ($st.Danger) {
            $sb.BackColor = $btnDngBg
            $sb.ForeColor = $btnDngFg
            $sb.FlatAppearance.BorderColor = $btnDngBd
        } else {
            $sb.BackColor = $btnGrayBg
            $sb.ForeColor = $btnGrayFg
            $sb.FlatAppearance.BorderColor = $btnGrayBd
        }
        $uninstTip.SetToolTip($sb, ('实际执行：' + $st.Hint + $(if ($st.Admin) { '　（需要管理员）' } else { '' })))
        $sb.Add_Click({ Invoke-SwTool ([string]$this.Tag) })
        $Script:SwBtnMap[$sk] = $sb
        $uninstGrid.Controls.Add($sb, ($si % 3), [int][Math]::Floor($si / 3))
        $si = $si + 1
    }

    $btnSwCopy = New-Object System.Windows.Forms.Button
    $btnSwCopy.Text = '复制结果'
    $btnSwCopy.Location = New-Object System.Drawing.Point(18, 46)
    $btnSwCopy.Size = New-Object System.Drawing.Size(86, 28)
    $btnSwCopy.FlatStyle = 'Flat'
    $btnSwCopy.BackColor = $accent
    $btnSwCopy.ForeColor = [System.Drawing.Color]::White
    $btnSwCopy.FlatAppearance.BorderColor = $accent
    $btnSwCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSwCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnSwCopy.Add_Click({
            try {
                Set-TextSafe $swOut.Text
                $btnSwCopy.Text = '已复制'
            } catch {
                [System.Windows.Forms.MessageBox]::Show('复制失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
            $btnSwCopy.Text = '复制结果'
        })
    $swBar.Controls.Add($btnSwCopy)

    $btnSwClear = New-Object System.Windows.Forms.Button
    $btnSwClear.Text = '清空输出'
    $btnSwClear.Location = New-Object System.Drawing.Point(110, 46)
    $btnSwClear.Size = New-Object System.Drawing.Size(82, 28)
    $btnSwClear.FlatStyle = 'Flat'
    $btnSwClear.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnSwClear.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnSwClear.FlatAppearance.BorderSize = 0
    $btnSwClear.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSwClear.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnSwClear.Add_Click({ $swOut.Clear(); Show-SwIntro })
    $swBar.Controls.Add($btnSwClear)

    $btnSwSave = New-Object System.Windows.Forms.Button
    $btnSwSave.Text = '导出结果'
    $btnSwSave.Location = New-Object System.Drawing.Point(198, 46)
    $btnSwSave.Size = New-Object System.Drawing.Size(82, 28)
    $btnSwSave.FlatStyle = 'Flat'
    $btnSwSave.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnSwSave.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnSwSave.FlatAppearance.BorderSize = 0
    $btnSwSave.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSwSave.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnSwSave.Add_Click({
            try {
                $dlg = New-Object System.Windows.Forms.SaveFileDialog
                $dlg.Filter = '文本文件 (*.txt)|*.txt|所有文件 (*.*)|*.*'
                $dlg.FileName = ('软件卸载-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.txt')
                if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                    [IO.File]::WriteAllText($dlg.FileName, $swOut.Text, (New-Object Text.UTF8Encoding($true)))
                    $btnSwSave.Text = '已导出'
                }
            } catch {
                [System.Windows.Forms.MessageBox]::Show('导出失败：' + $_.Exception.Message, '提示', 'OK', 'Warning') | Out-Null
            }
            $btnSwSave.Text = '导出结果'
        })
    $swBar.Controls.Add($btnSwSave)

    $btnSwBack = New-Object System.Windows.Forms.Button
    $btnSwBack.Text = '返回体检列表'
    $btnSwBack.Location = New-Object System.Drawing.Point(286, 46)
    $btnSwBack.Size = New-Object System.Drawing.Size(100, 28)
    $btnSwBack.FlatStyle = 'Flat'
    $btnSwBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnSwBack.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $btnSwBack.FlatAppearance.BorderSize = 0
    $btnSwBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnSwBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnSwBack.Add_Click({ Show-MainView })
    $swBar.Controls.Add($btnSwBack)

    $lblSwLog = New-Object System.Windows.Forms.Label
    $lblSwLog.Text = '日志：' + $Script:SwLogPath
    $lblSwLog.Location = New-Object System.Drawing.Point(398, 52)
    $lblSwLog.AutoSize = $true
    $lblSwLog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
    $lblSwLog.ForeColor = [System.Drawing.Color]::FromArgb(150, 160, 178)
    $swBar.Controls.Add($lblSwLog)

    $btnSwRefresh.Add_Click({ Refresh-SwList })
    $tbSwSearch.Add_TextChanged({ try { Refresh-SwList -Silent -NoScan } catch { } })
    $swList.Add_DoubleClick({ Invoke-SwTool 'swdetail' })

    function Show-UninstView {
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        $panelUninst.Visible = $true
        $panelUninst.BringToFront()
        Set-NavActive $btnSwUn
        if ($swOut.TextLength -eq 0) {
            Show-SwIntro
            Refresh-SwList
        }
        $swOut.SelectionStart = 0
        $swOut.ScrollToCaret()
        # 软件清单有时候还按旧高度撑出去，把下面的输出框盖掉；这里按父容器再贴一次
        try {
            $pw0 = $swList.Parent
            $swList.Dock = [System.Windows.Forms.DockStyle]::None
            if ($null -ne $pw0) { $swList.Bounds = New-Object System.Drawing.Rectangle(0, 28, $pw0.ClientSize.Width, [Math]::Max(80, ($pw0.ClientSize.Height - 28))) }
            Add-Content -LiteralPath (Join-Path $env:TEMP 'cntr-ui.log') -Value ('SWFIT1 parent=' + $pw0.GetType().Name + ' pw=' + $pw0.Width + ' ph=' + $pw0.Height + ' lv=' + $swList.Bounds) -Encoding UTF8
            $Script:SwFitTimer = New-Object System.Windows.Forms.Timer
            $Script:SwFitTimer.Interval = 240
            $Script:SwFitTimer.Add_Tick({
                    try {
                        $pwx = $swList.Parent
                        if ($null -ne $pwx) { $swList.Bounds = New-Object System.Drawing.Rectangle(0, 28, $pwx.ClientSize.Width, [Math]::Max(80, ($pwx.ClientSize.Height - 28))) }
                        Add-Content -LiteralPath (Join-Path $env:TEMP 'cntr-ui.log') -Value ('SWFIT2 parent=' + $pwx.Width + 'x' + $pwx.Height + ' lv=' + $swList.Bounds) -Encoding UTF8
                    } catch { }
                    $Script:SwFitTimer.Stop()
                })
            $Script:SwFitTimer.Start()
        } catch { }
    }

    # ================= 检查更新（脚本级热更新） =================
    $Script:UpdOwner = 'fly0130'
    $Script:UpdRepo = 'network-doctor'
    $Script:UpdBranch = 'main'
    $Script:UpdDir = Join-Path $env:LOCALAPPDATA 'NetworkDoctor'
    $Script:UpdFile = Join-Path $Script:UpdDir 'LiveDoctor.ps1'
    $Script:UpdLogPath = Join-Path $env:TEMP 'LiveDoctor-更新日志.txt'
    $Script:UpdLast = $null

    $panelUpd = New-Object System.Windows.Forms.Panel
    $panelUpd.Dock = 'Fill'
    $panelUpd.BackColor = $bgColor
    $panelUpd.Visible = $false
    $form.Controls.Add($panelUpd)
    $form.Controls.SetChildIndex($panelUpd, 0)

    $updTop = New-Object System.Windows.Forms.Panel
    $updTop.Dock = 'Top'
    $updTop.Height = 80
    $updTop.BackColor = $cardColor
    $panelUpd.Controls.Add($updTop)

    $updTitle = New-Object System.Windows.Forms.Label
    $updTitle.Text = '检查更新　·　脚本级热更新，覆盖一个文件，重启就生效'
    $updTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
    $updTitle.ForeColor = [System.Drawing.Color]::FromArgb(24, 32, 48)
    $updTitle.AutoSize = $true
    $updTitle.Location = New-Object System.Drawing.Point(16, 12)
    $updTop.Controls.Add($updTitle)

    $updSub = New-Object System.Windows.Forms.Label
    $updSub.Text = ('当前 v' + $Script:Version + '　·　更新源 github.com/' + $Script:UpdOwner + '/' + $Script:UpdRepo + '　·　只换脚本，不动 exe，出问题删一个文件就能退回去')
    $updSub.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $updSub.ForeColor = [System.Drawing.Color]::FromArgb(108, 118, 136)
    $updSub.AutoSize = $true
    $updSub.Location = New-Object System.Drawing.Point(18, 42)
    $updTop.Controls.Add($updSub)

    $updTip = New-Object System.Windows.Forms.Label
    $updTip.Text = '当前运行：' + $(if ($env:LIVEDOCTOR_SOURCE -like 'external*') { '外置脚本（热更新已生效）' } else { 'exe 内置脚本' })
    $updTip.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $updTip.ForeColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
    $updTip.AutoSize = $true
    $updTip.Location = New-Object System.Drawing.Point(18, 62)
    $updTop.Controls.Add($updTip)

    $updGrid = New-Object System.Windows.Forms.TableLayoutPanel
    $updGrid.Dock = 'Top'
    $updGrid.Height = 116
    $updGrid.BackColor = $bgColor
    $updGrid.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 6)
    $updGrid.ColumnCount = 3
    $updGrid.RowCount = 2
    $updGrid.CellBorderStyle = 'None'
    for ($ci = 0; $ci -lt 3; $ci++) { $updGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 33.3))) | Out-Null }
    for ($ri = 0; $ri -lt 2; $ri++) { $updGrid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 50))) | Out-Null }
    $panelUpd.Controls.Add($updGrid)

    $updOut = New-Object System.Windows.Forms.RichTextBox
    $updOut.Dock = 'Fill'
    $updOut.ReadOnly = $true
    $updOut.BorderStyle = 'None'
    $updOut.BackColor = $cardColor
    $updOut.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $updOut.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $updOut.WordWrap = $true
    $updOut.HideSelection = $false
    $updOut.ScrollBars = 'Vertical'
    $updOut.DetectUrls = $false
    $panelUpd.Controls.Add($updOut)
    $panelUpd.Controls.SetChildIndex($updOut, 0)

    $updFoot = New-Object System.Windows.Forms.Panel
    $updFoot.Dock = 'Bottom'
    $updFoot.Height = 50
    $updFoot.BackColor = $cardColor
    $panelUpd.Controls.Add($updFoot)

    $panelUpd.Controls.SetChildIndex($updTop, $panelUpd.Controls.Count - 1)

    function Add-UpdText {
        param($Text, $Color)
        $p0 = $updOut.TextLength
        $updOut.AppendText($Text)
        if ($Color) {
            $updOut.Select($p0, $Text.Length)
            $updOut.SelectionColor = $Color
            $updOut.SelectionLength = 0
        }
        $updOut.SelectionStart = $updOut.TextLength
        $updOut.ScrollToCaret()
        try { [IO.File]::AppendAllText($Script:UpdLogPath, $Text, (New-Object Text.UTF8Encoding($true))) } catch { }
    }

    function Get-UpdSources {
        $dbg = $env:LIVEDOCTOR_UPDBASE
        if ($dbg) { return @(([string]$dbg).TrimEnd('/') + '/') }
        $raw = 'https://raw.githubusercontent.com/' + $Script:UpdOwner + '/' + $Script:UpdRepo + '/' + $Script:UpdBranch + '/'
        return @(
            $raw,
            ('https://ghproxy.net/' + $raw),
            ('https://raw.gitmirror.com/' + $Script:UpdOwner + '/' + $Script:UpdRepo + '/' + $Script:UpdBranch + '/')
        )
    }

    function Test-UpdNewer {
        param($Remote, $Local)
        try {
            $r0 = [version](([string]$Remote).Trim())
            $l0 = [version](([string]$Local).Trim())
            return ($r0 -gt $l0)
        } catch { return $false }
    }

    function Get-UpdInfo {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 } catch { }
        $fails = @()
        foreach ($b in (Get-UpdSources)) {
            $u = $b + 'version.json'
            try {
                $r1 = Invoke-WebRequest -Uri $u -TimeoutSec 8 -UseBasicParsing -ErrorAction Stop -Headers @{ 'Cache-Control' = 'no-cache'; 'User-Agent' = 'NetworkDoctor/' + $Script:Version }
                $j1 = ([string]$r1.Content) | ConvertFrom-Json
                if ($null -eq $j1 -or -not $j1.version) { $fails += ('  ' + $u + ' → 内容里没有 version 字段'); continue }
                return @{ Ok = $true; Base = $b; Url = $u; Info = $j1; Fails = ($fails -join "`r`n") }
            } catch {
                $fails += ('  ' + $u + ' → ' + $_.Exception.Message)
            }
        }
        return @{ Ok = $false; Base = ''; Url = ''; Info = $null; Fails = ($fails -join "`r`n") }
    }

    function Show-UpdIntro {
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        Add-UpdText ('检查更新（热更新）：程序从 GitHub 拉一个 version.json，发现比本地新就把新脚本下下来，' + "`r`n") $C1
        Add-UpdText ('存到自己的更新目录里，下次启动自动用新版——不用重装、不用替换 exe、不需要管理员。' + "`r`n`r`n") $C1
        Add-UpdText ('  · 只更新脚本（界面、检测项、修复动作全在脚本里），exe 外壳不动，所以更新只要几秒。' + "`r`n") $C2
        Add-UpdText ('  · 新脚本存在这里：' + $Script:UpdFile + "`r`n") $C2
        Add-UpdText ('  · 更新是覆盖写入，旧脚本留一份 .bak；觉得新版不对，点「从内置恢复」就回到 exe 里内置的那版。' + "`r`n") $C2
        Add-UpdText ('  · 下载完会核对 SHA256，对不上就不落盘，避免下到半截文件把程序搞坏。' + "`r`n") $C2
        Add-UpdText ('  · 第一次用请先点「检查更新」；之后每次改版都会告诉你新版本号和改了什么。' + "`r`n`r`n") $C2
    }

    function Invoke-UpdCheck {
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $CG = [System.Drawing.Color]::FromArgb(52, 211, 153)
        $CR = [System.Drawing.Color]::FromArgb(239, 107, 107)
        Add-UpdText ('▶ 检查更新　' + (Get-Date -Format 'HH:mm:ss') + "`r`n") $C1
        Add-UpdText ('   实际执行：依次请求 version.json（GitHub 原站 → ghproxy → gitmirror），首个成功的就用它' + "`r`n") $C2
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $res = Get-UpdInfo
        $sw.Stop()
        if (-not $res.Ok) {
            Add-UpdText ('   回读：三个源都没拿到 version.json（用时 ' + [int]$sw.Elapsed.TotalMilliseconds + ' ms）' + "`r`n") $CR
            if ($res.Fails) { Add-UpdText ($res.Fails + "`r`n") $C2 }
            Add-UpdText ('   结论：检查不了更新 —— 先确认能上网；公司网/校园网常挡 github，换个网络或用手机热点再试' + "`r`n`r`n") $CR
            return
        }
        $Script:UpdLast = $res
        $j = $res.Info
        Add-UpdText ('   回读：源 = ' + $res.Base + '（用时 ' + [int]$sw.Elapsed.TotalMilliseconds + ' ms）' + "`r`n") $C2
        Add-UpdText ('   回读：远端最新 = v' + [string]$j.version + '　发布日期 ' + [string]$j.date + "`r`n") $C2
        Add-UpdText ('   回读：本机当前 = v' + $Script:Version + "`r`n") $C2
        if ($j.notes) { Add-UpdText ('   回读：更新说明 = ' + [string]$j.notes + "`r`n") $C2 }
        if ($j.ps1_file) {
            Add-UpdText ('   回读：脚本文件 = ' + [string]$j.ps1_file + $(if ($j.ps1_sha256) { '　SHA256 已提供，下载后会核对' } else { '　（没给 SHA256，只做完整性检查）' }) + "`r`n") $C2
        }
        if (Test-UpdNewer $j.version $Script:Version) {
            Add-UpdText ('   结论：有新版本 v' + [string]$j.version + ' → 点「立即更新」下载，下完点「重启程序」生效' + "`r`n`r`n") $CG
        } else {
            Add-UpdText ('   结论：已经是最新的（本地 v' + $Script:Version + '，远端 v' + [string]$j.version + '），不用更新' + "`r`n`r`n") $CG
        }
    }

    function Invoke-UpdApply {
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $CG = [System.Drawing.Color]::FromArgb(52, 211, 153)
        $CR = [System.Drawing.Color]::FromArgb(239, 107, 107)
        Add-UpdText ('▶ 立即更新　' + (Get-Date -Format 'HH:mm:ss') + "`r`n") $C1
        $res = $Script:UpdLast
        if ($null -eq $res -or -not $res.Ok) {
            Add-UpdText ('   先查一次远端版本……' + "`r`n") $C2
            $res = Get-UpdInfo
            if (-not $res.Ok) {
                Add-UpdText ('   回读：连 version.json 都拿不到，没法更新' + "`r`n") $CR
                if ($res.Fails) { Add-UpdText ($res.Fails + "`r`n") $C2 }
                Add-UpdText ('   结论：更新失败 —— 网络问题，不是程序问题' + "`r`n`r`n") $CR
                return
            }
            $Script:UpdLast = $res
        }
        $j = $res.Info
        $url = [string]$j.ps1_url
        if (-not $url) { $url = $res.Base + [string]$j.ps1_file }
        if (-not [string]$j.ps1_file -and -not $j.ps1_url) {
            Add-UpdText ('   结论：version.json 里没写 ps1_file / ps1_url，不知道该下哪个文件' + "`r`n`r`n") $CR
            return
        }
        Add-UpdText ('   实际执行：下载 ' + $url + "`r`n") $C2
        $tmp = Join-Path $env:TEMP ('LiveDoctor-update-' + [guid]::NewGuid().ToString('N') + '.ps1')
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            Invoke-WebRequest -Uri $url -TimeoutSec 40 -UseBasicParsing -OutFile $tmp -ErrorAction Stop -Headers @{ 'Cache-Control' = 'no-cache'; 'User-Agent' = 'NetworkDoctor/' + $Script:Version }
        } catch {
            $sw.Stop()
            Add-UpdText ('   回读：下载失败 → ' + $_.Exception.Message + "`r`n") $CR
            Add-UpdText ('   结论：没下成，本地版本原封不动（v' + $Script:Version + '）' + "`r`n`r`n") $CR
            try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch { }
            return
        }
        $sw.Stop()
        $fi = Get-Item -LiteralPath $tmp
        Add-UpdText ('   回读：已下载 ' + $fi.Length + ' 字节，用时 ' + [int]$sw.Elapsed.TotalMilliseconds + ' ms' + "`r`n") $C2

        $ok = $true
        if ($j.ps1_sha256) {
            $h = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLower()
            $want = ([string]$j.ps1_sha256).ToLower().Trim()
            if ($h -eq $want) {
                Add-UpdText ('   回读：SHA256 校验通过 ✓（' + $h.Substring(0, 16) + '…）' + "`r`n") $CG
            } else {
                Add-UpdText ('   回读：SHA256 对不上 ✗　下载 = ' + $h + '　应有 = ' + $want + "`r`n") $CR
                $ok = $false
            }
        }
        if ($ok) {
            $txt = ''
            try { $txt = [IO.File]::ReadAllText($tmp, (New-Object Text.UTF8Encoding($true))) } catch { }
            if ($txt.Length -lt 100000) { Add-UpdText ('   回读：文件只有 ' + $txt.Length + ' 字符，不像完整脚本 ✗' + "`r`n") $CR; $ok = $false }
            elseif (-not $txt.Contains('$Script:Version')) { Add-UpdText ('   回读：文件里找不到 $Script:Version 标记，不像本程序 ✗' + "`r`n") $CR; $ok = $false }
            else {
                $vm = [regex]::Match($txt, "\`$Script:Version\s*=\s*'([^']+)'")
                if ($vm.Success) { Add-UpdText ('   回读：新脚本自称 v' + $vm.Groups[1].Value + "`r`n") $C2 }
            }
        }
        if (-not $ok) {
            try { Remove-Item -LiteralPath $tmp -Force } catch { }
            Add-UpdText ('   结论：这个包不可信，已丢弃；本地版本没动（v' + $Script:Version + '）' + "`r`n`r`n") $CR
            return
        }

        try {
            if (-not (Test-Path -LiteralPath $Script:UpdDir)) { New-Item -ItemType Directory -Path $Script:UpdDir -Force | Out-Null }
            if (Test-Path -LiteralPath $Script:UpdFile) { Copy-Item -LiteralPath $Script:UpdFile -Destination ($Script:UpdFile + '.bak') -Force }
            Copy-Item -LiteralPath $tmp -Destination $Script:UpdFile -Force
            Remove-Item -LiteralPath $tmp -Force
            Add-UpdText ('   回读：已写入 ' + $Script:UpdFile + "`r`n") $CG
            Add-UpdText ('   结论：更新完成 ✓ 现在点「重启程序」就能用上 v' + [string]$j.version + '；' + "`r`n") $CG
            Add-UpdText ('           不重启也行，下次打开软件自动就是新版' + "`r`n`r`n") $CG
        } catch {
            Add-UpdText ('   回读：写入失败 → ' + $_.Exception.Message + "`r`n") $CR
            Add-UpdText ('   结论：更新没落盘（可能是权限或磁盘问题），本地版本仍是 v' + $Script:Version + "`r`n`r`n") $CR
        }
    }

    function Invoke-UpdRollback {
        $C1 = [System.Drawing.Color]::FromArgb(96, 165, 250)
        $C2 = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $CG = [System.Drawing.Color]::FromArgb(52, 211, 153)
        $CR = [System.Drawing.Color]::FromArgb(239, 107, 107)
        Add-UpdText ('▶ 从内置恢复　' + (Get-Date -Format 'HH:mm:ss') + "`r`n") $C1
        Add-UpdText ('   实际执行：删掉外置热更新脚本，让 exe 回到自己肚子里那版' + "`r`n") $C2
        $gone = @()
        if (Test-Path -LiteralPath $Script:UpdFile) {
            try { Remove-Item -LiteralPath $Script:UpdFile -Force; $gone += $Script:UpdFile } catch { Add-UpdText ('   回读：删不掉 → ' + $_.Exception.Message + "`r`n") $CR }
        }
        if (Test-Path -LiteralPath ($Script:UpdFile + '.bak')) {
            try { Remove-Item -LiteralPath ($Script:UpdFile + '.bak') -Force; $gone += ($Script:UpdFile + '.bak') } catch { }
        }
        if ($gone.Count -gt 0) {
            Add-UpdText ('   回读：已删除 ' + $gone.Count + ' 个文件' + "`r`n") $C2
            Add-UpdText ('   结论：已回到内置版 ✓ 重启程序后生效（当前窗口还是外置脚本跑的）' + "`r`n`r`n") $CG
        } else {
            Add-UpdText ('   回读：更新目录里没有外置脚本，本来就在用内置版（v' + $Script:Version + '）' + "`r`n") $C2
            Add-UpdText ('   结论：无需恢复' + "`r`n`r`n") $CG
        }
    }

    function Restart-UpdApp {
        $exe = ''
        try { $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { }
        if (-not $exe -or -not (Test-Path -LiteralPath $exe)) {
            $exe = Join-Path $env:LIVEDOCTOR_ROOT 'CNTR.exe'
        }
        if (-not (Test-Path -LiteralPath $exe)) {
            Add-UpdText ('   结论：找不到 exe 自己的路径，手动关掉再打开就行' + "`r`n") ([System.Drawing.Color]::FromArgb(239, 107, 107))
            return
        }
        Start-Process -FilePath $exe
        $form.Close()
    }

    # 排序规则（全局统一）：查看/回滚这类普通按钮排在前面，同色的一律归到末尾 ——
    # 所以先把「打开更新目录」提到第二排第一个，两个绿色动作（立即更新 / 重启程序生效）放最后两个
    $updBtns = @(
        @{ Text = '检查更新'; Action = 'check' },
        @{ Text = '从内置恢复'; Action = 'rollback' },
        @{ Text = '打开 GitHub 页面'; Action = 'gh' },
        @{ Text = '打开更新目录'; Action = 'dir' },
        @{ Text = '立即更新'; Action = 'apply' },
        @{ Text = '重启程序生效'; Action = 'restart' }
    )
    $ui2 = 0
    foreach ($spec in $updBtns) {
        $b2 = New-Object System.Windows.Forms.Button
        $b2.Text = [string]$spec.Text
        $b2.Tag = [string]$spec.Action
        $b2.Dock = 'Fill'
        $b2.Margin = New-Object System.Windows.Forms.Padding(5, 4, 5, 4)
        $b2.FlatStyle = 'Flat'
        $b2.Cursor = [System.Windows.Forms.Cursors]::Hand
        $b2.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
        $b2.FlatAppearance.BorderSize = 1
        if ($spec.Action -eq 'apply' -or $spec.Action -eq 'restart') {
            $b2.BackColor = $btnSafeBg
            $b2.ForeColor = $btnSafeFg
            $b2.FlatAppearance.BorderColor = $btnSafeBd
        } else {
            $b2.BackColor = $btnGrayBg
            $b2.ForeColor = $btnGrayFg
            $b2.FlatAppearance.BorderColor = $btnGrayBd
        }
        $b2.Add_Click({
            $act = [string]$this.Tag
            $old = $this.Text
            if (-not (Enter-Busy $this $old)) { return }
            try {
                switch ($act) {
                    'check' { Invoke-UpdCheck }
                    'apply' { Invoke-UpdApply }
                    'rollback' { Invoke-UpdRollback }
                    'dir' {
                        if (-not (Test-Path -LiteralPath $Script:UpdDir)) { New-Item -ItemType Directory -Path $Script:UpdDir -Force | Out-Null }
                        Start-Process explorer.exe $Script:UpdDir
                    }
                    'gh' { Start-Process ('https://github.com/' + $Script:UpdOwner + '/' + $Script:UpdRepo + '/releases') }
                    'restart' { Restart-UpdApp }
                }
            } catch {
                Add-UpdText ('   执行异常：' + $_.Exception.Message + "`r`n") ([System.Drawing.Color]::FromArgb(239, 107, 107))
            } finally {
                Exit-Busy $this $old
            }
        })
        $updGrid.Controls.Add($b2, ($ui2 % 3), [int][Math]::Floor($ui2 / 3))
        $ui2++
    }

    $btnUpdCopy = New-Object System.Windows.Forms.Button
    $btnUpdCopy.Text = '复制结果'
    $btnUpdCopy.Location = New-Object System.Drawing.Point(16, 11)
    $btnUpdCopy.Size = New-Object System.Drawing.Size(104, 30)
    $btnUpdCopy.FlatStyle = 'Flat'
    $btnUpdCopy.FlatAppearance.BorderSize = 0
    $btnUpdCopy.BackColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
    $btnUpdCopy.ForeColor = [System.Drawing.Color]::White
    $btnUpdCopy.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnUpdCopy.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnUpdCopy.Add_Click({ Set-TextSafe $updOut.Text })
    $updFoot.Controls.Add($btnUpdCopy)

    $btnUpdClear = New-Object System.Windows.Forms.Button
    $btnUpdClear.Text = '清空输出'
    $btnUpdClear.Location = New-Object System.Drawing.Point(130, 11)
    $btnUpdClear.Size = New-Object System.Drawing.Size(96, 30)
    $btnUpdClear.FlatStyle = 'Flat'
    $btnUpdClear.FlatAppearance.BorderSize = 0
    $btnUpdClear.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnUpdClear.ForeColor = [System.Drawing.Color]::FromArgb(138, 147, 162)
    $btnUpdClear.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnUpdClear.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnUpdClear.Add_Click({ $updOut.Clear() })
    $updFoot.Controls.Add($btnUpdClear)

    $btnUpdSave = New-Object System.Windows.Forms.Button
    $btnUpdSave.Text = '导出结果'
    $btnUpdSave.Location = New-Object System.Drawing.Point(236, 11)
    $btnUpdSave.Size = New-Object System.Drawing.Size(96, 30)
    $btnUpdSave.FlatStyle = 'Flat'
    $btnUpdSave.FlatAppearance.BorderSize = 0
    $btnUpdSave.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnUpdSave.ForeColor = [System.Drawing.Color]::FromArgb(138, 147, 162)
    $btnUpdSave.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnUpdSave.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnUpdSave.Add_Click({
        $dlg = New-Object System.Windows.Forms.SaveFileDialog
        $dlg.Filter = '文本文件|*.txt'
        $dlg.FileName = ('更新记录-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            try { [IO.File]::WriteAllText($dlg.FileName, $updOut.Text, (New-Object Text.UTF8Encoding($true))) } catch { }
        }
    })
    $updFoot.Controls.Add($btnUpdSave)

    $btnUpdBack = New-Object System.Windows.Forms.Button
    $btnUpdBack.Text = '返回体检列表'
    $btnUpdBack.Location = New-Object System.Drawing.Point(342, 11)
    $btnUpdBack.Size = New-Object System.Drawing.Size(110, 30)
    $btnUpdBack.FlatStyle = 'Flat'
    $btnUpdBack.FlatAppearance.BorderSize = 0
    $btnUpdBack.BackColor = [System.Drawing.Color]::FromArgb(23, 26, 33)
    $btnUpdBack.ForeColor = [System.Drawing.Color]::FromArgb(138, 147, 162)
    $btnUpdBack.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $btnUpdBack.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnUpdBack.Add_Click({ Show-MainView })
    $updFoot.Controls.Add($btnUpdBack)

    $lblUpdLog = New-Object System.Windows.Forms.Label
    $lblUpdLog.Text = '执行记录同时写入 [LiveDoctor-更新日志.txt]（在系统临时目录）'
    $lblUpdLog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $lblUpdLog.ForeColor = [System.Drawing.Color]::FromArgb(150, 158, 172)
    $lblUpdLog.AutoSize = $true
    $lblUpdLog.Location = New-Object System.Drawing.Point(462, 18)
    $updFoot.Controls.Add($lblUpdLog)

    function Show-UpdView {
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        $panelUpd.Visible = $true
        $panelUpd.BringToFront()
        Set-NavActive $btnUpd
        if ($updOut.TextLength -eq 0) { Show-UpdIntro }
        $updOut.SelectionStart = 0
        $updOut.ScrollToCaret()
    }

    function Show-DiagView {
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        $panelDiag.Visible = $true
        $panelDiag.BringToFront()
        Set-NavActive $btnDiag
        if ($diagOut.TextLength -eq 0) {
            Set-DiagMode $Script:DiagMode -Silent
            $diagOut.AppendText('诊断修复：上面选一个工具，填好目标，点「开始测试」。共 12 个工具：' + "`r`n`r`n")
            $diagOut.AppendText('  在线 Ping      → 丢包率、平均延迟、抖动（判断这条线稳不稳）' + "`r`n")
            $diagOut.AppendText('  在线 TCPing   → 端口通不通、握手多久（推流口 1935 / 网页 443 最常用）' + "`r`n")
            $diagOut.AppendText('  网站测速       → DNS / TCP / TLS / 首字节 / 下载速度分开计时' + "`r`n")
            $diagOut.AppendText('  路由追踪       → 逐跳看从你家到服务器，哪一段开始变慢' + "`r`n")
            $diagOut.AppendText('  DNS 记录       → 域名解析出哪些地址（A / AAAA / CNAME / MX / TXT / NS）' + "`r`n")
            $diagOut.AppendText('  端口扫描       → 一次测 20 个常用端口，看推流口和网页口到底开不开' + "`r`n")
            $diagOut.AppendText('  SSL 证书       → 证书到期时间、域名是否匹配、系统信不信（网页打不开先查这个）' + "`r`n")
            $diagOut.AppendText('  HTTP 头        → 状态码、跳转目标、服务端、走的哪家 CDN（查被劫持 / 403）' + "`r`n")
            $diagOut.AppendText('  本机连接       → 谁在连、连到哪个 IP、哪个进程占端口（查推流走错线路）' + "`r`n")
            $diagOut.AppendText('  内网扫描       → 本网段在线设备与 MAC（查 IP 冲突、陌生设备蹭网）' + "`r`n")
            $diagOut.AppendText('  MTU 探测       → 找最大不分片包（大包过不去会「网页能开、推流卡」）' + "`r`n")
            $diagOut.AppendText('  域名劫持       → hosts 写死、本机 DNS 与公共 DNS 对照、HTTP 跳转陌生站点一起查' + "`r`n")
        }
    }

    # 四块视图互斥显示：体检列表 / 本机配置 / 本机网络 / 诊断修复
    function Update-MainLvCols {
        try {
            $w = $lv.ClientSize.Width
            if ($w -gt 340) {
                $need = [int]($w - 66 - 72 - 158 - 8)
                if ($need -lt 110) { $need = 110 }
                if ([Math]::Abs($lv.Columns[3].Width - $need) -gt 4) { $lv.Columns[3].Width = $need }
            }
        } catch { }
    }

    function Show-MainView {
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        if (-not $split.Visible) { $split.Visible = $true }
        # 主列表平时藏在分栏里，启动时不可见，所以深色列头要等它第一次露面再补
        try {
            Add-DarkHeader $lv
            [DarkShellForm]::Dark($lv.Handle)
            [DarkShellForm]::HideHeader($lv.Handle)
        } catch { }
        Update-MainLvCols
        Set-NavActive $null
    }

    function Show-SysView {
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if (-not $Script:SysLoaded) {
            $sysLv.Items.Clear()
            $rows = @()
            try { $rows = @(Get-SysInfoRows) } catch { $rows = @() }
            $lastSec = ''
            foreach ($r in $rows) {
                if ($r.S -ne $lastSec) {
                    $lastSec = $r.S
                    $hd = New-Object System.Windows.Forms.ListViewItem(('■ ' + $r.S))
                    [void]$hd.SubItems.Add('')
                    $hd.ForeColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
                    $hd.BackColor = [System.Drawing.Color]::FromArgb(30, 34, 42)
                    [void]$sysLv.Items.Add($hd)
                }
                $it = New-Object System.Windows.Forms.ListViewItem($r.K)
                [void]$it.SubItems.Add($r.V)
                [void]$sysLv.Items.Add($it)
            }
            $Script:SysRows = $rows
            $Script:SysLoaded = $true
        }
        $split.Visible = $false
        if ($panelNet.Visible) { $panelNet.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        $panelSys.Visible = $true
        $panelSys.BringToFront()
        Set-NavActive $btnSys
    }

    function Show-NetInfoView {
        if ($panelPrint.Visible) { $panelPrint.Visible = $false }
        if ($panelSnd.Visible) { $panelSnd.Visible = $false }
        if ($panelUpd.Visible) { $panelUpd.Visible = $false }
        if ($panelClean.Visible) { $panelClean.Visible = $false }
        if ($panelUninst.Visible) { $panelUninst.Visible = $false }
        if ($panelRepair.Visible) { $panelRepair.Visible = $false }
        if ($panelFix.Visible) { $panelFix.Visible = $false }
        if (-not $Script:NetLoaded) {
            $netLv.Items.Clear()
            $hd0 = New-Object System.Windows.Forms.ListViewItem('● 正在读取…')
            [void]$hd0.SubItems.Add('本机地址和网卡信息马上出来；公网出口要联网查一下，最多几秒')
            $hd0.ForeColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
            [void]$netLv.Items.Add($hd0)
            $netLv.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
            $rows = @()
            try { $rows = @(Get-NetInfoRows) } catch { $rows = @() }
            $netLv.Items.Clear()
            $lastSec = ''
            foreach ($r in $rows) {
                if ($r.S -ne $lastSec) {
                    $lastSec = $r.S
                    $hd = New-Object System.Windows.Forms.ListViewItem(('■ ' + $r.S))
                    [void]$hd.SubItems.Add('')
                    $hd.ForeColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
                    $hd.BackColor = [System.Drawing.Color]::FromArgb(30, 34, 42)
                    [void]$netLv.Items.Add($hd)
                }
                $it = New-Object System.Windows.Forms.ListViewItem($r.K)
                [void]$it.SubItems.Add($r.V)
                [void]$netLv.Items.Add($it)
            }
            $Script:NetRows = $rows
            $Script:NetLoaded = $true
            try {
                if ($netLv.Items.Count -gt 0) { $netLv.TopItem = $netLv.Items[0]; $netLv.Items[0].EnsureVisible() }
            } catch { }
        }
        $split.Visible = $false
        if ($panelSys.Visible) { $panelSys.Visible = $false }
        if ($panelDiag.Visible) { $panelDiag.Visible = $false }
        $panelNet.Visible = $true
        $panelNet.BringToFront()
        Set-NavActive $btnNetInfo
    }

    # 左：ListView
    $lv = New-Object System.Windows.Forms.ListView
    $lv.Name = 'mainlv'
    $lv.Dock = 'Fill'
    $lv.View = 'Details'
    $lv.FullRowSelect = $true
    $lv.GridLines = $false
    $lv.HideSelection = $false
    $lv.MultiSelect = $false
    $lv.BorderStyle = 'None'
    $lv.BackColor = $cardColor
    $lv.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    # 用一张 1×26 的空图标占位，把行高从默认 22 撑到 26，列表看着不挤
    $ilRow = New-Object System.Windows.Forms.ImageList
    $ilRow.ImageSize = New-Object System.Drawing.Size(1, 26)
    $lv.SmallImageList = $ilRow
    [void]$lv.Columns.Add('状态', 66)
    [void]$lv.Columns.Add('模块', 72)
    [void]$lv.Columns.Add('检查项', 158)
    [void]$lv.Columns.Add('检测结果', -2)
    $split.Panel1.Controls.Add($lv)
    $lv.Add_Resize({
            try {
                if ($lv.Columns.Count -ge 4) {
                    $rest = $lv.ClientSize.Width - 318
                    if ($rest -lt 120) { $rest = 120 }
                    $lv.Columns[3].Width = $rest
                }
            } catch { }
        })

    # 右：详情（TableLayoutPanel 固定行高，布局稳定）
    $detailWrap = New-Object System.Windows.Forms.Panel
    $detailWrap.Dock = 'Fill'
    $detailWrap.BackColor = $bgColor
    $split.Panel2.Controls.Add($detailWrap)

    $tlp = New-Object System.Windows.Forms.TableLayoutPanel
    $tlp.Dock = 'Fill'
    $tlp.ColumnCount = 1
    $tlp.RowCount = 6
    $tlp.Padding = New-Object System.Windows.Forms.Padding(10, 8, 10, 8)
    $tlp.BackColor = $bgColor
    [void]$tlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 28)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 42)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 26)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 44)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 45)))
    $detailWrap.Controls.Add($tlp)

    $lblDetailTitle = New-Object System.Windows.Forms.Label
    $lblDetailTitle.Text = '选中左侧任意一项查看详情'
    $lblDetailTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
    $lblDetailTitle.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $lblDetailTitle.Dock = 'Fill'
    $lblDetailTitle.TextAlign = 'MiddleLeft'
    $lblDetailTitle.AutoEllipsis = $true
    $tlp.Controls.Add($lblDetailTitle, 0, 0)

    $tbDetail = New-Object System.Windows.Forms.RichTextBox
    $tbDetail.ReadOnly = $true
    $tbDetail.ScrollBars = 'None'
    $tbDetail.Dock = 'Fill'
    $tbDetail.BorderStyle = 'None'
    $tbDetail.DetectUrls = $false
    $tbDetail.BackColor = [System.Drawing.Color]::FromArgb(19, 22, 28)
    $tbDetail.ForeColor = [System.Drawing.Color]::FromArgb(216, 222, 232)
    $tbDetail.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    $tbDetail.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 2)
    $tbDetail.Text = '点左侧任意一项，这里显示完整检测结果与修复动作。'
    $tlp.Controls.Add($tbDetail, 0, 1)

    $lblFixTitle = New-Object System.Windows.Forms.Label
    $lblFixTitle.Text = '可用修复动作'
    $lblFixTitle.Dock = 'Fill'
    $lblFixTitle.TextAlign = 'MiddleLeft'
    $lblFixTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
    $lblFixTitle.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
    $tlp.Controls.Add($lblFixTitle, 0, 2)

    $btnFix = New-Object System.Windows.Forms.Button
    $btnFix.Text = '无可用修复'
    $btnFix.Dock = 'Fill'
    $btnFix.Enabled = $false
    $btnFix.FlatStyle = 'Flat'
    $btnFix.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btnFix.BackColor = [System.Drawing.Color]::FromArgb(36, 41, 51)
    $btnFix.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
    $btnFix.FlatAppearance.BorderSize = 0
    $btnFix.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $tlp.Controls.Add($btnFix, 0, 3)

    $lblFixDesc = New-Object System.Windows.Forms.Label
    $lblFixDesc.Text = ''
    $lblFixDesc.Dock = 'Fill'
    $lblFixDesc.ForeColor = [System.Drawing.Color]::FromArgb(196, 204, 218)
    $tlp.Controls.Add($lblFixDesc, 0, 4)

    $tbLog = New-Object System.Windows.Forms.RichTextBox
    $tbLog.ReadOnly = $true
    $tbLog.ScrollBars = 'None'
    $tbLog.Dock = 'Fill'
    $tbLog.BorderStyle = 'None'
    $tbLog.DetectUrls = $false
    $tbLog.BackColor = [System.Drawing.Color]::FromArgb(15, 17, 21)
    $tbLog.Font = New-Object System.Drawing.Font('Consolas', 9)
    $tbLog.ForeColor = [System.Drawing.Color]::FromArgb(198, 206, 220)
    $tbLog.Text = ''
    $tlp.Controls.Add($tbLog, 0, 5)

    # ---- 填充列表 ----
    $Script:LvMap = $null
    function Update-List {
        param([switch]$Quiet)
        $lv.Items.Clear()
        $map = @{}
        # 点过列头就按那一列排；没点过保持扫描顺序
        # 排序键在函数体里算好、包成对象再按属性名排，避免 PS 5.1 里
        # Sort-Object 的 Expression 脚本块读不到函数内局部变量而整列不生效
        $rows = @($Script:Results)
        if ($Script:ListSortCol -ge 0 -and $rows.Count -gt 1) {
            $scol = [int]$Script:ListSortCol
            $sasc = [bool]$Script:ListSortAsc
            $wrap = @()
            foreach ($r0 in $rows) {
                $stRank = '3'
                switch ([string]$r0.Status) {
                    'FAIL' { $stRank = '0' }
                    'WARN' { $stRank = '1' }
                    'INFO' { $stRank = '2' }
                }
                $key = ''
                switch ($scol) {
                    0 { $key = $stRank + '|' + [string]$r0.Module }
                    1 { $key = [string]$r0.Module + '|' + $stRank }
                    2 { $key = [string]$r0.Name }
                    default { $key = [string]$r0.Detail }
                }
                $wrap += New-Object PSObject -Property @{ K = $key; R = $r0 }
            }
            $wrap = @($wrap | Sort-Object -Property K)
            if (-not $sasc) { [array]::Reverse($wrap) }
            $rows = @()
            foreach ($w in $wrap) { $rows += $w.R }
        }
        foreach ($r in $rows) {
            $txt = ''
            $col = [System.Drawing.Color]::Gray
            switch ($r.Status) {
                'OK'   { $txt = '● 正常'; $col = [System.Drawing.Color]::FromArgb(74, 222, 128) }
                'WARN' { $txt = '▲ 警告'; $col = [System.Drawing.Color]::FromArgb(200, 120, 10) }
                'FAIL' { $txt = '■ 异常'; $col = [System.Drawing.Color]::FromArgb(239, 107, 107) }
                'INFO' { $txt = '○ 信息'; $col = [System.Drawing.Color]::FromArgb(140, 160, 196) }
            }
            $it = New-Object System.Windows.Forms.ListViewItem($txt)
            [void]$it.SubItems.Add($r.Module)
            [void]$it.SubItems.Add($r.Name)
            $one = $r.Detail
            if ($one.Length -gt 70) { $one = $one.Substring(0, 70) + '…' }
            [void]$it.SubItems.Add($one)
            $it.ForeColor = $col
            [void]$lv.Items.Add($it)
            $map[$it.Index] = $r
        }
        $Script:LvMap = $map

        $failCount = @($Script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
        $warnCount = @($Script:Results | Where-Object { $_.Status -eq 'WARN' }).Count
        if ($failCount -gt 0) {
            $lblSummary.Text = ('发现 {0} 个故障点、{1} 个警告' -f $failCount, $warnCount)
            $lblSummary.ForeColor = [System.Drawing.Color]::FromArgb(255, 120, 120)
        } elseif ($warnCount -gt 0) {
            $lblSummary.Text = ('{0} 个警告，无致命故障' -f $warnCount)
            $lblSummary.ForeColor = [System.Drawing.Color]::FromArgb(255, 200, 80)
        } else {
            $lblSummary.Text = '全部正常，可以放心开播'
            $lblSummary.ForeColor = [System.Drawing.Color]::FromArgb(120, 230, 150)
        }
        if (-not $Quiet) {
            [void]$tbLog.AppendText(('[' + (Get-Date).ToString('HH:mm:ss') + '] 列表已刷新，共 ' + $Script:Results.Count + ' 项' + "`r`n"))
        }

        # 自动选中第一个故障项，其次警告项，方便直接看最该修的
        $selIdx = -1
        for ($i = 0; $i -lt $rows.Count; $i++) {
            if ($rows[$i].Status -eq 'FAIL') { $selIdx = $i; break }
        }
        if ($selIdx -lt 0) {
            for ($i = 0; $i -lt $rows.Count; $i++) {
                if ($rows[$i].Status -eq 'WARN') { $selIdx = $i; break }
            }
        }
        if ($selIdx -lt 0 -and $rows.Count -gt 0) { $selIdx = 0 }
        if ($selIdx -ge 0 -and $lv.Items.Count -gt $selIdx) {
            $lv.Items[$selIdx].Selected = $true
            $lv.Items[$selIdx].Focused = $true
            $lv.Select()
            Refresh-Detail $selIdx
        }
    }

    # ---- 选中事件 ----
    # 刷新右侧详情：选中项一改就调这个，切模块后列表全换也能把右侧跟上
    function Refresh-Detail {
        param($idx)
            try {
                $r = $Script:LvMap[$idx]
                if ($null -eq $r) { return }
                $lblDetailTitle.Text = $r.Module + ' · ' + $r.Name
                $statusCn = $r.Status
                if ($r.Status -eq 'OK') { $statusCn = '正常' }
                if ($r.Status -eq 'WARN') { $statusCn = '警告' }
                if ($r.Status -eq 'FAIL') { $statusCn = '异常' }
                if ($r.Status -eq 'INFO') { $statusCn = '信息' }
                $tbDetail.Text = '状态：' + $statusCn + "`r`n`r`n" + $r.Detail
                if ($Script:Fixes.ContainsKey($r.Id)) {
                    $fx = $Script:Fixes[$r.Id]
                    $btnFix.Text = $fx.Label
                    $btnFix.Tag = $r.Id
                    $btnFix.Enabled = $true
                    $btnFix.BackColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
                    $btnFix.ForeColor = [System.Drawing.Color]::White
                    $btnFix.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(52, 211, 153)
                    $lblFixDesc.Text = $fx.Desc
                    if ($fx.NeedAdmin -and -not $Script:IsAdmin) {
                        $lblFixDesc.Text = $fx.Desc + '（当前不是管理员，点右下角「以管理员重启」后再来一次）'
                    }
                } else {
                    $btnFix.Tag = $null
                    $btnFix.Enabled = $false
                    $btnFix.BackColor = [System.Drawing.Color]::FromArgb(36, 41, 51)
                    $btnFix.ForeColor = [System.Drawing.Color]::FromArgb(154, 163, 178)
                    # 没有自动修复动作，不等于这一项没问题：异常项得直说需要人工处理
                    if ($r.Status -eq 'OK') {
                        $btnFix.Text = '该项无需修复'
                        $lblFixDesc.Text = '这一项检测结果正常，没有可执行的修复动作。'
                    } elseif ($r.Status -eq 'INFO') {
                        $btnFix.Text = '无自动修复'
                        $lblFixDesc.Text = '这一项只是给你看的信息，程序不替你改。'
                    } else {
                        $btnFix.Text = '无自动修复'
                        $lblFixDesc.Text = '这一项确实有问题，但没有能一键完成的修复动作，只能按上面的检测结果手动处理。'
                    }
                }
            } catch { }
    }

    $lv.Add_SelectedIndexChanged({
            try {
                if (-not $lv.SelectedIndices -or $lv.SelectedIndices.Count -eq 0) { return }
                Refresh-Detail $lv.SelectedIndices[0]
            } catch { }
        })

    # ---- 修复执行 ----
    $btnFix.Add_Click({
            try {
                $id = $btnFix.Tag
                if (-not $id) { return }
                $fx = $Script:Fixes[$id]
                if (-not $fx) { return }

                $msg = '将要执行：' + $fx.Label + "`r`n`r`n" + $fx.Desc
                if ($fx.NeedAdmin -and -not $Script:IsAdmin) {
                    [System.Windows.Forms.MessageBox]::Show('这个修复需要管理员权限。请点窗口右下角「以管理员重启」，或关掉本程序后右键「以管理员身份运行」。', '权限不足', 'OK', 'Warning') | Out-Null
                    return
                }
                $res = [System.Windows.Forms.MessageBox]::Show($msg + "`r`n`r`n确认执行吗？", '确认修复', 'YesNo', 'Question')
                if ($res -ne [System.Windows.Forms.DialogResult]::Yes) { return }

                $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
                [void]$tbLog.AppendText(('[' + (Get-Date).ToString('HH:mm:ss') + '] 执行：' + $fx.Label + "`r`n"))
                try {
                    $sb = [scriptblock]::Create($fx.Code)
                    $out = & $sb
                    $lines = @($out | Where-Object { $_ -ne $null })
                    if ($lines.Count -gt 0) {
                        foreach ($ln in $lines) {
                            [void]$tbLog.AppendText('    ' + [string]$ln + "`r`n")
                        }
                    } else {
                        [void]$tbLog.AppendText('    （命令已执行，没有返回结果）' + "`r`n")
                    }
                } catch {
                    [void]$tbLog.AppendText('    失败：' + $_.Exception.Message + "`r`n")
                    [System.Windows.Forms.MessageBox]::Show(('执行失败：' + $_.Exception.Message), '修复失败', 'OK', 'Error') | Out-Null
                }
                $form.Cursor = [System.Windows.Forms.Cursors]::Default

                if ($fx.Label -notmatch '打开') {
                    $again = [System.Windows.Forms.MessageBox]::Show('执行完成。是否立即重新体检验证结果？', '复查', 'YesNo', 'Information')
                    if ($again -eq [System.Windows.Forms.DialogResult]::Yes) {
                        # 按上一次用的扫描范围重扫：只查网页直播的，就别把 33 项全跑一遍
                        switch ($Script:LastScanMode) {
                            'net' { $btnNet.PerformClick() }
                            'audio' { $btnAudio.PerformClick() }
                            'app' { $btnApp.PerformClick() }
                            'web' { $btnApp.PerformClick() }
                            default { $btnScan.PerformClick() }
                        }
                    }
                }
            } catch {
                [System.Windows.Forms.MessageBox]::Show(('执行异常：' + $_.Exception.Message), '错误', 'OK', 'Error') | Out-Null
            }
        })

    # ---- 扫描动作 ----
    function Do-Scan {
        param([string]$Mode)
        $Script:LastScanMode = $Mode
        Show-MainView
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $btnScan.Enabled = $false; $btnNet.Enabled = $false; $btnAudio.Enabled = $false; $btnApp.Enabled = $false
        try {
            $Script:Results.Clear()
            $Script:Fixes = @{}
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $steps = @()
            if ($Mode -eq 'all' -or $Mode -eq 'audio') { $steps += 'audio' }
            if ($Mode -eq 'all' -or $Mode -eq 'net') { $steps += 'net' }
            # 网页直播已经并进「环境」：扫环境时把网页那几项一起扫了，列表里模块仍是「环境」
            if ($Mode -eq 'all' -or $Mode -eq 'app' -or $Mode -eq 'web') { $steps += 'app' }
            # 一块一块扫，扫完一块就把这一块的结果铺到列表上，整轮不再是一声不吭地卡住
            $stepCn = @{ 'audio' = '音频'; 'net' = '网络'; 'app' = '环境'; 'web' = '网页直播' }
            for ($si = 0; $si -lt $steps.Count; $si++) {
                $swStep = [Diagnostics.Stopwatch]::StartNew()
                switch ($steps[$si]) {
                    'audio' { Invoke-AudioChecks }
                    'net' { Invoke-NetworkChecks }
                    'app' { Invoke-AppChecks; Invoke-WebChecks }
                    'web' { Invoke-WebChecks }
                }
                $swStep.Stop()
                Update-List -Quiet
                [void]$tbLog.AppendText(('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $stepCn[$steps[$si]] + ' 完成，累计 ' + $Script:Results.Count + ' 项，用 ' + [math]::Round($swStep.Elapsed.TotalSeconds, 1) + ' 秒' + "`r`n"))
                [System.Windows.Forms.Application]::DoEvents()
            }
            $sw.Stop()
            Update-List
            [void]$tbLog.AppendText(('[' + (Get-Date).ToString('HH:mm:ss') + '] 体检完成，耗时 ' + [math]::Round($sw.Elapsed.TotalSeconds, 1) + ' 秒' + "`r`n"))
        } catch {
            [System.Windows.Forms.MessageBox]::Show(('体检出错：' + $_.Exception.Message), '错误', 'OK', 'Error') | Out-Null
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            $btnScan.Enabled = $true; $btnNet.Enabled = $true; $btnAudio.Enabled = $true; $btnApp.Enabled = $true
        }
    }

    $btnScan.Add_Click({ Do-Scan 'all' })
    $btnNet.Add_Click({ Do-Scan 'net' })
    $btnAudio.Add_Click({ Do-Scan 'audio' })
    $btnApp.Add_Click({ Do-Scan 'app' })
    $btnSys.Add_Click({ Show-SysView })

    # 提权重启
    if ($Script:IsAdmin) {
        # 不能用 Enabled=$false：WinForms 禁用态按钮的文本会被系统画成灰色，
        # ForeColor 根本不起作用，这就是之前改色看不到效果的原因。
        # 保持可用态、只把外观改成「已具备权限」的绿色，点击不做事即可。
        $btnElevate.Enabled = $true
        $btnElevate.Text = '✓ 已是管理员'
        $btnElevate.ForeColor = [System.Drawing.Color]::FromArgb(94, 208, 145)
        $btnElevate.Cursor = [System.Windows.Forms.Cursors]::Default
        $btnElevate.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(26, 34, 30)
        $btnElevate.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(26, 34, 30)
        $btnElevate.Add_Click({ })
    } else {
        $btnElevate.Add_Click({
                try {
                    $procPath = ''
                    try { $procPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { }
                    if ($procPath -and ([IO.Path]::GetFileNameWithoutExtension($procPath).ToLowerInvariant() -ne 'powershell')) {
                        # exe 版：直接以管理员身份重新拉起自己
                        Start-Process -FilePath $procPath -Verb RunAs -ErrorAction Stop
                    } else {
                        $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                        $scriptPath = $PSCommandPath
                        if (-not $scriptPath) { $scriptPath = Join-Path $Script:Root 'LiveDoctor.ps1' }
                        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $scriptPath)
                        Start-Process -FilePath $exe -ArgumentList $argList -Verb RunAs -ErrorAction Stop
                    }
                    $form.Close()
                } catch {
                    [System.Windows.Forms.MessageBox]::Show(('提权失败：' + $_.Exception.Message + "`r`n`r`n也可以右键「CNTR.exe」，选择「以管理员身份运行」。"), '需要管理员权限', 'OK', 'Warning') | Out-Null
                }
            })
    }

    $btnReport.Add_Click({
            try {
                # 点哪一项就导哪一项：按最近一次执行的功能页范围过滤
                $f = Export-Report -Scope $Script:LastScanMode
                $r = [System.Windows.Forms.MessageBox]::Show(('报告已保存到桌面：' + $f + "`r`n`r`n是否打开这个文件？"), '导出成功', 'YesNo', 'Information')
                if ($r -eq [System.Windows.Forms.DialogResult]::Yes) { Start-Process notepad.exe -ArgumentList ('"' + $f + '"') }
            } catch {
                [System.Windows.Forms.MessageBox]::Show(('导出失败：' + $_.Exception.Message), '错误', 'OK', 'Error') | Out-Null
            }
        })


    # ---- 本机硬件配置 ----
    function Get-SysInfoRows {
        $R = @()

        $R += [pscustomobject]@{ S = '主机'; K = '计算机名'; V = $env:COMPUTERNAME }
        try {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            $R += [pscustomobject]@{ S = '主机'; K = '操作系统'; V = ([string]$os.Caption).Trim() }
            $R += [pscustomobject]@{ S = '主机'; K = '版本号'; V = ('Build {0}   {1}' -f $os.BuildNumber, $os.OSArchitecture) }
        } catch { }
        try {
            $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
            $mm = ((([string]$cs.Manufacturer).Trim()) + ' ' + (([string]$cs.Model).Trim())).Trim()
            if ($mm -ne '') { $R += [pscustomobject]@{ S = '主机'; K = '整机厂商型号'; V = $mm } }
        } catch { }

        # ---------- CPU ----------
        try {
            $cpus = @(Get-CimInstance Win32_Processor -ErrorAction Stop)
            if ($cpus.Count -gt 0) {
                $c = $cpus[0]
                $R += [pscustomobject]@{ S = '处理器'; K = '型号'; V = ([string]$c.Name).Trim() }
                $R += [pscustomobject]@{ S = '处理器'; K = '核心 / 线程'; V = ('{0} 核 {1} 线程' -f $c.NumberOfCores, $c.NumberOfLogicalProcessors) }
                $mc = 0
                $cc = 0
                try { $mc = [int]$c.MaxClockSpeed } catch { }
                try { $cc = [int]$c.CurrentClockSpeed } catch { }
                if ($mc -gt 0) {
                    $vt = ('基准 {0} GHz' -f [math]::Round($mc / 1000, 2))
                    if ($cc -gt 0) { $vt += ('，当前 {0} GHz' -f [math]::Round($cc / 1000, 2)) }
                    $R += [pscustomobject]@{ S = '处理器'; K = '主频'; V = $vt }
                }
                if ($c.L3CacheSize -gt 0) {
                    $R += [pscustomobject]@{ S = '处理器'; K = '三级缓存'; V = ([string][math]::Round($c.L3CacheSize / 1024, 1) + ' MB') }
                }
            }
        } catch { }

        # ---------- 内存 ----------
        try {
            $mods = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
            $total = 0
            foreach ($m in $mods) { if ($m.Capacity) { $total += [int64]$m.Capacity } }
            if ($total -gt 0) {
                $R += [pscustomobject]@{ S = '内存'; K = '总容量'; V = ([string][math]::Round($total / 1GB, 1) + ' GB') }
            }
            if ($mods.Count -gt 0) {
                $typeMap = @{ 20 = 'DDR'; 21 = 'DDR2'; 22 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 27 = 'LPDDR'; 28 = 'LPDDR2'; 29 = 'LPDDR3'; 30 = 'LPDDR4'; 34 = 'DDR5' }
                $tname = ''
                $spd = 0
                try {
                    $mt = [int]$mods[0].SMBIOSMemoryType
                    if ($typeMap.ContainsKey($mt)) { $tname = $typeMap[$mt] }
                } catch { }
                try { $spd = [int]$mods[0].ConfiguredClockSpeed } catch { }
                if ($spd -le 0) { try { $spd = [int]$mods[0].Speed } catch { } }
                $spec = ('{0} 条 × {1} GB' -f $mods.Count, [math]::Round(([double]$mods[0].Capacity) / 1GB, 0))
                if ($tname -ne '') { $spec += ('  ' + $tname) }
                if ($spd -gt 0) { $spec += ('-' + $spd) }
                $R += [pscustomobject]@{ S = '内存'; K = '规格'; V = $spec }
            }
            try {
                $arr = @(Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction Stop)
                if ($arr.Count -gt 0) {
                    $R += [pscustomobject]@{ S = '内存'; K = '插槽'; V = ('共 {0} 个，已用 {1} 个' -f $arr[0].MemoryDevices, $mods.Count) }
                }
            } catch { }
        } catch { }

        # ---------- 显卡（显存优先读注册表 64 位值；AdapterRAM 超过 4GB 会溢出不准） ----------
        $vramMap = @{}
        try {
            $cls = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
            foreach ($k in @(Get-ChildItem -LiteralPath $cls -ErrorAction Stop)) {
                if ($k.PSChildName -notmatch '^\d{4}$') { continue }
                $p = $null
                try { $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction Stop } catch { continue }
                $desc = ''
                try { $desc = [string]$p.DriverDesc } catch { }
                $sz = 0
                try {
                    $qk = $p.'HardwareInformation.qwMemorySize'
                    if ($qk -ne $null) { $sz = [int64]$qk }
                } catch { }
                if ($desc -ne '' -and $sz -gt 0) { $vramMap[$desc] = $sz }
            }
        } catch { }

        try {
            $gpus = @(Get-CimInstance Win32_VideoController -ErrorAction Stop)
            $realGpu = @()
            $virtGpu = @()
            foreach ($g in $gpus) {
                $nm = ([string]$g.Name).Trim()
                if ($nm -match 'Virtual|Oray|Basic Display|Remote|USB Mobile|Mirror|Parsec|Índirect') { $virtGpu += $g } else { $realGpu += $g }
            }
            $i = 0
            foreach ($g in $realGpu) {
                $i++
                $nm = ([string]$g.Name).Trim()
                $vv = $nm
                if ($vramMap.ContainsKey($nm)) {
                    $vv = ('{0}（显存 {1} GB）' -f $nm, [math]::Round([double]$vramMap[$nm] / 1GB, 0))
                } elseif ($g.AdapterRAM -gt 0) {
                    $vv = ('{0}（显存约 {1} GB）' -f $nm, [math]::Round([double]$g.AdapterRAM / 1GB, 1))
                }
                $R += [pscustomobject]@{ S = '显卡'; K = ('显卡 {0}' -f $i); V = $vv }
                if ($g.DriverVersion) {
                    $R += [pscustomobject]@{ S = '显卡'; K = ('驱动 {0}' -f $i); V = ([string]$g.DriverVersion) }
                }
            }
            if ($virtGpu.Count -gt 0) {
                $vnames = @()
                foreach ($vg in $virtGpu) { $vnames += ([string]$vg.Name).Trim() }
                $R += [pscustomobject]@{ S = '显卡'; K = '虚拟/远程设备'; V = ('另有 {0} 个不参与直播编码：{1}' -f $virtGpu.Count, ($vnames -join '、')) }
            }
        } catch { }

        # ---------- 硬盘 ----------
        try {
            $pds = @(Get-PhysicalDisk -ErrorAction Stop)
            $i = 0
            foreach ($d in $pds) {
                $i++
                $media = ''
                try {
                    $mt = [int]$d.MediaType
                    if ($mt -eq 3) { $media = '机械硬盘 HDD' }
                    elseif ($mt -eq 4) { $media = '固态硬盘 SSD' }
                    elseif ($mt -eq 5) { $media = 'SCM' }
                } catch { }
                $bus = ''
                try { $bus = [string]$d.BusType } catch { }
                $dname = [string]$d.FriendlyName
                if ($media -eq '') {
                    if ($bus -match 'NVMe') { $media = '固态硬盘 SSD' }
                    elseif ($dname -match 'SSD') { $media = '固态硬盘 SSD' }
                    elseif ($dname -match 'HDD') { $media = '机械硬盘 HDD' }
                    else { $media = '类型未知' }
                }
                $szGB = 0
                try { $szGB = [math]::Round([double]$d.Size / 1GB, 0) } catch { }
                $line = ('{0}    {1}    {2} GB' -f $d.FriendlyName, $media, $szGB)
                if ($bus -ne '') { $line += ('    ' + $bus) }
                $R += [pscustomobject]@{ S = '硬盘'; K = ('硬盘 {0}' -f $i); V = $line }
            }
        } catch { }
        try {
            $vols = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)
            foreach ($v in $vols) {
                $tot = [math]::Round([double]$v.Size / 1GB, 1)
                $fre = [math]::Round([double]$v.FreeSpace / 1GB, 1)
                $R += [pscustomobject]@{ S = '硬盘'; K = ('分区 ' + $v.DeviceID); V = ('总 {0} GB，剩 {1} GB' -f $tot, $fre) }
            }
        } catch { }

        # ---------- 主板与 BIOS ----------
        try {
            $bb = Get-CimInstance Win32_BaseBoard -ErrorAction Stop
            $bm = ((([string]$bb.Manufacturer).Trim()) + ' ' + (([string]$bb.Product).Trim())).Trim()
            $R += [pscustomobject]@{ S = '主板'; K = '主板型号'; V = $bm }
        } catch { }
        try {
            $bios = Get-CimInstance Win32_BIOS -ErrorAction Stop
            $bv = ((([string]$bios.SMBIOSBIOSVersion).Trim()) + '（' + ([string]$bios.Manufacturer).Trim() + '）').Trim()
            $R += [pscustomobject]@{ S = '主板'; K = 'BIOS'; V = $bv }
        } catch { }

        # ---------- 显示器 ----------
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            $scr = @([System.Windows.Forms.Screen]::AllScreens)
            $pb = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
            $R += [pscustomobject]@{ S = '显示器'; K = '屏幕'; V = ('{0} 台，主屏 {1} × {2}' -f $scr.Count, $pb.Width, $pb.Height) }
        } catch { }

        return $R
    }

    # ---- 公网出口查询：只在打开「本机网络」时跑，不进体检流程 ----
    function Get-PublicNetInfo {
        $o = [pscustomobject]@{ V4 = ''; V6 = ''; Loc = ''; Org = ''; Sec = 0.0 }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        # 国内接口，一次给"当前出口 IP + 归属地"；走 IPv6 就回 IPv6
        try {
            $r = Invoke-WebRequest -UseBasicParsing -Uri 'https://myip.ipip.net' -TimeoutSec 5 -ErrorAction Stop
            $body = ''
            try { $body = [System.Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) } catch { $body = [string]$r.Content }
            if ($body -match '(\d{1,3}(?:\.\d{1,3}){3})') { $o.V4 = $matches[1] }
            elseif ($body -match '([0-9a-fA-F]{1,4}(:[0-9a-fA-F]{0,4}){3,})') { $o.V6 = $matches[1] }
            if ($body -match '来自于[:：]\s*(\S.*)') { $o.Loc = $matches[1].Trim() }
        } catch { }
        if ($o.V4 -eq '') {
            try {
                $r2 = Invoke-WebRequest -UseBasicParsing -Uri 'https://ipv4.icanhazip.com' -TimeoutSec 5 -ErrorAction Stop
                $b2 = ([string]$r2.Content).Trim()
                if ($b2 -match '^\d{1,3}(\.\d{1,3}){3}$') { $o.V4 = $b2 }
            } catch { }
        }
        if ($o.V6 -eq '') {
            try {
                $r3 = Invoke-WebRequest -UseBasicParsing -Uri 'https://api64.ipify.org?format=text' -TimeoutSec 5 -ErrorAction Stop
                $b3 = ([string]$r3.Content).Trim()
                if ($b3 -match '^[0-9a-fA-F:]{7,}$') { $o.V6 = $b3 }
            } catch { }
        }
        try {
            $r4 = Invoke-WebRequest -UseBasicParsing -Uri 'https://ipinfo.io/json' -TimeoutSec 5 -ErrorAction Stop
            $j = ([string]$r4.Content) | ConvertFrom-Json
            if ($j.org) { $o.Org = [string]$j.org }
        } catch { }
        $sw.Stop()
        $o.Sec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        return $o
    }

    # ---- 本机网络信息（左侧「本机网络」页的数据来源，只读） ----
    function Get-NetInfoRows {
        $R = @()
        $S1 = '本机地址'
        $S2 = '公网出口'
        $S3 = '其他网卡'
        $S4 = '网络参数'

        $cfgs = @()
        try { $cfgs = @(Get-NetIPConfiguration -ErrorAction Stop) } catch { $cfgs = @() }

        $upCfg = $null
        foreach ($c in $cfgs) {
            if ($c.NetAdapter -ne $null -and $c.NetAdapter.Status -eq 'Up') { $upCfg = $c; break }
        }
        if ($upCfg -eq $null -and $cfgs.Count -gt 0) { $upCfg = $cfgs[0] }

        $alias = ''
        $desc = ''
        $mac = ''
        $status = ''
        $speed = ''
        $v4 = ''
        $prefix = 0
        $v6 = ''
        $gw = ''
        $dns = ''
        if ($upCfg -ne $null) {
            $alias = [string]$upCfg.InterfaceAlias
            $ad = $upCfg.NetAdapter
            if ($ad -ne $null) {
                $desc = [string]$ad.InterfaceDescription
                $mac = [string]$ad.MacAddress
                $status = [string]$ad.Status
                $speed = [string]$ad.LinkSpeed
            }
            $a4 = @($upCfg.IPv4Address)
            $pick4 = $null
            foreach ($x in $a4) { if ([string]$x.IPAddress -notmatch '^169\.254\.') { $pick4 = $x; break } }
            if ($pick4 -eq $null -and $a4.Count -gt 0) { $pick4 = $a4[0] }
            if ($pick4 -ne $null) { $v4 = [string]$pick4.IPAddress; $prefix = [int]$pick4.PrefixLength }
            $a6 = @($upCfg.IPv6Address | Where-Object { $x = [string]$_.IPAddress; $x -ne '' -and $x -notmatch '^fe80' })
            if ($a6.Count -gt 0) { $v6 = [string]$a6[0].IPAddress }
            $g = @($upCfg.IPv4DefaultGateway)
            if ($g.Count -gt 0) { $gw = [string]$g[0].NextHop }
            $d = @($upCfg.DNSServer | Where-Object { $_.AddressFamily -eq 2 })
            if ($d.Count -gt 0) { $dns = (@($d[0].ServerAddresses) -join '，') }
        }

        # 老系统没有 Get-NetIPConfiguration 时，退回到 CIM 取基本四项
        if ($cfgs.Count -eq 0) {
            try {
                $cc = @(Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True' -ErrorAction Stop)
                if ($cc.Count -gt 0) {
                    $c0 = $cc[0]
                    $desc = [string]$c0.Description
                    $mac = [string]$c0.MACAddress
                    $status = 'Up'
                    foreach ($ip in @($c0.IPAddress)) {
                        if ([string]$ip -match '^\d{1,3}(\.\d{1,3}){3}$') { $v4 = [string]$ip; break }
                    }
                    $g0 = @($c0.DefaultIPGateway)
                    if ($g0.Count -gt 0) { $gw = [string]$g0[0] }
                    $d0 = @($c0.DNSServerSearchOrder)
                    if ($d0.Count -gt 0) { $dns = (@($d0) -join '，') }
                }
            } catch { }
        }

        $mask = ''
        if ($prefix -ge 1 -and $prefix -le 32) {
            $bits = ('1' * $prefix) + ('0' * (32 - $prefix))
            $ob = @()
            for ($i = 0; $i -lt 4; $i++) { $ob += [Convert]::ToInt32($bits.Substring($i * 8, 8), 2) }
            $mask = ($ob -join '.')
        }

        $R += [pscustomobject]@{ S = $S1; K = '计算机名'; V = $env:COMPUTERNAME }
        if ($alias -ne '' -or $desc -ne '') {
            $vv = ''
            if ($alias -ne '' -and $desc -ne '') { $vv = ('{0}（{1}）' -f $alias, $desc) }
            elseif ($alias -ne '') { $vv = $alias }
            else { $vv = $desc }
            $R += [pscustomobject]@{ S = $S1; K = '在用网卡'; V = $vv }
        }
        if ($status -ne '') {
            $st = $status
            if ($st -eq 'Up') { $st = '已连接' } elseif ($st -eq 'Disconnected') { $st = '未连接' }
            $vv = $st
            if ($speed -ne '') { $vv += ('，协商速率 ' + $speed) }
            $R += [pscustomobject]@{ S = $S1; K = '连接状态'; V = $vv }
        }
        if ($mac -ne '') { $R += [pscustomobject]@{ S = $S1; K = 'MAC 地址'; V = ($mac -replace ':', '-') } }
        if ($v4 -ne '') { $R += [pscustomobject]@{ S = $S1; K = '内网 IPv4'; V = $v4 } }
        if ($v4 -ne '' -and $mask -ne '') {
            $seg = (@(($v4 -split '\.')[0..2]) -join '.') + '.x'
            $R += [pscustomobject]@{ S = $S1; K = '子网掩码'; V = ('{0}（本网段 {1}/{2}）' -f $mask, $seg, $prefix) }
        }
        if ($gw -ne '') { $R += [pscustomobject]@{ S = $S1; K = '默认网关'; V = $gw } }
        if ($v6 -ne '') { $R += [pscustomobject]@{ S = $S1; K = '本机 IPv6'; V = $v6 } }
        if ($dns -ne '') { $R += [pscustomobject]@{ S = $S1; K = 'DNS 服务器'; V = $dns } }
        if ($v4 -eq '' -and $v6 -eq '') {
            $R += [pscustomobject]@{ S = $S1; K = '地址'; V = '这台机器现在没有拿到任何 IP，网络可能没插好或网卡被禁用' }
        }

        $pub = $null
        try { $pub = Get-PublicNetInfo } catch { }
        if ($pub -ne $null -and ($pub.V4 -ne '' -or $pub.V6 -ne '')) {
            if ($pub.V4 -ne '') { $R += [pscustomobject]@{ S = $S2; K = '公网 IPv4'; V = $pub.V4 } }
            if ($pub.V6 -ne '') { $R += [pscustomobject]@{ S = $S2; K = '公网 IPv6'; V = $pub.V6 } }
            if ($pub.Loc -ne '') { $R += [pscustomobject]@{ S = $S2; K = '出口归属地'; V = $pub.Loc } }
            if ($pub.Org -ne '') { $R += [pscustomobject]@{ S = $S2; K = '运营商 / AS'; V = $pub.Org } }
            if ($pub.V4 -ne '' -and $v4 -ne '') {
                if ($pub.V4 -eq $v4) {
                    $R += [pscustomobject]@{ S = $S2; K = '是否在路由后面'; V = '不是：外网看到的地址就是本机地址，你这台机器直接拿的公网 IP' }
                } else {
                    $R += [pscustomobject]@{ S = $S2; K = '是否在路由后面'; V = ('是：内网 {0} → 外网 {1}（在路由器后面）。直播推流是往外连，不用做端口映射。' -f $v4, $pub.V4) }
                }
            }
            if ($pub.V6 -ne '' -and $v6 -ne '') {
                $p1 = (@(($v6 -split ':')[0..3]) -join ':')
                $p2 = (@(($pub.V6 -split ':')[0..3]) -join ':')
                if ($p1 -eq $p2) {
                    $R += [pscustomobject]@{ S = $S2; K = 'IPv6 是否直通'; V = ('是：内外 IPv6 前缀一致（{0}::/64），IPv6 不走 NAT' -f $p1) }
                } else {
                    $R += [pscustomobject]@{ S = $S2; K = 'IPv6 是否直通'; V = ('前缀对不上（本机 {0}，公网 {1}），IPv6 出口可能被路由或运营商限制' -f $p1, $p2) }
                }
            }
            if ($pub.Sec -gt 0) {
                $R += [pscustomobject]@{ S = $S2; K = '查询耗时'; V = ('{0} 秒' -f $pub.Sec) }
            }
        } else {
            $R += [pscustomobject]@{ S = $S2; K = '公网出口'; V = '查不到：可能网络受限、接口临时不可用，或者这台机器根本不联外网。点「重新检测」再试一次。' }
        }

        $oi = 0
        foreach ($c in $cfgs) {
            if ($c.NetAdapter -eq $null) { continue }
            if ($alias -ne '' -and ([string]$c.InterfaceAlias) -eq $alias -and ([string]$c.NetAdapter.Status) -eq 'Up') { continue }
            $ad2 = $c.NetAdapter
            $st2 = [string]$ad2.Status
            if ($st2 -eq 'Up') { $st2 = '已连接' } elseif ($st2 -eq 'Disconnected') { $st2 = '未连接' } elseif ($st2 -eq 'Disabled') { $st2 = '已禁用' }
            $vv2 = ('{0} · {1}' -f $st2, [string]$ad2.InterfaceDescription)
            if ($ad2.MacAddress) { $vv2 += (' · MAC ' + ([string]$ad2.MacAddress -replace ':', '-')) }
            $ipa = @($c.IPv4Address | Where-Object { [string]$_.IPAddress -notmatch '^169\.254\.' })
            if ($ipa.Count -gt 0) {
                $vv2 += (' · 配置地址 ' + (@($ipa | ForEach-Object { [string]$_.IPAddress }) -join '，'))
                if ($st2 -ne '已连接') { $vv2 += '（没连上，这是旧配置）' }
            }
            $oi++
            $R += [pscustomobject]@{ S = $S3; K = [string]$c.InterfaceAlias; V = $vv2 }
        }
        if ($oi -eq 0) {
            $R += [pscustomobject]@{ S = $S3; K = '其他网卡'; V = '这台机器只有一张网卡在用，没有别的网络设备' }
        }

        try {
            $px = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
            $on = 0
            if ($px.ProxyEnable) { $on = [int]$px.ProxyEnable }
            if ($on -eq 1 -and $px.ProxyServer) {
                $R += [pscustomobject]@{ S = $S4; K = '系统代理'; V = ('已设置：' + [string]$px.ProxyServer + '（开直播走代理容易连不上平台服务器，建议关掉）') }
            } else {
                $R += [pscustomobject]@{ S = $S4; K = '系统代理'; V = '未设置（直连）' }
            }
        } catch { }

        try {
            $hp = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
            $cnt = 0
            foreach ($ln in @(Get-Content -LiteralPath $hp -Encoding UTF8 -ErrorAction Stop)) {
                $t = ([string]$ln).Trim()
                if ($t -eq '' -or $t.StartsWith('#')) { continue }
                $cnt++
            }
            if ($cnt -gt 0) {
                $R += [pscustomobject]@{ S = $S4; K = 'hosts 自定义条目'; V = ('{0} 条。要是直播平台域名被写死到别的 IP，会连不上，先注释掉再试' -f $cnt) }
            } else {
                $R += [pscustomobject]@{ S = $S4; K = 'hosts 自定义条目'; V = '没有自定义条目（干净）' }
            }
        } catch { }

        return $R
    }

    # ---- 电平测试窗口 ----
    function Show-LevelWindow {
        param([int]$Flow, [string]$Title, [string]$Hint)
        if (-not (Initialize-Wasapi)) {
            [System.Windows.Forms.MessageBox]::Show('本机无法加载音频读取接口，请手动打开「声音设置」查看电平条。', '提示', 'OK', 'Warning') | Out-Null
            return
        }
        $lf = New-Object System.Windows.Forms.Form
        $lf.Text = $Title
        $lf.Size = New-Object System.Drawing.Size(460, 250)
        $lf.StartPosition = 'CenterParent'
        $lf.BackColor = [System.Drawing.Color]::FromArgb(15, 17, 21)
        $lf.Font = $fontMain
        $lf.TopMost = $true

        $lt = New-Object System.Windows.Forms.Label
        $lt.Text = $Hint
        $lt.Location = New-Object System.Drawing.Point(18, 14)
        $lt.Size = New-Object System.Drawing.Size(420, 40)
        $lf.Controls.Add($lt)

        $pb = New-Object System.Windows.Forms.ProgressBar
        $pb.Location = New-Object System.Drawing.Point(18, 60)
        $pb.Size = New-Object System.Drawing.Size(420, 28)
        $pb.Minimum = 0
        $pb.Maximum = 100
        $pb.Style = 'Continuous'
        $lf.Controls.Add($pb)

        $lvl = New-Object System.Windows.Forms.Label
        $lvl.Text = '—'
        $lvl.Location = New-Object System.Drawing.Point(18, 94)
        $lvl.Size = New-Object System.Drawing.Size(420, 30)
        $lvl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
        $lvl.ForeColor = [System.Drawing.Color]::FromArgb(230, 233, 239)
        $lf.Controls.Add($lvl)

        $lvHint = New-Object System.Windows.Forms.Label
        $lvHint.Text = ''
        $lvHint.Location = New-Object System.Drawing.Point(18, 126)
        $lvHint.Size = New-Object System.Drawing.Size(420, 58)
        $lvHint.ForeColor = [System.Drawing.Color]::FromArgb(150, 159, 175)
        $lf.Controls.Add($lvHint)

        $meter = $null
        $meterErr = ''
        if ($Flow -eq 1) {
            try {
                $meter = New-Object LiveDoc.MicMeter
                if (-not $meter.Open(1)) {
                    $meterErr = $meter.LastError
                    $meter = $null
                }
            } catch {
                $meterErr = $_.Exception.Message
                $meter = $null
            }
        }
        if ($meterErr -ne '') {
            $lvHint.Text = '无法直接录音（' + $meterErr + '），已退回系统电平读数，可能一直显示 0。'
            $lvHint.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
        }

        # 用哈希表保存跨 tick 的状态：事件回调里给普通局部变量赋值不会保留
        $st = @{ peak = 0.0; frames = 0; ticks = 0; show = 0.0 }
        $timer = New-Object System.Windows.Forms.Timer
        $timer.Interval = 80
        $timer.Add_Tick({
                try {
                    $st['ticks'] = $st['ticks'] + 1
                    if ($null -ne $meter) {
                        $v = [float]$meter.ReadPeak()
                        if ($meter.LastFramesRead -gt 0) { $st['frames'] = $st['frames'] + $meter.LastFramesRead }
                    } else {
                        $v = [LiveDoc.Api]::GetPeak($Flow)
                    }
                    if ($v -lt 0) {
                        $lvl.Text = '读取失败（设备可能被占用）'
                        return
                    }
                    # 前 0.4 秒丢掉，避免采集刚启动时的爆音被记成峰值
                    if ($st['ticks'] -gt 4 -and $v -gt $st['peak']) { $st['peak'] = $v }

                    # 显示值做缓慢回落，像专业电平表，数字不会乱跳
                    $decayed = $st['show'] * 0.8
                    if ($v -gt $decayed) { $st['show'] = $v } else { $st['show'] = $decayed }
                    $showPct = [int]([math]::Round($st['show'] * 100, 0))
                    if ($showPct -lt 0) { $showPct = 0 }
                    if ($showPct -gt 100) { $showPct = 100 }
                    $pb.Value = $showPct

                    $lvl.Text = ('当前电平 {0}%   峰值 {1}%' -f $showPct, [int]([math]::Round($st['peak'] * 100, 0)))
                    if ($st['peak'] -gt 0.97) {
                        $lvl.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
                        $lvHint.ForeColor = [System.Drawing.Color]::FromArgb(234, 179, 8)
                        $lvHint.Text = '声音很响、峰值已经打满。长期这样会削波失真，建议把麦克风音量降到 80% 左右。'
                    } elseif ($st['peak'] -gt 0.05) {
                        $lvl.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
                        $lvHint.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128)
                        $lvHint.Text = '听到声音了，链路是通的。'
                    } elseif ($st['peak'] -gt 0.02) {
                        $lvl.ForeColor = [System.Drawing.Color]::FromArgb(234, 179, 8)
                        $lvHint.ForeColor = [System.Drawing.Color]::FromArgb(234, 179, 8)
                        $lvHint.Text = '只有底噪，没收到人声。对着麦克风正常说话，峰值应该明显往上跳。'
                    } elseif ($st['ticks'] -gt 25) {
                        $lvl.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
                        $lvHint.ForeColor = [System.Drawing.Color]::FromArgb(239, 107, 107)
                        if ($st['frames'] -gt 0) {
                            $lvHint.Text = '录音流正常（能收到数据），但几乎没有声音：查插口、输入音量、静音、隐私权限。'
                        } else {
                            $lvHint.Text = '完全收不到音频数据：设备没工作或被独占，查是否插好、被禁用、独占模式。'
                        }
                    }
                } catch { }
            })

        $lf.Add_Shown({ $timer.Start() })
        $lf.Add_FormClosed({
                $timer.Stop(); $timer.Dispose()
                if ($null -ne $meter) { try { $meter.Close() } catch { } }
            })
        [void]$lf.ShowDialog($form)
    }

    $btnDiag.Add_Click({ Show-DiagView })
    $btnNetInfo.Add_Click({ Show-NetInfoView })
    $btnMicTest.Add_Click({
            $script:flowSel = 1
            Show-LevelWindow -Flow 1 -Title '麦克风电平测试' -Hint '对着麦克风正常说话（别说太小声），下面会实时显示电平。有跳动说明系统这边是通的；一直贴 0 就是故障。'
        })
    $btnSpkTest.Add_Click({
            Show-LevelWindow -Flow 0 -Title '系统声音（输出）电平测试' -Hint '先在电脑上播放一段音乐/视频，观察电平。有跳动说明系统有声音输出；一直贴 0 说明是播放端的问题，而不是直播软件。'
        })

    # ---- 启动时自动体检 ----
    $form.Add_Shown({
            try {
                $split.Panel1MinSize = 380
                $split.Panel2MinSize = 300
                try { $split.SplitterDistance = [int]($split.Width * 0.58) } catch { }
                $Script:UiSplitTimer = New-Object System.Windows.Forms.Timer
                $Script:UiSplitTimer.Interval = 350
                $Script:UiSplitTimer.Add_Tick({
                        try {
                            $w2 = $split.Width
                            if ($w2 -gt 700) { $d2 = [int]($w2 * 0.58); if ([Math]::Abs($split.SplitterDistance - $d2) -gt 4) { $split.SplitterDistance = $d2 } }
                        } catch { }
                        $Script:UiSplitTimer.Stop()
                    })
                $Script:UiSplitTimer.Start()
            } catch { }
            # 打开就自动体检会让人觉得"软件启动很慢"，所以默认不扫：等你点「全面体检」或某个模块再扫，左侧导航进来也是收起的，先看清有哪几组。
            # 只有命令行指定了某个体检模块（-panel net/audio/app/web）时，才自动扫那一块。
            if ($Panel -in @('net', 'audio', 'app', 'web')) {
                Do-Scan $Panel
            } elseif ($Panel -eq '') {
                [void]$tbLog.AppendText(('[' + (Get-Date).ToString('HH:mm:ss') + '] 已就绪。展开左侧「本机体检」后点「全面体检」查全项；只查一块点网络 / 音频 / 环境（含网页直播）' + "`r`n"))
            } else {
                [void]$tbLog.AppendText(('[' + (Get-Date).ToString('HH:mm:ss') + '] 直接打开指定视图，已跳过自动体检' + "`r`n"))
            }
            $lv.Focus()
            if ($Panel -ne '') {
                $Script:AutoTimer = New-Object System.Windows.Forms.Timer
                $Script:AutoTimer.Interval = 900
                $Script:AutoTimer.Add_Tick({
                        $Script:AutoTimer.Stop()
                        try {
                            if ($Panel -eq 'level') {
                            } elseif ($Panel -eq 'sys') {
                                Show-SysView
                            } elseif ($Panel -eq 'netinfo') {
                                Show-NetInfoView
                            } elseif ($Panel -eq 'diag') {
                                Show-DiagView
                            } elseif ($Panel -eq 'clean') {
                                Show-CleanView
                            } elseif ($Panel -eq 'uninst') {
                                Show-UninstView
                                try {
                                    $kids = ''
                                    foreach ($cc in @($panelUninst.Controls)) { $kids = $kids + ' [' + $cc.GetType().Name + ' ' + $cc.Bounds + ' vis=' + $cc.Visible + ']' }
                                    $kids2 = ''
                                    foreach ($cc in @($uninstStack.Controls)) { $kids2 = $kids2 + ' [' + $cc.GetType().Name + ' ' + $cc.Bounds + ']' }
                                    Add-Content -LiteralPath (Join-Path $env:TEMP 'cntr-ui.log') -Value ('UNINST kids:' + $kids + ' || stack kids:' + $kids2) -Encoding UTF8
                                } catch { }
                            } elseif ($Panel -eq 'snd') {
                                Show-SndView
                            } elseif ($Panel -eq 'print') {
                                Show-PrintView
                            } elseif ($Panel -eq 'repair') {
                                Show-RepairView
                            } elseif ($Panel -eq 'upd') {
                                Show-UpdView
                            }
                        } catch {
                            try { [IO.File]::WriteAllText((Join-Path $Script:Root '_panel_err.txt'), $_.Exception.ToString() + "`r`n" + $_.ScriptStackTrace, (New-Object System.Text.UTF8Encoding($true))) } catch { }
                        }
                    })
                $Script:AutoTimer.Start()
            }
        })

    [void]$form.ShowDialog()
}

# ===================== 入口 =====================
if ($Cli) {
    Invoke-AllChecks
    Show-CliReport
    $f = Export-Report -Scope 'all'
    Write-Host ('报告已保存：' + $f) -ForegroundColor DarkGray
    exit 0
}

try {
    Show-MainWindow
} catch {
    $msg = '启动失败：' + $_.Exception.Message + "`r`n`r`n详细信息：`r`n" + $_.ScriptStackTrace
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show($msg, 'CNTR 启动错误', 'OK', 'Error') | Out-Null
    } catch {
        Write-Host $msg
    }
}
