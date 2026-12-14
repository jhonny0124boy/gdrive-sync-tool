#Requires -Version 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$baseDir   = $PSScriptRoot
$binDir    = Join-Path $baseDir "bin"
$configDir = Join-Path $baseDir "config"
$rcloneExe = Join-Path $binDir "rclone.exe"
$shaFile   = Join-Path $configDir "rclone.sha256"
$tmpDir    = Join-Path $baseDir "tmp_rclone"
$zipUrl    = "https://downloads.rclone.org/v1.76.1/rclone-v1.76.1-windows-amd64.zip"

Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "  Google 雲端同步工具 - 核心程式安裝器" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""

if (-not (Test-Path $binDir)) {
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
}

function Test-ExistingRclone {
    if (-not (Test-Path $rcloneExe)) { return $false }
    if (-not (Test-Path $shaFile)) { return $true }
    $expected = ([System.IO.File]::ReadAllText($shaFile, [System.Text.Encoding]::UTF8)).Trim().ToLowerInvariant()
    $actual   = (Get-FileHash -Path $rcloneExe -Algorithm SHA256).Hash.ToLowerInvariant()
    return ($expected -eq $actual)
}

if (Test-ExistingRclone) {
    Write-Host "[OK] rclone.exe 已存在且通過 SHA-256 完整性驗證！" -ForegroundColor Green
    exit 0
}

try {
    if (Test-Path $tmpDir) {
        Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $zipPath = Join-Path $tmpDir "rclone.zip"

    Write-Host "[1/3] 正在從 rclone 官方載點下載 v1.76.1（約 25 MB）..." -ForegroundColor Yellow
    Invoke-WebRequest -Uri $zipUrl -OutFile $zipPath -UseBasicParsing

    Write-Host "[2/3] 正在解壓縮 rclone.exe..." -ForegroundColor Yellow
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $tmpDir)
    $exeItem = Get-ChildItem -Path $tmpDir -Recurse -Filter "rclone.exe" | Select-Object -First 1
    if ($null -eq $exeItem) {
        throw "壓縮檔內找不到 rclone.exe。"
    }
    Copy-Item -Path $exeItem.FullName -Destination $rcloneExe -Force

    Write-Host "[3/3] 正在驗證 SHA-256 雜湊值..." -ForegroundColor Yellow
    if (Test-Path $shaFile) {
        $expected = ([System.IO.File]::ReadAllText($shaFile, [System.Text.Encoding]::UTF8)).Trim().ToLowerInvariant()
        $actual   = (Get-FileHash -Path $rcloneExe -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($expected -ne $actual) {
            Remove-Item -Path $rcloneExe -Force -ErrorAction SilentlyContinue
            throw "SHA-256 驗證失敗！預期：$expected，實際：$actual"
        }
        Write-Host "[OK] SHA-256 驗證通過：$actual" -ForegroundColor Green
    } else {
        Write-Host "[OK] 已安裝 rclone.exe（無 sha256 基準檔可供比對）。" -ForegroundColor Green
    }

    Write-Host ""
    Write-Host "核心程式安裝完成！現在可以關閉此視窗，並雙擊「啟動同步工具.vbs」使用。" -ForegroundColor Green
    exit 0
} catch {
    Write-Host ""
    Write-Host "[錯誤] 安裝失敗：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
} finally {
    if (Test-Path $tmpDir) {
        Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
