# SSH runs in session 0. Start only Wimm's local CLI in the same user's
# interactive session. No password, elevation, service or recurring trigger.
param(
    [Parameter(Mandatory)][ValidateSet('probe','publish','run')] [string]$Action,
    [ValidatePattern('^[a-zA-Z0-9_-]+$')] [string]$Project,
    [ValidatePattern('^[a-zA-Z0-9_-]+$')] [string]$EnvironmentName,
    [ValidatePattern('^[0-9A-F-]{36}$')] [string]$RunID,
    [ValidatePattern('^[0-9a-f]{64}$')] [string]$Approval,
    [switch]$Tests,
    [ValidatePattern('^[0-9a-f]{32}$')] [string]$Ticket
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if ($Action -ne 'probe' -and (!$Project -or !$EnvironmentName)) { throw 'Select a local project and environment' }
if ($Action -eq 'run' -and (!$RunID -or !$Approval -or $env:WIMM_TEST_MODE -or ($env:WIMM_PRIVATE_MODE -and $env:WIMM_PRIVATE_MODE -ne '0'))) { throw 'Run disabled' }

if ($Ticket) {
    $result = Join-Path $PSScriptRoot "$Ticket.result"
    try {
        $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
        if (!$session) { throw 'No interactive session' }
        $node = (Get-Command node.exe).Source
        $exe = Join-Path $env:APPDATA 'npm\node_modules\@openai\codex\node_modules\@openai\codex-win32-x64\vendor\x86_64-pc-windows-msvc\bin\codex.exe'
        if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'Native codex.exe not found' }
        if ($Action -eq 'probe') {
            $output = & $exe sandbox -c windows.sandbox=elevated -c sandbox_mode=read-only -- $node --version 2>&1
            if ($LASTEXITCODE -ne 0) { throw "Probe exit $LASTEXITCODE $output" }
            $message = "Session $session sandbox Node $output"
        } else {
            $options = @('--exchange','exchange','--project',$Project,'--environment',$EnvironmentName,'--codex',$exe)
            if ($Tests) { $options += '--tests' }
            if ($Action -eq 'publish') {
                $ErrorActionPreference = "Continue"
                $output = & $node cli.mjs publish @options 2>&1
                $ErrorActionPreference = "Stop"
            } else {
                $RunID | & $node cli.mjs run $RunID --approval $Approval @options
            }
            if ($LASTEXITCODE -ne 0) { throw "CLI exit $LASTEXITCODE $output" }
            $message = "Session $session $Action $RunID"
        }
        $response = @{ok=$true; message=$message}
    } catch { $response = @{ok=$false; message=$_.Exception.Message} }
    $response | ConvertTo-Json | Set-Content -LiteralPath "$result.tmp" -Encoding UTF8
    Move-Item -LiteralPath "$result.tmp" -Destination $result
    exit
}

$ticket = [guid]::NewGuid().ToString('N')
$name = "WimmExecution-$ticket"
$account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
$arguments = "-NoProfile -NonInteractive -File `"$PSCommandPath`" -Action $Action -Ticket $ticket"
if ($Action -ne 'probe') { $arguments += " -Project $Project -EnvironmentName $EnvironmentName" }
if ($Tests) { $arguments += ' -Tests' }
if ($Action -eq 'run') { $arguments += " -RunID $RunID -Approval $Approval" }
$job = New-ScheduledTaskAction -Execute "$PSHOME\powershell.exe" -Argument $arguments -WorkingDirectory $PSScriptRoot
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 35) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$result = Join-Path $PSScriptRoot "$ticket.result"
Register-ScheduledTask -TaskName $name -Action $job -Principal $principal -Settings $settings | Out-Null
try {
    Start-ScheduledTask -TaskName $name
    $until = (Get-Date).AddMinutes(34)
    while (!(Test-Path -LiteralPath $result)) {
        Start-Sleep -Seconds 2
        if ((Get-Date) -gt $until -or ((Get-ScheduledTask -TaskName $name).State -notin 'Running','Queued' -and !(Test-Path -LiteralPath $result))) {
            throw "Check run status before retrying. Task result $((Get-ScheduledTaskInfo -TaskName $name).LastTaskResult)"
        }
    }
    $reply = Get-Content -LiteralPath $result -Raw | ConvertFrom-Json
    Remove-Item -LiteralPath $result
    if (!$reply.ok) { throw $reply.message }
    $reply.message
} finally {
    Unregister-ScheduledTask -TaskName $name -Confirm:$false
}
