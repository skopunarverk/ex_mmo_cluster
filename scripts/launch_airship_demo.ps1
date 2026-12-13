# 一键启动「青岚试验飞空艇」方案 A 实机演示（WSL 服务端 + UE5.8 客户端）
# 用法：powershell -ExecutionPolicy Bypass -File D:\hemifuture\ex_mmo_cluster-airship\scripts\launch_airship_demo.ps1
param(
    [int]$Port = 18190,
    [switch]$ManualStart,
    [int]$CameraMode = 0,
    [string]$VehicleId = "qinglan_airship_v2",
    [string]$Map = "/Game/UltraDynamicSky/Maps/DemoMap"
)

$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$RepoName = Split-Path -Leaf $RepoRoot
$ParentDir = Split-Path -Parent $RepoRoot
$ClientDir = if ($RepoName -eq "ex_mmo_cluster-airship" -and (Test-Path (Join-Path $ParentDir "Voxim-airship\Voxim.uproject"))) {
    Join-Path $ParentDir "Voxim-airship"
} else {
    Join-Path $ParentDir "Voxim"
}
$WslRepoRoot = "/mnt/" + $RepoRoot.Substring(0, 1).ToLower() + ($RepoRoot.Substring(2) -replace '\\', '/')
$AutoFlag = if ($ManualStart) { "0" } else { "1" }

Write-Host "[1/2] Starting WSL Elixir Airship DemoServer on http://127.0.0.1:$Port ($RepoRoot) ..."
$wslProc = Start-Process -FilePath "wsl.exe" -ArgumentList @("-d", "Ubuntu-22.04", "--", "bash", "$WslRepoRoot/scripts/run_airship_demo.sh") -PassThru

$ready = $false
for ($i = 0; $i -lt 40; $i++) {
    try {
        $resp = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 1
        if ($resp.ok) { $ready = $true; break }
    } catch {}
    Start-Sleep -Milliseconds 500
}
if (-not $ready) { throw "WSL Airship DemoServer did not respond on port $Port" }

Write-Host "[2/2] Launching UE 5.8 Voxim Airship Demo Client ($ClientDir) ..."
$editor = "C:\Program Files\Epic Games\UE_5.8\Engine\Binaries\Win64\UnrealEditor.exe"
$outDir = Join-Path $RepoRoot ".demo\observe\interactive"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$argv = @(
    (Join-Path $ClientDir "Voxim.uproject"),
    $Map,
    "-game", "-windowed", "-ResX=1440", "-ResY=810",
    "-nosplash", "-NoScreenMessages", "-NoLiveCoding",
    "-ini:EditorPerProjectUserSettings:[/Script/ModelContextProtocolEngine.ModelContextProtocolSettings]:bAutoStartServer=False",
    "-AirshipDemoUrl=http://127.0.0.1:$Port",
    "-AirshipOffsetX=0", "-AirshipOffsetY=0", "-AirshipOffsetZ=2200",
    "-AirshipCameraMode=$CameraMode",
    "-AirshipVehicleId=$VehicleId",
    "-UserDir=$outDir\User",
    "-abslog=$outDir\ue_airship.log",
    "-ExecCmds=t.MaxFPS 60"
)
if (-not $ManualStart) { $argv += "-AirshipShowcase" }

Write-Host "Controls: [2] Airship  [3] QuadRotor  [4] SteamRover  [5] RepulsorBarge  |  [Tab] Crew  [P] Claim/Rel Helm  [B] Damping  [N] Repel/Attract  [E] Pilot/Walk  [I] Wood/IceDeck  [Shift] Brace  [V] Cut/ZeroG  [Space] JumpOff  [F/R/T] Power  [G/H] Sw41  [W/S/A/D] Move  [C] Cam"
$ueProc = Start-Process -FilePath $editor -ArgumentList $argv -WorkingDirectory $ClientDir -PassThru
$ueProc.WaitForExit()
Stop-Process -Id $wslProc.Id -Force -ErrorAction SilentlyContinue
