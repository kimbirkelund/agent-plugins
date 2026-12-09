BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Resolve-PlanBranch.ps1';

    # One git config for the whole file, so no repository needs its own identity or
    # commit.gpgsign setting and the developer's ~/.gitconfig is never read.
    $script:SavedGitConfigGlobal = $env:GIT_CONFIG_GLOBAL;
    $gitConfig = Join-Path $TestDrive 'gitconfig';
    Set-Content -LiteralPath $gitConfig -Value "[user]`n`tname = Test User`n`temail = test@example.com`n[commit]`n`tgpgsign = false`n";
    $env:GIT_CONFIG_GLOBAL = $gitConfig;

    # The committed repository, built once and copied per test; never handed to a test.
    $script:RepoTemplate = Join-Path $TestDrive 'template';
    New-Item -ItemType Directory -Path $script:RepoTemplate | Out-Null;
    'code' | Set-Content -LiteralPath (Join-Path $script:RepoTemplate 'file.txt');
    git -C $script:RepoTemplate init --quiet --initial-branch=main;
    git -C $script:RepoTemplate add -A;
    git -C $script:RepoTemplate commit --quiet -m 'initial';

    function New-Fixture
    {
        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $codeRoot = Join-Path $base 'code';
        $repoRoot = Join-Path $codeRoot 'widget';
        $planDir = Join-Path $codeRoot 'plans/widget';

        $script:SavedEnv = @{
            XDG_CONFIG_HOME     = $env:XDG_CONFIG_HOME
            CLAUDE_PLANS_REPO   = $env:CLAUDE_PLANS_REPO
            __CODE_ROOT         = $env:__CODE_ROOT
            GIT_AUTHOR_NAME     = $env:GIT_AUTHOR_NAME
            GIT_AUTHOR_EMAIL    = $env:GIT_AUTHOR_EMAIL
            GIT_COMMITTER_NAME  = $env:GIT_COMMITTER_NAME
            GIT_COMMITTER_EMAIL = $env:GIT_COMMITTER_EMAIL
        };
        $env:XDG_CONFIG_HOME = Join-Path $base 'config';
        $env:CLAUDE_PLANS_REPO = $null;
        $env:__CODE_ROOT = $codeRoot;
        $env:GIT_AUTHOR_NAME = 'Test User';
        $env:GIT_AUTHOR_EMAIL = 'test@example.com';
        $env:GIT_COMMITTER_NAME = 'Test User';
        $env:GIT_COMMITTER_EMAIL = 'test@example.com';

        New-Item -ItemType Directory -Path $planDir -Force | Out-Null;
        # A fresh copy of the template repository.
        Copy-Item -LiteralPath $script:RepoTemplate -Destination $repoRoot -Recurse;

        return [pscustomobject]@{
            Base     = $base
            RepoRoot = (Resolve-Path -LiteralPath $repoRoot).Path
            PlanDir  = $planDir
        }
    }

    function Write-Plan($Fixture, [string]$Name, [string]$Title, [string]$Branch, [string]$Status = 'PLANNING', [switch]$ListForm, [string]$StacksOn, [string]$StartsFrom)
    {
        $m = if ($ListForm) { '- ' } else { '' };
        $lines = @("# Plan: $Title", '', "${m}Status: $Status");
        if ($Branch) { $lines += "${m}Branch: $Branch" }
        if ($StacksOn) { $lines += "${m}Stacks-on: $StacksOn" }
        if ($StartsFrom) { $lines += "${m}Starts-from: $StartsFrom" }
        $path = Join-Path $Fixture.PlanDir $Name;
        $lines | Set-Content -LiteralPath $path;
        return (Resolve-Path -LiteralPath $path).Path;
    }

    function Invoke-Resolve($Fixture, [string]$Plan, [string]$Branch)
    {
        $params = @{ Plan = $Plan; RepoRoot = $Fixture.RepoRoot };
        if ($Branch) { $params['Branch'] = $Branch }
        return (& $script:ScriptPath @params | ConvertFrom-Json);
    }
}

AfterAll {
    $env:GIT_CONFIG_GLOBAL = $script:SavedGitConfigGlobal;
}

Describe 'Resolve-PlanBranch' {
    BeforeEach {
        $script:Fx = New-Fixture;
    }

    AfterEach {
        foreach ($name in $script:SavedEnv.Keys)
        {
            Set-Item -Path "env:$name" -Value $script:SavedEnv[$name] -ErrorAction SilentlyContinue;
            if ($null -eq $script:SavedEnv[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
        }
    }

    Context 'Starts-from' {
        It 'throws when the plan has both Starts-from and Stacks-on' {
            Write-Plan $script:Fx 'owner.md' 'Owner' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null -StacksOn 'owner.md' -StartsFrom 'dev';

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*cannot be combined*/pln*';
        }

        It 'throws on both items even when the owner does not exist' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null -StacksOn 'gone.md' -StartsFrom 'dev' -ListForm;

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*cannot be combined*';
        }

        It 'throws on both items when the caller proposes a branch' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null -StacksOn 'owner.md' -StartsFrom 'dev';

            { Invoke-Resolve $script:Fx $plan 'feat' } | Should -Throw '*cannot be combined*';
        }

        It 'leaves mode new unchanged' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null -StartsFrom 'dev';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'new';
            $r.Branch | Should -BeNullOrEmpty;
        }

        It 'leaves mode existing unchanged' {
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' 'feat' -StartsFrom 'dev';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'existing';
            $r.Branch | Should -Be 'feat';
            $r.Path | Should -Be $script:Fx.RepoRoot;
        }
    }

    Context 'without -Branch' {
        It 'reads Branch from a list-form plan' {
            $plan = Write-Plan $script:Fx 'l.md' 'Listed' 'main' -ListForm;

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'existing';
            $r.Branch | Should -Be 'main';
        }

        It 'reports new when the plan has no Branch line' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null;

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'new';
            $r.Branch | Should -BeNullOrEmpty;
            $r.Path | Should -BeNullOrEmpty;
        }

        It 'reports existing with the repo root when the branch is checked out in place' {
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' 'feat';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'existing';
            $r.Branch | Should -Be 'feat';
            $r.Path | Should -Be $script:Fx.RepoRoot;
        }

        It 'falls back to the repo root when the branch exists but is checked out nowhere' {
            git -C $script:Fx.RepoRoot branch feat;
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' 'feat';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'existing';
            $r.Path | Should -Be $script:Fx.RepoRoot;
        }

        It 'reports the worktree path when the branch is checked out in a worktree' {
            $wt = Join-Path $script:Fx.Base 'feat-wt';
            git -C $script:Fx.RepoRoot worktree add --quiet -b feat $wt;
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' 'feat';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'existing';
            (Resolve-Path -LiteralPath $r.Path).Path | Should -Be (Resolve-Path -LiteralPath $wt).Path;
        }

        It 'throws when the named branch does not exist' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' 'ghost';

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*ghost*does not exist*';
        }

        It 'throws naming the plan file when another plan has the same branch' {
            git -C $script:Fx.RepoRoot branch feat;
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' 'feat';
            Write-Plan $script:Fx 'b.md' 'Beta' 'feat' | Out-Null;

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*a.md*feat*b.md*';
        }
    }

    Context 'with -Branch' {
        It 'reports new when no plan owns the branch' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null;
            Write-Plan $script:Fx 'b.md' 'Beta' 'other' | Out-Null;

            $r = Invoke-Resolve $script:Fx $plan 'fresh';

            $r.Mode | Should -Be 'new';
            $r.Branch | Should -Be 'fresh';
            $r.Path | Should -BeNullOrEmpty;
        }

        It 'throws naming the owner when another plan has the branch' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null;
            Write-Plan $script:Fx 'b.md' 'Beta' 'taken' | Out-Null;

            { Invoke-Resolve $script:Fx $plan 'taken' } | Should -Throw '*b.md*Beta*';
        }

        It 'throws when the owner is a DONE plan' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null;
            Write-Plan $script:Fx 'b.md' 'Beta' 'taken' 'DONE' | Out-Null;

            { Invoke-Resolve $script:Fx $plan 'taken' } | Should -Throw '*taken*b.md*';
        }

        It 'throws when the plan already names a branch' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' 'mine';

            { Invoke-Resolve $script:Fx $plan 'fresh' } | Should -Throw '*a.md*already names branch*mine*';
        }
    }

    Context 'stacked plans' {
        It 'reports stacked with the repo root when the owner branch is checked out in place' {
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'stacked';
            $r.Branch | Should -Be 'feat';
            $r.Path | Should -Be $script:Fx.RepoRoot;
        }

        It 'reports stacked with the worktree path when the owner branch is in a worktree' {
            $wt = Join-Path $script:Fx.Base 'feat-wt';
            git -C $script:Fx.RepoRoot worktree add --quiet -b feat $wt;
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'stacked';
            (Resolve-Path -LiteralPath $r.Path).Path | Should -Be (Resolve-Path -LiteralPath $wt).Path;
        }

        It 'reports stacked with the repo root when the owner branch is checked out nowhere' {
            git -C $script:Fx.RepoRoot branch feat;
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'stacked';
            $r.Branch | Should -Be 'feat';
            $r.Path | Should -Be $script:Fx.RepoRoot;
        }

        It 'throws when the owner plan is missing' {
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'gone.md';

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*gone.md*';
        }

        It 'throws when the owner is not DONE' {
            git -C $script:Fx.RepoRoot branch feat;
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'PLANNING' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*base.md*PLANNING*';
        }

        It 'throws when the owner has no Branch line' {
            Write-Plan $script:Fx 'base.md' 'Base' $null 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*base.md*no Branch*';
        }

        It 'throws when the owner branch does not exist in git' {
            Write-Plan $script:Fx 'base.md' 'Base' 'ghost' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*ghost*does not exist*';
        }

        It 'accepts -Branch equal to the owner branch' {
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            $r = Invoke-Resolve $script:Fx $plan 'feat';

            $r.Mode | Should -Be 'new';
            $r.Branch | Should -Be 'feat';
        }

        It 'throws when -Branch differs from the owner branch' {
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            { Invoke-Resolve $script:Fx $plan 'other' } | Should -Throw '*feat*other*';
        }

        It 'ignores a third DONE plan on the branch' {
            git -C $script:Fx.RepoRoot branch feat;
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            Write-Plan $script:Fx 'mid.md' 'Mid' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' 'feat' -StacksOn 'base.md';

            (Invoke-Resolve $script:Fx $plan).Mode | Should -Be 'existing';
        }

        It 'throws when a third plan that is not DONE names the branch' {
            git -C $script:Fx.RepoRoot branch feat;
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            Write-Plan $script:Fx 'rival.md' 'Rival' 'feat' 'PLANNING' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' 'feat' -StacksOn 'base.md';

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*top.md*feat*rival.md*';
        }

        It 'throws on a third plan that is not DONE when choosing the owner branch' {
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            Write-Plan $script:Fx 'rival.md' 'Rival' 'feat' 'PLANNING' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' $null -StacksOn 'base.md';

            { Invoke-Resolve $script:Fx $plan 'feat' } | Should -Throw '*rival.md*';
        }

        It 'restarts a stacked plan that already has a Branch line as existing' {
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' 'feat' 'IMPLEMENTING' -StacksOn 'base.md';

            $r = Invoke-Resolve $script:Fx $plan;

            $r.Mode | Should -Be 'existing';
            $r.Path | Should -Be $script:Fx.RepoRoot;
        }

        It 'keeps refusing a DONE rival for a plan without Stacks-on' {
            git -C $script:Fx.RepoRoot branch feat;
            Write-Plan $script:Fx 'base.md' 'Base' 'feat' 'DONE' | Out-Null;
            $plan = Write-Plan $script:Fx 'top.md' 'Top' 'feat';

            { Invoke-Resolve $script:Fx $plan } | Should -Throw '*top.md*feat*base.md*';
            { Invoke-Resolve $script:Fx (Write-Plan $script:Fx 'new.md' 'New' $null) 'feat' } | Should -Throw '*base.md*';
        }
    }

    Context 'normalisation' {
        It 'matches an owner when -Branch carries whitespace and a refs/heads prefix' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null;
            Write-Plan $script:Fx 'b.md' 'Beta' 'taken' | Out-Null;

            { Invoke-Resolve $script:Fx $plan ' refs/heads/taken ' } | Should -Throw '*taken*b.md*';
        }

        It 'emits the normalised branch' {
            $plan = Write-Plan $script:Fx 'a.md' 'Alpha' $null;

            $r = Invoke-Resolve $script:Fx $plan ' refs/heads/fresh ';

            $r.Branch | Should -Be 'fresh';
        }

        It 'does not clash with itself when the plan is reached through a symlink' {
            git -C $script:Fx.RepoRoot branch feat;
            Write-Plan $script:Fx 'a.md' 'Alpha' 'feat' | Out-Null;
            $link = Join-Path $script:Fx.Base 'planlink';
            New-Item -ItemType SymbolicLink -Path $link -Target $script:Fx.PlanDir | Out-Null;

            $r = Invoke-Resolve $script:Fx (Join-Path $link 'a.md');

            $r.Mode | Should -Be 'existing';
            $r.Branch | Should -Be 'feat';
        }
    }

    Context 'guards' {
        It 'throws when the plan file does not exist' {
            $missing = Join-Path $script:Fx.PlanDir 'nope.md';

            { Invoke-Resolve $script:Fx $missing } | Should -Throw '*nope.md*does not exist*';
        }
    }
}
