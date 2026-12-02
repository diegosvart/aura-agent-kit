# pr-merge-gate.ps1 -- PreToolUse hook (Issue #394, parte 1 del Epic #392)
#
# Gate del METODO DE MERGE de los PRs de release. Intercepta comandos Bash y PowerShell y
# bloquea, antes de ejecutarse:
#   R0  vias alternativas de merge: 'gh api' no-GET hacia pulls/N/merge o merges, y GraphQL con
#       mergePullRequest/enablePullRequestAutoMerge (o con la consulta fuera del comando).
#   R1  'gh pr merge' de un PR release-promote (main <- develop) o sync-back sin exactamente
#       --merge/-m (squash o rebase rompen la ancestria del tag en develop).
#   R4  'gh pr merge --admin' (cualquier PR).
#   --auto en PRs 'standard' (el gate no ve los commits posteriores al encolar).
# Bypass nivel 2: AURA_GATE_BYPASS=<motivo de >= 10 caracteres> en el ENTORNO del proceso (se
# exporta antes de iniciar Claude Code). Saltea R1, R4 y --auto, NO R0, y queda registrado en
# .agent/memory/observability/process-errors.jsonl. Escrito dentro del comando se ignora.
# Reglas, tabla de cobertura y residuos: .claude/rules/merge-gate.md. Decision: ADR-012.
#
# Fail-closed donde importa: con exit 1 (excepcion no capturada) o timeout del hook el cliente
# deja correr el comando, asi que todo el procesamiento va en try/catch y un error bloquea con
# exit 2 (motivo por stdout y stderr). Fail-open solo para stdin que no es JSON.
#
# Estructura: funciones testeables + Invoke-PrMergeGateEntry (devuelve @{Exit;Stdout;Stderr}) +
# un punto de entrada final que corre solo al invocar el script directamente.
# Solo ASCII (compatibilidad Windows PowerShell).

# Las librerias se cargan dentro de try/catch: un consumidor con hooks copiados antes puede no
# tenerlas, y un dot-source fallido fuera del try terminaria con exit 1 y el comando correria.
$script:LibError = $null
try {
    . (Join-Path $PSScriptRoot 'shell-quoting.ps1')
    . (Join-Path $PSScriptRoot 'gh-pr-parse.ps1')
} catch {
    $script:LibError = $_.Exception.Message
}

$script:GateMinBypassLength = 10
$script:GateGhTimeoutMs = 8000

function Get-GateLogPath {
    return (Join-Path $PSScriptRoot 'pr-merge-gate.log')
}

function Write-GateLog {
    param([string]$Message)
    try {
        $timestamp = [DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')
        Add-Content -Path (Get-GateLogPath) -Value "[$timestamp] $Message" -ErrorAction SilentlyContinue
    } catch {
        # Si ni el log funciona, no hay nada mas que hacer: no debe cambiar la decision del gate.
    }
}

function Get-GateEventLogPath {
    try {
        $top = (git rev-parse --show-toplevel 2>$null)
        if ($LASTEXITCODE -ne 0 -or -not $top) { return $null }
        return (Join-Path ([string]$top) '.agent/memory/observability/process-errors.jsonl')
    } catch {
        return $null
    }
}

# Escribe una linea con el esquema exacto de log-process-error.sh (logged_at, session_id, tipo,
# descripcion, afectado, corregido), UTF-8 SIN BOM: con BOM check-process-errors.sh descarta la
# primera linea en silencio.
function Write-GateEventLog {
    param(
        [string]$Path,
        [string]$Tipo,
        [string]$Afectado,
        [string]$Descripcion,
        [string]$SessionId = 'unknown',
        [bool]$Corregido = $false
    )
    try {
        if (-not $Path) { $Path = Get-GateEventLogPath }
        if (-not $Path) {
            Write-GateLog "WARN: sin ruta para process-errors.jsonl, no se registra $Tipo"
            return
        }
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $entry = [ordered]@{
            logged_at   = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
            session_id  = $SessionId
            tipo        = $Tipo
            descripcion = $Descripcion
            afectado    = $Afectado
            corregido   = $Corregido
        }
        $line = $entry | ConvertTo-Json -Compress
        [System.IO.File]::AppendAllText($Path, $line + "`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-GateLog "WARN: no se pudo registrar $Tipo ($($_.Exception.Message))"
    }
}

function Write-GateBypassLog {
    param(
        [string]$Path,
        [int]$Pr,
        [string[]]$Rules,
        [string]$Reason,
        [string]$SessionId = 'unknown'
    )
    $descripcion = 'regla saltada: ' + ($Rules -join ',') + '; motivo: ' + $Reason + '; nivel 2 (AURA_GATE_BYPASS en el entorno)'
    Write-GateEventLog -Path $Path -Tipo 'gate-bypass' -Afectado "PR #$Pr" -Descripcion $descripcion -SessionId $SessionId -Corregido $false
}

# Ejecuta gh con timeout duro (ProcessStartInfo + WaitForExit/Kill). Devuelve @{Ok; TimedOut; Output}.
function Invoke-GhWithTimeout {
    param([string[]]$GhArgs, [int]$TimeoutMs = 8000)
    $quoted = foreach ($a in $GhArgs) {
        if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'gh'
    $psi.Arguments = ($quoted -join ' ')
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $null = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch { }
            return @{ Ok = $false; TimedOut = $true; Output = '' }
        }
        $proc.WaitForExit()
        return @{ Ok = ($proc.ExitCode -eq 0); TimedOut = $false; Output = [string]$outTask.Result }
    } catch {
        return @{ Ok = $false; TimedOut = $false; Output = '' }
    } finally {
        if ($proc) { $proc.Dispose() }
    }
}

# Resuelve el PR a gatear. Devuelve el objeto de 'gh pr view --json ...' o $null si no se pudo.
function Resolve-PrForGate {
    param([string]$Target, [string]$RepoSlug, [int]$TimeoutMs = 8000)
    $ghArgs = @('pr', 'view')
    if ($Target) { $ghArgs += $Target }
    $ghArgs += @('--json', 'number,state,baseRefName,headRefName,headRefOid')
    if ($RepoSlug) { $ghArgs += @('--repo', $RepoSlug) }
    $r = Invoke-GhWithTimeout -GhArgs $ghArgs -TimeoutMs $TimeoutMs
    if (-not $r -or -not $r.Ok) { return $null }
    try {
        $pr = $r.Output | ConvertFrom-Json
    } catch {
        return $null
    }
    if (-not $pr -or -not $pr.number) { return $null }
    return $pr
}

# Pre-filtro barato. Se evalua sobre el texto sin comillas, backtick ni backslash (el shell los
# normaliza: g"h" y g\h son gh). Una expansion ($ o backtick) puede construir 'gh' ($G pr merge),
# asi que con expansion y merge|api|graphql NO se descarta aunque no aparezca la palabra gh.
function Test-GatePrefilter {
    param([string]$Command)
    if (-not $Command) { return $false }
    $flat = $Command -replace '["''`\\]', ''
    if ($flat -notmatch 'merge|api|graphql') { return $false }
    if ($flat -match '\bgh\b') { return $true }
    if ($Command.IndexOf([char]'$') -ge 0 -or $Command.IndexOf([char]'`') -ge 0) { return $true }
    return $false
}

function Find-GateWordSeq {
    param([string[]]$Tokens, [string[]]$Words)
    for ($s = 0; $s -le ($Tokens.Count - $Words.Count); $s++) {
        $ok = $true
        for ($k = 0; $k -lt $Words.Count; $k++) {
            if ($Tokens[$s + $k] -ine $Words[$k]) { $ok = $false; break }
        }
        if ($ok) { return $s }
    }
    return -1
}

# Si las palabras no estan en los tokens (ej. 'bash -c "gh pr merge ..."' es un solo token), se
# re-tokeniza el segmento sin comillas: el shell hijo las veria como palabras sueltas.
function Get-GateNormalizedSegment {
    param([string]$Segment, [string[]]$Words)
    $argv = @((Get-SegmentCommandInfo -Segment $Segment).Argv)
    if ((Find-GateWordSeq -Tokens $argv -Words $Words) -ge 0) { return $Segment }
    return ($Segment -replace '["''`\\]', '')
}

function Get-GateTokensAfter {
    param([string]$Segment, [string[]]$Words)
    $argv = @((Get-SegmentCommandInfo -Segment $Segment).Argv)
    $idx = Find-GateWordSeq -Tokens $argv -Words $Words
    if ($idx -lt 0) { return @() }
    $start = $idx + $Words.Count
    if ($start -ge $argv.Count) { return @() }
    return @($argv[$start..($argv.Count - 1)])
}

# Palabra-comando real del segmento: $null si no se puede determinar (expansion, comillas,
# '&' sin nombre). En PowerShell '& gh ...' y '& "gh" ...' se resuelven al nombre que sigue a '&'.
function Get-GateInvokedWord {
    param([string]$Segment)
    $info = Get-SegmentCommandInfo -Segment $Segment
    if ($info.CommandIndex -lt 0) { return $null }
    $i = $info.CommandIndex
    $word = $info.Tokens[$i]
    if ($word -ceq '&') {
        if (($i + 1) -ge $info.Tokens.Count) { return $null }
        $word = $info.Tokens[$i + 1]
    } elseif (-not $info.Command) {
        return $null
    }
    if ($word.IndexOfAny([char[]]@('$', '`')) -ge 0) { return $null }
    $leaf = ($word -replace '\\', '/').Split('/')[-1] -replace '\.exe$', ''
    return $leaf.ToLowerInvariant()
}

# Flags de 'gh pr merge' tras 'merge': devuelve @{ Methods; Admin; Auto }. Las formas cortas
# agrupadas (-ds, -dm) se expanden por letra; los cortos con valor (R, t, b, F) consumen el
# resto del grupo o el token siguiente. Todo es sensible a mayusculas (-r es rebase, -R es repo).
function Get-GateMergeFlags {
    param([string[]]$After)
    $valueFlags = @('repo', 'subject', 'body', 'body-file', 'match-head-commit')
    $valueShorts = @('R', 't', 'b', 'F')
    $methods = New-Object System.Collections.Generic.List[string]
    $admin = $false
    $auto = $false
    $i = 0
    while ($i -lt $After.Count) {
        $t = $After[$i]
        if ($t -cmatch '^--([A-Za-z][A-Za-z-]*)(=.*)?$') {
            $name = $Matches[1]
            $hasValue = [bool]$Matches[2]
            if (($name -cin $valueFlags) -and -not $hasValue) { $i += 2; continue }
            switch -CaseSensitive ($name) {
                'merge'  { $methods.Add('merge') }
                'squash' { $methods.Add('squash') }
                'rebase' { $methods.Add('rebase') }
                'admin'  { $admin = $true }
                'auto'   { $auto = $true }
            }
            $i++
            continue
        }
        if ($t -cmatch '^-([A-Za-z]+)$') {
            $letters = $Matches[1].ToCharArray()
            $skipNext = $false
            for ($p = 0; $p -lt $letters.Count; $p++) {
                $ch = [string]$letters[$p]
                if ($ch -cin $valueShorts) {
                    if ($p -eq ($letters.Count - 1)) { $skipNext = $true }
                    break
                }
                switch -CaseSensitive ($ch) {
                    'm' { $methods.Add('merge') }
                    's' { $methods.Add('squash') }
                    'r' { $methods.Add('rebase') }
                }
            }
            $i += $(if ($skipNext) { 2 } else { 1 })
            continue
        }
        $i++
    }
    return @{ Methods = $methods.ToArray(); Admin = $admin; Auto = $auto }
}

# R0: devuelve la causa (string) si el segmento es una via alternativa de merge, o $null.
function Get-GhApiBlockCause {
    param([string]$Segment)
    $norm = Get-GateNormalizedSegment -Segment $Segment -Words @('api')
    $after = @(Get-GateTokensAfter -Segment $norm -Words @('api'))
    if ($after.Count -eq 0) { return $null }

    $valueLongs = @('--header', '--jq', '--template', '--hostname', '--cache', '--preview')
    $valueShorts = @('-H', '-q', '-t', '-p')
    $method = $null
    $hasField = $false
    $hasInput = $false
    $endpoint = $null
    $queryFromFile = $false
    $i = 0
    while ($i -lt $after.Count) {
        $t = $after[$i]
        if ($t -match 'query=@') { $queryFromFile = $true }
        if ($t -ceq '-X' -or $t -ceq '--method') {
            if (($i + 1) -lt $after.Count) { $method = $after[$i + 1] }
            $i += 2; continue
        }
        if ($t -cmatch '^--method=(.*)$') { $method = $Matches[1]; $i++; continue }
        if ($t -cmatch '^-X=?(.+)$') { $method = $Matches[1]; $i++; continue }
        if ($t -ceq '--input') { $hasField = $true; $hasInput = $true; $i += 2; continue }
        if ($t -cmatch '^--input=') { $hasField = $true; $hasInput = $true; $i++; continue }
        if ($t -ceq '-f' -or $t -ceq '-F' -or $t -ceq '--field' -or $t -ceq '--raw-field') {
            $hasField = $true
            if (($i + 1) -lt $after.Count -and ($after[$i + 1] -match 'query=@')) { $queryFromFile = $true }
            $i += 2; continue
        }
        if ($t -cmatch '^(--field|--raw-field)=' -or $t -cmatch '^-[fF].+') { $hasField = $true; $i++; continue }
        if (($t -cin $valueShorts) -or ($t -cin $valueLongs)) { $i += 2; continue }
        if ($t.StartsWith('-')) { $i++; continue }
        if (-not $endpoint) { $endpoint = $t }
        $i++
    }
    if (-not $endpoint) { return $null }

    $effective = if ($method) { $method.ToUpperInvariant() } elseif ($hasField) { 'POST' } else { 'GET' }
    $ep = $endpoint -replace '^https?://[^/]+/', ''
    $ep = ($ep -replace '\?.*$', '').TrimStart('/')

    $isMergePath = ($ep -match '^repos/[^/]+/[^/]+/pulls/[^/]+/merge/?$') -or ($ep -match '^repos/[^/]+/[^/]+/merges/?$')
    if ($isMergePath -and $effective -ne 'GET') {
        return "'gh api' $effective hacia $ep es una via alternativa de merge"
    }
    if ($ep -ieq 'graphql') {
        if ($Segment -match 'mergePullRequest|enablePullRequestAutoMerge') {
            return "GraphQL con mergePullRequest/enablePullRequestAutoMerge es una via alternativa de merge"
        }
        if ($hasInput -or $queryFromFile) {
            return "GraphQL con la consulta fuera del comando (query=@archivo o --input) no es inspeccionable"
        }
    }
    return $null
}

function New-GateBlock {
    param([string]$Reason, $Pr = $null, [string]$Kind = '', [string[]]$Rules = @())
    return @{ decision = 'block'; reason = $Reason; pr = $Pr; kind = $Kind; rules = $Rules }
}

function Get-GatePrKind {
    param($Pr)
    if ($Pr.baseRefName -ceq 'main' -and $Pr.headRefName -ceq 'develop') { return 'release-promote' }
    if ($Pr.baseRefName -ceq 'develop' -and $Pr.headRefName -match '(^|/)(chore|fix)/sync-back-') { return 'sync-back' }
    return 'standard'
}

function Get-GateBypassReason {
    $v = $env:AURA_GATE_BYPASS
    if ($null -eq $v) { return $null }
    return $v.Trim()
}

function Format-GateBlockReason {
    param([string]$Head, [string]$Next, [bool]$BypassInCommand, [string]$BypassNote = '')
    $msg = "$Head`nSiguiente paso: $Next`nEmergencia: ver .claude/rules/merge-gate.md."
    if ($BypassInCommand) {
        $msg += "`nNota: AURA_GATE_BYPASS escrito dentro del comando no existe como bypass (se ignora); el nivel 2 se exporta en el entorno antes de iniciar Claude Code."
    }
    if ($BypassNote) { $msg += "`n$BypassNote" }
    return $msg
}

# Evalua UN segmento 'gh pr merge'. Devuelve un bloqueo, o $null si permite.
function Test-GateMergeSegment {
    param(
        [string]$Segment,
        [string]$SessionId,
        [bool]$BypassInCommand,
        [hashtable]$Resolved,
        [System.Diagnostics.Stopwatch]$Stopwatch,
        [int]$DeadlineMs
    )
    $seg = Get-GateNormalizedSegment -Segment $Segment -Words @('pr', 'merge')
    $bare = $script:RedirectInText.Replace((Remove-QuotedContent -Command $Segment), '')
    $tokens = @((Get-SegmentCommandInfo -Segment $seg).Argv)

    $repoValues = @(Get-CommandFlagValues -Command $bare -FlagName 'repo' -ShortName 'R' -Tokens $tokens)
    $repoFlag = if ($repoValues.Count -gt 0) { $repoValues[$repoValues.Count - 1] } else { $null }
    $originRepo = Get-OriginRepoSlug
    $allDiffer = ($repoValues.Count -gt 0) -and -not ($repoValues -contains $originRepo)
    if ($repoFlag -and $originRepo -and $allDiffer) { return $null }

    $target = Get-MergeTarget -Segment $seg -BareText ''
    $key = "$repoFlag|$target"
    if ($Resolved.ContainsKey($key)) {
        $pr = $Resolved[$key]
    } else {
        $remaining = $DeadlineMs - $Stopwatch.ElapsedMilliseconds
        if ($remaining -le 0) {
            $pr = $null
        } else {
            $timeout = [int][Math]::Min($script:GateGhTimeoutMs, $remaining)
            $pr = Resolve-PrForGate -Target $target -RepoSlug $repoFlag -TimeoutMs $timeout
        }
        $Resolved[$key] = $pr
    }

    if (-not $pr) {
        # Fail-closed por "no resuelto" solo si la palabra-comando es exactamente gh (condicion 2
        # del challenger): texto citado, heredocs y lineas de prosa que mencionan 'gh pr merge'
        # no deben trabar comandos legitimos. Si el PR se resuelve, las reglas aplican igual.
        $word = Get-GateInvokedWord -Segment $Segment
        if ($word -cne 'gh') {
            $shown = if ($word) { $word } else { 'indeterminada' }
            Write-GateLog "INFO pr=? kind=unresolved decision=allow (palabra-comando '$shown', no es gh)"
            return $null
        }
        Write-GateLog "INFO pr=? kind=unresolved decision=block"
        $head = "pr-merge-gate: 'gh pr merge' bloqueado (PR sin resolver) -- no se pudo resolver el PR (gh no respondio, excedio el tiempo o el target no existe)."
        $reason = Format-GateBlockReason -Head $head -Next 'reintentar el comando; verificar gh auth status y la conexion.' -BypassInCommand $BypassInCommand
        return New-GateBlock -Reason $reason -Pr $null -Kind 'unresolved' -Rules @('unresolved')
    }

    $number = [int]$pr.number
    if ([string]$pr.state -cne 'OPEN') {
        Write-GateLog "INFO pr=$number kind=n/a decision=allow (PR $($pr.state), nada que gatear)"
        return $null
    }

    $kind = Get-GatePrKind -Pr $pr
    $after = @(Get-GateTokensAfter -Segment $seg -Words @('pr', 'merge'))
    $flags = Get-GateMergeFlags -After $after
    $critical = ($kind -eq 'sync-back' -or $kind -eq 'release-promote')

    $violations = New-Object System.Collections.Generic.List[hashtable]
    if ($critical) {
        $distinct = @($flags.Methods | Select-Object -Unique)
        if (-not ($distinct.Count -eq 1 -and $distinct[0] -eq 'merge')) {
            $used = if ($distinct.Count -eq 0) { 'sin flag de metodo' } else { 'se uso --' + ($distinct -join ' y --') }
            $violations.Add(@{
                rule  = 'R1'
                cause = "un PR $kind debe mergearse con exactamente --merge ($used); squash o rebase rompen la ancestria del tag en develop"
                next  = "repetir con --merge (sin --squash ni --rebase): gh pr merge $number --merge"
            })
        }
    }
    if ($flags.Admin) {
        $violations.Add(@{
            rule  = 'R4'
            cause = '--admin saltea las protecciones de rama'
            next  = 'mergear sin --admin; en una emergencia el dueno mergea fuera del agente (nivel 0)'
        })
    }
    if ($flags.Auto -and $kind -eq 'standard') {
        $violations.Add(@{
            rule  = 'auto'
            cause = '--auto en un PR standard'
            next  = 'mergear directo; --auto encola el merge y el gate no ve los commits posteriores'
        })
    }

    if ($violations.Count -eq 0) {
        Write-GateLog "INFO pr=$number kind=$kind decision=allow"
        return $null
    }

    $rules = @($violations | ForEach-Object { $_.rule })
    $bypass = Get-GateBypassReason
    $bypassNote = ''
    if ($null -ne $bypass -and $bypass.Length -ge $script:GateMinBypassLength) {
        Write-GateBypassLog -Pr $number -Rules $rules -Reason $bypass -SessionId $SessionId
        Write-GateLog "INFO pr=$number kind=$kind decision=allow (bypass nivel 2, reglas: $($rules -join ','))"
        return $null
    }
    if ($null -ne $bypass -and $bypass.Length -gt 0) {
        $bypassNote = "Nota: AURA_GATE_BYPASS del entorno se ignora porque el motivo tiene menos de $($script:GateMinBypassLength) caracteres."
    }

    Write-GateLog "INFO pr=$number kind=$kind decision=block (reglas: $($rules -join ','))"
    $cause = ($violations | ForEach-Object { $_.cause }) -join '; '
    $next = (($violations | ForEach-Object { $_.next }) | Select-Object -Unique) -join ' '
    $head = "pr-merge-gate: 'gh pr merge' bloqueado para PR #$number ($kind) -- $cause."
    $reason = Format-GateBlockReason -Head $head -Next $next -BypassInCommand $BypassInCommand -BypassNote $bypassNote
    return New-GateBlock -Reason $reason -Pr $number -Kind $kind -Rules $rules
}

# Punto de entrada logico: evalua cada segmento de un comando compuesto por separado.
# Devuelve $null (permite) o un hashtable con decision/reason/pr/kind/rules.
function Test-PrMergeGate {
    param([string]$Command, [string]$SessionId = 'unknown', [int]$DeadlineMs = 12000)

    if (-not (Test-GatePrefilter -Command $Command)) { return $null }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $resolved = @{}
    $bypassInCommand = ($Command -match 'AURA_GATE_BYPASS')

    foreach ($segment in (Split-ShellSegments -Command $Command)) {
        if (Find-SegmentInvocation -Segment $segment -Words @('gh', 'api')) {
            $cause = Get-GhApiBlockCause -Segment $segment
            if ($cause) {
                $head = "pr-merge-gate: via alternativa de merge bloqueada -- $cause."
                $reason = Format-GateBlockReason -Head $head -Next 'usar `gh pr merge` para que el gate aplique.' -BypassInCommand $bypassInCommand
                Write-GateLog "INFO pr=? kind=r0 decision=block ($cause)"
                return New-GateBlock -Reason $reason -Pr $null -Kind 'r0' -Rules @('R0')
            }
        }
        if (Find-SegmentInvocation -Segment $segment -Words @('gh', 'pr', 'merge')) {
            $result = Test-GateMergeSegment -Segment $segment -SessionId $SessionId -BypassInCommand $bypassInCommand `
                -Resolved $resolved -Stopwatch $stopwatch -DeadlineMs $DeadlineMs
            if ($result) { return $result }
        }
    }
    return $null
}

function New-GateEntryBlock {
    param([string]$Reason)
    $stdout = (@{ decision = 'block'; reason = $Reason } | ConvertTo-Json -Compress)
    return @{ Exit = 2; Stdout = $stdout; Stderr = $Reason }
}

function Write-GateBlockEvent {
    param([string]$SessionId, $Pr, [string]$Kind, [string[]]$Rules, [string]$Reason)
    try {
        $afectado = if ($null -ne $Pr) { "PR #$Pr" } else { "gate ($Kind)" }
        $first = ($Reason -split "`n")[0]
        $descripcion = "bloqueo pr-merge-gate; reglas: $($Rules -join ','); $first"
        Write-GateEventLog -Tipo 'gate-block' -Afectado $afectado -Descripcion $descripcion -SessionId $SessionId -Corregido $false
    } catch {
        Write-GateLog "WARN: no se pudo registrar gate-block ($($_.Exception.Message))"
    }
}

# Recibe el JSON de stdin y devuelve @{Exit; Stdout; Stderr}. El entry point real solo la llama.
function Invoke-PrMergeGateEntry {
    param([string]$RawJson)

    $ok = @{ Exit = 0; Stdout = ''; Stderr = '' }
    $inputObj = $null
    try {
        if ($RawJson -and $RawJson.Trim()) { $inputObj = $RawJson | ConvertFrom-Json }
    } catch {
        $inputObj = $null
    }
    if ($null -eq $inputObj) {
        Write-GateLog 'FAIL-OPEN: stdin no es JSON legible.'
        return $ok
    }

    $command = ''
    try { $command = [string]$inputObj.tool_input.command } catch { $command = '' }
    if (-not $command) { return $ok }
    $sessionId = 'unknown'
    try { if ($inputObj.session_id) { $sessionId = [string]$inputObj.session_id } } catch { }

    try {
        if ($script:LibError) {
            if (-not (Test-GatePrefilter -Command $command)) { return $ok }
            $reason = "pr-merge-gate: comando bloqueado -- libreria faltante o ilegible ($($script:LibError)).`nSiguiente paso: restaurar .claude/hooks/shell-quoting.ps1 y gh-pr-parse.ps1 (copiar todos los *.ps1 de .claude/hooks).`nEmergencia: ver .claude/rules/merge-gate.md."
            Write-GateLog "BLOCK: libreria faltante ($($script:LibError))"
            Write-GateBlockEvent -SessionId $sessionId -Pr $null -Kind 'lib-error' -Rules @('lib') -Reason $reason
            return (New-GateEntryBlock -Reason $reason)
        }
        $result = Test-PrMergeGate -Command $command -SessionId $sessionId
        if (-not $result) { return $ok }
        Write-GateLog "BLOCK: $(($result.reason -split "`n")[0])"
        Write-GateBlockEvent -SessionId $sessionId -Pr $result.pr -Kind $result.kind -Rules @($result.rules) -Reason $result.reason
        return (New-GateEntryBlock -Reason $result.reason)
    } catch {
        $why = $_.Exception.Message
        if (-not (Test-GatePrefilter -Command $command)) {
            Write-GateLog "ERROR sin relacion con gh/merge, se permite: $why"
            return $ok
        }
        $reason = "pr-merge-gate: comando bloqueado -- error interno del gate ($why).`nSiguiente paso: reintentar; si persiste, revisar .claude/hooks/pr-merge-gate.log.`nEmergencia: ver .claude/rules/merge-gate.md."
        Write-GateLog "BLOCK: error interno ($why)"
        Write-GateBlockEvent -SessionId $sessionId -Pr $null -Kind 'internal-error' -Rules @('error') -Reason $reason
        return (New-GateEntryBlock -Reason $reason)
    }
}

# --- Punto de entrada (solo al ejecutar directamente, no al dot-source para tests) ---
if ($MyInvocation.InvocationName -ne '.') {
    $raw = ''
    try { $raw = [Console]::In.ReadToEnd() } catch { $raw = '' }
    $outcome = $null
    try {
        $outcome = Invoke-PrMergeGateEntry -RawJson $raw
    } catch {
        $flat = $raw -replace '["''`\\]', ''
        if ($flat -match '\bgh\b' -and $flat -match 'merge|api|graphql') {
            $reason = "pr-merge-gate: comando bloqueado -- error no controlado del gate ($($_.Exception.Message)). Ver .claude/rules/merge-gate.md."
            $outcome = @{ Exit = 2; Stdout = (@{ decision = 'block'; reason = $reason } | ConvertTo-Json -Compress); Stderr = $reason }
        } else {
            $outcome = @{ Exit = 0; Stdout = ''; Stderr = '' }
        }
    }
    if ($outcome.Stdout) { [Console]::Out.WriteLine($outcome.Stdout) }
    if ($outcome.Stderr) { [Console]::Error.WriteLine($outcome.Stderr) }
    exit ([int]$outcome.Exit)
}
