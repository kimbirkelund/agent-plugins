BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'New-PlanDraftReply.ps1';
    $script:RealGit = (Get-Command git).Source;
    $script:Pwsh = (Get-Process -Id $PID).Path;

    # The stub CLI answers `mr view` and the draft-note POST from canned files. A key
    # answers with KEY.N.out on its Nth call when that file exists, else with KEY.out;
    # KEY.N.rc or KEY.rc holds its exit code and KEY.N.err or KEY.err its stderr.
    $script:StubKeys = @(
        @{ Pattern = 'mr view*'; Key = 'mr' }
        @{ Pattern = 'api --method POST*'; Key = 'post' }
    );

    $script:SavedGitConfigGlobal = $env:GIT_CONFIG_GLOBAL;
    $gitConfig = Join-Path $TestDrive 'gitconfig';
    Set-Content -LiteralPath $gitConfig -Value "[user]`n`tname = Test User`n`temail = test@example.com`n[commit]`n`tgpgsign = false`n";
    $env:GIT_CONFIG_GLOBAL = $gitConfig;

    $script:RepoTemplates = @{};
    $origins = @{
        github = 'git@github.com:group/widget.git'
        gitlab = 'git@gitlab.com:group/widget.git'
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
        param([ValidateSet('github', 'gitlab')][string]$Forge = 'gitlab')

        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $repoRoot = Join-Path (Join-Path $base 'code') 'widget';
        $configHome = Join-Path $base 'config';
        $bin = Join-Path $base 'bin';
        $responses = Join-Path $base 'responses';
        foreach ($dir in (Split-Path $repoRoot), $configHome, $bin, $responses)
        {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null;
        }
        Copy-Item -LiteralPath $script:RepoTemplates[$Forge] -Destination $repoRoot -Recurse;
        New-Item -ItemType SymbolicLink -Path (Join-Path $bin 'git') -Target $script:RealGit | Out-Null;

        $cli = if ($Forge -eq 'gitlab') { 'glab' } else { 'gh' }
        $cases = foreach ($entry in $script:StubKeys)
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
            '{ echo "--- $key $n"; for a in "$@"; do echo "[$a]"; done; } >> "$dir/args.log"'
            'if [ -f "$dir/$key.$n.out" ]; then /bin/cat "$dir/$key.$n.out"; elif [ -f "$dir/$key.out" ]; then /bin/cat "$dir/$key.out"; fi'
            'if [ -f "$dir/$key.$n.err" ]; then /bin/cat "$dir/$key.$n.err" >&2; elif [ -f "$dir/$key.err" ]; then /bin/cat "$dir/$key.err" >&2; fi'
            'rc=0'
            'if [ -f "$dir/$key.$n.rc" ]; then rc=$(/bin/cat "$dir/$key.$n.rc"); elif [ -f "$dir/$key.rc" ]; then rc=$(/bin/cat "$dir/$key.rc"); fi'
            'exit "$rc"'
        ) -join "`n";
        $stubPath = Join-Path $bin $cli;
        $stub | Set-Content -LiteralPath $stubPath -NoNewline;
        & chmod +x $stubPath;

        $fixture = [pscustomobject]@{ Base = $base; RepoRoot = $repoRoot; ConfigHome = $configHome; Bin = $bin; Responses = $responses };
        if ($Forge -eq 'gitlab') { Set-Response $fixture 'mr' @{ iid = 12; project_id = 345 } }
        return $fixture;
    }

    function Set-Response($Fixture, [string]$Key, $Value, [int]$Call = 0, [int]$ExitCode = 0, [string]$Stderr)
    {
        $name = if ($Call -gt 0) { "$Key.$Call" } else { $Key }
        $text = if ($Value -is [string]) { $Value } else { ConvertTo-Json -InputObject $Value -Depth 20 }
        $text | Set-Content -LiteralPath (Join-Path $Fixture.Responses "$name.out");
        if ($ExitCode -ne 0) { "$ExitCode" | Set-Content -LiteralPath (Join-Path $Fixture.Responses "$name.rc") }
        if ($Stderr) { $Stderr | Set-Content -LiteralPath (Join-Path $Fixture.Responses "$name.err") }
    }

    function Get-Calls($Fixture, [string]$Pattern = '*')
    {
        $log = Join-Path $Fixture.Responses 'calls.log';
        if (-not (Test-Path -LiteralPath $log)) { return @() }
        return @(Get-Content -LiteralPath $log | Where-Object { $_ -like $Pattern });
    }

    # Runs the script in a child pwsh with its own PATH and working directory.
    function Invoke-Reply($Fixture, [string[]]$Extra = @(), [string]$Body = 'Done')
    {
        $arguments = @('-NoProfile', '-NonInteractive', '-File', $script:ScriptPath, '-DiscussionId', 'abc123', '-Body', $Body) + $Extra;
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh);
        foreach ($argument in $arguments) { $startInfo.ArgumentList.Add($argument) }
        $startInfo.WorkingDirectory = $Fixture.RepoRoot;
        $startInfo.RedirectStandardOutput = $true;
        $startInfo.RedirectStandardError = $true;
        $startInfo.UseShellExecute = $false;
        $startInfo.Environment['PATH'] = $Fixture.Bin;
        $startInfo.Environment['XDG_CONFIG_HOME'] = $Fixture.ConfigHome;
        $startInfo.Environment['__CODE_ROOT'] = Split-Path $Fixture.RepoRoot;
        $startInfo.Environment.Remove('CLAUDE_PLANS_REPO') | Out-Null;

        $process = [System.Diagnostics.Process]::Start($startInfo);
        $stdoutTask = $process.StandardOutput.ReadToEndAsync();
        $stderrTask = $process.StandardError.ReadToEndAsync();
        if (-not $process.WaitForExit(30000))
        {
            $process.Kill($true);
            throw 'New-PlanDraftReply did not exit within 30 seconds.';
        }
        $process.WaitForExit();

        # -WhatIf prints its own `What if:` line ahead of the JSON object; the object is the last line.
        $out = @($stdoutTask.Result -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) -join '';
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout   = $out
            Json     = if ($out.StartsWith('{')) { $out | ConvertFrom-Json } else { $null }
            Stderr   = $stderrTask.Result
        }
    }
}

AfterAll {
    $env:GIT_CONFIG_GLOBAL = $script:SavedGitConfigGlobal;
}

Describe 'New-PlanDraftReply' {

    It 'posts a plain reply as a draft note' {
        $f = New-Fixture;
        Set-Response $f 'post' @{ id = 77 };

        $result = Invoke-Reply $f;

        $result.ExitCode | Should -Be 0;
        $result.Json.Created | Should -BeTrue;
        $result.Json.DraftNoteId | Should -Be 77;
        $result.Json.Resolve | Should -BeFalse;
        $result.Json.Error | Should -BeNullOrEmpty;
        $posts = @(Get-Calls $f 'api --method POST*');
        $posts.Count | Should -Be 1;
        $posts[0] | Should -Be 'api --method POST projects/345/merge_requests/12/draft_notes -f note=Done -f in_reply_to_discussion_id=abc123';
    }

    It 'asks for the discussion to be resolved with -Resolve' {
        $f = New-Fixture;
        Set-Response $f 'post' @{ id = 78 };

        $result = Invoke-Reply $f @('-Resolve');

        $result.Json.Created | Should -BeTrue;
        $result.Json.DraftNoteId | Should -Be 78;
        $result.Json.Resolve | Should -BeTrue;
        $result.Json.Error | Should -BeNullOrEmpty;
        $posts = @(Get-Calls $f 'api --method POST*');
        $posts.Count | Should -Be 1;
        $posts[0] | Should -Be 'api --method POST projects/345/merge_requests/12/draft_notes -f note=Done -f in_reply_to_discussion_id=abc123 -F resolve_discussion=true';
    }

    It 'retries without resolve_discussion when the resolving call is rejected' {
        $f = New-Fixture;
        Set-Response $f 'post' '' -Call 1 -ExitCode 1 -Stderr 'resolve not allowed';
        Set-Response $f 'post' @{ id = 79 } -Call 2;

        $result = Invoke-Reply $f @('-Resolve');

        $result.Json.Created | Should -BeTrue;
        $result.Json.DraftNoteId | Should -Be 79;
        $result.Json.Resolve | Should -BeFalse;
        $result.Json.Error | Should -Be 'resolve not allowed';
        $posts = @(Get-Calls $f 'api --method POST*');
        $posts.Count | Should -Be 2;
        $posts[0] | Should -BeLike '*-F resolve_discussion=true';
        $posts[1] | Should -Not -BeLike '*resolve_discussion*';
    }

    It 'reports the error when both calls fail' {
        $f = New-Fixture;
        Set-Response $f 'post' '' -ExitCode 1 -Stderr 'forbidden';

        $result = Invoke-Reply $f @('-Resolve');

        $result.ExitCode | Should -Be 0;
        $result.Json.Created | Should -BeFalse;
        $result.Json.DraftNoteId | Should -BeNullOrEmpty;
        $result.Json.Resolve | Should -BeFalse;
        $result.Json.Error | Should -Be 'forbidden; retry without resolve: forbidden';
        @(Get-Calls $f 'api --method POST*').Count | Should -Be 2;
    }

    It 'does not retry a plain reply that fails' {
        $f = New-Fixture;
        Set-Response $f 'post' '' -ExitCode 1 -Stderr 'forbidden';

        $result = Invoke-Reply $f;

        $result.Json.Created | Should -BeFalse;
        $result.Json.Error | Should -Be 'forbidden';
        @(Get-Calls $f 'api --method POST*').Count | Should -Be 1;
    }

    It 'passes a body with spaces and an equals sign as one note argument' {
        $f = New-Fixture;
        Set-Response $f 'post' @{ id = 81 };

        $result = Invoke-Reply $f @() -Body 'Renamed x = y in two places.';

        $result.Json.Created | Should -BeTrue;
        $args = @(Get-Content -LiteralPath (Join-Path $f.Responses 'args.log'));
        $args | Should -Contain '[note=Renamed x = y in two places.]';
        $args | Should -Contain '[in_reply_to_discussion_id=abc123]';
        $args | Should -Not -Contain '[x]';
    }

    It 'throws when there is no merge request' {
        $f = New-Fixture;
        Set-Response $f 'mr' '' -ExitCode 1 -Stderr 'no merge request found for branch feature/login';

        $result = Invoke-Reply $f;

        $result.ExitCode | Should -Not -Be 0;
        $result.Stderr | Should -BeLike '*No merge request for the checked-out branch*';
        @(Get-Calls $f 'api --method POST*').Count | Should -Be 0;
    }

    It 'throws on a GitHub remote' {
        $f = New-Fixture -Forge github;

        $result = Invoke-Reply $f;

        $result.ExitCode | Should -Not -Be 0;
        $result.Stderr | Should -BeLike '*not gitlab*';
        @(Get-Calls $f).Count | Should -Be 0;
    }

    It 'makes no write call with -WhatIf' {
        $f = New-Fixture;
        Set-Response $f 'post' @{ id = 80 };

        $result = Invoke-Reply $f @('-Resolve', '-WhatIf');

        $result.ExitCode | Should -Be 0;
        $result.Json.Created | Should -BeFalse;
        $result.Json.DraftNoteId | Should -BeNullOrEmpty;
        $result.Json.Error | Should -BeNullOrEmpty;
        @(Get-Calls $f 'api --method POST*').Count | Should -Be 0;
    }
}
