BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Watch-PlanRequest.ps1';
    $script:RealGit = (Get-Command git).Source;
    $script:Pwsh = (Get-Process -Id $PID).Path;

    # The stub CLI matches its arguments against these shell patterns, most specific first,
    # and answers with the canned files of the matching key. A key answers with
    # KEY.N.out on its Nth call when that file exists, else with KEY.out; KEY.N.rc or
    # KEY.rc holds its exit code and KEY.N.err or KEY.err what it writes to stderr.
    $script:StubKeys = @{
        gh   = @(
            @{ Pattern = 'pr view*'; Key = 'pr' }
            @{ Pattern = 'api graphql*'; Key = 'threads' }
            @{ Pattern = 'repo view*'; Key = 'repo' }
            @{ Pattern = 'api repos/{owner}/{repo}/check-runs/*/annotations'; Key = 'annotations' }
            @{ Pattern = 'run rerun*'; Key = 'rerun' }
            @{ Pattern = 'run view*'; Key = 'runview' }
        )
        glab = @(
            @{ Pattern = 'api --method POST*'; Key = 'pipelinepost' }
            @{ Pattern = 'mr update*'; Key = 'mrupdate' }
            @{ Pattern = 'api projects/:id/merge_requests?*'; Key = 'mrs' }
            @{ Pattern = 'api --paginate --output ndjson projects/*/discussions*'; Key = 'discussions' }
            @{ Pattern = 'api projects/*/jobs*'; Key = 'jobs' }
            @{ Pattern = 'api projects/*/merge_requests/*'; Key = 'mr' }
            @{ Pattern = 'api projects/345/repository/commits/*'; Key = 'commits' }
            @{ Pattern = 'api projects/*'; Key = 'project' }
        )
    };

    # One git config for the whole file, so no repository needs its own identity or
    # commit.gpgsign setting and the developer's ~/.gitconfig is never read. The child
    # pwsh the tests start inherits it through the environment.
    $script:SavedGitConfigGlobal = $env:GIT_CONFIG_GLOBAL;
    $gitConfig = Join-Path $TestDrive 'gitconfig';
    Set-Content -LiteralPath $gitConfig -Value "[user]`n`tname = Test User`n`temail = test@example.com`n[commit]`n`tgpgsign = false`n";
    $env:GIT_CONFIG_GLOBAL = $gitConfig;

    # One template repository per forge, built once and copied per test; never handed to a
    # test.
    $script:RepoTemplates = @{};
    $origins = @{
        github  = 'git@github.com:group/widget.git'
        gitlab  = 'git@gitlab.com:group/widget.git'
        unknown = 'git@git.example.com:group/widget.git'
    };
    foreach ($forge in $origins.Keys)
    {
        $dir = Join-Path $TestDrive "template-$forge";
        New-Item -ItemType Directory -Path $dir -Force | Out-Null;
        'code' | Set-Content -LiteralPath (Join-Path $dir 'file.txt');
        git -C $dir init --quiet --initial-branch=main;
        git -C $dir add -A;
        git -C $dir commit --quiet -m 'initial';
        git -C $dir switch --quiet -c feature/login;
        git -C $dir remote add origin $origins[$forge];
        $script:RepoTemplates[$forge] = $dir;
    }

    function New-Fixture
    {
        param(
            [ValidateSet('github', 'gitlab', 'unknown')]
            [string]$Forge,

            [switch]$NoCli
        )

        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $codeRoot = Join-Path $base 'code';
        $repoRoot = Join-Path $codeRoot 'widget';
        $configHome = Join-Path $base 'config';
        $bin = Join-Path $base 'bin';
        $responses = Join-Path $base 'responses';

        foreach ($dir in $codeRoot, $configHome, $bin, $responses)
        {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null;
        }

        # A fresh copy of the template repository for this forge; its remote URL holds no
        # path, so nothing is rewritten.
        Copy-Item -LiteralPath $script:RepoTemplates[$Forge] -Destination $repoRoot -Recurse;

        New-Item -ItemType SymbolicLink -Path (Join-Path $bin 'git') -Target $script:RealGit | Out-Null;
        $cli = if ($Forge -eq 'gitlab') { 'glab' } else { 'gh' }
        if (-not $NoCli -and $Forge -ne 'unknown')
        {
            $cases = foreach ($entry in $script:StubKeys[$cli])
            {
                "  $($entry.Pattern -replace ' ', '\ ')) key=$($entry.Key) ;;"
            }
            $stub = @(
                '#!/bin/sh'
                "dir='$responses'"
                'case "$*" in'
                $cases
                '  *) echo "stub: unexpected arguments: $*" >&2; exit 99 ;;'
                'esac'
                'n=0'
                '[ -f "$dir/$key.count" ] && n=$(/bin/cat "$dir/$key.count")'
                'n=$((n + 1))'
                'echo "$n" > "$dir/$key.count"'
                'echo "$*" >> "$dir/calls.log"'
                'if [ -f "$dir/$key.$n.out" ]; then /bin/cat "$dir/$key.$n.out"; elif [ -f "$dir/$key.out" ]; then /bin/cat "$dir/$key.out"; fi'
                'if [ -f "$dir/$key.$n.err" ]; then /bin/cat "$dir/$key.$n.err" >&2; elif [ -f "$dir/$key.err" ]; then /bin/cat "$dir/$key.err" >&2; fi'
                'rc=0'
                'if [ -f "$dir/$key.$n.rc" ]; then rc=$(/bin/cat "$dir/$key.$n.rc"); elif [ -f "$dir/$key.rc" ]; then rc=$(/bin/cat "$dir/$key.rc"); fi'
                'exit "$rc"'
            ) -join "`n";
            $stubPath = Join-Path $bin $cli;
            $stub | Set-Content -LiteralPath $stubPath -NoNewline;
            & chmod +x $stubPath;
        }

        return [pscustomobject]@{
            Base       = $base
            CodeRoot   = $codeRoot
            RepoRoot   = $repoRoot
            ConfigHome = $configHome
            Bin        = $bin
            Responses  = $responses
            StatePath  = Join-Path $base 'state.json'
        }
    }

    function Set-Response($Fixture, [string]$Key, $Value, [int]$Call = 0, [int]$ExitCode = 0, [string]$Stderr)
    {
        $name = if ($Call -gt 0) { "$Key.$Call.out" } else { "$Key.out" }
        $suffix = if ($Call -gt 0) { "$Key.$Call" } else { $Key }
        $text = if ($Value -is [string]) { $Value } else { ConvertTo-Json -InputObject $Value -Depth 20 }
        $text | Set-Content -LiteralPath (Join-Path $Fixture.Responses $name);
        if ($ExitCode -ne 0) { "$ExitCode" | Set-Content -LiteralPath (Join-Path $Fixture.Responses "$suffix.rc") }
        if ($Stderr) { $Stderr | Set-Content -LiteralPath (Join-Path $Fixture.Responses "$suffix.err") }
    }

    function New-PullRequest
    {
        param(
            [string]$State = 'OPEN',
            [string]$Sha = 'aaa111',
            [string]$Mergeable = 'MERGEABLE',
            [object[]]$Checks = @(),
            [object[]]$Comments = @(),
            [object[]]$Reviews = @(),
            [string]$Base = 'main',
            [string]$MergeState = 'CLEAN',
            [bool]$Draft = $false
        )

        return [ordered]@{
            number            = 7
            url               = 'https://github.com/group/widget/pull/7'
            state             = $State
            isDraft           = $Draft
            baseRefName       = $Base
            headRefOid        = $Sha
            mergeable         = $Mergeable
            mergeStateStatus  = $MergeState
            statusCheckRollup = @($Checks)
            comments          = @($Comments)
            reviews           = @($Reviews)
        };
    }

    function New-Threads([object[]]$Threads = @())
    {
        # gh api graphql --paginate --slurp prints an array of pages; this is one page.
        return , @(@{ data = @{ repository = @{ pullRequest = @{ reviewThreads = @{ pageInfo = @{ hasNextPage = $false; endCursor = $null }; nodes = @($Threads) } } } } });
    }

    function New-MergeRequest
    {
        param(
            [string]$State = 'opened',
            [string]$Sha = 'bbb222',
            [bool]$Conflicts = $false,
            $Pipeline = $null,
            [string]$Target = 'main',
            [string]$DetailedMergeStatus = 'mergeable',
            [bool]$Draft = $false
        )

        return [ordered]@{
            iid                   = 12
            project_id            = 345
            web_url               = 'https://gitlab.com/group/widget/-/merge_requests/12'
            state                 = $State
            draft                 = $Draft
            target_branch         = $Target
            source_branch         = 'feature/login'
            sha                   = $Sha
            has_conflicts         = $Conflicts
            detailed_merge_status = $DetailedMergeStatus
            head_pipeline         = $Pipeline
        };
    }

    function Set-GitHub($Fixture, $PullRequest, $Threads = (New-Threads), [string]$DefaultBranch = 'main')
    {
        Set-Response $Fixture 'pr' $PullRequest;
        Set-Response $Fixture 'threads' $Threads;
        Set-Response $Fixture 'repo' @{ defaultBranchRef = @{ name = $DefaultBranch } };
    }

    function Set-GitLab($Fixture, $MergeRequest, [object[]]$Discussions = @(), [object[]]$Jobs = @(), [string]$DefaultBranch = 'main', $Commit = $null)
    {
        Set-Response $Fixture 'mrs' (ConvertTo-Json -InputObject @(@{ iid = $MergeRequest.iid; project_id = $MergeRequest.project_id }) -Depth 3);
        Set-Response $Fixture 'mr' $MergeRequest;
        Set-Response $Fixture 'discussions' (@($Discussions | ForEach-Object { ConvertTo-Json -InputObject $_ -Depth 10 -Compress }) -join "`n");
        Set-Response $Fixture 'jobs' (ConvertTo-Json -InputObject @($Jobs) -Depth 10);
        Set-Response $Fixture 'project' @{ id = 345; default_branch = $DefaultBranch };
        if ($null -ne $Commit) { Set-Response $Fixture 'commits' $Commit }
    }

    function Get-CommitsCalls($Fixture)
    {
        $log = Join-Path $Fixture.Responses 'calls.log';
        if (-not (Test-Path -LiteralPath $log)) { return @() }
        return @(Get-Content -LiteralPath $log | Where-Object { $_ -match 'repository/commits/' });
    }

    # Runs the watch in this process with &, the way the child process ran it: working
    # directory, PATH, config and code roots, plain unwrapped error rendering. Everything
    # the call can change is restored afterwards. A watch without -Once polls until it
    # ends, so it runs as a child process instead, which a timeout can kill.
    function Invoke-Watch($Fixture, [string[]]$Extra = @('-Once'), [switch]$DefaultState)
    {
        if ($Extra -notcontains '-Once') { return Invoke-WatchChild $Fixture $Extra -DefaultState:$DefaultState }

        $scriptArguments = @($Extra);
        if (-not $DefaultState) { $scriptArguments += @('-StatePath', $Fixture.StatePath) }
        $namedArguments = @{};
        for ($i = 0; $i -lt $scriptArguments.Count; $i++)
        {
            $name = $scriptArguments[$i].TrimStart('-');
            if ($i + 1 -lt $scriptArguments.Count -and $scriptArguments[$i + 1] -notmatch '^-\w+$')
            {
                $namedArguments[$name] = $scriptArguments[$i + 1];
                $i++;
            }
            else
            {
                $namedArguments[$name] = $true;
            }
        }

        $envValues = @{
            PATH              = $Fixture.Bin
            XDG_CONFIG_HOME   = $Fixture.ConfigHome
            __CODE_ROOT       = $Fixture.CodeRoot
            CLAUDE_PLANS_REPO = $null
        };
        $savedEnv = @{};
        foreach ($name in $envValues.Keys) { $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name) }
        $savedLocation = Get-Location;
        $savedOut = [Console]::Out;
        $savedError = [Console]::Error;
        $savedIn = [Console]::In;
        $savedErrorAction = $global:ErrorActionPreference;
        $savedErrorView = $global:ErrorView;
        $savedRendering = $PSStyle.OutputRendering;
        $savedExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction Ignore;
        $outWriter = [IO.StringWriter]::new();
        $errWriter = [IO.StringWriter]::new();
        $pipeline = @();
        $exitCode = 0;
        try
        {
            foreach ($name in $envValues.Keys) { [Environment]::SetEnvironmentVariable($name, $envValues[$name]) }
            Set-Location -LiteralPath $Fixture.RepoRoot;
            [Console]::SetOut($outWriter);
            [Console]::SetError($errWriter);
            [Console]::SetIn([IO.StringReader]::new(''));
            $global:ErrorView = 'NormalView';
            $PSStyle.OutputRendering = 'PlainText';
            $global:LASTEXITCODE = 0;
            try
            {
                $pipeline = @(& $script:ScriptPath @namedArguments 2>&1 | ForEach-Object {
                        if ($_ -is [System.Management.Automation.ErrorRecord]) { $errWriter.WriteLine(($_ | Out-String).TrimEnd()) } else { $_ }
                    });
                $exitCode = $global:LASTEXITCODE;
            }
            catch
            {
                $errWriter.WriteLine(($_ | Out-String -Width 4096).TrimEnd());
                $exitCode = 1;
            }
        }
        finally
        {
            [Console]::SetOut($savedOut);
            [Console]::SetError($savedError);
            [Console]::SetIn($savedIn);
            foreach ($name in $envValues.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
            Set-Location -LiteralPath $savedLocation.Path;
            $global:ErrorActionPreference = $savedErrorAction;
            $global:ErrorView = $savedErrorView;
            $PSStyle.OutputRendering = $savedRendering;
            if ($savedExitCode) { $global:LASTEXITCODE = $savedExitCode.Value }
            else { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction Ignore }
        }

        $text = $outWriter.ToString() + (@($pipeline | ForEach-Object { "$_" }) -join "`n");
        $lines = @($text -split "`r?`n" | Where-Object { $_.Trim() });
        return [pscustomobject]@{
            ExitCode = $exitCode
            Lines    = $lines
            Events   = @($lines | ForEach-Object { $_ | ConvertFrom-Json })
            Stderr   = $errWriter.ToString()
        }
    }

    function Invoke-WatchChild($Fixture, [string[]]$Extra = @('-Once'), [switch]$DefaultState)
    {
        $scriptArguments = @($Extra);
        if (-not $DefaultState) { $scriptArguments += @('-StatePath', $Fixture.StatePath) }

        # -Command rather than -File, so the child renders an uncaught error plain and
        # unwrapped: the default view colours it and wraps it at a console width that differs
        # between hosts. The exit code is the one -File would give.
        $quoted = @($scriptArguments | ForEach-Object { if ($_ -match '^-\w+$') { $_ } else { "'" + ($_ -replace "'", "''") + "'" } });
        $command = "`$ErrorView = 'NormalView'; `$PSStyle.OutputRendering = 'PlainText'; `$global:LASTEXITCODE = 0; " +
        "& '$($script:ScriptPath -replace "'", "''")' $($quoted -join ' '); exit `$LASTEXITCODE";
        $arguments = @('-NoProfile', '-NonInteractive', '-Command', $command);

        # A child process with its own environment and working directory, killed after a
        # timeout so a watch that never ends fails the test instead of hanging the run.
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh);
        foreach ($argument in $arguments) { $startInfo.ArgumentList.Add($argument) }
        $startInfo.WorkingDirectory = $Fixture.RepoRoot;
        $startInfo.RedirectStandardOutput = $true;
        $startInfo.RedirectStandardError = $true;
        $startInfo.UseShellExecute = $false;
        $startInfo.Environment['PATH'] = $Fixture.Bin;
        $startInfo.Environment['XDG_CONFIG_HOME'] = $Fixture.ConfigHome;
        $startInfo.Environment['__CODE_ROOT'] = $Fixture.CodeRoot;
        $startInfo.Environment.Remove('CLAUDE_PLANS_REPO') | Out-Null;

        $process = [System.Diagnostics.Process]::Start($startInfo);
        $stdoutTask = $process.StandardOutput.ReadToEndAsync();
        $stderrTask = $process.StandardError.ReadToEndAsync();
        if (-not $process.WaitForExit(30000))
        {
            $process.Kill($true);
            throw 'Watch-PlanRequest did not exit within 30 seconds.';
        }
        $process.WaitForExit();

        $lines = @($stdoutTask.Result -split "`r?`n" | Where-Object { $_.Trim() });
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Lines    = $lines
            Events   = @($lines | ForEach-Object { $_ | ConvertFrom-Json })
            Stderr   = $stderrTask.Result
        }
    }

    function Set-PipelineStartFails($Fixture)
    {
        Set-Response $Fixture 'pipelinepost' '' -ExitCode 1 -Stderr 'pipeline could not be created';
    }

    function Get-WriteCalls($Fixture, [string]$Pattern = 'mr update*')
    {
        $log = Join-Path $Fixture.Responses 'calls.log';
        if (-not (Test-Path -LiteralPath $log)) { return @() }
        return @(Get-Content -LiteralPath $log | Where-Object { $_ -like $Pattern });
    }

    function Set-RerunFails($Fixture)
    {
        Set-Response $Fixture 'rerun' '' -ExitCode 1 -Stderr 'run cannot be rerun';
    }

    function New-CheckRun([string]$Conclusion = 'CANCELLED', [string]$Url = 'https://github.com/group/widget/actions/runs/1/job/11', [string]$Name = 'test', [string]$StartedAt = '2026-01-01T10:00:00Z', [string]$CompletedAt = '2026-01-01T10:15:00Z')
    {
        return @{ __typename = 'CheckRun'; name = $Name; status = 'COMPLETED'; conclusion = $Conclusion; detailsUrl = $Url; startedAt = $StartedAt; completedAt = $CompletedAt };
    }

    # A failed job that started once the job of New-CheckRun had completed, unless told
    # otherwise.
    function New-GateRun([string]$StartedAt = '2026-01-01T10:15:05Z', [string]$Url = 'https://github.com/group/widget/actions/runs/1/job/12')
    {
        return New-CheckRun -Name 'gate' -Conclusion FAILURE -Url $Url -StartedAt $StartedAt -CompletedAt '2026-01-01T10:16:00Z';
    }

    function Set-Annotations($Fixture, [string]$Message = 'The job was not acquired by Runner of type hosted even after multiple attempts', [int]$ExitCode = 0, [string]$Stderr)
    {
        $annotations = ConvertTo-Json -InputObject @(@{ annotation_level = 'failure'; message = $Message });
        Set-Response $Fixture 'annotations' $annotations -ExitCode $ExitCode -Stderr $Stderr;
    }

    function Get-EventNames($Result)
    {
        return @($Result.Events | ForEach-Object { $_.Event });
    }
}

AfterAll {
    $env:GIT_CONFIG_GLOBAL = $script:SavedGitConfigGlobal;
}

Describe 'Watch-PlanRequest' {

    Context 'GitHub events' {

        It 'prints no-request when the branch has no pull request' {
            $f = New-Fixture -Forge github;
            Set-Response $f 'pr' '' -ExitCode 1 -Stderr 'no pull requests found for branch "feature/login"';

            $result = Invoke-Watch $f;

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('no-request');
            $result.Events[0].Request | Should -BeNullOrEmpty;
        }

        It 'prints merged and reads the branch it was given' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -State MERGED);

            $result = Invoke-Watch $f @('-Once', '-Branch', 'other/branch');

            Get-EventNames $result | Should -Be @('merged');
            $result.Events[0].Request.Number | Should -Be 7;
            $result.Events[0].Request.State | Should -Be 'merged';
            Get-Content -LiteralPath (Join-Path $f.Responses 'calls.log') | Select-Object -First 1 | Should -BeLike 'pr view other/branch --json *';
        }

        It 'prints closed' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -State CLOSED);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('closed');
        }

        It 'prints conflict with the request fields' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Sha 'abc123');

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('conflict');
            $result.Lines.Count | Should -Be 1;
            $event = $result.Events[0];
            $event.Conflicted | Should -BeTrue;
            $event.Request.Url | Should -Be 'https://github.com/group/widget/pull/7';
            $event.Request.State | Should -Be 'open';
            $event.Request.Target | Should -Be 'main';
            $event.Request.TargetIsDefault | Should -BeTrue;
            $event.Request.HeadSha | Should -Be 'abc123';
            $event.Pipeline.State | Should -Be 'none';
            @($event.Comments).Count | Should -Be 0;
        }

        It 'reports TargetIsDefault false when the target is not the default branch' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Base 'release');

            (Invoke-Watch $f).Events[0].Request.TargetIsDefault | Should -BeFalse;
        }

        It 'prints pipeline-failed with the failed checks once the checks are done' {
            $f = New-Fixture -Forge github;
            $checks = @(
                @{ __typename = 'CheckRun'; name = 'lint'; status = 'COMPLETED'; conclusion = 'SUCCESS'; detailsUrl = 'https://github.com/group/widget/actions/runs/1/job/10' }
                @{ __typename = 'CheckRun'; name = 'test'; status = 'COMPLETED'; conclusion = 'FAILURE'; detailsUrl = 'https://github.com/group/widget/actions/runs/1/job/11' }
                @{ __typename = 'StatusContext'; context = 'ci/legacy'; state = 'ERROR'; targetUrl = 'https://ci.example.com/5' }
            );
            Set-GitHub $f (New-PullRequest -Checks $checks -Sha 'sha9');

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $pipeline = $result.Events[0].Pipeline;
            $pipeline.State | Should -Be 'failed';
            $pipeline.Id | Should -Be 'sha9';
            @($pipeline.FailedJobs).Count | Should -Be 2;
            $pipeline.FailedJobs[0].Name | Should -Be 'test';
            $pipeline.FailedJobs[0].Id | Should -Be '11';
            $pipeline.FailedJobs[0].Url | Should -Be 'https://github.com/group/widget/actions/runs/1/job/11';
            $pipeline.FailedJobs[1].Name | Should -Be 'ci/legacy';
        }

        It 'reports running and no event while a check is still in progress' {
            $f = New-Fixture -Forge github;
            $checks = @(
                @{ __typename = 'CheckRun'; name = 'test'; status = 'COMPLETED'; conclusion = 'FAILURE'; detailsUrl = 'u1' }
                @{ __typename = 'CheckRun'; name = 'build'; status = 'IN_PROGRESS'; conclusion = ''; detailsUrl = 'u2' }
            );
            Set-GitHub $f (New-PullRequest -Checks $checks);

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('none');
        }

        It 'prints comments from conversation, reviews and inline threads' {
            $f = New-Fixture -Forge github;
            $pr = New-PullRequest `
                -Comments @(@{ id = 'IC_1'; author = @{ login = 'ann' }; body = 'General note'; url = 'https://github.com/group/widget/pull/7#issuecomment-1' }) `
                -Reviews @(
                @{ id = 'PRR_1'; author = @{ login = 'bob' }; body = 'Please rework'; state = 'CHANGES_REQUESTED' }
                @{ id = 'PRR_2'; author = @{ login = 'bob' }; body = ''; state = 'COMMENTED' }
            );
            $threads = New-Threads @(
                @{ isResolved = $true; path = 'src/a.ps1'; line = 4; comments = @{ nodes = @(
                            @{ databaseId = 901; body = 'Rename this'; url = 'https://github.com/group/widget/pull/7#discussion_r901'; path = 'src/a.ps1'; line = 4; author = @{ login = 'cid' } }
                        )
                    }
                }
            );
            Set-GitHub $f $pr $threads;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('comments');
            $comments = @($result.Events[0].Comments);
            $comments.Count | Should -Be 3;
            $comments[0].Id | Should -Be 'IC_1';
            $comments[0].Author | Should -Be 'ann';
            $comments[0].Body | Should -Be 'General note';
            $comments[1].Id | Should -Be 'PRR_1';
            $comments[2].Id | Should -Be '901';
            $comments[2].Path | Should -Be 'src/a.ps1';
            $comments[2].Line | Should -Be 4;
            $comments[2].Resolved | Should -BeTrue;
            $comments[2].Url | Should -Be 'https://github.com/group/widget/pull/7#discussion_r901';
            foreach ($comment in $comments) { $comment.PSObject.Properties.Name | Should -Contain 'DiscussionId'; $comment.DiscussionId | Should -BeNullOrEmpty }
            Get-Content -LiteralPath (Join-Path $f.Responses 'calls.log') | Where-Object { $_ -like 'api graphql*' } | Should -BeLike '*owner=group*name=widget*number=7*';
        }
    }

    Context 'GitHub jobs that no runner picked up' {

        It 'marks a cancelled job with the annotation as NoRunner' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f;
            Set-RerunFails $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $job = $result.Events[0].Pipeline.FailedJobs[0];
            $job.NoRunner | Should -BeTrue;
            $job.Reruns | Should -Be 0;
            Get-WriteCalls $f 'api repos*' | Should -Be 'api repos/{owner}/{repo}/check-runs/11/annotations';
        }

        It 'ignores casing and surrounding space in the annotation message' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f '  THE JOB WAS NOT ACQUIRED BY RUNNER OF TYPE HOSTED EVEN AFTER MULTIPLE ATTEMPTS ';
            Set-RerunFails $f;

            (Invoke-Watch $f).Events[0].Pipeline.FailedJobs[0].NoRunner | Should -BeTrue;
        }

        It 'leaves NoRunner false for a cancelled job with another annotation' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f 'The job was not acquired by Runner of type self-hosted even after multiple attempts';

            $job = (Invoke-Watch $f).Events[0].Pipeline.FailedJobs[0];

            $job.NoRunner | Should -BeFalse;
            $job.Reruns | Should -Be 0;
        }

        It 'leaves NoRunner false for a failed job and reads no annotations' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun -Conclusion FAILURE));
            Set-Annotations $f;

            $job = (Invoke-Watch $f).Events[0].Pipeline.FailedJobs[0];

            $job.NoRunner | Should -BeFalse;
            $job.Reruns | Should -Be 0;
            Get-WriteCalls $f 'api repos*' | Should -BeNullOrEmpty;
        }

        It 'leaves NoRunner false for a job without an id and reads no annotations' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun -Url 'https://ci.example.com/5'));
            Set-Annotations $f;

            $job = (Invoke-Watch $f).Events[0].Pipeline.FailedJobs[0];

            $job.NoRunner | Should -BeFalse;
            $job.Reruns | Should -Be 0;
            Get-WriteCalls $f 'api repos*' | Should -BeNullOrEmpty;
        }

        It 'leaves NoRunner false when the annotations cannot be read' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f -ExitCode 1 -Stderr 'HTTP 502';

            $result = Invoke-Watch $f;

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.FailedJobs[0].NoRunner | Should -BeFalse;
        }

        It 'reads no annotations for a head sha whose failure was already printed' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f 'some other message';

            Get-EventNames (Invoke-Watch $f) | Should -Be @('pipeline-failed');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');

            @(Get-WriteCalls $f 'api repos*').Count | Should -Be 1;
        }

        It 're-runs a starved job and prints no pipeline event' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('none');
            Get-WriteCalls $f 'run rerun*' | Should -Be 'run rerun 1 --failed';
            @($result.Events[0].Actions) | Should -Be "re-ran job 'test' of aaa111, which no runner picked up (1 re-run(s) so far): https://github.com/group/widget/actions/runs/1/job/11";
            @((Get-Content -Raw -LiteralPath $f.StatePath | ConvertFrom-Json).Pipelines).Count | Should -Be 0;
        }

        It 'makes one re-run for two starved jobs of one run' {
            $f = New-Fixture -Forge github;
            $checks = @(
                New-CheckRun
                New-CheckRun -Name 'build' -Url 'https://github.com/group/widget/actions/runs/1/job/12'
            );
            Set-GitHub $f (New-PullRequest -Checks $checks);
            Set-Annotations $f;

            $result = Invoke-Watch $f;

            Get-WriteCalls $f 'run rerun*' | Should -Be 'run rerun 1 --failed';
            @($result.Events[0].Actions).Count | Should -Be 2;
        }

        It 'makes one re-run for each run with a starved job' {
            $f = New-Fixture -Forge github;
            $checks = @(
                New-CheckRun
                New-CheckRun -Name 'build' -Url 'https://github.com/group/widget/actions/runs/2/job/12'
            );
            Set-GitHub $f (New-PullRequest -Checks $checks);
            Set-Annotations $f;

            Invoke-Watch $f | Out-Null;

            Get-WriteCalls $f 'run rerun*' | Sort-Object | Should -Be @('run rerun 1 --failed', 'run rerun 2 --failed');
        }

        It 're-runs a job each of five times it starves and keeps one sentence for it' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -State MERGED);
            foreach ($call in 1..5)
            {
                $url = "https://github.com/group/widget/actions/runs/1/job/$call";
                Set-Response $f 'pr' (New-PullRequest -Checks (New-CheckRun -Url $url)) -Call $call;
            }
            Set-Annotations $f;

            $result = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0');

            Get-EventNames $result | Should -Be @('merged');
            @(Get-WriteCalls $f 'run rerun*').Count | Should -Be 5;
            @($result.Events[0].Actions) | Should -Be "re-ran job 'test' of aaa111, which no runner picked up (5 re-run(s) so far): https://github.com/group/widget/actions/runs/1/job/5";
        }

        It 're-runs nothing when another job failed too' {
            $f = New-Fixture -Forge github;
            $checks = @(
                New-CheckRun
                New-CheckRun -Name 'lint' -Conclusion FAILURE -Url 'https://github.com/group/widget/actions/runs/1/job/12' -CompletedAt '2026-01-01T10:01:00Z'
            );
            Set-GitHub $f (New-PullRequest -Checks $checks);
            Set-Annotations $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.FailedJobs[0].NoRunner | Should -BeTrue;
            Get-WriteCalls $f 'run rerun*' | Should -BeNullOrEmpty;
        }

        It 'gives the re-run count of each job in a mixed set' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f;
            Invoke-Watch $f | Out-Null;
            $checks = @(
                New-CheckRun
                New-CheckRun -Name 'lint' -Conclusion FAILURE -Url 'https://github.com/group/widget/actions/runs/1/job/12' -CompletedAt '2026-01-01T10:01:00Z'
            );
            Set-GitHub $f (New-PullRequest -Checks $checks);

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.FailedJobs[0].Reruns | Should -Be 1;
            $result.Events[0].Pipeline.FailedJobs[1].Reruns | Should -Be 0;
        }

        It 'prints pipeline-failed when one of two re-runs fails' {
            $f = New-Fixture -Forge github;
            $checks = @(
                New-CheckRun
                New-CheckRun -Name 'build' -Url 'https://github.com/group/widget/actions/runs/2/job/12'
            );
            Set-GitHub $f (New-PullRequest -Checks $checks);
            Set-Annotations $f;
            Set-Response $f 'rerun' '' -Call 2 -ExitCode 1 -Stderr 'run cannot be rerun';

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            @($result.Events[0].Actions) | Should -Be @(
                "re-ran job 'test' of aaa111, which no runner picked up (1 re-run(s) so far): https://github.com/group/widget/actions/runs/1/job/11"
                'could not re-run the failed jobs of run 2: run cannot be rerun'
            );
            $result.Events[0].Pipeline.FailedJobs[0].Reruns | Should -Be 1;
            $result.Events[0].Pipeline.FailedJobs[1].Reruns | Should -Be 0;
        }

        It 'waits for a run that is not completed before it re-runs it' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f;
            Set-Response $f 'runview' @{ status = 'completed' };
            Set-Response $f 'runview' @{ status = 'in_progress' } -Call 1;

            $first = Invoke-Watch $f;

            Get-EventNames $first | Should -Be @('none');
            @($first.Events[0].Actions).Count | Should -Be 0;
            Get-WriteCalls $f 'run rerun*' | Should -BeNullOrEmpty;
            $state = Get-Content -Raw -LiteralPath $f.StatePath | ConvertFrom-Json;
            @($state.Pipelines).Count | Should -Be 0;
            @($state.NoRunnerReruns.PSObject.Properties).Count | Should -Be 0;

            $second = Invoke-Watch $f;

            Get-WriteCalls $f 'run view*' | Should -Be @('run view 1 --json status', 'run view 1 --json status');
            Get-WriteCalls $f 'run rerun*' | Should -Be 'run rerun 1 --failed';
            @($second.Events[0].Actions)[0] | Should -BeLike '*(1 re-run(s) so far)*';
        }

        It 're-runs when the run status cannot be read' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f;
            Set-Response $f 'runview' '' -ExitCode 1 -Stderr 'HTTP 502';

            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');

            Get-WriteCalls $f 'run rerun*' | Should -Be 'run rerun 1 --failed';
        }

        It 're-runs a starved job beside the aggregate job it failed' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), (New-GateRun)));
            Set-Annotations $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('none');
            Get-WriteCalls $f 'run rerun*' | Should -Be 'run rerun 1 --failed';
            @($result.Events[0].Actions).Count | Should -Be 1;
            @($result.Events[0].Actions)[0] | Should -BeLike "re-ran job 'test' *";
            $counts = (Get-Content -Raw -LiteralPath $f.StatePath | ConvertFrom-Json).NoRunnerReruns;
            @($counts.PSObject.Properties.Name) | Should -Be 'aaa111|test';
        }

        It 'keeps re-running a starved job with its aggregate job' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), (New-GateRun)));
            Set-Annotations $f;

            foreach ($poll in 1..3) { Get-EventNames (Invoke-Watch $f) | Should -Be @('none') }

            @(Get-WriteCalls $f 'run rerun*').Count | Should -Be 3;
        }

        It 'counts a job started the moment the starved job completed as aggregate' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), (New-GateRun -StartedAt '2026-01-01T10:15:00Z')));
            Set-Annotations $f;

            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');

            @(Get-WriteCalls $f 'run rerun*').Count | Should -Be 1;
        }

        It 'compares timestamps with offsets as instants' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), (New-GateRun -StartedAt '2026-01-01T11:14:00+01:00')));
            Set-Annotations $f;

            Get-EventNames (Invoke-Watch $f) | Should -Be @('pipeline-failed');
        }

        It 'treats a failed job as real when it <Case>' -ForEach @(
            @{ Case = 'started before the starved job completed'; StartedAt = '2026-01-01T10:14:59Z'; Run = 1 }
            @{ Case = 'is in another run'; StartedAt = '2026-01-01T10:20:00Z'; Run = 2 }
            @{ Case = 'has no start time'; StartedAt = ''; Run = 1 }
            @{ Case = 'has the zero start time'; StartedAt = '0001-01-01T00:00:00Z'; Run = 1 }
            @{ Case = 'has an unreadable start time'; StartedAt = 'soon'; Run = 1 }
        ) {
            $f = New-Fixture -Forge github;
            $gate = New-GateRun -StartedAt $StartedAt -Url "https://github.com/group/widget/actions/runs/$Run/job/12";
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), $gate));
            Set-Annotations $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.FailedJobs[1].Aggregate | Should -BeFalse;
            Get-WriteCalls $f 'run rerun*' | Should -BeNullOrEmpty;
        }

        It 'treats a failed job as real when the starved job has no completion time' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun -CompletedAt ''), (New-GateRun)));
            Set-Annotations $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.FailedJobs[1].Aggregate | Should -BeFalse;
        }

        It 'flags starved, aggregate and real failures and re-runs nothing' {
            $f = New-Fixture -Forge github;
            $lint = New-CheckRun -Name 'lint' -Conclusion FAILURE -Url 'https://github.com/group/widget/actions/runs/1/job/13' -CompletedAt '2026-01-01T10:01:00Z';
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), (New-GateRun), $lint));
            Set-Annotations $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $jobs = @($result.Events[0].Pipeline.FailedJobs);
            $jobs.NoRunner | Should -Be @($true, $false, $false);
            $jobs.Aggregate | Should -Be @($false, $true, $false);
            Get-WriteCalls $f 'run rerun*' | Should -BeNullOrEmpty;
        }

        It 'keeps the flags when the re-run fails beside an aggregate job' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), (New-GateRun)));
            Set-Annotations $f;
            Set-RerunFails $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $jobs = @($result.Events[0].Pipeline.FailedJobs);
            $jobs.NoRunner | Should -Be @($true, $false);
            $jobs.Aggregate | Should -Be @($false, $true);
        }

        It 'prints a failure with no starved job anywhere as before' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-GateRun));

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.FailedJobs[0].Aggregate | Should -BeFalse;
            Get-WriteCalls $f 'run rerun*' | Should -BeNullOrEmpty;
        }

        It 'waits out the old gate failure while the re-run is in progress' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), (New-GateRun)));
            Set-Annotations $f;
            Set-Response $f 'runview' @{ status = 'completed' };
            Set-Response $f 'runview' @{ status = 'in_progress' } -Call 2;
            Invoke-Watch $f | Out-Null;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun -Conclusion SUCCESS), (New-GateRun)));
            $before = Get-Content -Raw -LiteralPath $f.StatePath;

            $second = Invoke-Watch $f;

            Get-EventNames $second | Should -Be @('none');
            (Get-Content -Raw -LiteralPath $f.StatePath | ConvertFrom-Json).Pipelines | Should -BeNullOrEmpty;
            ($before | ConvertFrom-Json).NoRunnerRuns | Should -Be 'aaa111|1';

            Get-EventNames (Invoke-Watch $f) | Should -Be @('pipeline-failed');
            @(Get-WriteCalls $f 'run view*').Count | Should -Be 3;
        }

        It 'prints a failure of a re-run run when its status cannot be read' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), (New-GateRun)));
            Set-Annotations $f;
            Invoke-Watch $f | Out-Null;
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun -Conclusion SUCCESS), (New-GateRun)));
            Set-Response $f 'runview' '' -ExitCode 1 -Stderr 'HTTP 502';

            Get-EventNames (Invoke-Watch $f) | Should -Be @('pipeline-failed');
        }

        It 'reads no run status for a failure in a run never re-run' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-GateRun));

            Get-EventNames (Invoke-Watch $f) | Should -Be @('pipeline-failed');

            Get-WriteCalls $f 'run view*' | Should -BeNullOrEmpty;
        }

        It 'treats a failed status context beside a starved job as real' {
            $f = New-Fixture -Forge github;
            $context = @{ __typename = 'StatusContext'; context = 'ci/legacy'; state = 'ERROR'; targetUrl = 'https://ci.example.com/5' };
            Set-GitHub $f (New-PullRequest -Checks @((New-CheckRun), $context));
            Set-Annotations $f;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.FailedJobs[1].Name | Should -Be 'ci/legacy';
            $result.Events[0].Pipeline.FailedJobs[1].Aggregate | Should -BeFalse;
            Get-WriteCalls $f 'run rerun*' | Should -BeNullOrEmpty;
        }

        It 're-runs nothing for an annotation with another message' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f 'The operation was canceled.';

            Get-EventNames (Invoke-Watch $f) | Should -Be @('pipeline-failed');
            Get-WriteCalls $f 'run rerun*' | Should -BeNullOrEmpty;
        }

        It 'prints pipeline-failed with the count and the error when a re-run fails' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f;
            Set-Response $f 'rerun' '' -Call 2 -ExitCode 1 -Stderr 'run cannot be rerun';
            Invoke-Watch $f | Out-Null;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $job = $result.Events[0].Pipeline.FailedJobs[0];
            $job.NoRunner | Should -BeTrue;
            $job.Reruns | Should -Be 1;
            @($result.Events[0].Actions) | Should -Be 'could not re-run the failed jobs of run 1: run cannot be rerun';

            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            @(Get-WriteCalls $f 'run rerun*').Count | Should -Be 2;
        }

        It 'counts re-runs per head sha' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f;
            Invoke-Watch $f | Out-Null;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun) -Sha 'ccc333');

            $result = Invoke-Watch $f;

            @($result.Events[0].Actions)[0] | Should -BeLike "re-ran job 'test' of ccc333, *(1 re-run(s) so far)*";
        }

        It 'takes the normal passed path once a re-run job passes' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun));
            Set-Annotations $f;
            Invoke-Watch $f | Out-Null;
            Set-GitHub $f (New-PullRequest -Checks (New-CheckRun -Conclusion SUCCESS));

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('none');
            @($result.Events[0].Actions).Count | Should -Be 0;
            @(Get-WriteCalls $f 'run rerun*').Count | Should -Be 1;
        }
    }

    Context 'GitLab events' {

        It 'prints no-request when the branch has no merge request' {
            $f = New-Fixture -Forge gitlab;
            Set-Response $f 'mrs' '[]';

            Get-EventNames (Invoke-Watch $f) | Should -Be @('no-request');
            Get-Content -LiteralPath (Join-Path $f.Responses 'calls.log') | Should -Be @('api projects/:id/merge_requests?source_branch=feature%2Flogin&order_by=created_at&sort=desc&per_page=1');
        }

        It 'watches the newest of several merge requests for one branch' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true);
            Set-Response $f 'mrs' (ConvertTo-Json -InputObject @(@{ iid = 13; project_id = 345; state = 'opened' }, @{ iid = 12; project_id = 345; state = 'closed' }));

            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');
            Get-Content -LiteralPath (Join-Path $f.Responses 'calls.log') | Should -Contain 'api projects/345/merge_requests/13';
        }

        It 'reads a merge request whose description holds the not-found phrase as a request' {
            $f = New-Fixture -Forge gitlab;
            $mr = New-MergeRequest -Conflicts $true;
            $mr['description'] = 'Fixes: no open merge request available for "feature/login"';
            Set-GitLab $f $mr;

            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');
        }

        It 'prints merged' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -State merged);

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('merged');
            $result.Events[0].Request.Number | Should -Be 12;
        }

        It 'prints closed' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -State closed);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('closed');
        }

        It 'prints conflict with the request fields' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'def456' -Target 'develop') -DefaultBranch 'main';

            $event = (Invoke-Watch $f).Events[0];

            $event.Event | Should -Be 'conflict';
            $event.Conflicted | Should -BeTrue;
            $event.Request.Url | Should -Be 'https://gitlab.com/group/widget/-/merge_requests/12';
            $event.Request.State | Should -Be 'open';
            $event.Request.Target | Should -Be 'develop';
            $event.Request.TargetIsDefault | Should -BeFalse;
            $event.Request.HeadSha | Should -Be 'def456';
        }

        It 'prints pipeline-failed with the failed jobs' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 555; status = 'failed'; web_url = 'https://gitlab.com/group/widget/-/pipelines/555' };
            $jobs = @(@{ id = 77; name = 'unit-tests'; web_url = 'https://gitlab.com/group/widget/-/jobs/77' });
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Jobs $jobs;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.State | Should -Be 'failed';
            $result.Events[0].Pipeline.Id | Should -Be 555;
            $result.Events[0].Pipeline.FailedJobs[0].Name | Should -Be 'unit-tests';
            $result.Events[0].Pipeline.FailedJobs[0].Id | Should -Be 77;
            $result.Events[0].Pipeline.FailedJobs[0].Url | Should -Be 'https://gitlab.com/group/widget/-/jobs/77';
        }

        It 'maps a running pipeline to running and prints nothing' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Pipeline @{ id = 556; status = 'running' });

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('none');
            Test-Path (Join-Path $f.Responses 'jobs.count') | Should -BeFalse;
        }

        It 'prints comments from discussions and skips system notes' {
            $f = New-Fixture -Forge gitlab;
            $discussions = @(
                @{ id = 'd1'; notes = @(
                        @{ id = 1001; body = 'Fix the typo'; system = $false; resolvable = $true; resolved = $false; author = @{ username = 'dee' }; position = @{ new_path = 'README.md'; new_line = 9 } }
                        @{ id = 1002; body = 'added 1 commit'; system = $true; resolvable = $false; author = @{ username = 'dee' } }
                    )
                }
                @{ id = 'd2'; notes = @(
                        @{ id = 1003; body = 'Looks good'; system = $false; resolvable = $false; author = @{ username = 'eve' }; position = $null }
                    )
                }
            );
            Set-GitLab $f (New-MergeRequest) -Discussions $discussions;

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('comments');
            $comments = @($result.Events[0].Comments);
            $comments.Count | Should -Be 2;
            $comments[0].Id | Should -Be '1001';
            $comments[0].Author | Should -Be 'dee';
            $comments[0].Path | Should -Be 'README.md';
            $comments[0].Line | Should -Be 9;
            $comments[0].Resolved | Should -BeFalse;
            $comments[0].Url | Should -Be 'https://gitlab.com/group/widget/-/merge_requests/12#note_1001';
            $comments[0].DiscussionId | Should -Be 'd1';
            $comments[1].Id | Should -Be '1003';
            $comments[1].Resolved | Should -BeNullOrEmpty;
            $comments[1].DiscussionId | Should -Be 'd2';
        }
    }

    Context 'draft event' {

        It 'marks a GitLab draft ready once and prints no draft event' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);

            $first = Invoke-Watch $f;

            Get-EventNames $first | Should -Be @('none');
            Get-WriteCalls $f | Should -Be @('mr update 12 --ready');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Get-WriteCalls $f | Should -HaveCount 1;
        }

        It 'marks ready again when a GitLab request is ready and then a draft again' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Get-WriteCalls $f | Should -HaveCount 1;

            Set-GitLab $f (New-MergeRequest -Draft $false);
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Get-WriteCalls $f | Should -HaveCount 1;

            Set-GitLab $f (New-MergeRequest -Draft $true);
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Get-WriteCalls $f | Should -HaveCount 2;
        }

        It 'prints draft with Error set to stderr when marking ready fails, once' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Set-Response $f 'mrupdate' '' -ExitCode 1 -Stderr 'glab: 403 Forbidden';

            $first = Invoke-Watch $f;

            Get-EventNames $first | Should -Be @('draft');
            $first.Events[0].Error | Should -Be 'glab: 403 Forbidden';
            $first.Events[0].Request.Draft | Should -BeTrue;
            @($first.Events[0].Actions) | Should -HaveCount 0;
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Get-WriteCalls $f | Should -HaveCount 1;
        }

        It 'falls back to stdout for Error when stderr is empty' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Set-Response $f 'mrupdate' 'could not update' -ExitCode 1;

            (Invoke-Watch $f).Events[0].Error | Should -Be 'could not update';
        }

        It 'carries the action in the next event and an empty list in the one after' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Set-Response $f 'mr' (New-MergeRequest -Draft $true) -Call 1;
            Set-Response $f 'mr' (New-MergeRequest -Draft $true -Conflicts $true) -Call 2;

            $conflict = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0.1');
            Get-EventNames $conflict | Should -Be @('conflict');
            @($conflict.Events[0].Actions) | Should -Be @('marked merge request !12 ready');
            $conflict.Events[0].Error | Should -BeNullOrEmpty;

            Set-GitLab $f (New-MergeRequest -Draft $true -Conflicts $true -Sha 'ccc333');
            $again = Invoke-Watch $f;
            Get-EventNames $again | Should -Be @('conflict');
            @($again.Events[0].Actions) | Should -HaveCount 0;
        }

        It 'carries the action in the none event of -Once and then an empty list' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);

            $first = Invoke-Watch $f;
            Get-EventNames $first | Should -Be @('none');
            @($first.Events[0].Actions) | Should -Be @('marked merge request !12 ready');

            $second = Invoke-Watch $f;
            Get-EventNames $second | Should -Be @('none');
            @($second.Events[0].Actions) | Should -HaveCount 0;
        }

        It 'reports the exit code as Error when a failed write prints nothing' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Set-Response $f 'mrupdate' '' -ExitCode 3;

            (Invoke-Watch $f).Events[0].Error | Should -Be 'exit code 3';
        }

        It 'carries the action in a later merged event' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Set-Response $f 'mr' (New-MergeRequest -Draft $true) -Call 1;
            Set-Response $f 'mr' (New-MergeRequest -State merged) -Call 2;

            $merged = Invoke-Watch $f @('-IntervalSeconds', '0.1');

            Get-EventNames $merged | Should -Be @('merged');
            @($merged.Events[0].Actions) | Should -Be @('marked merge request !12 ready');
        }

        It 'does not exit under UntilEvent on a successful mark-ready' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Set-Response $f 'mr' (New-MergeRequest -Draft $true) -Call 1;
            Set-Response $f 'mr' (New-MergeRequest -Draft $true -Conflicts $true) -Call 2;

            $result = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('conflict');
            @($result.Events[0].Actions) | Should -Be @('marked merge request !12 ready');
            Get-Content -LiteralPath (Join-Path $f.Responses 'mr.count') | Should -Be '2';
            Get-WriteCalls $f | Should -HaveCount 1;
        }

        It 'carries Draft false on a GitLab request that is ready' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true);

            (Invoke-Watch $f).Events[0].Request.Draft | Should -BeFalse;
        }

        It 'prints no draft for a GitHub draft and carries Draft true' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Draft $true -Mergeable CONFLICTING);

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('conflict');
            $result.Events[0].Request.Draft | Should -BeTrue;
            @($result.Events[0].Actions) | Should -HaveCount 0;
        }

        It 'makes no write call and prints nothing for a GitHub draft' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Draft $true);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Get-WriteCalls $f '*update*' | Should -HaveCount 0;
            Get-WriteCalls $f 'pr edit*' | Should -HaveCount 0;
            Get-WriteCalls $f 'pr ready*' | Should -HaveCount 0;
        }

        It 'prints draft before every other event of the poll' {
            $f = New-Fixture -Forge gitlab;
            $discussions = @(@{ id = 'd1'; notes = @(@{ id = 1; body = 'x'; system = $false; author = @{ username = 'a' } }) });
            Set-GitLab $f (New-MergeRequest -Draft $true -Conflicts $true -Pipeline @{ id = 9; status = 'failed' }) -Discussions $discussions -Jobs @(@{ id = 3; name = 'j' });

            Set-Response $f 'mrupdate' '' -ExitCode 1 -Stderr 'nope';

            Get-EventNames (Invoke-Watch $f) | Should -Be @('draft', 'conflict', 'pipeline-failed', 'comments');
        }

        It 'prints only merged for a draft GitLab request that was merged' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -State merged -Draft $true);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('merged');
        }
    }

    Context 'no-pipeline event' {

        It 'prints nothing for a head without a pipeline inside the grace' {
            foreach ($forge in 'github', 'gitlab')
            {
                $f = New-Fixture -Forge $forge;
                if ($forge -eq 'github') { Set-GitHub $f (New-PullRequest) } else { Set-GitLab $f (New-MergeRequest) }

                Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
                Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            }
        }

        It 'prints no-pipeline once after the grace' {
            foreach ($forge in 'github', 'gitlab')
            {
                $f = New-Fixture -Forge $forge;
                if ($forge -eq 'github') { Set-GitHub $f (New-PullRequest) } else { Set-GitLab $f (New-MergeRequest) }
                if ($forge -eq 'gitlab') { Set-PipelineStartFails $f }

                $result = Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0');

                Get-EventNames $result | Should -Be @('no-pipeline');
                $result.Events[0].Pipeline.State | Should -Be 'none';
                Get-EventNames (Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0')) | Should -Be @('none');
            }
        }

        It 'prints no-pipeline once the recorded wait is old enough' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Sha 'bbb222');
            Set-PipelineStartFails $f;
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');

            $state = Get-Content -Raw -LiteralPath $f.StatePath | ConvertFrom-Json;
            $state.WaitingSince = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 121;
            $state | ConvertTo-Json | Set-Content -LiteralPath $f.StatePath;

            Get-EventNames (Invoke-Watch $f) | Should -Be @('no-pipeline');
        }

        It 'prints one more no-pipeline for a new head sha' {
            foreach ($forge in 'github', 'gitlab')
            {
                $f = New-Fixture -Forge $forge;
                $grace = @('-Once', '-PipelineGraceSeconds', '0');
                if ($forge -eq 'github') { Set-GitHub $f (New-PullRequest -Sha 'one') } else { Set-GitLab $f (New-MergeRequest -Sha 'one') }
                if ($forge -eq 'gitlab') { Set-PipelineStartFails $f }
                Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('no-pipeline');

                if ($forge -eq 'github') { Set-GitHub $f (New-PullRequest -Sha 'two') } else { Set-GitLab $f (New-MergeRequest -Sha 'two') }
                Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('no-pipeline');
                Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('none');
            }
        }

        It 'prints no-pipeline for neither forge while the request is a draft' {
            $grace = @('-Once', '-PipelineGraceSeconds', '0');
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Draft $true);
            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('none');

            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('none');
            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('none');
            Get-WriteCalls $f 'api --method POST*' | Should -HaveCount 0;
        }

        It 'posts no pipeline while a GitLab draft could not be marked ready' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Draft $true);
            Set-Response $f 'mrupdate' '' -ExitCode 1 -Stderr 'nope';

            Get-EventNames (Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0')) | Should -Be @('draft');
            Get-WriteCalls $f 'api --method POST*' | Should -HaveCount 0;
        }

        It 'starts the grace over for a head once the draft is ready' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Draft $true);
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Set-GitHub $f (New-PullRequest -Draft $false);
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            (Get-Content -Raw -LiteralPath $f.StatePath | ConvertFrom-Json).WaitingSha | Should -Be 'aaa111';
            Get-EventNames (Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0')) | Should -Be @('no-pipeline');
        }

        It 'prints no-pipeline while the request is conflicting on neither forge' {
            $grace = @('-Once', '-PipelineGraceSeconds', '0');
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING);
            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('conflict');

            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true);
            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('conflict');
            Get-WriteCalls $f 'api --method POST*' | Should -HaveCount 0;
        }

        It 'starts a GitLab pipeline once per head past the grace and prints no event' {
            $f = New-Fixture -Forge gitlab;
            $grace = @('-Once', '-PipelineGraceSeconds', '0');
            Set-GitLab $f (New-MergeRequest -Sha 'one');

            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('none');
            Get-WriteCalls $f 'api --method POST*' | Should -Be @('api --method POST projects/345/merge_requests/12/pipelines');
            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('none');
            Get-WriteCalls $f 'api --method POST*' | Should -HaveCount 1;

            Set-GitLab $f (New-MergeRequest -Sha 'two');
            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('none');
            Get-WriteCalls $f 'api --method POST*' | Should -HaveCount 2;
        }

        It 'posts nothing inside the grace' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Get-WriteCalls $f 'api --method POST*' | Should -HaveCount 0;
        }

        It 'prints no-pipeline with Error when starting a GitLab pipeline fails, once' {
            $f = New-Fixture -Forge gitlab;
            $grace = @('-Once', '-PipelineGraceSeconds', '0');
            Set-GitLab $f (New-MergeRequest);
            Set-PipelineStartFails $f;

            $result = Invoke-Watch $f -Extra $grace;

            Get-EventNames $result | Should -Be @('no-pipeline');
            $result.Events[0].Error | Should -Be 'pipeline could not be created';
            Get-EventNames (Invoke-Watch $f -Extra $grace) | Should -Be @('none');
            Get-WriteCalls $f 'api --method POST*' | Should -HaveCount 1;
        }

        It 'makes no write call and prints no-pipeline with Error null on GitHub' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest);

            $result = Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0');

            Get-EventNames $result | Should -Be @('no-pipeline');
            $result.Events[0].Error | Should -BeNullOrEmpty;
            @($result.Events[0].Actions) | Should -HaveCount 0;
            Get-WriteCalls $f '*' | Where-Object { $_ -notlike 'pr view*' -and $_ -notlike 'repo view*' -and $_ -notlike 'api graphql*' } | Should -HaveCount 0;
        }

        It 'carries the started pipeline in the next event Actions' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Sha 'one');
            Set-Response $f 'mr' (New-MergeRequest -Sha 'one') -Call 1;
            Set-Response $f 'mr' (New-MergeRequest -Sha 'one' -Conflicts $true) -Call 2;

            $next = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0.1', '-PipelineGraceSeconds', '0');

            Get-EventNames $next | Should -Be @('conflict');
            @($next.Events[0].Actions) | Should -Be @('started a pipeline for one');
        }

        It 'treats a GitLab pipeline for another sha as none' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Sha 'new' -Pipeline @{ id = 9; status = 'failed'; sha = 'old'; ref = 'feature/login' });
            Set-PipelineStartFails $f;

            $result = Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0');

            Get-EventNames $result | Should -Be @('no-pipeline');
            $result.Events[0].Pipeline.State | Should -Be 'none';
            $result.Events[0].Pipeline.Id | Should -BeNullOrEmpty;
            Get-CommitsCalls $f | Should -BeNullOrEmpty;
        }

        It 'treats a GitLab pipeline for another sha without a ref as none and makes no commit call' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Sha 'new' -Pipeline @{ id = 9; status = 'failed'; sha = 'old' });
            Set-PipelineStartFails $f;

            $result = Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0');

            Get-EventNames $result | Should -Be @('no-pipeline');
            $result.Events[0].Pipeline.State | Should -Be 'none';
            Get-CommitsCalls $f | Should -BeNullOrEmpty;
        }

        It 'prints no-pipeline for a GitLab head pipeline that was canceled or skipped' {
            foreach ($status in 'canceled', 'skipped')
            {
                $f = New-Fixture -Forge gitlab;
                Set-GitLab $f (New-MergeRequest -Sha 'head' -Pipeline @{ id = 9; status = $status; sha = 'head' });
                Set-PipelineStartFails $f;

                Get-EventNames (Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0')) | Should -Be @('no-pipeline');
            }
        }

        It 'keeps the pipeline of the head sha and prints no-pipeline for none' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Sha 'new' -Pipeline @{ id = 9; status = 'running'; sha = 'new' });

            Get-EventNames (Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0')) | Should -Be @('none');
        }

        It 'prints no-pipeline after pipeline-failed and before comments' {
            $f = New-Fixture -Forge gitlab;
            $discussions = @(@{ id = 'd1'; notes = @(@{ id = 1; body = 'x'; system = $false; author = @{ username = 'a' } }) });
            Set-GitLab $f (New-MergeRequest) -Discussions $discussions;
            Set-PipelineStartFails $f;

            Get-EventNames (Invoke-Watch $f -Extra @('-Once', '-PipelineGraceSeconds', '0')) | Should -Be @('no-pipeline', 'comments');
        }
    }

    Context 'ordering and state' {

        It 'prints conflict, pipeline-failed and comments in that order in one poll' {
            $f = New-Fixture -Forge gitlab;
            $discussions = @(@{ id = 'd1'; notes = @(@{ id = 1; body = 'x'; system = $false; author = @{ username = 'a' } }) });
            Set-GitLab $f (New-MergeRequest -Conflicts $true -Pipeline @{ id = 9; status = 'failed' }) -Discussions $discussions -Jobs @(@{ id = 3; name = 'j' });

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('conflict', 'pipeline-failed', 'comments');
            @($result.Events[0].Comments).Count | Should -Be 0;
            @($result.Events[2].Comments).Count | Should -Be 1;
        }

        It 'prints two events in one poll' {
            $f = New-Fixture -Forge github;
            $checks = @(@{ __typename = 'CheckRun'; name = 'test'; status = 'COMPLETED'; conclusion = 'FAILURE'; detailsUrl = 'u' });
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Checks $checks);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict', 'pipeline-failed');
        }

        It 'lets a terminal event suppress every other event' {
            $f = New-Fixture -Forge github;
            $checks = @(@{ __typename = 'CheckRun'; name = 'test'; status = 'COMPLETED'; conclusion = 'FAILURE'; detailsUrl = 'u' });
            $comments = @(@{ id = 'IC_1'; author = @{ login = 'ann' }; body = 'hi'; url = 'u' });
            Set-GitHub $f (New-PullRequest -State MERGED -Mergeable CONFLICTING -Checks $checks -Comments $comments);

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('merged');
            Test-Path $f.StatePath | Should -BeFalse;
        }

        It 'does not repeat an event already emitted' {
            $f = New-Fixture -Forge github;
            $checks = @(@{ __typename = 'CheckRun'; name = 'test'; status = 'COMPLETED'; conclusion = 'FAILURE'; detailsUrl = 'u' });
            $comments = @(@{ id = 'IC_1'; author = @{ login = 'ann' }; body = 'hi'; url = 'u' });
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Checks $checks -Comments $comments);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict', 'pipeline-failed', 'comments');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
        }

        It 'prints only the comments not emitted before' {
            $f = New-Fixture -Forge github;
            $first = @{ id = 'IC_1'; author = @{ login = 'ann' }; body = 'one'; url = 'u' };
            Set-GitHub $f (New-PullRequest -Comments @($first));
            Invoke-Watch $f | Out-Null;

            Set-GitHub $f (New-PullRequest -Comments @($first, @{ id = 'IC_2'; author = @{ login = 'ann' }; body = 'two'; url = 'u' }));
            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('comments');
            @($result.Events[0].Comments).Id | Should -Be @('IC_2');
        }

        It 'prints behind for a GitHub request whose merge state is BEHIND' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -MergeState BEHIND -Sha 'abc123');

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('behind');
            $result.Events[0].Behind | Should -BeTrue;
            $result.Events[0].Conflicted | Should -BeFalse;
            $result.Events[0].Request.HeadSha | Should -Be 'abc123';
        }

        It 'prints nothing for GitHub merge states CLEAN and UNKNOWN' {
            foreach ($mergeState in 'CLEAN', 'UNKNOWN')
            {
                $f = New-Fixture -Forge github;
                Set-GitHub $f (New-PullRequest -MergeState $mergeState);

                Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            }
        }

        It 'prints only conflict for a GitHub request that is conflicting and DIRTY' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -MergeState DIRTY);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');
        }

        It 'prints only conflict for a GitHub request that is conflicting and BEHIND' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -MergeState BEHIND);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
        }

        It 'prints only conflict for a GitLab request that has conflicts and needs a rebase' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true -DetailedMergeStatus need_rebase);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
        }

        It 'prints behind for a GitLab request that needs a rebase' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -DetailedMergeStatus need_rebase);

            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('behind');
            $result.Events[0].Behind | Should -BeTrue;
        }

        It 'does not report the same behind head sha twice' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -MergeState BEHIND -Sha 'same');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('behind');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
        }

        It 'reports behind again for a new head sha that is behind' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -MergeState BEHIND -Sha 'one');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('behind');

            Set-GitHub $f (New-PullRequest -MergeState BEHIND -Sha 'two');
            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('behind');
            $result.Events[0].Request.HeadSha | Should -Be 'two';
        }

        It 're-reports behind after a retarget with the same head sha' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -MergeState BEHIND -Sha 'same' -Base 'release') -DefaultBranch 'main';
            Get-EventNames (Invoke-Watch $f) | Should -Be @('behind');

            Set-GitHub $f (New-PullRequest -MergeState BEHIND -Sha 'same' -Base 'main');
            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('behind');
            $result.Events[0].Request.Target | Should -Be 'main';
        }

        It 're-arms conflict for a new head sha' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'one');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');

            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'two');
            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('conflict');
            $result.Events[0].Request.HeadSha | Should -Be 'two';
        }

        It 're-arms conflict after a GitHub retarget with the same head sha' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Sha 'same' -Base 'release') -DefaultBranch 'main';
            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');

            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Sha 'same' -Base 'main');
            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('conflict');
            $result.Events[0].Request.Target | Should -Be 'main';
            $result.Events[0].Request.TargetIsDefault | Should -BeTrue;
        }

        It 're-arms conflict after a GitLab retarget with the same head sha' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'same' -Target 'release');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');

            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'same' -Target 'main');
            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('conflict');
            $result.Events[0].Request.Target | Should -Be 'main';
            $result.Events[0].Request.TargetIsDefault | Should -BeTrue;
        }

        It 're-arms conflict after a retarget from the default branch to another branch' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'same' -Target 'main');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');

            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'same' -Target 'release');
            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('conflict');
            $result.Events[0].Request.Target | Should -Be 'release';
            $result.Events[0].Request.TargetIsDefault | Should -BeFalse;
        }

        It 'keeps conflict suppressed for the same target and head sha' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'same');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
        }

        It 'reads a state file without Behinds and emits behind once' {
            $f = New-Fixture -Forge github;
            @{ Conflicts = @(); Pipelines = @(); Comments = @(); Target = 'main' } | ConvertTo-Json | Set-Content -LiteralPath $f.StatePath;
            Set-GitHub $f (New-PullRequest -MergeState BEHIND -Sha 'same');

            Get-EventNames (Invoke-Watch $f) | Should -Be @('behind');
            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');
        }

        It 'records Target without emitting when the state file has none' {
            $f = New-Fixture -Forge gitlab;
            @{ Conflicts = @('same'); Pipelines = @(); Comments = @() } | ConvertTo-Json | Set-Content -LiteralPath $f.StatePath;
            Set-GitLab $f (New-MergeRequest -Conflicts $true -Sha 'same' -Target 'main');

            Get-EventNames (Invoke-Watch $f) | Should -Be @('none');

            (Get-Content -Raw $f.StatePath | ConvertFrom-Json).Target | Should -Be 'main';
        }

        It 'does not repeat pipeline-failed or comments after a retarget' {
            $f = New-Fixture -Forge github;
            $checks = @(@{ __typename = 'CheckRun'; name = 'test'; status = 'COMPLETED'; conclusion = 'FAILURE'; detailsUrl = 'u' });
            $comments = @(@{ id = 'IC_1'; author = @{ login = 'ann' }; body = 'hi'; url = 'u' });
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Sha 'same' -Base 'release' -Checks $checks -Comments $comments);
            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict', 'pipeline-failed', 'comments');

            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Sha 'same' -Base 'main' -Checks $checks -Comments $comments);

            Get-EventNames (Invoke-Watch $f) | Should -Be @('conflict');
        }

        It 'prints none and stores the new Target after a retarget without conflict' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Base 'release');
            Invoke-Watch $f | Out-Null;

            Set-GitHub $f (New-PullRequest -Base 'main');
            $result = Invoke-Watch $f;

            Get-EventNames $result | Should -Be @('none');
            (Get-Content -Raw $f.StatePath | ConvertFrom-Json).Target | Should -Be 'main';
        }

        It 'keeps its state in the git directory by default' {
            $f = New-Fixture -Forge gitlab;
            Set-GitLab $f (New-MergeRequest -Conflicts $true);

            Get-EventNames (Invoke-Watch $f -DefaultState) | Should -Be @('conflict');

            $statePath = Join-Path $f.RepoRoot '.git/fnsh-state.json';
            Test-Path $statePath | Should -BeTrue;
            (Get-Content -Raw $statePath | ConvertFrom-Json).Conflicts | Should -Be @('bbb222');
            Get-EventNames (Invoke-Watch $f -DefaultState) | Should -Be @('none');
        }

        It 'prints none when nothing applies' {
            $f = New-Fixture -Forge github;
            $checks = @(@{ __typename = 'CheckRun'; name = 'test'; status = 'COMPLETED'; conclusion = 'SUCCESS'; detailsUrl = 'u' });
            Set-GitHub $f (New-PullRequest -Checks $checks);

            $result = Invoke-Watch $f;

            $result.ExitCode | Should -Be 0;
            $result.Lines.Count | Should -Be 1;
            $result.Events[0].Event | Should -Be 'none';
        }
    }

    Context 'GitLab merged-results pipelines' {

        BeforeAll {
            $script:Grace = @('-Once', '-PipelineGraceSeconds', '0');
            $script:MergeCommit = @{ id = 'merge1'; parent_ids = @('target1', 'bbb222') };
            $script:RebasedCommit = @{ id = 'merge1'; parent_ids = @('target1', 'rebased1') };
        }

        It 'prints pipeline-failed for a failed pipeline on the merge ref of the head' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 555; status = 'failed'; sha = 'merge1'; ref = 'refs/merge-requests/12/merge' };
            $jobs = @(@{ id = 77; name = 'unit-tests'; web_url = 'https://gitlab.com/group/widget/-/jobs/77' });
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Jobs $jobs -Commit $script:MergeCommit;

            $result = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.Id | Should -Be 555;
            $result.Events[0].Pipeline.FailedJobs[0].Name | Should -Be 'unit-tests';
        }

        It 'prints pipeline-failed for a failed pipeline on the train ref of the head' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 556; status = 'failed'; sha = 'merge1'; ref = 'refs/merge-requests/12/train' };
            $jobs = @(@{ id = 78; name = 'unit-tests'; web_url = 'https://gitlab.com/group/widget/-/jobs/78' });
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Jobs $jobs -Commit $script:MergeCommit;

            $result = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $result | Should -Be @('pipeline-failed');
            $result.Events[0].Pipeline.FailedJobs[0].Name | Should -Be 'unit-tests';
        }

        It 'counts a running pipeline on the merge ref of the head as the pipeline' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 557; status = 'running'; sha = 'merge1'; ref = 'refs/merge-requests/12/merge' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $script:MergeCommit;

            $result = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $result | Should -Not -Contain 'no-pipeline';
            Get-EventNames $result | Should -Be @('none');
        }

        It 'counts a merge ref pipeline built from another head as none' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 558; status = 'failed'; sha = 'merge1'; ref = 'refs/merge-requests/12/merge' };
            $stale = @{ id = 'merge1'; parent_ids = @('target1', 'old999') };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $stale;
            Set-PipelineStartFails $f;

            $result = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $result | Should -Be @('no-pipeline');
            $result.Events[0].Pipeline.State | Should -Be 'none';
        }

        It 'fetches the commit of a merged-results pipeline once across polls' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 559; status = 'failed'; sha = 'merge1'; ref = 'refs/merge-requests/12/merge' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $script:MergeCommit;
            Set-Response $f 'mr' (New-MergeRequest -State 'merged' -Pipeline $pipeline) -Call 3;

            $result = Invoke-Watch $f @('-IntervalSeconds', '0.1');

            Get-EventNames $result | Should -Be @('pipeline-failed', 'merged');
            Get-Content -LiteralPath (Join-Path $f.Responses 'mr.count') | Should -Be '3';
            @(Get-CommitsCalls $f).Count | Should -Be 1;
        }

        It 'fails the poll when the commit lookup fails and recovers on the next poll' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 560; status = 'failed'; sha = 'merge1'; ref = 'refs/merge-requests/12/merge' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline);
            Set-Response $f 'commits' '' -Call 1 -ExitCode 1 -Stderr 'error connecting to gitlab.com';
            Set-Response $f 'commits' $script:MergeCommit -Call 2;

            $first = Invoke-Watch $f -Extra $script:Grace;

            $first.Stderr | Should -Match 'poll failed.*error connecting to gitlab\.com';
            $first.Lines.Count | Should -Be 0;

            $second = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $second | Should -Be @('pipeline-failed');
        }

        It 'makes no commit call for a pipeline of another merge request merge ref' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 561; status = 'failed'; sha = 'merge1'; ref = 'refs/merge-requests/99/merge' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $script:MergeCommit;
            Set-PipelineStartFails $f;

            $result = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $result | Should -Be @('no-pipeline');
            Get-CommitsCalls $f | Should -BeNullOrEmpty;
        }

        It 'counts a running pipeline on the train ref as the pipeline without reading its commit' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 562; status = 'running'; sha = 'merge1'; ref = 'refs/merge-requests/12/train' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $script:RebasedCommit;

            $result = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $result | Should -Be @('none');
            Get-WriteCalls $f 'api --method POST*' | Should -BeNullOrEmpty;
            Get-CommitsCalls $f | Should -BeNullOrEmpty;
        }

        It 'counts a pending pipeline on the train ref as the pipeline without reading its commit' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 563; status = 'pending'; sha = 'merge1'; ref = 'refs/merge-requests/12/train' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $script:RebasedCommit;

            $result = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $result | Should -Be @('none');
            Get-WriteCalls $f 'api --method POST*' | Should -BeNullOrEmpty;
            Get-CommitsCalls $f | Should -BeNullOrEmpty;
        }

        It 'applies the parents rule to a failed pipeline on the train ref' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 564; status = 'failed'; sha = 'merge1'; ref = 'refs/merge-requests/12/train' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $script:RebasedCommit;
            Set-PipelineStartFails $f;

            $result = Invoke-Watch $f -Extra $script:Grace;

            Get-EventNames $result | Should -Be @('no-pipeline');
            @(Get-CommitsCalls $f).Count | Should -Be 1;
        }

        It 'applies the parents rule to a running pipeline on the merge ref' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 565; status = 'running'; sha = 'merge1'; ref = 'refs/merge-requests/12/merge' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $script:RebasedCommit;

            Invoke-Watch $f -Extra $script:Grace | Out-Null;

            @(Get-WriteCalls $f 'api --method POST*').Count | Should -Be 1;
        }

        It 'ignores a running pipeline on the train ref of another merge request' {
            $f = New-Fixture -Forge gitlab;
            $pipeline = @{ id = 566; status = 'running'; sha = 'merge1'; ref = 'refs/merge-requests/99/train' };
            Set-GitLab $f (New-MergeRequest -Pipeline $pipeline) -Commit $script:RebasedCommit;

            Invoke-Watch $f -Extra $script:Grace | Out-Null;

            @(Get-WriteCalls $f 'api --method POST*').Count | Should -Be 1;
            Get-CommitsCalls $f | Should -BeNullOrEmpty;
        }
    }

    Context 'failures' {

        It 'writes a failed poll to stderr and prints no event' {
            $f = New-Fixture -Forge github;
            Set-Response $f 'pr' '' -ExitCode 1 -Stderr 'error connecting to api.github.com';

            $result = Invoke-Watch $f;

            $result.ExitCode | Should -Be 1;
            $result.Lines.Count | Should -Be 0;
            $result.Stderr | Should -Match 'poll failed.*error connecting to api\.github\.com';
        }

        It 'throws for an unknown tracker' {
            $f = New-Fixture -Forge unknown;

            $result = Invoke-Watch $f;

            $result.ExitCode | Should -Not -Be 0;
            $result.Lines.Count | Should -Be 0;
            $result.Stderr | Should -Match '(?s)issue tracker of.*is unknown';
            $result.Stderr | Should -Match 'host part contains github or gitlab';
        }

        It 'throws when the CLI is missing' {
            $f = New-Fixture -Forge gitlab -NoCli;

            $result = Invoke-Watch $f;

            $result.ExitCode | Should -Not -Be 0;
            $result.Stderr | Should -Match "gitlab CLI 'glab' is not on PATH";
        }
    }

    Context 'the loop' {

        It 'polls again after the interval and exits after printing merged' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest);
            Set-Response $f 'pr' (New-PullRequest -State MERGED) -Call 2;

            $result = Invoke-Watch $f @('-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('merged');
            Get-Content -LiteralPath (Join-Path $f.Responses 'pr.count') | Should -Be '2';
        }

        It 'writes a failed poll to stderr, keeps polling and exits after printing merged' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -State MERGED);
            Set-Response $f 'pr' '' -Call 1 -ExitCode 1 -Stderr 'error connecting to api.github.com';

            $result = Invoke-Watch $f @('-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('merged');
            $result.Stderr | Should -Match 'poll failed.*error connecting to api\.github\.com';
            Get-Content -LiteralPath (Join-Path $f.Responses 'pr.count') | Should -Be '2';
        }
    }

    Context 'until an event' {

        It 'exits after a poll that prints one non-terminal event' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING);

            $result = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('conflict');
            Get-Content -LiteralPath (Join-Path $f.Responses 'pr.count') | Should -Be '1';
        }

        It 'prints every event of the poll before it exits' {
            $f = New-Fixture -Forge github;
            $checks = @(@{ __typename = 'CheckRun'; name = 'test'; status = 'COMPLETED'; conclusion = 'FAILURE'; detailsUrl = 'https://github.com/group/widget/actions/runs/1/job/11' });
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING -Checks $checks);

            $result = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('conflict', 'pipeline-failed');
            Get-Content -LiteralPath (Join-Path $f.Responses 'pr.count') | Should -Be '1';
        }

        It 'keeps polling after an empty poll and exits after the poll with an event' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest);
            Set-Response $f 'pr' (New-PullRequest -Mergeable CONFLICTING) -Call 2;

            $result = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('conflict');
            Get-Content -LiteralPath (Join-Path $f.Responses 'pr.count') | Should -Be '2';
        }

        It 'keeps polling after a failed poll and exits after the poll with an event' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING);
            Set-Response $f 'pr' '' -Call 1 -ExitCode 1 -Stderr 'error connecting to api.github.com';

            $result = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('conflict');
            $result.Stderr | Should -Match 'poll failed.*error connecting to api\.github\.com';
            Get-Content -LiteralPath (Join-Path $f.Responses 'pr.count') | Should -Be '2';
        }

        It 'prints a terminal event and exits 0 as without the switch' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -State MERGED);

            $result = Invoke-Watch $f @('-UntilEvent', '-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('merged');
        }

        It 'throws on -Once with -UntilEvent before any poll' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING);

            $result = Invoke-Watch $f @('-Once', '-UntilEvent');

            $result.ExitCode | Should -Not -Be 0;
            $result.Stderr | Should -Match 'Pass -Once or -UntilEvent, not both\.';
            $result.Lines.Count | Should -Be 0;
            Test-Path (Join-Path $f.Responses 'pr.count') | Should -BeFalse;
        }

        It 'without the switch continues after a non-terminal event until merged' {
            $f = New-Fixture -Forge github;
            Set-GitHub $f (New-PullRequest -Mergeable CONFLICTING);
            Set-Response $f 'pr' (New-PullRequest -State MERGED) -Call 2;

            $result = Invoke-Watch $f @('-IntervalSeconds', '0.1');

            $result.ExitCode | Should -Be 0;
            Get-EventNames $result | Should -Be @('conflict', 'merged');
            Get-Content -LiteralPath (Join-Path $f.Responses 'pr.count') | Should -Be '2';
        }
    }

    Context 'pagination' {

        It 'reads inline review threads from every page' {
            $f = New-Fixture -Forge github;
            $page = {
                param($Id)
                @{ data = @{ repository = @{ pullRequest = @{ reviewThreads = @{ nodes = @(
                                        @{ isResolved = $false; path = 'a.ps1'; line = 1; comments = @{ nodes = @(@{ databaseId = $Id; body = "c$Id"; url = "u$Id"; author = @{ login = 'ann' } }) } }
                                    )
                                }
                            }
                        }
                    }
                }
            };
            Set-GitHub $f (New-PullRequest) (, @((& $page 1), (& $page 2)));

            $result = Invoke-Watch $f;

            @($result.Events[0].Comments).Id | Should -Be @('1', '2');
            Get-Content -LiteralPath (Join-Path $f.Responses 'calls.log') | Where-Object { $_ -like 'api graphql*' } | Should -BeLike 'api graphql --paginate --slurp *endCursor*';
        }

        It 'reads discussions from every page' {
            $f = New-Fixture -Forge gitlab;
            $discussions = foreach ($id in 1..3)
            {
                @{ id = "d$id"; notes = @(@{ id = $id; body = "n$id"; system = $false; author = @{ username = 'dee' } }) }
            }
            Set-GitLab $f (New-MergeRequest) -Discussions $discussions;

            @((Invoke-Watch $f).Events[0].Comments).Id | Should -Be @('1', '2', '3');
        }
    }
}
