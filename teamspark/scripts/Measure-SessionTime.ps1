<#
.SYNOPSIS
    Measure how the wall-clock time of a Claude Code session was spent, per tracked issue.

.DESCRIPTION
    Reads the session transcript (one JSON object per line; lines that are not JSON and
    entries without a `timestamp` are skipped) and the session store written by
    Set-TrackedIssue.ps1, and returns one object:
      sessionId, startedAt (timestamp of the first human prompt), idleThresholdMinutes,
      issues (url, workingSeconds, reviewingSeconds, idleSeconds, for every issue that was
      primary, in first-seen order) and untrackedSeconds.

    A human prompt is a `user` entry whose `origin.kind` is `human` and that is not `isMeta`.
    Each prompt starts a turn that runs to the last `end_turn` assistant entry before the next
    prompt. Without one (an interrupt, or a final turn still running) it ends at the last
    timestamped entry before the next prompt. The turn is Claude working. The gap from the
    turn end to the next prompt is reviewing when it is at most the idle threshold, else idle
    in full. The gap after the final turn is not counted.

    A turn and the gap after it are credited whole to the primary issue of the last assignment
    whose `from` is at or before the turn's end, never split. A turn that ends before the
    first `from`, or under `primary: null`, counts as untracked, working time and gap alike.

.PARAMETER TranscriptPath
    The session transcript. The script throws when it is missing.

.PARAMETER StorePath
    The session store. The script throws when it is missing or has no assignment.

.PARAMETER IdleThresholdMinutes
    Longest gap that still counts as reviewing. Default 5.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$TranscriptPath,

    [Parameter(Mandatory)]
    [string]$StorePath,

    [ValidateRange(0, [int]::MaxValue)]
    [double]$IdleThresholdMinutes = 5
)

$ErrorActionPreference = 'Stop';

if (-not (Test-Path -LiteralPath $TranscriptPath -PathType Leaf))
{
    throw "Transcript not found: $TranscriptPath";
}
if (-not (Test-Path -LiteralPath $StorePath -PathType Leaf))
{
    throw "Store not found: $StorePath";
}

function ConvertTo-Instant
{
    param($Value)
    if ($Value -is [datetime])
    {
        return [DateTimeOffset]::new($Value.ToUniversalTime());
    }
    $parsed = [DateTimeOffset]::MinValue;
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal;
    if ($Value -is [string] -and [DateTimeOffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed))
    {
        return $parsed;
    }
    return $null;
}

$store = Get-Content -LiteralPath $StorePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String;
$assignments = @();
if ($store -is [hashtable] -and $store.ContainsKey('assignments') -and $store['assignments'])
{
    $assignments = @(@($store['assignments']) | Where-Object { $null -ne $_ } | ForEach-Object {
            [pscustomobject]@{
                From    = ConvertTo-Instant $_['from']
                Primary = $_['primary']
            }
        } | Where-Object { $null -ne $_.From } | Sort-Object From);
}
if ($assignments.Count -eq 0)
{
    throw "Store has no assignment: $StorePath";
}

# Timestamped entries in file order.
$entries = [System.Collections.Generic.List[object]]::new();
foreach ($line in [IO.File]::ReadLines($TranscriptPath))
{
    if ([string]::IsNullOrWhiteSpace($line)) { continue; }
    try
    {
        $entry = $line | ConvertFrom-Json -AsHashtable -DateKind String;
    }
    catch
    {
        continue;
    }
    if ($entry -isnot [hashtable] -or -not $entry.ContainsKey('timestamp')) { continue; }
    $at = ConvertTo-Instant $entry['timestamp'];
    if ($null -eq $at) { continue; }

    $isPrompt = $false;
    $isEndTurn = $false;
    $type = $entry['type'];
    if ($type -eq 'user')
    {
        $origin = $entry['origin'];
        $isPrompt = $origin -is [hashtable] -and $origin['kind'] -eq 'human' -and $entry['isMeta'] -ne $true;
    }
    elseif ($type -eq 'assistant')
    {
        $message = $entry['message'];
        $isEndTurn = $message -is [hashtable] -and $message['stop_reason'] -eq 'end_turn';
    }
    $entries.Add([pscustomobject]@{ At = $at; Raw = $entry['timestamp']; IsPrompt = $isPrompt; IsEndTurn = $isEndTurn });
}

$promptIndexes = @(for ($i = 0; $i -lt $entries.Count; $i++) { if ($entries[$i].IsPrompt) { $i } });

$issues = [ordered]@{};
foreach ($assignment in $assignments)
{
    if ($assignment.Primary -and -not $issues.Contains($assignment.Primary))
    {
        $issues[$assignment.Primary] = [pscustomobject]@{ url = $assignment.Primary; workingSeconds = 0.0; reviewingSeconds = 0.0; idleSeconds = 0.0 };
    }
}
$untracked = 0.0;
$threshold = [timespan]::FromMinutes($IdleThresholdMinutes);

for ($p = 0; $p -lt $promptIndexes.Count; $p++)
{
    $startIndex = $promptIndexes[$p];
    $hasNext = $p + 1 -lt $promptIndexes.Count;
    $stopIndex = if ($hasNext) { $promptIndexes[$p + 1] - 1 } else { $entries.Count - 1 };

    $endAt = $null;
    for ($i = $stopIndex; $i -ge $startIndex; $i--)
    {
        if ($entries[$i].IsEndTurn) { $endAt = $entries[$i].At; break; }
    }
    if ($null -eq $endAt)
    {
        $endAt = $entries[$stopIndex].At;
    }

    $start = $entries[$startIndex].At;
    $working = [math]::Max(0.0, ($endAt - $start).TotalSeconds);
    $gap = 0.0;
    $gapIsReviewing = $false;
    if ($hasNext)
    {
        $span = $entries[$promptIndexes[$p + 1]].At - $endAt;
        $gap = [math]::Max(0.0, $span.TotalSeconds);
        $gapIsReviewing = $span -le $threshold;
    }

    $owner = $null;
    foreach ($assignment in $assignments)
    {
        if ($assignment.From -le $endAt) { $owner = $assignment; }
    }
    if ($null -eq $owner -or -not $owner.Primary)
    {
        $untracked += $working + $gap;
        continue;
    }

    $target = $issues[$owner.Primary];
    $target.workingSeconds += $working;
    if ($gapIsReviewing) { $target.reviewingSeconds += $gap; } else { $target.idleSeconds += $gap; }
}

foreach ($issue in $issues.Values)
{
    $issue.workingSeconds = [math]::Round($issue.workingSeconds, 3);
    $issue.reviewingSeconds = [math]::Round($issue.reviewingSeconds, 3);
    $issue.idleSeconds = [math]::Round($issue.idleSeconds, 3);
}

$sessionId = if ($store.ContainsKey('sessionId') -and $store['sessionId']) { $store['sessionId'] } else { [IO.Path]::GetFileNameWithoutExtension($StorePath) };

[pscustomobject]@{
    sessionId            = $sessionId
    startedAt            = if ($promptIndexes.Count -gt 0) { $entries[$promptIndexes[0]].Raw } else { $null }
    idleThresholdMinutes = $IdleThresholdMinutes
    issues               = @($issues.Values)
    untrackedSeconds     = [math]::Round($untracked, 3)
}
