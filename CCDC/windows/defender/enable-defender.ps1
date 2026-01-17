<# 
Enable-Defender.ps1

Goal: Restore Microsoft Defender Antivirus from common disabled/broken configurations.
- Backs up relevant registry keys
- Removes local Defender policy keys (HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender) as per Microsoft guidance
- Ensures key services/drivers have expected startup types
- Re-enables Defender and updates signatures using MpCmdRun.exe
- Re-enables Defender scheduled tasks

Run in an elevated PowerShell session (Run as Administrator).
#>

[CmdletBinding()]
param(
  [switch]$EnableFirewall,
  [switch]$InstallIfMissing,      # For Windows Server only (Install-WindowsFeature)
  [switch]$RepairSystemFiles      # Optional: DISM/SFC (can take a while)
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Test-IsAdmin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $p  = New-Object Security.Principal.WindowsPrincipal($id)
  return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log {
  param([string]$Message)
  $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
  Write-Host "[$ts] $Message"
}

function Invoke-External {
  param(
    [Parameter(Mandatory)] [string]$FilePath,
    [Parameter()] [string[]]$Arguments = @(),
    [switch]$IgnoreErrors
  )
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  $psi.Arguments = ($Arguments -join " ")
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError  = $true
  $psi.UseShellExecute = $false
  $p = [System.Diagnostics.Process]::Start($psi)
  $stdout = $p.StandardOutput.ReadToEnd()
  $stderr = $p.StandardError.ReadToEnd()
  $p.WaitForExit()

  if ($stdout) { Write-Log "$FilePath $($psi.Arguments) => $stdout".Trim() }
  if ($stderr) { Write-Log "$FilePath $($psi.Arguments) => ERROR: $stderr".Trim() }

  if (-not $IgnoreErrors -and $p.ExitCode -ne 0) {
    throw "Command failed (exit $($p.ExitCode)): $FilePath $($psi.Arguments)`n$stderr"
  }
  return @{ ExitCode = $p.ExitCode; StdOut = $stdout; StdErr = $stderr }
}

function Export-RegKey {
  param([string]$Key, [string]$OutFile)
  New-Item -ItemType Directory -Path (Split-Path -Parent $OutFile) -Force | Out-Null
  Invoke-External -FilePath "$env:SystemRoot\System32\reg.exe" -Arguments @("export", $Key, $OutFile, "/y") -IgnoreErrors
}

function Remove-RegKeySafe {
  param([string]$Path)
  if (Test-Path $Path) {
    Write-Log "Removing registry key: $Path"
    Remove-Item -Path $Path -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Set-RegDwordSafe {
  param([string]$Path, [string]$Name, [int]$Value)
  if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
  New-ItemProperty -Path $Path -Name $Name -PropertyType DWord -Value $Value -Force | Out-Null
  Write-Log "Set DWORD $Path\$Name = $Value"
}

function Remove-RegValueSafe {
  param([string]$Path, [string]$Name)
  if (Test-Path $Path) {
    if (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue) {
      Remove-ItemProperty -Path $Path -Name $Name -Force -ErrorAction SilentlyContinue
      Write-Log "Removed value $Path\$Name"
    }
  }
}

function Ensure-ServiceStartType {
  param(
    [Parameter(Mandatory)] [string]$Name,
    [Parameter(Mandatory)] [ValidateSet("auto","delayed-auto","demand","disabled","boot","system")] [string]$Start
  )

  $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
  if (-not $svc) {
    Write-Log "Service/driver '$Name' not found; skipping."
    return
  }

  Write-Log "Configuring $Name start=$Start"
  Invoke-External -FilePath "$env:SystemRoot\System32\sc.exe" -Arguments @("config", $Name, "start=", $Start) -IgnoreErrors

  # Try to start only non-boot drivers (boot/system drivers generally don't "start" via sc start)
  if ($Start -in @("auto","delayed-auto","demand","system")) {
    try {
      Start-Service -Name $Name -ErrorAction Stop
      Write-Log "Started $Name"
    } catch {
      Write-Log "Start-Service $Name failed (often normal for some drivers): $($_.Exception.Message)"
    }
  }
}

function Enable-DefenderScheduledTasks {
  $taskPath = "\Microsoft\Windows\Windows Defender\"
  try {
    $tasks = Get-ScheduledTask -TaskPath $taskPath -ErrorAction Stop
    foreach ($t in $tasks) {
      try {
        Enable-ScheduledTask -InputObject $t -ErrorAction Stop | Out-Null
        Write-Log "Enabled scheduled task: $($t.TaskName)"
      } catch {
        Write-Log "Enable-ScheduledTask failed for $($t.TaskName): $($_.Exception.Message)"
      }
    }
  } catch {
    Write-Log "Defender scheduled tasks not accessible/found: $($_.Exception.Message)"
  }
}

function Try-SetMpPreferences {
  if (-not (Get-Command Set-MpPreference -ErrorAction SilentlyContinue)) {
    Write-Log "Set-MpPreference not available; skipping preference toggles."
    return
  }

  # Goal: ensure core protection features are not disabled
  $pairs = @(
    @{ Name = "DisableRealtimeMonitoring"; Value = $false },
    @{ Name = "DisableBehaviorMonitoring"; Value = $false },
    @{ Name = "DisableIOAVProtection";     Value = $false },
    @{ Name = "DisableScriptScanning";     Value = $false }
  )

  foreach ($p in $pairs) {
    try {
      Set-MpPreference -ErrorAction Stop @{$p.Name = $p.Value} | Out-Null
      Write-Log "Set-MpPreference $($p.Name)=$($p.Value)"
    } catch {
      Write-Log "Set-MpPreference $($p.Name) failed: $($_.Exception.Message)"
    }
  }
}

function Try-EnableFirewall {
  if (-not $EnableFirewall) { return }
  Write-Log "Enabling Windows Firewall profiles"
  try {
    if (Get-Command Set-NetFirewallProfile -ErrorAction SilentlyContinue) {
      Set-NetFirewallProfile -Profile Domain,Public,Private -Enabled True -ErrorAction Stop
      Write-Log "Firewall profiles enabled."
    } else {
      Invoke-External -FilePath "$env:SystemRoot\System32\netsh.exe" -Arguments @("advfirewall","set","allprofiles","state","on") -IgnoreErrors
    }
  } catch {
    Write-Log "Firewall enable failed: $($_.Exception.Message)"
  }
}

function Try-InstallDefenderOnServer {
  if (-not $InstallIfMissing) { return }

  $os = Get-CimInstance Win32_OperatingSystem
  # ProductType: 1=Workstation, 2=Domain Controller, 3=Server
  if ($os.ProductType -eq 1) { return }

  if (Get-Command Install-WindowsFeature -ErrorAction SilentlyContinue) {
    try {
      Write-Log "Attempting to ensure Defender is installed (Windows Server)"
      Invoke-Expression "Install-WindowsFeature -Name Windows-Defender -ErrorAction Stop | Out-Null"
      Write-Log "Install-WindowsFeature Windows-Defender completed."
    } catch {
      Write-Log "Install-WindowsFeature Windows-Defender failed: $($_.Exception.Message)"
    }
  } else {
    Write-Log "Install-WindowsFeature not available; skipping server feature install."
  }
}

function Try-MpCmdRunSequence {
  $mp = Join-Path $env:ProgramFiles "Windows Defender\MpCmdRun.exe"
  if (-not (Test-Path $mp)) {
    Write-Log "MpCmdRun.exe not found at: $mp"
    return
  }

  # Microsoft troubleshooting flow: remove defs, reset platform, re-enable, signature update
  Invoke-External -FilePath $mp -Arguments @("-RemoveDefinitions","-All") -IgnoreErrors
  Invoke-External -FilePath $mp -Arguments @("-ResetPlatform")          -IgnoreErrors
  Invoke-External -FilePath $mp -Arguments @("-WdEnable")              -IgnoreErrors
  Invoke-External -FilePath $mp -Arguments @("-SignatureUpdate","-MMPC") -IgnoreErrors
}

function Backup-And-ResetPolicies {
  $stamp = (Get-Date).ToString("yyyyMMdd_HHmmss")
  $backupDir = Join-Path $env:TEMP "DefenderRestore_$stamp"
  New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
  Write-Log "Backup dir: $backupDir"

  # Backup policy keys
  Export-RegKey -Key "HKLM\SOFTWARE\Policies\Microsoft\Windows Defender" -OutFile (Join-Path $backupDir "Policies_WindowsDefender.reg")
  Export-RegKey -Key "HKLM\SOFTWARE\Policies\Microsoft\Windows Advanced Threat Protection" -OutFile (Join-Path $backupDir "Policies_WATP.reg")
  Export-RegKey -Key "HKLM\SOFTWARE\Policies\Microsoft\Windows Defender Security Center" -OutFile (Join-Path $backupDir "Policies_WDSC.reg")

  # Backup service keys (common targets)
  Export-RegKey -Key "HKLM\SYSTEM\CurrentControlSet\Services\WinDefend" -OutFile (Join-Path $backupDir "Svc_WinDefend.reg")
  Export-RegKey -Key "HKLM\SYSTEM\CurrentControlSet\Services\WdNisSvc"  -OutFile (Join-Path $backupDir "Svc_WdNisSvc.reg")
  Export-RegKey -Key "HKLM\SYSTEM\CurrentControlSet\Services\WdNisDrv"  -OutFile (Join-Path $backupDir "Svc_WdNisDrv.reg")
  Export-RegKey -Key "HKLM\SYSTEM\CurrentControlSet\Services\WdFilter"  -OutFile (Join-Path $backupDir "Svc_WdFilter.reg")
  Export-RegKey -Key "HKLM\SYSTEM\CurrentControlSet\Services\WdBoot"    -OutFile (Join-Path $backupDir "Svc_WdBoot.reg")
  Export-RegKey -Key "HKLM\SYSTEM\CurrentControlSet\Services\wscsvc"    -OutFile (Join-Path $backupDir "Svc_wscsvc.reg")
  Export-RegKey -Key "HKLM\SYSTEM\CurrentControlSet\Services\SecurityHealthService" -OutFile (Join-Path $backupDir "Svc_SecurityHealthService.reg")

  # Remove local Defender policies (broad reset)
  Remove-RegKeySafe -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender"

  # Clear notification-hiding policies if present
  Remove-RegKeySafe -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender Security Center\Notifications"

  # Force active mode if passive mode was enforced (primarily relevant to Windows Server)
  # If key exists, set to 0 (active) rather than 1 (passive)
  $watp = "HKLM:\SOFTWARE\Policies\Microsoft\Windows Advanced Threat Protection"
  if (Test-Path $watp) {
    try {
      Set-RegDwordSafe -Path $watp -Name "ForceDefenderPassiveMode" -Value 0
    } catch {
      Write-Log "Could not set ForceDefenderPassiveMode: $($_.Exception.Message)"
    }
  }
}

function Try-RepairSystemFiles {
  if (-not $RepairSystemFiles) { return }
  Write-Log "Running DISM restorehealth and SFC (optional)"
  Invoke-External -FilePath "$env:SystemRoot\System32\dism.exe" -Arguments @("/Online","/Cleanup-Image","/RestoreHealth") -IgnoreErrors
  Invoke-External -FilePath "$env:SystemRoot\System32\sfc.exe"  -Arguments @("/scannow") -IgnoreErrors
}

# -------------------- MAIN --------------------

if (-not (Test-IsAdmin)) {
  throw "Must be run as Administrator."
}

$logPath = Join-Path $env:TEMP ("EnableDefender_" + (Get-Date).ToString("yyyyMMdd_HHmmss") + ".log")
Start-Transcript -Path $logPath -Force | Out-Null
Write-Log "Log: $logPath"

try {
  Try-InstallDefenderOnServer

  Backup-And-ResetPolicies

  # Align services/drivers with Microsoft’s troubleshooting expectations
  # (Boot drivers are expected to be Boot start type; some may show Stopped after boot)
  Ensure-ServiceStartType -Name "WdBoot"    -Start "boot"
  Ensure-ServiceStartType -Name "WdFilter"  -Start "boot"
  Ensure-ServiceStartType -Name "WdNisDrv"  -Start "demand"
  Ensure-ServiceStartType -Name "WdNisSvc"  -Start "demand"
  Ensure-ServiceStartType -Name "WinDefend" -Start "auto"
  Ensure-ServiceStartType -Name "wscsvc"    -Start "auto"
  Ensure-ServiceStartType -Name "SecurityHealthService" -Start "demand"

  # Optional firewall enable
  Try-EnableFirewall

  # Reset + enable Defender using official tool
  Try-MpCmdRunSequence

  # Ensure preferences are not explicitly disabling core protections
  Try-SetMpPreferences

  # Re-enable Defender scheduled tasks
  Enable-DefenderScheduledTasks

  # Optional system file repair
  Try-RepairSystemFiles

  # Status
  if (Get-Command Get-MpComputerStatus -ErrorAction SilentlyContinue) {
    $st = Get-MpComputerStatus
    Write-Log ("AMRunningMode=" + $st.AMRunningMode)
    Write-Log ("RealTimeProtectionEnabled=" + $st.RealTimeProtectionEnabled)
    Write-Log ("AntivirusEnabled=" + $st.AntivirusEnabled)
    Write-Log ("NISEnabled=" + $st.NISEnabled)
  } else {
    Write-Log "Get-MpComputerStatus not available."
  }

  Write-Log "Completed. If Defender still shows disabled, check for 3rd-party AV or enforced domain/MDM policy, then reboot."
}
finally {
  Stop-Transcript | Out-Null
}
