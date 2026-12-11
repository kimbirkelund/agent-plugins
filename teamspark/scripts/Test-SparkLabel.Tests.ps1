BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Test-SparkLabel.ps1';
    $script:Issue = 'https://gitlab.com/tmsdk/example/app/-/issues/1';
    $script:SavedEnv = @{ PATH = $env:PATH; GLAB_STUB_DIR = $env:GLAB_STUB_DIR };

    # A glab stub answering `glab api projects/<project>/issues/<iid>` from <dir>/<iid>.json,
    # failing when <dir>/fail exists.
    function script:New-Fixture
    {
        param([string] $Json)
        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        $bin = Join-Path $base 'bin';
        $stubDir = Join-Path $base 'stub';
        New-Item -ItemType Directory -Path $bin, $stubDir -Force | Out-Null;
        Set-Content -LiteralPath (Join-Path $stubDir '1.json') -Value $Json;
        $stub = @'
#!/bin/sh
if [ -f "$GLAB_STUB_DIR/fail" ]; then echo boom >&2; exit 1; fi
iid="${2##*/}"
/bin/cat "$GLAB_STUB_DIR/$iid.json"
'@;
        $path = Join-Path $bin 'glab';
        Set-Content -LiteralPath $path -Value $stub;
        if (-not $IsWindows) { & /bin/chmod +x $path }
        $env:PATH = $script:SavedEnv.PATH;
        $env:PATH = $bin + [IO.Path]::PathSeparator + $env:PATH;
        $env:GLAB_STUB_DIR = $stubDir;
        return $stubDir;
    }
}

AfterAll {
    $env:PATH = $script:SavedEnv.PATH;
    $env:GLAB_STUB_DIR = $script:SavedEnv.GLAB_STUB_DIR;
}

Describe 'Test-SparkLabel' {
    It 'returns true when the label is present' {
        New-Fixture '{"labels":["bug","SPARK"]}' | Out-Null;
        & $script:ScriptPath -Url $script:Issue | Should -BeTrue;
    }

    It 'matches the label in any casing' {
        New-Fixture '{"labels":["spark"]}' | Out-Null;
        & $script:ScriptPath -Url $script:Issue | Should -BeTrue;
        New-Fixture '{"labels":["Spark"]}' | Out-Null;
        & $script:ScriptPath -Url $script:Issue | Should -BeTrue;
    }

    It 'returns false when the label is absent' {
        New-Fixture '{"labels":["bug","SPARKLE"]}' | Out-Null;
        & $script:ScriptPath -Url $script:Issue | Should -BeFalse;
    }

    It 'returns false for an issue with no labels' {
        New-Fixture '{"labels":[]}' | Out-Null;
        & $script:ScriptPath -Url $script:Issue | Should -BeFalse;
    }

    It 'throws when glab fails' {
        $stub = New-Fixture '{"labels":["SPARK"]}';
        New-Item -ItemType File -Path (Join-Path $stub 'fail') | Out-Null;
        { & $script:ScriptPath -Url $script:Issue } | Should -Throw 'glab exited with 1';
    }

    It 'throws for a URL that is not a tmsdk issue' {
        { & $script:ScriptPath -Url 'https://example.com/x' } | Should -Throw 'Not a gitlab.com/tmsdk issue URL*';
    }
}
