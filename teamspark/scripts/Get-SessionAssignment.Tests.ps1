BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot 'Get-SessionAssignment.ps1';
    $script:IssueA = 'https://gitlab.com/tmsdk/example/app/-/issues/1';
    $script:IssueB = 'https://gitlab.com/tmsdk/example/app/-/issues/2';

    function script:New-Session
    {
        param($Assignments, $Discovery)
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n').Substring(0, 8));
        New-Item -ItemType Directory -Path $dir | Out-Null;
        $store = @{ schemaVersion = 1; sessionId = 's1' };
        if ($null -ne $Assignments) { $store.assignments = $Assignments; }
        $path = Join-Path $dir 's1.json';
        $store | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path;
        if ($null -ne $Discovery)
        {
            $Discovery | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $dir 's1.discovery.json');
        }
        return $path;
    }
}

Describe 'Get-SessionAssignment' {
    It 'returns the store assignments when there are any' {
        $path = New-Session -Assignments @(@{ from = '2026-12-01T09:00:00Z'; primary = $script:IssueA; secondary = @($script:IssueB) }) -Discovery @{ assignment = @{ from = '2026-12-01T09:00:00Z'; primary = $script:IssueB; source = 'transcript' } };
        $result = @(& $script:ScriptPath -StorePath $path);
        $result.Count | Should -Be 1;
        $result[0]['primary'] | Should -Be $script:IssueA;
        @($result[0]['secondary']) | Should -Be @($script:IssueB);
        $result[0]['from'] | Should -Be '2026-12-01T09:00:00Z';
    }

    It 'returns every store assignment in order' {
        $path = New-Session -Assignments @(@{ from = '2026-12-01T09:00:00Z'; primary = $script:IssueA; secondary = @() }, @{ from = '2026-12-01T10:00:00Z'; primary = $script:IssueB; secondary = @() });
        @(& $script:ScriptPath -StorePath $path | ForEach-Object { $_['primary'] }) | Should -Be @($script:IssueA, $script:IssueB);
    }

    It 'lets a none assignment in the store replace the discovered one' {
        $path = New-Session -Assignments @(@{ from = '2026-12-01T09:00:00Z'; primary = $null; secondary = @() }) -Discovery @{ assignment = @{ from = '2026-12-01T09:00:00Z'; primary = $script:IssueB; source = 'transcript' } };
        $result = @(& $script:ScriptPath -StorePath $path);
        $result.Count | Should -Be 1;
        $result[0]['primary'] | Should -BeNullOrEmpty;
    }

    It 'returns the discovered assignment as one entry with an empty secondary when the store has none' {
        $path = New-Session -Assignments @() -Discovery @{ assignment = @{ from = '2026-12-01T09:00:00Z'; primary = $script:IssueB; source = 'transcript' } };
        $result = @(& $script:ScriptPath -StorePath $path);
        $result.Count | Should -Be 1;
        $result[0]['primary'] | Should -Be $script:IssueB;
        $result[0]['from'] | Should -Be '2026-12-01T09:00:00Z';
        @($result[0]['secondary']).Count | Should -Be 0;
    }

    It 'treats a store without an assignments key like an empty one' {
        $path = New-Session -Assignments $null -Discovery @{ assignment = @{ from = '2026-12-01T09:00:00Z'; primary = $script:IssueB; source = 'transcript' } };
        @(& $script:ScriptPath -StorePath $path)[0]['primary'] | Should -Be $script:IssueB;
    }

    It 'returns nothing without a discovery file' {
        @(& $script:ScriptPath -StorePath (New-Session -Assignments @())).Count | Should -Be 0;
    }

    It 'returns nothing when discovery has only candidates' {
        $path = New-Session -Assignments @() -Discovery @{ candidates = @(@{ url = $script:IssueA; source = 'transcript'; tier = 5 }) };
        @(& $script:ScriptPath -StorePath $path).Count | Should -Be 0;
    }

    It 'treats an unreadable discovery file as absent' {
        $path = New-Session -Assignments @();
        Set-Content -LiteralPath (Join-Path (Split-Path $path) 's1.discovery.json') -Value '{"assignment": {"from": ';
        @(& $script:ScriptPath -StorePath $path).Count | Should -Be 0;
    }

    It 'treats a discovery file that is not an object as absent' {
        $path = New-Session -Assignments @();
        Set-Content -LiteralPath (Join-Path (Split-Path $path) 's1.discovery.json') -Value '[1, 2]';
        @(& $script:ScriptPath -StorePath $path).Count | Should -Be 0;
    }

    It 'still returns the store assignments next to an unreadable discovery file' {
        $path = New-Session -Assignments @(@{ from = '2026-12-01T09:00:00Z'; primary = $script:IssueA; secondary = @() });
        Set-Content -LiteralPath (Join-Path (Split-Path $path) 's1.discovery.json') -Value 'garbage';
        @(& $script:ScriptPath -StorePath $path)[0]['primary'] | Should -Be $script:IssueA;
    }
}
