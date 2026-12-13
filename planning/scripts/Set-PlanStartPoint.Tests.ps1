BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Set-PlanStartPoint.ps1';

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

    function Add-Commit([string]$Repo, [string]$Name)
    {
        $Name | Set-Content -LiteralPath (Join-Path $Repo "$Name.txt");
        git -C $Repo add -A;
        git -C $Repo commit --quiet -m $Name;
    }

    function New-Fixture
    {
        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $repoRoot = Join-Path $base 'widget';
        $origin = Join-Path $base 'origin.git';
        New-Item -ItemType Directory -Path $base | Out-Null;
        Copy-Item -LiteralPath $script:RepoTemplate -Destination $repoRoot -Recurse;
        git init --quiet --bare --initial-branch=main $origin;
        git -C $repoRoot remote add origin $origin;
        git -C $repoRoot push --quiet origin main *> $null;
        git -C $repoRoot fetch --quiet origin;

        # A second clone used to publish branches to origin.
        $other = Join-Path $base 'other';
        git clone --quiet $origin $other *> $null;

        return [pscustomobject]@{
            Base     = $base
            RepoRoot = (Resolve-Path -LiteralPath $repoRoot).Path
            Origin   = $origin
            Other    = (Resolve-Path -LiteralPath $other).Path
        }
    }

    function Write-Plan($Fixture, [string]$StartsFrom, [string]$Base, [switch]$ListForm, [string]$StacksOn)
    {
        $m = if ($ListForm) { '- ' } else { '' };
        $lines = @('# Plan: Thing', '', "${m}Status: IMPLEMENTING");
        if ($StartsFrom) { $lines += "${m}Starts-from: $StartsFrom" }
        if ($Base) { $lines += "${m}Base: $Base" }
        if ($StacksOn) { $lines += "${m}Stacks-on: $StacksOn" }
        $path = Join-Path $Fixture.Base 'plan.md';
        $lines | Set-Content -LiteralPath $path;
        return $path;
    }

    function Invoke-Start($Fixture, [string]$Plan)
    {
        Push-Location $Fixture.RepoRoot;
        try { return (& $script:ScriptPath -Plan $Plan | ConvertFrom-Json) }
        finally { Pop-Location }
    }

    function Invoke-StartThrowing($Fixture, [string]$Plan)
    {
        Push-Location $Fixture.RepoRoot;
        try { & $script:ScriptPath -Plan $Plan | Out-Null }
        finally { Pop-Location }
    }

    function Get-Sha([string]$Repo, [string]$Ref = 'HEAD')
    {
        return (@(git -C $Repo rev-parse $Ref) | Select-Object -First 1);
    }
}

AfterAll {
    $env:GIT_CONFIG_GLOBAL = $script:SavedGitConfigGlobal;
}

Describe 'Set-PlanStartPoint' {
    BeforeEach {
        $script:Fx = New-Fixture;
        $script:SavedIdentity = @{
            GIT_AUTHOR_NAME     = $env:GIT_AUTHOR_NAME
            GIT_AUTHOR_EMAIL    = $env:GIT_AUTHOR_EMAIL
            GIT_COMMITTER_NAME  = $env:GIT_COMMITTER_NAME
            GIT_COMMITTER_EMAIL = $env:GIT_COMMITTER_EMAIL
        };
        $env:GIT_AUTHOR_NAME = 'Test User';
        $env:GIT_AUTHOR_EMAIL = 'test@example.com';
        $env:GIT_COMMITTER_NAME = 'Test User';
        $env:GIT_COMMITTER_EMAIL = 'test@example.com';
    }

    AfterEach {
        foreach ($name in $script:SavedIdentity.Keys)
        {
            if ($null -eq $script:SavedIdentity[$name]) { Remove-Item -Path "env:$name" -ErrorAction SilentlyContinue }
            else { Set-Item -Path "env:$name" -Value $script:SavedIdentity[$name] }
        }
    }

    Context 'actions that run nothing' {
        It 'reports absent when the plan has no Starts-from item' {
            $plan = Write-Plan $script:Fx $null $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'absent';
            $r.StartsFrom | Should -BeNullOrEmpty;
            $r.Ref | Should -BeNullOrEmpty;
            $r.Sha | Should -Be (Get-Sha $script:Fx.RepoRoot);
        }

        It 'reports started when the plan has Base, even with a detached HEAD' {
            git -C $script:Fx.RepoRoot branch dev;
            git -C $script:Fx.RepoRoot switch --quiet --detach;
            $plan = Write-Plan $script:Fx 'dev' 'abc123';
            $before = Get-Sha $script:Fx.RepoRoot;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'started';
            $r.StartsFrom | Should -Be 'dev';
            $r.Sha | Should -Be $before;
        }

        It 'reads list-form items' {
            $plan = Write-Plan $script:Fx 'dev' 'abc123' -ListForm;

            (Invoke-Start $script:Fx $plan).Action | Should -Be 'started';
        }
    }

    Context 'current' {
        It 'reports current when the start ref is an ancestor of HEAD' {
            git -C $script:Fx.RepoRoot branch dev;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            Add-Commit $script:Fx.RepoRoot 'own';
            $plan = Write-Plan $script:Fx 'dev' $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'current';
            $r.Ref | Should -Be 'refs/heads/dev';
            $r.Sha | Should -Be (Get-Sha $script:Fx.RepoRoot);
        }
    }

    Context 'current with a dirty work tree' {
        It 'reports current without complaint' {
            git -C $script:Fx.RepoRoot branch dev;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            'changed' | Set-Content -LiteralPath (Join-Path $script:Fx.RepoRoot 'file.txt');
            $plan = Write-Plan $script:Fx 'dev' $null;

            (Invoke-Start $script:Fx $plan).Action | Should -Be 'current';
        }
    }

    Context 'moved' {
        It 'moves a branch cut from the default branch onto the start branch' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'dev' $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'moved';
            $r.Ref | Should -Be 'refs/heads/dev';
            $r.Sha | Should -Be (Get-Sha $script:Fx.RepoRoot 'dev');
            (Get-Sha $script:Fx.RepoRoot) | Should -Be (Get-Sha $script:Fx.RepoRoot 'dev');
            Test-Path (Join-Path $script:Fx.RepoRoot 'dev-work.txt') | Should -BeTrue;
        }

        It 'moves a branch whose commits another ref already contains' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            Add-Commit $script:Fx.RepoRoot 'main-work';
            # feat sits at main's tip, so main contains HEAD; dev does not contain main-work.
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'dev' $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'moved';
            $r.Sha | Should -Be (Get-Sha $script:Fx.RepoRoot 'dev');
        }

        It 'still resolves a local start branch when fetching from origin fails' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            git -C $script:Fx.RepoRoot remote set-url origin (Join-Path $script:Fx.Base 'missing.git');
            $plan = Write-Plan $script:Fx 'dev' $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'moved';
            $r.Ref | Should -Be 'refs/heads/dev';
            $r.Sha | Should -Be (Get-Sha $script:Fx.RepoRoot 'dev');
        }

        It 'resolves an origin-only start branch' {
            git -C $script:Fx.Other switch --quiet -c dev;
            Add-Commit $script:Fx.Other 'dev-work';
            git -C $script:Fx.Other push --quiet origin dev *> $null;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'dev' $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'moved';
            $r.Ref | Should -Be 'refs/remotes/origin/dev';
            $r.Sha | Should -Be (Get-Sha $script:Fx.Other);
        }

        It 'uses the local tip when origin is ahead of the local one' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot push --quiet origin dev *> $null;
            git -C $script:Fx.Other fetch --quiet origin;
            git -C $script:Fx.Other switch --quiet dev;
            Add-Commit $script:Fx.Other 'origin-work';
            git -C $script:Fx.Other push --quiet origin dev *> $null;
            git -C $script:Fx.RepoRoot fetch --quiet origin;
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'dev' $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'moved';
            $r.Ref | Should -Be 'refs/heads/dev';
            $r.Sha | Should -Be (Get-Sha $script:Fx.RepoRoot 'dev');
            $r.Sha | Should -Not -Be (Get-Sha $script:Fx.RepoRoot 'refs/remotes/origin/dev');
        }

        It 'uses the local ref when it is ahead of the origin one' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            git -C $script:Fx.RepoRoot push --quiet origin dev *> $null;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'dev' $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'moved';
            $r.Ref | Should -Be 'refs/heads/dev';
            $r.Sha | Should -Be (Get-Sha $script:Fx.RepoRoot 'dev');
        }

        It 'moves to the local tip when the local and origin refs have diverged' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            git -C $script:Fx.RepoRoot push --quiet origin dev *> $null;
            Add-Commit $script:Fx.RepoRoot 'local-work';
            git -C $script:Fx.Other fetch --quiet origin;
            git -C $script:Fx.Other switch --quiet dev;
            Add-Commit $script:Fx.Other 'remote-work';
            git -C $script:Fx.Other push --quiet origin dev *> $null;
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'dev' $null;

            $r = Invoke-Start $script:Fx $plan;

            $r.Action | Should -Be 'moved';
            $r.Ref | Should -Be 'refs/heads/dev';
            $r.Sha | Should -Be (Get-Sha $script:Fx.RepoRoot 'dev');
        }

        It 'does not fetch from origin when the local start branch exists' {
            git -C $script:Fx.RepoRoot branch dev;
            git -C $script:Fx.Other switch --quiet -c dev;
            Add-Commit $script:Fx.Other 'dev-work';
            git -C $script:Fx.Other push --quiet origin dev *> $null;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'dev' $null;

            Invoke-Start $script:Fx $plan | Out-Null;

            git -C $script:Fx.RepoRoot rev-parse --verify --quiet refs/remotes/origin/dev *> $null;
            $LASTEXITCODE | Should -Not -Be 0;
        }

        It 'fetches from origin when the local start branch does not exist' {
            git -C $script:Fx.Other switch --quiet -c dev;
            Add-Commit $script:Fx.Other 'dev-work';
            git -C $script:Fx.Other push --quiet origin dev *> $null;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'dev' $null;

            Invoke-Start $script:Fx $plan | Out-Null;

            Get-Sha $script:Fx.RepoRoot 'refs/remotes/origin/dev' | Should -Be (Get-Sha $script:Fx.Other);
        }
    }

    Context 'refusals' {
        It 'throws on a detached HEAD' {
            git -C $script:Fx.RepoRoot branch dev;
            git -C $script:Fx.RepoRoot switch --quiet --detach;
            $plan = Write-Plan $script:Fx 'dev' $null;

            { Invoke-StartThrowing $script:Fx $plan } | Should -Throw '*detached*';
        }

        It 'throws when no start ref exists, naming the branch' {
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $plan = Write-Plan $script:Fx 'nowhere' $null;

            { Invoke-StartThrowing $script:Fx $plan } | Should -Throw "*'feat'*nowhere*";
        }

        It 'throws, and leaves the branch alone, when a move is needed and the work tree is dirty' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            $before = Get-Sha $script:Fx.RepoRoot;
            'changed' | Set-Content -LiteralPath (Join-Path $script:Fx.RepoRoot 'file.txt');
            $plan = Write-Plan $script:Fx 'dev' $null;

            { Invoke-StartThrowing $script:Fx $plan } | Should -Throw '*uncommitted*';

            (Get-Sha $script:Fx.RepoRoot) | Should -Be $before;
        }

        It 'throws when the branch has commits of its own and lacks the start ref' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            Add-Commit $script:Fx.RepoRoot 'own';
            $before = Get-Sha $script:Fx.RepoRoot;
            $plan = Write-Plan $script:Fx 'dev' $null;

            { Invoke-StartThrowing $script:Fx $plan } | Should -Throw "*'feat'*commits of its own*";

            (Get-Sha $script:Fx.RepoRoot) | Should -Be $before;
        }

        It 'does not count the branch own remote-tracking ref as another ref containing HEAD' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c feat;
            Add-Commit $script:Fx.RepoRoot 'own';
            git -C $script:Fx.RepoRoot push --quiet origin feat *> $null;
            git -C $script:Fx.RepoRoot fetch --quiet origin;
            $plan = Write-Plan $script:Fx 'dev' $null;

            { Invoke-StartThrowing $script:Fx $plan } | Should -Throw '*commits of its own*';
        }

        It 'throws when a move is needed on main, and leaves main alone' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            $before = Get-Sha $script:Fx.RepoRoot;
            $plan = Write-Plan $script:Fx 'dev' $null;

            { Invoke-StartThrowing $script:Fx $plan } | Should -Throw "*'main'*default branch*";

            (Get-Sha $script:Fx.RepoRoot) | Should -Be $before;
        }

        It 'treats the target of origin HEAD as the default branch' {
            git -C $script:Fx.RepoRoot switch --quiet -c dev;
            Add-Commit $script:Fx.RepoRoot 'dev-work';
            git -C $script:Fx.RepoRoot switch --quiet main;
            git -C $script:Fx.RepoRoot switch --quiet -c trunk;
            git -C $script:Fx.RepoRoot push --quiet origin trunk *> $null;
            git -C $script:Fx.RepoRoot fetch --quiet origin;
            git -C $script:Fx.RepoRoot symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk;
            $plan = Write-Plan $script:Fx 'dev' $null;

            { Invoke-StartThrowing $script:Fx $plan } | Should -Throw "*'trunk'*default branch*";
        }

        It 'throws when the plan has both Starts-from and Stacks-on, even with Base' {
            $plan = Write-Plan $script:Fx 'dev' 'abc123' -StacksOn 'owner.md';

            { Invoke-StartThrowing $script:Fx $plan } | Should -Throw '*cannot be combined*/pln*';
        }

        It 'reports absent for Stacks-on alone' {
            $plan = Write-Plan $script:Fx $null $null -StacksOn 'owner.md';

            (Invoke-Start $script:Fx $plan).Action | Should -Be 'absent';
        }

        It 'throws when the plan file does not exist' {
            { Invoke-StartThrowing $script:Fx (Join-Path $script:Fx.Base 'missing.md') } | Should -Throw '*does not exist*';
        }
    }
}
