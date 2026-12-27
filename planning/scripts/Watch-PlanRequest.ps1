<#
.SYNOPSIS
    Watch the merge request or pull request of a branch and stream one JSON event per line
    for each thing that needs attention.

.DESCRIPTION
    Polls the forge every -IntervalSeconds for the request whose source branch is -Branch
    and prints every event that applies, each as one compressed JSON object on its own
    line, flushed as soon as it is written. Events, in the order a poll prints them
    (the three terminal events are never combined with another):

      no-request       no request exists for the branch                 (ends the watch)
      merged           the request was merged                           (ends the watch)
      closed           the request was closed without merging           (ends the watch)
      draft            the GitLab merge request is a draft and could not be marked ready
                       (Error is set); once per draft spell, and again after it was ready
                       and became a draft once more. A draft the script marks ready prints
                       nothing. Never emitted on GitHub. Comes before every other event of
                       its poll
      conflict         the request conflicts with its target; once per head sha, and
                       again after the request is retargeted
      behind           the request is not conflicted but its head is behind its target
                       (GitHub mergeStateStatus BEHIND, GitLab need_rebase); once per head
                       sha, and again after the request is retargeted
      pipeline-failed  the head sha's pipeline or checks failed; once per pipeline id. On
                       GitHub not printed while the script re-runs jobs no runner picked up
      no-pipeline      the head sha has had no pipeline or checks for at least
                       -PipelineGraceSeconds, counted from the first poll that saw it
                       while the request was neither a draft nor conflicted; once per head
                       sha. A GitLab pipeline for another sha counts as no pipeline, unless
                       it is a merged-results or merge-train pipeline built from the head,
                       or a merge-train pipeline of the request that is still running.
                       On GitLab the script starts a merge request pipeline itself and
                       prints nothing, so the event means that failed (Error is set); on
                       GitHub it is printed with Error null
      comments         review comments or discussion notes not emitted before

    A terminal event (the first three) is the only event its poll prints, and the script
    exits after printing it. A poll where nothing applies prints nothing; with -Once it
    prints an event `none` instead.

    Each event carries: Event, Request (Number, Url, State, Draft, Target, TargetIsDefault,
    HeadSha), Pipeline (State: none, running, passed or failed; Id; FailedJobs with Name,
    Id and Url, and on GitHub NoRunner, Reruns and Aggregate), Conflicted, Behind, Comments, Error and Actions. Comments is filled only
    on the `comments` event and holds only the comments not emitted before (Id, Author,
    Body, Path, Line, Resolved, Url, DiscussionId: on GitLab the id of the discussion the
    note belongs to, on GitHub null); every other event carries an empty Comments list.
    Error is null unless the script tried a forge write that failed: then it is the
    command's stderr, or its stdout when stderr is empty. A failed re-run is the exception:
    it leaves Error null and puts its error into Actions. Actions otherwise lists the forge
    writes that succeeded since the last printed event, one sentence each (for example `marked
    merge request !12 ready`); a successful write prints no event of its own, so the next
    printed event, a terminal one included, carries it and the list starts over empty.

    On GitHub, NoRunner on a failed job of a `pipeline-failed` event is true when the job
    was cancelled because no hosted runner picked it up: its conclusion is CANCELLED and
    one of its annotations is `The job was not acquired by Runner of type hosted even
    after multiple attempts`. It is false when the annotations cannot be read. Reruns is how
    often the script has re-run the job of that name for this head sha. Events printed
    before the pipeline check, and events of polls that skip it, leave NoRunner and
    Aggregate false and Reruns 0.

    Aggregate is true on a failed check run without NoRunner that sums up starved jobs,
    such as an `if: always()` gate: it is in the same workflow run as a NoRunner job and
    its startedAt is at or after that job's completedAt. A missing or zero timestamp, a
    Url without a run id and a status context all leave it false. An independent job that
    started after the starved one ended and failed for its own reasons is taken for
    aggregate too, so its failure is reported only once no job in its run starves.

    When at least one failed job has NoRunner true, every other one has Aggregate true and
    the head sha has had no `pipeline-failed` yet, the script prints no event and runs
    `gh run rerun <run id> --failed` once for each workflow run among the NoRunner jobs.
    Before each command it reads `gh run view <run id> --json status`: a run whose status
    is not `completed` is left for a later poll, and a failed read does not hold the
    re-run back. It re-runs every time the jobs starve again, without a limit: it ends
    when a runner picks the job up, the head changes, the request is merged or closed, or
    the re-run command fails. Actions holds one sentence per job (name, URL, re-runs so
    far), replaced on each re-run. A failed command puts its error into Actions and
    `pipeline-failed` is printed in the same poll. A failed job with neither flag is a
    real failure: `pipeline-failed` is printed and nothing is re-run. Aggregate jobs get
    no count and no sentence. Printing `pipeline-failed` waits while a run of a real
    failure, already re-run for this head sha, has a status other than `completed`, since
    the checks can still list its previous attempt.

    What was emitted is recorded in a state file, so a restarted watch does not repeat an
    event. An event is marked as emitted when it is printed. The state also records the
    request's target branch (Target). When the target differs from the recorded one, the
    conflicts already emitted are forgotten, so a request that is still conflicted after a
    retarget prints `conflict` again for the same head sha. A state file without Target
    only gets it recorded; nothing is forgotten.

    The tracker and its CLI come from Get-IssueContext.ps1, called as a command. GitHub is
    read with `gh pr view`, `gh api graphql --paginate` (inline review threads, every
    page; up to 100 comments per thread) and `gh repo view`, and, when the checks failed
    and `pipeline-failed` was not printed for this head sha yet,
    `gh api repos/{owner}/{repo}/check-runs/<id>/annotations` for each cancelled job and
    `gh run view <run id> --json status` before a re-run, and before `pipeline-failed` for
    a run already re-run. GitLab is read with `glab api` alone: the newest merge request
    whose source branch is -Branch, that request, its failed pipeline jobs, its
    discussions (`--paginate`, every page), the project and, for a merged-results or
    merge-train pipeline, that pipeline's merge commit (once per sha), whose parents show
    the head it was built from; the merge commit is not read for a merge-train pipeline of
    the request that is still running. On GitHub the pipeline id is the head sha, since
    checks have no id of their own.

    The script reads the forge and makes three writes. On GitHub it re-runs jobs no runner
    picked up, as described above. On GitLab it marks a draft
    merge request ready with `glab mr update <iid> --ready`, and it starts a merge request
    pipeline for a head without one with
    `glab api --method POST projects/<id>/merge_requests/<iid>/pipelines`. It never posts,
    comments, resolves, approves or merges anything. A GitLab write is tried once per draft
    spell or once per head sha; a failure is reported in the event's Error and not retried.

    A failed poll (network, CLI error) is written to stderr and the loop continues; with
    -Once the script exits 1 instead.

    With -UntilEvent the script exits 0 after the first poll that prints any event, so one
    run reports one batch of events and ends. A poll that prints nothing, and a failed
    poll, still sleep and poll again. -Once and -UntilEvent exclude each other.

.PARAMETER Branch
    Source branch of the request to watch. Defaults to the checked-out branch.

.PARAMETER IntervalSeconds
    Seconds between polls. Defaults to 30.

.PARAMETER Once
    Poll once, then exit.

.PARAMETER UntilEvent
    Keep polling until a poll prints an event, then exit 0. Every event that poll applies
    is printed first. Cannot be combined with -Once.

.PARAMETER PipelineGraceSeconds
    Seconds a head sha may go without a pipeline before `no-pipeline` is printed. Defaults
    to 120.

.PARAMETER StatePath
    File recording what was already emitted. Defaults to fnsh-state.json in the work
    tree's git directory (`git rev-parse --git-dir`), so it disappears with the worktree.

.OUTPUTS
    One single-line JSON object per event on stdout.

.EXAMPLE
    pwsh -File Watch-PlanRequest.ps1

.EXAMPLE
    pwsh -File Watch-PlanRequest.ps1 -Branch feature/login -Once

.EXAMPLE
    pwsh -File Watch-PlanRequest.ps1 -UntilEvent
#>
[CmdletBinding()]
param(
    [string]$Branch,

    [ValidateRange(0, 86400)]
    [double]$IntervalSeconds = 30,

    [switch]$Once,

    [switch]$UntilEvent,

    [string]$StatePath,

    [ValidateRange(0, 86400)]
    [int]$PipelineGraceSeconds = 120
)

if ($Once -and $UntilEvent)
{
    throw 'Pass -Once or -UntilEvent, not both.';
}

$ErrorActionPreference = 'Stop';
$PSNativeCommandUseErrorActionPreference = $false;
Set-StrictMode -Version Latest;

$issueContext = & (Join-Path $PSScriptRoot 'Get-IssueContext.ps1') | ConvertFrom-Json;

if ($issueContext.Tracker -eq 'unknown')
{
    throw "Cannot watch the request: the issue tracker of '$($issueContext.RepoRoot)' is unknown. Use an origin whose host part contains github or gitlab, or set issueTracker in the planning config.";
}
if (-not $issueContext.CliAvailable)
{
    throw "Cannot watch the request: the $($issueContext.Tracker) CLI '$($issueContext.Cli)' is not on PATH.";
}

$tracker = $issueContext.Tracker;
$cli = $issueContext.Cli;

if (-not $Branch)
{
    $Branch = (git rev-parse --abbrev-ref HEAD 2>$null);
    if ($LASTEXITCODE -ne 0 -or -not $Branch -or $Branch.Trim() -eq 'HEAD')
    {
        throw 'Cannot watch the request: no branch is checked out. Pass -Branch.';
    }
    $Branch = $Branch.Trim();
}

if (-not $StatePath)
{
    $gitDir = (git rev-parse --absolute-git-dir 2>$null);
    if ($LASTEXITCODE -ne 0 -or -not $gitDir)
    {
        throw 'Cannot watch the request: not inside a git work tree. Pass -StatePath.';
    }
    $StatePath = Join-Path $gitDir.Trim() 'fnsh-state.json';
}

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

function Invoke-CliJson([string[]]$Arguments)
{
    $result = Invoke-Cli $Arguments;
    if ($result.ExitCode -ne 0)
    {
        throw "$cli $($Arguments -join ' ') failed ($($result.ExitCode)): $($result.Stderr)$($result.Stdout)".Trim();
    }

    try
    {
        return ($result.Stdout | ConvertFrom-Json -NoEnumerate);
    }
    catch
    {
        throw "$cli $($Arguments -join ' ') printed output that is not JSON: $($result.Stdout)";
    }
}

function Invoke-CliNdjson([string[]]$Arguments)
{
    $result = Invoke-Cli $Arguments;
    if ($result.ExitCode -ne 0)
    {
        throw "$cli $($Arguments -join ' ') failed ($($result.ExitCode)): $($result.Stderr)$($result.Stdout)".Trim();
    }

    try
    {
        return @($result.Stdout -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json });
    }
    catch
    {
        throw "$cli $($Arguments -join ' ') printed output that is not JSON lines: $($result.Stdout)";
    }
}

function Get-Prop($Object, [string]$Name)
{
    if ($null -eq $Object) { return $null }
    if ($Object.PSObject.Properties.Name -notcontains $Name) { return $null }

    return $Object.$Name;
}

function New-Comment($Id, $Author, $Body, $Path, $Line, $Resolved, $Url, $DiscussionId = $null)
{
    return [pscustomobject]@{
        Id           = "$Id"
        Author       = $Author
        Body         = $Body
        Path         = $Path
        Line         = $Line
        Resolved     = $Resolved
        Url          = $Url
        DiscussionId = $DiscussionId
    };
}

function Get-GitHubSnapshot
{
    $fields = 'number,url,state,isDraft,baseRefName,headRefOid,mergeable,mergeStateStatus,statusCheckRollup,comments,reviews';
    $view = Invoke-Cli @('pr', 'view', $Branch, '--json', $fields);
    if ($view.ExitCode -ne 0)
    {
        if ("$($view.Stderr)" -match 'no pull requests found') { return $null }
        throw "gh pr view failed ($($view.ExitCode)): $($view.Stderr)$($view.Stdout)".Trim();
    }
    $pr = $view.Stdout | ConvertFrom-Json;

    $default = (Invoke-CliJson @('repo', 'view', '--json', 'defaultBranchRef')).defaultBranchRef.name;

    $state = switch ("$($pr.state)".ToUpperInvariant())
    {
        'MERGED' { 'merged' }
        'CLOSED' { 'closed' }
        default { 'open' }
    }

    $failedJobs = [System.Collections.Generic.List[object]]::new();
    # What the entries of $failedJobs do not show: which check runs can have been starved
    # of a runner, and when each one ran.
    $failedRuns = [System.Collections.Generic.List[object]]::new();
    $pending = $false;
    $checks = @(Get-Prop $pr 'statusCheckRollup' | Where-Object { $_ });
    foreach ($check in $checks)
    {
        if ((Get-Prop $check '__typename') -eq 'StatusContext')
        {
            $checkState = "$(Get-Prop $check 'state')".ToUpperInvariant();
            if ($checkState -in 'PENDING', 'EXPECTED') { $pending = $true }
            elseif ($checkState -in 'FAILURE', 'ERROR')
            {
                $failedJobs.Add([pscustomobject]@{ Name = Get-Prop $check 'context'; Id = $null; Url = Get-Prop $check 'targetUrl'; NoRunner = $false; Reruns = 0; Aggregate = $false });
            }
            continue;
        }

        if ("$(Get-Prop $check 'status')".ToUpperInvariant() -ne 'COMPLETED')
        {
            $pending = $true;
            continue;
        }
        $conclusion = "$(Get-Prop $check 'conclusion')".ToUpperInvariant();
        if ($conclusion -in 'FAILURE', 'TIMED_OUT', 'CANCELLED', 'ACTION_REQUIRED', 'STARTUP_FAILURE')
        {
            $url = Get-Prop $check 'detailsUrl';
            $jobId = if ("$url" -match '/job/(\d+)') { $Matches[1] } else { $null }
            $job = [pscustomobject]@{ Name = Get-Prop $check 'name'; Id = $jobId; Url = $url; NoRunner = $false; Reruns = 0; Aggregate = $false };
            $failedJobs.Add($job);
            $failedRuns.Add([pscustomobject]@{
                    Job         = $job
                    Cancelled   = $conclusion -eq 'CANCELLED' -and $null -ne $jobId
                    StartedAt   = Get-Prop $check 'startedAt'
                    CompletedAt = Get-Prop $check 'completedAt'
                });
        }
    }

    $pipelineState = if ($checks.Count -eq 0) { 'none' }
    elseif ($pending) { 'running' }
    elseif ($failedJobs.Count -gt 0) { 'failed' }
    else { 'passed' }

    $comments = [System.Collections.Generic.List[object]]::new();
    foreach ($note in @(Get-Prop $pr 'comments' | Where-Object { $_ }))
    {
        $comments.Add((New-Comment $note.id (Get-Prop $note.author 'login') $note.body $null $null $null (Get-Prop $note 'url')));
    }
    foreach ($review in @(Get-Prop $pr 'reviews' | Where-Object { $_ }))
    {
        if ([string]::IsNullOrWhiteSpace((Get-Prop $review 'body'))) { continue }
        $comments.Add((New-Comment $review.id (Get-Prop $review.author 'login') $review.body $null $null $null $pr.url));
    }

    if ("$($pr.url)" -notmatch '^https?://[^/]+/([^/]+)/([^/]+)/pull/\d+')
    {
        throw "Cannot read the repository from the pull request URL '$($pr.url)'.";
    }
    # --paginate walks the review threads through $endCursor; --slurp wraps the pages in
    # one JSON array. Comments within one thread are read up to the first 100.
    $query = 'query($owner:String!,$name:String!,$number:Int!,$endCursor:String){repository(owner:$owner,name:$name){pullRequest(number:$number){reviewThreads(first:100,after:$endCursor){pageInfo{hasNextPage endCursor} nodes{isResolved path line comments(first:100){nodes{databaseId body url path line author{login}}}}}}}}';
    $pages = Invoke-CliJson @('api', 'graphql', '--paginate', '--slurp', '-f', "query=$query", '-F', "owner=$($Matches[1])", '-F', "name=$($Matches[2])", '-F', "number=$($pr.number)");
    $threads = @($pages | ForEach-Object { $_ } | ForEach-Object { $_.data.repository.pullRequest.reviewThreads.nodes });
    foreach ($thread in @($threads | Where-Object { $_ }))
    {
        foreach ($note in @($thread.comments.nodes | Where-Object { $_ }))
        {
            $line = if ($null -ne (Get-Prop $note 'line')) { $note.line } else { Get-Prop $thread 'line' }
            $path = if (Get-Prop $note 'path') { $note.path } else { Get-Prop $thread 'path' }
            $comments.Add((New-Comment $note.databaseId (Get-Prop $note.author 'login') $note.body $path $line ([bool]$thread.isResolved) $note.url));
        }
    }

    return [pscustomobject]@{
        FailedRuns = @($failedRuns)
        Request    = [pscustomobject]@{
            Number          = $pr.number
            Url             = $pr.url
            State           = $state
            Draft           = [bool](Get-Prop $pr 'isDraft')
            Target          = $pr.baseRefName
            TargetIsDefault = ($pr.baseRefName -eq $default)
            HeadSha         = $pr.headRefOid
        }
        Pipeline   = [pscustomobject]@{
            State      = $pipelineState
            Id         = if ($pipelineState -eq 'none') { $null } else { $pr.headRefOid }
            FailedJobs = @($failedJobs)
        }
        Conflicted = ("$($pr.mergeable)".ToUpperInvariant() -eq 'CONFLICTING')
        Behind     = ("$(Get-Prop $pr 'mergeStateStatus')".ToUpperInvariant() -eq 'BEHIND')
        Comments   = @($comments)
    };
}

# True when the check run of this id says that no hosted runner ever picked its job up. An
# unreadable annotation list counts as no.
function Test-NoRunnerJob([string]$Id)
{
    try
    {
        $annotations = @(Invoke-CliJson @('api', "repos/{owner}/{repo}/check-runs/$Id/annotations") | ForEach-Object { $_ });
    }
    catch
    {
        return $false;
    }

    return @($annotations | Where-Object { "$(Get-Prop $_ 'message')".Trim() -eq 'The job was not acquired by Runner of type hosted even after multiple attempts' }).Count -gt 0;
}

# The workflow run id in a check run's details URL, or null.
function Get-RunId($Url)
{
    if ("$Url" -match '/actions/runs/(\d+)/') { return $Matches[1] }

    return $null;
}

# A check run timestamp as an instant; null when it is missing, unreadable or the zero date.
# ConvertFrom-Json has already turned a well-formed one into a DateTime.
function Get-Instant($Value)
{
    $instant = [DateTimeOffset]::MinValue;
    if ($Value -is [datetime])
    {
        if ($Value.Year -le 1) { return $null }
        return [DateTimeOffset]$Value;
    }
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal;
    if (-not [DateTimeOffset]::TryParse("$Value", [cultureinfo]::InvariantCulture, $styles, [ref]$instant)) { return $null }
    if ($instant.Year -le 1) { return $null }

    return $instant;
}

# True when the failed check run started, in the same workflow run, no earlier than one of
# the starved ones completed: it then failed for summing that one up.
function Test-AggregateJob($Run, $StarvedRuns)
{
    $runId = Get-RunId $Run.Job.Url;
    $started = Get-Instant $Run.StartedAt;
    if ($null -eq $runId -or $null -eq $started) { return $false }

    foreach ($starved in $StarvedRuns)
    {
        $completed = Get-Instant $starved.CompletedAt;
        if ((Get-RunId $starved.Job.Url) -eq $runId -and $null -ne $completed -and $started -ge $completed) { return $true }
    }

    return $false;
}

# Parent ids per pipeline sha: a commit's parents never change, so one lookup serves
# every later poll of this process.
$script:CommitParents = @{};

function Get-GitLabSnapshot
{
    # A branch can carry several merge requests over time (an old closed one beside the
    # current one), so the newest request with this source branch is the one watched. An
    # empty list is the only signal for no-request.
    $branchQuery = [uri]::EscapeDataString($Branch);
    $requests = @(Invoke-CliJson @('api', "projects/:id/merge_requests?source_branch=$branchQuery&order_by=created_at&sort=desc&per_page=1") | ForEach-Object { $_ } | Where-Object { $_ });
    if ($requests.Count -eq 0) { return $null }
    $newest = $requests[0];

    $project = "projects/$($newest.project_id)";
    $mr = Invoke-CliJson @('api', "$project/merge_requests/$($newest.iid)");
    $default = (Invoke-CliJson @('api', $project)).default_branch;

    $state = switch ("$($mr.state)".ToLowerInvariant())
    {
        'merged' { 'merged' }
        'closed' { 'closed' }
        default { 'open' }
    }

    # head_pipeline can still be the previous commit's pipeline right after a push, so a
    # pipeline is the head's only when its sha is the head sha, or when it runs on the
    # merge or train ref of this request and the parents of its temporary merge commit
    # include the head sha. A pipeline on the train ref of this request that has not
    # finished is the head's without that check: a push removes the request from the train
    # and cancels its train pipeline, and under rebase_merge the parents of the train
    # commit never include the head sha. Any other pipeline for another sha is no pipeline
    # of this head.
    $headPipeline = Get-Prop $mr 'head_pipeline';
    $pipelineSha = Get-Prop $headPipeline 'sha';
    if ($null -ne $pipelineSha -and "$pipelineSha" -cne "$($mr.sha)")
    {
        $pipelineRef = "$(Get-Prop $headPipeline 'ref')";
        $isTrainRef = $pipelineRef -ceq "refs/merge-requests/$($mr.iid)/train";
        $isMergedResults = $isTrainRef -or $pipelineRef -ceq "refs/merge-requests/$($mr.iid)/merge";
        $isFinished = "$($headPipeline.status)".ToLowerInvariant() -in 'success', 'failed', 'canceled', 'skipped';
        $isRunningTrain = $isTrainRef -and -not $isFinished;
        if ($isMergedResults -and -not $isRunningTrain)
        {
            if (-not $script:CommitParents.ContainsKey("$pipelineSha"))
            {
                $commit = Invoke-CliJson @('api', "$project/repository/commits/$pipelineSha");
                $script:CommitParents["$pipelineSha"] = @(Get-Prop $commit 'parent_ids');
            }
            if ($script:CommitParents["$pipelineSha"] -cnotcontains "$($mr.sha)") { $headPipeline = $null }
        }
        elseif (-not $isRunningTrain) { $headPipeline = $null }
    }
    $pipelineState = if ($null -eq $headPipeline) { 'none' }
    else
    {
        switch ("$($headPipeline.status)".ToLowerInvariant())
        {
            'success' { 'passed' }
            'failed' { 'failed' }
            { $_ -in 'canceled', 'skipped' } { 'none' }
            default { 'running' }
        }
    }

    $failedJobs = @();
    if ($pipelineState -eq 'failed')
    {
        $jobs = Invoke-CliJson @('api', "$project/pipelines/$($headPipeline.id)/jobs?scope[]=failed&per_page=100");
        $failedJobs = @($jobs | ForEach-Object { $_ } | Where-Object { $_ } | ForEach-Object {
                [pscustomobject]@{ Name = $_.name; Id = $_.id; Url = Get-Prop $_ 'web_url' }
            });
    }

    $comments = [System.Collections.Generic.List[object]]::new();
    $discussions = Invoke-CliNdjson @('api', '--paginate', '--output', 'ndjson', "$project/merge_requests/$($mr.iid)/discussions?per_page=100");
    foreach ($discussion in @($discussions | ForEach-Object { $_ } | Where-Object { $_ }))
    {
        foreach ($note in @(Get-Prop $discussion 'notes' | Where-Object { $_ }))
        {
            if (Get-Prop $note 'system') { continue }
            $position = Get-Prop $note 'position';
            $path = Get-Prop $position 'new_path';
            if (-not $path) { $path = Get-Prop $position 'old_path' }
            $line = Get-Prop $position 'new_line';
            if ($null -eq $line) { $line = Get-Prop $position 'old_line' }
            $resolved = if (Get-Prop $note 'resolvable') { [bool](Get-Prop $note 'resolved') } else { $null }
            $comments.Add((New-Comment $note.id (Get-Prop (Get-Prop $note 'author') 'username') $note.body $path $line $resolved "$($mr.web_url)#note_$($note.id)" (Get-Prop $discussion 'id')));
        }
    }

    return [pscustomobject]@{
        ProjectId  = $newest.project_id
        Request    = [pscustomobject]@{
            Number          = $mr.iid
            Url             = $mr.web_url
            State           = $state
            Draft           = [bool](Get-Prop $mr 'draft')
            Target          = $mr.target_branch
            TargetIsDefault = ($mr.target_branch -eq $default)
            HeadSha         = $mr.sha
        }
        Pipeline   = [pscustomobject]@{
            State      = $pipelineState
            Id         = if ($null -eq $headPipeline) { $null } else { $headPipeline.id }
            FailedJobs = $failedJobs
        }
        Conflicted = [bool](Get-Prop $mr 'has_conflicts')
        Behind     = ("$(Get-Prop $mr 'detailed_merge_status')".ToLowerInvariant() -eq 'need_rebase')
        Comments   = @($comments)
    };
}

# Forge writes. They go through Invoke-Cli, which does not throw, so the caller can branch
# on the exit code; Error is stderr, or stdout when stderr is empty, or the exit code.
function Get-CliError($Result)
{
    $text = "$($Result.Stderr)".Trim();
    if (-not $text) { $text = "$($Result.Stdout)".Trim() }
    if (-not $text) { $text = "exit code $($Result.ExitCode)" }

    return $text;
}

function Set-GitLabMergeRequestReady($Iid)
{
    $result = Invoke-Cli @('mr', 'update', "$Iid", '--ready');

    return [pscustomobject]@{
        ExitCode = $result.ExitCode
        Error    = Get-CliError $result
    };
}

function Start-GitLabMergeRequestPipeline($ProjectId, $Iid)
{
    $result = Invoke-Cli @('api', '--method', 'POST', "projects/$ProjectId/merge_requests/$Iid/pipelines");

    return [pscustomobject]@{
        ExitCode = $result.ExitCode
        Error    = Get-CliError $result
    };
}

function Read-State
{
    $state = [pscustomobject]@{ Actions = @(); Conflicts = @(); Behinds = @(); Pipelines = @(); Comments = @(); Target = $null; Drafted = $false; NoPipelines = @(); WaitingSha = $null; WaitingSince = 0; NoRunnerReruns = @{}; NoRunnerRuns = @() };
    if (Test-Path -LiteralPath $StatePath -PathType Leaf)
    {
        $saved = Get-Content -Raw -LiteralPath $StatePath | ConvertFrom-Json;
        foreach ($name in 'Conflicts', 'Behinds', 'Pipelines', 'Comments', 'NoRunnerRuns')
        {
            $state.$name = @(Get-Prop $saved $name | Where-Object { $null -ne $_ } | ForEach-Object { "$_" });
        }
        $state.Actions = @(Get-Prop $saved 'Actions' | Where-Object { $null -ne $_ } | ForEach-Object { "$_" });
        $state.Target = Get-Prop $saved 'Target';
        $state.Drafted = [bool](Get-Prop $saved 'Drafted');
        $state.NoPipelines = @(Get-Prop $saved 'NoPipelines' | Where-Object { $null -ne $_ } | ForEach-Object { "$_" });
        $state.WaitingSha = Get-Prop $saved 'WaitingSha';
        $state.WaitingSince = [long](Get-Prop $saved 'WaitingSince');
        $reruns = Get-Prop $saved 'NoRunnerReruns';
        if ($reruns)
        {
            foreach ($property in $reruns.PSObject.Properties) { $state.NoRunnerReruns[$property.Name] = [int]$property.Value }
        }
    }

    return $state;
}

function Save-State($State)
{
    $State | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $StatePath;
}

# The status of a workflow run, or null when it cannot be read.
function Get-RunStatus([string]$RunId)
{
    try
    {
        return Get-Prop (Invoke-CliJson @('run', 'view', $RunId, '--json', 'status')) 'status';
    }
    catch
    {
        return $null;
    }
}

# Re-runs the failed jobs of each workflow run among $Jobs, all of them starved of a
# runner, and records the counts and sentences in $State. Returns $false when a command
# failed, with its error in Actions.
function Invoke-NoRunnerRerun($Jobs, [string]$HeadSha, $State)
{
    $succeeded = $true;
    $counted = @{};
    foreach ($run in @($Jobs | Group-Object { Get-RunId $_.Url }))
    {
        # A run still in progress cannot be re-run, and the checks just read can predate an
        # earlier re-run. An unreadable status does not hold the re-run back.
        $status = Get-RunStatus $run.Name;
        if ($status -and $status -ne 'completed') { continue }

        $result = Invoke-Cli @('run', 'rerun', $run.Name, '--failed');
        if ($result.ExitCode -ne 0)
        {
            $State.Actions = @($State.Actions) + "could not re-run the failed jobs of run $($run.Name): $(Get-CliError $result)";
            $succeeded = $false;
            continue;
        }

        $State.NoRunnerRuns = @(@($State.NoRunnerRuns) + "$HeadSha|$($run.Name)" | Select-Object -Unique);
        foreach ($job in $run.Group)
        {
            # Jobs of one name share a count, so a poll raises it once.
            if ($counted.ContainsKey("$($job.Name)")) { continue }
            $counted["$($job.Name)"] = $true;

            $key = "$HeadSha|$($job.Name)";
            $State.NoRunnerReruns[$key] = [int]$State.NoRunnerReruns[$key] + 1;

            $prefix = "re-ran job '$($job.Name)' of $HeadSha, ";
            $sentence = "${prefix}which no runner picked up ($($State.NoRunnerReruns[$key]) re-run(s) so far): $($job.Url)";
            $State.Actions = @(@($State.Actions) | Where-Object { -not $_.StartsWith($prefix) }) + $sentence;
        }
    }

    return $succeeded;
}

# $State supplies the pending Actions; they are cleared in memory once printed, and the
# caller saves the state. $ErrorText is null unless a forge write failed.
function Write-Event([string]$Name, $Snapshot, $Comments = @(), $State = $null, $ErrorText = $null)
{
    $actions = @();
    if ($State) { $actions = @($State.Actions) }
    $watchEvent = [pscustomobject]@{
        Event      = $Name
        Request    = if ($Snapshot) { $Snapshot.Request } else { $null }
        Pipeline   = if ($Snapshot) { $Snapshot.Pipeline } else { $null }
        Conflicted = if ($Snapshot) { $Snapshot.Conflicted } else { $false }
        Behind     = if ($Snapshot) { $Snapshot.Behind } else { $false }
        Comments   = @($Comments)
        Error      = if ($ErrorText) { "$ErrorText" } else { $null }
        Actions    = $actions
    };
    [Console]::Out.WriteLine(($watchEvent | ConvertTo-Json -Depth 6 -Compress));
    [Console]::Out.Flush();
    if ($State) { $State.Actions = @() }
}

# Prints an event that no other save follows (terminal events and `none`), then saves the
# state when the event carried pending Actions.
function Write-EventAndSave([string]$Name, $Snapshot, $State)
{
    $hadActions = @($State.Actions).Count -gt 0;
    Write-Event $Name $Snapshot @() $State;
    if ($hadActions) { Save-State $State }
}

# Prints the events of one poll; returns $true when an event ends the watch.
function Invoke-Poll
{
    $snapshot = if ($tracker -eq 'github') { Get-GitHubSnapshot } else { Get-GitLabSnapshot }

    $state = Read-State;

    if ($null -eq $snapshot)
    {
        Write-EventAndSave 'no-request' $null $state;
        return [pscustomobject]@{ Ended = $true; Printed = $true };
    }
    if ($snapshot.Request.State -in 'merged', 'closed')
    {
        Write-EventAndSave $snapshot.Request.State $snapshot $state;
        return [pscustomobject]@{ Ended = $true; Printed = $true };
    }

    $printed = $false;

    # A retarget can create a conflict that the head sha alone does not show, so the
    # conflicts emitted for the old target no longer count. Target is stored on every poll
    # that finds a request, even when no event is printed.
    $target = "$($snapshot.Request.Target)";
    if ($null -ne $state.Target -and $state.Target -cne $target)
    {
        $state.Conflicts = @();
        $state.Behinds = @();
    }
    if ($state.Target -cne $target)
    {
        $state.Target = $target;
        Save-State $state;
    }

    # Only GitLab reports a draft: GitHub runs its checks on a draft pull request. The record
    # clears once the request is ready, so a request put back to draft is reported again.
    # The script marks it ready itself and prints nothing; the event means that failed.
    # The record is written on failure too, so the attempt is not retried.
    if ($tracker -eq 'gitlab' -and $snapshot.Request.Draft -and -not $state.Drafted)
    {
        $ready = Set-GitLabMergeRequestReady $snapshot.Request.Number;
        if ($ready.ExitCode -eq 0)
        {
            $state.Actions = @($state.Actions) + "marked merge request !$($snapshot.Request.Number) ready";
        }
        else
        {
            Write-Event 'draft' $snapshot @() $state $ready.Error;
            $printed = $true;
        }
        $state.Drafted = $true;
        Save-State $state;
    }
    elseif (-not $snapshot.Request.Draft -and $state.Drafted)
    {
        $state.Drafted = $false;
        Save-State $state;
    }

    $headSha = "$($snapshot.Request.HeadSha)";
    if ($snapshot.Conflicted -and $state.Conflicts -notcontains $headSha)
    {
        Write-Event 'conflict' $snapshot @() $state;
        $state.Conflicts = @($state.Conflicts) + $headSha;
        Save-State $state;
        $printed = $true;
    }

    if ($snapshot.Behind -and -not $snapshot.Conflicted -and $state.Behinds -notcontains $headSha)
    {
        Write-Event 'behind' $snapshot @() $state;
        $state.Behinds = @($state.Behinds) + $headSha;
        Save-State $state;
        $printed = $true;
    }

    $pipelineId = "$($snapshot.Pipeline.Id)";
    if ($snapshot.Pipeline.State -eq 'failed' -and $state.Pipelines -notcontains $pipelineId)
    {
        $rerun = $false;
        $stale = $false;
        if ($tracker -eq 'github')
        {
            foreach ($run in @($snapshot.FailedRuns | Where-Object { $_.Cancelled }))
            {
                $run.Job.NoRunner = Test-NoRunnerJob $run.Job.Id;
            }
            $starvedRuns = @($snapshot.FailedRuns | Where-Object { $_.Job.NoRunner });
            foreach ($run in @($snapshot.FailedRuns | Where-Object { -not $_.Job.NoRunner }))
            {
                $run.Job.Aggregate = Test-AggregateJob $run $starvedRuns;
            }

            # A starved job without a run id cannot be re-run, so it counts as a real failure.
            $jobs = @($snapshot.Pipeline.FailedJobs);
            $starved = @($jobs | Where-Object { $_.NoRunner -and $null -ne (Get-RunId $_.Url) });
            $real = @($jobs | Where-Object { -not $_.Aggregate -and $starved -notcontains $_ });
            if ($starved.Count -gt 0 -and $real.Count -eq 0)
            {
                $rerun = Invoke-NoRunnerRerun $starved $headSha $state;
                Save-State $state;
            }

            # Until a re-run run ends, the checks can still list its previous attempt's gate job.
            foreach ($runId in @($real | ForEach-Object { Get-RunId $_.Url } | Select-Object -Unique))
            {
                if ($null -eq $runId -or $state.NoRunnerRuns -notcontains "$headSha|$runId") { continue }
                $status = Get-RunStatus $runId;
                if ($status -and $status -ne 'completed') { $stale = $true }
            }
            foreach ($job in $jobs) { $job.Reruns = [int]$state.NoRunnerReruns["$headSha|$($job.Name)"] }
        }

        if (-not $rerun -and -not $stale)
        {
            Write-Event 'pipeline-failed' $snapshot @() $state;
            $state.Pipelines = @($state.Pipelines) + $pipelineId;
            Save-State $state;
            $printed = $true;
        }
    }

    # The wait for a pipeline is timed per head sha and only counts while the request is
    # ready and not conflicting; the time is kept as Unix seconds.
    if ($snapshot.Pipeline.State -eq 'none' -and -not $snapshot.Request.Draft -and -not $snapshot.Conflicted)
    {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds();
        if ($state.WaitingSha -cne $headSha)
        {
            $state.WaitingSha = $headSha;
            $state.WaitingSince = $now;
            Save-State $state;
        }
        if ($now - $state.WaitingSince -ge $PipelineGraceSeconds -and $state.NoPipelines -notcontains $headSha)
        {
            $started = if ($tracker -eq 'gitlab') { Start-GitLabMergeRequestPipeline $snapshot.ProjectId $snapshot.Request.Number } else { $null }
            if ($started -and $started.ExitCode -eq 0)
            {
                $state.Actions = @($state.Actions) + "started a pipeline for $headSha";
            }
            else
            {
                Write-Event 'no-pipeline' $snapshot @() $state $(if ($started) { $started.Error });
                $printed = $true;
            }
            $state.NoPipelines = @($state.NoPipelines) + $headSha;
            Save-State $state;
        }
    }
    elseif ($null -ne $state.WaitingSha)
    {
        $state.WaitingSha = $null;
        $state.WaitingSince = 0;
        Save-State $state;
    }

    $newComments = @($snapshot.Comments | Where-Object { $state.Comments -notcontains $_.Id });
    if ($newComments.Count -gt 0)
    {
        Write-Event 'comments' $snapshot $newComments $state;
        $state.Comments = @($state.Comments) + @($newComments | ForEach-Object { $_.Id });
        Save-State $state;
        $printed = $true;
    }

    return [pscustomobject]@{ Ended = $false; Printed = $printed };
}

while ($true)
{
    try
    {
        $result = Invoke-Poll;
    }
    catch
    {
        [Console]::Error.WriteLine("Watch-PlanRequest: poll failed: $($_.Exception.Message)");
        [Console]::Error.Flush();
        if ($Once) { exit 1 }
        Start-Sleep -Milliseconds ([int]($IntervalSeconds * 1000));
        continue;
    }

    if ($result.Ended) { exit 0 }
    if ($Once)
    {
        if (-not $result.Printed) { Write-EventAndSave 'none' $null (Read-State) }
        exit 0;
    }
    if ($UntilEvent -and $result.Printed) { exit 0 }

    Start-Sleep -Milliseconds ([int]($IntervalSeconds * 1000));
}
