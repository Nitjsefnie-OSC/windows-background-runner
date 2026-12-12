#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
& (Join-Path $root 'build.ps1')

$runner = Join-Path $root 'bin\windows-background-runner.exe'
$pwsh = (Get-Process -Id $PID).Path
$testName = 'background-runner-test ' + [guid]::NewGuid()
$testDirectory = Join-Path ([IO.Path]::GetTempPath()) $testName
$markerName = "$testName.txt"
$timeoutSeconds = 60

# LastTaskResult holds these status codes until the action's own exit code replaces them.
$taskRunning = 267009
$taskUnfinished = @($taskRunning, 267011, 267045) # running, not yet run, queued

# Looks at the whole desktop: the sample could not see a console opened by the launcher.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class DesktopConsoles
{
    private delegate bool WindowCallback(IntPtr window, IntPtr parameter);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(WindowCallback callback, IntPtr parameter);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr window);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr window, StringBuilder name, int capacity);

    public static List<IntPtr> FindVisible()
    {
        var found = new List<IntPtr>();
        EnumWindows((window, parameter) =>
        {
            var name = new StringBuilder(256);
            GetClassName(window, name, name.Capacity);
            // The classic console host and Windows Terminal.
            if (IsWindowVisible(window) &&
                (name.ToString() == "ConsoleWindowClass" || name.ToString() == "CASCADIA_HOSTING_WINDOW_CLASS"))
                found.Add(window);
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@

function Invoke-SampleTask([string]$Label, [switch]$WithLauncher) {
    $taskName = "$testName $Label"
    $sampleDirectory = Join-Path $testDirectory $Label
    $startIn = Join-Path $sampleDirectory 'start in'
    $sample = Join-Path $sampleDirectory 'sample.ps1'
    $directoryRecord = Join-Path $sampleDirectory 'used directory.txt'
    [IO.Directory]::CreateDirectory($startIn) | Out-Null
    [IO.File]::WriteAllText($sample, @"
Set-Content -LiteralPath "`$PSScriptRoot\used directory.txt" -Value `$PWD.ProviderPath
Set-Content -LiteralPath '$markerName' -Value 'synthetic fixture'
Start-Sleep -Seconds 5
exit 37
"@)

    $program = $pwsh
    $arguments = "-NoProfile -File `"$sample`""
    if ($WithLauncher) {
        $program = $runner
        $arguments = "`"$pwsh`" $arguments"
    }
    $task = @{
        TaskName  = $taskName
        Action    = New-ScheduledTaskAction -Execute $program -Argument $arguments -WorkingDirectory $startIn
        Principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
        Settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    }
    Register-ScheduledTask @task -ErrorAction Stop | Out-Null
    try {
        $windowsBefore = @([DesktopConsoles]::FindVisible())
        $windowAppeared = $false
        $elapsed = [Diagnostics.Stopwatch]::StartNew()
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        do {
            Start-Sleep -Milliseconds 100
            $lastResult = (Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction Stop).LastTaskResult
            if ([DesktopConsoles]::FindVisible() | Where-Object { $_ -notin $windowsBefore }) { $windowAppeared = $true }
            $unfinished = $lastResult -in $taskUnfinished
        } while ($unfinished -and $elapsed.Elapsed.TotalSeconds -lt $timeoutSeconds)

        $timeout = $null
        if ($unfinished) {
            $timeout = $lastResult -eq $taskRunning ? "did not end within $timeoutSeconds seconds" :
                "did not start within $timeoutSeconds seconds; is this user signed in to the desktop?"
        }
        $usedDirectory = Get-Content -LiteralPath $directoryRecord -ErrorAction Ignore
        $marker = $usedDirectory ? (Join-Path $usedDirectory $markerName) : $null
        [pscustomobject]@{
            Label          = $Label
            WindowAppeared = $windowAppeared
            Marker         = if (!$usedDirectory) { 'not written; the sample did not start' }
                elseif (Test-Path -LiteralPath $marker) { $marker }
                else { "not written; the sample ran in $usedDirectory" }
            StartIn        = $startIn
            InStartIn      = Test-Path -LiteralPath (Join-Path $startIn $markerName)
            LastResult     = $lastResult
            Timeout        = $timeout
        }
    } finally {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        # Stopping a task can leave the launcher's child running.
        Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine.Contains($sample) } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -PassThru -ErrorAction SilentlyContinue } |
            Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
        # With a wrong working directory the marker is outside the test directory.
        Get-Content -LiteralPath $directoryRecord -ErrorAction Ignore |
            ForEach-Object { Remove-Item -LiteralPath (Join-Path $_ $markerName) -ErrorAction Ignore }
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
    }
}

function Write-Report($Run) {
    Write-Output "Task $($Run.Label):"
    Write-Output "  Console window appeared: $($Run.WindowAppeared ? 'yes' : 'no')"
    Write-Output "  Marker: $($Run.Marker)"
    Write-Output ('  Last run result: {0} (0x{0:X})' -f $Run.LastResult)
}

function Assert-True([string]$Case, [bool]$Condition, [string]$Failure) {
    if (!$Condition) { throw "${Case}: $Failure" }
    Write-Output "PASS $Case"
}

[IO.Directory]::CreateDirectory($testDirectory) | Out-Null
try {
    $windows = Get-CimInstance Win32_OperatingSystem
    Write-Output "Windows version: $($windows.Caption) $($windows.Version)"
    Write-Output "Session: $((Get-Process -Id $PID).SessionId), interactive: $([Environment]::UserInteractive)"

    # The launcher goes first so that the control's window cannot be mistaken for its own.
    $launcher = Invoke-SampleTask -Label 'with launcher' -WithLauncher
    Write-Report $launcher
    $control = Invoke-SampleTask -Label 'without launcher'
    Write-Report $control

    foreach ($run in $launcher, $control) {
        $failure = $run.Timeout ? "the task $($run.Timeout)" : "expected 37 but got $($run.LastResult)"
        Assert-True "task $($run.Label) last run result" ($run.LastResult -eq 37) $failure
        Assert-True "task $($run.Label) working directory" $run.InStartIn "expected the marker in $($run.StartIn); marker: $($run.Marker)"
    }
    if (!$control.WindowAppeared -and !$launcher.WindowAppeared) {
        throw 'INCONCLUSIVE: the task without the launcher showed no new console window, so "no window" proves nothing about the launcher here. Either this session cannot show console windows, or Windows Terminal opened it as a tab in an existing window.'
    }
    Assert-True 'no console window with the launcher' (!$launcher.WindowAppeared) 'a console window appeared; if another program opened it, run the check again'
} finally {
    Remove-Item -LiteralPath $testDirectory -Recurse -Force
}
