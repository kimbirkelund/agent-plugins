BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Resolve-PlanIssue.ps1';
    $script:RealGit = (Get-Command git).Source;

    $script:SavedGitConfigGlobal = $env:GIT_CONFIG_GLOBAL;
    $gitConfig = Join-Path $TestDrive 'gitconfig';
    Set-Content -LiteralPath $gitConfig -Value "[user]`n`tname = Test User`n`temail = test@example.com`n[commit]`n`tgpgsign = false`n";
    $env:GIT_CONFIG_GLOBAL = $gitConfig;

    $script:RepoTemplate = Join-Path $TestDrive 'template';
    New-Item -ItemType Directory -Path $script:RepoTemplate | Out-Null;
    'code' | Set-Content -LiteralPath (Join-Path $script:RepoTemplate 'file.txt');
    git -C $script:RepoTemplate init --quiet --initial-branch=main;
    git -C $script:RepoTemplate add -A;
    git -C $script:RepoTemplate commit --quiet -m 'initial';

    function New-Fixture
    {
        param(
            [string]$OriginUrl,

            # CLIs to shim on PATH, each as name -> @{ Out = <stdout>; Exit = <code> }.
            [hashtable]$Shims = @{}
        )

        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $codeRoot = Join-Path $base 'code';
        $repoRoot = Join-Path $codeRoot 'widget';
        $configHome = Join-Path $base 'config';
        $bin = Join-Path $base 'bin';

        New-Item -ItemType Directory -Path $codeRoot, $configHome, $bin -Force | Out-Null;
        Copy-Item -LiteralPath $script:RepoTemplate -Destination $repoRoot -Recurse;
        if ($OriginUrl) { git -C $repoRoot remote add origin $OriginUrl }

        # PATH holds only git and the named shims, so no test depends on the machine's gh
        # or glab. A shim (shell builtins only, as PATH has no coreutils) records its arguments
        # and working directory, prints its canned
        # output and exits with its canned code.
        New-Item -ItemType SymbolicLink -Path (Join-Path $bin 'git') -Target $script:RealGit | Out-Null;
        foreach ($name in $Shims.Keys)
        {
            $logFile = Join-Path $bin "$name.log";
            $literal = $Shims[$name].Out.Replace("'", "'\''");
            $code = if ($Shims[$name].ContainsKey('Exit')) { $Shims[$name].Exit } else { 0 };
            $stderrLine = if ($Shims[$name].ContainsKey('Err')) { "echo '$($Shims[$name].Err)' >&2`n" } else { '' };
            $shim = "#!/bin/sh`n$stderrLine" + "echo `"`$PWD :: `$*`" >> '$logFile'`nprintf '%s' '$literal'`nexit $code`n";
            $shimPath = Join-Path $bin $name;
            Set-Content -LiteralPath $shimPath -Value $shim -NoNewline;
            & chmod +x $shimPath;
        }

        $script:SavedEnv = @{
            XDG_CONFIG_HOME   = $env:XDG_CONFIG_HOME
            CLAUDE_PLANS_REPO = $env:CLAUDE_PLANS_REPO
            __CODE_ROOT       = $env:__CODE_ROOT
            PATH              = $env:PATH
        };
        $env:XDG_CONFIG_HOME = $configHome;
        $env:CLAUDE_PLANS_REPO = $null;
        $env:__CODE_ROOT = $codeRoot;
        $env:PATH = $bin;

        return [pscustomobject]@{ RepoRoot = $repoRoot; Bin = $bin }
    }

    function Invoke-Resolve($Fixture, [string]$Reference)
    {
        return (& $script:ScriptPath -Reference $Reference -Path $Fixture.RepoRoot | ConvertFrom-Json);
    }
}

AfterAll {
    $env:GIT_CONFIG_GLOBAL = $script:SavedGitConfigGlobal;
}

Describe 'Resolve-PlanIssue' {

    AfterEach {
        if ($script:SavedEnv)
        {
            $env:XDG_CONFIG_HOME = $script:SavedEnv.XDG_CONFIG_HOME;
            $env:CLAUDE_PLANS_REPO = $script:SavedEnv.CLAUDE_PLANS_REPO;
            $env:__CODE_ROOT = $script:SavedEnv.__CODE_ROOT;
            $env:PATH = $script:SavedEnv.PATH;
            $script:SavedEnv = $null;
        }
    }

    Context 'a URL' {

        It 'returns an https URL unchanged without consulting a tracker' {
            $f = New-Fixture;
            (Invoke-Resolve $f 'https://example.com/group/widget/issues/7').Url | Should -Be 'https://example.com/group/widget/issues/7';
        }

        It 'returns an http URL unchanged' {
            $f = New-Fixture;
            (Invoke-Resolve $f 'http://tracker.local/issues/7').Url | Should -Be 'http://tracker.local/issues/7';
        }
    }

    Context 'a short reference' {

        It 'resolves a hash-prefixed number on github through gh' {
            $f = New-Fixture -OriginUrl 'git@github.com:group/widget.git' -Shims @{ gh = @{ Out = '{"url":"https://github.com/group/widget/issues/12"}' } };
            (Invoke-Resolve $f '#12').Url | Should -Be 'https://github.com/group/widget/issues/12';

            $log = Get-Content -LiteralPath (Join-Path $f.Bin 'gh.log');
            $log | Should -Match 'issue view 12 --json url$';
        }

        It 'resolves a bare number on github' {
            $f = New-Fixture -OriginUrl 'https://github.com/group/widget.git' -Shims @{ gh = @{ Out = '{"url":"https://github.com/group/widget/issues/5"}' } };
            (Invoke-Resolve $f '5').Url | Should -Be 'https://github.com/group/widget/issues/5';
        }

        It 'resolves a number on gitlab through glab using web_url' {
            $f = New-Fixture -OriginUrl 'git@gitlab.com:group/widget.git' -Shims @{ glab = @{ Out = '{"id":1,"web_url":"https://gitlab.com/group/widget/-/issues/9"}' } };
            (Invoke-Resolve $f '#9').Url | Should -Be 'https://gitlab.com/group/widget/-/issues/9';

            $log = Get-Content -LiteralPath (Join-Path $f.Bin 'glab.log');
            $log | Should -Match 'issue view 9 --output json$';
        }

        It 'runs the CLI in the repository root when -Path is a subdirectory' {
            $f = New-Fixture -OriginUrl 'git@github.com:group/widget.git' -Shims @{ gh = @{ Out = '{"url":"https://github.com/group/widget/issues/1"}' } };
            $sub = Join-Path $f.RepoRoot 'deep/er';
            New-Item -ItemType Directory -Path $sub -Force | Out-Null;
            & $script:ScriptPath -Reference '1' -Path $sub | Out-Null;

            $log = Get-Content -LiteralPath (Join-Path $f.Bin 'gh.log');
            $log | Should -Match ([regex]::Escape((Split-Path $f.RepoRoot -Leaf)) + ' ::');
            $log | Should -Not -Match 'deep';
        }

        It 'still resolves when the CLI writes to stderr and exits 0' {
            $f = New-Fixture -OriginUrl 'git@github.com:group/widget.git' -Shims @{ gh = @{ Out = '{"url":"https://github.com/group/widget/issues/2"}'; Err = 'a new gh release is available' } };
            (Invoke-Resolve $f '#2').Url | Should -Be 'https://github.com/group/widget/issues/2';
        }
    }

    Context 'failures' {

        It 'throws for a reference of another shape' {
            $f = New-Fixture -OriginUrl 'git@github.com:group/widget.git' -Shims @{ gh = @{ Out = '{}' } };
            { Invoke-Resolve $f 'widget-12' } | Should -Throw '*expected an http(s) URL*';
        }

        It 'throws for a non-http scheme' {
            $f = New-Fixture;
            { Invoke-Resolve $f 'ftp://example.com/7' } | Should -Throw '*expected an http(s) URL*';
        }

        It 'throws when the tracker is unknown' {
            $f = New-Fixture -OriginUrl 'git@git.example.com:group/widget.git';
            { Invoke-Resolve $f '#3' } | Should -Throw '*tracker*unknown*';
        }

        It 'throws when the CLI is unavailable' {
            $f = New-Fixture -OriginUrl 'git@github.com:group/widget.git';
            { Invoke-Resolve $f '#3' } | Should -Throw '*gh*not available*';
        }

        It 'throws when the CLI fails' {
            $f = New-Fixture -OriginUrl 'git@github.com:group/widget.git' -Shims @{ gh = @{ Out = ''; Err = 'no such issue'; Exit = 1 } };
            { Invoke-Resolve $f '#404' } | Should -Throw '*failed with exit code 1*no such issue*';
        }

        It 'throws when the CLI output has no url field' {
            $f = New-Fixture -OriginUrl 'git@github.com:group/widget.git' -Shims @{ gh = @{ Out = '{"title":"x"}' } };
            { Invoke-Resolve $f '#3' } | Should -Throw "*no 'url' field*";
        }

        It 'throws when the CLI output is not JSON' {
            $f = New-Fixture -OriginUrl 'git@gitlab.com:group/widget.git' -Shims @{ glab = @{ Out = 'oops' } };
            { Invoke-Resolve $f '#3' } | Should -Throw '*did not return JSON*';
        }
    }
}
