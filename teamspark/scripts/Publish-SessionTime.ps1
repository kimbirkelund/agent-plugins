<#
.SYNOPSIS
    Stop hook: post the session's time to the tracked GitLab issues, one comment per issue.

.DESCRIPTION
    Reads session_id, transcript_path and cwd from the hook payload (cwd falls back to the
    store's), runs Find-SessionIssue.ps1 once per pass so a session the model recorded nothing for
    can still get an issue, measures the session with
    Measure-SessionTime.ps1 and writes one comment per issue: the time breakdown on every issue
    that was primary at any time, a pointer to the primary issues on an issue that was only ever
    secondary. A comment is created with `glab api` on first sight and edited in place by its
    stored note ID when its body changes; an unchanged body makes no call. Note IDs and body
    hashes live in `<StateRoot>/sessions/<session id>.notes.json`.

    After an issue's comment was created or edited, Publish-IssueTotal.ps1 brings the issue's total
    comment, the sum of every session comment on it, up to date. A failing total is logged as
    `<session id> <url> total: <message>`, keeps the stored note and does not stop the other issues;
    it is not retried until the session comment next changes.

    One run per session at a time: `<session id>.publish.lock`, created exclusively, makes a run
    exit when it is younger than two minutes; an older one is taken over. A run that finds a fresh lock first
    leaves `<session id>.publish.pending`; the lock holder repeats its pass while that file appears.

    The lock is taken before the check for a primary issue, because discovery runs inside it, and
    is released again when the session has none.

    The hook fails open. A missing state root, store or transcript, a session with no primary, a
    malformed payload and every error exit 0; errors append one line to `<StateRoot>/publish.log`.
    One failing issue does not stop the others.

.PARAMETER InputJson
    Hook payload as a JSON string. Read from stdin when omitted.

.PARAMETER StateRoot
    Directory holding sessions/ and publish.log. Defaults to $env:CLAUDE_PLUGIN_DATA.
#>
[CmdletBinding()]
param(
    [string]$InputJson,
    [string]$StateRoot
)

$ErrorActionPreference = 'Stop';

$lockMaxAge = [timespan]::FromMinutes(2);
$sessionId = '';

function Write-PublishLog
{
    param([string]$Message)

    try
    {
        $line = '{0} {1}' -f [DateTime]::UtcNow.ToString('o'), ($Message -replace '\s+', ' ');
        Add-Content -LiteralPath (Join-Path $StateRoot 'publish.log') -Value $line;
    }
    catch
    {
        # Logging must never fail the hook.
    }
}

function Format-Duration
{
    param([double]$Seconds)

    $minutes = [int][Math]::Round($Seconds / 60, [MidpointRounding]::AwayFromZero);
    if ($minutes -lt 60)
    {
        return "$minutes min";
    }
    return '{0} h {1} min' -f [Math]::Floor($minutes / 60), ($minutes % 60);
}

function Get-Sha256
{
    param([string]$Text)

    $bytes = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text));
    return [Convert]::ToHexString($bytes).ToLowerInvariant();
}

function Add-Unique
{
    param([System.Collections.Generic.List[string]]$List, $Value)

    if ($Value -and -not $List.Contains([string]$Value))
    {
        $List.Add([string]$Value);
    }
}

function Get-Assignments
{
    return @(@(& (Join-Path $PSScriptRoot 'Get-SessionAssignment.ps1') -StorePath $storePath) | Where-Object { $null -ne $_ });
}

# One measure-and-publish pass. Everything it needs is re-read, so a repeat pass sees fresh data.
function Publish-Pass
{
    # Keep the lock young, so a long multi-pass run is not taken over while it writes.
    (Get-Item -LiteralPath $lockPath -Force).LastWriteTimeUtc = [DateTime]::UtcNow;
    try
    {
        & (Join-Path $PSScriptRoot 'Find-SessionIssue.ps1') -StorePath $storePath -TranscriptPath $transcript -Cwd $cwd -LogPath (Join-Path $StateRoot 'publish.log') | Out-Null;
    }
    catch
    {
        Write-PublishLog "$sessionId discovery: $($_.Exception.Message)";
    }
    # Discovery can take a while (glab); keep the lock young for the rest of the pass.
    (Get-Item -LiteralPath $lockPath -Force).LastWriteTimeUtc = [DateTime]::UtcNow;
    $assignments = @(Get-Assignments);
    if (@($assignments | Where-Object { $_['primary'] }).Count -eq 0)
    {
        return;
    }
    $result = & (Join-Path $PSScriptRoot 'Measure-SessionTime.ps1') -TranscriptPath $transcript -StorePath $storePath;
    $started = [DateTimeOffset]::MinValue;
    if (-not $result.startedAt -or -not [DateTimeOffset]::TryParse([string]$result.startedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$started))
    {
        return;
    }
    $startedDate = $started.UtcDateTime.ToString('yyyy-MM-dd');
    $threshold = '{0:0.##}' -f $result.idleThresholdMinutes;

    # Who was primary for whom: secondaries of the assignments an issue led, primaries of
    # the assignments an issue was a secondary in.
    $alsoProgressed = @{};
    $trackedOn = @{};
    $primaryUrls = [System.Collections.Generic.List[string]]::new();
    foreach ($assignment in $assignments)
    {
        $primary = $assignment['primary'];
        if (-not $primary)
        {
            continue;
        }
        Add-Unique $primaryUrls $primary;
        foreach ($secondary in @($assignment['secondary']))
        {
            if (-not $secondary -or $secondary -eq $primary)
            {
                continue;
            }
            if (-not $alsoProgressed.ContainsKey($primary)) { $alsoProgressed[$primary] = [System.Collections.Generic.List[string]]::new(); }
            if (-not $trackedOn.ContainsKey($secondary)) { $trackedOn[$secondary] = [System.Collections.Generic.List[string]]::new(); }
            Add-Unique $alsoProgressed[$primary] $secondary;
            Add-Unique $trackedOn[$secondary] $primary;
        }
    }

    # url -> body, primary form first, then secondary-only issues.
    $bodies = [ordered]@{};
    foreach ($issue in @($result.issues))
    {
        $body = @(
            '### Claude Code session time'
            ''
            "Session ``$sessionId``, started $startedDate"
            ''
            '| Activity | Time |'
            '| --- | --- |'
            "| Claude working | $(Format-Duration $issue.workingSeconds) |"
            "| Reviewing (gaps up to $threshold min) | $(Format-Duration $issue.reviewingSeconds) |"
            "| Idle | $(Format-Duration $issue.idleSeconds) |"
        ) -join "`n";
        if ($alsoProgressed.ContainsKey($issue.url))
        {
            $body += "`n`nAlso progressed: $($alsoProgressed[$issue.url] -join ', ')";
        }
        $bodies[[string]$issue.url] = $body;
    }
    foreach ($url in $trackedOn.Keys)
    {
        if (-not $bodies.Contains($url) -and -not $primaryUrls.Contains($url))
        {
            $bodies[$url] = "### Claude Code session time`n`nSession ``$sessionId`` also progressed this issue. Its time is tracked on $($trackedOn[$url] -join ', ').";
        }
    }

    $notesPath = Join-Path $sessionsDir "$safeSession.notes.json";
    $notes = @{};
    if (Test-Path -LiteralPath $notesPath -PathType Leaf)
    {
        $notes = Get-Content -LiteralPath $notesPath -Raw | ConvertFrom-Json -AsHashtable;
    }

    foreach ($url in $bodies.Keys)
    {
        try
        {
            $body = $bodies[$url];
            $hash = Get-Sha256 $body;
            $entry = $notes[$url];
            if ($entry -and $entry['bodyHash'] -eq $hash)
            {
                continue;
            }
            $issue = & (Join-Path $PSScriptRoot 'Resolve-IssueUrl.ps1') -Url $url;
            if (-not $issue)
            {
                throw 'not a tmsdk issue URL';
            }
            $endpoint = "projects/$($issue.ApiProject)/issues/$($issue.Iid)/notes";
            $noteId = $null;
            if ($entry)
            {
                $output = & glab api --method PUT "$endpoint/$($entry['noteId'])" -f "body=$body" 2>&1;
                if ($LASTEXITCODE -eq 0)
                {
                    $noteId = $entry['noteId'];
                }
                elseif (($output -join ' ') -match '\b404\b')
                {
                    # The comment was deleted on GitLab: forget it and post a new one.
                    $notes.Remove($url);
                    $entry = $null;
                }
            }
            if (-not $entry)
            {
                $output = & glab api --method POST $endpoint -f "body=$body" 2>&1;
            }
            if ($LASTEXITCODE -ne 0)
            {
                throw "glab exited with $LASTEXITCODE`: $($output -join ' ')";
            }
            if (-not $entry)
            {
                $stdout = @($output | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] });
                $noteId = (($stdout -join "`n") | ConvertFrom-Json).id;
                if (-not $noteId)
                {
                    throw 'glab returned no note id';
                }
            }
            $notes[$url] = @{ noteId = $noteId; bodyHash = $hash };
            $tempPath = "$notesPath.$PID.tmp";
            try
            {
                Set-Content -LiteralPath $tempPath -Value ($notes | ConvertTo-Json -Compress);
                Move-Item -LiteralPath $tempPath -Destination $notesPath -Force;
            }
            finally
            {
                Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue;
            }
            # The session comment is stored; a failing total must neither undo that nor stop the other issues.
            try
            {
                & (Join-Path $PSScriptRoot 'Publish-IssueTotal.ps1') -Url $url | Out-Null;
            }
            catch
            {
                Write-PublishLog "$sessionId ${url} total: $($_.Exception.Message)";
            }
        }
        catch
        {
            Write-PublishLog "$sessionId ${url}: $($_.Exception.Message)";
        }
    }
}


try
{
    if (-not $PSBoundParameters.ContainsKey('InputJson'))
    {
        $InputJson = [Console]::In.ReadToEnd();
    }
    if ([string]::IsNullOrWhiteSpace($InputJson))
    {
        exit 0;
    }
    $payload = $InputJson | ConvertFrom-Json;
    $sessionId = [string]$payload.session_id;
    $transcript = [string]$payload.transcript_path;
    if (-not $sessionId -or -not $transcript)
    {
        exit 0;
    }

    if (-not $StateRoot)
    {
        $StateRoot = $env:CLAUDE_PLUGIN_DATA;
    }
    if (-not $StateRoot -or -not (Test-Path -LiteralPath $StateRoot -PathType Container))
    {
        exit 0;
    }
    $safeSession = $sessionId -replace '[^A-Za-z0-9_-]', '_';
    $sessionsDir = Join-Path $StateRoot 'sessions';
    $storePath = Join-Path $sessionsDir "$safeSession.json";
    if (-not (Test-Path -LiteralPath $storePath -PathType Leaf) -or -not (Test-Path -LiteralPath $transcript -PathType Leaf))
    {
        exit 0;
    }
    $cwdProperty = $payload.PSObject.Properties['cwd'];
    $cwd = if ($cwdProperty) { [string]$cwdProperty.Value } else { '' };
    if (-not $cwd)
    {
        try
        {
            $storeData = Get-Content -LiteralPath $storePath -Raw | ConvertFrom-Json -AsHashtable;
            $cwd = [string]$storeData['cwd'];
        }
        catch
        {
            $cwd = '';
        }
    }

    $lockPath = Join-Path $sessionsDir "$safeSession.publish.lock";
    $pendingPath = Join-Path $sessionsDir "$safeSession.publish.pending";
    $locked = $false;
    for ($attempt = 0; $attempt -lt 3 -and -not $locked; $attempt++)
    {
        try
        {
            [IO.File]::Open($lockPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None).Dispose();
            $locked = $true;
        }
        catch [IO.IOException]
        {
            $lockItem = Get-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue;
            if (-not $lockItem)
            {
                # The holder released it between our attempt and the check: try again.
                continue;
            }
            if (([DateTime]::UtcNow - $lockItem.LastWriteTimeUtc) -lt $lockMaxAge)
            {
                # Leave a note for the holder: this run's data may be newer than its pass.
                Set-Content -LiteralPath $pendingPath -Value '';
                exit 0;
            }
            Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue;
        }
    }
    if (-not $locked)
    {
        exit 0;
    }

    try
    {
        Publish-Pass;
        # A run that found the lock fresh left a note; its data may be newer than the pass.
        # A run arriving after this check and before the lock is released is lost; accepted,
        # the next Stop covers it.
        for ($repeat = 0; $repeat -lt 5 -and (Test-Path -LiteralPath $pendingPath); $repeat++)
        {
            Remove-Item -LiteralPath $pendingPath -Force -ErrorAction SilentlyContinue;
            Publish-Pass;
        }
    }
    finally
    {
        if ($locked)
        {
            Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue;
        }
    }
}
catch
{
    if ($StateRoot -and (Test-Path -LiteralPath $StateRoot -PathType Container))
    {
        Write-PublishLog "$sessionId`: $($_.Exception.Message)";
    }
}
exit 0;
