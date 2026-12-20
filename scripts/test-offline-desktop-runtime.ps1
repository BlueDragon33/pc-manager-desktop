# Disposable Windows CI. Real installed Tauri app; NOT signed/user acceptance.
param(
 [Parameter(Mandatory=$true)][string]$ExecutablePath,
 [Parameter(Mandatory=$true)][string]$EvidencePath,
 [Parameter(Mandatory=$true)][string]$SourceRevision,
 [switch]$VerifyStoredStateOnly,
 [ValidateSet('same-version-repair','rejected-upgrade-preflight')][string]$StoredStateContext='same-version-repair',
 [string]$HealthExportVerifier,
 [switch]$VerifyHealthExpiry,
 [ValidatePattern('^[0-9a-f]{40}$')][string]$ConsumerRevision
)
$ErrorActionPreference='Stop'
$checks=[System.Collections.Generic.List[object]]::new()
$rules=[System.Collections.Generic.List[string]]::new()
$app=$null
$success=$false
$scope='NOT_VERIFIED'
$checkoutRevision=(git rev-parse HEAD)
$exportPath=$null
$rescanPath=$null
$executableSha256=$null
$isHealthExportTest=[bool]$HealthExportVerifier
function Record($key,$status,$note){
 $checks.Add([pscustomobject]@{check=$key;status=$status;detail=$note})
 Write-Host "$status $key : $note"
}
function Find-UI($root,[string]$name,[int]$seconds=25,[switch]$AllowMissing){
 $condition=[System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty,$name)
 $deadline=[datetime]::UtcNow.AddSeconds($seconds)
 do{
  $e=$root.FindFirst([System.Windows.Automation.TreeScope]::Descendants,$condition)
  if($null -ne $e){return $e}
  Start-Sleep -Milliseconds 500
 }while([datetime]::UtcNow -lt $deadline)
 if($AllowMissing){return $null}
 if($name -eq 'Exactly where the preview came from'){
  $markers=@()
  foreach($signal in @('Scanning explicit temp and cache roots…','Smart Clean preview could not complete','Cancel scan','Scan cleanup candidates','Exactly where the preview came from')){
   try{
    $c=[System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty,$signal)
    if($null -ne $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants,$c)){$markers+=$signal}
   }catch{$markers+='UIA diagnostic unavailable'}
  }
  throw "Preview total not observed in $seconds seconds; UI markers: $($markers -join '; ')"
 }
 throw "Missing actual UIA element: $name"
}
function Click-UI($root,[string]$name){
 $element=Find-UI $root $name
 if(-not $element.Current.IsEnabled){throw "UIA control is disabled: $name"}
 $pattern=$null
 if($element.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern,[ref]$pattern)){
  ([System.Windows.Automation.InvokePattern]$pattern).Invoke()
  return
 }
 # ARIA-pressed buttons can expose TogglePattern instead of InvokePattern.
 # Permit only the exact, non-destructive preference controls.
 $preferenceNames=@('Enable central management','Dark theme not selected','Compact sidebar off')
 if($name -notin $preferenceNames -or
    $element.Current.ControlType -ne [System.Windows.Automation.ControlType]::Button){
  throw "Unsupported UIA InvokePattern for '$name' (control type: $($element.Current.ControlType.ProgrammaticName))."
 }
 $pattern=$null
 if($element.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern,[ref]$pattern)){
  ([System.Windows.Automation.TogglePattern]$pattern).Toggle()
  return
 }
 # If Edge/WebView2 exposes neither action pattern, use the real keyboard
 # activation of this focused button. Fail closed unless UIA confirms that
 # the exact target button, not a neighboring control, holds keyboard focus.
 if(-not $element.Current.IsKeyboardFocusable){
  throw "Preference control has no UIA Invoke/TogglePattern and cannot receive keyboard focus."
 }
 $element.SetFocus()
 $focused=[System.Windows.Automation.AutomationElement]::FocusedElement
 if($null -eq $focused -or $focused.Current.Name -ne $name -or
    $focused.Current.ControlType -ne [System.Windows.Automation.ControlType]::Button -or
    ([string]::Join('.', $focused.GetRuntimeId())) -ne ([string]::Join('.', $element.GetRuntimeId()))){
  throw "Preference control focus could not be verified; refusing blind keyboard input."
 }
 Add-Type -AssemblyName System.Windows.Forms
 [System.Windows.Forms.SendKeys]::SendWait('{SPACE}')
}
function Open-App([switch]$WithoutInventoryProvider){
 if($WithoutInventoryProvider){
  # Restrict only this child process. The hosted runner and its PowerShell stay intact.
  $start=[Diagnostics.ProcessStartInfo]::new((Resolve-Path -LiteralPath $ExecutablePath).Path)
  $start.UseShellExecute=$false
  $start.WorkingDirectory=Split-Path -Parent $start.FileName
  $start.Environment['PATH']=($env:PATH -split ';' | Where-Object {
   $_ -and -not (Test-Path -LiteralPath (Join-Path ([Environment]::ExpandEnvironmentVariables($_.Trim('"'))) 'powershell.exe') -PathType Leaf)
  }) -join ';'
  $script:app=[Diagnostics.Process]::Start($start)
 }else{
  $script:app=Start-Process -FilePath $ExecutablePath -PassThru
 }
 $deadline=[datetime]::UtcNow.AddSeconds(40)
 do{
  $p=Get-Process -Id $script:app.Id -ErrorAction SilentlyContinue
  if($null -eq $p){throw 'Native application exited early.'}
  $p.Refresh()
  if($p.MainWindowHandle -ne [intptr]::Zero){
   return [System.Windows.Automation.AutomationElement]::FromHandle($p.MainWindowHandle)
  }
  Start-Sleep -Milliseconds 500
 }while([datetime]::UtcNow -lt $deadline)
 throw 'Native main window not exposed in runner desktop session.'
}
function Close-App([switch]$VerifyGracefulRestart){
 if($null -eq $script:app){return}
 $p=Get-Process -Id $script:app.Id -ErrorAction SilentlyContinue
 if($null -ne $p){
  if($VerifyGracefulRestart){
   $webview=Get-CimInstance Win32_Process -Filter "ParentProcessId = $($p.Id) AND Name = 'msedgewebview2.exe'" -Property ProcessId |
    ForEach-Object {Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue}
  }
  if(-not $p.CloseMainWindow() -or -not $p.WaitForExit(10000)){
   if($VerifyGracefulRestart){throw 'Preview could not close the app gracefully before restart.'}
   $p.Kill()
   if(-not $p.WaitForExit(10000)){throw 'Native application did not exit.'}
  }
  if($VerifyGracefulRestart){
   foreach($process in $webview){
    if(-not $process.WaitForExit(20000)){throw 'The closing app WebView2 process did not exit before restart.'}
   }
   Record 'graceful-restart' 'PASS' "App closed normally; $(@($webview).Count) observed WebView2 children exited."
  }
 }
 $script:app=$null
}
function Open-RestartSettings($root){
 # Open-App only waits for the window. Wait for the overview's actual
 # native IPC result, also visible when the sidebar footer is hidden.
 $null=Find-UI $root 'Health Check V1 is ready' 30
 $null=Find-UI $root 'Native bridge connected' 30
 if($root.Current.ProcessId -ne $script:app.Id){throw 'Unexpected window owner during restart.'}
 $null=Find-UI $root 'Expand sidebar' 10
 # Invoke only navigation. Never retry a toggle or change stored preferences.
 for($attempt=1;$attempt -le 2;$attempt++){
  $nav=Find-UI $root 'Settings' 10
  if($nav.Current.ControlType -ne [System.Windows.Automation.ControlType]::Button -or -not $nav.Current.IsEnabled){
   throw 'Settings navigation button not ready.'
  }
  $invoke=$nav.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
  ([System.Windows.Automation.InvokePattern]$invoke).Invoke()
  if($null -ne (Find-UI $root 'Dark theme selected' 10 -AllowMissing)){return}
  if($null -eq (Find-UI $root 'Open Health Check' 0 -AllowMissing)){break}
 }
 throw 'Restart did not expose Settings with the stored dark theme.'
}
function Assert-ManagementSetting($root,[ValidateSet('on','off')][string]$mode,[string]$phase){
 $on='On: optional signed gateway sync is enabled.'
 $off='Off: standalone mode; no automatic gateway sync.'
 $warning='Could not save central management setting'
 try{
  $null=Find-UI $root 'Enable central management' 10
  $null=Find-UI $root $(if($mode -eq 'on'){$on}else{$off}) 15
  if($null -ne (Find-UI $root $warning 0 -AllowMissing)){throw 'Local setting write was rejected.'}
 }catch{
  $markers=foreach($name in @('Appearance','Enable central management',$on,$off,$warning)){
   if($null -ne (Find-UI $root $name 0 -AllowMissing)){$name}
  }
  throw "$phase did not confirm persisted setting ($mode). $($_.Exception.Message) UI markers: $($markers -join ' | ')"
 }
}
function Assert-ScanTime($root,[long]$stamp){
 $iso=[DateTimeOffset]::FromUnixTimeMilliseconds($stamp).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'",[Globalization.CultureInfo]::InvariantCulture)
 if($null -eq (Find-UI $root "Scan collected $iso" 10 -AllowMissing)){
  throw 'Visible scan timestamp differs from the last successful export.'
 }
}
function Assert-NoExport($root){
 if($null -ne (Find-UI $root 'Export redacted JSON' 1 -AllowMissing)){
  throw 'An export control appeared without a fresh successful scan.'
 }
}
try{
 if(-not(Test-Path -LiteralPath $ExecutablePath -PathType Leaf)){throw 'Native executable missing.'}
 if($isHealthExportTest){
  if($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
     $checkoutRevision -ne $SourceRevision -or -not $ConsumerRevision -or $VerifyStoredStateOnly){
   throw 'P00 export verification requires exact source on a disposable GitHub-hosted runner.'
  }
  $executableSha256=(Get-FileHash -LiteralPath $ExecutablePath -Algorithm SHA256).Hash.ToLowerInvariant()
 }
 Add-Type -AssemblyName UIAutomationClient
 Add-Type -AssemblyName UIAutomationTypes
 Record 'package' 'PASS' $(if($isHealthExportTest){'Portable candidate executable exists.'}else{'Installed native executable exists.'})
 $paths=[System.Collections.Generic.List[string]]::new()
 $paths.Add((Resolve-Path -LiteralPath $ExecutablePath).Path)
 $roots=@()
 $pf86=[Environment]::GetFolderPath('ProgramFilesX86')
 if($pf86){$roots+=Join-Path $pf86 'Microsoft\EdgeWebView\Application'}
 if($env:LOCALAPPDATA){$roots+=Join-Path $env:LOCALAPPDATA 'Microsoft\EdgeWebView\Application'}
 foreach($root in $roots){
  if(Test-Path -LiteralPath $root){
   Get-ChildItem -LiteralPath $root -Recurse -File -Filter msedgewebview2.exe -ErrorAction Stop |
    ForEach-Object {if(-not $paths.Contains($_.FullName)){$paths.Add($_.FullName)}}
  }
 }
 if($paths.Count -lt 2){throw 'WebView2 binary unavailable for scoped network block.'}
 $i=0
 foreach($path in $paths){
  $ruleName="PCManagerCI_Offline_$($PID)_$i"
  $null=New-NetFirewallRule -Name $ruleName -DisplayName $ruleName -Direction Outbound -Action Block -Program $path -Profile Any -Enabled True -ErrorAction Stop
  $rules.Add($ruleName)
  $rule=Get-NetFirewallRule -Name $ruleName -ErrorAction Stop
  $filter=$rule | Get-NetFirewallApplicationFilter
  if($rule.Action -ne 'Block' -or $rule.Enabled -ne 'True' -or $filter.Program -ne $path){throw 'Firewall rule readback mismatch.'}
  $i++
 }
 $scope='APP_AND_WEBVIEW2_OUTBOUND_BLOCKED'
 Record 'network' 'PASS' "Outbound denied for $($paths.Count) binaries, not whole-machine airgap."
 if($isHealthExportTest){
  $ui=Open-App
  $null=Find-UI $ui 'Native bridge connected' 30
  Click-UI $ui 'Open Health Check'
  $null=Find-UI $ui 'Ready for the first scan'
  Assert-NoExport $ui
  Click-UI $ui 'Scan now'
  $null=Find-UI $ui 'Latest completed scan' 90
  Record 'health' 'PASS' 'Actual Windows read-only scan completed.'

  $shell=New-Object -ComObject Shell.Application
  $downloads=$shell.NameSpace('shell:Downloads')
  if($null -eq $downloads){throw 'Windows Downloads known folder could not be resolved.'}
  $downloadTarget=Join-Path $downloads.Self.Path 'pc-manager-health-redacted.json'
  if(Test-Path -LiteralPath $downloadTarget){throw 'Expected export path is already occupied.'}
  $exportPath=$downloadTarget
  Click-UI $ui 'Export redacted JSON'
  $deadline=[datetime]::UtcNow.AddSeconds(45)
  while(-not (Test-Path -LiteralPath $exportPath -PathType Leaf)){
   if([datetime]::UtcNow -ge $deadline){throw 'WebView2 did not save the requested JSON file.'}
   Start-Sleep -Milliseconds 250
  }
  & node $HealthExportVerifier $exportPath
  if($LASTEXITCODE -ne 0){throw 'Saved JSON failed privacy or CLI validation.'}
  Record 'export-cli' 'PASS' 'New local file passed the redacted field whitelist and the exact local CLI.'

  $expectedStamp=(Get-Content -LiteralPath $exportPath -Raw | ConvertFrom-Json).collectedAtEpochMs
  Assert-ScanTime $ui $expectedStamp
  if($VerifyHealthExpiry){
   # Leave the real page idle. Do not advance the system clock or rewrite the file.
   $firstStamp=$expectedStamp
   $deadline=[datetime]::UtcNow.AddMinutes(16)
   do{
    $button=Find-UI $ui 'Export redacted JSON' 5
    if(-not $button.Current.IsEnabled){break}
    if([datetime]::UtcNow -ge $deadline){throw 'Export remained enabled after expiry.'}
    Start-Sleep -Seconds 2
   }while($true)
   & node $HealthExportVerifier $exportPath --expect-stale
   if($LASTEXITCODE -ne 0){throw 'CLI did not reject the original expired export.'}
   Record 'expiry' 'PASS' 'Idle export disabled and the original file rejected as stale.'
   # Keep the first download for comparison. WebView2 can uniquify a
   # repeated filename. Never accept a pre-existing, partial or ambiguous file.
   $exportPattern='^pc-manager-health-redacted( ?\([0-9]+\))?\.json$'
   $folder=$downloads.Self.Path
   $prior=@(Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Name -match $exportPattern } | ForEach-Object { $_.FullName })
   Click-UI $ui 'Scan again'
   $null=Find-UI $ui 'Cancel health scan' 5
   $null=Find-UI $ui 'Latest completed scan' 90
   $target=Find-UI $ui 'Export redacted JSON'
   if(-not $target.Current.IsEnabled -or $target.Current.ControlType -ne [System.Windows.Automation.ControlType]::Button){
    throw 'Rescan did not enable the export button.'
   }
   # Use an actual focused key activation for the second user download.
   $target.SetFocus()
   $focused=[System.Windows.Automation.AutomationElement]::FocusedElement
   if($null -eq $focused -or $focused.Current.Name -ne 'Export redacted JSON' -or
      ([string]::Join('.', $focused.GetRuntimeId())) -ne ([string]::Join('.', $target.GetRuntimeId()))){
    throw 'Rescan export focus not verified.'
   }
   Add-Type -AssemblyName System.Windows.Forms
   [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
   $deadline=[datetime]::UtcNow.AddSeconds(45)
   do{
    $saved=@(Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Name -match $exportPattern -and $_.FullName -notin $prior })
    if($saved.Count -gt 1){throw 'Ambiguous rescan downloads.'}
    if($saved.Count -eq 1){break}
    if([datetime]::UtcNow -ge $deadline){throw 'No new redacted JSON download after focused rescan export.'}
    Start-Sleep -Milliseconds 250
   }while($true)
   $rescanPath=$saved[0].FullName
   & node $HealthExportVerifier $rescanPath
   if($LASTEXITCODE -ne 0){throw 'Rescan export failed CLI or privacy checks.'}
   $secondStamp=(Get-Content -LiteralPath $rescanPath -Raw | ConvertFrom-Json).collectedAtEpochMs
   if($secondStamp -le $firstStamp){throw 'Rescan did not produce newer evidence.'}
   $expectedStamp=$secondStamp
   Assert-ScanTime $ui $expectedStamp
   Record 'rescan' 'PASS' 'Newer saved report accepted after expiry and real rescan.'
  }

  Click-UI $ui 'Scan again'
  $null=Find-UI $ui 'Cancel health scan' 5
  $providerDeadline=[datetime]::UtcNow.AddSeconds(5)
  do{
   $providerId=Get-CimInstance Win32_Process -Filter "ParentProcessId = $($app.Id) AND Name = 'powershell.exe'" |
    Select-Object -First 1 -ExpandProperty ProcessId
   if($providerId){break}
   Start-Sleep -Milliseconds 100
  }while([datetime]::UtcNow -lt $providerDeadline)
  if(-not $providerId){throw 'Could not observe the read-only inventory provider during the rescan.'}
  $provider=Get-Process -Id $providerId -ErrorAction Stop
  Click-UI $ui 'Cancel health scan'
  $null=Find-UI $ui 'Scan cancelled' 5
  if(-not $provider.WaitForExit(45000)){throw 'Cancelled read-only provider did not finish in time.'}
  $null=Find-UI $ui 'Latest completed scan'
  $null=Find-UI $ui 'Scan cancelled'
  Assert-NoExport $ui
  Assert-ScanTime $ui $expectedStamp
  Record 'cancel' 'PASS' 'After the cancelled provider exited, the previous report remained visible and export stayed absent.'

  Close-App
  $ui=Open-App -WithoutInventoryProvider
  Click-UI $ui 'Health Check'
  $null=Find-UI $ui 'Latest completed scan'
  Assert-NoExport $ui
  Assert-ScanTime $ui $expectedStamp
  Record 'cache' 'PASS' 'Persisted report was visible after restart without an export control.'
  Click-UI $ui 'Scan again'
  $null=Find-UI $ui 'Health Check could not complete' 30
  $null=Find-UI $ui 'Retry'
  $null=Find-UI $ui 'Latest completed scan'
  Assert-NoExport $ui
  Assert-ScanTime $ui $expectedStamp
  Record 'error' 'PASS' 'A failed real scan left the cached report visible and the export control absent.'
 }elseif($VerifyStoredStateOnly){
  # This is a second *real* installed launch after same-version NSIS repair.
  # Require state created in the earlier native smoke; no browser mock.
  $ui=Open-App
  if($null -eq $ui){throw 'No UI Automation root for stored-state readback.'}
  Open-RestartSettings $ui
  Assert-ManagementSetting $ui 'off' "Stored-state readback ($StoredStateContext)"
  $null=Find-UI $ui 'Dark theme selected'
  $null=Find-UI $ui 'Compact sidebar on'
  Click-UI $ui 'Health Check'
  $null=Find-UI $ui 'Latest completed scan' 30
  if($StoredStateContext -eq 'rejected-upgrade-preflight'){
   Record 'post-preflight-native-state' 'PASS' 'Rejected unsigned candidates left real WebView2 managed OFF, appearance and Health report intact.'
  }else{
   Record 'repair-state' 'PASS' 'Same-version unsigned NSIS repair retained managed OFF, appearance and Health report in real WebView2.'
  }
 }else{
 $ui=Open-App
 if($null -eq $ui){throw 'No UI Automation root.'}
 $null=Find-UI $ui 'Health Check V1 is ready' 30
 $null=Find-UI $ui 'Native bridge connected' 30
 $null=Find-UI $ui 'Standalone · Offline' 15
 Record 'startup' 'PASS' 'Native UI and bridge available with managed OFF.'
 Click-UI $ui 'Open Health Check'
 Click-UI $ui 'Scan now'
 $null=Find-UI $ui 'Latest completed scan' 90
 $null=Find-UI $ui 'Evidence by category'
 Record 'health' 'PASS' 'Actual Windows read-only scan completed.'
 Click-UI $ui 'Smart Clean'
 Click-UI $ui 'Scan cleanup candidates'
 # UI Automation may coalesce the non-interactive eyebrow "Preview total"
 # into its parent. Both following controls are rendered only when the actual
 # native scan has returned a completed CleanupScanSummary (not during scan).
 $null=Find-UI $ui 'Exactly where the preview came from' 120
 $null=Find-UI $ui 'Scan again' 15
 Record 'clean' 'PASS' 'Native scan returned a complete provider preview; no Delete invoked.'
 Click-UI $ui 'Settings'
 $null=Find-UI $ui 'Off: standalone mode; no automatic gateway sync.'
 Click-UI $ui 'Dark theme not selected'
 $null=Find-UI $ui 'Dark theme selected'
 Click-UI $ui 'Compact sidebar off'
 $null=Find-UI $ui 'Compact sidebar on'
 Record 'appearance' 'PASS' 'Dark theme and compact sidebar changed using real UI controls.'
 Click-UI $ui 'Enable central management'
 Assert-ManagementSetting $ui 'on' 'Before restart with management ON'
 Record 'managed-on' 'PASS' 'Explicit managed ON observed without a local write error; outbound rules remain active.'
 Close-App -VerifyGracefulRestart
 $ui=Open-App
 Open-RestartSettings $ui
 Assert-ManagementSetting $ui 'on' 'After restart with management ON'
 $null=Find-UI $ui 'Dark theme selected'
 $null=Find-UI $ui 'Compact sidebar on'
 Click-UI $ui 'Health Check'
 $null=Find-UI $ui 'Latest completed scan' 30
 Record 'restart-on' 'PASS' 'Actual WebView2 restart restored ON, theme, sidebar and Health report.'
 Click-UI $ui 'Settings'
 Click-UI $ui 'Enable central management'
 Assert-ManagementSetting $ui 'off' 'Before restart with management OFF'
 Record 'managed-off' 'PASS' 'Explicit managed OFF observed without a local write error.'
 Close-App -VerifyGracefulRestart
 $ui=Open-App
 # Compact sidebar hides its badge from the UIA tree. Verify the persisted
 # OFF value through the visible Settings view rather than the hidden badge.
 Open-RestartSettings $ui
 Assert-ManagementSetting $ui 'off' 'After restart with management OFF'
 $null=Find-UI $ui 'Dark theme selected'
 $null=Find-UI $ui 'Compact sidebar on'
 Record 'restart-off' 'PASS' 'Explicit OFF and local appearance persisted after second process restart.'
 }
 # Repair, denied-install readback and upgrade can open the same installed
 # profile in successive invocations. Release it before the next stage.
 if(-not $isHealthExportTest){Close-App -VerifyGracefulRestart}
 $success=$true
}catch{
 Record 'runtime' 'FAIL' $_.Exception.Message
 throw
}finally{
 Close-App
 if($rescanPath -and (Test-Path -LiteralPath $rescanPath -PathType Leaf)){
  Remove-Item -LiteralPath $rescanPath -ErrorAction SilentlyContinue
 }
 if($exportPath -and (Test-Path -LiteralPath $exportPath -PathType Leaf)){
  Remove-Item -LiteralPath $exportPath -ErrorAction SilentlyContinue
 }
 foreach($ruleName in $rules){Remove-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue}
 $parent=Split-Path -Parent $EvidencePath
 if($parent){New-Item -ItemType Directory -Force -Path $parent | Out-Null}
 [pscustomobject]@{
  schema='pc-manager.offline-runtime-evidence/v1'
  sourceRevision=$SourceRevision
  checkoutRevision=$checkoutRevision
  consumerRevision=$(if($isHealthExportTest){$ConsumerRevision})
  executableSha256=$executableSha256
  kind='native-ui-automation-not-human-acceptance'
  verificationMode=$(if($isHealthExportTest){'p00-native-health-export'}elseif($VerifyStoredStateOnly){if($StoredStateContext -eq 'rejected-upgrade-preflight'){'rejected-upgrade-preflight'}else{'unsigned-same-version-repair'}}else{'native-offline-smoke'})
  networkScope=$scope
  productionSigned=$false
  userWindowsAccepted=$false
  success=$success
  checks=@($checks.ToArray())
  completedAtUtc=[datetime]::UtcNow.ToString('o')
 } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $EvidencePath -Encoding utf8
}
