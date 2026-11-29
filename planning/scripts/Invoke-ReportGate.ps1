<#
.SYNOPSIS
    TeammateIdle hook: make an agent-teams teammate whose name ends in -mte deliver its
    report before it idles.

.DESCRIPTION
    Teammates named <something>-mte must report to the lead by SendMessage every turn. A
    teammate that ends its turn in prose reaches nobody, so this hook is the enforcement.
    Only a payload whose teammate_name ends in `-mte` (exact casing) is gated; every other
    teammate idles untouched, with no transcript read and no state written. The hook runs
    when a gated teammate is about to go idle and reads the teammate's own transcript. The
    payload's transcript_path is the lead session's, so the teammate's is derived from it:
    <dir of transcript_path>/<session_id>/subagents/agent-<agent_id>.jsonl. The first
    parsed entry's agentId must equal agent_id, otherwise the file is not trusted. If no
    SendMessage was made since the teammate's last assignment, the hook writes a reminder
    to stderr and exits 2, which keeps the teammate working. The reminder says that only
    SendMessage reaches the lead (named by the teammate_id attribute of the latest
    assignment's tag, else "the lead"), and tells the teammate to send its full reply now.
    It names no report shape. When the latest assignment that has one, else the spawn
    prompt (the first user entry), holds a line starting with `REPORT-FORMAT:`, that line
    and everything after it, without a closing </teammate-message> tag, is appended
    verbatim; a section over 4000 characters is left out.

    An assignment is a user entry whose text starts with `<teammate-message`, optionally
    after `Another Claude session sent a message:`, other than one that is this hook's own
    feedback. Tool results never count. When the transcript holds no assignment, the first
    line (the spawn prompt) is the assignment. A report is an assistant entry after the
    last assignment with a SendMessage tool_use block. The recipient is not checked: a
    question to the lead is also a legitimate end of turn.

    Pushbacks are capped at two per teammate per session. The counter lives in
    <StateRoot>/report-gate/<session_id>.json under the key
    `<session_id>:<agent_id>`. A found report deletes the key. When the cap
    is reached the value becomes -1, one line is written to stdout, and the script exits 0;
    a -1 key exits 0 silently from then on. The key is never deleted on give-up, otherwise
    the next idle would start the count over.

    The hook fails open: missing or unparsable input, a payload without session_id or
    agent_id, a missing, empty or non-`-mte` teammate_name, a missing or oversized derived
    transcript, an agentId mismatch, a bad transcript line and any state-file error all
    exit 0.

.PARAMETER InputJson
    Hook payload as a JSON string. Read from stdin when omitted.

.PARAMETER StateRoot
    Directory under which report-gate/ is kept. Defaults to $env:CLAUDE_PLUGIN_DATA, then
    the system temp directory.

.PARAMETER FlushDelayMs
    Wait before reading the transcript, so the last entries have reached disk. Defaults
    to 750.

.OUTPUTS
    Nothing on stdout, except one line when the pushback cap is reached. Exit 2 with the
    reminder on stderr when the teammate should keep working.
#>
[CmdletBinding()]
param(
    [string] $InputJson,
    [string] $StateRoot,
    [int]    $FlushDelayMs = 750
)

$ErrorActionPreference = 'Stop'

$feedbackPrefix = 'Only SendMessage reaches'
$maxSectionChars = 4000
$maxPushbacks = 2
$maxBytes = 5MB

# Everything from a line starting with REPORT-FORMAT: to the end of the text, without a
# closing teammate-message tag. Returns $null when there is none.
function Get-FormatSection
{
    param([string] $Body)

    $match = [regex]::Match($Body, '(?m)^REPORT-FORMAT:')
    if (-not $match.Success)
    {
        return $null
    }
    return ($Body.Substring($match.Index) -replace '\s*</teammate-message>\s*$', '').TrimEnd()
}

function Get-EntryText
{
    param($Entry)

    $content = $Entry.message.content
    if ($content -is [string])
    {
        return $content
    }
    $texts = foreach ($block in @($content))
    {
        if ($block.type -eq 'text')
        {
            $block.text
        }
    }
    return ($texts -join "`n")
}

try
{
    if (-not $PSBoundParameters.ContainsKey('InputJson'))
    {
        $InputJson = [Console]::In.ReadToEnd()
    }
    if ([string]::IsNullOrWhiteSpace($InputJson))
    {
        exit 0
    }
    $payload = $InputJson | ConvertFrom-Json

    # Without both halves of the key, state would be shared across sessions or teammates.
    $sessionId = [string] $payload.session_id
    $agentId = [string] $payload.agent_id
    if (-not $sessionId -or -not $agentId)
    {
        exit 0
    }
    $key = "${sessionId}:$agentId"

    # Only teammates named <something>-mte are gated; the match is case-sensitive.
    $teammateName = [string] $payload.teammate_name
    if (-not $teammateName.EndsWith('-mte', [StringComparison]::Ordinal))
    {
        exit 0
    }

    # transcript_path is the lead's; the teammate's transcript lives beside it.
    $leadTranscript = [string] $payload.transcript_path
    if (-not $leadTranscript)
    {
        exit 0
    }
    $transcript = Join-Path (Split-Path $leadTranscript) $sessionId 'subagents' "agent-$agentId.jsonl"
    if (-not (Test-Path -LiteralPath $transcript -PathType Leaf))
    {
        exit 0
    }

    if ($FlushDelayMs -gt 0)
    {
        Start-Sleep -Milliseconds $FlushDelayMs
    }

    if ((Get-Item -LiteralPath $transcript).Length -gt $maxBytes)
    {
        exit 0
    }

    $lines = @(Get-Content -LiteralPath $transcript)
    $lastAssignment = 0
    $entries = for ($i = 0; $i -lt $lines.Count; $i++)
    {
        try
        {
            $entry = $lines[$i] | ConvertFrom-Json
        }
        catch
        {
            continue
        }
        # A blank line parses to $null without throwing.
        if ($null -eq $entry)
        {
            continue
        }
        [pscustomobject]@{ Index = $i; Entry = $entry }
    }

    if ($entries -and [string] @($entries)[0].Entry.agentId -ne $agentId)
    {
        exit 0
    }

    $lead = 'the lead'
    $assignmentSection = $null
    $spawnSection = $null
    $seenUser = $false
    foreach ($item in $entries)
    {
        if ($item.Entry.type -ne 'user')
        {
            continue
        }
        $text = (Get-EntryText $item.Entry).TrimStart()
        $body = ($text -replace '^(?:Another Claude session sent a message:\s*)?<teammate-message(?:\s+[\w-]+="[^"]*")*\s*>', '').TrimStart()
        $isTagged = $text -match '^(?:Another Claude session sent a message:\s*)?<teammate-message'
        $isFeedback = $isTagged -and $body.StartsWith($feedbackPrefix)
        if (-not $seenUser)
        {
            $seenUser = $true
            if (-not $isFeedback)
            {
                $spawnSection = Get-FormatSection $body
            }
        }
        if ($isTagged -and -not $isFeedback)
        {
            $lastAssignment = $item.Index
            $lead = 'the lead'
            if ($text -match '^(?:Another Claude session sent a message:\s*)?<teammate-message(?:\s+[\w-]+="[^"]*")*?\s+teammate_id="([^"]+)"')
            {
                $lead = $Matches[1]
            }
            $section = Get-FormatSection $body
            if ($null -ne $section)
            {
                $assignmentSection = $section
            }
        }
    }
    $formatSection = if ($null -ne $assignmentSection) { $assignmentSection } else { $spawnSection }
    $feedback = "$feedbackPrefix ${lead}. Nothing you wrote since your last assignment was delivered. Send your full reply to $lead by SendMessage now, in the reply format your assignment asked for. Send the content itself, not a summary of it and not a pointer to it. Then go idle."
    if ($formatSection -and $formatSection.Length -le $maxSectionChars)
    {
        $feedback += "`nThe reply format your assignment asked for:`n$formatSection"
    }

    $reported = $false
    foreach ($item in $entries)
    {
        if ($item.Index -le $lastAssignment -or $item.Entry.type -ne 'assistant')
        {
            continue
        }
        foreach ($block in @($item.Entry.message.content))
        {
            if ($block.type -eq 'tool_use' -and $block.name -eq 'SendMessage')
            {
                $reported = $true
            }
        }
    }

    if (-not $StateRoot)
    {
        $StateRoot = if ($env:CLAUDE_PLUGIN_DATA) { $env:CLAUDE_PLUGIN_DATA } else { [IO.Path]::GetTempPath() }
    }
    $safeSession = $sessionId -replace '[^\w.-]', '_'
    $stateFile = Join-Path $StateRoot 'report-gate' "$safeSession.json"

    $state = @{}
    if (Test-Path -LiteralPath $stateFile)
    {
        $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json -AsHashtable
    }

    $count = if ($state.ContainsKey($key)) { [int] $state[$key] } else { 0 }
    if ($count -lt 0)
    {
        exit 0
    }

    $pushback = $false
    if ($reported)
    {
        if (-not $state.ContainsKey($key))
        {
            exit 0
        }
        $state.Remove($key)
    }
    elseif ($count -ge $maxPushbacks)
    {
        $state[$key] = -1
        Write-Output "ReportGateHook: $key idled without a delivered report"
    }
    else
    {
        $state[$key] = $count + 1
        $pushback = $true
    }

    New-Item -ItemType Directory -Force -Path (Split-Path $stateFile) | Out-Null
    $tempFile = "$stateFile.$PID.tmp"
    try
    {
        Set-Content -LiteralPath $tempFile -Value ($state | ConvertTo-Json -Compress)
        Move-Item -LiteralPath $tempFile -Destination $stateFile -Force
    }
    finally
    {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
    }

    if ($pushback)
    {
        [Console]::Error.WriteLine($feedback)
        exit 2
    }
    exit 0
}
catch
{
    exit 0
}
