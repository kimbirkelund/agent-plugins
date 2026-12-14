<#
.SYNOPSIS
    Create a GitLab draft note that replies to one discussion of the checked-out
    branch's merge request, optionally resolving the discussion when the draft is
    published.

.DESCRIPTION
    The tracker and its CLI come from Get-IssueContext.ps1, called as a command. The
    script throws when the tracker is not `gitlab` or the CLI is not on PATH.

    The merge request is the one `glab mr view --output json` reports for the checked-out
    branch; its `project_id` and `iid` address the write. The script throws when there is
    no merge request.

    The write is
    `glab api --method POST projects/<project_id>/merge_requests/<iid>/draft_notes -f note=<Body> -f in_reply_to_discussion_id=<DiscussionId>`,
    plus `-F resolve_discussion=true` with -Resolve. A draft note is visible to its author
    alone until the author publishes the review, so this is not a post. When the call
    fails and -Resolve was given, the call is made once more without `resolve_discussion`,
    since a server may refuse to resolve a discussion the draft cannot resolve.

    A failed forge call is reported in the output, not thrown.

.PARAMETER DiscussionId
    Id of the discussion to reply to (the `DiscussionId` of a Watch-PlanRequest comment).

.PARAMETER Body
    Text of the reply.

.PARAMETER Resolve
    Ask for the discussion to be resolved when the draft is published.

.OUTPUTS
    One JSON object: Created (bool), DraftNoteId (the response's `id`, or null), Resolve
    (bool: whether the created draft carries `resolve_discussion`), Error (the CLI's
    error text when Created is false, or the first call's error text when the fallback
    was used, else null).

    With -WhatIf nothing is written, and the object has Created false and Error null. PowerShell
    prints its own `What if:` line first, so the JSON object is the last line of stdout.

    When -Resolve was given and both calls fail, Error is `<first error>; retry without
    resolve: <second error>`.

.EXAMPLE
    pwsh -File New-PlanDraftReply.ps1 -DiscussionId 3f2a -Body 'Fixed in the next commit.' -Resolve
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$DiscussionId,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Body,

    [switch]$Resolve
)

$ErrorActionPreference = 'Stop';
$PSNativeCommandUseErrorActionPreference = $false;
Set-StrictMode -Version Latest;

$issueContext = & (Join-Path $PSScriptRoot 'Get-IssueContext.ps1') | ConvertFrom-Json;

if ($issueContext.Tracker -ne 'gitlab')
{
    throw "Cannot draft a reply: the issue tracker of '$($issueContext.RepoRoot)' is '$($issueContext.Tracker)', not gitlab.";
}
if (-not $issueContext.CliAvailable)
{
    throw "Cannot draft a reply: the gitlab CLI '$($issueContext.Cli)' is not on PATH.";
}

$cli = $issueContext.Cli;

function Invoke-Cli([string[]]$Arguments)
{
    $output = & $cli @Arguments 2>&1;
    $exitCode = $LASTEXITCODE;
    $stdout = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n";
    $stderr = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n";

    return [pscustomobject]@{
        ExitCode = $exitCode
        Stdout   = $stdout
        Stderr   = $stderr
    };
}

function Get-ErrorText($Result)
{
    $text = if ($Result.Stderr) { $Result.Stderr } else { $Result.Stdout }
    if (-not $text) { $text = "$cli exited with code $($Result.ExitCode)" }

    return $text.Trim();
}

$view = Invoke-Cli @('mr', 'view', '--output', 'json');
if ($view.ExitCode -ne 0)
{
    throw "No merge request for the checked-out branch: $(Get-ErrorText $view)";
}
try
{
    $mr = $view.Stdout | ConvertFrom-Json;
    $projectId = $mr.project_id;
    $iid = $mr.iid;
}
catch
{
    throw "No merge request for the checked-out branch: '$cli mr view' printed something that is not JSON.";
}
if (-not $projectId -or -not $iid)
{
    throw "No merge request for the checked-out branch: '$cli mr view' reported no project_id or iid.";
}

function Write-Result([bool]$Created, $DraftNoteId, [bool]$WithResolve, $ErrorText)
{
    [pscustomobject][ordered]@{
        Created     = $Created
        DraftNoteId = $DraftNoteId
        Resolve     = $WithResolve
        Error       = $ErrorText
    } | ConvertTo-Json -Compress;
}

if (-not $PSCmdlet.ShouldProcess("discussion $DiscussionId of merge request !$iid", 'create draft reply'))
{
    Write-Result $false $null $false $null;
    return;
}

$endpoint = "projects/$projectId/merge_requests/$iid/draft_notes";
$arguments = @('api', '--method', 'POST', $endpoint, '-f', "note=$Body", '-f', "in_reply_to_discussion_id=$DiscussionId");

$withResolve = [bool]$Resolve;
$firstError = $null;
$result = Invoke-Cli ($arguments + $(if ($Resolve) { @('-F', 'resolve_discussion=true') } else { @() }));
if ($result.ExitCode -ne 0 -and $Resolve)
{
    $firstError = Get-ErrorText $result;
    $withResolve = $false;
    $result = Invoke-Cli $arguments;
}

if ($result.ExitCode -ne 0)
{
    $errorText = Get-ErrorText $result;
    if ($null -ne $firstError) { $errorText = "$firstError; retry without resolve: $errorText" }
    Write-Result $false $null $false $errorText;
    return;
}

$noteId = $null;
try
{
    $response = $result.Stdout | ConvertFrom-Json;
    if ($null -ne $response -and $response.PSObject.Properties.Name -contains 'id') { $noteId = $response.id }
}
catch { }

Write-Result $true $noteId $withResolve $firstError;
