#Requires -Version 5.1
#
# sproxy.ps1 - start only the SSM port-forwarding proxy to an EC2 instance
#
# PowerShell version of sproxy for Windows (Windows PowerShell 5.1 and PowerShell 7).
#
# sterm opens ssh through an SSM tunnel. sproxy does the same target lookup
# (Name tag, wildcard, or instance ID) and starts the tunnel by itself:
#
#   sproxy ubuntu@web-server
#   ssh -p 2222 ubuntu@127.0.0.1
#
# The session stays in the foreground until it is interrupted.
#
# Keep this file ASCII-only: Windows PowerShell 5.1 reads scripts without a BOM
# in the ANSI code page.

$ErrorActionPreference = 'Stop'

$Prog = [System.IO.Path]::GetFileNameWithoutExtension($MyInvocation.MyCommand.Name)

# Pattern treated as an instance ID (EC2: i-xxxx, hybrid managed instance: mi-xxxx)
$InstanceIdPattern = '^m?i-[0-9a-f]{8,17}$'

# Environment variables for child processes (aws), from --profile / --region.
# A .ps1 runs inside the calling PowerShell session, so they are not set with $env:... for
# the whole run: that would leave the selected profile or region behind in the session.
# New-NativeStartInfo sets them for the child only, and Invoke-NativeAndExit restores them.
$ChildEnv = @{}

# Pipeline input to this script, passed on to aws
$ExpectingInput = $MyInvocation.ExpectingInput
$PipelineInput = $input

function Write-Stderr([string]$Text) {
    [Console]::Error.WriteLine($Text)
}

function Exit-WithError([string]$Message) {
    Write-Stderr ('{0}: {1}' -f $Prog, $Message)
    exit 1
}

function Show-Usage {
    $text = @"
Usage: $Prog [--profile PROFILE] [--region REGION] [--port PORT] [--local-port PORT] [user@]instance-name[:port]

Start an SSM port-forwarding session to an EC2 instance, without invoking ssh.
instance-name is the value of the EC2 Name tag (wildcards * are allowed).
You can also give an instance ID (i-xxxxxxxx) directly.
An optional user@ prefix is used only in the ssh hint (the proxy itself does not log in).

Options:
  --profile PROFILE   AWS profile to use (sets AWS_PROFILE)
  --region REGION     AWS region to use (sets AWS_REGION)
  --port PORT         port on the instance (default: 22)
  --local-port PORT   local port to listen on
                      (default: 2222 when the remote port is 22, otherwise the same as --port)
  -v                  print the Name tag to instance ID mapping
  --help              show this help

The process stays in the foreground. Connect from another terminal, for example:
  ssh -p 2222 ubuntu@127.0.0.1

Examples:
  $Prog web-server
  $Prog ubuntu@web-server
  $Prog --local-port 2201 ubuntu@web-server
  $Prog --port 5432 --local-port 15432 db-01
  $Prog --profile prod --region ap-northeast-1 batch-01
  $Prog i-0123456789abcdef0
  $Prog 'web-*'
"@
    [Console]::Out.WriteLine($text)
}

# Quote one argument for a Windows command line so that the child process, which splits
# its command line with the usual C runtime rules, gets the argument back unchanged.
# Windows PowerShell 5.1 does not do this for arguments that contain double quotes,
# so native commands are never given their arguments directly with & (see Invoke-NativeAndExit).
function ConvertTo-NativeArgument([string]$Value) {
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') {
        return $Value
    }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq [char]'\') {
            $backslashes++
            continue
        }
        if ($ch -eq [char]'"') {
            # Double the backslashes before a quote, then escape the quote itself
            [void]$sb.Append([char]'\', 2 * $backslashes + 1)
        } elseif ($backslashes -gt 0) {
            [void]$sb.Append([char]'\', $backslashes)
        }
        [void]$sb.Append($ch)
        $backslashes = 0
    }
    # Backslashes right before the closing quote must be doubled too
    [void]$sb.Append([char]'\', 2 * $backslashes)
    [void]$sb.Append('"')
    return $sb.ToString()
}

# The current PowerShell filesystem location, to use as a child process's working directory.
# Set-Location does not change the .NET process directory that child processes inherit,
# so without this, relative paths would be resolved against the directory PowerShell was
# started in. PowerShell does the same when it runs a native command with &.
function Get-NativeWorkingDirectory {
    try {
        $dir = (Get-Location -PSProvider FileSystem).ProviderPath
        if ($dir -and [System.IO.Directory]::Exists($dir)) { return $dir }
    } catch {
        # No usable filesystem location: inherit the process directory
    }
    return $null
}

function New-NativeStartInfo([string]$FilePath, [string[]]$ArgumentList) {
    $quoted = foreach ($a in $ArgumentList) { ConvertTo-NativeArgument $a }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = @($quoted) -join ' '
    $psi.UseShellExecute = $false
    $cwd = Get-NativeWorkingDirectory
    if ($cwd) { $psi.WorkingDirectory = $cwd }
    # EnvironmentVariables starts as a copy of this process's environment
    foreach ($name in $script:ChildEnv.Keys) {
        $psi.EnvironmentVariables[$name] = $script:ChildEnv[$name]
    }
    return $psi
}

# The value of an environment variable as child processes see it
function Get-ChildEnvironmentVariable([string]$Name) {
    if ($script:ChildEnv.ContainsKey($Name)) { return $script:ChildEnv[$Name] }
    return [Environment]::GetEnvironmentVariable($Name)
}

# Run a native command and exit with its exit code (like exec in bash).
# The command is run with the call operator (&), so PowerShell connects its streams as it does
# for aws run directly: an interactive session keeps the console attached, and output that the
# caller captures, pipes or redirects, and input piped to this script, go through PowerShell.
# Windows PowerShell 5.1 does not quote arguments that contain double quotes correctly, so the
# command line is quoted with ConvertTo-NativeArgument and passed verbatim after --%, through
# the STERM_NATIVE_ARGS environment variable (expanded only once, so % in arguments is kept).
# That variable and the $ChildEnv overrides are set in this process only while the command runs.
function Invoke-NativeAndExit([string]$FilePath, [string[]]$ArgumentList) {
    $quoted = foreach ($a in $ArgumentList) { ConvertTo-NativeArgument $a }
    $vars = @{} + $script:ChildEnv
    $vars['STERM_NATIVE_ARGS'] = @($quoted) -join ' '
    $saved = @{}
    foreach ($name in $vars.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    # When the caller redirects stderr (2>&1), pass its lines on instead of stopping at the first one
    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        foreach ($name in $vars.Keys) { [Environment]::SetEnvironmentVariable($name, $vars[$name]) }
        if (-not $vars['STERM_NATIVE_ARGS']) {
            # No arguments: an empty variable would not be expanded after --%
            if ($script:ExpectingInput) { $script:PipelineInput | & $FilePath } else { & $FilePath }
        } elseif ($script:ExpectingInput) {
            $script:PipelineInput | & $FilePath --% %STERM_NATIVE_ARGS%
        } else {
            & $FilePath --% %STERM_NATIVE_ARGS%
        }
        $code = $LASTEXITCODE
    } finally {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
    exit $code
}

# Run a native command and return its standard output, or $null if it failed.
# With -Quiet, its standard error is discarded.
function Invoke-NativeCapture([string]$FilePath, [string[]]$ArgumentList, [switch]$Quiet) {
    $psi = New-NativeStartInfo $FilePath $ArgumentList
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = [Console]::OutputEncoding
    $psi.RedirectStandardError = [bool]$Quiet
    $proc = [System.Diagnostics.Process]::Start($psi)
    $errTask = $null
    if ($Quiet) { $errTask = $proc.StandardError.ReadToEndAsync() }
    $out = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()
    if ($errTask) { [void]$errTask.Result }
    if ($proc.ExitCode -ne 0) { return $null }
    return $out
}

function Find-Application([string]$Name) {
    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cmd) { return $cmd.Path }
    return $null
}

function Test-Port([string]$Value) {
    if ($Value -notmatch '^[0-9]{1,5}$') { return $false }
    $n = [int]$Value
    return ($n -ge 1 -and $n -le 65535)
}

function Get-NameTag($Instance) {
    foreach ($tag in @($Instance.Tags)) {
        if ($null -ne $tag -and $tag.Key -ceq 'Name') { return [string]$tag.Value }
    }
    return ''
}

# Resolve a Name tag to an instance ID
function Resolve-Instance([string]$Name) {
    $filters = @(
        [ordered]@{ Name = 'tag:Name'; Values = @($Name) },
        [ordered]@{ Name = 'instance-state-name'; Values = @('pending', 'running', 'stopping', 'stopped') }
    )
    $filtersJson = ConvertTo-Json -InputObject $filters -Compress -Depth 5
    $query = 'Reservations[].Instances[].{Id:InstanceId,State:State.Name,Ip:PrivateIpAddress,Tags:Tags}'

    $out = Invoke-NativeCapture $script:AwsPath @(
        'ec2', 'describe-instances', '--filters', $filtersJson, '--query', $query, '--output', 'json')
    if ($null -eq $out) {
        Exit-WithError 'failed to look up instances (aws ec2 describe-instances)'
    }

    $instances = @()
    if ($out.Trim()) {
        try {
            $parsed = ConvertFrom-Json -InputObject $out
        } catch {
            Exit-WithError 'unexpected output from aws ec2 describe-instances'
        }
        # Windows PowerShell 5.1 returns a JSON array as a single object; enumerate it explicitly
        $instances = @($parsed | Where-Object { $null -ne $_ })
    }
    $running = @($instances | Where-Object { $_.State -eq 'running' })

    if ($instances.Count -eq 0) {
        $region = Get-ChildEnvironmentVariable 'AWS_REGION'
        if (-not $region) { $region = Get-ChildEnvironmentVariable 'AWS_DEFAULT_REGION' }
        if (-not $region) {
            $configured = Invoke-NativeCapture $script:AwsPath @('configure', 'get', 'region') -Quiet
            if ($configured) { $region = $configured.Trim() }
        }
        Exit-WithError ('no instance found with Name tag "{0}" (region: {1})' -f $Name, $region)
    }

    if ($running.Count -eq 0) {
        Write-Stderr ('{0}: no running instance matches "{1}":' -f $Prog, $Name)
        foreach ($inst in $instances) {
            Write-Stderr ('  {0}  {1,-8}  {2}' -f $inst.Id, $inst.State, (Get-NameTag $inst))
        }
        exit 1
    }

    if ($running.Count -eq 1) {
        return [string]$running[0].Id
    }

    # Multiple matches: let the user pick one on a terminal, otherwise fail
    $n = $running.Count
    Write-Stderr ('{0}: multiple running instances match "{1}":' -f $Prog, $Name)
    for ($k = 0; $k -lt $n; $k++) {
        $inst = $running[$k]
        Write-Stderr ('  {0}) {1}  {2,-15}  {3}' -f ($k + 1), $inst.Id, $inst.Ip, (Get-NameTag $inst))
    }

    if ([Console]::IsInputRedirected -or [Console]::IsErrorRedirected) {
        Exit-WithError 'cannot pick a unique destination; specify the instance ID directly'
    }

    while ($true) {
        [Console]::Error.Write(('Select a number [1-{0}]: ' -f $n))
        $ans = [Console]::In.ReadLine()
        if ($null -eq $ans) {
            Write-Stderr ''
            exit 1
        }
        if ($ans -match '^[0-9]{1,9}$') {
            $k = [int]$ans
            if ($k -ge 1 -and $k -le $n) {
                return [string]$running[$k - 1].Id
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

# PowerShell turns an unquoted a,b into an array and -4 into a number; turn them back into strings
$argv = @(foreach ($a in $args) {
        if ($a -is [array]) { $a -join ',' } else { [string]$a }
    })

$dest = ''
$haveDest = $false
$remotePort = ''
$localPort = ''
$portFromOpt = $false
$verboseCount = 0

$i = 0
while ($i -lt $argv.Count) {
    $arg = $argv[$i]
    $i++
    if ($arg -ceq '--help' -or $arg -ceq '-h') {
        Show-Usage
        exit 0
    } elseif ($arg -ceq '--profile') {
        if ($i -ge $argv.Count) { Exit-WithError '--profile requires a value' }
        $ChildEnv['AWS_PROFILE'] = $argv[$i]
        $i++
    } elseif ($arg -clike '--profile=*') {
        $ChildEnv['AWS_PROFILE'] = $arg.Substring($arg.IndexOf('=') + 1)
    } elseif ($arg -ceq '--region') {
        if ($i -ge $argv.Count) { Exit-WithError '--region requires a value' }
        $ChildEnv['AWS_REGION'] = $argv[$i]
        $i++
    } elseif ($arg -clike '--region=*') {
        $ChildEnv['AWS_REGION'] = $arg.Substring($arg.IndexOf('=') + 1)
    } elseif ($arg -ceq '--port') {
        if ($i -ge $argv.Count) { Exit-WithError '--port requires a value' }
        $remotePort = $argv[$i]
        $portFromOpt = $true
        $i++
    } elseif ($arg -clike '--port=*') {
        $remotePort = $arg.Substring($arg.IndexOf('=') + 1)
        $portFromOpt = $true
    } elseif ($arg -ceq '--local-port') {
        if ($i -ge $argv.Count) { Exit-WithError '--local-port requires a value' }
        $localPort = $argv[$i]
        $i++
    } elseif ($arg -clike '--local-port=*') {
        $localPort = $arg.Substring($arg.IndexOf('=') + 1)
    } elseif ($arg -ceq '-v') {
        $verboseCount++
    } elseif ($arg -ceq '--') {
        break
    } elseif ($arg -clike '-*') {
        Exit-WithError ('unknown option: {0} (see {1} --help)' -f $arg, $Prog)
    } else {
        if ($haveDest) { Exit-WithError ('unexpected argument: {0}' -f $arg) }
        $dest = $arg
        $haveDest = $true
    }
}

if ($i -lt $argv.Count) {
    if ($haveDest) { Exit-WithError ('unexpected argument: {0}' -f $argv[$i]) }
    $dest = $argv[$i]
    $haveDest = $true
    $i++
    if ($i -lt $argv.Count) { Exit-WithError ('unexpected argument: {0}' -f $argv[$i]) }
}

if (-not $dest) {
    Exit-WithError ('missing instance name (see {0} --help)' -f $Prog)
}

$AwsPath = Find-Application 'aws'
if (-not $AwsPath) {
    Exit-WithError 'aws command not found; please install the AWS CLI'
}
if (-not (Find-Application 'session-manager-plugin')) {
    Exit-WithError 'session-manager-plugin not found; install it as described at https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html'
}

# ---------------------------------------------------------------------------
# Split the destination: [ssh://][user@]host[:port]
# ---------------------------------------------------------------------------
$remain = $dest
if ($remain -clike 'ssh://*') {
    $remain = $remain.Substring('ssh://'.Length)
    if ($remain.EndsWith('/')) { $remain = $remain.Substring(0, $remain.Length - 1) }
}

$sshUser = ''
$at = $remain.LastIndexOf('@')
if ($at -ge 0) {
    # Split on the last @, as ssh does
    $sshUser = $remain.Substring(0, $at)
    $remain = $remain.Substring($at + 1)
}

$target = $remain
$destPort = ''
$colon = $remain.IndexOf(':')
if ($colon -ge 0) {
    $target = $remain.Substring(0, $colon)
    $destPort = $remain.Substring($colon + 1)
}

if (-not $target) {
    Exit-WithError ('empty host name in destination: {0}' -f $dest)
}

if ($destPort) {
    if (-not (Test-Port $destPort)) {
        Exit-WithError ('invalid port in destination: {0}' -f $destPort)
    }
    if ($portFromOpt -and $remotePort -ne $destPort) {
        Exit-WithError ('remote port given both as --port ({0}) and in the target ({1})' -f $remotePort, $destPort)
    }
    $remotePort = $destPort
}

if (-not $remotePort) { $remotePort = '22' }
if (-not (Test-Port $remotePort)) {
    Exit-WithError ('invalid port: {0}' -f $remotePort)
}

if (-not $localPort) {
    if ($remotePort -eq '22') {
        $localPort = '2222'
    } else {
        $localPort = $remotePort
    }
}
if (-not (Test-Port $localPort)) {
    Exit-WithError ('invalid local port: {0}' -f $localPort)
}

if ($target -cmatch $InstanceIdPattern) {
    $instanceId = $target
} else {
    $instanceId = Resolve-Instance $target
    if ($verboseCount -gt 0) {
        Write-Stderr ('{0}: "{1}" -> {2}' -f $Prog, $target, $instanceId)
    }
}

Write-Stderr ('{0}: forwarding 127.0.0.1:{1} -> {2}:{3}' -f $Prog, $localPort, $instanceId, $remotePort)
if ($remotePort -eq '22') {
    if ($sshUser) {
        Write-Stderr ('{0}: ssh -p {1} {2}@127.0.0.1' -f $Prog, $localPort, $sshUser)
    } else {
        Write-Stderr ('{0}: ssh -p {1} 127.0.0.1' -f $Prog, $localPort)
    }
}

# AWS-StartPortForwardingSession listens on 127.0.0.1 and forwards to the instance.
$params = '{{"portNumber":["{0}"],"localPortNumber":["{1}"]}}' -f $remotePort, $localPort

Invoke-NativeAndExit $AwsPath @(
    'ssm', 'start-session',
    '--target', $instanceId,
    '--document-name', 'AWS-StartPortForwardingSession',
    '--parameters', $params)
