<#
.SYNOPSIS
    Turn an issue reference into the URL of the issue.

.DESCRIPTION
    A plan records the issue it belongs to as a URL. The user may hand over a URL or a
    short reference; this script returns the URL either way.

    - An absolute `http://` or `https://` URL is returned unchanged.
    - `#<n>` or `<n>` is an issue number in the repository at -Path. The script calls
      Get-IssueContext.ps1 as a command to learn the tracker, then runs
      `gh issue view <n> --json url` (github) or `glab issue view <n> --output json`
      (gitlab, field `web_url`) in the repository.

    It throws, naming the reason, when the reference has any other shape, the tracker is
    `unknown`, the tracker's CLI is not on PATH, or the CLI fails.

.PARAMETER Reference
    A URL, `#<n>` or `<n>`.

.PARAMETER Path
    Work tree whose tracker is used for a short reference. Defaults to the current
    directory.

.OUTPUTS
    One JSON object on stdout: { "Url": "..." }

.EXAMPLE
    pwsh -File Resolve-PlanIssue.ps1 -Reference '#42'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Reference,

    [string]$Path = '.'
)

$ErrorActionPreference = 'Stop';
$PSNativeCommandUseErrorActionPreference = $false;
Set-StrictMode -Version Latest;

$value = $Reference.Trim();

if ($value -match '^https?://\S+$')
{
    [pscustomobject]@{ Url = $value } | ConvertTo-Json;
    return;
}

if ($value -notmatch '^#?(\d+)$')
{
    throw "Cannot resolve issue reference '$Reference': expected an http(s) URL, '#<n>' or '<n>'.";
}

$number = $Matches[1];

$context = & (Join-Path $PSScriptRoot 'Get-IssueContext.ps1') -Path $Path | ConvertFrom-Json;

if ($context.Tracker -eq 'unknown')
{
    throw "Cannot resolve issue reference '$Reference': the issue tracker of this repository is unknown. Pass a full URL, or set issueTracker in the planning config.";
}

if (-not $context.CliAvailable)
{
    throw "Cannot resolve issue reference '$Reference': '$($context.Cli)' is not available on PATH. Pass a full URL or install it.";
}

Push-Location -LiteralPath $context.RepoRoot;
try
{
    $output = switch ($context.Tracker)
    {
        'github' { & gh issue view $number --json url 2>&1 }
        'gitlab' { & glab issue view $number --output json 2>&1 }
    }
    $exitCode = $LASTEXITCODE;
}
finally
{
    Pop-Location;
}

# stderr arrives as error records; only stdout is JSON, so a CLI that warns on stderr and
# still succeeds does not break the parse. Both go into a failure message.
$text = @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n";
$stderr = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n";

if ($exitCode -ne 0)
{
    throw "'$($context.Cli) issue view $number' failed with exit code ${exitCode}: $stderr $text";
}

$field = if ($context.Tracker -eq 'github') { 'url' } else { 'web_url' };

try
{
    $parsed = $text | ConvertFrom-Json;
}
catch
{
    throw "'$($context.Cli) issue view $number' did not return JSON: $text";
}

$url = if ($parsed -and $parsed.PSObject.Properties.Name.Contains($field)) { $parsed.$field } else { $null };
if ([string]::IsNullOrWhiteSpace($url))
{
    throw "'$($context.Cli) issue view $number' returned no '$field' field: $text";
}

[pscustomobject]@{ Url = $url } | ConvertTo-Json;
