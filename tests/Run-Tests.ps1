#Requires -Version 5.1
$ErrorActionPreference = 'Stop'

$installer = Join-Path (Split-Path -Parent $PSScriptRoot) 'Install-WindowsOptionalFeatures.ps1'
$tokens = $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors -join "`n") }

# Replace every Windows servicing boundary in a separate copy before execution.
$mocks = @{}
$mocks['Start-PowerRequest'] = @'
function Start-PowerRequest {
    Add-Content -LiteralPath $env:WOFI_TRACE -Value 'power'
    [IO.MemoryStream]::new()
}
'@
$mocks['New-UpdateInspector'] = @'
function New-UpdateInspector { [pscustomobject]@{ IsBusy = $false } }
function Start-Sleep([int]$Seconds) { Add-Content -LiteralPath $env:WOFI_TRACE -Value "wait:$Seconds" }
'@
$mocks['Get-ServicingState'] = @'
function Get-ServicingState {
    $script:checks++
    $busy = @()
    $restart = @()
    if ($env:WOFI_CASE -eq 'pending') { $restart += 'CBS\RebootPending' }
    if ($env:WOFI_CASE -eq 'busy-then-clear' -and $script:checks -le 6) {
        if ($script:checks -le 5) { $busy += 'Windows Update' }
        $restart += 'CBS\RebootPending'
    }
    [pscustomobject]@{ Busy = $busy; Restart = $restart }
}
'@
$mocks['Assert-FreeSpace'] = @'
function Assert-FreeSpace { if ($env:WOFI_CASE -eq 'low-disk') { Stop-Run 'Not enough space (simulated).' 2 } }
'@
$mocks['Read-Capabilities'] = @'
function Read-Capabilities {
    if (-not $script:items) {
        $script:items = @{'A.Feature~~~~0.0.1.0' = 'Staged'; 'B.Feature~~~~0.0.1.0' = 'NotPresent'; 'Existing.Feature~~~~0.0.1.0' = 'Installed'}
        switch -Wildcard ($env:WOFI_CASE) {
            'language-*' {
                foreach ($name in 'Language.Basic~~~pt-BR~0.0.1.0','Language.Fonts.Arab~~~und-Arab~0.0.1.0','Language.Handwriting~~~pt-BR~0.0.1.0','Language.OCR~~~pt-BR~0.0.1.0','Language.Speech~~~pt-BR~0.0.1.0','Language.TextToSpeech~~~pt-BR~0.0.1.0','Windows.Kernel.LA57~~~~0.0.1.0') {
                    $script:items[$name] = 'NotPresent'
                }
            }
            'sense-*' { $script:items['Microsoft.Windows.Sense.Client~~~~'] = 'NotPresent' }
            'already-installed' {
                $script:items['A.Feature~~~~0.0.1.0'] = 'Installed'
                $script:items['B.Feature~~~~0.0.1.0'] = 'Installed'
            }
            'partial' { $script:items['A.Feature~~~~0.0.1.0'] = 'PartiallyInstalled' }
            'source-recovers' {
                $script:items['C.Feature~~~~0.0.1.0'] = 'NotPresent'
                $script:items['D.Feature~~~~0.0.1.0'] = 'NotPresent'
            }
        }
    }
    foreach ($name in $script:items.Keys) { [pscustomobject]@{ Name = $name; State = $script:items[$name] } }
}
'@
$mocks['Invoke-DismNative'] = @'
function Invoke-DismNative([string[]]$Arguments, [string]$Label) {
    if ($Arguments[0] -eq '/Cleanup-Image' -and $Arguments[1] -in '/CheckHealth','/ScanHealth') {
        Add-Content -LiteralPath $env:WOFI_TRACE -Value "health:$($Arguments[1])"
        $text = if ($env:WOFI_CASE -eq 'unhealthy' -or ($env:WOFI_CASE -eq 'corruption-after-install' -and $script:attempts -gt 0)) {
            'The component store is repairable.'
        } else { 'No component store corruption detected.' }
        return [pscustomobject]@{ Exit = 0; Raw = '0x00000000'; Code = '0x00000000'; Log = "$Label.dism.log"; Text = $text }
    }
    if ($Arguments[0] -ne '/Add-Capability' -or $Arguments[1] -notmatch '^/CapabilityName:([a-z0-9._~-]+)$') { throw 'Unexpected mock DISM request.' }
    $name = $Matches[1]
    Add-Content -LiteralPath $env:WOFI_TRACE -Value "add:$name"
    $script:attempts++
    $rc = 0
    $code = '0x00000000'
    if ($name -like 'A.*') {
        switch ($env:WOFI_CASE) {
            'restart-required' { $rc = 3010; $code = '0x00000BC2' }
            'restart-initiated' { $rc = 1641; $code = '0x00000669' }
            'servicing-failure' { $code = '0x800F0993' }
            'network-recovers' { if ($script:attempts -eq 1) { $code = '0x80072EE2' } }
            'network-offline' { $code = '0x80072EE2' }
            'not-applicable' { $code = '0x800F081E' }
            'unavailable' { $code = '0x800F0950' }
            'catalog-changed' { $script:items.Remove('B.Feature~~~~0.0.1.0') }
        }
    }
    if ($env:WOFI_CASE -eq 'source-broken' -or ($env:WOFI_CASE -eq 'source-recovers' -and $name -match '^[AC]\.')) { $code = '0x800F081F' }
    if ($rc -eq 0 -and $code -ne '0x00000000') { $rc = -1 }
    if ($rc -eq 0 -and -not ($env:WOFI_CASE -eq 'unverified-success' -and $name -like 'A.*')) { $script:items[$name] = 'Installed' }
    [pscustomobject]@{ Exit = $rc; Raw = ('0x{0:X8}' -f [int]$rc); Code = $code; Log = "$Label.dism.log"; Text = 'Simulated DISM' }
}
'@

$functions = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    Where-Object { $mocks.ContainsKey($_.Name) } | Sort-Object { $_.Extent.StartOffset } -Descending)
if ($functions.Count -ne $mocks.Count) { throw 'Not all Windows servicing boundaries were replaced.' }
$simulated = $ast.Extent.Text
foreach ($fn in $functions) {
    $start = $fn.Extent.StartOffset
    $length = $fn.Extent.EndOffset - $start
    $simulated = $simulated.Remove($start, $length).Insert($start, $mocks[$fn.Name])
}
$simulated = $simulated -replace '(?im)^#Requires -RunAsAdministrator\r?\n', ''
$simulated = $simulated.Replace('Global\WindowsOptionalCapabilitiesSafeInstall', 'Local\MockFod-' + [guid]::NewGuid().ToString('N'))
$tokens = $errors = $null
$mockAst = [System.Management.Automation.Language.Parser]::ParseInput($simulated, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors -join "`n") }
$forbidden = @($mockAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
    Where-Object { ($_.GetCommandName() -replace '^.*\\','') -in 'Start-Process','Get-WindowsCapability','Add-WindowsCapability','Repair-WindowsImage','Restart-Computer','Add-Type','dism.exe','dism' })
if ($forbidden.Count) { throw 'The simulated script still contains actual servicing or native API calls.' }

$root = Join-Path ([IO.Path]::GetTempPath()) ('windows-fod-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
$mockPath = Join-Path $root 'simulated-installer.ps1'
[IO.File]::WriteAllText($mockPath, $simulated, [Text.UTF8Encoding]::new($false))
$exe = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
$languageOrder = 'A,B,Language.Basic,Language.Fonts.Arab,Language.TextToSpeech,Language.Handwriting,Language.OCR,Language.Speech,Windows.Kernel.LA57'
$cases = @(
    @{Name='success'; Exit=0; Adds='A,B'; Scans=2},
    @{Name='already-installed'; Exit=0; Adds=''; Scans=0},
    @{Name='language-all'; Exit=0; Adds=$languageOrder; Scans=2; Summary='10/10 installed \(9 new\), 0 pending'},
    @{Name='language-skip'; Exit=0; Adds='A,B,Windows.Kernel.LA57'; Scans=2; Flags=@('-SkipLanguageFeatures'); Summary='4/4 installed \(3 new\), 0 pending'},
    @{Name='language-check'; Exit=0; Adds=''; Scans=0; Flags=@('-CheckOnly'); Summary='1/10 installed \(0 new\), 9 pending'; NoPower=$true},
    @{Name='sense-default'; Exit=2; Adds='A,B'; Scans=2; Summary='3/4 installed \(2 new\), 1 pending'},
    @{Name='sense-opt-in'; Exit=0; Adds='A,B,Microsoft.Windows.Sense.Client'; Scans=2; Flags=@('-IncludeSenseClient')},
    @{Name='unhealthy'; Exit=1; Adds=''; Scans=1},
    @{Name='corruption-after-install'; Exit=1; Adds='A'; Scans=1},
    @{Name='servicing-failure'; Exit=1; Adds='A'; Scans=1},
    @{Name='restart-required'; Exit=2; Adds='A'; Scans=1},
    @{Name='restart-initiated'; Exit=2; Adds='A'; Scans=1},
    @{Name='pending'; Exit=2; Adds=''; Scans=0; Waits=4},
    @{Name='busy-then-clear'; Exit=0; Adds='A,B'; Scans=2; Waits=6},
    @{Name='partial'; Exit=2; Adds=''; Scans=0},
    @{Name='low-disk'; Exit=2; Adds=''; Scans=0},
    @{Name='network-recovers'; Exit=0; Adds='A,A,B'; Scans=3; Waits=1},
    @{Name='network-offline'; Exit=2; Adds='A,A'; Scans=3; Waits=1},
    @{Name='not-applicable'; Exit=2; Adds='A,B'; Scans=2},
    @{Name='unavailable'; Exit=2; Adds='A,B'; Scans=3},
    @{Name='source-broken'; Exit=2; Adds='A,B'; Scans=3},
    @{Name='source-recovers'; Exit=2; Adds='A,B,C,D'; Scans=4; Summary='3/5 installed \(2 new\), 2 pending'},
    @{Name='catalog-changed'; Exit=1; Adds='A'; Scans=1},
    @{Name='unverified-success'; Exit=1; Adds='A'; Scans=1}
)

$oldLocalAppData = $env:LOCALAPPDATA
$oldScenario = $env:WOFI_CASE
$oldTrace = $env:WOFI_TRACE
try {
    foreach ($case in $cases) {
        $folder = Join-Path $root $case.Name
        New-Item -ItemType Directory -Path $folder | Out-Null
        $env:LOCALAPPDATA = $folder
        $env:WOFI_TRACE = Join-Path $folder 'trace.txt'
        $env:WOFI_CASE = $case.Name
        $flags = @($case.Flags | Where-Object { $_ })
        $output = @(& $exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File $mockPath @flags)
        $rc = $LASTEXITCODE
        $trace = @(if (Test-Path -LiteralPath $env:WOFI_TRACE) { Get-Content -LiteralPath $env:WOFI_TRACE })
        $adds = @($trace | Where-Object { $_ -like 'add:*' })
        $order = ($adds | ForEach-Object { ($_ -replace '^add:','' -replace '~.*$','') -replace '^([A-D])\.Feature$','$1' }) -join ','
        $scans = @($trace | Where-Object { $_ -eq 'health:/ScanHealth' }).Count
        $waits = @($trace | Where-Object { $_ -like 'wait:*' }).Count
        if ($rc -ne $case.Exit -or $order -ne $case.Adds -or $scans -ne $case.Scans -or $waits -ne [int]$case.Waits -or
            ($case.Summary -and -not ($output -match $case.Summary)) -or ($case.NoPower -and 'power' -in $trace)) {
            $output | Write-Host
            throw "Failed $($case.Name): exit=$rc; adds=$order; scans=$scans; waits=$waits. See $folder."
        }
        $reportsRoot = Join-Path $folder 'WindowsOptionalFeaturesInstaller\Reports'
        $report = Get-ChildItem -LiteralPath $reportsRoot -Directory | Select-Object -First 1
        if ($adds.Count) {
            $attemptsCsv = Join-Path $report.FullName 'attempts.csv'
            if (@(Import-Csv -LiteralPath $attemptsCsv).Count -ne $adds.Count) { throw "Missing attempt records: $($case.Name)" }
        }
        if ($case.Name -eq 'language-check') {
            $pending = @(Import-Csv -LiteralPath (Join-Path $report.FullName 'pending.csv'))
            if (@($pending | Where-Object Name -Like 'Language.*').Count -ne 6) { throw 'The report omitted language capabilities.' }
        }
        Write-Host "PASS $($case.Name)"
    }
} finally {
    $env:LOCALAPPDATA = $oldLocalAppData
    $env:WOFI_CASE = $oldScenario
    $env:WOFI_TRACE = $oldTrace
}
Write-Host "$($cases.Count) scenarios passed. No real Windows servicing was performed. Test reports: $root"
# The final child process is a negative test; do not leak its expected exit code to CI.
exit 0
