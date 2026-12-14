#Requires -Version 5.1
try {
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Add-Type -AssemblyName System.Windows.Forms
    if (-not ("GDriveSyncWin32.Win32WindowOwner" -as [type])) {
        Add-Type -ReferencedAssemblies "System.Windows.Forms" -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace GDriveSyncWin32 {
    public class Win32WindowOwner : IWin32Window {
        private readonly IntPtr _handle;
        public Win32WindowOwner(IntPtr handle) { _handle = handle; }
        public IntPtr Handle { get { return _handle; } }
    }
    public static class NativeMethods {
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern IntPtr FindWindow(string lpClassName, string lpWindowName);
        [DllImport("user32.dll")]
        public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
        [DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(IntPtr hWnd);
        [DllImport("kernel32.dll")]
        public static extern bool FreeConsole();
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        public static extern int SetCurrentProcessExplicitAppUserModelID(string AppID);
    }
}
"@
    }
    [void][GDriveSyncWin32.NativeMethods]::SetCurrentProcessExplicitAppUserModelID("GDriveSyncTool.Portable.App")
} catch {
    [System.Windows.Forms.MessageBox]::Show(
        "無法載入 WPF 介面元件：$($_.Exception.Message)",
        "啟動失敗",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    exit 1
}

# --- Single Instance Mutex ---
$script:MutexCreated = $false
$script:AppMutex = New-Object System.Threading.Mutex($true, "Local\GDriveSyncTool_Portable_Mutex", [ref]$script:MutexCreated)
if (-not $script:MutexCreated) {
    $hWnd = [IntPtr]::Zero
    for ($attempt = 0; $attempt -lt 15; $attempt++) {
        $hWnd = [GDriveSyncWin32.NativeMethods]::FindWindow($null, "Google 雲端同步工具")
        if ($hWnd -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 150
    }
    if ($hWnd -ne [IntPtr]::Zero) {
        [void][GDriveSyncWin32.NativeMethods]::ShowWindow($hWnd, 9)
        [void][GDriveSyncWin32.NativeMethods]::SetForegroundWindow($hWnd)
    }
    exit 0
}

try {
    # --- Paths ---
    $script:BaseDir      = $PSScriptRoot
    $script:RcloneExe    = Join-Path $script:BaseDir "bin\rclone.exe"
    $script:ConfigDir    = Join-Path $script:BaseDir "config"
    $script:AssetsDir    = Join-Path $script:BaseDir "assets"
    $script:AppIconIco   = Join-Path $script:AssetsDir "app_icon.ico"
    $script:AppIconPng   = Join-Path $script:AssetsDir "app_icon.png"
    $script:SettingsPath = Join-Path $script:ConfigDir "settings.json"
    $script:RcloneConf   = Join-Path $script:ConfigDir "rclone.conf"
    $script:Sha256File   = Join-Path $script:ConfigDir "rclone.sha256"
    $script:FiltersFile  = Join-Path $script:ConfigDir "filters.txt"
    $script:LauncherVbs  = Join-Path $script:BaseDir "啟動同步工具.vbs"
    $script:BackupRoot   = Join-Path $env:LOCALAPPDATA "GDriveSyncTool\Backups"

    if (-not (Test-Path $script:ConfigDir)) {
        New-Item -ItemType Directory -Force -Path $script:ConfigDir | Out-Null
    }

    # --- Runtime State ---
    $script:SyncProcess      = $null
    $script:SyncOutTask      = $null
    $script:SyncErrTask      = $null
    $script:TempLogPath      = $null
    $script:LogByteOffset    = 0L
    $script:CurrentAction    = ""
    $script:CurrentMode      = "upload"
    $script:WasStoppedByUser = $false
    $script:RunStartTime     = $null
    $script:RunLogBuffer     = New-Object System.Text.StringBuilder
    $script:StatCopy         = 0
    $script:StatMove         = 0
    $script:StatDelete       = 0
    $script:StatModTime      = 0
    $script:CurrentBackupDir = $null
    $script:ActiveToast      = $null
    $script:ToastTimer       = $null
    $script:WebProc          = $null
    $script:WebOutTask       = $null
    $script:WebErrTask       = $null
    $script:WebTargetName    = ""
    $script:WebTargetFullPath = ""
    $script:WebTimer         = $null
    $script:IntegrityOk      = $false
    $script:IntegrityMsg     = "尚未檢查"
    $script:IsLoadingUI      = $false
    $script:ConfProtected    = $false
    $script:CloudDirCache      = @{}
    $script:CloudFolderIdCache = @{}

    # --- Security & Utility Helpers ---
    function Cleanup-TempLogs {
        try {
            $tmpDir = [System.IO.Path]::GetTempPath()
            Get-ChildItem -Path $tmpDir -Filter "rclone_gui_*.log" -ErrorAction SilentlyContinue |
                Remove-Item -Force -ErrorAction SilentlyContinue
            Get-ChildItem -Path $tmpDir -Filter "rclone_lsf_*.txt" -ErrorAction SilentlyContinue |
                Remove-Item -Force -ErrorAction SilentlyContinue
        } catch {}
    }

    function Clear-CloudFolderCache {
        $script:CloudDirCache.Clear()
        $script:CloudFolderIdCache.Clear()
    }

    function Set-WindowIcon {
        param([System.Windows.Window]$Win)
        if ($null -eq $Win) { return }
        $iconFile = if (Test-Path $script:AppIconPng) { $script:AppIconPng } elseif (Test-Path $script:AppIconIco) { $script:AppIconIco } else { $null }
        if ($iconFile) {
            try {
                $Win.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]::new($iconFile))
            } catch {}
        }
    }

    function Show-MsgBox {
        param(
            [string]$Message,
            [string]$Title = "提示",
            [System.Windows.MessageBoxButton]$Buttons = [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]$Icon = [System.Windows.MessageBoxImage]::Information,
            [System.Windows.Window]$OwnerWindow = $null
        )
        $targetOwner = $OwnerWindow
        if ($null -eq $targetOwner -and $null -ne $window -and $window.IsLoaded) {
            $targetOwner = $window
        }

        [xml]$msgXml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="提示" Width="450" SizeToContent="Height" MinHeight="160" MaxHeight="520"
        ResizeMode="NoResize" Background="#F4F6F9"
        FontFamily="Microsoft JhengHei UI" FontSize="13">
    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Border Grid.Row="0" Background="White" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14" Margin="0,0,0,12">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <Border x:Name="bdMsgIcon" Grid.Column="0" Width="36" Height="36" CornerRadius="18"
                        VerticalAlignment="Top" Margin="0,0,12,0" Background="#EFF6FF">
                    <TextBlock x:Name="txtMsgGlyph" FontFamily="Segoe MDL2 Assets" FontSize="17"
                               HorizontalAlignment="Center" VerticalAlignment="Center" Foreground="#2563EB"/>
                </Border>
                <ScrollViewer Grid.Column="1" VerticalScrollBarVisibility="Auto" MaxHeight="360">
                    <TextBlock x:Name="txtMsgBody" TextWrapping="Wrap" Foreground="#1E293B" LineHeight="20" VerticalAlignment="Center"/>
                </ScrollViewer>
            </Grid>
        </Border>

        <StackPanel Grid.Row="1" Orientation="Horizontal" HorizontalAlignment="Right">
            <Button x:Name="btnMsgSecondary" Content="否" MinWidth="84" Height="34" Padding="14,0" Margin="0,0,8,0"
                    Background="White" BorderBrush="#CBD5E1" BorderThickness="1" Foreground="#334155" Cursor="Hand"/>
            <Button x:Name="btnMsgPrimary" Content="確定" MinWidth="84" Height="34" Padding="16,0"
                    Background="#2563EB" Foreground="White" BorderThickness="0" FontWeight="SemiBold" Cursor="Hand"/>
        </StackPanel>
    </Grid>
</Window>
"@
        $mReader = New-Object System.Xml.XmlNodeReader $msgXml
        $mDlg    = [Windows.Markup.XamlReader]::Load($mReader)
        $mDlg.Title = $Title
        Set-WindowIcon $mDlg
        if ($null -ne $targetOwner -and $targetOwner.IsLoaded) {
            $mDlg.Owner = $targetOwner
            $mDlg.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterOwner
        } else {
            $mDlg.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen
        }

        $bdIcon    = $mDlg.FindName("bdMsgIcon")
        $txtGlyph  = $mDlg.FindName("txtMsgGlyph")
        $txtBody   = $mDlg.FindName("txtMsgBody")
        $btnSec    = $mDlg.FindName("btnMsgSecondary")
        $btnPri    = $mDlg.FindName("btnMsgPrimary")
        $txtBody.Text = $Message

        $bc = New-Object System.Windows.Media.BrushConverter
        switch ($Icon) {
            ([System.Windows.MessageBoxImage]::Error) {
                $bdIcon.Background   = $bc.ConvertFromString("#FEF2F2")
                $txtGlyph.Foreground = $bc.ConvertFromString("#DC2626")
                $txtGlyph.Text       = [string][char]0xEA39
            }
            ([System.Windows.MessageBoxImage]::Warning) {
                $bdIcon.Background   = $bc.ConvertFromString("#FEF3C7")
                $txtGlyph.Foreground = $bc.ConvertFromString("#D97706")
                $txtGlyph.Text       = [string][char]0xE7BA
            }
            ([System.Windows.MessageBoxImage]::Question) {
                $bdIcon.Background   = $bc.ConvertFromString("#EFF6FF")
                $txtGlyph.Foreground = $bc.ConvertFromString("#2563EB")
                $txtGlyph.Text       = [string][char]0xE897
            }
            default {
                $bdIcon.Background   = $bc.ConvertFromString("#EFF6FF")
                $txtGlyph.Foreground = $bc.ConvertFromString("#2563EB")
                $txtGlyph.Text       = [string][char]0xE946
            }
        }

        $script:MsgBoxResult = [System.Windows.MessageBoxResult]::None
        if ($Buttons -eq [System.Windows.MessageBoxButton]::YesNo) {
            $script:MsgBoxResult = [System.Windows.MessageBoxResult]::No
            $btnSec.Content      = "否"
            $btnSec.Visibility   = "Visible"
            $btnSec.IsCancel     = $true
            $btnPri.Content      = "是"
            $btnPri.IsDefault    = $true
            $btnPri.Add_Click({
                $script:MsgBoxResult = [System.Windows.MessageBoxResult]::Yes
                $mDlg.Close()
            })
            $btnSec.Add_Click({
                $script:MsgBoxResult = [System.Windows.MessageBoxResult]::No
                $mDlg.Close()
            })
        } elseif ($Buttons -eq [System.Windows.MessageBoxButton]::OKCancel) {
            $script:MsgBoxResult = [System.Windows.MessageBoxResult]::Cancel
            $btnSec.Content      = "取消"
            $btnSec.Visibility   = "Visible"
            $btnSec.IsCancel     = $true
            $btnPri.Content      = "確定"
            $btnPri.IsDefault    = $true
            $btnPri.Add_Click({
                $script:MsgBoxResult = [System.Windows.MessageBoxResult]::OK
                $mDlg.Close()
            })
            $btnSec.Add_Click({
                $script:MsgBoxResult = [System.Windows.MessageBoxResult]::Cancel
                $mDlg.Close()
            })
        } else {
            $script:MsgBoxResult = [System.Windows.MessageBoxResult]::OK
            $btnSec.Visibility   = "Collapsed"
            $btnPri.Content      = "確定"
            $btnPri.IsDefault    = $true
            $btnPri.IsCancel     = $true
            $btnPri.Add_Click({
                $script:MsgBoxResult = [System.Windows.MessageBoxResult]::OK
                $mDlg.Close()
            })
        }

        $null = $mDlg.ShowDialog()
        return $script:MsgBoxResult
    }

    function Cleanup-Toast {
        if ($null -ne $script:ToastTimer) {
            $script:ToastTimer.Stop()
        }
        if ($null -ne $script:ActiveToast) {
            try {
                $script:ActiveToast.Visible = $false
                $script:ActiveToast.Dispose()
            } catch {}
            $script:ActiveToast = $null
        }
    }

    function Show-DesktopToast {
        param(
            [string]$Title,
            [string]$Body,
            [ValidateSet("Info", "Warning", "Error")][string]$IconType = "Info"
        )
        try {
            Cleanup-Toast
            $ni = New-Object System.Windows.Forms.NotifyIcon
            if (Test-Path $script:AppIconIco) {
                $ni.Icon = New-Object System.Drawing.Icon($script:AppIconIco)
            } else {
                $ni.Icon = [System.Drawing.SystemIcons]::Information
            }
            $ni.Visible = $true
            $tipIcon = switch ($IconType) {
                "Warning" { [System.Windows.Forms.ToolTipIcon]::Warning }
                "Error"   { [System.Windows.Forms.ToolTipIcon]::Error }
                default   { [System.Windows.Forms.ToolTipIcon]::Info }
            }
            $ni.ShowBalloonTip(4000, $Title, $Body, $tipIcon)
            $script:ActiveToast = $ni
            if ($null -eq $script:ToastTimer) {
                $script:ToastTimer = New-Object System.Windows.Threading.DispatcherTimer
                $script:ToastTimer.Interval = [TimeSpan]::FromSeconds(5)
                $script:ToastTimer.Add_Tick({ Cleanup-Toast })
            }
            $script:ToastTimer.Start()
        } catch {}
    }

    function Format-CliArg {
        param([string]$Value)
        if ($null -eq $Value) { return '""' }
        if ($Value -ne "" -and $Value -notmatch '[\s"&|<>^()]') {
            return $Value
        }
        $escaped = $Value -replace '(\\*)"', '$1$1\"'
        $escaped = $escaped -replace '(\\+)$', '$1$1'
        return '"' + $escaped + '"'
    }

    function New-RcloneProcess {
        param(
            [string]$ArgString,
            [switch]$RedirectStreams
        )
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName        = $script:RcloneExe
        $psi.Arguments       = $ArgString
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow  = $true
        if ($RedirectStreams) {
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError  = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
        }
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        return $proc
    }

    function Test-ValidRemoteName {
        param([string]$Name)
        return (-not [string]::IsNullOrWhiteSpace($Name) -and ($Name -match '^[a-zA-Z0-9_-]+$'))
    }

    function Test-SafeRemotePath {
        param([string]$PathValue)
        if ($null -eq $PathValue) { return $false }
        if ($PathValue -match '[\x00-\x1F":*?<>|]') { return $false }
        if ($PathValue -match '(^|[\\/])\.\.([\\/]|$)') { return $false }
        return $true
    }

    function Test-RcloneIntegrity {
        if (-not (Test-Path $script:RcloneExe)) {
            $script:IntegrityOk  = $false
            $script:IntegrityMsg = "找不到 rclone.exe"
            return $false
        }
        if (-not (Test-Path $script:Sha256File)) {
            $script:IntegrityOk  = $true
            $script:IntegrityMsg = "核心存在（無雜湊基準檔）"
            return $true
        }
        try {
            $expected = ([System.IO.File]::ReadAllText($script:Sha256File, [System.Text.Encoding]::UTF8)).Trim().ToLowerInvariant()
            $actual   = (Get-FileHash -Path $script:RcloneExe -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($expected -eq $actual) {
                $script:IntegrityOk  = $true
                $script:IntegrityMsg = "核心已驗證 (SHA-256)"
                return $true
            } else {
                $script:IntegrityOk  = $false
                $script:IntegrityMsg = "核心雜湊不符！"
                return $false
            }
        } catch {
            $script:IntegrityOk  = $false
            $script:IntegrityMsg = "雜湊檢查異常"
            return $false
        }
    }

    function Protect-ConfFile {
        if (-not (Test-Path $script:RcloneConf)) { return }
        try {
            $root = [System.IO.Path]::GetPathRoot($script:RcloneConf)
            $drive = New-Object System.IO.DriveInfo($root)
            if ($drive.DriveFormat -eq "NTFS") {
                $user = $env:USERNAME
                if (-not [string]::IsNullOrWhiteSpace($user)) {
                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                    $psi.FileName        = "icacls.exe"
                    $psi.Arguments       = "`"$($script:RcloneConf)`" /inheritance:r /grant:r `"${user}:(R,W)`""
                    $psi.UseShellExecute = $false
                    $psi.CreateNoWindow  = $true
                    $p = [System.Diagnostics.Process]::Start($psi)
                    if ($null -ne $p) {
                        [void]$p.WaitForExit(3000)
                        $p.Dispose()
                    }
                }
            }
        } catch {
            # Ignore ACL errors on non-NTFS or restricted environments
        }
    }

    function SecureDelete-ConfFile {
        if (-not (Test-Path $script:RcloneConf)) { return }
        try {
            $fi = Get-Item -Path $script:RcloneConf -Force
            if ($fi.Length -gt 0) {
                $zeros = New-Object byte[] ([int][Math]::Min($fi.Length, 1048576))
                [System.IO.File]::WriteAllBytes($script:RcloneConf, $zeros)
            }
        } catch {}
        Remove-Item -Path $script:RcloneConf -Force -ErrorAction SilentlyContinue
    }

    function Test-GoogleAuth {
        if (-not (Test-Path $script:RcloneConf)) { return $false }
        try {
            $content = [System.IO.File]::ReadAllText($script:RcloneConf, [System.Text.Encoding]::UTF8)
            $pattern = "(?m)^\s*\[" + [regex]::Escape($script:Settings.RemoteName) + "\]\s*$"
            return ($content -match $pattern)
        } catch {
            return $false
        }
    }

    function Get-SavedOAuthClient {
        $cid  = ""
        $csec = ""
        if (-not (Test-Path $script:RcloneConf)) {
            return [PSCustomObject]@{ ClientId = ""; ClientSecret = "" }
        }
        try {
            $lines = [System.IO.File]::ReadAllLines($script:RcloneConf, [System.Text.Encoding]::UTF8)
            $inSection = $false
            $targetHeader = "[$($script:Settings.RemoteName)]"
            foreach ($ln in $lines) {
                $t = $ln.Trim()
                if ($t -match '^\[.+\]$') {
                    $inSection = ($t -eq $targetHeader)
                    continue
                }
                if ($inSection) {
                    if ($t -match '^client_id\s*=\s*(.+)$') { $cid = $Matches[1].Trim() }
                    elseif ($t -match '^client_secret\s*=\s*(.+)$') { $csec = $Matches[1].Trim() }
                }
            }
        } catch {}
        return [PSCustomObject]@{ ClientId = $cid; ClientSecret = $csec }
    }

    # --- Settings Load / Save / Migration ---
    function Load-Settings {
        $defaultLocal = Join-Path ([Environment]::GetFolderPath("Desktop")) "計劃書"

        $defaultProfile = [PSCustomObject]@{
            Name            = "計劃書"
            LocalPath       = $defaultLocal
            RemotePath      = "計劃書"
            SyncMode        = "upload"
            LastSyncTime    = ""
            LastSyncMode    = ""
            LastSyncMachine = ""
        }

        $cfg = [PSCustomObject]@{
            RemoteName            = "gdrive"
            ActiveProfile         = "計劃書"
            MaxDeleteLimit        = 10
            BackupLocalOnDownload = $true
            MaxFileSizeMB         = 0
            FilterPresets         = [PSCustomObject]@{
                OfficeTemp = $true
                SystemJunk = $true
                Videos     = $false
                DevDirs    = $false
            }
            CustomFilters         = ""
            Profiles              = [System.Collections.ArrayList]@($defaultProfile)
        }

        if (Test-Path $script:SettingsPath) {
            try {
                $raw = Get-Content -Path $script:SettingsPath -Raw -Encoding UTF8
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $parsed = $raw | ConvertFrom-Json
                    if ($parsed.RemoteName -and (Test-ValidRemoteName ([string]$parsed.RemoteName))) {
                        $cfg.RemoteName = [string]$parsed.RemoteName
                    }
                    if ($null -ne $parsed.MaxDeleteLimit) {
                        $cfg.MaxDeleteLimit = [Math]::Max(0, [int]$parsed.MaxDeleteLimit)
                    }
                    if ($null -ne $parsed.BackupLocalOnDownload) {
                        $cfg.BackupLocalOnDownload = [bool]$parsed.BackupLocalOnDownload
                    }
                    if ($null -ne $parsed.MaxFileSizeMB) {
                        $cfg.MaxFileSizeMB = [Math]::Max(0, [int]$parsed.MaxFileSizeMB)
                    }
                    if ($null -ne $parsed.FilterPresets) {
                        if ($null -ne $parsed.FilterPresets.OfficeTemp) { $cfg.FilterPresets.OfficeTemp = [bool]$parsed.FilterPresets.OfficeTemp }
                        if ($null -ne $parsed.FilterPresets.SystemJunk) { $cfg.FilterPresets.SystemJunk = [bool]$parsed.FilterPresets.SystemJunk }
                        if ($null -ne $parsed.FilterPresets.Videos)     { $cfg.FilterPresets.Videos     = [bool]$parsed.FilterPresets.Videos }
                        if ($null -ne $parsed.FilterPresets.DevDirs)    { $cfg.FilterPresets.DevDirs    = [bool]$parsed.FilterPresets.DevDirs }
                    }
                    if ($null -ne $parsed.CustomFilters) {
                        $cfg.CustomFilters = [string]$parsed.CustomFilters
                    }

                    if ($parsed.Profiles -and @($parsed.Profiles).Count -gt 0) {
                        $list = New-Object System.Collections.ArrayList
                        foreach ($p in $parsed.Profiles) {
                            $mode = [string]$p.SyncMode
                            if ($mode -notin @("upload", "download")) { $mode = "upload" }
                            $null = $list.Add([PSCustomObject]@{
                                Name            = if ($p.Name) { [string]$p.Name } else { "預設組別" }
                                LocalPath       = if ($p.LocalPath) { [string]$p.LocalPath } else { $defaultLocal }
                                RemotePath      = if ($null -ne $p.RemotePath) { ([string]$p.RemotePath).Trim().Trim('/', '\') } else { "" }
                                SyncMode        = $mode
                                LastSyncTime    = if ($p.LastSyncTime) { [string]$p.LastSyncTime } else { "" }
                                LastSyncMode    = if ($p.LastSyncMode) { [string]$p.LastSyncMode } else { "" }
                                LastSyncMachine = if ($p.LastSyncMachine) { [string]$p.LastSyncMachine } else { "" }
                            })
                        }
                        $cfg.Profiles = $list
                        if ($parsed.ActiveProfile) {
                            $cfg.ActiveProfile = [string]$parsed.ActiveProfile
                        } else {
                            $cfg.ActiveProfile = $cfg.Profiles[0].Name
                        }
                    } elseif ($parsed.LocalPath -or $parsed.RemotePath) {
                        $cfg.Profiles[0].LocalPath  = if ($parsed.LocalPath) { [string]$parsed.LocalPath } else { $defaultLocal }
                        $cfg.Profiles[0].RemotePath = if ($parsed.RemotePath) { ([string]$parsed.RemotePath).Trim().Trim('/', '\') } else { "計劃書" }
                    }
                }
            } catch {
                # Keep defaults on malformed JSON
            }
        }
        return $cfg
    }

    function Save-Settings {
        try {
            $profilesOut = @()
            foreach ($p in $script:Settings.Profiles) {
                $profilesOut += [ordered]@{
                    Name            = [string]$p.Name
                    LocalPath       = [string]$p.LocalPath
                    RemotePath      = ([string]$p.RemotePath).Trim().Trim('/', '\')
                    SyncMode        = [string]$p.SyncMode
                    LastSyncTime    = [string]$p.LastSyncTime
                    LastSyncMode    = [string]$p.LastSyncMode
                    LastSyncMachine = [string]$p.LastSyncMachine
                }
            }
            $obj = [ordered]@{
                RemoteName            = [string]$script:Settings.RemoteName
                ActiveProfile         = [string]$script:Settings.ActiveProfile
                MaxDeleteLimit        = [int]$script:Settings.MaxDeleteLimit
                BackupLocalOnDownload = [bool]$script:Settings.BackupLocalOnDownload
                MaxFileSizeMB         = [int]$script:Settings.MaxFileSizeMB
                FilterPresets         = [ordered]@{
                    OfficeTemp = [bool]$script:Settings.FilterPresets.OfficeTemp
                    SystemJunk = [bool]$script:Settings.FilterPresets.SystemJunk
                    Videos     = [bool]$script:Settings.FilterPresets.Videos
                    DevDirs    = [bool]$script:Settings.FilterPresets.DevDirs
                }
                CustomFilters         = [string]$script:Settings.CustomFilters
                Profiles              = $profilesOut
            }
            $json = $obj | ConvertTo-Json -Depth 5
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($script:SettingsPath, $json + [Environment]::NewLine, $utf8NoBom)
        } catch {}
    }

    function Write-FiltersFile {
        $lines = New-Object System.Collections.Generic.List[string]
        if ($script:Settings.FilterPresets.OfficeTemp) {
            $lines.Add('- ~$*')
        }
        if ($script:Settings.FilterPresets.SystemJunk) {
            $lines.Add('- *.tmp')
            $lines.Add('- *.bak')
            $lines.Add('- Thumbs.db')
            $lines.Add('- desktop.ini')
            $lines.Add('- .DS_Store')
        }
        if ($script:Settings.FilterPresets.Videos) {
            $lines.Add('- *.mp4')
            $lines.Add('- *.mov')
            $lines.Add('- *.avi')
            $lines.Add('- *.mkv')
        }
        if ($script:Settings.FilterPresets.DevDirs) {
            $lines.Add('- .git/**')
            $lines.Add('- node_modules/**')
            $lines.Add('- __pycache__/**')
            $lines.Add('- .venv/**')
        }
        if (-not [string]::IsNullOrWhiteSpace($script:Settings.CustomFilters)) {
            foreach ($rawLn in ($script:Settings.CustomFilters -split "`r?`n")) {
                $trimmed = $rawLn.Trim()
                if ([string]::IsNullOrEmpty($trimmed) -or $trimmed.StartsWith("#")) { continue }
                if ($trimmed -match '^[+-]\s+') {
                    $lines.Add($trimmed)
                } else {
                    $lines.Add("- $trimmed")
                }
            }
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $body = if ($lines.Count -gt 0) { ($lines -join "`r`n") + "`r`n" } else { "" }
        [System.IO.File]::WriteAllText($script:FiltersFile, $body, $utf8NoBom)
    }

    function Get-ActiveProfile {
        foreach ($p in $script:Settings.Profiles) {
            if ($p.Name -eq $script:Settings.ActiveProfile) {
                return $p
            }
        }
        if ($script:Settings.Profiles.Count -gt 0) {
            $script:Settings.ActiveProfile = $script:Settings.Profiles[0].Name
            return $script:Settings.Profiles[0]
        }
        return $null
    }

    # --- Small Reusable WPF Input Dialog ---
    function Show-InputDialog {
        param(
            [string]$Title,
            [string]$Prompt,
            [string]$DefaultValue = "",
            [System.Windows.Window]$OwnerWindow = $null
        )
        [xml]$inXml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$Title" Width="420" Height="185" WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize" Background="#F4F6F9" FontFamily="Microsoft JhengHei UI" FontSize="13">
    <Grid Margin="18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
        </Grid.RowDefinitions>
        <TextBlock x:Name="lblPrompt" Grid.Row="0" Foreground="#1E293B" TextWrapping="Wrap" Margin="0,0,0,10"/>
        <TextBox x:Name="txtInput" Grid.Row="1" Height="34" Padding="8,6" VerticalContentAlignment="Center"
                 BorderBrush="#CBD5E1" BorderThickness="1" Background="White"/>
        <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Bottom">
            <Button x:Name="btnCancel" Content="取消" Width="84" Height="32" Margin="0,0,8,0"
                    Background="White" BorderBrush="#CBD5E1" Foreground="#334155" IsCancel="True"/>
            <Button x:Name="btnOk" Content="確定" Width="84" Height="32"
                    Background="#2563EB" Foreground="White" BorderThickness="0" FontWeight="SemiBold" IsDefault="True"/>
        </StackPanel>
    </Grid>
</Window>
"@
        $reader = New-Object System.Xml.XmlNodeReader $inXml
        $dlg = [Windows.Markup.XamlReader]::Load($reader)
        $dlg.Owner = if ($null -ne $OwnerWindow -and $OwnerWindow.IsLoaded) { $OwnerWindow } else { $window }
        Set-WindowIcon $dlg
        $lbl = $dlg.FindName("lblPrompt")
        $tb  = $dlg.FindName("txtInput")
        $ok  = $dlg.FindName("btnOk")
        $lbl.Text = $Prompt
        $tb.Text  = $DefaultValue
        $tb.SelectAll()
        $tb.Focus() | Out-Null

        $script:InputResult = $null
        $ok.Add_Click({
            $script:InputResult = $tb.Text.Trim()
            $dlg.DialogResult = $true
            $dlg.Close()
        })
        if ($dlg.ShowDialog() -eq $true) {
            return $script:InputResult
        }
        return $null
    }

    # --- Google OAuth Login Dialog (Optional Custom Client ID) ---
    function Show-LoginDialog {
        [xml]$loginXml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="登入 / 綁定 Google 雲端帳號" Width="540" Height="370" WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize" Background="#F4F6F9" FontFamily="Microsoft JhengHei UI" FontSize="13">
    <Grid Margin="18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
        </Grid.RowDefinitions>

        <Border Grid.Row="0" Background="#EFF6FF" BorderBrush="#BFDBFE" BorderThickness="1" CornerRadius="8" Padding="12,10" Margin="0,0,0,12">
            <TextBlock TextWrapping="Wrap" Foreground="#1E3A8A" FontSize="12" LineHeight="18">
                若遇到 Google 顯示「403: rate_limit_exceeded」，表示 rclone 共用 ID 目前達到頻率上限。&#x0a;建議到 Google Cloud 申請一組免費的個人「桌面應用程式」憑證貼在下方（可一勞永逸避免 403）。&#x0a;若要直接用內建共用憑證重試，下方兩欄留白即可。
            </TextBlock>
        </Border>

        <TextBlock Grid.Row="1" Text="Google OAuth 用戶端 ID（Client ID，選填）：" Foreground="#334155" FontWeight="SemiBold" Margin="0,0,0,4"/>
        <TextBox x:Name="txtClientId" Grid.Row="2" Height="34" Padding="8,6" VerticalContentAlignment="Center"
                 BorderBrush="#CBD5E1" BorderThickness="1" Background="White" Margin="0,0,0,12"/>

        <TextBlock Grid.Row="3" Text="用戶端密鑰（Client Secret，選填）：" Foreground="#334155" FontWeight="SemiBold" Margin="0,0,0,4"/>
        <TextBox x:Name="txtClientSecret" Grid.Row="4" Height="34" Padding="8,6" VerticalContentAlignment="Center"
                 BorderBrush="#CBD5E1" BorderThickness="1" Background="White"/>

        <StackPanel Grid.Row="5" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Bottom">
            <Button x:Name="btnCancelAuth" Content="取消" Width="90" Height="34" Margin="0,0,8,0"
                    Background="White" BorderBrush="#CBD5E1" Foreground="#334155" IsCancel="True" Cursor="Hand"/>
            <Button x:Name="btnStartAuth" Content="開啟瀏覽器登入 Google" Width="176" Height="34"
                    Background="#2563EB" Foreground="White" BorderThickness="0" FontWeight="SemiBold" IsDefault="True" Cursor="Hand"/>
        </StackPanel>
    </Grid>
</Window>
"@
        $lReader = New-Object System.Xml.XmlNodeReader $loginXml
        $lDlg = [Windows.Markup.XamlReader]::Load($lReader)
        $lDlg.Owner = $window
        Set-WindowIcon $lDlg

        $tbId      = $lDlg.FindName("txtClientId")
        $tbSecret  = $lDlg.FindName("txtClientSecret")
        $btnStart  = $lDlg.FindName("btnStartAuth")
        $btnCancel = $lDlg.FindName("btnCancelAuth")

        $savedOAuth = Get-SavedOAuthClient
        if (-not [string]::IsNullOrWhiteSpace($savedOAuth.ClientId)) {
            $tbId.Text     = $savedOAuth.ClientId
            $tbSecret.Text = $savedOAuth.ClientSecret
        }

        $script:LoginDialogResult = $null
        $btnStart.Add_Click({
            $cid  = $tbId.Text.Trim()
            $csec = $tbSecret.Text.Trim()

            if (([string]::IsNullOrWhiteSpace($cid) -and -not [string]::IsNullOrWhiteSpace($csec)) -or
                (-not [string]::IsNullOrWhiteSpace($cid) -and [string]::IsNullOrWhiteSpace($csec))) {
                Show-MsgBox -Message "「Client ID」與「Client Secret」需同時填寫，或同時留白。" -Title "欄位不完整" -Icon Warning -OwnerWindow $lDlg | Out-Null
                return
            }

            if ($cid -match '[\s"''\x00-\x1F]' -or $csec -match '[\s"''\x00-\x1F]') {
                Show-MsgBox -Message "Client ID 或 Client Secret 包含空白或無效字元，請重新檢查複製內容。" -Title "格式錯誤" -Icon Warning -OwnerWindow $lDlg | Out-Null
                return
            }

            $script:LoginDialogResult = [PSCustomObject]@{
                ClientId     = $cid
                ClientSecret = $csec
            }
            $lDlg.DialogResult = $true
            $lDlg.Close()
        })

        if ($lDlg.ShowDialog() -eq $true) {
            return $script:LoginDialogResult
        }
        return $null
    }

    function Invoke-GoogleLoginFlow {
        if (-not (Test-RcloneIntegrity)) {
            Show-MsgBox -Message "rclone.exe 核心完整性驗證失敗，拒絕執行登入。" -Title "安全警告" -Icon Error | Out-Null
            return
        }
        $creds = Show-LoginDialog
        if ($null -eq $creds) { return }

        Clear-CloudFolderCache
        $exeEsc  = $script:RcloneExe -replace "'", "''"
        $confEsc = $script:RcloneConf -replace "'", "''"
        $remEsc  = $script:Settings.RemoteName -replace "'", "''"

        if (-not [string]::IsNullOrWhiteSpace($creds.ClientId)) {
            $cidEsc  = $creds.ClientId -replace "'", "''"
            $csecEsc = $creds.ClientSecret -replace "'", "''"
            Append-LogLine "已開啟 Google 授權視窗（使用自訂 Client ID），請在瀏覽器完成登入並點擊「允許」..."
            $createLine = "& '$exeEsc' config create '$remEsc' drive client_id='$cidEsc' client_secret='$csecEsc' --config '$confEsc'"
        } else {
            Append-LogLine "已開啟 Google 授權視窗（使用預設憑證），請在瀏覽器完成登入並點擊「允許」..."
            $createLine = "& '$exeEsc' config create '$remEsc' drive --config '$confEsc'"
        }

        $psCmd = @"
Write-Host '=== Google 雲端帳號綁定 ===' -ForegroundColor Cyan
Write-Host '接下來將自動開啟瀏覽器進行 Google OAuth 登入，請登入您的帳號並點擊「允許」。'
Write-Host ''
& '$exeEsc' config delete '$remEsc' --config '$confEsc' 2>`$null
$createLine
Write-Host ''
Write-Host '綁定程序已結束！請按 Enter 鍵關閉此視窗並回到同步工具。' -ForegroundColor Green
Read-Host | Out-Null
"@
        $bytes = [System.Text.Encoding]::Unicode.GetBytes($psCmd)
        $b64   = [Convert]::ToBase64String($bytes)
        $script:ConfProtected = $false
        Start-Process -FilePath "powershell.exe" -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $b64" | Out-Null
    }

    function Prompt-TokenExpiredRelogin {
        param([System.Windows.Window]$OwnerWindow = $null)
        $ans = Show-MsgBox -Message ("Google 雲端的登入授權已過期或失效（個人測試版憑證約每 7 天需重新授權一次）。`r`n`r`n" +
            "是否要立即開啟登入視窗重新授權？（系統已自動保留您的 Client ID 與 Secret，直接點確定即可）") `
            -Title "Google 授權已過期" -Buttons YesNo -Icon Warning -OwnerWindow $OwnerWindow
        return ($ans -eq [System.Windows.MessageBoxResult]::Yes)
    }

    # --- Cloud Folder Picker WPF Dialog ---
    function Show-CloudFolderPicker {
        param([string]$InitialPath = "")

        if (-not (Test-RcloneIntegrity)) {
            Show-MsgBox -Message "rclone 核心完整性驗證失敗，無法瀏覽雲端資料夾。" -Title "安全警告" -Icon Error | Out-Null
            return $null
        }
        if (-not (Test-GoogleAuth)) {
            Show-MsgBox -Message "尚未登入 Google 雲端帳號，請先點擊「登入 / 切換帳號」。" -Title "尚未登入" -Icon Warning | Out-Null
            return $null
        }

        [xml]$pickerXml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="選擇 Google 雲端資料夾" Width="580" Height="520" MinWidth="520" MinHeight="420"
        WindowStartupLocation="CenterOwner" Background="#F4F6F9"
        FontFamily="Microsoft JhengHei UI" FontSize="13">
    <Window.Resources>
        <Style TargetType="Button" x:Key="SecBtn">
            <Setter Property="Background" Value="White"/>
            <Setter Property="Foreground" Value="#1E293B"/>
            <Setter Property="BorderBrush" Value="#CBD5E1"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="10,6"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>
    </Window.Resources>
    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- Breadcrumb Card -->
        <Border Grid.Row="0" Background="White" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="12,10" Margin="0,0,0,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <TextBlock Grid.Column="0" Text="目前位置：" Foreground="#64748B" VerticalAlignment="Center" FontWeight="SemiBold"/>
                <TextBlock x:Name="txtCloudBreadcrumb" Grid.Column="1" Text="我的雲端硬碟" Foreground="#0F172A"
                           FontWeight="SemiBold" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
            </Grid>
        </Border>

        <!-- Toolbar & Quick Filter -->
        <Grid Grid.Row="1" Margin="0,0,0,10">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0" Orientation="Horizontal" Margin="0,0,10,0">
                <Button x:Name="btnCloudUp" Style="{StaticResource SecBtn}" Margin="0,0,8,0">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE74A;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="回上一層" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
                <Button x:Name="btnCloudRefresh" Style="{StaticResource SecBtn}" Margin="0,0,8,0">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE72C;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="重新整理" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
                <Button x:Name="btnCloudNewFolder" Style="{StaticResource SecBtn}">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE8F4;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="新增雲端資料夾" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
            </StackPanel>
            <Grid Grid.Column="1">
                <TextBox x:Name="txtCloudFilter" Height="32" Padding="8,4" VerticalContentAlignment="Center"
                         BorderBrush="#CBD5E1" BorderThickness="1" Background="White"/>
                <TextBlock x:Name="txtCloudFilterPlaceholder" Text="篩選資料夾..." Foreground="#94A3B8"
                           VerticalAlignment="Center" Margin="10,0,0,0" IsHitTestVisible="False"/>
            </Grid>
        </Grid>

        <!-- Folder List -->
        <Border Grid.Row="2" Background="White" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="4">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>
                <ProgressBar x:Name="pbCloudLoading" Grid.Row="0" Height="3" IsIndeterminate="True" Foreground="#2563EB"
                             Background="Transparent" BorderThickness="0" Visibility="Collapsed" Margin="0,0,0,2"/>
                <ListBox x:Name="lstCloudFolders" Grid.Row="1" BorderThickness="0" Background="Transparent"
                         ScrollViewer.HorizontalScrollBarVisibility="Disabled">
                    <ListBox.ItemTemplate>
                        <DataTemplate>
                            <StackPanel Orientation="Horizontal" Margin="4,5">
                                <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE8B7;" Foreground="#D97706" FontSize="15"
                                           VerticalAlignment="Center" Margin="0,0,10,0"/>
                                <TextBlock Text="{Binding}" Foreground="#0F172A" VerticalAlignment="Center"/>
                            </StackPanel>
                        </DataTemplate>
                    </ListBox.ItemTemplate>
                </ListBox>
                <TextBlock x:Name="txtCloudEmptyHint" Grid.Row="1" Text="（此層沒有子資料夾，可直接點選下方「確定選擇」使用目前位置）"
                           Foreground="#94A3B8" HorizontalAlignment="Center" VerticalAlignment="Center"
                           TextWrapping="Wrap" Margin="20" Visibility="Collapsed" IsHitTestVisible="False"/>
            </Grid>
        </Border>

        <!-- Preview Target -->
        <StackPanel Grid.Row="3" Margin="0,10,0,10">
            <TextBlock x:Name="txtCloudPickerStatus" Text="準備載入..." Foreground="#64748B" FontSize="12" Margin="0,0,0,4"/>
            <TextBlock x:Name="txtCloudSelectedPreview" Text="將選擇的路徑：（雲端根目錄）" Foreground="#1D4ED8" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
        </StackPanel>

        <!-- Footer Buttons -->
        <Grid Grid.Row="4">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock Grid.Column="0" Text="提示：連按兩下資料夾可進入下一層" Foreground="#64748B" FontSize="12" VerticalAlignment="Center"/>
            <Button x:Name="btnCloudCancel" Grid.Column="1" Content="取消" Width="88" Height="34" Margin="0,0,8,0"
                    Style="{StaticResource SecBtn}" IsCancel="True"/>
            <Button x:Name="btnCloudSelect" Grid.Column="2" Content="確定選擇" Width="108" Height="34"
                    Background="#2563EB" Foreground="White" BorderThickness="0" FontWeight="SemiBold" Cursor="Hand"/>
        </Grid>
    </Grid>
</Window>
"@
        $pReader = New-Object System.Xml.XmlNodeReader $pickerXml
        $pWin = [Windows.Markup.XamlReader]::Load($pReader)
        $pWin.Owner = $window
        Set-WindowIcon $pWin

        $txtBreadcrumb  = $pWin.FindName("txtCloudBreadcrumb")
        $btnUp          = $pWin.FindName("btnCloudUp")
        $btnRefresh     = $pWin.FindName("btnCloudRefresh")
        $btnNewFolder   = $pWin.FindName("btnCloudNewFolder")
        $txtFilter      = $pWin.FindName("txtCloudFilter")
        $txtFilterPh    = $pWin.FindName("txtCloudFilterPlaceholder")
        $pbLoading      = $pWin.FindName("pbCloudLoading")
        $lstFolders     = $pWin.FindName("lstCloudFolders")
        $txtEmptyHint   = $pWin.FindName("txtCloudEmptyHint")
        $txtPStatus     = $pWin.FindName("txtCloudPickerStatus")
        $txtPreview     = $pWin.FindName("txtCloudSelectedPreview")
        $btnSelect      = $pWin.FindName("btnCloudSelect")
        $btnCancel      = $pWin.FindName("btnCloudCancel")

        $cleanInit = ($InitialPath.Trim().Trim('/', '\')) -replace '\\', '/'
        $script:PickerCurrentPath    = $cleanInit
        $script:PickerResultPath     = $null
        $script:PickerProc           = $null
        $script:PickerOutTask        = $null
        $script:PickerErrTask        = $null
        $script:PickerAllFolders     = @()
        $script:PickerReloginRequested = $false

        $updatePreview = {
            $sel = $lstFolders.SelectedItem
            if ($sel) {
                $cand = if ([string]::IsNullOrEmpty($script:PickerCurrentPath)) { [string]$sel } else { "$($script:PickerCurrentPath)/$sel" }
                $txtPreview.Text = "將選擇的雲端路徑：$cand"
            } elseif ([string]::IsNullOrEmpty($script:PickerCurrentPath)) {
                $txtPreview.Text = "將選擇的雲端路徑：（我的雲端硬碟根目錄）"
            } else {
                $txtPreview.Text = "將選擇的雲端路徑：$($script:PickerCurrentPath)"
            }
        }

        $applyFilter = {
            $rawQ = $txtFilter.Text
            $txtFilterPh.Visibility = if ($rawQ.Length -gt 0) { "Collapsed" } else { "Visible" }
            $q = $rawQ.Trim()
            $filtered = New-Object System.Collections.Generic.List[string]
            foreach ($fName in $script:PickerAllFolders) {
                if ([string]::IsNullOrEmpty($q) -or $fName.IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $filtered.Add($fName)
                }
            }
            $lstFolders.ItemsSource = $filtered
            if ($script:PickerAllFolders.Count -eq 0) {
                $txtEmptyHint.Text = "（此層沒有子資料夾，可直接點選下方「確定選擇」使用目前位置）"
                $txtEmptyHint.Visibility = "Visible"
            } elseif ($filtered.Count -eq 0) {
                $txtEmptyHint.Text = "找不到符合「$q」的資料夾"
                $txtEmptyHint.Visibility = "Visible"
            } else {
                $txtEmptyHint.Visibility = "Collapsed"
            }
        }

        $pickerTimer = New-Object System.Windows.Threading.DispatcherTimer
        $pickerTimer.Interval = [TimeSpan]::FromMilliseconds(100)

        $loadDir = {
            param(
                [string]$TargetSubPath,
                [switch]$ForceRefresh
            )
            if ($null -ne $script:PickerProc -and -not $script:PickerProc.HasExited) { return }

            $TargetSubPath = ($TargetSubPath.Trim().Trim('/'))
            $script:PickerCurrentPath = $TargetSubPath
            $txtBreadcrumb.Text = if ([string]::IsNullOrEmpty($TargetSubPath)) { "我的雲端硬碟" } else { "我的雲端硬碟 / " + ($TargetSubPath -replace '/', ' / ') }
            $btnUp.IsEnabled = -not [string]::IsNullOrEmpty($TargetSubPath)
            $txtFilter.Text = ""
            $txtFilterPh.Visibility = "Visible"

            if (-not $ForceRefresh -and $script:CloudDirCache.ContainsKey($TargetSubPath)) {
                $script:PickerAllFolders = @($script:CloudDirCache[$TargetSubPath])
                $pbLoading.Visibility    = "Collapsed"
                $btnRefresh.IsEnabled    = $true
                $btnNewFolder.IsEnabled  = $true
                $btnSelect.IsEnabled     = $true
                & $applyFilter
                $txtPStatus.Text = "共找到 $($script:PickerAllFolders.Count) 個子資料夾（已快取秒開，點「重新整理」可同步最新清單）"
                & $updatePreview
                return
            }

            $btnRefresh.IsEnabled = $false
            $btnNewFolder.IsEnabled = $false
            $btnSelect.IsEnabled = $false
            $script:PickerAllFolders = @()
            $lstFolders.ItemsSource = $null
            $txtEmptyHint.Visibility = "Collapsed"
            $pbLoading.Visibility = "Visible"
            $txtPStatus.Text = "正在向 Google 雲端讀取資料夾清單..."
            & $updatePreview

            $cachedFolderId = if ($script:CloudFolderIdCache.ContainsKey($TargetSubPath)) { [string]$script:CloudFolderIdCache[$TargetSubPath] } else { "" }
            if (-not [string]::IsNullOrWhiteSpace($cachedFolderId)) {
                $argStr = @(
                    "lsjson",
                    (Format-CliArg "$($script:Settings.RemoteName):"),
                    "--dirs-only",
                    "--max-depth", "1",
                    "--no-modtime",
                    "--no-mimetype",
                    "--drive-root-folder-id", (Format-CliArg $cachedFolderId),
                    "--config", (Format-CliArg $script:RcloneConf)
                ) -join " "
            } else {
                $remoteSpec = "$($script:Settings.RemoteName):$TargetSubPath"
                $argStr = @(
                    "lsjson",
                    (Format-CliArg $remoteSpec),
                    "--dirs-only",
                    "--max-depth", "1",
                    "--no-modtime",
                    "--no-mimetype",
                    "--config", (Format-CliArg $script:RcloneConf)
                ) -join " "
            }

            try {
                $script:PickerProc    = New-RcloneProcess -ArgString $argStr -RedirectStreams
                $script:PickerOutTask = $script:PickerProc.StandardOutput.ReadToEndAsync()
                $script:PickerErrTask = $script:PickerProc.StandardError.ReadToEndAsync()
                $pickerTimer.Start()
            } catch {
                $pbLoading.Visibility   = "Collapsed"
                $txtPStatus.Text        = "讀取失敗：$($_.Exception.Message)"
                $btnRefresh.IsEnabled   = $true
                $btnNewFolder.IsEnabled = $true
                $btnSelect.IsEnabled    = $true
            }
        }

        $pickerTimer.Add_Tick({
            if ($null -ne $script:PickerProc -and $script:PickerProc.HasExited -and
                $script:PickerOutTask.IsCompleted -and $script:PickerErrTask.IsCompleted) {
                $pickerTimer.Stop()
                $code    = $script:PickerProc.ExitCode
                $outText = $script:PickerOutTask.Result
                $errMsg  = if ($script:PickerErrTask.Result) { $script:PickerErrTask.Result.Trim() } else { "" }
                $script:PickerProc.Dispose()
                $script:PickerProc    = $null
                $script:PickerOutTask = $null
                $script:PickerErrTask = $null

                $pbLoading.Visibility   = "Collapsed"
                $btnRefresh.IsEnabled   = $true
                $btnNewFolder.IsEnabled = $true
                $btnSelect.IsEnabled    = $true

                if ($code -eq 0) {
                    $folders = New-Object System.Collections.Generic.List[string]
                    if (-not [string]::IsNullOrWhiteSpace($outText)) {
                        try {
                            $parsed = $outText | ConvertFrom-Json
                            foreach ($it in @($parsed)) {
                                if ($null -ne $it -and -not [string]::IsNullOrWhiteSpace([string]$it.Name)) {
                                    $fName = ([string]$it.Name).Trim().TrimEnd('/')
                                    $folders.Add($fName)
                                    if (-not [string]::IsNullOrWhiteSpace([string]$it.ID)) {
                                        $childKey = if ([string]::IsNullOrEmpty($script:PickerCurrentPath)) { $fName } else { "$($script:PickerCurrentPath)/$fName" }
                                        $script:CloudFolderIdCache[$childKey] = [string]$it.ID
                                    }
                                }
                            }
                        } catch {}
                    }
                    $sorted = @($folders | Sort-Object)
                    $script:CloudDirCache[$script:PickerCurrentPath] = $sorted
                    $script:PickerAllFolders = $sorted
                    & $applyFilter
                    $txtPStatus.Text = "共找到 $($sorted.Count) 個子資料夾"
                } else {
                    if ($errMsg -match "token expired|invalid_grant|couldn't fetch token|401 Unauthorized") {
                        $txtPStatus.Text = "Google 登入授權已過期，請重新登入。"
                        if (Prompt-TokenExpiredRelogin -OwnerWindow $pWin) {
                            $script:PickerReloginRequested = $true
                            $pWin.DialogResult = $false
                            $pWin.Close()
                            return
                        }
                    } elseif ($errMsg -match "directory not found" -and -not [string]::IsNullOrEmpty($script:PickerCurrentPath)) {
                        $script:CloudFolderIdCache.Remove($script:PickerCurrentPath)
                        $script:CloudDirCache.Remove($script:PickerCurrentPath)
                        $txtPStatus.Text = "找不到「$($script:PickerCurrentPath)」，已改為顯示雲端根目錄"
                        & $loadDir "" -ForceRefresh
                        return
                    } else {
                        $txtPStatus.Text = "無法讀取雲端資料夾（錯誤碼：$code）：$errMsg"
                    }
                    $script:PickerAllFolders = @()
                    & $applyFilter
                }
                & $updatePreview
            }
        })

        $txtFilter.Add_TextChanged({
            & $applyFilter
            & $updatePreview
        })

        $lstFolders.Add_SelectionChanged({ & $updatePreview })

        $lstFolders.Add_MouseDoubleClick({
            $sel = $lstFolders.SelectedItem
            if ($sel) {
                $next = if ([string]::IsNullOrEmpty($script:PickerCurrentPath)) { [string]$sel } else { "$($script:PickerCurrentPath)/$sel" }
                & $loadDir $next
            }
        })

        $btnUp.Add_Click({
            if ([string]::IsNullOrEmpty($script:PickerCurrentPath)) { return }
            $parts = $script:PickerCurrentPath -split '/'
            if ($parts.Length -le 1) {
                & $loadDir ""
            } else {
                & $loadDir (($parts[0..($parts.Length - 2)]) -join '/')
            }
        })

        $btnRefresh.Add_Click({ & $loadDir $script:PickerCurrentPath -ForceRefresh })

        $btnNewFolder.Add_Click({
            $newName = Show-InputDialog -Title "新增雲端資料夾" -Prompt "請輸入要建立的新資料夾名稱：" -OwnerWindow $pWin
            if ([string]::IsNullOrWhiteSpace($newName)) { return }
            if (-not (Test-SafeRemotePath $newName) -or $newName -match '[/\\]') {
                Show-MsgBox -Message "資料夾名稱不可包含斜線或特殊非法字元。" -Title "名稱無效" -Icon Warning -OwnerWindow $pWin | Out-Null
                return
            }
            $targetNew = if ([string]::IsNullOrEmpty($script:PickerCurrentPath)) { $newName } else { "$($script:PickerCurrentPath)/$newName" }
            $remoteTarget = "$($script:Settings.RemoteName):$targetNew"
            $argStr = @("mkdir", (Format-CliArg $remoteTarget), "--config", (Format-CliArg $script:RcloneConf)) -join " "
            $p = New-RcloneProcess -ArgString $argStr
            $p.WaitForExit()
            $mkCode = $p.ExitCode
            $p.Dispose()
            if ($mkCode -eq 0) {
                $script:CloudDirCache.Remove($script:PickerCurrentPath)
                & $loadDir $script:PickerCurrentPath -ForceRefresh
            } else {
                Show-MsgBox -Message "建立雲端資料夾失敗（錯誤碼：$mkCode）。" -Title "錯誤" -Icon Error -OwnerWindow $pWin | Out-Null
            }
        })

        $btnSelect.Add_Click({
            $sel = $lstFolders.SelectedItem
            if ($sel) {
                $script:PickerResultPath = if ([string]::IsNullOrEmpty($script:PickerCurrentPath)) { [string]$sel } else { "$($script:PickerCurrentPath)/$sel" }
            } else {
                $script:PickerResultPath = $script:PickerCurrentPath
            }
            $pWin.DialogResult = $true
            $pWin.Close()
        })

        $pWin.Add_Closing({
            $pickerTimer.Stop()
            if ($null -ne $script:PickerProc -and -not $script:PickerProc.HasExited) {
                try { $script:PickerProc.Kill() } catch {}
            }
        })

        $pWin.Add_Loaded({ & $loadDir $cleanInit })

        $dlgRes = $pWin.ShowDialog()
        if ($script:PickerReloginRequested) {
            Invoke-GoogleLoginFlow
            return $null
        }
        if ($dlgRes -eq $true) {
            return $script:PickerResultPath
        }
        return $null
    }

    # --- Settings Dialog (Safety/Filters & Export/Import Tabs) ---
    function Show-FilterSettingsDialog {
        [xml]$filterXml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="設定" Width="580" Height="590" WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize" Background="#F4F6F9" FontFamily="Microsoft JhengHei UI" FontSize="13">
    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <TabControl Grid.Row="0" Margin="0,0,0,12" Background="#F4F6F9" BorderBrush="#CBD5E1">
            <TabItem Padding="14,6">
                <TabItem.Header>
                    <TextBlock Text="安全與排除規則" FontWeight="SemiBold"/>
                </TabItem.Header>
                <Grid Margin="12">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <!-- Section 1: Safety Guards -->
                    <Border Grid.Row="0" Background="White" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14,12" Margin="0,0,0,10">
                        <StackPanel>
                            <TextBlock Text="安全防護設定" FontWeight="Bold" Foreground="#0F172A" Margin="0,0,0,8"/>
                            <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
                                <CheckBox x:Name="chkMaxDelete" Content="啟用大量刪除保護（單次刪除超過" VerticalContentAlignment="Center" Foreground="#1E293B"/>
                                <TextBox x:Name="txtMaxDeleteCount" Width="50" Height="26" Margin="6,0,6,0" Padding="4,2"
                                         VerticalContentAlignment="Center" HorizontalContentAlignment="Center" BorderBrush="#CBD5E1"/>
                                <TextBlock Text="個檔案時自動中止）" VerticalAlignment="Center" Foreground="#1E293B"/>
                            </StackPanel>
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <CheckBox x:Name="chkBackupDownload" Grid.Column="0" Content="「雲端 → 本機」覆蓋或刪除前，自動備份本機舊檔"
                                          VerticalContentAlignment="Center" Foreground="#1E293B"/>
                                <Button x:Name="btnOpenBackupDir" Grid.Column="1" Content="開啟備份資料夾" Height="28" Padding="10,2"
                                        Background="White" BorderBrush="#CBD5E1" Foreground="#334155" Cursor="Hand" FontSize="12"/>
                            </Grid>
                        </StackPanel>
                    </Border>

                    <!-- Section 2: Exclude Presets -->
                    <Border Grid.Row="1" Background="White" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14,12" Margin="0,0,0,10">
                        <StackPanel>
                            <TextBlock Text="常見排除規則（不納入同步）" FontWeight="Bold" Foreground="#0F172A" Margin="0,0,0,8"/>
                            <CheckBox x:Name="chkPresetOffice" Margin="0,0,0,6" Foreground="#1E293B">
                                <TextBlock Text="Office 暫存檔（~$*）"/>
                            </CheckBox>
                            <CheckBox x:Name="chkPresetSystem" Margin="0,0,0,6" Foreground="#1E293B">
                                <TextBlock Text="系統與暫存檔（*.tmp, *.bak, Thumbs.db, desktop.ini, .DS_Store）"/>
                            </CheckBox>
                            <CheckBox x:Name="chkPresetVideos" Margin="0,0,0,6" Foreground="#1E293B">
                                <TextBlock Text="大型影片檔（*.mp4, *.mov, *.avi, *.mkv）"/>
                            </CheckBox>
                            <CheckBox x:Name="chkPresetDev" Margin="0,0,0,8" Foreground="#1E293B">
                                <TextBlock Text="程式開發目錄（.git/, node_modules/, __pycache__/, .venv/）"/>
                            </CheckBox>
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="單檔大小上限：" VerticalAlignment="Center" Foreground="#334155" Margin="0,0,8,0"/>
                                <ComboBox x:Name="cmbMaxSize" Width="190" Height="30" VerticalContentAlignment="Center">
                                    <ComboBoxItem Content="不限制單檔大小" Tag="0"/>
                                    <ComboBoxItem Content="超過 100 MB 不同步" Tag="100"/>
                                    <ComboBoxItem Content="超過 500 MB 不同步" Tag="500"/>
                                    <ComboBoxItem Content="超過 1 GB (1024 MB) 不同步" Tag="1024"/>
                                </ComboBox>
                            </StackPanel>
                        </StackPanel>
                    </Border>

                    <!-- Section 3: Custom Rules -->
                    <Border Grid.Row="2" Background="White" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="14,12">
                        <Grid>
                            <Grid.RowDefinitions>
                                <RowDefinition Height="Auto"/>
                                <RowDefinition Height="*"/>
                            </Grid.RowDefinitions>
                            <TextBlock Grid.Row="0" Text="自訂排除規則（每行一條，例：*.iso 或 舊資料/**）" FontWeight="Bold" Foreground="#0F172A" Margin="0,0,0,6"/>
                            <TextBox x:Name="txtCustomFilters" Grid.Row="1" AcceptsReturn="True" TextWrapping="NoWrap"
                                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                                     FontFamily="Consolas, Microsoft JhengHei UI" FontSize="12" Padding="8"
                                     BorderBrush="#CBD5E1" Background="#F8FAFC"/>
                        </Grid>
                    </Border>
                </Grid>
            </TabItem>

            <TabItem Padding="14,6">
                <TabItem.Header>
                    <TextBlock Text="設定匯出 / 匯入" FontWeight="SemiBold"/>
                </TabItem.Header>
                <StackPanel Margin="14">
                    <Border Background="White" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="16,14" Margin="0,0,0,12">
                        <StackPanel>
                            <TextBlock Text="匯出設定（換電腦或備份用）" FontWeight="Bold" FontSize="14" Foreground="#0F172A" Margin="0,0,0,6"/>
                            <TextBlock TextWrapping="Wrap" Foreground="#475569" FontSize="12" LineHeight="18" Margin="0,0,0,10">
                                將目前所有的同步組別（名稱、路徑、同步方向）與安全排除規則匯出成 JSON 檔案，方便帶到實驗室電腦或新筆電還原使用。
                            </TextBlock>
                            <Border Background="#ECFDF5" BorderBrush="#A7F3D0" BorderThickness="1" CornerRadius="6" Padding="10,8" Margin="0,0,0,12">
                                <TextBlock Text="安全提醒：匯出的檔案「不會」包含 Google 帳號密碼、OAuth 憑證或任何登入 Token。" Foreground="#065F46" FontSize="12" TextWrapping="Wrap"/>
                            </Border>
                            <Button x:Name="btnExportSettings" Content="匯出設定檔 (.json)..." Height="36" Padding="16,0" HorizontalAlignment="Left"
                                    Background="#2563EB" Foreground="White" BorderThickness="0" FontWeight="SemiBold" Cursor="Hand"/>
                        </StackPanel>
                    </Border>

                    <Border Background="White" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="16,14">
                        <StackPanel>
                            <TextBlock Text="匯入設定（從其他電腦還原）" FontWeight="Bold" FontSize="14" Foreground="#0F172A" Margin="0,0,0,6"/>
                            <TextBlock TextWrapping="Wrap" Foreground="#475569" FontSize="12" LineHeight="18" Margin="0,0,0,12">
                                讀取先前匯出的設定檔，自動套用所有組別與排除規則（不會更動硬碟檔案與 Google 登入狀態；匯入後請記得確認各組別的本機路徑是否正確）。
                            </TextBlock>
                            <Button x:Name="btnImportSettings" Content="選擇並匯入設定檔 (.json)..." Height="36" Padding="16,0" HorizontalAlignment="Left"
                                    Background="White" BorderBrush="#CBD5E1" Foreground="#1E293B" FontWeight="SemiBold" Cursor="Hand"/>
                        </StackPanel>
                    </Border>
                </StackPanel>
            </TabItem>
        </TabControl>

        <!-- Footer -->
        <StackPanel Grid.Row="1" Orientation="Horizontal" HorizontalAlignment="Right">
            <Button x:Name="btnFilterCancel" Content="取消" Width="90" Height="34" Margin="0,0,8,0"
                    Background="White" BorderBrush="#CBD5E1" Foreground="#334155" IsCancel="True" Cursor="Hand"/>
            <Button x:Name="btnFilterSave" Content="儲存設定" Width="110" Height="34"
                    Background="#2563EB" Foreground="White" BorderThickness="0" FontWeight="SemiBold" IsDefault="True" Cursor="Hand"/>
        </StackPanel>
    </Grid>
</Window>
"@
        $fReader = New-Object System.Xml.XmlNodeReader $filterXml
        $fDlg = [Windows.Markup.XamlReader]::Load($fReader)
        $fDlg.Owner = $window
        Set-WindowIcon $fDlg

        $chkMaxDel   = $fDlg.FindName("chkMaxDelete")
        $tbMaxDel    = $fDlg.FindName("txtMaxDeleteCount")
        $chkBackup   = $fDlg.FindName("chkBackupDownload")
        $btnOpenBak  = $fDlg.FindName("btnOpenBackupDir")
        $chkOffice   = $fDlg.FindName("chkPresetOffice")
        $chkSystem   = $fDlg.FindName("chkPresetSystem")
        $chkVideos   = $fDlg.FindName("chkPresetVideos")
        $chkDev      = $fDlg.FindName("chkPresetDev")
        $cmbSize     = $fDlg.FindName("cmbMaxSize")
        $tbCustom    = $fDlg.FindName("txtCustomFilters")
        $btnExport   = $fDlg.FindName("btnExportSettings")
        $btnImport   = $fDlg.FindName("btnImportSettings")
        $btnSaveF    = $fDlg.FindName("btnFilterSave")
        $btnCancelF  = $fDlg.FindName("btnFilterCancel")

        $syncFilterControlsFromSettings = {
            $chkMaxDel.IsChecked = ($script:Settings.MaxDeleteLimit -gt 0)
            $tbMaxDel.Text       = if ($script:Settings.MaxDeleteLimit -gt 0) { [string]$script:Settings.MaxDeleteLimit } else { "10" }
            $tbMaxDel.IsEnabled  = [bool]$chkMaxDel.IsChecked
            $chkBackup.IsChecked = [bool]$script:Settings.BackupLocalOnDownload
            $chkOffice.IsChecked = [bool]$script:Settings.FilterPresets.OfficeTemp
            $chkSystem.IsChecked = [bool]$script:Settings.FilterPresets.SystemJunk
            $chkVideos.IsChecked = [bool]$script:Settings.FilterPresets.Videos
            $chkDev.IsChecked    = [bool]$script:Settings.FilterPresets.DevDirs
            $tbCustom.Text       = [string]$script:Settings.CustomFilters

            $targetTag = [string]$script:Settings.MaxFileSizeMB
            $cmbSize.SelectedIndex = 0
            for ($i = 0; $i -lt $cmbSize.Items.Count; $i++) {
                if ([string]$cmbSize.Items[$i].Tag -eq $targetTag) {
                    $cmbSize.SelectedIndex = $i
                    break
                }
            }
        }
        & $syncFilterControlsFromSettings

        $chkMaxDel.Add_Checked({ $tbMaxDel.IsEnabled = $true })
        $chkMaxDel.Add_Unchecked({ $tbMaxDel.IsEnabled = $false })

        $btnOpenBak.Add_Click({
            if (-not (Test-Path $script:BackupRoot)) {
                New-Item -ItemType Directory -Force -Path $script:BackupRoot | Out-Null
            }
            Start-Process "explorer.exe" -ArgumentList (Format-CliArg $script:BackupRoot) | Out-Null
        })

        $btnExport.Add_Click({
            $sfd = New-Object System.Windows.Forms.SaveFileDialog
            $sfd.Title = "匯出組別與排除設定（不含 Google 憑證）"
            $sfd.Filter = "JSON 設定檔 (*.json)|*.json"
            $sfd.FileName = "gdrive-sync-settings.json"
            $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($fDlg)).Handle
            $win32Owner = New-Object GDriveSyncWin32.Win32WindowOwner($hwnd)
            if ($sfd.ShowDialog($win32Owner) -ne [System.Windows.Forms.DialogResult]::OK) { return }

            try {
                $profilesExport = @()
                foreach ($p in $script:Settings.Profiles) {
                    $profilesExport += [ordered]@{
                        Name       = [string]$p.Name
                        LocalPath  = [string]$p.LocalPath
                        RemotePath = ([string]$p.RemotePath).Trim().Trim('/', '\')
                        SyncMode   = [string]$p.SyncMode
                    }
                }
                $exportObj = [ordered]@{
                    ExportVersion         = 1
                    ExportedAt            = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                    ActiveProfile         = [string]$script:Settings.ActiveProfile
                    MaxDeleteLimit        = [int]$script:Settings.MaxDeleteLimit
                    BackupLocalOnDownload = [bool]$script:Settings.BackupLocalOnDownload
                    MaxFileSizeMB         = [int]$script:Settings.MaxFileSizeMB
                    FilterPresets         = [ordered]@{
                        OfficeTemp = [bool]$script:Settings.FilterPresets.OfficeTemp
                        SystemJunk = [bool]$script:Settings.FilterPresets.SystemJunk
                        Videos     = [bool]$script:Settings.FilterPresets.Videos
                        DevDirs    = [bool]$script:Settings.FilterPresets.DevDirs
                    }
                    CustomFilters         = [string]$script:Settings.CustomFilters
                    Profiles              = $profilesExport
                }
                $json = $exportObj | ConvertTo-Json -Depth 5
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($sfd.FileName, $json + [Environment]::NewLine, $utf8NoBom)
                Show-MsgBox -Message "已成功匯出設定至：`r`n$($sfd.FileName)`r`n`r`n（此檔案僅包含組別與排除規則，未含任何帳號密碼或憑證）" -Title "匯出完成" -Icon Information -OwnerWindow $fDlg | Out-Null
                Append-LogLine "已匯出組別與安全設定至：$($sfd.FileName)"
            } catch {
                Show-MsgBox -Message "匯出失敗：$($_.Exception.Message)" -Title "匯出錯誤" -Icon Error -OwnerWindow $fDlg | Out-Null
            }
        })

        $btnImport.Add_Click({
            $ofd = New-Object System.Windows.Forms.OpenFileDialog
            $ofd.Title = "選擇要匯入的設定檔（.json）"
            $ofd.Filter = "JSON 設定檔 (*.json)|*.json"
            $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($fDlg)).Handle
            $win32Owner = New-Object GDriveSyncWin32.Win32WindowOwner($hwnd)
            if ($ofd.ShowDialog($win32Owner) -ne [System.Windows.Forms.DialogResult]::OK) { return }

            try {
                $raw = [System.IO.File]::ReadAllText($ofd.FileName, [System.Text.Encoding]::UTF8)
                $imp = $raw | ConvertFrom-Json
                if ($null -eq $imp -or $null -eq $imp.Profiles -or @($imp.Profiles).Count -lt 1) {
                    Show-MsgBox -Message "此設定檔格式不正確或未包含任何同步組別。" -Title "無法匯入" -Icon Warning -OwnerWindow $fDlg | Out-Null
                    return
                }

                $newList = New-Object System.Collections.ArrayList
                foreach ($item in @($imp.Profiles)) {
                    $pName = if ($item.Name) { ([string]$item.Name).Trim() } else { "預設組別" }
                    $rPath = if ($null -ne $item.RemotePath) { (([string]$item.RemotePath).Trim().Trim('/', '\')) -replace '\\', '/' } else { "" }
                    if (-not [string]::IsNullOrEmpty($rPath) -and -not (Test-SafeRemotePath $rPath)) {
                        Show-MsgBox -Message "組別「$pName」包含不安全的雲端路徑字元，已中止匯入。" -Title "無法匯入" -Icon Warning -OwnerWindow $fDlg | Out-Null
                        return
                    }
                    $lPath = if ($item.LocalPath) { [string]$item.LocalPath } else { Join-Path ([Environment]::GetFolderPath("Desktop")) $pName }
                    $sMode = [string]$item.SyncMode
                    if ($sMode -notin @("upload", "download")) { $sMode = "upload" }
                    $null = $newList.Add([PSCustomObject]@{
                        Name            = $pName
                        LocalPath       = $lPath
                        RemotePath      = $rPath
                        SyncMode        = $sMode
                        LastSyncTime    = ""
                        LastSyncMode    = ""
                        LastSyncMachine = ""
                    })
                }

                $ans = Show-MsgBox -Message "此檔案包含 $($newList.Count) 個同步組別與安全排除規則。`r`n匯入將覆蓋目前的組別與規則設定（不會影響 Google 帳號登入狀態與硬碟檔案），確定要匯入嗎？" -Title "確認匯入設定" -Buttons YesNo -Icon Question -OwnerWindow $fDlg
                if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }

                $script:Settings.Profiles = $newList
                if ($imp.ActiveProfile) {
                    $script:Settings.ActiveProfile = [string]$imp.ActiveProfile
                } else {
                    $script:Settings.ActiveProfile = $newList[0].Name
                }
                if ($null -ne $imp.MaxDeleteLimit) { $script:Settings.MaxDeleteLimit = [int]$imp.MaxDeleteLimit }
                if ($null -ne $imp.BackupLocalOnDownload) { $script:Settings.BackupLocalOnDownload = [bool]$imp.BackupLocalOnDownload }
                if ($null -ne $imp.MaxFileSizeMB) { $script:Settings.MaxFileSizeMB = [int]$imp.MaxFileSizeMB }
                if ($null -ne $imp.FilterPresets) {
                    if ($null -ne $imp.FilterPresets.OfficeTemp) { $script:Settings.FilterPresets.OfficeTemp = [bool]$imp.FilterPresets.OfficeTemp }
                    if ($null -ne $imp.FilterPresets.SystemJunk) { $script:Settings.FilterPresets.SystemJunk = [bool]$imp.FilterPresets.SystemJunk }
                    if ($null -ne $imp.FilterPresets.Videos)     { $script:Settings.FilterPresets.Videos     = [bool]$imp.FilterPresets.Videos }
                    if ($null -ne $imp.FilterPresets.DevDirs)    { $script:Settings.FilterPresets.DevDirs    = [bool]$imp.FilterPresets.DevDirs }
                }
                if ($null -ne $imp.CustomFilters) { $script:Settings.CustomFilters = [string]$imp.CustomFilters }

                Save-Settings
                Write-FiltersFile
                & $syncFilterControlsFromSettings
                Refresh-ProfileCombo
                Load-ActiveProfileIntoUI
                Append-LogLine "已成功匯入組別與設定（共 $($newList.Count) 個組別），並已套用至工具。"
                Show-MsgBox -Message "設定匯入完成！提醒：若換了新電腦，記得確認各組別的本機資料夾路徑是否正確。" -Title "匯入完成" -Icon Information -OwnerWindow $fDlg | Out-Null
            } catch {
                Show-MsgBox -Message "讀取或解析設定檔失敗：$($_.Exception.Message)" -Title "匯入錯誤" -Icon Error -OwnerWindow $fDlg | Out-Null
            }
        })

        $btnSaveF.Add_Click({
            $maxDelVal = 0
            if ($chkMaxDel.IsChecked) {
                $parsedInt = 0
                if (-not [int]::TryParse($tbMaxDel.Text.Trim(), [ref]$parsedInt) -or $parsedInt -lt 1) {
                    Show-MsgBox -Message "「單次最多刪除筆數」請輸入大於 0 的整數。" -Title "數值無效" -Icon Warning -OwnerWindow $fDlg | Out-Null
                    return
                }
                $maxDelVal = $parsedInt
            }

            $script:Settings.MaxDeleteLimit        = $maxDelVal
            $script:Settings.BackupLocalOnDownload = [bool]$chkBackup.IsChecked
            $script:Settings.FilterPresets.OfficeTemp = [bool]$chkOffice.IsChecked
            $script:Settings.FilterPresets.SystemJunk = [bool]$chkSystem.IsChecked
            $script:Settings.FilterPresets.Videos     = [bool]$chkVideos.IsChecked
            $script:Settings.FilterPresets.DevDirs    = [bool]$chkDev.IsChecked
            $script:Settings.MaxFileSizeMB         = [int]$cmbSize.SelectedItem.Tag
            $script:Settings.CustomFilters         = $tbCustom.Text.Trim()

            Save-Settings
            Write-FiltersFile
            $fDlg.DialogResult = $true
            $fDlg.Close()
        })

        if ($fDlg.ShowDialog() -eq $true) {
            Append-LogLine "已更新排除規則與安全防護設定。"
        }
    }

    # --- Main Window WPF XAML ---
    [xml]$mainXml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Google 雲端同步工具" Width="860" Height="780" MinWidth="780" MinHeight="660"
        WindowStartupLocation="CenterScreen" Background="#F4F6F9"
        FontFamily="Microsoft JhengHei UI" FontSize="13">
    <Window.Resources>
        <Style TargetType="Border" x:Key="Card">
            <Setter Property="Background" Value="White"/>
            <Setter Property="BorderBrush" Value="#E2E8F0"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="CornerRadius" Value="10"/>
            <Setter Property="Padding" Value="16,12"/>
            <Setter Property="Margin" Value="0,0,0,10"/>
        </Style>
        <Style TargetType="Button" x:Key="SecBtn">
            <Setter Property="Background" Value="White"/>
            <Setter Property="Foreground" Value="#1E293B"/>
            <Setter Property="BorderBrush" Value="#CBD5E1"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="12,6"/>
            <Setter Property="Height" Value="34"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>
        <Style TargetType="Button" x:Key="PrimaryBtn">
            <Setter Property="Background" Value="#2563EB"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="18,6"/>
            <Setter Property="Height" Value="38"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>
        <Style TargetType="Button" x:Key="DangerBtn">
            <Setter Property="Background" Value="#FEF2F2"/>
            <Setter Property="Foreground" Value="#B91C1C"/>
            <Setter Property="BorderBrush" Value="#FECACA"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="14,6"/>
            <Setter Property="Height" Value="38"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>
        <Style TargetType="TextBox" x:Key="InputBox">
            <Setter Property="Height" Value="34"/>
            <Setter Property="Padding" Value="8,6"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="BorderBrush" Value="#CBD5E1"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Background" Value="White"/>
        </Style>
    </Window.Resources>

    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
        </Grid.RowDefinitions>

        <!-- Card 1: Header & Account Status -->
        <Border Grid.Row="0" Style="{StaticResource Card}">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0" VerticalAlignment="Center">
                    <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                        <Image x:Name="imgHeaderLogo" Width="28" Height="28" VerticalAlignment="Center" Margin="0,0,8,0"/>
                        <TextBlock Text="Google 雲端同步工具" FontSize="17" FontWeight="Bold" Foreground="#0F172A" VerticalAlignment="Center"/>
                        <Border x:Name="bdIntegrityBadge" Background="#ECFDF5" BorderBrush="#A7F3D0" BorderThickness="1"
                                CornerRadius="4" Padding="8,2" Margin="10,0,0,0" VerticalAlignment="Center">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE72E;" FontSize="11" Foreground="#047857"
                                           VerticalAlignment="Center" Margin="0,0,4,0"/>
                                <TextBlock x:Name="txtIntegrityBadge" Text="核心已驗證" FontSize="11" Foreground="#047857" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                    <Border x:Name="bdAuthPill" Background="#FEF3C7" CornerRadius="12" Padding="10,4" HorizontalAlignment="Left">
                        <TextBlock x:Name="txtAuthStatus" Text="檢查帳號狀態中..." Foreground="#92400E" FontSize="12" FontWeight="SemiBold"/>
                    </Border>
                </StackPanel>

                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="btnSettings" Style="{StaticResource SecBtn}" Margin="0,0,8,0">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE713;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                            <TextBlock Text="設定" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="btnLogin" Style="{StaticResource SecBtn}" Margin="0,0,8,0">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE77B;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                            <TextBlock x:Name="txtBtnLogin" Text="登入 / 綁定帳號" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="btnLogout" Style="{StaticResource SecBtn}" Foreground="#B91C1C" BorderBrush="#FECACA" Visibility="Collapsed">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE7E8;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                            <TextBlock Text="登出" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                </StackPanel>
            </Grid>
        </Border>

        <!-- Card 2: Profile & Folder Paths -->
        <Border Grid.Row="1" Style="{StaticResource Card}">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="92"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>

                <!-- Profile Row -->
                <TextBlock Grid.Row="0" Grid.Column="0" Text="同步組別：" Foreground="#475569" FontWeight="SemiBold" VerticalAlignment="Center" Margin="0,0,0,10"/>
                <Grid Grid.Row="0" Grid.Column="1" Margin="0,0,8,10">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <ComboBox x:Name="cmbProfiles" Grid.Column="0" Height="34" Margin="0,0,6,0" VerticalContentAlignment="Center" Padding="8,4"/>
                    <Button x:Name="btnRenameProfile" Grid.Column="1" Style="{StaticResource SecBtn}" Width="34" Height="34" Padding="0" ToolTip="重新命名目前組別">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE70F;" FontSize="13" VerticalAlignment="Center" HorizontalAlignment="Center"/>
                    </Button>
                </Grid>
                <Button x:Name="btnAddProfile" Grid.Row="0" Grid.Column="2" Style="{StaticResource SecBtn}" Margin="0,0,8,10">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE710;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="新增組別" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
                <Button x:Name="btnDeleteProfile" Grid.Row="0" Grid.Column="3" Style="{StaticResource SecBtn}" Margin="0,0,0,10">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE74D;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="刪除組別" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>

                <!-- Local Path Row -->
                <TextBlock Grid.Row="1" Grid.Column="0" Text="本機資料夾：" Foreground="#475569" FontWeight="SemiBold" VerticalAlignment="Center" Margin="0,0,0,10"/>
                <TextBox x:Name="txtLocalPath" Grid.Row="1" Grid.Column="1" Style="{StaticResource InputBox}" Margin="0,0,8,10"/>
                <Button x:Name="btnBrowseLocal" Grid.Row="1" Grid.Column="2" Style="{StaticResource SecBtn}" Margin="0,0,8,10">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE8E5;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="瀏覽本機..." VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
                <Button x:Name="btnOpenLocal" Grid.Row="1" Grid.Column="3" Style="{StaticResource SecBtn}" Margin="0,0,0,10">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE8A7;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="開啟資料夾" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>

                <!-- Remote Path Row -->
                <TextBlock Grid.Row="2" Grid.Column="0" Text="雲端資料夾：" Foreground="#475569" FontWeight="SemiBold" VerticalAlignment="Center" Margin="0,0,0,8"/>
                <TextBox x:Name="txtRemotePath" Grid.Row="2" Grid.Column="1" Style="{StaticResource InputBox}" Margin="0,0,8,8"/>
                <Button x:Name="btnBrowseCloud" Grid.Row="2" Grid.Column="2" Style="{StaticResource SecBtn}" Margin="0,0,8,8"
                        Background="#EFF6FF" BorderBrush="#BFDBFE" Foreground="#1D4ED8" FontWeight="SemiBold">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE753;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="瀏覽雲端..." VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
                <Button x:Name="btnOpenCloud" Grid.Row="2" Grid.Column="3" Style="{StaticResource SecBtn}" Margin="0,0,0,8">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE774;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                        <TextBlock Text="開啟雲端網頁" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>

                <!-- Last Sync History Row -->
                <TextBlock Grid.Row="3" Grid.Column="0" Text="同步紀錄：" Foreground="#64748B" FontSize="12" VerticalAlignment="Center"/>
                <TextBlock x:Name="txtLastSyncInfo" Grid.Row="3" Grid.Column="1" Grid.ColumnSpan="3"
                           Text="此組別尚未執行過正式同步" Foreground="#64748B" FontSize="12" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
            </Grid>
        </Border>

        <!-- Card 3: Sync Direction Selector -->
        <Border Grid.Row="2" Style="{StaticResource Card}">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <TextBlock Grid.Row="0" Text="同步方向模式" Foreground="#475569" FontWeight="SemiBold" Margin="0,0,0,8"/>
                <Grid Grid.Row="1">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="12"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>

                    <Border Grid.Column="0" Background="#F8FAFC" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="12,10">
                        <RadioButton x:Name="rbModeUpload" GroupName="SyncDir" IsChecked="True" VerticalContentAlignment="Center">
                            <StackPanel>
                                <TextBlock Text="本機 → 雲端（上傳同步，以本機為準）" FontWeight="SemiBold" Foreground="#0F172A"/>
                                <TextBlock Text="將本機的新增、修改、搬移位置與刪除同步到 Google 雲端" FontSize="11" Foreground="#64748B" TextWrapping="Wrap"/>
                            </StackPanel>
                        </RadioButton>
                    </Border>

                    <Border Grid.Column="2" Background="#F8FAFC" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="12,10">
                        <RadioButton x:Name="rbModeDownload" GroupName="SyncDir" VerticalContentAlignment="Center">
                            <StackPanel>
                                <TextBlock Text="雲端 → 本機（下載同步，以雲端為準）" FontWeight="SemiBold" Foreground="#0F172A"/>
                                <TextBlock Text="將 Google 雲端最新檔案與資料夾結構同步回這台電腦" FontSize="11" Foreground="#64748B" TextWrapping="Wrap"/>
                            </StackPanel>
                        </RadioButton>
                    </Border>
                </Grid>
            </Grid>
        </Border>

        <!-- Card 4: Action Bar & Progress -->
        <Border Grid.Row="3" Style="{StaticResource Card}">
            <StackPanel>
                <Grid Margin="0,0,0,10">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>

                    <Button x:Name="btnDryRun" Grid.Column="0" Style="{StaticResource SecBtn}" Height="38" Margin="0,0,8,0">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE721;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                            <TextBlock Text="預覽變更 (Dry Run)" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>

                    <Button x:Name="btnRunSync" Grid.Column="1" Style="{StaticResource PrimaryBtn}" Margin="0,0,8,0">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE895;" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock x:Name="txtBtnRunSync" Text="開始上傳 (本機 → 雲端)" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>

                    <Button x:Name="btnStop" Grid.Column="2" Style="{StaticResource DangerBtn}" IsEnabled="False">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE71A;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                            <TextBlock Text="停止" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>

                    <Button x:Name="btnShortcut" Grid.Column="4" Style="{StaticResource SecBtn}" Height="38">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE8A5;" VerticalAlignment="Center" Margin="0,0,6,0"/>
                            <TextBlock Text="桌面捷徑" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                </Grid>

                <ProgressBar x:Name="pbSync" Height="6" Minimum="0" Maximum="100" Value="0" IsIndeterminate="False"
                             Foreground="#2563EB" Background="#E2E8F0" BorderThickness="0" Margin="0,0,0,6"/>

                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock x:Name="txtLiveStatus" Grid.Column="0" Text="待機中 — 換電腦建議先「雲端 → 本機」，改完檔案再「本機 → 雲端」（可先按預覽確認）。"
                               Foreground="#475569" FontSize="12" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
                    <TextBlock x:Name="txtElapsed" Grid.Column="1" Text="00:00" Foreground="#64748B" FontFamily="Consolas"
                               FontSize="12" VerticalAlignment="Center" Margin="12,0,0,0"/>
                </Grid>
            </StackPanel>
        </Border>

        <!-- Card 5: Summary Banner & Log Console -->
        <Border Grid.Row="4" Style="{StaticResource Card}" Margin="0">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>

                <Grid Grid.Row="0" Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock Grid.Column="0" Text="執行紀錄與即時輸出" Foreground="#475569" FontWeight="SemiBold" VerticalAlignment="Center"/>
                    <Button x:Name="btnCopyLog" Grid.Column="1" Style="{StaticResource SecBtn}" Height="28" Padding="10,2" Margin="0,0,8,0">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock FontFamily="Segoe MDL2 Assets" Text="&#xE8C8;" FontSize="12" VerticalAlignment="Center" Margin="0,0,5,0"/>
                            <TextBlock Text="複製紀錄" FontSize="12" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="btnClearLog" Grid.Column="2" Content="清除紀錄" Style="{StaticResource SecBtn}" Height="28" Padding="10,2" FontSize="12"/>
                </Grid>

                <Border x:Name="bdSummary" Grid.Row="1" Background="#F1F5F9" BorderBrush="#CBD5E1" BorderThickness="1"
                        CornerRadius="6" Padding="10,6" Margin="0,0,0,8" Visibility="Collapsed">
                    <TextBlock x:Name="txtSummary" Text="" Foreground="#0F172A" FontSize="12" FontWeight="SemiBold" TextWrapping="Wrap"/>
                </Border>

                <TextBox x:Name="txtLog" Grid.Row="2" Background="#0F172A" Foreground="#E2E8F0"
                         FontFamily="Consolas, Microsoft JhengHei UI" FontSize="12"
                         IsReadOnly="True" AcceptsReturn="True" TextWrapping="NoWrap"
                         VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                         BorderThickness="0" Padding="10"/>
            </Grid>
        </Border>
    </Grid>
</Window>
"@

    $mainReader = New-Object System.Xml.XmlNodeReader $mainXml
    $window = [Windows.Markup.XamlReader]::Load($mainReader)
    Set-WindowIcon $window

    # --- Bind Named Controls ---
    $imgHeaderLogo     = $window.FindName("imgHeaderLogo")
    if (Test-Path $script:AppIconPng) {
        try {
            $imgHeaderLogo.Source = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]::new($script:AppIconPng))
        } catch {}
    }
    $bdIntegrityBadge  = $window.FindName("bdIntegrityBadge")
    $txtIntegrityBadge = $window.FindName("txtIntegrityBadge")
    $bdAuthPill        = $window.FindName("bdAuthPill")
    $txtAuthStatus     = $window.FindName("txtAuthStatus")
    $btnSettings       = $window.FindName("btnSettings")
    $btnLogin          = $window.FindName("btnLogin")
    $txtBtnLogin       = $window.FindName("txtBtnLogin")
    $btnLogout         = $window.FindName("btnLogout")

    $cmbProfiles       = $window.FindName("cmbProfiles")
    $btnRenameProfile  = $window.FindName("btnRenameProfile")
    $btnAddProfile     = $window.FindName("btnAddProfile")
    $btnDeleteProfile  = $window.FindName("btnDeleteProfile")
    $txtLocalPath      = $window.FindName("txtLocalPath")
    $btnBrowseLocal    = $window.FindName("btnBrowseLocal")
    $btnOpenLocal      = $window.FindName("btnOpenLocal")
    $txtRemotePath     = $window.FindName("txtRemotePath")
    $btnBrowseCloud    = $window.FindName("btnBrowseCloud")
    $btnOpenCloud      = $window.FindName("btnOpenCloud")
    $txtLastSyncInfo   = $window.FindName("txtLastSyncInfo")

    $rbModeUpload      = $window.FindName("rbModeUpload")
    $rbModeDownload    = $window.FindName("rbModeDownload")

    $btnDryRun         = $window.FindName("btnDryRun")
    $btnRunSync        = $window.FindName("btnRunSync")
    $txtBtnRunSync     = $window.FindName("txtBtnRunSync")
    $btnStop           = $window.FindName("btnStop")
    $btnShortcut       = $window.FindName("btnShortcut")

    $pbSync            = $window.FindName("pbSync")
    $txtLiveStatus     = $window.FindName("txtLiveStatus")
    $txtElapsed        = $window.FindName("txtElapsed")

    $bdSummary         = $window.FindName("bdSummary")
    $txtSummary        = $window.FindName("txtSummary")
    $txtLog            = $window.FindName("txtLog")
    $btnCopyLog        = $window.FindName("btnCopyLog")
    $btnClearLog       = $window.FindName("btnClearLog")

    # --- Logging Helpers ---
    function Append-Log {
        param([string]$Text)
        if ([string]::IsNullOrEmpty($Text)) { return }
        $normalized = $Text -replace "`r?`n", "`r`n"
        if ($txtLog.Text.Length -gt 200000) {
            $txtLog.Clear()
        }
        $txtLog.AppendText($normalized)
        $txtLog.ScrollToEnd()
    }

    function Append-LogLine {
        param([string]$Line)
        $ts = (Get-Date).ToString("HH:mm:ss")
        Append-Log "[$ts] $Line`r`n"
    }

    # --- UI Sync Helpers ---
    $brushGreenBg   = [Windows.Media.BrushConverter]::new().ConvertFromString("#DCFCE7")
    $brushGreenFg   = [Windows.Media.BrushConverter]::new().ConvertFromString("#166534")
    $brushAmberBg   = [Windows.Media.BrushConverter]::new().ConvertFromString("#FEF3C7")
    $brushAmberFg   = [Windows.Media.BrushConverter]::new().ConvertFromString("#92400E")
    $brushRedBg     = [Windows.Media.BrushConverter]::new().ConvertFromString("#FEE2E2")
    $brushRedFg     = [Windows.Media.BrushConverter]::new().ConvertFromString("#B91C1C")
    $brushSlateFg   = [Windows.Media.BrushConverter]::new().ConvertFromString("#475569")
    $brushBlueFg    = [Windows.Media.BrushConverter]::new().ConvertFromString("#1D4ED8")
    $brushNeutralBg = [Windows.Media.BrushConverter]::new().ConvertFromString("#F1F5F9")

    function Update-IntegrityUI {
        $ok = Test-RcloneIntegrity
        $txtIntegrityBadge.Text = $script:IntegrityMsg
        if ($ok) {
            $bdIntegrityBadge.Background  = $brushGreenBg
            $txtIntegrityBadge.Foreground = $brushGreenFg
        } else {
            $bdIntegrityBadge.Background  = $brushRedBg
            $txtIntegrityBadge.Foreground = $brushRedFg
        }
    }

    function Update-AuthUI {
        if (Test-GoogleAuth) {
            if (-not $script:ConfProtected) {
                Protect-ConfFile
                $script:ConfProtected = $true
            }
            $bdAuthPill.Background  = $brushGreenBg
            $txtAuthStatus.Foreground = $brushGreenFg
            $txtAuthStatus.Text     = "已綁定 Google 雲端 ($($script:Settings.RemoteName))"
            $txtBtnLogin.Text       = "切換 / 重登帳號"
            $btnLogout.Visibility   = "Visible"
        } else {
            $script:ConfProtected   = $false
            $bdAuthPill.Background  = $brushAmberBg
            $txtAuthStatus.Foreground = $brushAmberFg
            $txtAuthStatus.Text     = "尚未登入 Google 雲端（請先點右側按鈕登入）"
            $txtBtnLogin.Text       = "登入 / 綁定帳號"
            $btnLogout.Visibility   = "Collapsed"
        }
    }

    function Update-ModeUI {
        if ($rbModeDownload.IsChecked) {
            $script:CurrentMode = "download"
            $txtBtnRunSync.Text = "開始下載 (雲端 → 本機)"
        } else {
            $script:CurrentMode = "upload"
            $txtBtnRunSync.Text = "開始上傳 (本機 → 雲端)"
        }
    }

    function Refresh-ProfileCombo {
        $script:IsLoadingUI = $true
        $cmbProfiles.Items.Clear()
        foreach ($p in $script:Settings.Profiles) {
            $null = $cmbProfiles.Items.Add($p.Name)
        }
        $cmbProfiles.SelectedItem = $script:Settings.ActiveProfile
        $btnDeleteProfile.IsEnabled = ($script:Settings.Profiles.Count -gt 1)
        $script:IsLoadingUI = $false
    }

    function Update-LastSyncUI {
        $p = Get-ActiveProfile
        if ($null -eq $p -or [string]::IsNullOrWhiteSpace($p.LastSyncTime)) {
            $txtLastSyncInfo.Text = "此組別尚未執行過正式同步"
        } else {
            $txtLastSyncInfo.Text = "上次同步：$($p.LastSyncTime) ｜ $($p.LastSyncMode) ｜ 電腦：$($p.LastSyncMachine)"
        }
    }

    function Load-ActiveProfileIntoUI {
        $p = Get-ActiveProfile
        if ($null -eq $p) { return }
        $script:IsLoadingUI = $true
        $txtLocalPath.Text  = $p.LocalPath
        $txtRemotePath.Text = $p.RemotePath
        if ($p.SyncMode -eq "download") {
            $rbModeDownload.IsChecked = $true
        } else {
            $rbModeUpload.IsChecked = $true
        }
        $script:IsLoadingUI = $false
        Update-ModeUI
        Update-LastSyncUI
    }

    function Save-UIIntoActiveProfile {
        if ($script:IsLoadingUI) { return }
        $p = Get-ActiveProfile
        if ($null -eq $p) { return }
        $p.LocalPath  = $txtLocalPath.Text.Trim()
        $p.RemotePath = ($txtRemotePath.Text.Trim().Trim('/', '\')) -replace '\\', '/'
        $p.SyncMode   = if ($rbModeDownload.IsChecked) { "download" } else { "upload" }
        Save-Settings
    }

    function Set-RunningState {
        param([bool]$IsRunning)
        $btnDryRun.IsEnabled        = -not $IsRunning
        $btnRunSync.IsEnabled       = -not $IsRunning
        $btnSettings.IsEnabled      = -not $IsRunning
        $btnLogin.IsEnabled         = -not $IsRunning
        $btnLogout.IsEnabled        = -not $IsRunning
        $cmbProfiles.IsEnabled      = -not $IsRunning
        $btnRenameProfile.IsEnabled = -not $IsRunning
        $btnAddProfile.IsEnabled    = -not $IsRunning
        $btnDeleteProfile.IsEnabled = (-not $IsRunning) -and ($script:Settings.Profiles.Count -gt 1)
        $btnBrowseLocal.IsEnabled   = -not $IsRunning
        $btnOpenLocal.IsEnabled     = -not $IsRunning
        $btnBrowseCloud.IsEnabled   = -not $IsRunning
        $btnOpenCloud.IsEnabled     = -not $IsRunning
        $txtLocalPath.IsEnabled     = -not $IsRunning
        $txtRemotePath.IsEnabled    = -not $IsRunning
        $rbModeUpload.IsEnabled     = -not $IsRunning
        $rbModeDownload.IsEnabled   = -not $IsRunning
        $btnStop.IsEnabled          = $IsRunning
        $pbSync.IsIndeterminate     = $IsRunning
        if (-not $IsRunning) { $pbSync.Value = 0 }
    }

    # --- Log Tailing & Summary ---
    $pollTimer = New-Object System.Windows.Threading.DispatcherTimer
    $pollTimer.Interval = [TimeSpan]::FromMilliseconds(250)

    function Format-RcloneLogLine {
        param([string]$RawLine)
        $t = $RawLine.Trim()
        if ([string]::IsNullOrEmpty($t)) { return $null }

        $level = ""
        $body  = $t
        if ($t -match '^\d{4}/\d{2}/\d{2}\s+\d{2}:\d{2}:\d{2}\s+(NOTICE|INFO|ERROR|DEBUG)\s*:\s*(.*)$') {
            $level = $Matches[1]
            $body  = $Matches[2].Trim()
        }
        if ([string]::IsNullOrEmpty($body)) { return $null }

        if ($body -match '^(Transferred|Checks|Deleted|Renamed|Elapsed time)\s*:\s*' -or
            $body -match '^There was nothing to transfer$' -or
            $body -match '^\*\s+.+:\s+\d+%') {
            return $null
        }

        if ($level -eq "ERROR" -or $body -match '^Failed to\s+') {
            return "【錯誤】$body"
        }

        $isDownload = ($script:CurrentMode -eq "download")
        $arrowDir   = if ($isDownload) { "↓" } else { "↑" }
        $delTarget  = if ($isDownload) { "從電腦移除" } else { "移入雲端垃圾桶" }

        if ($body -match '^.+:\s+(Skipped update modification time|Updated modification time)') {
            $script:StatModTime++
            return $null
        }

        if ($body -match '^(.+?):\s+Skipped copy as --dry-run is set\s*(?:\((?:size\s+)?([^)]+)\))?') {
            $script:StatCopy++
            $sz = if ($Matches[2]) { " ($($Matches[2]))" } else { "" }
            $act = if ($isDownload) { "將下載檔案" } else { "將上傳檔案" }
            return "  $arrowDir ${act}：$($Matches[1])$sz"
        }
        if ($body -match '^(.+?):\s+Skipped move to (.+?) as --dry-run is set\s*(?:\((?:size\s+)?([^)]+)\))?') {
            $script:StatMove++
            $sz = if ($Matches[3]) { " ($($Matches[3]))" } else { "" }
            return "  ⇄ 將搬移/改名：$($Matches[1]) → $($Matches[2])$sz"
        }
        if ($body -match '^(.+?):\s+Skipped delete as --dry-run is set\s*(?:\((?:size\s+)?([^)]+)\))?') {
            $script:StatDelete++
            $sz = if ($Matches[2]) { " ($($Matches[2]))" } else { "" }
            return "  ✕ 將${delTarget}：$($Matches[1])$sz"
        }
        if ($body -match '^(.+?):\s+Skipped make directory as --dry-run is set') {
            return "  + 將建立資料夾：$($Matches[1])"
        }
        if ($body -match '^(.+?):\s+Skipped remove directory as --dry-run is set') {
            return "  - 將移除空資料夾：$($Matches[1])"
        }

        if ($body -match 'Making map for --track-renames' -or $body -match 'Finished making map for --track-renames') {
            return $null
        }
        if ($body -match '^(.+?):\s+Renamed from "(.+)"$') {
            if ($script:CurrentAction -eq "dry-run") {
                return $null
            }
            $script:StatMove++
            return "  ⇄ 已搬移/改名：$($Matches[2]) → $($Matches[1])"
        }

        if ($body -match '^(.+?):\s+Copied \(new\)') {
            $script:StatCopy++
            $act = if ($isDownload) { "已新增下載" } else { "已新增上傳" }
            return "  $arrowDir ${act}：$($Matches[1])"
        }
        if ($body -match '^(.+?):\s+Copied \(replaced existing\)') {
            $script:StatCopy++
            $act = if ($isDownload) { "已更新下載" } else { "已更新上傳" }
            return "  $arrowDir ${act}：$($Matches[1])"
        }
        if ($body -match '^(.+?):\s+Copied\b') {
            $script:StatCopy++
            $act = if ($isDownload) { "已下載" } else { "已上傳" }
            return "  $arrowDir ${act}：$($Matches[1])"
        }
        if ($body -match '^(.+?):\s+Moved\b') {
            $script:StatMove++
            return "  ⇄ 已搬移/改名：$($Matches[1])"
        }
        if ($body -match '^(.+?):\s+Deleted\b') {
            $script:StatDelete++
            return "  ✕ 已${delTarget}：$($Matches[1])"
        }
        if ($body -match '^(.+?):\s+Making directory\b') {
            return "  + 已建立資料夾：$($Matches[1])"
        }
        if ($body -match '^(.+?):\s+Removed directory\b') {
            return "  - 已移除空資料夾：$($Matches[1])"
        }

        return $body
    }

    function Read-NewLogBytes {
        param([bool]$FlushAll)
        if ([string]::IsNullOrEmpty($script:TempLogPath) -or -not (Test-Path $script:TempLogPath)) { return }
        try {
            $fs = New-Object System.IO.FileStream(
                $script:TempLogPath,
                [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read,
                [System.IO.FileShare]::ReadWrite
            )
            try {
                $len = $fs.Length
                if ($len -gt $script:LogByteOffset) {
                    $toRead = [int]($len - $script:LogByteOffset)
                    $buf = New-Object byte[] $toRead
                    $fs.Seek($script:LogByteOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
                    $bytesRead = $fs.Read($buf, 0, $toRead)
                    if ($bytesRead -gt 0) {
                        $validCount = $bytesRead
                        if (-not $FlushAll) {
                            $lastNl = [Array]::LastIndexOf($buf, [byte]10, $bytesRead - 1)
                            $validCount = if ($lastNl -lt 0) { 0 } else { $lastNl + 1 }
                        }
                        if ($validCount -gt 0) {
                            $chunk = [System.Text.Encoding]::UTF8.GetString($buf, 0, $validCount)
                            $script:LogByteOffset += $validCount
                            $null = $script:RunLogBuffer.Append($chunk)
                            $sbOut = New-Object System.Text.StringBuilder
                            $ts = (Get-Date).ToString("HH:mm:ss")
                            foreach ($rawLn in ($chunk -split "`r?`n")) {
                                $translated = Format-RcloneLogLine $rawLn
                                if (-not [string]::IsNullOrEmpty($translated)) {
                                    $null = $sbOut.AppendLine("[$ts] $translated")
                                }
                            }
                            if ($sbOut.Length -gt 0) {
                                Append-Log $sbOut.ToString()
                            }
                        }
                    }
                }
            } finally {
                $fs.Close()
            }
        } catch {}
    }

    function Update-RunSummary {
        param(
            [string]$ElapsedText,
            [int]$ExitCode
        )
        $bdSummary.Visibility = "Visible"
        $totalChanges = $script:StatCopy + $script:StatMove + $script:StatDelete
        if ($script:WasStoppedByUser) {
            $txtSummary.Text = "已手動中止 — 傳輸：$($script:StatCopy) 個 ｜ 搬移/改名：$($script:StatMove) 個 ｜ 移除：$($script:StatDelete) 個 ｜ 耗時：$ElapsedText"
            $bdSummary.Background = $brushAmberBg
            $txtSummary.Foreground = $brushAmberFg
        } elseif ($ExitCode -eq 0) {
            if ($totalChanges -eq 0) {
                $txtSummary.Text = "結果：兩邊檔案完全一致，沒有需要變動的項目！（耗時：$ElapsedText）"
            } elseif ($script:CurrentAction -eq "dry-run") {
                $txtSummary.Text = "預覽結果 — 將傳輸：$($script:StatCopy) 個 ｜ 將搬移/改名：$($script:StatMove) 個 ｜ 將移除：$($script:StatDelete) 個 ｜ 耗時：$ElapsedText"
            } else {
                $txtSummary.Text = "同步完成 — 已傳輸：$($script:StatCopy) 個 ｜ 已搬移/改名：$($script:StatMove) 個 ｜ 已移除：$($script:StatDelete) 個 ｜ 耗時：$ElapsedText"
            }
            $bdSummary.Background = $brushGreenBg
            $txtSummary.Foreground = $brushGreenFg
        } else {
            $txtSummary.Text = "執行失敗（錯誤碼：$ExitCode）— 請查看下方紀錄訊息 ｜ 耗時：$ElapsedText"
            $bdSummary.Background = $brushRedBg
            $txtSummary.Foreground = $brushRedFg
        }
    }

    $pollTimer.Add_Tick({
        if ($null -ne $script:RunStartTime) {
            $span = (Get-Date) - $script:RunStartTime
            $txtElapsed.Text = "{0:00}:{1:00}" -f [int][Math]::Floor($span.TotalMinutes), $span.Seconds
        }
        Read-NewLogBytes -FlushAll:$false
        if ($null -ne $script:SyncProcess -and $script:SyncProcess.HasExited -and
            $script:SyncOutTask.IsCompleted -and $script:SyncErrTask.IsCompleted) {
            $pollTimer.Stop()
            Read-NewLogBytes -FlushAll:$true
            $exitCode = $script:SyncProcess.ExitCode
            $errText  = if ($script:SyncErrTask.Result) { $script:SyncErrTask.Result.Trim() } else { "" }
            $script:SyncProcess.Dispose()
            $script:SyncProcess = $null
            $script:SyncOutTask = $null
            $script:SyncErrTask = $null

            if (-not [string]::IsNullOrWhiteSpace($errText)) {
                $null = $script:RunLogBuffer.AppendLine($errText)
                foreach ($eLn in ($errText -split "`r?`n")) {
                    $tr = Format-RcloneLogLine $eLn
                    if (-not [string]::IsNullOrEmpty($tr)) {
                        Append-LogLine $tr
                    }
                }
            }

            if ($script:TempLogPath -and (Test-Path $script:TempLogPath)) {
                Remove-Item -Path $script:TempLogPath -Force -ErrorAction SilentlyContinue
            }

            Set-RunningState -IsRunning $false
            $logText = $script:RunLogBuffer.ToString()
            $elapsed = $txtElapsed.Text
            Update-RunSummary -ElapsedText $elapsed -ExitCode $exitCode

            if ($script:WasStoppedByUser) {
                Append-LogLine "已由使用者手動中止同步。"
                $txtLiveStatus.Text = "已由使用者手動中止"
                $txtLiveStatus.Foreground = $brushAmberFg
            } elseif ($exitCode -eq 0) {
                if ($script:CurrentBackupDir -and (Test-Path $script:CurrentBackupDir)) {
                    Append-LogLine "已將被覆蓋或移除的電腦舊檔備份至：$($script:CurrentBackupDir)"
                }
                $totalChanges = $script:StatCopy + $script:StatMove + $script:StatDelete
                if ($script:CurrentAction -eq "dry-run") {
                    if ($totalChanges -eq 0) {
                        Append-LogLine "✔ 預覽完成：兩邊檔案完全一致，沒有任何需要變動的檔案！"
                        $txtLiveStatus.Text = "預覽完成：兩邊完全一致"
                    } else {
                        Append-LogLine "✔ 預覽完成：以上共 $($script:StatCopy) 個待傳輸、$($script:StatMove) 個待搬移/改名、$($script:StatDelete) 個待移除（目前尚未更動任何檔案）。"
                        $txtLiveStatus.Text = "預覽完成（尚未更動任何檔案）"
                    }
                } else {
                    $activeP = Get-ActiveProfile
                    if ($null -ne $activeP) {
                        $activeP.LastSyncTime    = (Get-Date).ToString("yyyy/MM/dd HH:mm")
                        $activeP.LastSyncMode    = if ($script:CurrentMode -eq "download") { "雲端 → 本機" } else { "本機 → 雲端" }
                        $activeP.LastSyncMachine = $env:COMPUTERNAME
                        Save-Settings
                        Update-LastSyncUI
                    }
                    if ($totalChanges -eq 0) {
                        Append-LogLine "✔ 同步完成：兩邊原本就完全一致，無須傳檔。"
                    } else {
                        Append-LogLine "✔ 同步完成：已處理 $($script:StatCopy) 個傳輸、$($script:StatMove) 個搬移/改名、$($script:StatDelete) 個移除。"
                    }
                    $txtLiveStatus.Text = "同步作業完成！"
                }
                $txtLiveStatus.Foreground = $brushGreenFg

                if ($script:CurrentAction -eq "run") {
                    $pName = if ($activeP) { $activeP.Name } else { "資料夾" }
                    Show-DesktopToast -Title "同步完成（$pName）" -Body "傳輸/更新：$($script:StatCopy) 筆｜搬移：$($script:StatMove) 筆｜刪除：$($script:StatDelete) 筆" -IconType "Info"
                }
            } else {
                Append-LogLine "執行結束（錯誤碼：$exitCode）。"
                $txtLiveStatus.Text = "執行失敗（錯誤碼：$exitCode）"
                $txtLiveStatus.Foreground = $brushRedFg

                if ($logText -match "max delete|too many deletes") {
                    Append-LogLine "提示：觸發大量刪除安全保護機制（單次刪除超過 $($script:Settings.MaxDeleteLimit) 筆已自動中止，避免誤刪）。請確認路徑正確，或至右上角「設定」調整上限。"
                } elseif ($logText -match "token expired|invalid_grant|couldn't fetch token|401 Unauthorized") {
                    Append-LogLine "提示：Google 登入憑證已過期或失效，請點擊右上角「切換 / 重登帳號」重新授權。"
                    if (Prompt-TokenExpiredRelogin) {
                        Invoke-GoogleLoginFlow
                    }
                }
                if ($script:CurrentAction -eq "run") {
                    Show-DesktopToast -Title "同步未完成（錯誤碼：$exitCode）" -Body "請查看執行紀錄以了解詳細原因。" -IconType "Error"
                }
            }
        }
    })

    # --- Sync Runner ---
    function Start-SyncJob {
        param(
            [ValidateSet("run", "dry-run")][string]$Action,
            [switch]$SkipConfirm
        )

        if (-not (Test-RcloneIntegrity)) {
            Show-MsgBox -Message "rclone.exe 檔案完整性驗證失敗（$($script:IntegrityMsg)），可能遭竄改或毀損！`r`n系統已拒絕執行同步以保護您的資料安全。" -Title "安全性警告" -Icon Error | Out-Null
            return
        }

        if (-not (Test-GoogleAuth)) {
            Show-MsgBox -Message "尚未綁定 Google 雲端帳號！`r`n請先點擊右上角的「登入 / 綁定帳號」。" -Title "尚未登入" -Icon Warning | Out-Null
            return
        }

        $localPath  = $txtLocalPath.Text.Trim()
        $remotePath = ($txtRemotePath.Text.Trim().Trim('/', '\')) -replace '\\', '/'

        if ([string]::IsNullOrWhiteSpace($localPath) -or [string]::IsNullOrWhiteSpace($remotePath)) {
            Show-MsgBox -Message "請填寫「本機資料夾」與「雲端資料夾」路徑（不可同步整個雲端根目錄）。" -Title "設定不完整" -Icon Warning | Out-Null
            return
        }

        if (-not (Test-SafeRemotePath $remotePath)) {
            Show-MsgBox -Message "雲端資料夾路徑包含不安全或無效字元（例如 .. 或 : * ? "" < > |）。" -Title "路徑無效" -Icon Warning | Out-Null
            return
        }

        if ($localPath.Length -gt 3) {
            $localPath = $localPath.TrimEnd('\')
            $txtLocalPath.Text = $localPath
        }
        $txtRemotePath.Text = $remotePath

        if (-not (Test-Path $localPath)) {
            $createRes = Show-MsgBox -Message "本機資料夾不存在：`r`n$localPath`r`n`r`n是否要自動建立此資料夾？" -Title "建立本機資料夾" -Buttons YesNo -Icon Question
            if ($createRes -eq [System.Windows.MessageBoxResult]::Yes) {
                New-Item -ItemType Directory -Force -Path $localPath | Out-Null
            } else {
                return
            }
        }

        Update-ModeUI
        $mode = $script:CurrentMode

        if ($Action -eq "run" -and $mode -eq "upload" -and -not $SkipConfirm) {
            $activeP = Get-ActiveProfile
            if ($null -ne $activeP -and -not [string]::IsNullOrWhiteSpace($activeP.LastSyncMachine) -and ($activeP.LastSyncMachine -ne $env:COMPUTERNAME)) {
                $machineWarn = Show-MsgBox -Message ("【換電腦防呆提醒】`r`n`r`n" +
                    "此組別上次同步是在另一台電腦（$($activeP.LastSyncMachine)）於 $($activeP.LastSyncTime) 執行的！`r`n" +
                    "如果您剛換到這台電腦（$env:COMPUTERNAME），直接執行「本機 → 雲端」可能會用這台電腦的舊檔案覆蓋掉雲端最新版。`r`n`r`n" +
                    "確定不是要先執行「雲端 → 本機」下載最新版嗎？（按「否」可先切換方向或按「預覽變更」檢查）") `
                    -Title "換電腦防呆提醒" -Buttons YesNo -Icon Warning
                if ($machineWarn -ne [System.Windows.MessageBoxResult]::Yes) { return }
            }
            $confirm = Show-MsgBox -Message ("您目前選擇的是【本機 → 雲端（以本機為準）】！`r`n`r`n" +
                "• 本機新增、修改與搬移的資料 → 同步到雲端`r`n" +
                "• 雲端有、本機已刪除的檔案 → 移入 Google 雲端垃圾桶`r`n`r`n" +
                "確定要執行「本機 → 雲端」同步嗎？") -Title "確認上傳同步" -Buttons YesNo -Icon Question
            if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }
        } elseif ($Action -eq "run" -and $mode -eq "download" -and -not $SkipConfirm) {
            $bakHint = if ($script:Settings.BackupLocalOnDownload) { "（已啟用自動備份：被覆蓋或刪除的本機舊檔會先備份保留）" } else { "（注意：未啟用本機備份，本機多餘檔案會直接刪除）" }
            $confirm = Show-MsgBox -Message ("您目前選擇的是【雲端 → 本機（以雲端為準）】！`r`n`r`n" +
                "• 雲端最新檔案與資料夾結構 → 下載同步到本機`r`n" +
                "• 本機有、雲端沒有的檔案 → 從本機移除`r`n$bakHint`r`n`r`n" +
                "確定要執行「雲端 → 本機」同步嗎？") -Title "確認下載同步" -Buttons YesNo -Icon Question
            if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }
        }

        Save-UIIntoActiveProfile
        Write-FiltersFile

        $script:CurrentAction    = $Action
        $script:WasStoppedByUser = $false
        $script:LogByteOffset    = 0L
        $script:RunStartTime     = Get-Date
        $script:RunLogBuffer.Clear() | Out-Null
        $script:StatCopy         = 0
        $script:StatMove         = 0
        $script:StatDelete       = 0
        $script:StatModTime      = 0
        $script:CurrentBackupDir = $null
        $bdSummary.Visibility    = "Collapsed"
        $txtElapsed.Text         = "00:00"
        $script:TempLogPath      = Join-Path ([System.IO.Path]::GetTempPath()) ("rclone_gui_" + [guid]::NewGuid().ToString("N") + ".log")
        New-Item -ItemType File -Force -Path $script:TempLogPath | Out-Null

        $remoteTarget = "$($script:Settings.RemoteName):$remotePath"
        $argsList = New-Object System.Collections.Generic.List[string]
        $argsList.Add("sync")
        if ($mode -eq "upload") {
            $argsList.Add((Format-CliArg $localPath))
            $argsList.Add((Format-CliArg $remoteTarget))
        } else {
            $argsList.Add((Format-CliArg $remoteTarget))
            $argsList.Add((Format-CliArg $localPath))
        }
        $argsList.Add("--track-renames")
        $argsList.Add("--config");               $argsList.Add((Format-CliArg $script:RcloneConf))
        if (Test-Path $script:FiltersFile) {
            $argsList.Add("--filter-from");      $argsList.Add((Format-CliArg $script:FiltersFile))
        }
        if ($script:Settings.MaxDeleteLimit -gt 0) {
            $argsList.Add("--max-delete");       $argsList.Add([string]$script:Settings.MaxDeleteLimit)
        }
        if ($script:Settings.MaxFileSizeMB -gt 0) {
            $argsList.Add("--max-size");         $argsList.Add("$($script:Settings.MaxFileSizeMB)M")
        }
        if ($mode -eq "download" -and $Action -eq "run" -and $script:Settings.BackupLocalOnDownload) {
            $activeP = Get-ActiveProfile
            $safeName = if ($activeP) { $activeP.Name -replace '[\\/:*?"<>|\s]+', '_' } else { "backup" }
            $script:CurrentBackupDir = Join-Path $script:BackupRoot ("${safeName}_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
            New-Item -ItemType Directory -Force -Path $script:BackupRoot | Out-Null
            $argsList.Add("--backup-dir");       $argsList.Add((Format-CliArg $script:CurrentBackupDir))
        }
        $argsList.Add("--create-empty-src-dirs")
        $argsList.Add("--drive-skip-gdocs")
        $argsList.Add("--log-file");             $argsList.Add((Format-CliArg $script:TempLogPath))
        $argsList.Add("--log-level");            $argsList.Add("INFO")

        if ($Action -eq "dry-run") {
            $argsList.Add("--dry-run")
            if ($mode -eq "upload") {
                Append-LogLine "【預覽模式】比對「電腦 → 雲端」（不會真的動到檔案）：$localPath → $remoteTarget"
            } else {
                Append-LogLine "【預覽模式】比對「雲端 → 電腦」（不會真的動到檔案）：$remoteTarget → $localPath"
            }
            $txtLiveStatus.Text = "正在預覽變更（不會更動任何檔案）..."
        } elseif ($mode -eq "upload") {
            Append-LogLine "【開始同步】將電腦資料夾同步到雲端：$localPath → $remoteTarget"
            $txtLiveStatus.Text = "正在同步本機檔案到 Google 雲端..."
        } else {
            Append-LogLine "【開始同步】將雲端資料夾同步回電腦：$remoteTarget → $localPath"
            $txtLiveStatus.Text = "正在從 Google 雲端同步到本機..."
        }
        $txtLiveStatus.Foreground = $brushBlueFg

        $argString = $argsList -join " "
        Set-RunningState -IsRunning $true
        try {
            $script:SyncProcess = New-RcloneProcess -ArgString $argString -RedirectStreams
            $script:SyncOutTask = $script:SyncProcess.StandardOutput.ReadToEndAsync()
            $script:SyncErrTask = $script:SyncProcess.StandardError.ReadToEndAsync()
            $pollTimer.Start()
        } catch {
            Set-RunningState -IsRunning $false
            Append-LogLine "無法啟動 rclone：$($_.Exception.Message)"
            $txtLiveStatus.Text = "啟動失敗"
            $txtLiveStatus.Foreground = $brushRedFg
        }
    }

    # --- Wire Events ---
    $cmbProfiles.Add_SelectionChanged({
        if ($script:IsLoadingUI) { return }
        $sel = [string]$cmbProfiles.SelectedItem
        if ([string]::IsNullOrWhiteSpace($sel)) { return }
        $script:Settings.ActiveProfile = $sel
        Save-Settings
        Load-ActiveProfileIntoUI
    })

    $btnAddProfile.Add_Click({
        $name = Show-InputDialog -Title "新增同步組別" -Prompt "請輸入新組別名稱（例如：論文、實驗資料）："
        if ([string]::IsNullOrWhiteSpace($name)) { return }
        foreach ($existing in $script:Settings.Profiles) {
            if ($existing.Name -eq $name) {
                Show-MsgBox -Message "組別名稱「$name」已存在。" -Title "重複名稱" -Icon Warning | Out-Null
                return
            }
        }
        $newProfile = [PSCustomObject]@{
            Name            = $name
            LocalPath       = Join-Path ([Environment]::GetFolderPath("Desktop")) $name
            RemotePath      = $name
            SyncMode        = "upload"
            LastSyncTime    = ""
            LastSyncMode    = ""
            LastSyncMachine = ""
        }
        $null = $script:Settings.Profiles.Add($newProfile)
        $script:Settings.ActiveProfile = $name
        Save-Settings
        Refresh-ProfileCombo
        Load-ActiveProfileIntoUI
    })

    $btnRenameProfile.Add_Click({
        $p = Get-ActiveProfile
        if ($null -eq $p) { return }
        $oldName = $p.Name
        $newName = Show-InputDialog -Title "重新命名組別" -Prompt "請輸入新的組別名稱：" -DefaultValue $oldName
        if ([string]::IsNullOrWhiteSpace($newName) -or ($newName -ceq $oldName)) { return }
        foreach ($existing in $script:Settings.Profiles) {
            if (($existing -ne $p) -and ($existing.Name -eq $newName)) {
                Show-MsgBox -Message "組別名稱「$newName」已存在。" -Title "重複名稱" -Icon Warning | Out-Null
                return
            }
        }
        $p.Name = $newName
        $script:Settings.ActiveProfile = $newName
        Save-Settings
        Refresh-ProfileCombo
        Append-LogLine "已將同步組別重新命名：「$oldName」→「$newName」"
    })

    $btnDeleteProfile.Add_Click({
        if ($script:Settings.Profiles.Count -le 1) { return }
        $curr = $script:Settings.ActiveProfile
        $ans = Show-MsgBox -Message "確定要刪除同步組別「$curr」嗎？（僅移除設定，不會刪除您的實際檔案）" -Title "確認刪除組別" -Buttons YesNo -Icon Question
        if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
        for ($i = 0; $i -lt $script:Settings.Profiles.Count; $i++) {
            if ($script:Settings.Profiles[$i].Name -eq $curr) {
                $script:Settings.Profiles.RemoveAt($i)
                break
            }
        }
        $script:Settings.ActiveProfile = $script:Settings.Profiles[0].Name
        Save-Settings
        Refresh-ProfileCombo
        Load-ActiveProfileIntoUI
    })

    $btnBrowseLocal.Add_Click({
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = "選擇要與 Google 雲端同步的本機資料夾"
        if (Test-Path $txtLocalPath.Text.Trim()) {
            $dlg.SelectedPath = $txtLocalPath.Text.Trim()
        }
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle
        $win32Owner = New-Object GDriveSyncWin32.Win32WindowOwner($hwnd)
        if ($dlg.ShowDialog($win32Owner) -eq [System.Windows.Forms.DialogResult]::OK) {
            $txtLocalPath.Text = $dlg.SelectedPath
            Save-UIIntoActiveProfile
        }
    })

    $btnOpenLocal.Add_Click({
        $p = $txtLocalPath.Text.Trim()
        if (Test-Path $p) {
            Start-Process "explorer.exe" -ArgumentList (Format-CliArg $p) | Out-Null
        } else {
            Show-MsgBox -Message "本機資料夾不存在：`r`n$p" -Title "無法開啟" -Icon Warning | Out-Null
        }
    })

    $btnBrowseCloud.Add_Click({
        $picked = Show-CloudFolderPicker -InitialPath $txtRemotePath.Text
        if ($null -ne $picked) {
            if ([string]::IsNullOrWhiteSpace($picked)) {
                Show-MsgBox -Message "為了資料安全，不建議直接同步整個 Google 雲端根目錄；請選擇或建立一個子資料夾。" -Title "提示" -Icon Information | Out-Null
                return
            }
            $txtRemotePath.Text = $picked
            Save-UIIntoActiveProfile
            Append-LogLine "已更新雲端資料夾路徑：$picked"
        }
    })

    $btnOpenCloud.Add_Click({
        if (-not (Test-RcloneIntegrity)) { return }
        if (-not (Test-GoogleAuth)) {
            Show-MsgBox -Message "尚未登入 Google 雲端帳號，無法定位雲端資料夾。" -Title "尚未登入" -Icon Warning | Out-Null
            return
        }
        if ($null -ne $script:WebProc -and -not $script:WebProc.HasExited) { return }

        $remotePath = ($txtRemotePath.Text.Trim().Trim('/', '\')) -replace '\\', '/'
        if ([string]::IsNullOrWhiteSpace($remotePath)) {
            Start-Process "https://drive.google.com/drive/my-drive" | Out-Null
            return
        }
        if (-not (Test-SafeRemotePath $remotePath)) {
            Show-MsgBox -Message "雲端資料夾路徑無效。" -Title "路徑無效" -Icon Warning | Out-Null
            return
        }

        if ($script:CloudFolderIdCache.ContainsKey($remotePath) -and -not [string]::IsNullOrWhiteSpace([string]$script:CloudFolderIdCache[$remotePath])) {
            $cachedUrl = "https://drive.google.com/drive/folders/$($script:CloudFolderIdCache[$remotePath])"
            Start-Process $cachedUrl | Out-Null
            Append-LogLine "已開啟 Google 雲端網頁：$cachedUrl"
            $txtLiveStatus.Text = "已開啟雲端網頁資料夾"
            $txtLiveStatus.Foreground = $brushSlateFg
            return
        }

        $parts = $remotePath -split '/'
        $leafName = $parts[$parts.Length - 1]
        $parentPath = if ($parts.Length -gt 1) { ($parts[0..($parts.Length - 2)]) -join '/' } else { "" }
        $remoteParent = "$($script:Settings.RemoteName):$parentPath"

        $script:WebTargetName     = $leafName
        $script:WebTargetFullPath = $remotePath
        $btnOpenCloud.IsEnabled = $false
        $txtLiveStatus.Text = "正在查詢 Google 雲端網頁連結..."
        $txtLiveStatus.Foreground = $brushBlueFg

        $argStr = @(
            "lsjson",
            (Format-CliArg $remoteParent),
            "--dirs-only",
            "--no-modtime",
            "--no-mimetype",
            "--config", (Format-CliArg $script:RcloneConf)
        ) -join " "

        try {
            $script:WebProc    = New-RcloneProcess -ArgString $argStr -RedirectStreams
            $script:WebOutTask = $script:WebProc.StandardOutput.ReadToEndAsync()
            $script:WebErrTask = $script:WebProc.StandardError.ReadToEndAsync()
            if ($null -eq $script:WebTimer) {
                $script:WebTimer = New-Object System.Windows.Threading.DispatcherTimer
                $script:WebTimer.Interval = [TimeSpan]::FromMilliseconds(100)
                $script:WebTimer.Add_Tick({
                    if ($null -ne $script:WebProc -and $script:WebProc.HasExited -and
                        $script:WebOutTask.IsCompleted -and $script:WebErrTask.IsCompleted) {
                        $script:WebTimer.Stop()
                        $code = $script:WebProc.ExitCode
                        $jsonText = $script:WebOutTask.Result
                        $script:WebProc.Dispose()
                        $script:WebProc = $null
                        $btnOpenCloud.IsEnabled = $true

                        $targetUrl = "https://drive.google.com/drive/my-drive"
                        if ($code -eq 0 -and -not [string]::IsNullOrWhiteSpace($jsonText)) {
                            try {
                                $items = $jsonText | ConvertFrom-Json
                                foreach ($it in @($items)) {
                                    if ($it.Name -eq $script:WebTargetName -and $it.ID) {
                                        if (-not [string]::IsNullOrWhiteSpace($script:WebTargetFullPath)) {
                                            $script:CloudFolderIdCache[$script:WebTargetFullPath] = [string]$it.ID
                                        }
                                        $targetUrl = "https://drive.google.com/drive/folders/$($it.ID)"
                                        break
                                    }
                                }
                            } catch {}
                        }
                        Start-Process $targetUrl | Out-Null
                        Append-LogLine "已開啟 Google 雲端網頁：$targetUrl"
                        $txtLiveStatus.Text = "已開啟雲端網頁資料夾"
                        $txtLiveStatus.Foreground = $brushSlateFg
                    }
                })
            }
            $script:WebTimer.Start()
        } catch {
            $btnOpenCloud.IsEnabled = $true
            Start-Process "https://drive.google.com/drive/my-drive" | Out-Null
        }
    })

    $btnSettings.Add_Click({
        Show-FilterSettingsDialog
    })

    $txtLocalPath.Add_LostFocus({ Save-UIIntoActiveProfile })
    $txtRemotePath.Add_LostFocus({ Save-UIIntoActiveProfile })

    $rbModeUpload.Add_Checked({ Update-ModeUI; Save-UIIntoActiveProfile })
    $rbModeDownload.Add_Checked({ Update-ModeUI; Save-UIIntoActiveProfile })

    $btnLogin.Add_Click({
        Invoke-GoogleLoginFlow
    })

    $btnLogout.Add_Click({
        $ans = Show-MsgBox -Message "確定要登出並清除這台電腦上的 Google 登入憑證（rclone.conf）嗎？`r`n`r`n在實驗室或共用電腦使用完畢後執行此步驟可確保帳號安全。" -Title "確認登出並清除憑證" -Buttons YesNo -Icon Question
        if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
        SecureDelete-ConfFile
        Clear-CloudFolderCache
        $script:ConfProtected = $false
        Update-AuthUI
        Append-LogLine "已安全清除本機 Google 授權憑證（rclone.conf）。"
    })

    $btnDryRun.Add_Click({ Start-SyncJob -Action "dry-run" })
    $btnRunSync.Add_Click({ Start-SyncJob -Action "run" })

    $btnStop.Add_Click({
        if ($null -ne $script:SyncProcess -and -not $script:SyncProcess.HasExited) {
            try {
                $script:WasStoppedByUser = $true
                $script:SyncProcess.Kill()
            } catch {
                Append-LogLine "中止程序時發生錯誤：$($_.Exception.Message)"
            }
        }
    })

    $btnShortcut.Add_Click({
        try {
            $desktop = [Environment]::GetFolderPath("Desktop")
            $lnkPath = Join-Path $desktop "Google雲端同步工具.lnk"
            $wsh = New-Object -ComObject WScript.Shell
            $sc  = $wsh.CreateShortcut($lnkPath)
            $sc.TargetPath = $script:LauncherVbs
            $sc.WorkingDirectory = $script:BaseDir
            $sc.IconLocation = if (Test-Path $script:AppIconIco) { "$($script:AppIconIco),0" } else { "shell32.dll,238" }
            $sc.Description = "開啟 Google 雲端同步工具"
            $sc.Save()
            Append-LogLine "已建立桌面捷徑：$lnkPath"
            Show-MsgBox -Message "已在桌面建立捷徑：`r`n「Google雲端同步工具」" -Title "建立成功" -Icon Information | Out-Null
        } catch {
            Show-MsgBox -Message "建立桌面捷徑失敗：$($_.Exception.Message)" -Title "錯誤" -Icon Error | Out-Null
        }
    })

    $btnCopyLog.Add_Click({
        if (-not [string]::IsNullOrEmpty($txtLog.Text)) {
            [System.Windows.Clipboard]::SetText($txtLog.Text)
            $txtLiveStatus.Text = "已將執行紀錄複製到剪貼簿"
        }
    })

    $btnClearLog.Add_Click({
        $txtLog.Clear()
        $bdSummary.Visibility = "Collapsed"
    })

    $window.Add_Activated({
        if (-not $script:ConfProtected) {
            Update-AuthUI
        }
    })

    $window.Add_Closing({
        param($sender, $e)
        if ($null -ne $script:SyncProcess -and -not $script:SyncProcess.HasExited) {
            $ans = Show-MsgBox -Message "同步正在進行中，確定要中止並關閉視窗嗎？" -Title "確認關閉" -Buttons YesNo -Icon Warning
            if ($ans -eq [System.Windows.MessageBoxResult]::No) {
                $e.Cancel = $true
                return
            }
            $script:WasStoppedByUser = $true
            $pollTimer.Stop()
            try { $script:SyncProcess.Kill() } catch {}
        }
        Save-UIIntoActiveProfile
        Cleanup-Toast
        Cleanup-TempLogs
    })

    # --- Initialize Application ---
    Cleanup-TempLogs
    $script:Settings = Load-Settings
    Save-Settings
    Write-FiltersFile

    if (-not (Test-Path $script:RcloneExe)) {
        $setupScript = Join-Path $script:BaseDir "setup_rclone.ps1"
        if (Test-Path $setupScript) {
            $dlAns = [System.Windows.MessageBox]::Show(
                "這台電腦尚未下載核心程式 rclone.exe（官方免安裝單檔，解壓後約 84 MB）。`r`n`r`n是否立即自動從 rclone 官方載點下載並進行 SHA-256 安全驗證？",
                "首次執行 - 下載核心程式",
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Question
            )
            if ($dlAns -eq [System.Windows.MessageBoxResult]::Yes) {
                $setupEsc = $setupScript -replace "'", "''"
                $cmdStr = "-NoProfile -ExecutionPolicy Bypass -Command `"& '$setupEsc'; Write-Host ''; Write-Host '請按 Enter 鍵繼續啟動工具...' -ForegroundColor Cyan; Read-Host | Out-Null`""
                Start-Process -FilePath "powershell.exe" -ArgumentList $cmdStr -Wait | Out-Null
            }
        }
    }

    Update-IntegrityUI
    Update-AuthUI
    Refresh-ProfileCombo
    Load-ActiveProfileIntoUI

    [void][GDriveSyncWin32.NativeMethods]::FreeConsole()
    $wpfApp = if ($null -ne [System.Windows.Application]::Current) { [System.Windows.Application]::Current } else { New-Object System.Windows.Application }
    [void]$wpfApp.Run($window)
} catch {
    [System.Windows.MessageBox]::Show(
        "程式發生未預期的錯誤：`r`n$($_.Exception.Message)`r`n$($_.ScriptStackTrace)",
        "執行錯誤",
        [System.Windows.MessageBoxButton]::OK,
        [System.Windows.MessageBoxImage]::Error
    ) | Out-Null
} finally {
    try {
        $script:AppMutex.ReleaseMutex()
        $script:AppMutex.Dispose()
    } catch {}
}
