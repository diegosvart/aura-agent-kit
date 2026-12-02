# pr-base-guard.ps1 — PreToolUse hook
#
# Intercepta comandos Bash y PowerShell antes de ejecutarse.
# Bloquea `gh pr create`, `gh pr edit --base` y `gh pr merge` cuando la rama base
# resultante no es `develop`, salvo la excepcion exacta base=main + head=develop
# (paso 'promote' de cut-release.sh, la unica forma legitima de apuntar a main).
#
# Por que existe: Issue #148 tuvo 3 incidentes reales de `gh pr create` sin --base
# explicito cayendo al default branch del repo (main), saltandose develop por completo.
# Ningun chequeo existente (informativo, post-hoc) lo bloqueaba antes del merge. Mismo
# patron que git-guard.ps1/sensitive-data-guard.ps1: enforcement duro a nivel de hook,
# no solo texto en agents/github.md. Ver docs/aura/specs/2026-09-06-flujo-respetado-orchestrator.md
# (Frente A) para el rationale completo.
#
# Claude Code inyecta el input del tool como JSON en stdin:
#   { "tool_name": "Bash", "tool_input": { "command": "gh pr create ..." } }
#
# Estructura: funciones testeables (pr-base-guard.Tests.ps1 las dot-sourcea y mockea
# Get-OriginRepoSlug/Resolve-PrBaseHead) + un punto de entrada al final que solo corre
# cuando el script se invoca directamente, no al dot-source.

. (Join-Path $PSScriptRoot 'shell-quoting.ps1')
. (Join-Path $PSScriptRoot 'gh-pr-parse.ps1')

function Write-GuardLog {
    param([string]$Reason)
    try {
        $logPath = Join-Path $PSScriptRoot "pr-base-guard.log"
        $timestamp = [DateTime]::Now.ToString("yyyy-MM-dd HH:mm:ss")
        Add-Content -Path $logPath -Value "[$timestamp] $Reason" -ErrorAction SilentlyContinue
    } catch {
        # Si ni el log funciona, no hay nada mas que hacer -- no debe bloquear el flujo.
    }
}

# Fail-closed: si hay algun valor distinto de 'develop' se elige ese; si no, el primero.
function Select-StrictFlagValue {
    param([string[]]$Values)
    if (-not $Values -or $Values.Count -eq 0) { return $null }
    foreach ($v in $Values) { if ($v -ne 'develop') { return $v } }
    return $Values[0]
}
function Resolve-PrBaseHead {
    param([string]$Target, [string]$RepoSlug)
    $ghArgs = @('pr', 'view')
    if ($Target) { $ghArgs += $Target }
    $ghArgs += @('--json', 'baseRefName,headRefName')
    if ($RepoSlug) { $ghArgs += @('--repo', $RepoSlug) }
    try {
        $json = & gh @ghArgs 2>$null
        if (-not $json) { return $null }
        return $json | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Test-PrBaseGuardSegment {
    param([string]$Command)

    $found = Find-SegmentInvocation -Segment $Command -Words @('gh', 'pr', 'create|edit|merge')
    if (-not $found) { return $null }
    $subcommand = $found[2]

    $rawSegment = $Command
    # Una redireccion consume su destino: `2> --base develop` NO pasa --base a gh. Tanto el texto como los
    # tokens se leen sin redirecciones (review #370, ronda 2).
    $Command = $script:RedirectInText.Replace((Remove-QuotedContent -Command $rawSegment), '')
    $tokens = @((Get-SegmentCommandInfo -Segment $rawSegment).Argv)

    $repoValues = @(Get-CommandFlagValues -Command $Command -FlagName 'repo' -ShortName 'R' -Tokens $tokens)
    $repoFlag = if ($repoValues.Count -gt 0) { $repoValues[$repoValues.Count - 1] } else { $null }
    $originRepo = Get-OriginRepoSlug
    $allDiffer = ($repoValues.Count -gt 0) -and -not ($repoValues -contains $originRepo)
    if ($repoFlag -and $originRepo -and $allDiffer) {
        # --repo apunta a un repo distinto al del checkout actual -- fuera de alcance del hook.
        return $null
    }

    if ($subcommand -eq 'merge') {
        $target = Get-MergeTarget -Segment $rawSegment -BareText $Command
        $prInfo = Resolve-PrBaseHead -Target $target -RepoSlug $repoFlag
        if (-not $prInfo) {
            Write-GuardLog "FAIL-OPEN: no se pudo resolver base/head via 'gh pr view' para: $Command"
            return $null
        }
        $base = $prInfo.baseRefName
        $head = $prInfo.headRefName
    } else {
        $base = Select-StrictFlagValue -Values @(Get-CommandFlagValues -Command $Command -FlagName 'base' -ShortName 'B' -Tokens $tokens)
        $head = Select-StrictFlagValue -Values @(Get-CommandFlagValues -Command $Command -FlagName 'head' -ShortName 'H' -Tokens $tokens)
        if (-not $base) {
            if ($subcommand -eq 'create') {
                # gh pr create sin --base cae al default branch del repo (main) -- bloquear.
                $base = '__missing__'
            } else {
                # gh pr edit sin --base no toca la rama base -- fuera de alcance.
                return $null
            }
        }
    }

    if ($base -eq 'develop') { return $null }
    if ($base -eq 'main' -and $head -eq 'develop') { return $null }

    $reason = "pr-base-guard: 'gh pr $subcommand' bloqueado -- base '$base' fuera de develop (unica excepcion: base=main + head=develop, release promote). Ver agents/github.md."
    return @{ decision = 'block'; reason = $reason }
}

# Punto de entrada publico: evalua cada invocacion 'gh pr ...' de un comando compuesto por
# separado (ver Split-ShellSegments) y bloquea si CUALQUIERA de ellas viola la regla.
function Test-PrBaseGuard {
    param([string]$Command)
    foreach ($segment in (Split-ShellSegments -Command $Command)) {
        $result = Test-PrBaseGuardSegment -Command $segment
        if ($result) { return $result }
    }
    return $null
}

# --- Punto de entrada (solo al ejecutar directamente, no al dot-source para tests) ---
if ($MyInvocation.InvocationName -ne '.') {
    $input_json = $null
    try {
        $raw = [Console]::In.ReadToEnd()
        $input_json = $raw | ConvertFrom-Json
    } catch {
        Write-GuardLog "FAIL-OPEN: No se pudo parsear stdin como JSON ($($_.Exception.Message))."
        exit 0
    }

    $command = ""
    if ($input_json.tool_input.command) {
        $command = $input_json.tool_input.command
    }

    if (-not $command) { exit 0 }

    $result = Test-PrBaseGuard -Command $command
    if ($result) {
        $response = @{ decision = $result.decision; reason = $result.reason } | ConvertTo-Json -Compress
        Write-Output $response
        Write-GuardLog "BLOCK: $($result.reason)"
        exit 2
    }

    exit 0
}
