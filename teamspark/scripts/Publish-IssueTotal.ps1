<#
.SYNOPSIS
    Keep one "total time" comment on a GitLab issue, summing every session time comment on it.

.DESCRIPTION
    Reads every comment on the issue with `glab api`, oldest first, and sums the time shown in the
    session comments (heading `### Claude Code session time` with the three table rows), from every
    author. A session comment without the rows, such as the secondary-only form, is not counted.
    Returns without any call when no comment counted.

    The total comment starts with `### Claude Code total time`. The current user's newest total is
    edited in place while no other comment (system notes and other totals aside) came after it, and
    only when its body differs. Otherwise a new total is posted. Then every other total comment is
    deleted; a refusal (403, the comment is another author's) is ignored. Any other failed `glab`
    call throws.

.PARAMETER Url
    The issue URL.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Url
)

$ErrorActionPreference = 'Stop';

$sessionHeading = '### Claude Code session time';
$totalHeading = '### Claude Code total time';

function Format-Duration
{
    param([int]$Minutes)

    if ($Minutes -lt 60)
    {
        return "$Minutes min";
    }
    return '{0} h {1} min' -f [Math]::Floor($Minutes / 60), ($Minutes % 60);
}

# Minutes in the row `| <label> | <time> |`, or $null. $LabelPattern matches the label cell.
function Get-RowMinutes
{
    param([string[]]$Lines, [string]$LabelPattern)

    foreach ($line in $Lines)
    {
        $match = [regex]::Match($line, "^\|\s*$LabelPattern\s*\|\s*(?:(?<h>\d+) h )?(?<m>\d+) min\s*\|\s*$");
        if ($match.Success)
        {
            $hours = if ($match.Groups['h'].Success) { [int]$match.Groups['h'].Value } else { 0 };
            return $hours * 60 + [int]$match.Groups['m'].Value;
        }
    }
    return $null;
}

# Runs glab; returns exit code, stdout lines and the combined text.
function Invoke-Glab
{
    param([string[]]$Arguments)

    $output = @(& glab @Arguments 2>&1);
    $exitCode = $LASTEXITCODE;
    $stdout = @($output | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ });
    return [pscustomobject]@{
        ExitCode = $exitCode
        Stdout   = $stdout
        Text     = (@($output | ForEach-Object { [string]$_ }) -join ' ')
    };
}

function Invoke-GlabChecked
{
    param([string[]]$Arguments)

    $result = Invoke-Glab $Arguments;
    if ($result.ExitCode -ne 0)
    {
        throw "glab exited with $($result.ExitCode): $($result.Text)";
    }
    return $result;
}

function ConvertTo-Comparable
{
    param([string]$Text)

    return ($Text -replace "`r", '').TrimEnd();
}

$issue = & (Join-Path $PSScriptRoot 'Resolve-IssueUrl.ps1') -Url $Url;
if (-not $issue)
{
    throw 'not a tmsdk issue URL';
}
$endpoint = "projects/$($issue.ApiProject)/issues/$($issue.Iid)/notes";

$user = (Invoke-GlabChecked @('api', 'user')).Stdout -join "`n" | ConvertFrom-Json;
$userName = [string]$user.username;

$read = Invoke-GlabChecked @('api', '--paginate', '--output', 'ndjson', "${endpoint}?per_page=100&sort=asc&activity_filter=only_comments");
$notes = [System.Collections.Generic.List[object]]::new();
foreach ($line in $read.Stdout)
{
    if ([string]::IsNullOrWhiteSpace($line))
    {
        continue;
    }
    foreach ($note in @($line | ConvertFrom-Json -NoEnumerate | ForEach-Object { $_ }))
    {
        if (-not $note.system)
        {
            $notes.Add($note);
        }
    }
}

$sessions = 0;
$working = 0;
$reviewing = 0;
$idle = 0;
foreach ($note in $notes)
{
    $body = [string]$note.body;
    if (-not $body.StartsWith($sessionHeading))
    {
        continue;
    }
    $lines = $body -split '\r?\n';
    $w = Get-RowMinutes $lines 'Claude working';
    $r = Get-RowMinutes $lines 'Reviewing[^|]*';
    $i = Get-RowMinutes $lines 'Idle';
    if ($null -eq $w -or $null -eq $r -or $null -eq $i)
    {
        continue;
    }
    $sessions++;
    $working += $w;
    $reviewing += $r;
    $idle += $i;
}
if ($sessions -eq 0)
{
    return;
}

$newBody = @(
    $totalHeading
    ''
    $(if ($sessions -eq 1) { '1 session' } else { "$sessions sessions" })
    ''
    '| Activity       | Time   |'
    '| -------------- | ------ |'
    "| Claude working | $(Format-Duration $working) |"
    "| Reviewing      | $(Format-Duration $reviewing) |"
    "| Idle           | $(Format-Duration $idle) |"
) -join "`n";

$totals = [System.Collections.Generic.List[object]]::new();
$ownIndex = -1;
$lastOther = -1;
for ($index = 0; $index -lt $notes.Count; $index++)
{
    $note = $notes[$index];
    if (([string]$note.body).StartsWith($totalHeading))
    {
        $totals.Add($note);
        if ([string]$note.author.username -eq $userName)
        {
            $ownIndex = $index;
        }
    }
    else
    {
        $lastOther = $index;
    }
}

$keptId = $null;
if ($ownIndex -ge 0 -and $lastOther -lt $ownIndex)
{
    $own = $notes[$ownIndex];
    $keptId = [string]$own.id;
    if ((ConvertTo-Comparable $newBody) -ne (ConvertTo-Comparable ([string]$own.body)))
    {
        Invoke-GlabChecked @('api', '--method', 'PUT', "$endpoint/$keptId", '-f', "body=$newBody") | Out-Null;
    }
}
else
{
    $posted = Invoke-GlabChecked @('api', '--method', 'POST', $endpoint, '-f', "body=$newBody");
    $keptId = [string](($posted.Stdout -join "`n") | ConvertFrom-Json).id;
    if (-not $keptId)
    {
        throw 'glab returned no note id';
    }
}

foreach ($total in $totals)
{
    if ([string]$total.id -eq $keptId)
    {
        continue;
    }
    $result = Invoke-Glab @('api', '--method', 'DELETE', "$endpoint/$($total.id)");
    if ($result.ExitCode -ne 0 -and $result.Text -notmatch '\b403\b')
    {
        throw "glab exited with $($result.ExitCode): $($result.Text)";
    }
}
