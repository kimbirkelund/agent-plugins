<#
.SYNOPSIS
    Record which gitlab.com/tmsdk issues a session's work is progressing.

.DESCRIPTION
    Adds one assignment, `{from, primary, secondary}`, to the session's store file,
    `<StateRoot>/sessions/<session id>.json`, creating the file when it is missing. An
    assignment runs from its `from` until the next one's `from`; `primary: null` means the
    time from there is untracked.

    `from` is the time the work on the issue started, resolved from one of two forms:
      SessionStart  the store's `startedAt`;
      Prompt        an entry of the store's `prompts`, counted back from the last one with
                    -PromptsAgo: 0 is the current prompt, 1 the one before. A count past the
                    first prompt gives the first prompt.
    -From defaults to SessionStart when the store has no assignment and to Prompt
    otherwise; giving -PromptsAgo alone implies Prompt. A value the store does not hold
    (no `startedAt`, no prompts) is replaced by the current time.

    Every URL goes through Resolve-IssueUrl.ps1 (called as a command) and the script throws
    on one that does not resolve. Every issue is then read with `glab api` and must carry a
    label titled SPARK, in any casing. If any issue lacks it, or glab fails, the script
    throws naming those issues and writes nothing.

    Entries whose `from` is at or after the new one are removed first, which is how an
    earlier wrong call is corrected. The new entry is then added unless it has the same
    primary and secondary as the entry now last. Properties of the file the script does not
    own are kept. The file is written through a temp file and moved into place.

    The resulting current assignment is printed as JSON.

.PARAMETER SessionId
    Claude Code session ID. Sanitised to [A-Za-z0-9_-] for the file name.

.PARAMETER Primary
    Issue URL of the primary issue.

.PARAMETER Secondary
    Issue URLs of the secondary issues, as an array or one comma-separated string (all
    `pwsh -File` can pass). Ones equal to the primary are dropped.

.PARAMETER None
    Record that the work from `from` on is on no tracked issue. Exclusive with -Primary.

.PARAMETER From
    SessionStart or Prompt.

.PARAMETER PromptsAgo
    With Prompt: how many prompts back from the current one.

.PARAMETER StateRoot
    Defaults to $env:CLAUDE_PLUGIN_DATA. The script throws when neither is set.
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Primary')]
param(
    [Parameter(Mandatory)]
    [string]$SessionId,

    [Parameter(Mandatory, ParameterSetName = 'Primary')]
    [string]$Primary,

    [Parameter(ParameterSetName = 'Primary')]
    [string[]]$Secondary = @(),

    [Parameter(Mandatory, ParameterSetName = 'None')]
    [switch]$None,

    [ValidateSet('SessionStart', 'Prompt')]
    [string]$From,

    [ValidateRange(0, [int]::MaxValue)]
    [int]$PromptsAgo = 0,

    [string]$StateRoot
)

$ErrorActionPreference = 'Stop';

$timeFormat = 'yyyy-MM-ddTHH:mm:ssZ';

function ConvertTo-Utc
{
    param($Value)

    if ($Value -is [datetime])
    {
        return $Value.ToUniversalTime();
    }
    return [datetime]::Parse(
        [string]$Value,
        [cultureinfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal);
}

function ConvertTo-TimeString
{
    param($Value)

    return (ConvertTo-Utc $Value).ToString($timeFormat, [cultureinfo]::InvariantCulture);
}

if (-not $StateRoot)
{
    $StateRoot = $env:CLAUDE_PLUGIN_DATA;
}
if (-not $StateRoot)
{
    throw 'No state root: pass -StateRoot or set CLAUDE_PLUGIN_DATA.';
}

if ($PSBoundParameters.ContainsKey('PromptsAgo') -and $From -eq 'SessionStart')
{
    throw '-PromptsAgo only applies with -From Prompt.';
}

# Resolve the URLs before anything else, so a bad one fails without touching glab or disk.
$resolveScript = Join-Path $PSScriptRoot 'Resolve-IssueUrl.ps1';
function Resolve-Issue
{
    param([string]$Url)

    $issue = & $resolveScript -Url $Url;
    if (-not $issue)
    {
        throw "Not a gitlab.com/tmsdk issue URL: $Url";
    }
    return $issue;
}

$primaryUrl = $null;
$secondaryUrls = @();
$issues = @();
if (-not $None)
{
    $primaryIssue = Resolve-Issue $Primary;
    $primaryUrl = $primaryIssue.Url;
    $issues += $primaryIssue;
    $seen = @{ $primaryUrl = $true };
    # `pwsh -File ... -Secondary a,b` delivers one string "a,b", so split on commas here.
    foreach ($url in @($Secondary | ForEach-Object { $_ -split ',' } | Where-Object { $_.Trim() }))
    {
        $issue = Resolve-Issue $url;
        if ($seen.ContainsKey($issue.Url))
        {
            continue;
        }
        $seen[$issue.Url] = $true;
        $secondaryUrls += $issue.Url;
        $issues += $issue;
    }
}

# The SPARK rule: every issue must carry the label; collect all offenders, then throw once.
$problems = @();
foreach ($issue in $issues)
{
    try
    {
        $json = & glab api "projects/$($issue.ApiProject)/issues/$($issue.Iid)" 2>$null;
        if ($LASTEXITCODE -ne 0)
        {
            throw "glab exited with $LASTEXITCODE";
        }
        $labels = @((($json -join "`n") | ConvertFrom-Json).labels);
    }
    catch
    {
        $problems += "$($issue.Url) (could not read the issue: $($_.Exception.Message))";
        continue;
    }
    if (@($labels | Where-Object { "$_" -ieq 'SPARK' }).Count -eq 0)
    {
        $problems += "$($issue.Url) (no SPARK label)";
    }
}
if ($problems.Count -gt 0)
{
    throw ('Not recorded, nothing written. Issues without the SPARK label or unreadable: ' + ($problems -join '; '));
}

$safeSession = $SessionId -replace '[^A-Za-z0-9_-]', '_';
$stateFile = Join-Path (Join-Path $StateRoot 'sessions') "$safeSession.json";

$store = @{};
if (Test-Path -LiteralPath $stateFile)
{
    $store = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json -AsHashtable;
}
if (-not $store.ContainsKey('schemaVersion')) { $store['schemaVersion'] = 1; }
if (-not $store.ContainsKey('sessionId')) { $store['sessionId'] = $SessionId; }
if (-not $store.ContainsKey('hinted') -or $null -eq $store['hinted']) { $store['hinted'] = @(); }

$assignments = @();
if ($store.ContainsKey('assignments') -and $store['assignments'])
{
    $assignments = @($store['assignments']);
}

if (-not $From)
{
    $From = if ($assignments.Count -eq 0 -and -not $PSBoundParameters.ContainsKey('PromptsAgo')) { 'SessionStart' } else { 'Prompt' };
}

$now = [datetime]::UtcNow;
$fromTime = $now;
if ($From -eq 'SessionStart')
{
    if ($store['startedAt'])
    {
        $fromTime = ConvertTo-Utc $store['startedAt'];
    }
}
else
{
    $prompts = @();
    if ($store['prompts'])
    {
        $prompts = @($store['prompts']);
    }
    if ($prompts.Count -gt 0)
    {
        $index = [Math]::Max(0, $prompts.Count - 1 - $PromptsAgo);
        $fromTime = ConvertTo-Utc $prompts[$index];
    }
}
$fromString = $fromTime.ToString($timeFormat, [cultureinfo]::InvariantCulture);

# Normalise the stored times, then drop every entry at or after the new one.
$kept = @();
foreach ($entry in $assignments)
{
    $entry['from'] = ConvertTo-TimeString $entry['from'];
    if ((ConvertTo-Utc $entry['from']) -lt (ConvertTo-Utc $fromString))
    {
        $kept += $entry;
    }
}

function Get-Key
{
    param($PrimaryValue, $SecondaryValue)

    return ("$PrimaryValue|" + ((@($SecondaryValue) | Sort-Object) -join '|'));
}

$newKey = Get-Key $primaryUrl $secondaryUrls;
$last = if ($kept.Count -gt 0) { $kept[-1] } else { $null };
if (-not $last -or (Get-Key $last['primary'] $last['secondary']) -ne $newKey)
{
    $kept += [ordered]@{
        from      = $fromString
        primary   = $primaryUrl
        secondary = @($secondaryUrls)
    };
}
$store['assignments'] = @($kept);

foreach ($name in 'startedAt')
{
    if ($store.ContainsKey($name) -and $store[$name])
    {
        $store[$name] = ConvertTo-TimeString $store[$name];
    }
}
if ($store['prompts'])
{
    $store['prompts'] = @($store['prompts'] | ForEach-Object { ConvertTo-TimeString $_ });
}

if ($PSCmdlet.ShouldProcess($stateFile, 'Record the tracked issue assignment'))
{
    New-Item -ItemType Directory -Force -Path (Split-Path $stateFile) | Out-Null;
    $tempFile = "$stateFile.$PID.tmp";
    try
    {
        Set-Content -LiteralPath $tempFile -Value ($store | ConvertTo-Json -Depth 10);
        Move-Item -LiteralPath $tempFile -Destination $stateFile -Force;
    }
    finally
    {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue;
    }
}

$current = $kept[-1];
[ordered]@{
    from      = $current['from']
    primary   = $current['primary']
    secondary = @($current['secondary'])
} | ConvertTo-Json -Depth 5;
