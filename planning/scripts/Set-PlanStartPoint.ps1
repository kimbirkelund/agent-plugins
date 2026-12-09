<#
.SYNOPSIS
    Put the current branch on the branch a plan says its work starts from.

.DESCRIPTION
    A plan names its start point in a `Starts-from:` header item, whose value is a branch
    name. `/impl` runs this script in the work tree after the plan's branch exists and
    before it records `Base:`. The script acts on the git repository of the current
    directory and reads `Starts-from:` and `Base:` from the plan's first 20 lines, bare or
    as a list item, the way `Resolve-PlanBranch.ps1` reads its fields.

    Actions, checked in this order:

    - `absent`: the plan has no `Starts-from:` item. Nothing is run.
    - `started`: the plan has `Base:`, so a run has begun and the branch may carry step
      commits. Nothing is run.
    - `current`: the start ref is already an ancestor of HEAD.
    - `moved`: the branch has no commits of its own, so `git reset --hard` puts it on the
      start ref and loses nothing.

    The start ref: `git fetch origin <name>` is tried and a failure ignored. Of
    `refs/heads/<name>` and `refs/remotes/origin/<name>`, one existing is used; both
    existing, the one that contains the other is used; diverged is an error.

    A branch has no commits of its own when HEAD is an ancestor of the start ref, or when
    another branch or remote-tracking ref contains HEAD (not the current branch itself nor
    its own remote-tracking refs).

    A plan with both `Starts-from:` and `Stacks-on:` is refused, as `Resolve-PlanBranch.ps1`
    refuses it, because `/impl` does not call that script once the plan has a `Branch:`.

    Every refusal is a throw that names the branch and what to do: detached HEAD, a move
    needed while the default branch (the target of `refs/remotes/origin/HEAD`, else `main` or
    `master`) is checked out, no start
    ref, diverged local and origin refs, a dirty work tree when a move is needed, or a
    branch with commits of its own that does not contain the start ref.

.PARAMETER Plan
    Path of the plan file. Must exist.

.OUTPUTS
    One JSON object on stdout: Action, StartsFrom, Ref, Sha (HEAD afterwards).

.EXAMPLE
    pwsh -File Set-PlanStartPoint.ps1 -Plan ~/code/plans/repo/2026-01-01-thing.md
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Plan
)

$ErrorActionPreference = 'Stop';
$PSNativeCommandUseErrorActionPreference = $false;
Set-StrictMode -Version Latest;

if (-not (Test-Path -LiteralPath $Plan -PathType Leaf))
{
    throw "Plan '$Plan' does not exist.";
}

$planPath = (Resolve-Path -LiteralPath $Plan).Path;

$startsFrom = $null;
$hasBase = $false;
$stacksOn = $null;
foreach ($line in (Get-Content -LiteralPath $planPath -TotalCount 20))
{
    if (-not $startsFrom -and $line -match '^(?:[-*+]\s+)?Starts-from:\s*(\S+)') { $startsFrom = $Matches[1] }
    elseif (-not $hasBase -and $line -match '^(?:[-*+]\s+)?Base:\s*(\S+)') { $hasBase = $true }
    elseif (-not $stacksOn -and $line -match '^(?:[-*+]\s+)?Stacks-on:\s*(\S+)') { $stacksOn = $Matches[1] }
}

function Get-HeadSha
{
    return (@(git rev-parse HEAD) | Select-Object -First 1);
}

function Write-Result([string]$Action, [string]$Ref)
{
    [pscustomobject]@{
        Action     = $Action
        StartsFrom = if ($startsFrom) { $startsFrom } else { $null }
        Ref        = if ($Ref) { $Ref } else { $null }
        Sha        = Get-HeadSha
    } | ConvertTo-Json -Compress;
}

function Test-Ancestor([string]$Ancestor, [string]$Descendant)
{
    git merge-base --is-ancestor $Ancestor $Descendant *> $null;
    return ($LASTEXITCODE -eq 0);
}

function Test-RefExists([string]$Ref)
{
    git rev-parse --verify --quiet "$Ref^{commit}" *> $null;
    return ($LASTEXITCODE -eq 0);
}

if (-not $startsFrom)
{
    Write-Result 'absent' $null;
    return;
}

# Stacking continues an existing branch, so there is no start point to apply.
if ($stacksOn)
{
    throw "Plan '$planPath' has both 'Starts-from: $startsFrom' and 'Stacks-on: $stacksOn'; the two cannot be combined. Fix the plan with /pln.";
}

if ($hasBase)
{
    Write-Result 'started' $null;
    return;
}

$branch = (@(git symbolic-ref --short --quiet HEAD) | Select-Object -First 1);
if (-not $branch)
{
    throw "HEAD is detached, so plan '$planPath' cannot be put on its start point '$startsFrom'. Check out the plan's branch and run again.";
}

# Best effort: the start branch may exist only on the remote, or be stale.
git fetch --quiet origin $startsFrom *> $null;

$localRef = "refs/heads/$startsFrom";
$remoteRef = "refs/remotes/origin/$startsFrom";
$hasLocal = Test-RefExists $localRef;
$hasRemote = Test-RefExists $remoteRef;

if (-not $hasLocal -and -not $hasRemote)
{
    throw "Branch '$branch' cannot be put on start point '$startsFrom' (plan '$planPath'): neither '$localRef' nor '$remoteRef' exists. Create or fetch '$startsFrom', or fix the plan's Starts-from item with /pln.";
}

if ($hasLocal -and $hasRemote)
{
    if (Test-Ancestor $remoteRef $localRef) { $startRef = $localRef }
    elseif (Test-Ancestor $localRef $remoteRef) { $startRef = $remoteRef }
    else
    {
        throw "Branch '$branch' cannot be put on start point '$startsFrom' (plan '$planPath'): '$localRef' and '$remoteRef' have diverged. Reconcile them (rebase or reset the local branch), then run again.";
    }
}
elseif ($hasLocal) { $startRef = $localRef }
else { $startRef = $remoteRef }

if (Test-Ancestor $startRef 'HEAD')
{
    Write-Result 'current' $startRef;
    return;
}

$ownCommits = $true;
if (Test-Ancestor 'HEAD' $startRef)
{
    $ownCommits = $false;
}
else
{
    $containing = @(git for-each-ref --contains HEAD --format='%(refname)' refs/heads refs/remotes) |
        Where-Object { $_ -and $_ -ne "refs/heads/$branch" -and $_ -notmatch "^refs/remotes/[^/]+/$([regex]::Escape($branch))$" };
    if (@($containing).Count -gt 0) { $ownCommits = $false }
}

if ($ownCommits)
{
    throw "Branch '$branch' has commits of its own and does not contain start point '$startsFrom' (plan '$planPath'). Rebase '$branch' onto '$startsFrom' by hand, then run again.";
}

# Moving the default branch itself would rewrite it; the branch must be a feature branch.
$defaultRef = (@(git symbolic-ref --quiet refs/remotes/origin/HEAD) | Select-Object -First 1);
$defaultNames = if ($defaultRef) { @($defaultRef -replace '^refs/remotes/origin/', '') } else { @('main', 'master') };
if ($defaultNames -contains $branch)
{
    throw "Branch '$branch' is the default branch, so it will not be moved to start point '$startsFrom' (plan '$planPath'). Make a feature branch first (for example with the worktree hook), then run again.";
}

if (@(git status --porcelain).Count -gt 0)
{
    throw "Branch '$branch' must move to start point '$startsFrom' (plan '$planPath'), but the work tree has uncommitted changes. Commit or stash them, then run again.";
}

git reset --hard --quiet $startRef *> $null;
if ($LASTEXITCODE -ne 0)
{
    throw "git reset --hard '$startRef' failed on branch '$branch'.";
}

Write-Result 'moved' $startRef;
