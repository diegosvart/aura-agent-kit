# gh-pr-parse.ps1 -- funciones compartidas de parseo de 'gh pr ...' para los hooks PreToolUse
# (pr-base-guard.ps1, pr-merge-gate.ps1). Solo define funciones; no tiene punto de entrada.
# Depende de shell-quoting.ps1 (Get-SegmentCommandInfo), que el hook consumidor debe cargar antes.
# Issue #394, commit I0: movidas desde pr-base-guard.ps1 sin cambiar logica.

# Devuelve TODOS los valores de un flag (--name valor, --name=valor, y el corto si existe), leidos
# del texto depurado Y de los tokens ya sin comillas del segmento. La union es fail-closed: un valor
# que solo ve uno de los dos caminos (ej. una carga dentro de bash -c, o un flag partido con
# comillas) igual cuenta.
function Get-CommandFlagValues {
    param([string]$Command, [string]$FlagName, [string]$ShortName, [string[]]$Tokens = @())
    $values = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Command, "--$FlagName(?:\s+|=)(""[^""]*""|'[^']*'|\S+)")) {
        $values.Add($m.Groups[1].Value.Trim('"').Trim("'"))
    }
    for ($k = 0; $k -lt $Tokens.Count; $k++) {
        $tok = $Tokens[$k]
        if ($tok -ceq "--$FlagName" -or ($ShortName -and $tok -ceq "-$ShortName")) {
            if (($k + 1) -lt $Tokens.Count) { $values.Add($Tokens[$k + 1]) }
        } elseif ($tok.StartsWith("--$FlagName=", [System.StringComparison]::Ordinal)) {
            $values.Add($tok.Substring($FlagName.Length + 3))
        }
    }
    return $values.ToArray()
}

function Get-OriginRepoSlug {
    try {
        $url = (git remote get-url origin 2>$null)
        if (-not $url) { return $null }
        if ($url -match '[:/]([^/:]+)/([^/]+?)(\.git)?$') {
            return "$($Matches[1])/$($Matches[2])"
        }
    } catch {
        # sin remoto resoluble -- tratado como "no se pudo determinar", ver Test-PrBaseGuard
    }
    return $null
}


# Extrae el target posicional de 'gh pr merge' (numero de PR, URL o rama) saltando flags que
# preceden al positional -- 'gh pr merge --squash 123' debe resolver el PR 123, no la rama
# actual (code-review PR #233). Solo los flags de $valueFlags consumen el token siguiente;
# el resto (--squash, --merge, --rebase, --auto, --admin, --delete-branch, etc.) son booleanos.
# Los cortos con valor (-R, -t, -b, -F, -A) se comparan con -cin (sensible a mayusculas): -r es
# --rebase y -s es --squash, booleanos que no deben consumir el target (Issue #394, G31).
function Get-MergeTarget {
    param([string]$Segment, [string]$BareText)
    $valueFlags = @('repo', 'subject', 'body', 'body-file', 'match-head-commit', 'author-email', 'R', 't', 'b', 'F', 'A')
    $tokens = @((Get-SegmentCommandInfo -Segment $Segment).Argv)

    $mergeIdx = -1
    for ($k = 1; $k -lt $tokens.Count; $k++) {
        if ($tokens[$k] -eq 'merge' -and $tokens[$k - 1] -eq 'pr') { $mergeIdx = $k; break }
    }
    if ($mergeIdx -eq -1 -and $BareText) {
        $tokenMatches = [regex]::Matches($BareText, '"[^"]*"|''[^'']*''|\S+')
        $tokens = @($tokenMatches | ForEach-Object { $_.Value.Trim('"').Trim("'") })
        for ($k = 1; $k -lt $tokens.Count; $k++) {
            if ($tokens[$k] -eq 'merge' -and $tokens[$k - 1] -eq 'pr') { $mergeIdx = $k; break }
        }
    }
    if ($mergeIdx -eq -1) { return $null }

    $j = $mergeIdx + 1
    while ($j -lt $tokens.Count) {
        $tok = $tokens[$j]
        if ($tok -match '^--?([A-Za-z-]+)') {
            if ($tok -notmatch '=' -and ($Matches[1] -cin $valueFlags)) { $j += 2; continue }
            $j += 1
            continue
        }
        return $tok
    }
    return $null
}
