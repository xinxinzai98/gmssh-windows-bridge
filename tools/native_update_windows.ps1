#requires -Version 5.1
param([Parameter(Mandatory=$true)][string]$Root,[Parameter(Mandatory=$true)][string]$Worker,
      [Parameter(Mandatory=$true)][string]$WorkerSHA256,[string]$Policy,[string]$Cache,
      [switch]$ApplyIsolated,[switch]$RecoverIsolated)
$ErrorActionPreference='Stop'
if([Environment]::OSVersion.Platform -ne 'Win32NT'){throw 'UPDATE_NATIVE_WINDOWS_REQUIRED'}
. (Join-Path (Split-Path $PSScriptRoot) 'gmssh_windows_bridge\update-native.ps1')
if($ApplyIsolated -and $RecoverIsolated){throw 'UPDATE_INVALID_ARGUMENT'}
if(-not $ApplyIsolated -and -not $RecoverIsolated){
    $runtime=New-GMSSHNativeSupervisor $Root;$null=Assert-GMSSHNativeFiles $runtime
    @{phase='checked';canInstall=$false;automaticInstall=$false} | ConvertTo-Json -Compress
}else{
    Invoke-GMSSHNativeSwitch -Root $Root -Worker $Worker -WorkerSHA256 $WorkerSHA256 -Policy $Policy -Cache $Cache -Recover:$RecoverIsolated | ConvertTo-Json -Compress
}
