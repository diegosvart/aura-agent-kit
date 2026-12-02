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
# Criterio de evaluacion (ronda 2 del PR #421): las reglas solo corren si la palabra-comando del
# segmento es gh, un lanzador conocido (bash/sh/pwsh -c, xargs, nohup, timeout, env, sudo, &,
# eval, palabras de control) o queda indeterminada por expansion. Los comandos de texto (grep, rg,
# git, echo, cat, Select-String, prosa de heredoc o de --body) se saltean, salvo las sustituciones
# ejecutables ($(...), y backticks en bash) que llevan por dentro. Con esas palabras, un PR sin
# resolver bloquea (fail-closed).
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
# Deadline global del hook: el cliente corta a los 15 s (fail-open) y el arranque de pwsh (~1,5 s)
# y las llamadas a git no cuentan dentro del cronometro, por eso 10 s y no 12.
$script:GateDeadlineMs = 10000

# Palabras tras las cuales hay (o puede haber) otro comando: se evaluan siempre.
$script:GateLaunchers = @(
    'bash', 'sh', 'zsh', 'dash', 'ksh', 'fish', 'csh', 'tcsh', 'pwsh', 'powershell', 'cmd', 'wsl',
    'xargs', 'nohup', 'timeout', 'env', 'sudo', 'doas', 'nice', 'ionice', 'setsid', 'stdbuf', 'exec',
    'eval', 'watch', 'parallel', 'flock', 'script', 'runas', 'command', 'time', 'builtin', 'source', '.',
    'start', 'start-process', 'invoke-expression', 'iex', 'invoke-command', 'icm', 'call'
)
$script:GateControlWords = @(
    'if', 'then', 'else', 'elif', 'fi', 'do', 'done', 'while', 'until', 'for', 'foreach', 'switch',
    'try', 'catch', 'finally', 'function', 'case', 'select', 'begin', 'process', 'end',
    '{', '}', '(', ')', '!', 'foreach-object', '%', 'where-object', '?'
)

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

# Normaliza el valor de -R/--repo (y el origin) a 'owner/repo' en minusculas: quita esquema, usuario,
# host, '.git' y barras finales. Acepta owner/repo, HOST/owner/repo, URL https/ssh y git@host:owner/repo.
function ConvertTo-GateRepoSlug {
    param([string]$Value)
    if (-not $Value) { return $null }
    $v = $Value.Trim().Trim('"').Trim("'")
    $v = $v -replace '^[A-Za-z][A-Za-z0-9+.-]*://', ''
    $v = $v -replace '^[^/@:]+@', ''
    $v = $v -replace '^([^/:]+):(?!\d+/)', '$1/'
    $v = ($v -replace '[?#].*$', '').TrimEnd('/')
    $v = $v -replace '\.git$', ''
    $parts = @($v.Split('/') | Where-Object { $_ })
    if ($parts.Count -lt 2) { return $v.ToLowerInvariant() }
    return ($parts[$parts.Count - 2] + '/' + $parts[$parts.Count - 1]).ToLowerInvariant()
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
    if ($flat -notmatch 'merge|api|graphql|alias') { return $false }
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

# Palabra-comando real del segmento: $null si no se puede determinar (expansion, '&' sin nombre).
# Una palabra entre comillas sin expansion ("gh", g'h') es esa palabra: el shell la normaliza. En
# PowerShell '& gh ...' y '& "gh" ...' se resuelven al nombre que sigue a '&'.
function Get-GateInvokedWord {
    param([string]$Segment)
    $info = Get-SegmentCommandInfo -Segment $Segment
    if ($info.CommandIndex -lt 0) { return $null }
    $i = $info.CommandIndex
    $word = $info.Tokens[$i]
    if ($word -ceq '&') {
        if (($i + 1) -ge $info.Tokens.Count) { return $null }
        $word = $info.Tokens[$i + 1]
    }
    if ($word.IndexOfAny([char[]]@('$', '`')) -ge 0) { return $null }
    $leaf = ($word -replace '\\', '/').Split('/')[-1] -replace '\.exe$', ''
    return $leaf.ToLowerInvariant()
}

# Quita del inicio del segmento las palabras de control que no son el comando (if, then, do, while,
# !, llaves y parentesis de apertura) y el prefijo de asignacion PowerShell ($r = ...), para clasificar
# el comando que realmente corre. 'foreach/for/switch' no se quitan: son palabras de control evaluables.
function Get-GateEffectiveSegment {
    param([string]$Segment)
    $s = $Segment
    for ($k = 0; $k -lt 6; $k++) {
        $m = [regex]::Match($s, '^\s*(?:(?:if|then|else|elif|do|while|until|time|!)(?=\s|$)|[{(])\s*')
        if ($m.Success -and $m.Length -gt 0) { $s = $s.Substring($m.Length); continue }
        $a = [regex]::Match($s, '^\s*\$[A-Za-z_][\w:.]*\s*(?:[+\-*/%]?=)\s*')
        if ($a.Success) { $s = $s.Substring($a.Length); continue }
        break
    }
    return $s
}

# Con palabra-comando gh: solo importan 'pr merge', 'api' y 'alias'. Un subcomando determinado que
# es otro (pr edit, pr view, search, issue...) no ejecuta merge aunque el texto lo mencione. Si el
# subcomando lleva expansion o un flag antes de la palabra, no se puede descartar: se evalua.
function Test-GateGhSubcommandRelevant {
    param([string]$Segment)
    $argv = @((Get-SegmentCommandInfo -Segment $Segment).Argv)
    $g = -1
    for ($k = 0; $k -lt $argv.Count; $k++) {
        $leaf = (($argv[$k] -replace '\\', '/').Split('/')[-1] -replace '\.exe$', '')
        if ($leaf -ieq 'gh') { $g = $k; break }
    }
    if ($g -lt 0) { return $true }
    $t1 = if (($g + 1) -lt $argv.Count) { $argv[$g + 1] } else { $null }
    $t2 = if (($g + 2) -lt $argv.Count) { $argv[$g + 2] } else { $null }
    if ($null -eq $t1) { return $false }
    if ($t1.StartsWith('-') -or $t1.IndexOfAny($script:ExpansionChars) -ge 0) { return $true }
    if ($t1 -ieq 'api' -or $t1 -ieq 'alias') { return $true }
    if ($t1 -ieq 'pr') {
        if ($null -eq $t2) { return $false }
        if ($t2.StartsWith('-') -or $t2.IndexOfAny($script:ExpansionChars) -ge 0) { return $true }
        return ($t2 -ieq 'merge')
    }
    return $false
}

# Decide si las reglas corren sobre el segmento: palabra-comando gh (con subcomando relevante),
# lanzador o palabra de control conocidos, o indeterminada. Los comandos de texto se saltean.
function Test-GateSegmentNeedsEval {
    param([string]$Segment)
    $s = Get-GateEffectiveSegment -Segment $Segment
    $info = Get-SegmentCommandInfo -Segment $s
    if ($info.CommandIndex -lt 0) { return $false }
    $word = Get-GateInvokedWord -Segment $s
    if ($null -eq $word) { return $true }
    if ($word -ceq 'gh') { return (Test-GateGhSubcommandRelevant -Segment $s) }
    if ($script:GateLaunchers -contains $word) { return $true }
    if ($script:GateControlWords -contains $word) { return $true }
    return $false
}

function Get-GateFirstCommandWord {
    param([string]$Prefix)
    $p = $Prefix
    while ($true) {
        $m = [regex]::Match($p, '^\s*(?:then|do|else|elif|if|while|until|time|!)\s+')
        if (-not $m.Success) { break }
        $p = $p.Substring($m.Length)
    }
    $m = [regex]::Match($p, '^\s*(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*(\S+)')
    if (-not $m.Success) { return $null }
    $w = $m.Groups[1].Value.Trim('"', "'")
    if ($w.IndexOfAny($script:ExpansionChars) -ge 0) { return $null }
    return (($w -replace '\\', '/').Split('/')[-1] -replace '\.exe$', '').ToLowerInvariant()
}

# Quita el CUERPO de los heredocs (<<EOF, <<-EOF, <<'EOF', <<"EOF") y de los here-strings literales de
# PowerShell (@'...'@) entregados a un comando de texto (cat, git, tee...): es dato, no codigo. Si el
# comando receptor es un lanzador (bash <<EOF, sudo sh <<EOF) o no se puede determinar, el cuerpo se
# conserva y se evalua. Solo se reconoce el marcador fuera de comillas (sigue la anidacion $(...) y
# las comillas); un heredoc sin terminador no se toca. La linea terminadora se conserva.
function Remove-GateHeredocBodies {
    param([string]$Command)
    if (-not $Command) { return $Command }
    if ($Command.IndexOf('<<') -lt 0 -and $Command.IndexOf("@'") -lt 0) { return $Command }
    $n = $Command.Length
    $out = New-Object System.Text.StringBuilder
    $stack = New-Object System.Collections.Generic.List[string]
    $stack.Add('code')
    $pending = New-Object System.Collections.Generic.List[object]
    $i = 0
    while ($i -lt $n) {
        $ch = $Command[$i]
        $top = $stack[$stack.Count - 1]
        if ($top -eq 'sq') {
            [void]$out.Append($ch)
            if ($ch -eq "'") { $stack.RemoveAt($stack.Count - 1) }
            $i++
            continue
        }
        if ($ch -eq '\' -and ($i + 1) -lt $n) {
            [void]$out.Append($ch)
            [void]$out.Append($Command[$i + 1])
            $i += 2
            continue
        }
        $next = if (($i + 1) -lt $n) { $Command[$i + 1] } else { [char]0 }
        if ($top -eq 'dq') {
            if ($ch -eq '"') {
                $stack.RemoveAt($stack.Count - 1)
            } elseif ($ch -eq '$' -and $next -eq '(') {
                $stack.Add('par')
                [void]$out.Append('$(')
                $i += 2
                continue
            } elseif ($ch -eq '`') {
                $stack.Add('bt')
            }
            [void]$out.Append($ch)
            $i++
            continue
        }
        if ($ch -eq "'") { $stack.Add('sq'); [void]$out.Append($ch); $i++; continue }
        if ($ch -eq '"') { $stack.Add('dq'); [void]$out.Append($ch); $i++; continue }
        if ($ch -eq '`') {
            if ($top -eq 'bt') { $stack.RemoveAt($stack.Count - 1) } else { $stack.Add('bt') }
            [void]$out.Append($ch)
            $i++
            continue
        }
        if ($ch -eq '$' -and $next -eq '(') { $stack.Add('par'); [void]$out.Append('$('); $i += 2; continue }
        if ($ch -eq '(' -and $top -eq 'par') { $stack.Add('par'); [void]$out.Append($ch); $i++; continue }
        if ($ch -eq ')' -and $top -eq 'par') { $stack.RemoveAt($stack.Count - 1); [void]$out.Append($ch); $i++; continue }
        if ($ch -eq '@' -and $next -eq "'" -and ($i + 2) -lt $n -and ($Command[$i + 2] -eq "`n" -or $Command[$i + 2] -eq "`r")) {
            $hs = [regex]::Match($Command.Substring($i + 2), "(?m)^'@")
            if ($hs.Success) {
                [void]$out.Append("@'`n'@")
                $i = $i + 2 + $hs.Index + 2
                continue
            }
        }
        if ($ch -eq '<' -and $next -eq '<' -and ($i -eq 0 -or $Command[$i - 1] -ne '<') -and (($i + 2) -ge $n -or $Command[$i + 2] -ne '<')) {
            $j = $i + 2
            $strip = $false
            if ($j -lt $n -and $Command[$j] -eq '-') { $strip = $true; $j++ }
            while ($j -lt $n -and ($Command[$j] -eq ' ' -or $Command[$j] -eq "`t")) { $j++ }
            $delim = $null
            if ($j -lt $n -and ($Command[$j] -eq "'" -or $Command[$j] -eq '"')) {
                $e = $Command.IndexOf($Command[$j], $j + 1)
                if ($e -gt $j) { $delim = $Command.Substring($j + 1, $e - $j - 1); $j = $e + 1 }
            } else {
                $dm = [regex]::Match($Command.Substring($j), '^[A-Za-z0-9_]+')
                if ($dm.Success) { $delim = $dm.Value; $j += $dm.Length }
            }
            if ($delim) {
                $soFar = $out.ToString()
                $b = $soFar.LastIndexOfAny([char[]]@('(', '`', '|', ';', '&', "`n"))
                $word = Get-GateFirstCommandWord -Prefix $soFar.Substring($b + 1)
                if ($word -and ($script:GateLaunchers -notcontains $word)) {
                    $pending.Add(@{ Delim = $delim; Strip = $strip })
                }
                [void]$out.Append($Command.Substring($i, $j - $i))
                $i = $j
                continue
            }
        }
        if ($ch -eq "`n" -and $pending.Count -gt 0) {
            [void]$out.Append($ch)
            $i++
            for ($h = 0; $h -lt $pending.Count; $h++) {
                $spec = $pending[$h]
                $pos = $i
                $termEnd = -1
                while ($pos -le $n) {
                    $lineEnd = $Command.IndexOf("`n", $pos)
                    if ($lineEnd -lt 0) { $lineEnd = $n }
                    $line = $Command.Substring($pos, $lineEnd - $pos).TrimEnd("`r")
                    $cmp = if ($spec.Strip) { $line.TrimStart("`t") } else { $line }
                    if ($cmp -ceq $spec.Delim) { $termEnd = $lineEnd; break }
                    if ($lineEnd -ge $n) { break }
                    $pos = $lineEnd + 1
                }
                if ($termEnd -lt 0) { break }
                [void]$out.Append($spec.Delim)
                $i = $termEnd
                if ($h -lt ($pending.Count - 1) -and $i -lt $n) { [void]$out.Append("`n"); $i++ }
            }
            $pending.Clear()
            continue
        }
        [void]$out.Append($ch)
        $i++
    }
    return $out.ToString()
}

# Posicion del ')' que cierra un $( ... ) cuyo contenido empieza en $Start (respeta comillas).
function Find-GateCloseParen {
    param([string]$Text, [int]$Start)
    $depth = 1
    $n = $Text.Length
    $i = $Start
    $inS = $false
    $inD = $false
    while ($i -lt $n) {
        $ch = $Text[$i]
        if ($inS) { if ($ch -eq "'") { $inS = $false }; $i++; continue }
        if ($ch -eq '\') { $i += 2; continue }
        if ($ch -eq "'" -and -not $inD) {
            $inS = $true
        } elseif ($ch -eq '"') {
            $inD = -not $inD
        } elseif (-not $inD) {
            if ($ch -eq '(') {
                $depth++
            } elseif ($ch -eq ')') {
                $depth--
                if ($depth -eq 0) { return $i }
            }
        }
        $i++
    }
    return $n
}

# Contenido de las sustituciones ejecutables de un segmento: $( ... ), <( ... ), >( ... ) y, en bash,
# `...`. Lo que esta entre comillas simples no se ejecuta. En la herramienta PowerShell el backtick es
# el caracter de escape, no una sustitucion.
function Get-GateSubstitutions {
    param([string]$Text, [bool]$Backticks = $true)
    $res = New-Object System.Collections.Generic.List[string]
    if (-not $Text) { return @() }
    $n = $Text.Length
    $i = 0
    $inS = $false
    $inD = $false
    while ($i -lt $n) {
        $ch = $Text[$i]
        if ($inS) { if ($ch -eq "'") { $inS = $false }; $i++; continue }
        if ($ch -eq '\' -and $Backticks) { $i += 2; continue }
        if ($ch -eq '`' -and -not $Backticks) { $i += 2; continue }
        if ($ch -eq "'" -and -not $inD) { $inS = $true; $i++; continue }
        if ($ch -eq '"') { $inD = -not $inD; $i++; continue }
        $next = if (($i + 1) -lt $n) { $Text[$i + 1] } else { [char]0 }
        if (($ch -eq '$' -and $next -eq '(') -or (-not $inD -and ($ch -eq '<' -or $ch -eq '>') -and $next -eq '(')) {
            $end = Find-GateCloseParen -Text $Text -Start ($i + 2)
            $res.Add($Text.Substring($i + 2, $end - ($i + 2)))
            $i = [Math]::Min($end + 1, $n)
            continue
        }
        if ($ch -eq '`' -and $Backticks) {
            $k = $i + 1
            while ($k -lt $n -and $Text[$k] -ne '`') { if ($Text[$k] -eq '\') { $k++ }; $k++ }
            $endk = [Math]::Min($k, $n)
            $res.Add($Text.Substring($i + 1, $endk - $i - 1))
            $i = $endk + 1
            continue
        }
        $i++
    }
    return $res.ToArray()
}

# Valor booleano de un flag con '=' (cobra/pflag: 0,f,F,FALSE,false,False son falso; el resto, verdadero).
function ConvertTo-GateBool {
    param([string]$Value)
    if ($Value -cin @('0', 'f', 'F', 'FALSE', 'false', 'False')) { return $false }
    return $true
}

# Flags de 'gh pr merge' tras 'merge': devuelve @{ Methods; Admin; Auto }. Las formas cortas
# agrupadas (-ds, -dm) se expanden por letra; los cortos con valor (R, t, b, F) consumen el
# resto del grupo o el token siguiente. Todo es sensible a mayusculas (-r es rebase, -R es repo).
function Get-GateMergeFlags {
    param([string[]]$After)
    $valueFlags = @('repo', 'subject', 'body', 'body-file', 'match-head-commit', 'author-email')
    $valueShorts = @('R', 't', 'b', 'F', 'A')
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
            $on = $true
            if ($hasValue -and -not ($name -cin $valueFlags)) { $on = ConvertTo-GateBool -Value $Matches[2].Substring(1) }
            if ($on) {
                switch -CaseSensitive ($name) {
                    'merge'  { $methods.Add('merge') }
                    'squash' { $methods.Add('squash') }
                    'rebase' { $methods.Add('rebase') }
                    'admin'  { $admin = $true }
                    'auto'   { $auto = $true }
                }
            }
            $i++
            continue
        }
        if ($t -cmatch '^-([A-Za-z])=(.*)$') {
            $short = $Matches[1]
            $shortOn = if ($short -cin $valueShorts) { $false } else { ConvertTo-GateBool -Value $Matches[2] }
            if ($shortOn) {
                switch -CaseSensitive ($short) {
                    'm' { $methods.Add('merge') }
                    's' { $methods.Add('squash') }
                    'r' { $methods.Add('rebase') }
                }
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
    if ($effective -ne 'GET' -and $ep.IndexOfAny($script:ExpansionChars) -ge 0) {
        # El endpoint se arma en ejecucion (EP=repos/o/r/pulls/1/merge; gh api -X PUT "$EP"): si puede
        # terminar en la ruta de merge (expansion al final o literal merge/merges), no se puede descartar.
        if (($ep -match '[$`][^/]*$') -or ($ep -match 'merges?/?$')) {
            return "'gh api' $effective con el endpoint construido por expansion ($endpoint) no es inspeccionable y puede ser una via alternativa de merge (usar la ruta literal)"
        }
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

# R0: 'gh alias set|import' puede esconder 'pr merge' tras un alias (gh m 241). Se bloquea crear el
# alias si su definicion menciona merge, lleva una expansion o viene de un archivo; un alias ya
# existente en la configuracion de gh es un residuo declarado (el gate no lee ~/.config/gh).
function Get-GhAliasBlockCause {
    param([string]$Segment)
    $norm = Get-GateNormalizedSegment -Segment $Segment -Words @('alias')
    $after = @(Get-GateTokensAfter -Segment $norm -Words @('alias'))
    if ($after.Count -eq 0) { return $null }
    if ($after[0] -ieq 'import') {
        return "'gh alias import' carga los alias desde un archivo no inspeccionable (un alias puede esconder 'pr merge')"
    }
    if ($after[0] -ieq 'set') {
        $rest = (@($after | Select-Object -Skip 1)) -join ' '
        if ($rest -match 'merge' -or $rest.IndexOfAny($script:ExpansionChars) -ge 0) {
            return "'gh alias set' define un alias que menciona merge o no es inspeccionable: puede esconder 'gh pr merge'"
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
    foreach ($tk in $tokens) {
        if ($tk.Length -gt 2 -and $tk.StartsWith('-R', [System.StringComparison]::Ordinal)) {
            $repoValues += $tk.Substring(2).TrimStart('=')
        }
    }
    $repoHasExpansion = (@($repoValues | Where-Object { $_.IndexOfAny($script:ExpansionChars) -ge 0 }).Count -gt 0)
    $repoNorm = @($repoValues | ForEach-Object { ConvertTo-GateRepoSlug -Value $_ })
    $repoFlag = if ($repoNorm.Count -gt 0 -and -not $repoHasExpansion) { $repoNorm[$repoNorm.Count - 1] } else { $null }
    $originRepo = ConvertTo-GateRepoSlug -Value (Get-OriginRepoSlug)
    $allDiffer = ($repoNorm.Count -gt 0) -and -not $repoHasExpansion -and -not ($repoNorm -contains $originRepo)
    if ($repoFlag -and $originRepo -and $allDiffer) { return $null }

    $target = Get-MergeTarget -Segment $seg -BareText ''
    $unresolvable = ($target -and ($target.IndexOfAny($script:ExpansionChars) -ge 0 -or $target.Contains('{}')))
    $key = "$repoFlag|$target"
    if ($Resolved.ContainsKey($key)) {
        $pr = $Resolved[$key]
    } elseif ($unresolvable) {
        $pr = $null
        $Resolved[$key] = $null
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
        # Fail-closed por "no resuelto": a este punto solo llegan segmentos cuya palabra-comando es gh,
        # un lanzador conocido o indeterminada (los comandos de texto ya se saltearon en
        # Test-GateSegmentNeedsEval), asi que no hay falso positivo por texto citado.
        Write-GateLog "INFO pr=? kind=unresolved decision=block"
        $head = "pr-merge-gate: 'gh pr merge' bloqueado (PR sin resolver) -- no se pudo resolver el PR (gh no respondio, excedio el tiempo, el target no existe o es una variable/sustitucion que se conoce solo al ejecutar)."
        $reason = Format-GateBlockReason -Head $head -Next 'reintentar con el numero literal del PR (gh pr merge 123 --merge), sin variables ni sustituciones; verificar gh auth status y la conexion.' -BypassInCommand $BypassInCommand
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

# Evalua el texto de un comando (o el contenido de una sustitucion): cada segmento por separado.
# Las reglas corren solo si la palabra-comando es gh, un lanzador o es indeterminada; las sustituciones
# ejecutables de TODO segmento (tambien los de texto) se evaluan recursivamente.
function Test-GateCommandText {
    param(
        [string]$Text,
        [int]$Depth,
        [string]$SessionId,
        [bool]$BypassInCommand,
        [hashtable]$Resolved,
        [System.Diagnostics.Stopwatch]$Stopwatch,
        [int]$DeadlineMs,
        [bool]$PowerShell
    )
    foreach ($segment in (Split-ShellSegments -Command $Text)) {
        if (Test-GateSegmentNeedsEval -Segment $segment) {
            if (Find-SegmentInvocation -Segment $segment -Words @('gh', 'api')) {
                $cause = Get-GhApiBlockCause -Segment $segment
                if ($cause) {
                    $head = "pr-merge-gate: via alternativa de merge bloqueada -- $cause."
                    $reason = Format-GateBlockReason -Head $head -Next 'usar `gh pr merge` para que el gate aplique.' -BypassInCommand $BypassInCommand
                    Write-GateLog "INFO pr=? kind=r0 decision=block ($cause)"
                    return New-GateBlock -Reason $reason -Pr $null -Kind 'r0' -Rules @('R0')
                }
            }
            if (Find-SegmentInvocation -Segment $segment -Words @('gh', 'alias')) {
                $cause = Get-GhAliasBlockCause -Segment $segment
                if ($cause) {
                    $head = "pr-merge-gate: via alternativa de merge bloqueada -- $cause."
                    $reason = Format-GateBlockReason -Head $head -Next 'no definir alias de gh que contengan merge; usar `gh pr merge` para que el gate aplique.' -BypassInCommand $BypassInCommand
                    Write-GateLog "INFO pr=? kind=r0 decision=block ($cause)"
                    return New-GateBlock -Reason $reason -Pr $null -Kind 'r0' -Rules @('R0')
                }
            }
            if (Find-SegmentInvocation -Segment $segment -Words @('gh', 'pr', 'merge')) {
                $result = Test-GateMergeSegment -Segment $segment -SessionId $SessionId -BypassInCommand $BypassInCommand `
                    -Resolved $Resolved -Stopwatch $Stopwatch -DeadlineMs $DeadlineMs
                if ($result) { return $result }
            }
        }
        if ($Depth -lt 4) {
            foreach ($inner in @(Get-GateSubstitutions -Text $segment -Backticks (-not $PowerShell))) {
                if (-not $inner -or -not $inner.Trim()) { continue }
                $result = Test-GateCommandText -Text $inner -Depth ($Depth + 1) -SessionId $SessionId -BypassInCommand $BypassInCommand `
                    -Resolved $Resolved -Stopwatch $Stopwatch -DeadlineMs $DeadlineMs -PowerShell $PowerShell
                if ($result) { return $result }
            }
        }
    }
    return $null
}

# Punto de entrada logico. Devuelve $null (permite) o un hashtable con decision/reason/pr/kind/rules.
function Test-PrMergeGate {
    param([string]$Command, [string]$SessionId = 'unknown', [int]$DeadlineMs = $script:GateDeadlineMs, [switch]$PowerShell)

    if (-not (Test-GatePrefilter -Command $Command)) { return $null }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $resolved = @{}
    $bypassInCommand = ($Command -match 'AURA_GATE_BYPASS')
    $text = Remove-GateHeredocBodies -Command $Command
    return (Test-GateCommandText -Text $text -Depth 0 -SessionId $SessionId -BypassInCommand $bypassInCommand `
        -Resolved $resolved -Stopwatch $stopwatch -DeadlineMs $DeadlineMs -PowerShell ([bool]$PowerShell))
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
    $isPowerShell = $false
    try { $isPowerShell = ([string]$inputObj.tool_name -ceq 'PowerShell') } catch { }

    try {
        if ($script:LibError) {
            if (-not (Test-GatePrefilter -Command $command)) { return $ok }
            $reason = "pr-merge-gate: comando bloqueado -- libreria faltante o ilegible ($($script:LibError)).`nSiguiente paso: restaurar .claude/hooks/shell-quoting.ps1 y gh-pr-parse.ps1 (copiar todos los *.ps1 de .claude/hooks).`nEmergencia: ver .claude/rules/merge-gate.md."
            Write-GateLog "BLOCK: libreria faltante ($($script:LibError))"
            Write-GateBlockEvent -SessionId $sessionId -Pr $null -Kind 'lib-error' -Rules @('lib') -Reason $reason
            return (New-GateEntryBlock -Reason $reason)
        }
        $result = Test-PrMergeGate -Command $command -SessionId $sessionId -PowerShell:$isPowerShell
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
