# pr-merge-gate.Tests.ps1 -- Pester 3.4.0 (Issue #394)
#
# Cubre G1-G33b, las condiciones del challenger (G1) y los registros de log del Issue #394
# (gate de metodo de merge para PRs de release). Dot-sourcea el hook para invocar
# Test-PrMergeGate / Invoke-PrMergeGateEntry in-process y mockear Resolve-PrForGate,
# Get-OriginRepoSlug e Invoke-GhWithTimeout. Las unicas pruebas fuera de proceso son G20 y G30.
# Solo ASCII.

. (Join-Path $PSScriptRoot 'pr-merge-gate.ps1')

$script:HookDir = $PSScriptRoot
$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path

$prSyncBack = [pscustomobject]@{ number = 12; state = 'OPEN'; baseRefName = 'develop'; headRefName = 'chore/sync-back-v2.8.0'; headRefOid = 'abc123' }
$prSyncBackFix = [pscustomobject]@{ number = 12; state = 'OPEN'; baseRefName = 'develop'; headRefName = 'fix/sync-back-v2.7.0'; headRefOid = 'abc123' }
$prPromote = [pscustomobject]@{ number = 12; state = 'OPEN'; baseRefName = 'main'; headRefName = 'develop'; headRefOid = 'abc123' }
$prStandard = [pscustomobject]@{ number = 12; state = 'OPEN'; baseRefName = 'develop'; headRefName = 'feature/issue-1-algo'; headRefOid = 'abc123' }
$prMerged = [pscustomobject]@{ number = 12; state = 'MERGED'; baseRefName = 'develop'; headRefName = 'chore/sync-back-v2.8.0'; headRefOid = 'abc123' }
$prClosed = [pscustomobject]@{ number = 12; state = 'CLOSED'; baseRefName = 'develop'; headRefName = 'chore/sync-back-v2.8.0'; headRefOid = 'abc123' }

function New-GateTempDir {
    $d = Join-Path ([System.IO.Path]::GetTempPath()) ('aura-gate-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    return $d
}

function Invoke-HookProcess {
    param([string]$HookFile, [string]$Json, [string]$WorkDir)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'pwsh'
    $psi.Arguments = '-NoProfile -NonInteractive -File "' + $HookFile + '"'
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $WorkDir
    [void]$psi.EnvironmentVariables.Remove('AURA_GATE_BYPASS')
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $p.StandardInput.Write($Json)
    $p.StandardInput.Close()
    if (-not $p.WaitForExit(60000)) { try { $p.Kill() } catch { } ; return @{ Exit = -1; Stdout = ''; Stderr = 'timeout del test' } }
    $p.WaitForExit()
    return @{ Exit = $p.ExitCode; Stdout = $outTask.Result; Stderr = $errTask.Result }
}

function New-HookJson {
    param([string]$Command, [string]$SessionId = 'sess-test')
    return (@{ tool_name = 'Bash'; session_id = $SessionId; tool_input = @{ command = $Command } } | ConvertTo-Json -Compress)
}

Describe 'G31 - Get-MergeTarget con flags cortos que llevan valor' {

    It 'G31: -R o/r 12 --squash resuelve 12, no el valor del flag' {
        Get-MergeTarget -Segment 'gh pr merge -R o/r 12 --squash' | Should Be '12'
    }

    It 'G31: -t con valor antes del target' {
        Get-MergeTarget -Segment 'gh pr merge -t "titulo largo" 12 --squash' | Should Be '12'
    }

    It 'G31: -b con valor antes del target' {
        Get-MergeTarget -Segment 'gh pr merge -b cuerpo 12 --merge' | Should Be '12'
    }

    It 'G31: -F con valor antes del target' {
        Get-MergeTarget -Segment 'gh pr merge -F notas.txt 12 --merge' | Should Be '12'
    }

    It 'G31: --repo largo sigue funcionando' {
        Get-MergeTarget -Segment 'gh pr merge --repo o/r 12 --squash' | Should Be '12'
    }

    It 'condicion 1 del challenger: -r (rebase) antes del target no consume el target' {
        Get-MergeTarget -Segment 'gh pr merge -r 12' | Should Be '12'
    }

    It 'condicion 1 del challenger: -s (squash) antes del target no consume el target' {
        Get-MergeTarget -Segment 'gh pr merge -s 12' | Should Be '12'
    }

    It 'flags cortos agrupados (-ds) no consumen el target' {
        Get-MergeTarget -Segment 'gh pr merge -ds 12' | Should Be '12'
    }

    It 'sin target explicito devuelve null' {
        Get-MergeTarget -Segment 'gh pr merge --squash' | Should Be $null
    }
}

Describe 'Test-PrMergeGate - R1 metodo de merge en PRs criticos (G1-G9, G13, G14, G27)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
    }

    It 'G1: --squash sobre sync-back bloquea y el motivo menciona --merge' {
        Mock Resolve-PrForGate { $prSyncBack }
        $r = Test-PrMergeGate -Command 'gh pr merge 12 --squash'
        $r.decision | Should Be 'block'
        $r.reason | Should Match '--merge'
        $r.reason | Should Match 'sync-back'
    }

    It 'G2: --merge sobre sync-back permite' {
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge 12 --merge' | Should Be $null
    }

    It 'G2: sync-back con head fix/sync-back-* (PR #243) tambien es critico' {
        Mock Resolve-PrForGate { $prSyncBackFix }
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash').decision | Should Be 'block'
        Test-PrMergeGate -Command 'gh pr merge 12 --merge' | Should Be $null
    }

    It 'G3: sin flag de metodo sobre sync-back bloquea' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr merge 12').decision | Should Be 'block'
    }

    It 'G4: --rebase sobre release-promote bloquea' {
        Mock Resolve-PrForGate { $prPromote }
        (Test-PrMergeGate -Command 'gh pr merge 12 --rebase').decision | Should Be 'block'
    }

    It 'G4: --merge sobre release-promote permite' {
        Mock Resolve-PrForGate { $prPromote }
        Test-PrMergeGate -Command 'gh pr merge 12 --merge' | Should Be $null
    }

    It 'G5: -s sobre sync-back bloquea' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr merge 12 -s').decision | Should Be 'block'
    }

    It 'G5: -r sobre sync-back bloquea' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr merge 12 -r').decision | Should Be 'block'
    }

    It 'G5: -m sobre sync-back permite' {
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge 12 -m' | Should Be $null
    }

    It 'G5b: flags cortos agrupados -ds bloquea (squash)' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr merge 12 -ds').decision | Should Be 'block'
    }

    It 'G5b: flags cortos agrupados -dm permite (merge)' {
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge 12 -dm' | Should Be $null
    }

    It 'G5b: --merge junto con --squash bloquea (debe ser exactamente --merge)' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr merge 12 --merge --squash').decision | Should Be 'block'
    }

    It 'G6: PR standard con --squash permite (no hay R2 en este issue)' {
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 12 --squash' | Should Be $null
    }

    It 'G6: PR standard con --merge permite' {
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 12 --merge' | Should Be $null
    }

    It 'G7: PR MERGED permite (nada que gatear)' {
        Mock Resolve-PrForGate { $prMerged }
        Test-PrMergeGate -Command 'gh pr merge 12 --squash' | Should Be $null
    }

    It 'G7: PR CLOSED permite (nada que gatear)' {
        Mock Resolve-PrForGate { $prClosed }
        Test-PrMergeGate -Command 'gh pr merge 12 --squash' | Should Be $null
    }

    It 'G8: Resolve-PrForGate devuelve null bloquea (fail-closed)' {
        Mock Resolve-PrForGate { $null }
        $r = Test-PrMergeGate -Command 'gh pr merge 12 --squash'
        $r.decision | Should Be 'block'
        $r.reason | Should Match 'no se pudo resolver el PR'
    }

    It 'G9: --repo otro/repo queda fuera de alcance' {
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge 12 --squash --repo otro/repo' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'G9: -R otro/repo (flag corto) queda fuera de alcance' {
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge -R otro/repo 12 --squash' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'G9: --repo igual al origin si aplica el gate' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash --repo diegosvart/aura-agent-kit').decision | Should Be 'block'
    }

    It 'G13: comando compuesto, el segundo merge es sync-back con squash' {
        Mock Resolve-PrForGate { $prStandard }
        Mock Resolve-PrForGate { $prSyncBack } -ParameterFilter { $Target -eq '2' }
        $r = Test-PrMergeGate -Command 'gh pr merge 1 --merge && gh pr merge 2 --squash'
        $r.decision | Should Be 'block'
    }

    It 'G14: gh pr "merge" 5 --squash sobre PR critico bloquea (tokenizador)' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr "merge" 5 --squash').decision | Should Be 'block'
    }

    It 'G14b: g"h" pr merge 5 --squash bloquea (el pre-filtro se aplica sobre texto sin comillas)' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'g"h" pr merge 5 --squash').decision | Should Be 'block'
    }

    It 'G14b: g\h pr merge 5 --squash bloquea (el pre-filtro se aplica sobre texto sin backslashes)' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'g\h pr merge 5 --squash').decision | Should Be 'block'
    }

    It 'G27: --merge --auto sobre sync-back permite' {
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge 12 --merge --auto' | Should Be $null
    }

    It 'resuelve el target con -R/-t antes del numero (G31 integrado)' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr merge -R diegosvart/aura-agent-kit -t "x" 12 --squash').decision | Should Be 'block'
        Assert-MockCalled Resolve-PrForGate -ParameterFilter { $Target -eq '12' } -Times 1 -Scope It
    }
}

Describe 'Test-PrMergeGate - R4 --admin y --auto en standard (G15, G21)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
    }

    It 'G15: --admin sobre PR standard sin bypass bloquea' {
        Mock Resolve-PrForGate { $prStandard }
        $r = Test-PrMergeGate -Command 'gh pr merge 12 --squash --admin'
        $r.decision | Should Be 'block'
        $r.reason | Should Match '--admin'
    }

    It 'G15: --admin sobre sync-back con --merge bloquea' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'gh pr merge 12 --merge --admin').decision | Should Be 'block'
    }

    It 'G21: --auto sobre PR standard bloquea' {
        Mock Resolve-PrForGate { $prStandard }
        $r = Test-PrMergeGate -Command 'gh pr merge 12 --squash --auto'
        $r.decision | Should Be 'block'
        $r.reason | Should Match '--auto'
    }

    It 'G21: --auto sobre standard con --merge tambien bloquea' {
        Mock Resolve-PrForGate { $prStandard }
        (Test-PrMergeGate -Command 'gh pr merge 12 --merge --auto').decision | Should Be 'block'
    }

    It '--disable-auto no es --auto' {
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 12 --disable-auto' | Should Be $null
    }
}

Describe 'Test-PrMergeGate - bypass nivel 2 por entorno (G16, G16b, G17)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
    }
    AfterEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
    }

    It 'G16: AURA_GATE_BYPASS (>= 10 caracteres) en el entorno permite --admin y registra nivel 2' {
        $env:AURA_GATE_BYPASS = 'motivo largo valido'
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 12 --squash --admin' | Should Be $null
        Assert-MockCalled Write-GateBypassLog -Times 1 -ParameterFilter { ($Rules -contains 'R4') -and ($Reason -eq 'motivo largo valido') -and ($Pr -eq 12) } -Scope It
    }

    It 'G16: motivo corto (< 10 caracteres) bloquea' {
        $env:AURA_GATE_BYPASS = 'corto'
        Mock Resolve-PrForGate { $prStandard }
        $r = Test-PrMergeGate -Command 'gh pr merge 12 --squash --admin'
        $r.decision | Should Be 'block'
        Assert-MockCalled Write-GateBypassLog -Times 0 -Scope It
    }

    It 'G16: motivo vacio bloquea' {
        $env:AURA_GATE_BYPASS = ''
        Mock Resolve-PrForGate { $prStandard }
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash --admin').decision | Should Be 'block'
    }

    It 'G16b: el bypass saltea R1 (--squash sobre sync-back) y registra la regla' {
        $env:AURA_GATE_BYPASS = 'motivo largo valido'
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge 12 --squash' | Should Be $null
        Assert-MockCalled Write-GateBypassLog -Times 1 -ParameterFilter { $Rules -contains 'R1' } -Scope It
    }

    It 'G16b: el bypass saltea el bloqueo de --auto en standard y registra la regla' {
        $env:AURA_GATE_BYPASS = 'motivo largo valido'
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 12 --squash --auto' | Should Be $null
        Assert-MockCalled Write-GateBypassLog -Times 1 -ParameterFilter { $Rules -contains 'auto' } -Scope It
    }

    It 'G16b: el bypass NO saltea R0 (gh api PUT a pulls/N/merge sigue bloqueado)' {
        $env:AURA_GATE_BYPASS = 'motivo largo valido'
        Mock Resolve-PrForGate { $prStandard }
        $r = Test-PrMergeGate -Command 'gh api -X PUT repos/o/r/pulls/12/merge -f merge_method=squash'
        $r.decision | Should Be 'block'
        Assert-MockCalled Write-GateBypassLog -Times 0 -Scope It
    }

    It 'sin violacion no se registra bypass aunque la variable este presente' {
        $env:AURA_GATE_BYPASS = 'motivo largo valido'
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge 12 --merge' | Should Be $null
        Assert-MockCalled Write-GateBypassLog -Times 0 -Scope It
    }

    It 'G17: AURA_GATE_BYPASS dentro del comando (sintaxis bash) se ignora y el mensaje lo aclara' {
        Mock Resolve-PrForGate { $prStandard }
        $r = Test-PrMergeGate -Command 'AURA_GATE_BYPASS="motivo largo valido" gh pr merge 5 --admin'
        $r.decision | Should Be 'block'
        $r.reason | Should Match 'AURA_GATE_BYPASS'
        $r.reason | Should Match 'no existe'
        Assert-MockCalled Write-GateBypassLog -Times 0 -Scope It
    }

    It 'G17: $env:AURA_GATE_BYPASS asignado dentro del comando (PowerShell) se ignora' {
        Mock Resolve-PrForGate { $prStandard }
        $r = Test-PrMergeGate -Command "`$env:AURA_GATE_BYPASS='motivo largo valido'; gh pr merge 5 --admin"
        $r.decision | Should Be 'block'
        $r.reason | Should Match 'no existe'
        Assert-MockCalled Write-GateBypassLog -Times 0 -Scope It
    }
}

Describe 'Write-GateBypassLog - registro nativo en process-errors.jsonl (G18)' {

    It 'G18: agrega una linea JSON con tipo gate-bypass, afectado, regla, motivo y session_id; sin BOM' {
        $dir = New-GateTempDir
        $path = Join-Path $dir 'nuevo\observability\process-errors.jsonl'
        Write-GateBypassLog -Path $path -Pr 12 -Rules @('R1', 'auto') -Reason 'motivo largo valido' -SessionId 'sess-1'
        Test-Path $path | Should Be $true
        $bytes = [System.IO.File]::ReadAllBytes($path)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should Be $false
        $lines = @([System.IO.File]::ReadAllLines($path) | Where-Object { $_ })
        $lines.Count | Should Be 1
        $o = $lines[0] | ConvertFrom-Json
        $o.tipo | Should Be 'gate-bypass'
        $o.afectado | Should Be 'PR #12'
        $o.session_id | Should Be 'sess-1'
        $o.corregido | Should Be $false
        $o.descripcion | Should Match 'R1'
        $o.descripcion | Should Match 'auto'
        $o.descripcion | Should Match 'motivo largo valido'
        $o.descripcion | Should Match 'nivel 2'
        $lines[0] | Should Match '"logged_at":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"'
        (@($o.PSObject.Properties.Name) -join ',') | Should Be 'logged_at,session_id,tipo,descripcion,afectado,corregido'
        Remove-Item -Recurse -Force $dir
    }

    It 'dos registros consecutivos quedan en lineas separadas' {
        $dir = New-GateTempDir
        $path = Join-Path $dir 'process-errors.jsonl'
        Write-GateBypassLog -Path $path -Pr 1 -Rules @('R4') -Reason 'motivo largo valido' -SessionId 's'
        Write-GateBypassLog -Path $path -Pr 2 -Rules @('R4') -Reason 'motivo largo valido' -SessionId 's'
        @([System.IO.File]::ReadAllLines($path) | Where-Object { $_ }).Count | Should Be 2
        Remove-Item -Recurse -Force $dir
    }
}

Describe 'Write-GateEventLog - registro de bloqueos (decision 3a)' {

    It 'escribe tipo gate-block con el esquema de log-process-error.sh y crea el directorio' {
        $dir = New-GateTempDir
        $path = Join-Path $dir 'a\b\process-errors.jsonl'
        Write-GateEventLog -Path $path -Tipo 'gate-block' -Afectado 'PR #7' -Descripcion 'R1 en sync-back' -SessionId 'sess-9' -Corregido $false
        $o = @([System.IO.File]::ReadAllLines($path) | Where-Object { $_ })[0] | ConvertFrom-Json
        $o.tipo | Should Be 'gate-block'
        $o.afectado | Should Be 'PR #7'
        $o.session_id | Should Be 'sess-9'
        $o.corregido | Should Be $false
        Remove-Item -Recurse -Force $dir
    }

    It 'sin ruta resoluble (fuera de un repo git) no lanza ni escribe' {
        Mock Get-GateEventLogPath { $null }
        { Write-GateEventLog -Tipo 'gate-block' -Afectado 'x' -Descripcion 'y' -SessionId 's' } | Should Not Throw
    }
}

Describe 'Test-PrMergeGate - R0 vias alternativas de merge (G10, G11, G12, G22, G23)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Resolve-PrForGate { $prStandard }
    }

    It 'G10: gh api -X PUT a pulls/N/merge bloquea con el mensaje de via alternativa' {
        $r = Test-PrMergeGate -Command 'gh api -X PUT repos/o/r/pulls/12/merge -f merge_method=squash'
        $r.decision | Should Be 'block'
        $r.reason | Should Match 'usar .gh pr merge. para que el gate aplique'
    }

    It 'G10: formas del metodo --method PUT, --method=PUT, -XPUT, flag despues del endpoint' {
        (Test-PrMergeGate -Command 'gh api --method PUT repos/o/r/pulls/12/merge').decision | Should Be 'block'
        (Test-PrMergeGate -Command 'gh api --method=PUT repos/o/r/pulls/12/merge').decision | Should Be 'block'
        (Test-PrMergeGate -Command 'gh api -XPUT repos/o/r/pulls/12/merge').decision | Should Be 'block'
        (Test-PrMergeGate -Command 'gh api repos/o/r/pulls/12/merge --method PUT').decision | Should Be 'block'
    }

    It 'G10: endpoint con barra inicial, URL completa o placeholders' {
        (Test-PrMergeGate -Command 'gh api -X PUT /repos/o/r/pulls/12/merge').decision | Should Be 'block'
        (Test-PrMergeGate -Command 'gh api -X PUT https://api.github.com/repos/o/r/pulls/12/merge').decision | Should Be 'block'
        (Test-PrMergeGate -Command 'gh api -X PUT repos/{owner}/{repo}/pulls/12/merge').decision | Should Be 'block'
    }

    It 'G10: POST implicito por -f hacia pulls/N/merge bloquea' {
        (Test-PrMergeGate -Command 'gh api repos/o/r/pulls/12/merge -f merge_method=merge').decision | Should Be 'block'
    }

    It 'G11: gh api graphql con mergePullRequest en el texto bloquea' {
        $c = 'gh api graphql -f query=''mutation { mergePullRequest(input:{pullRequestId:"X"}) { clientMutationId } }'''
        (Test-PrMergeGate -Command $c).decision | Should Be 'block'
    }

    It 'G11: gh api graphql con enablePullRequestAutoMerge en el texto bloquea' {
        $c = 'gh api graphql -f query=''mutation { enablePullRequestAutoMerge(input:{pullRequestId:"X"}) { clientMutationId } }'''
        (Test-PrMergeGate -Command $c).decision | Should Be 'block'
    }

    It 'G12: gh api GET sobre pulls/N no se toca' {
        Test-PrMergeGate -Command 'gh api repos/o/r/pulls/12' | Should Be $null
    }

    It 'G12: gh api GET sobre merges no se toca' {
        Test-PrMergeGate -Command 'gh api repos/o/r/merges' | Should Be $null
    }

    It 'G12: gh api GET sobre pulls/N/merge (consulta si fue mergeado) no se toca' {
        Test-PrMergeGate -Command 'gh api repos/o/r/pulls/12/merge' | Should Be $null
    }

    It 'G12: -X GET explicito con -f no es merge (gh manda los campos como query)' {
        Test-PrMergeGate -Command 'gh api -X GET repos/o/r/pulls/12/merge -f x=1' | Should Be $null
    }

    It 'G12: gh api graphql de lectura no se toca' {
        Test-PrMergeGate -Command 'gh api graphql -f query=''query { viewer { login } }''' | Should Be $null
    }

    It 'G22: POST implicito hacia merges (-f base -f head) bloquea' {
        (Test-PrMergeGate -Command 'gh api repos/o/r/merges -f base=develop -f head=x').decision | Should Be 'block'
    }

    It 'G22: -X POST explicito hacia merges bloquea' {
        (Test-PrMergeGate -Command 'gh api -X POST repos/o/r/merges').decision | Should Be 'block'
    }

    It 'G23: gh api graphql -F query=@archivo bloquea (texto no inspeccionable)' {
        (Test-PrMergeGate -Command 'gh api graphql -F query=@consulta.graphql').decision | Should Be 'block'
    }

    It 'G23: gh api graphql --input q.json bloquea' {
        (Test-PrMergeGate -Command 'gh api graphql --input q.json').decision | Should Be 'block'
    }

    It 'G23: gh api graphql -f query=@- (stdin) bloquea' {
        (Test-PrMergeGate -Command 'gh api graphql -f query=@-').decision | Should Be 'block'
    }
}

Describe 'Resolve-PrForGate y timeout de gh (G25)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
    }

    It 'G25: timeout de gh bloquea con "no se pudo resolver el PR"' {
        Mock Invoke-GhWithTimeout { @{ Ok = $false; TimedOut = $true; Output = '' } }
        $r = Test-PrMergeGate -Command 'gh pr merge 12 --merge'
        $r.decision | Should Be 'block'
        $r.reason | Should Match 'no se pudo resolver el PR'
    }

    It 'Resolve-PrForGate parsea la salida de gh pr view' {
        Mock Invoke-GhWithTimeout { @{ Ok = $true; TimedOut = $false; Output = '{"number":12,"state":"OPEN","baseRefName":"main","headRefName":"develop","headRefOid":"abc"}' } }
        $pr = Resolve-PrForGate -Target '12' -RepoSlug 'o/r' -TimeoutMs 1000
        $pr.number | Should Be 12
        $pr.baseRefName | Should Be 'main'
        Assert-MockCalled Invoke-GhWithTimeout -ParameterFilter { ($GhArgs -contains 'pr') -and ($GhArgs -contains 'view') -and ($GhArgs -contains '12') -and ($GhArgs -contains '--repo') -and ($GhArgs -contains 'o/r') } -Scope It
    }

    It 'Resolve-PrForGate devuelve null si gh falla o la salida no es JSON' {
        Mock Invoke-GhWithTimeout { @{ Ok = $false; TimedOut = $false; Output = '' } }
        Resolve-PrForGate -Target '12' -RepoSlug '' -TimeoutMs 1000 | Should Be $null
        Mock Invoke-GhWithTimeout { @{ Ok = $true; TimedOut = $false; Output = 'no es json' } }
        Resolve-PrForGate -Target '12' -RepoSlug '' -TimeoutMs 1000 | Should Be $null
    }
}

Describe 'Test-PrMergeGate - pre-filtro y costuras (G25, G25b, G26, condicion 3)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
    }

    It 'G26: git status y gh issue list devuelven null sin invocar Resolve-PrForGate' {
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'git status' | Should Be $null
        Test-PrMergeGate -Command 'gh issue list --label ready' | Should Be $null
        Test-PrMergeGate -Command 'git merge feature/x' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'condicion 3: $G pr merge (invocacion via variable) no se saltea por el pre-filtro' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command '$G pr merge 12 --squash').decision | Should Be 'block'
    }

    It 'condicion 3: G=gh; $G pr merge 12 --squash bloquea sobre sync-back' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'G=gh; $G pr merge 12 --squash').decision | Should Be 'block'
    }

    It 'R2-3: palabra-comando indeterminada ($G) y PR sin resolver bloquea por "no resuelto" (fail-closed)' {
        Mock Resolve-PrForGate { $null }
        $r = Test-PrMergeGate -Command '$G pr merge 12 --squash'
        $r.decision | Should Be 'block'
        $r.rules[0] | Should Be 'unresolved'
    }

    It 'R2-3: backtick con gh pr merge dentro de comillas dobles en bash es una sustitucion real: bloquea si no resuelve' {
        Mock Resolve-PrForGate { $null }
        $c = 'old="Mergear con: `gh pr merge 12 --merge` (texto)"'
        (Test-PrMergeGate -Command $c).decision | Should Be 'block'
    }

    It 'R2-3: el mismo texto en la herramienta PowerShell (el backtick es escape, no sustitucion) no bloquea' {
        Mock Resolve-PrForGate { $null }
        $c = 'old="Mergear con: `gh pr merge 12 --merge` (texto)"'
        Test-PrMergeGate -Command $c -PowerShell | Should Be $null
    }

    It 'G25b: deadline global agotado entre dos merges encadenados bloquea; cada target se resuelve una vez' {
        Mock Resolve-PrForGate { Start-Sleep -Milliseconds 150; $prStandard }
        $r = Test-PrMergeGate -Command 'gh pr merge 1 --merge && gh pr merge 2 --merge' -DeadlineMs 100
        $r.decision | Should Be 'block'
        $r.reason | Should Match 'no se pudo resolver el PR'
        Assert-MockCalled Resolve-PrForGate -Times 1 -Scope It
    }

    It 'G25b: el timeout de cada llamada a gh es min(8000, tiempo restante)' {
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 1 --merge' -DeadlineMs 3000 | Should Be $null
        Assert-MockCalled Resolve-PrForGate -ParameterFilter { $TimeoutMs -le 3000 -and $TimeoutMs -gt 0 } -Scope It
        Test-PrMergeGate -Command 'gh pr merge 2 --merge' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -ParameterFilter { $TimeoutMs -le 8000 -and $TimeoutMs -gt 3000 } -Scope It
    }

    It 'G25b: el mismo target en dos segmentos se resuelve una sola vez' {
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 5 --merge && gh pr merge 5 --squash' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 1 -Scope It
    }
}

Describe 'Test-PrMergeGate - texto citado y heredocs (condicion 2: G32, G33, G33b)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
        Mock Resolve-PrForGate { $null }
    }

    It 'G32: linea de prosa de un heredoc de commit que menciona gh pr merge no bloquea por "no resuelto"' {
        $c = "git commit -F - <<'EOF'`nfix: nota`n`nSe uso gh pr merge 12 --squash para el cierre`nEOF"
        Test-PrMergeGate -Command $c | Should Be $null
    }

    It 'G33: mensaje de commit con $(cat <<EOF) que menciona gh pr merge no bloquea por "no resuelto"' {
        $c = "git commit -m `"`$(cat <<'EOF'`ngh pr merge 12 --squash`nEOF`n)`""
        Test-PrMergeGate -Command $c | Should Be $null
    }

    It 'G33: echo con texto citado no bloquea' {
        Test-PrMergeGate -Command 'echo "gh pr merge 12 --squash"' | Should Be $null
    }

    It 'R2-2: una linea de heredoc (cat) que empieza literalmente por gh pr merge ya no es residuo: el cuerpo del heredoc es texto' {
        $c = "cat <<'EOF'`ngh pr merge 12 --squash`nEOF"
        Test-PrMergeGate -Command $c | Should Be $null
    }

    It 'R2-2: el cuerpo de un heredoc entregado a bash si es codigo y se evalua (fail-closed)' {
        $c = "bash <<'EOF'`ngh pr merge 12 --squash`nEOF"
        (Test-PrMergeGate -Command $c).decision | Should Be 'block'
    }

    It 'R2-3: bash -c con un merge real que no se resuelve bloquea por no resuelto (lanzador conocido)' {
        $c = 'bash -c "gh pr merge 12 --squash"'
        $r = Test-PrMergeGate -Command $c
        $r.decision | Should Be 'block'
        $r.rules[0] | Should Be 'unresolved'
    }

    It 'G33b: bash -c con un merge real y PR critico resuelto si se evalua' {
        Mock Resolve-PrForGate { $prSyncBack }
        (Test-PrMergeGate -Command 'bash -c "gh pr merge 12 --squash"').decision | Should Be 'block'
    }
}

Describe 'Test-PrMergeGate - variantes de invocacion desde PowerShell (condicion 5)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
        Mock Resolve-PrForGate { $prSyncBack }
    }

    It 'operador de llamada: & gh pr merge' {
        (Test-PrMergeGate -Command '& gh pr merge 12 --squash').decision | Should Be 'block'
    }

    It 'operador de llamada con nombre citado: & "gh" pr merge' {
        (Test-PrMergeGate -Command '& "gh" pr merge 12 --squash').decision | Should Be 'block'
    }

    It 'precedido de una asignacion $env: con punto y coma' {
        (Test-PrMergeGate -Command '$env:FOO=''1''; gh pr merge 12 --squash').decision | Should Be 'block'
    }

    It 'con pipeline a continuacion' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash | Out-Null').decision | Should Be 'block'
    }

    It 'en varias lineas' {
        (Test-PrMergeGate -Command "Write-Output hola`ngh pr merge 12 --squash").decision | Should Be 'block'
    }

    It 'PowerShell: & gh pr merge --merge permite sobre sync-back' {
        Test-PrMergeGate -Command '& gh pr merge 12 --merge' | Should Be $null
    }
}

Describe 'Test-PrMergeGate - log INFO por cada gh pr merge evaluado (G29)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        $script:gateTestLog = Join-Path (New-GateTempDir) 'pr-merge-gate.log'
        Mock Get-GateLogPath { $script:gateTestLog }
        Mock Write-GateBypassLog { }
    }

    It 'G29: merge permitido deja una linea INFO con PR, kind y decision' {
        Mock Resolve-PrForGate { $prSyncBack }
        Test-PrMergeGate -Command 'gh pr merge 12 --merge' | Should Be $null
        $log = Get-Content $script:gateTestLog -Raw
        $log | Should Match 'INFO'
        $log | Should Match 'pr=12'
        $log | Should Match 'kind=sync-back'
        $log | Should Match 'decision=allow'
    }

    It 'G29: merge bloqueado deja una linea INFO con decision=block' {
        Mock Resolve-PrForGate { $prPromote }
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash').decision | Should Be 'block'
        $log = Get-Content $script:gateTestLog -Raw
        $log | Should Match 'kind=release-promote'
        $log | Should Match 'decision=block'
    }

    It 'G29: merge de PR standard tambien se registra' {
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 12 --squash' | Should Be $null
        (Get-Content $script:gateTestLog -Raw) | Should Match 'kind=standard'
    }
}

Describe 'Invoke-PrMergeGateEntry - fail-closed, fail-open y formato de salida (G19, G24)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        $script:gateTestLog = Join-Path (New-GateTempDir) 'pr-merge-gate.log'
        Mock Get-GateLogPath { $script:gateTestLog }
        Mock Write-GateBypassLog { }
        Mock Write-GateEventLog { }
    }

    It 'G19: stdin que no es JSON sale con Exit 0 y deja una linea FAIL-OPEN en el log' {
        $r = Invoke-PrMergeGateEntry -RawJson 'esto no es json {'
        $r.Exit | Should Be 0
        (Get-Content $script:gateTestLog -Raw) | Should Match 'FAIL-OPEN'
    }

    It 'G19: stdin vacio sale con Exit 0' {
        (Invoke-PrMergeGateEntry -RawJson '').Exit | Should Be 0
    }

    It 'JSON sin comando sale con Exit 0' {
        (Invoke-PrMergeGateEntry -RawJson '{"tool_name":"Bash","tool_input":{}}').Exit | Should Be 0
    }

    It 'comando permitido sale con Exit 0 y sin salida' {
        Mock Resolve-PrForGate { $prSyncBack }
        $r = Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'gh pr merge 12 --merge')
        $r.Exit | Should Be 0
        $r.Stdout | Should Be ''
        $r.Stderr | Should Be ''
    }

    It 'bloqueo: Exit 2, JSON decision block por stdout y el mismo motivo por stderr' {
        Mock Resolve-PrForGate { $prSyncBack }
        $r = Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'gh pr merge 12 --squash')
        $r.Exit | Should Be 2
        $o = $r.Stdout | ConvertFrom-Json
        $o.decision | Should Be 'block'
        $r.Stderr | Should Match 'pr-merge-gate'
        $r.Stderr | Should Match 'Siguiente paso'
        $r.Stderr | Should Match 'merge-gate.md'
        $r.Stderr.Trim() | Should Be $o.reason.Trim()
    }

    It 'G24: Resolve-PrForGate lanza una excepcion: Exit 2, nunca 1, con motivo por stdout y stderr' {
        Mock Resolve-PrForGate { throw 'fallo simulado' }
        $r = Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'gh pr merge 12 --squash')
        $r.Exit | Should Be 2
        $r.Stdout | Should Match 'block'
        $r.Stderr | Should Not BeNullOrEmpty
    }

    It 'librerias ausentes ($script:LibError): gh + merge bloquea con "libreria faltante"' {
        $script:LibError = 'no se encontro shell-quoting.ps1'
        try {
            $r = Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'gh pr merge 1 --squash')
            $r.Exit | Should Be 2
            $r.Stderr | Should Match 'libreria faltante'
            (Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'git status')).Exit | Should Be 0
        } finally {
            $script:LibError = $null
        }
    }

    It 'decision 3a: cada bloqueo se registra como gate-block en el log de proceso' {
        Mock Resolve-PrForGate { $prSyncBack }
        Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'gh pr merge 12 --squash' -SessionId 'sess-77') | Out-Null
        Assert-MockCalled Write-GateEventLog -Times 1 -ParameterFilter { ($Tipo -eq 'gate-block') -and ($Afectado -eq 'PR #12') -and ($SessionId -eq 'sess-77') } -Scope It
    }

    It 'decision 3a: un comando permitido no registra gate-block' {
        Mock Resolve-PrForGate { $prSyncBack }
        Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'gh pr merge 12 --merge') | Out-Null
        Assert-MockCalled Write-GateEventLog -Times 0 -Scope It
    }

    It 'el session_id de stdin llega al registro de bypass' {
        $env:AURA_GATE_BYPASS = 'motivo largo valido'
        try {
            Mock Resolve-PrForGate { $prSyncBack }
            Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'gh pr merge 12 --squash' -SessionId 'sess-42') | Out-Null
            Assert-MockCalled Write-GateBypassLog -Times 1 -ParameterFilter { $SessionId -eq 'sess-42' } -Scope It
        } finally {
            Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        }
    }

    It 'sin session_id en stdin el registro usa unknown' {
        $env:AURA_GATE_BYPASS = 'motivo largo valido'
        try {
            Mock Resolve-PrForGate { $prSyncBack }
            Invoke-PrMergeGateEntry -RawJson '{"tool_name":"Bash","tool_input":{"command":"gh pr merge 12 --squash"}}' | Out-Null
            Assert-MockCalled Write-GateBypassLog -Times 1 -ParameterFilter { $SessionId -eq 'unknown' } -Scope It
        } finally {
            Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Invoke-PrMergeGateEntry - error interno sin relacion con gh/merge (G24)' {

    BeforeEach {
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
    }

    It 'G24: excepcion con un comando que no es gh/merge no bloquea (Exit 0)' {
        Mock Test-PrMergeGate { throw 'fallo simulado' }
        (Invoke-PrMergeGateEntry -RawJson (New-HookJson -Command 'git status')).Exit | Should Be 0
    }
}

Describe 'pr-merge-gate.ps1 como proceso real (G20, G30)' {

    It 'G20: bloqueo real por pwsh -File: exit 2, JSON por stdout y motivo por stderr' {
        $work = New-GateTempDir
        $hook = Join-Path $script:HookDir 'pr-merge-gate.ps1'
        $json = New-HookJson -Command 'gh api -X PUT repos/o/r/pulls/12/merge -f merge_method=squash'
        $r = Invoke-HookProcess -HookFile $hook -Json $json -WorkDir $work
        $r.Exit | Should Be 2
        ($r.Stdout | ConvertFrom-Json).decision | Should Be 'block'
        $r.Stderr | Should Match 'pr-merge-gate'
        Remove-Item -Recurse -Force $work
    }

    It 'G20: un comando sin relacion sale con exit 0 y sin salida' {
        $work = New-GateTempDir
        $hook = Join-Path $script:HookDir 'pr-merge-gate.ps1'
        $r = Invoke-HookProcess -HookFile $hook -Json (New-HookJson -Command 'git status') -WorkDir $work
        $r.Exit | Should Be 0
        $r.Stdout.Trim() | Should Be ''
        Remove-Item -Recurse -Force $work
    }

    It 'G20: stdin que no es JSON sale con exit 0 (fail-open)' {
        $work = New-GateTempDir
        $hook = Join-Path $script:HookDir 'pr-merge-gate.ps1'
        $r = Invoke-HookProcess -HookFile $hook -Json 'no json' -WorkDir $work
        $r.Exit | Should Be 0
        Remove-Item -Recurse -Force $work
    }

    It 'G30: sin shell-quoting.ps1 ni gh-pr-parse.ps1, gh pr merge sale con exit 2 y git status con exit 0' {
        $iso = New-GateTempDir
        Copy-Item (Join-Path $script:HookDir 'pr-merge-gate.ps1') $iso
        $hook = Join-Path $iso 'pr-merge-gate.ps1'
        $r1 = Invoke-HookProcess -HookFile $hook -Json (New-HookJson -Command 'gh pr merge 1 --squash') -WorkDir $iso
        $r1.Exit | Should Be 2
        $r1.Stderr | Should Match 'libreria faltante'
        $r2 = Invoke-HookProcess -HookFile $hook -Json (New-HookJson -Command 'git status') -WorkDir $iso
        $r2.Exit | Should Be 0
        Remove-Item -Recurse -Force $iso
    }
}

Describe 'Registro y archivos (condicion 5, decision 2)' {

    It 'pr-merge-gate.ps1 esta registrado en .claude/settings.json para Bash y PowerShell con timeout 15' {
        $s = Get-Content (Join-Path $script:RepoRoot '.claude\settings.json') -Raw | ConvertFrom-Json
        foreach ($m in @('Bash', 'PowerShell')) {
            $entry = @($s.hooks.PreToolUse | Where-Object { $_.matcher -eq $m })[0]
            $h = @($entry.hooks | Where-Object { $_.command -match 'pr-merge-gate\.ps1' })
            $h.Count | Should Be 1
            $h[0].timeout | Should Be 15
        }
    }

    It 'pr-merge-gate.ps1 esta registrado en integrations/claude-code/settings.json para Bash y PowerShell con timeout 15' {
        $s = Get-Content (Join-Path $script:RepoRoot 'integrations\claude-code\settings.json') -Raw | ConvertFrom-Json
        foreach ($m in @('Bash', 'PowerShell')) {
            $entry = @($s.hooks.PreToolUse | Where-Object { $_.matcher -eq $m })[0]
            $h = @($entry.hooks | Where-Object { $_.command -match 'pr-merge-gate\.ps1' })
            $h.Count | Should Be 1
            $h[0].timeout | Should Be 15
        }
    }

    It 'apply-update.sh registra pr-merge-gate.ps1 en los consumidores con timeout 15' {
        $t = Get-Content (Join-Path $script:RepoRoot 'skills\harness-update\scripts\apply-update.sh') -Raw
        $t | Should Match 'sync_pretooluse_hook "pr-merge-gate.ps1" 15'
    }

    It 'los archivos nuevos son solo ASCII' {
        foreach ($f in @('pr-merge-gate.ps1', 'gh-pr-parse.ps1', 'pr-merge-gate.Tests.ps1')) {
            $bytes = [System.IO.File]::ReadAllBytes((Join-Path $script:HookDir $f))
            $nonAscii = @($bytes | Where-Object { $_ -gt 127 }).Count
            $nonAscii | Should Be 0
        }
    }
}

Describe 'R2-1 -R/--repo con host o URL (CRITICO 1: el gate no se saltea)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
        Mock Resolve-PrForGate { $prPromote }
    }

    It 'R2-1: -R github.com/owner/repo (host) sobre release-promote con --squash bloquea' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash -R github.com/diegosvart/aura-agent-kit').decision | Should Be 'block'
    }

    It 'R2-1: --repo con URL https completa bloquea' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash --repo https://github.com/diegosvart/aura-agent-kit').decision | Should Be 'block'
    }

    It 'R2-1: URL con sufijo .git y barra final bloquea' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash --repo https://github.com/diegosvart/aura-agent-kit.git/').decision | Should Be 'block'
    }

    It 'R2-1: sin distinguir mayusculas bloquea' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash -R GitHub.com/DiegoSvart/Aura-Agent-Kit').decision | Should Be 'block'
    }

    It 'R2-1: forma ssh git@github.com:owner/repo.git bloquea' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash -R git@github.com:diegosvart/aura-agent-kit.git').decision | Should Be 'block'
    }

    It 'R2-1: -R=valor y -Rvalor (corto pegado) con host bloquean' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash -R=github.com/diegosvart/aura-agent-kit').decision | Should Be 'block'
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash -Rgithub.com/diegosvart/aura-agent-kit').decision | Should Be 'block'
    }

    It 'R2-1: -R con una variable o sustitucion no se puede comparar con el origin: el gate aplica (fail-closed)' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash -R $REPO').decision | Should Be 'block'
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash --repo "$(cat repo.txt)"').decision | Should Be 'block'
    }

    It 'R2-1: slug simple igual al origin sigue bloqueando' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --squash --repo diegosvart/aura-agent-kit').decision | Should Be 'block'
    }

    It 'R2-1: otro repo con host o URL queda fuera de alcance' {
        Test-PrMergeGate -Command 'gh pr merge 12 --squash -R github.com/otro/repo' | Should Be $null
        Test-PrMergeGate -Command 'gh pr merge 12 --squash --repo https://github.com/otro/repo.git' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'R2-1: al resolver el PR se le pasa el slug normalizado owner/repo' {
        Test-PrMergeGate -Command 'gh pr merge 12 --merge -R https://github.com/diegosvart/aura-agent-kit.git' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -ParameterFilter { $RepoSlug -ceq 'diegosvart/aura-agent-kit' } -Scope It
    }

    It 'R2-1: ConvertTo-GateRepoSlug normaliza esquema, host, usuario y .git' {
        ConvertTo-GateRepoSlug -Value 'https://github.com/O/R.git' | Should Be 'o/r'
        ConvertTo-GateRepoSlug -Value 'github.com/o/r' | Should Be 'o/r'
        ConvertTo-GateRepoSlug -Value 'git@github.com:o/r.git' | Should Be 'o/r'
        ConvertTo-GateRepoSlug -Value 'o/r' | Should Be 'o/r'
        ConvertTo-GateRepoSlug -Value 'ssh://git@ghe.example.com/o/r' | Should Be 'o/r'
    }
}

Describe 'R2-2 comandos de texto no se evaluan (IMPORTANTE 2: falsos positivos del flujo de release)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
        Mock Resolve-PrForGate { $prPromote }
    }

    $textCases = @(
        'rg "gh pr merge"',
        'grep -rn "gh pr merge"',
        'grep -rn "gh pr merge" agents/github.md',
        'git log --oneline --grep="gh pr merge"',
        'git grep -n "gh pr merge"',
        'Select-String -Path *.md -Pattern "gh pr merge"',
        'gh search code "gh pr merge"',
        'echo "gh pr merge 12 --squash"',
        'Write-Output "gh pr merge 12 --squash"'
    )
    foreach ($case in $textCases) {
        It "R2-2: no evalua '$case'" -TestCases @(@{ case = $case }) {
            param($case)
            Test-PrMergeGate -Command $case | Should Be $null
            Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
        }
    }

    It 'R2-2: linea de prosa de un heredoc con "Paso 3: gh pr merge 241 --merge, luego verify" no se evalua' {
        $c = "cat <<'EOF'`nPaso 3: gh pr merge 241 --merge, luego verify`nEOF"
        Test-PrMergeGate -Command $c | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'R2-2: gh pr edit --body con heredoc que menciona gh pr merge (incluso al inicio de linea) no se evalua' {
        $c = "gh pr edit 241 --body `"`$(cat <<'EOF'`nnotas`ngh pr merge 241 --merge`nPaso 3: gh pr merge 241 --merge, luego verify`nEOF`n)`""
        Test-PrMergeGate -Command $c | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'R2-2: gh pr edit/view (subcomando determinado que no es merge) no se evalua aunque el texto lo mencione' {
        Test-PrMergeGate -Command 'gh pr edit 12 --title "doc: gh pr merge 12 --squash"' | Should Be $null
        Test-PrMergeGate -Command 'gh pr view 12 --json state -q ".state" # gh pr merge' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'R2-2: here-string literal de PowerShell con una linea gh pr merge no se evalua' {
        $c = "`$body = @'`nlinea`ngh pr merge 12 --squash`n'@`nWrite-Output `$body"
        Test-PrMergeGate -Command $c -PowerShell | Should Be $null
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'R2-2: una sustitucion ejecutable dentro de un comando de texto SI se evalua (git commit -m con $(gh pr merge ...))' {
        $c = 'git commit -m "$(gh pr merge 12 --squash)"'
        (Test-PrMergeGate -Command $c).decision | Should Be 'block'
        Assert-MockCalled Resolve-PrForGate -Times 1 -Scope It
    }

    It 'R2-2: sustitucion con backticks dentro de echo en bash se evalua' {
        (Test-PrMergeGate -Command 'echo `gh pr merge 12 --squash`').decision | Should Be 'block'
    }

    It 'R2-2: gh pr merge real tras un comando de texto en el mismo comando compuesto se evalua' {
        (Test-PrMergeGate -Command 'rg "x" docs && gh pr merge 12 --squash').decision | Should Be 'block'
    }

    It 'R2-2: asignacion PowerShell de una cadena con el texto no se evalua, pero $r = gh pr merge si' {
        Test-PrMergeGate -Command '$msg = "gh pr merge 12 --squash"' -PowerShell | Should Be $null
        (Test-PrMergeGate -Command '$r = gh pr merge 12 --squash' -PowerShell).decision | Should Be 'block'
    }
}

Describe 'R2-3 lanzadores e indeterminados son fail-closed (IMPORTANTE 3: evasiones por palabra-comando)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
        Mock Resolve-PrForGate { $null }
    }

    $launcherCases = @(
        'echo 241 | xargs -I{} gh pr merge {} --squash',
        'N=241 bash -c ''gh pr merge $N --squash''',
        'nohup gh pr merge "$(cat n)" --squash',
        '$G pr merge 12 --squash',
        'timeout 30 gh pr merge 12 --squash',
        'sh -c "gh pr merge 12 --squash"',
        'pwsh -c "gh pr merge 12 --squash"',
        'sudo gh pr merge 12 --squash',
        'env X=1 gh pr merge 12 --squash',
        '& gh pr merge 12 --squash',
        'eval "gh pr merge 12 --squash"',
        'for n in 1 2; do gh pr merge $n --squash; done',
        'if ($true) { gh pr merge 12 --squash }',
        '1,2 | ForEach-Object { gh pr merge $_ --squash }'
    )
    foreach ($case in $launcherCases) {
        It "R2-3: PR sin resolver bloquea '$case'" -TestCases @(@{ case = $case }) {
            param($case)
            $r = Test-PrMergeGate -Command $case
            $r.decision | Should Be 'block'
        }
    }

    It 'R2-3: un target con expansion ($N, $(...), {}) no llama a gh y bloquea por no resuelto' {
        Mock Resolve-PrForGate { $prStandard }
        (Test-PrMergeGate -Command 'N=241 bash -c ''gh pr merge $N --squash''').rules[0] | Should Be 'unresolved'
        (Test-PrMergeGate -Command 'nohup gh pr merge "$(cat n)" --squash').rules[0] | Should Be 'unresolved'
        (Test-PrMergeGate -Command 'echo 241 | xargs -I{} gh pr merge {} --squash').rules[0] | Should Be 'unresolved'
        Assert-MockCalled Resolve-PrForGate -Times 0 -Scope It
    }

    It 'R2-3: con el PR resuelto, un lanzador aplica las reglas (xargs con numero literal sobre release-promote)' {
        Mock Resolve-PrForGate { $prPromote }
        $r = Test-PrMergeGate -Command 'echo x | xargs gh pr merge 12 --squash'
        $r.decision | Should Be 'block'
        $r.rules[0] | Should Be 'R1'
    }

    It 'R2-3: el motivo del bloqueo por no resuelto sugiere usar el numero literal del PR' {
        (Test-PrMergeGate -Command 'N=241 bash -c ''gh pr merge $N --squash''').reason | Should Match 'numero'
    }

    It 'R2-3: gh con subcomando indeterminado por expansion (gh pr $C) bloquea' {
        (Test-PrMergeGate -Command 'C=merge; gh pr $C 12 --squash').decision | Should Be 'block'
    }

    It 'R2-3: "gh" entre comillas y ruta absoluta siguen siendo gh' {
        (Test-PrMergeGate -Command '"gh" pr merge 12 --squash').decision | Should Be 'block'
        (Test-PrMergeGate -Command '/usr/bin/gh pr merge 12 --squash').decision | Should Be 'block'
    }
}

Describe 'R2-6 flags con valor y booleanos con = (MENOR 6)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
        Mock Resolve-PrForGate { $prSyncBack }
    }

    It 'R2-6: -A con valor antes del target no consume el target ni el metodo' {
        Get-MergeTarget -Segment 'gh pr merge -A a@b.c 12 --merge' | Should Be '12'
        Get-MergeTarget -Segment 'gh pr merge --author-email a@b.c 12 --merge' | Should Be '12'
        Test-PrMergeGate -Command 'gh pr merge -A a@b.c 12 --merge' | Should Be $null
        Assert-MockCalled Resolve-PrForGate -ParameterFilter { $Target -ceq '12' } -Scope It
    }

    It 'R2-6: --author-email con valor y --squash sobre sync-back bloquea por R1, no por no resuelto' {
        $r = Test-PrMergeGate -Command 'gh pr merge --author-email a@b.c 12 --squash'
        $r.rules[0] | Should Be 'R1'
    }

    It 'R2-6: --merge=false -s=true es squash: bloquea' {
        (Test-PrMergeGate -Command 'gh pr merge 12 --merge=false -s=true').rules[0] | Should Be 'R1'
    }

    It 'R2-6: --merge=true y --squash=false --merge permiten' {
        Test-PrMergeGate -Command 'gh pr merge 12 --merge=true' | Should Be $null
        Test-PrMergeGate -Command 'gh pr merge 12 --squash=false --merge' | Should Be $null
    }

    It 'R2-6: --admin=false no dispara R4 y --admin=true si' {
        Mock Resolve-PrForGate { $prStandard }
        Test-PrMergeGate -Command 'gh pr merge 12 --merge --admin=false' | Should Be $null
        (Test-PrMergeGate -Command 'gh pr merge 12 --merge --admin=true').rules[0] | Should Be 'R4'
    }

    It 'R2-6: -m=false y -r=true: rebase' {
        (Test-PrMergeGate -Command 'gh pr merge 12 -m=false -r=true').rules[0] | Should Be 'R1'
    }
}

Describe 'R2-7 deadline del gate (MENOR 7)' {

    It 'R2-7: el deadline global por defecto es 10000 ms (deja margen al arranque de pwsh dentro del timeout de 15 s)' {
        $script:GateDeadlineMs | Should Be 10000
        $param = (Get-Command Test-PrMergeGate).ScriptBlock.Ast.Body.ParamBlock.Parameters |
            Where-Object { $_.Name.VariablePath.UserPath -eq 'DeadlineMs' }
        $param.DefaultValue.Extent.Text | Should Be '$script:GateDeadlineMs'
    }
}

Describe 'R2-4 R0 por REST con endpoint construido por expansion (MENOR 4: se bloquea)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
        Mock Resolve-PrForGate { $prStandard }
    }

    It 'R2-4: EP=repos/o/r/pulls/241/merge; gh api -X PUT "$EP" bloquea (R0)' {
        $r = Test-PrMergeGate -Command 'EP=repos/o/r/pulls/241/merge; gh api -X PUT "$EP"'
        $r.decision | Should Be 'block'
        $r.rules[0] | Should Be 'R0'
    }

    It 'R2-4: gh api -X PUT $EP y --method=PUT $EP bloquean' {
        (Test-PrMergeGate -Command 'gh api -X PUT $EP').rules[0] | Should Be 'R0'
        (Test-PrMergeGate -Command 'gh api --method=PUT "$EP"').rules[0] | Should Be 'R0'
    }

    It 'R2-4: POST implicito (-f) a un endpoint que termina en expansion bloquea' {
        (Test-PrMergeGate -Command 'gh api "$EP" -f merge_method=squash').rules[0] | Should Be 'R0'
    }

    It 'R2-4: GET con endpoint en variable no se toca' {
        Test-PrMergeGate -Command 'gh api $EP' | Should Be $null
        Test-PrMergeGate -Command 'gh api -X GET "$EP"' | Should Be $null
    }

    It 'R2-4: endpoint con expansion cuyo final es un literal distinto de merge/merges no se toca (comments, labels)' {
        Test-PrMergeGate -Command 'gh api repos/o/r/issues/$N/comments -f body=x' | Should Be $null
        Test-PrMergeGate -Command 'gh api -X PUT repos/$R/issues/$N/labels' | Should Be $null
    }
}

Describe 'R2-5 alias de gh (MENOR 5: se bloquea la creacion; el alias ya existente es residuo)' {

    BeforeEach {
        Remove-Item Env:\AURA_GATE_BYPASS -ErrorAction SilentlyContinue
        Mock Get-OriginRepoSlug { 'diegosvart/aura-agent-kit' }
        Mock Get-GateLogPath { Join-Path ([System.IO.Path]::GetTempPath()) 'aura-gate-test-noise.log' }
        Mock Write-GateBypassLog { }
        Mock Resolve-PrForGate { $prStandard }
    }

    It "R2-5: gh alias set m 'pr merge' bloquea (R0)" {
        $r = Test-PrMergeGate -Command "gh alias set m 'pr merge'"
        $r.decision | Should Be 'block'
        $r.rules[0] | Should Be 'R0'
    }

    It 'R2-5: gh alias set con --shell y merge, o con expansion, bloquea' {
        (Test-PrMergeGate -Command 'gh alias set --shell m "gh pr merge $1 --squash"').rules[0] | Should Be 'R0'
        (Test-PrMergeGate -Command 'gh alias set m "$CMD"').rules[0] | Should Be 'R0'
    }

    It 'R2-5: gh alias import (archivo no inspeccionable) bloquea' {
        (Test-PrMergeGate -Command 'gh alias import aliases.yml').rules[0] | Should Be 'R0'
    }

    It 'R2-5: gh alias list y un alias que no menciona merge no se tocan' {
        Test-PrMergeGate -Command 'gh alias list' | Should Be $null
        Test-PrMergeGate -Command "gh alias set co 'pr checkout'" | Should Be $null
    }
}

Describe 'R2-9 apply-update.sh: sync_pretooluse_hook se ejecuta de verdad (MENOR 9)' {

    It 'R2-9: registra pr-merge-gate.ps1 con timeout 15 en Bash y PowerShell de un settings.json de consumidor' {
        $dir = New-GateTempDir
        $hooks = Join-Path $dir '.claude\hooks'
        New-Item -ItemType Directory -Path $hooks -Force | Out-Null
        Set-Content -Path (Join-Path $hooks 'pr-merge-gate.ps1') -Value '# stub' -Encoding ASCII
        Set-Content -Path (Join-Path $dir '.claude\settings.json') -Value '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"pwsh -File x.ps1","timeout":5}]}]}}' -Encoding ASCII
        $script = (Join-Path $script:RepoRoot 'skills\harness-update\scripts\apply-update.sh') -replace '\\', '/'
        $dirSh = $dir -replace '\\', '/'
        $driver = Join-Path $dir 'driver.sh'
        $body = "set -u`nfn=`$(sed -n '/^sync_pretooluse_hook() {/,/^}/p' '$script')`neval `"`$fn`"`ncd '$dirSh'`nsync_pretooluse_hook pr-merge-gate.ps1 15`necho RESULT=`$HOOK_SYNC_RESULT`n"
        [System.IO.File]::WriteAllText($driver, $body.Replace("`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
        $bash = 'bash'
        $found = @(Get-Command bash -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch 'Windows' })
        if ($found.Count -gt 0) { $bash = $found[0].Source }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $bash
        $psi.Arguments = '"' + ($driver -replace '\\', '/') + '"'
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        $finished = $p.WaitForExit(60000)
        if (-not $finished) { try { $p.Kill() } catch { } }
        $finished | Should Be $true
        $p.ExitCode | Should Be 0
        $outTask.Result | Should Match 'RESULT=.*PowerShell'
        $s = Get-Content (Join-Path $dir '.claude\settings.json') -Raw | ConvertFrom-Json
        foreach ($m in @('Bash', 'PowerShell')) {
            $entry = @($s.hooks.PreToolUse | Where-Object { $_.matcher -eq $m })
            $entry.Count | Should Be 1
            $h = @($entry[0].hooks | Where-Object { $_.command -match 'pr-merge-gate\.ps1' })
            $h.Count | Should Be 1
            $h[0].timeout | Should Be 15
        }
        @($s.hooks.PreToolUse | Where-Object { $_.matcher -eq 'Bash' })[0].hooks.Count | Should Be 2
    }
}
