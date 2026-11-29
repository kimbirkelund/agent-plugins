BeforeAll {
    $script:Script = Join-Path $PSScriptRoot 'Invoke-ReportGate.ps1'
    $script:Prefix = 'Only SendMessage reaches'

    function script:ConvertTo-Line
    {
        param([hashtable] $Entry)
        if (-not $Entry.ContainsKey('agentId'))
        {
            $Entry.agentId = 'a1'
        }
        $Entry | ConvertTo-Json -Depth 8 -Compress
    }

    function script:New-Assignment
    {
        param([string] $Text = '<teammate-message teammate_id="team-lead">do it</teammate-message>')
        ConvertTo-Line @{ type = 'user'; message = @{ role = 'user'; content = $Text } }
    }

    function script:New-Prose
    {
        ConvertTo-Line @{ type = 'assistant'; message = @{ role = 'assistant'; content = @(@{ type = 'text'; text = 'done' }) } }
    }

    function script:New-Report
    {
        ConvertTo-Line @{
            type    = 'assistant'
            message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; name = 'SendMessage'; input = @{ to = 'team-lead' } }) }
        }
    }

    function script:New-ToolResult
    {
        ConvertTo-Line @{
            type    = 'user'
            message = @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 'x'; content = '<teammate-message>fake' }) }
        }
    }

    # Runs the hook in this process with & and restores everything it can change;
    # returns exit code, stdout and stderr as the child process did.
    function script:Invoke-Gate
    {
        param([string] $InputJson, [string] $StateRoot)
        $envNames = 'PATH', 'XDG_CONFIG_HOME', '__CODE_ROOT', 'CLAUDE_PLANS_REPO'
        $savedEnv = @{}
        foreach ($name in $envNames)
        {
            $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $savedLocation = Get-Location
        $savedOut = [Console]::Out
        $savedError = [Console]::Error
        $savedIn = [Console]::In
        $savedErrorAction = $global:ErrorActionPreference
        $savedErrorView = $global:ErrorView
        $savedRendering = $PSStyle.OutputRendering
        $savedExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction Ignore
        $outWriter = [IO.StringWriter]::new()
        $errWriter = [IO.StringWriter]::new()
        $pipeline = @()
        $exitCode = 0
        try
        {
            [Console]::SetOut($outWriter)
            [Console]::SetError($errWriter)
            [Console]::SetIn([IO.StringReader]::new(''))
            $global:ErrorView = 'NormalView'
            $PSStyle.OutputRendering = 'PlainText'
            $global:LASTEXITCODE = 0
            try
            {
                $pipeline = @(& $script:Script -InputJson $InputJson -StateRoot $StateRoot -FlushDelayMs 0 2>&1 |
                        ForEach-Object {
                            if ($_ -is [System.Management.Automation.ErrorRecord]) { $errWriter.WriteLine(($_ | Out-String).TrimEnd()) } else { $_ }
                        })
                $exitCode = $global:LASTEXITCODE
            }
            catch
            {
                $errWriter.WriteLine(($_ | Out-String).TrimEnd())
                $exitCode = 1
            }
        }
        finally
        {
            [Console]::SetOut($savedOut)
            [Console]::SetError($savedError)
            [Console]::SetIn($savedIn)
            foreach ($name in $envNames)
            {
                [Environment]::SetEnvironmentVariable($name, $savedEnv[$name])
            }
            Set-Location -LiteralPath $savedLocation.Path
            $global:ErrorActionPreference = $savedErrorAction
            $global:ErrorView = $savedErrorView
            $PSStyle.OutputRendering = $savedRendering
            if ($savedExitCode)
            {
                $global:LASTEXITCODE = $savedExitCode.Value
            }
            else
            {
                Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction Ignore
            }
        }
        $consoleLines = @($outWriter.ToString() -split '\r?\n')
        if ($consoleLines.Count -gt 0 -and $consoleLines[-1] -eq '')
        {
            $consoleLines = @($consoleLines | Select-Object -SkipLast 1)
        }
        [pscustomobject]@{
            ExitCode = $exitCode
            Stdout   = (@($consoleLines) + @($pipeline | ForEach-Object { "$_" })) -join "`n"
            Stderr   = $errWriter.ToString()
        }
    }

    function script:New-Payload
    {
        param([hashtable] $Override = @{})
        $payload = @{ session_id = 's1'; agent_id = 'a1'; teammate_name = 'worker-mte'; transcript_path = $script:Lead }
        foreach ($name in $Override.Keys)
        {
            $payload[$name] = $Override[$name]
        }
        $payload | ConvertTo-Json -Compress
    }

    function script:Get-State
    {
        $file = Join-Path $TestDrive 'state' 'report-gate' 's1.json'
        if (Test-Path $file) { Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
    }
}

Describe 'Invoke-ReportGate' {
    BeforeEach {
        $script:State = Join-Path $TestDrive 'state'
        # transcript_path is the lead's; the teammate's file is derived beside it.
        $script:Lead = Join-Path $TestDrive 's1.jsonl'
        $script:Transcript = Join-Path $TestDrive 's1' 'subagents' 'agent-a1.jsonl'
        Remove-Item $script:State, (Join-Path $TestDrive 's1'), $script:Lead -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force (Split-Path $script:Transcript) | Out-Null
        Set-Content $script:Lead ''
    }

    Context 'trigger on the teammate name' {
        BeforeEach {
            Set-Content $script:Transcript @((New-Assignment), (New-Prose))
        }

        It 'gates a name ending in -mte' {
            $r = Invoke-Gate (New-Payload @{ teammate_name = 'probe-mte' }) $script:State
            $r.ExitCode | Should -Be 2
            (Get-State)['s1:a1'] | Should -Be 1
        }

        It 'exits 0 without state for a name without the suffix, although no report was made' {
            $r = Invoke-Gate (New-Payload @{ teammate_name = 'probe' }) $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:State 'report-gate') | Should -BeFalse
        }

        It 'exits 0 without state when teammate_name is missing' {
            $payload = @{ session_id = 's1'; agent_id = 'a1'; transcript_path = $script:Lead } | ConvertTo-Json -Compress
            $r = Invoke-Gate $payload $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:State 'report-gate') | Should -BeFalse
        }

        It 'exits 0 without state when teammate_name is empty' {
            $r = Invoke-Gate (New-Payload @{ teammate_name = '' }) $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:State 'report-gate') | Should -BeFalse
        }

        It 'does not gate the suffix in other casing' {
            $r = Invoke-Gate (New-Payload @{ teammate_name = 'probe-MTE' }) $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:State 'report-gate') | Should -BeFalse
        }

        It 'does not gate a name with -mte in the middle' {
            $r = Invoke-Gate (New-Payload @{ teammate_name = 'probe-mte-2' }) $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:State 'report-gate') | Should -BeFalse
        }
    }

    Context 'feedback' {
        BeforeEach {
            $script:Fmt = "REPORT-FORMAT:`n``````json`n{`"zebra`": 1}`n``````"
        }

        It 'names no report shape when the assignment has no format section' {
            Set-Content $script:Transcript @((New-Assignment), (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.ExitCode | Should -Be 2
            $r.Stderr | Should -Not -Match 'outcome|files|evidence'
        }

        It 'takes the lead name from teammate_id' {
            Set-Content $script:Transcript @((New-Assignment '<teammate-message teammate_id="boss" summary="x">do it</teammate-message>'), (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.Stderr | Should -BeLike 'Only SendMessage reaches boss. *'
            $r.Stderr | Should -BeLike '*Send your full reply to boss by SendMessage now*'
        }

        It 'uses the lead for an untagged assignment' {
            Set-Content $script:Transcript @((New-Assignment 'plain spawn prompt'), (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.Stderr | Should -BeLike 'Only SendMessage reaches the lead. *'
            $r.Stderr | Should -BeLike '*Send your full reply to the lead by SendMessage now*'
        }

        It 'restates a format section from the spawn prompt verbatim' {
            Set-Content $script:Transcript @((New-Assignment "plain spawn prompt`n$($script:Fmt)"), (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.Stderr.Contains("`nThe reply format your assignment asked for:`n$($script:Fmt)") | Should -BeTrue
        }

        It 'prefers a section in a later assignment over the spawn prompt' {
            $first = New-Assignment "<teammate-message teammate_id=`"boss`">go`nREPORT-FORMAT: old</teammate-message>"
            $later = New-Assignment "<teammate-message teammate_id=`"boss`">again`nREPORT-FORMAT: new</teammate-message>"
            Set-Content $script:Transcript @($first, (New-Prose), $later, (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.Stderr | Should -BeLike '*REPORT-FORMAT: new*'
            $r.Stderr | Should -Not -BeLike '*REPORT-FORMAT: old*'
        }

        It 'falls back to the spawn prompt when a later assignment has no section' {
            $first = New-Assignment "go`nREPORT-FORMAT: old"
            $later = New-Assignment '<teammate-message teammate_id="boss">again</teammate-message>'
            Set-Content $script:Transcript @($first, (New-Prose), $later, (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.Stderr | Should -BeLike 'Only SendMessage reaches boss. *'
            $r.Stderr | Should -BeLike '*REPORT-FORMAT: old*'
        }

        It 'handles a tagged assignment in the session-sentence form' {
            $prefixed = New-Assignment "Another Claude session sent a message: <teammate-message teammate_id=`"boss`">go`nREPORT-FORMAT: shape</teammate-message>"
            Set-Content $script:Transcript @((New-Assignment 'spawn'), (New-Prose), $prefixed, (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.Stderr | Should -BeLike 'Only SendMessage reaches boss. *'
            $r.Stderr | Should -BeLike '*REPORT-FORMAT: shape*'
            $r.Stderr | Should -Not -BeLike '*</teammate-message>*'
        }

        It 'leaves the closing teammate-message tag out of the section' {
            Set-Content $script:Transcript @((New-Assignment "<teammate-message teammate_id=`"boss`">go`nREPORT-FORMAT: shape</teammate-message>"), (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.Stderr | Should -BeLike '*REPORT-FORMAT: shape*'
            $r.Stderr | Should -Not -BeLike '*</teammate-message>*'
        }

        It 'leaves out a section over 4000 characters' {
            $big = 'REPORT-FORMAT: ' + ('x' * 4000)
            Set-Content $script:Transcript @((New-Assignment "spawn`n$big"), (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.ExitCode | Should -Be 2
            $r.Stderr | Should -Not -BeLike '*REPORT-FORMAT*'
            $r.Stderr | Should -Not -BeLike '*The reply format your assignment asked for:*'
        }

        It 'gives the fixed sentence alone without a section' {
            Set-Content $script:Transcript @((New-Assignment), (New-Prose))
            $r = Invoke-Gate (New-Payload) $script:State
            $expected = 'Only SendMessage reaches boss. Nothing you wrote since your last assignment was delivered. Send your full reply to boss by SendMessage now, in the reply format your assignment asked for. Send the content itself, not a summary of it and not a pointer to it. Then go idle.'
            $r.Stderr.Trim() | Should -Be ($expected -replace 'boss', 'team-lead')
        }
    }

    Context 'report present' {
        It 'exits 0 and removes the state key' {
            New-Item -ItemType Directory -Force (Join-Path $script:State 'report-gate') | Out-Null
            Set-Content (Join-Path $script:State 'report-gate' 's1.json') '{"s1:a1":1}'
            Set-Content $script:Transcript @((New-Assignment), (New-Report))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            (Get-State).ContainsKey('s1:a1') | Should -BeFalse
        }

        It 'exits 0 when the lead transcript holds no SendMessage' {
            Set-Content $script:Transcript @((New-Assignment), (New-Report))
            Set-Content $script:Lead @((New-Assignment), (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 0
        }

        It 'ignores a SendMessage made before the last assignment' {
            Set-Content $script:Transcript @((New-Assignment), (New-Report), (New-Assignment), (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 2
        }
    }

    Context 'no report' {
        BeforeEach {
            Set-Content $script:Transcript @((New-Assignment), (New-Prose))
        }

        It 'pushes back with the prefix and counts 1' {
            $r = Invoke-Gate (New-Payload) $script:State
            $r.ExitCode | Should -Be 2
            $r.Stderr | Should -BeLike "$($script:Prefix)*"
            (Get-State)['s1:a1'] | Should -Be 1
        }

        It 'counts 2 on the second idle' {
            1..2 | ForEach-Object { $r = Invoke-Gate (New-Payload) $script:State }
            $r.ExitCode | Should -Be 2
            (Get-State)['s1:a1'] | Should -Be 2
        }

        It 'gives up on the third idle with -1 and a stdout line' {
            1..3 | ForEach-Object { $r = Invoke-Gate (New-Payload) $script:State }
            $r.ExitCode | Should -Be 0
            $r.Stdout | Should -Be 'ReportGateHook: s1:a1 idled without a delivered report'
            (Get-State)['s1:a1'] | Should -Be -1
        }

        It 'stays silent on the fourth idle and keeps -1' {
            1..4 | ForEach-Object { $r = Invoke-Gate (New-Payload) $script:State }
            $r.ExitCode | Should -Be 0
            $r.Stdout | Should -BeNullOrEmpty
            $r.Stderr | Should -BeNullOrEmpty
            (Get-State)['s1:a1'] | Should -Be -1
        }

        It 'keys on agent_id, not teammate_name' {
            Invoke-Gate (New-Payload) $script:State | Out-Null
            (Get-State).ContainsKey('s1:a1') | Should -BeTrue
            (Get-State).ContainsKey('s1:worker-mte') | Should -BeFalse
        }

        It 'pushes back when only the lead transcript holds a SendMessage' {
            Set-Content $script:Lead @((New-Assignment), (New-Report))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 2
        }
    }

    Context 'what counts as an assignment' {
        It 'does not count the feedback wrapped in a teammate-message tag as an assignment' {
            $wrapped = New-Assignment "<teammate-message teammate_id=`"system`">$($script:Prefix) lead. Send your reply.</teammate-message>"
            Set-Content $script:Transcript @((New-Assignment), (New-Report), $wrapped, (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 0
        }

        It 'does not count a tool_result entry as an assignment' {
            Set-Content $script:Transcript @((New-Assignment), (New-Report), (New-ToolResult), (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 0
        }

        It 'does not count feedback wrapped in a tag with a greater-than sign in an attribute' {
            $wrapped = New-Assignment "<teammate-message teammate_id=`"system`" summary=`"a > b`">$($script:Prefix) lead. Send your reply.</teammate-message>"
            Set-Content $script:Transcript @((New-Assignment), (New-Report), $wrapped, (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 0
        }

        It 'recognises an assignment prefixed with the session sentence' {
            $prefixed = New-Assignment 'Another Claude session sent a message: <teammate-message teammate_id="mate">do it</teammate-message>'
            Set-Content $script:Transcript @((New-Assignment), (New-Report), $prefixed, (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 2
        }

        It 'does not count prefixed feedback as an assignment' {
            $wrapped = New-Assignment "Another Claude session sent a message: <teammate-message teammate_id=`"system`">$($script:Prefix) lead. Send your reply.</teammate-message>"
            Set-Content $script:Transcript @((New-Assignment), (New-Report), $wrapped, (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 0
        }

        It 'accepts a report after an untagged spawn prompt' {
            Set-Content $script:Transcript @((New-Assignment 'plain spawn prompt'), (New-Report))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 0
        }

        It 'treats line 0 as the assignment, so a report on line 0 does not count' {
            Set-Content $script:Transcript @((New-Report))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 2
        }
    }

    Context 'fail open' {
        It 'exits 0 when the derived transcript is missing' {
            $r = Invoke-Gate (New-Payload) $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
        }

        It 'exits 0 when the transcript is over 5 MB' {
            $fs = [IO.File]::Create($script:Transcript)
            $fs.SetLength(6MB)
            $fs.Dispose()
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 0
        }

        It 'skips a malformed line and still gates on the rest' {
            Set-Content $script:Transcript @((New-Assignment), '{not json', (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 2
        }

        It 'exits 0 when the first entry agentId differs from agent_id' {
            $foreign = { param($Line) $Line -replace '"agentId":"a1"', '"agentId":"other"' }
            Set-Content $script:Transcript @((& $foreign (New-Assignment)), (& $foreign (New-Prose)))
            $r = Invoke-Gate (New-Payload) $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:State 'report-gate') | Should -BeFalse
        }

        It 'skips a blank first line when checking the first entry agentId' {
            Set-Content $script:Transcript @('', (New-Assignment), (New-Prose))
            (Invoke-Gate (New-Payload) $script:State).ExitCode | Should -Be 2
        }

        It 'exits 0 on unparsable stdin' {
            (Invoke-Gate 'not json at all' $script:State).ExitCode | Should -Be 0
        }

        It 'exits 0 on empty input' {
            (Invoke-Gate ' ' $script:State).ExitCode | Should -Be 0
        }

        It 'exits 0 without state when session_id is missing' {
            Set-Content $script:Transcript @((New-Assignment), (New-Prose))
            $payload = @{ agent_id = 'a1'; transcript_path = $script:Lead } | ConvertTo-Json -Compress
            $r = Invoke-Gate $payload $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:State 'report-gate') | Should -BeFalse
        }

        It 'exits 0 without state when agent_id is missing, even with teammate_name' {
            Set-Content $script:Transcript @((New-Assignment), (New-Prose))
            Set-Content (Join-Path (Split-Path $script:Transcript) 'agent-worker-mte.jsonl') @((New-Assignment), (New-Prose))
            $payload = @{ session_id = 's1'; teammate_name = 'worker-mte'; transcript_path = $script:Lead } | ConvertTo-Json -Compress
            $r = Invoke-Gate $payload $script:State
            $r.ExitCode | Should -Be 0
            $r.Stderr | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:State 'report-gate') | Should -BeFalse
        }

        It 'exits 0 when the state file cannot be used' {
            Set-Content $script:Transcript @((New-Assignment), (New-Prose))
            $blocker = Join-Path $TestDrive 'blocker'
            Set-Content $blocker 'a file where a directory should be'
            (Invoke-Gate (New-Payload) $blocker).ExitCode | Should -Be 0
        }
    }
}
