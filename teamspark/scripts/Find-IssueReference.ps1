<#
.SYNOPSIS
    Find gitlab.com/tmsdk issue and merge request references in free text.

.DESCRIPTION
    Recognises, in order of appearance:
      - full issue URLs (resolved by Resolve-IssueUrl.ps1) and merge request URLs;
      - project-qualified short references: `tmsdk/<path>#<n>` and `tmsdk/<path>!<n>`;
      - bare short references `#<n>` and `!<n>`, only with -AllowBareRef and -ProjectPath.
    Short references count only at text start or after whitespace or an opening bracket.
    Numbers that do not fit an int are ignored. Results are canonical, lower-case URLs without
    duplicates. No network calls; never throws on odd text.

.PARAMETER Text
    The text to scan.

.PARAMETER ProjectPath
    The tmsdk project path (`tmsdk/a/b`) a bare reference is read against.

.PARAMETER AllowBareRef
    Accept bare `#<n>` and `!<n>`. Has no effect without -ProjectPath.

.OUTPUTS
    One object with `Issues` and `MergeRequests`, each an array of canonical URLs.
#>
[CmdletBinding()]
param(
    [AllowNull()]
    [AllowEmptyString()]
    [string] $Text,

    [string] $ProjectPath,

    [switch] $AllowBareRef
)

$ErrorActionPreference = 'Stop';

$resolveIssueUrl = Join-Path $PSScriptRoot 'Resolve-IssueUrl.ps1';
$issues = [System.Collections.Generic.List[string]]::new();
$requests = [System.Collections.Generic.List[string]]::new();

if (-not [string]::IsNullOrEmpty($Text))
{
    # URLs: issues through the resolver, merge requests by the same rules.
    $mrPattern = '^https://gitlab\.com/(?<path>tmsdk(?:/(?!-(?:/|$))[^/?#]+)+)/-/merge_requests/(?<iid>[0-9]+)\b';
    foreach ($urlMatch in [regex]::Matches($Text, '(?i)https://gitlab\.com/[^\s<>"''`()\[\]]+'))
    {
        $token = $urlMatch.Value.TrimEnd('.', ',', ';', ':', '!', '?');
        $issue = & $resolveIssueUrl -Url $token;
        if ($issue)
        {
            if (-not $issues.Contains($issue.Url))
            {
                $issues.Add($issue.Url);
            }
            continue;
        }
        $mr = [regex]::Match($token, $mrPattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase);
        $mrIid = 0;
        if ($mr.Success -and [int]::TryParse($mr.Groups['iid'].Value, [ref]$mrIid))
        {
            $url = "https://gitlab.com/$($mr.Groups['path'].Value.ToLowerInvariant())/-/merge_requests/$mrIid";
            if (-not $requests.Contains($url))
            {
                $requests.Add($url);
            }
        }
    }

    # Short references, only at text start or after whitespace or an opening bracket.
    $shortPattern = '(?<=^|[\s(\[{])(?<path>(?i:tmsdk)(?:/[^/\s#!()\[\]{}]+)+)?(?<kind>[#!])(?<iid>[0-9]+)(?!\w)';
    foreach ($ref in [regex]::Matches($Text, $shortPattern))
    {
        if ($ref.Groups['path'].Success)
        {
            $path = $ref.Groups['path'].Value.ToLowerInvariant();
        }
        elseif ($AllowBareRef -and $ProjectPath)
        {
            $path = $ProjectPath.ToLowerInvariant();
        }
        else
        {
            continue;
        }
        $iid = 0;
        if (-not [int]::TryParse($ref.Groups['iid'].Value, [ref]$iid))
        {
            continue;
        }
        if ($ref.Groups['kind'].Value -eq '#')
        {
            $url = "https://gitlab.com/$path/-/issues/$iid";
            if (-not $issues.Contains($url))
            {
                $issues.Add($url);
            }
        }
        else
        {
            $url = "https://gitlab.com/$path/-/merge_requests/$iid";
            if (-not $requests.Contains($url))
            {
                $requests.Add($url);
            }
        }
    }
}

[pscustomobject]@{
    Issues        = $issues.ToArray()
    MergeRequests = $requests.ToArray()
};
