---
adr: 012
title: Gate de método de merge para PRs de release (pr-merge-gate)
date: 2026-12-02
status: accepted
area: harness
---

# ADR-012: Gate de método de merge para PRs de release (pr-merge-gate)

## Problema

El método de merge de los PRs de release (promote `develop` → `main` y sync-back `main` →
`develop`) depende de que alguien elija "Create a merge commit". Con squash o rebase el tag deja de
ser ancestro de `develop` y `git describe` en los consumidores reporta una versión vieja. Hoy la
única defensa es `skills/repo-integrity/scripts/check-release-drift.sh`, que corre en
`session_start` y detecta tarde (no previene).

## Contexto

- Issue #394, parte 1 del Epic #392 (gate duro de review y merge-method). Autocontenido: no depende
  de la evidencia de review ni del bypass interactivo `ask`.
- Incidente real, release v2.7.0: PR #241 (promote) y PR #242 (sync-back) se mergearon como squash;
  el tag quedó fuera de la ancestría de `develop` hasta el PR #243 (merge commit, 2 parents).
- Línea base re-medida el 2026-12-02 con `gh` y `git rev-list --parents`: de 9 sync-backs desde
  v2.3.0 (#152, #165, #185, #195, #222, #242, #314, #401, #415) 1 salió squash (#242), los otros 8
  con merge commit; #243 es el rehacer. Integraciones first-parent de `develop`: 202 merge commits
  vs. 48 single-parent. Protección de `develop`/`main`: 0 approvals, `enforce_admins: false`, sin
  status checks, merge/squash/rebase permitidos.
- **Camino causal de la línea base (verificado):** los PRs #241 y #242 figuran como `mergedBy:
  diegosvart` (la cuenta del dueño, la misma que usa `gh` dentro de las sesiones del agente), con
  merge commit de un solo padre y subject `... (#241)` / `... (#241) (#242)` (forma de squash de
  GitHub, committer `GitHub`). La API no distingue botón de la UI de `gh pr merge`. El
  `project-log.md` del 2026-09-06, escrito en esa sesión, atribuye el squash al botón de merge de
  GitHub ("no controla qué botón de merge usa GitHub"). Conclusión: el hook solo cubre el camino
  del agente; si el desvío vuelve a ocurrir por la UI, lo detecta `cut-release.sh verify` y lo
  previene en parte la línea "Mergear con" del cuerpo del PR. El log INFO de cada `gh pr merge`
  (`.claude/hooks/pr-merge-gate.log`) permite medir qué fracción de los merges pasa por el agente.

## Decisión

Hook `PreToolUse` `.claude/hooks/pr-merge-gate.ps1` (matchers `Bash` y `PowerShell`, timeout 15 s),
registrado en `.claude/settings.json`, `integrations/claude-code/settings.json` y, para
consumidores, en `skills/harness-update/scripts/apply-update.sh`. Reglas (`.claude/rules/merge-gate.md`
tiene el resumen operativo):

- **Clasificación:** `release-promote` (base `main`, head `develop`), `sync-back` (base `develop`,
  head `(^|/)(chore|fix)/sync-back-`), `standard` (el resto). Se resuelve con
  `gh pr view --json number,state,baseRefName,headRefName,headRefOid`; un PR no `OPEN` no se gatea.
- **R1:** en `release-promote` y `sync-back` el comando lleva exactamente `--merge`/`-m`; los flags
  cortos agrupados se expanden por letra (`-ds` es squash). Sin flag de método también bloquea.
  `--merge --auto` se permite en estos dos tipos.
- **R4:** `--admin` bloquea siempre. **`--auto`** bloquea en `standard` (el gate evalúa al encolar y
  no ve los commits posteriores).
- **R0 (formas cubiertas):** `gh api` con método efectivo distinto de GET hacia
  `repos/<o>/<r>/pulls/<n>/merge` o `repos/<o>/<r>/merges` (método efectivo: `-X`/`--method`,
  `--method=`, `-XPUT`; si no, POST con `-f`/`-F`/`--field`/`--raw-field`/`--input`, GET sin campos;
  endpoint con barra inicial, URL completa o placeholders); `gh api graphql` con `mergePullRequest` o
  `enablePullRequestAutoMerge` en el texto; `gh api graphql` con la consulta fuera del comando
  (`query=@archivo`, `-F query=@...`, `--input`), que no es inspeccionable. Un `gh api` GET no se
  toca. Fuera de alcance: una consulta GraphQL construida por expansión del shell. Ronda 2 del
  PR #421: un `gh api` no-GET cuyo endpoint se arma por expansión (`EP=...; gh api -X PUT "$EP"`)
  y puede terminar en la ruta de merge (expansión al final o literal `merge`/`merges`) también
  bloquea; `gh alias set` con definición que menciona `merge` o lleva expansión, y `gh alias
  import`, bloquean (un alias puede esconder `pr merge`).
- **Alcance de `gh pr merge`:** `--repo`/`-R` hacia otro repo que el `origin` queda fuera. El valor
  se normaliza antes de comparar (se quitan esquema, usuario, host, `.git` y barras finales; sin
  distinguir mayúsculas; acepta `owner/repo`, `host/owner/repo`, URL https/ssh, `git@host:o/r`, `-R=`
  y `-Rvalor`): `-R github.com/<origin>` NO saltea el gate. Un `-R` con expansión no se puede
  comparar y el gate aplica. `-A/--author-email` consume su valor; los booleanos con `=`
  (`--merge=false`, `-s=true`) se interpretan como cobra/pflag.
- **Bypass.** Nivel 0: el dueño mergea fuera del agente (UI o su terminal). Nivel 2:
  `AURA_GATE_BYPASS=<motivo, >= 10 caracteres>` en el entorno antes de iniciar Claude Code; saltea
  R1, R4 y `--auto`, no R0; escrito dentro del comando se ignora y el mensaje lo aclara. Nivel 1
  (`ask`) no entra: depende de un spike manual sobre `permissionDecision:"ask"`.
- **Registro:** cada bypass agrega `gate-bypass` y cada bloqueo `gate-block` a
  `.agent/memory/observability/process-errors.jsonl` (esquema de `log-process-error.sh`, UTF-8 sin
  BOM, `session_id` del JSON de stdin). Ambos tipos entran a la taxonomía cerrada de
  `log-process-error.sh` y de `.aura/rules/process-error-log.md`; un bypass aprobado por el humano no
  es un error del agente. Limitación: `log-process-error.sh` usa `CLAUDE_SESSION_ID` y el hook el
  `session_id` de stdin; pueden no coincidir y `check-process-errors.sh` agrupa por `session_id`.
- **Fail-closed robusto:** todo el procesamiento va en `try/catch`; una excepción, un timeout de
  `gh` (8 s por llamada, `min(8 s, restante)`), el deadline global de 10 s (el arranque de `pwsh`,
  ~1,5 s, y las llamadas a git no entran en el cronómetro; con 12 s se podía pasar de los 15 s del
  cliente, que entonces hace fail-open) o una librería faltante bloquean con exit 2 y el motivo por
  stdout y stderr (con exit 2 el agente ve stderr). Cada target se resuelve una vez. Fail-open solo
  con stdin ilegible.
- **Criterio de evaluación (ronda 2 del PR #421, invierte el de la ronda 1):** las reglas corren
  solo si la palabra-comando del segmento es `gh` (con subcomando `pr merge`, `api` o `alias`, o
  indeterminado), un lanzador conocido (`bash/sh/pwsh -c`, `xargs`, `nohup`, `timeout`, `env`,
  `sudo`, `&`, `eval`, `Start-Process`, `iex`) o una palabra de control (`if`, `do`, `for`,
  `ForEach-Object`, `{`), o si la palabra queda indeterminada por expansión (`$G pr merge`). Los
  comandos de texto (`grep`, `rg`, `git`, `echo`, `cat`, `Select-String`, prosa de heredoc o de
  `--body`) se saltean: `rg "gh pr merge"` ya no resuelve el PR de la rama. Se quitan los cuerpos de
  heredoc y de here-string `@'...'@` entregados a comandos de texto (si el receptor es un lanzador,
  el cuerpo se evalúa). Las sustituciones ejecutables (`$(...)`, `<(...)`, y backticks solo en la
  herramienta `Bash`; en `PowerShell` el backtick es escape) se evalúan recursivamente aun dentro de
  un comando de texto. Con gh, lanzador o indeterminada, un PR sin resolver bloquea (fail-closed),
  y un target con variable o sustitución (`$N`, `$(cat n)`, `{}` de `xargs`) se trata como sin
  resolver sin llamar a gh: el motivo pide usar el número literal.
- **Pre-filtro:** sobre el texto sin comillas, backtick ni backslash (`merge`, `api`, `graphql` o
  `alias`); con `$` o backtick presentes no se descarta aunque falte la palabra `gh`
  (`$G pr merge ...`).
- **`cut-release.sh verify <owner>/<repo> <version>`:** reusa `check-release-drift.sh` con
  `MAIN_REF=origin/main DEVELOP_REF=origin/develop`; falla si hay DRIFT, falta el tag o
  `git describe --tags --abbrev=0 origin/develop` no es la versión. Paso 4b obligatorio del release.
  Los cuerpos de los PRs de release se generan con `--body-file`, las 5 secciones y "Mergear con".
- **Hipótesis P4 (acotada a este issue).** Si `gh pr merge` de PRs de release pasa por un hook que
  exige `--merge` y `verify` comprueba la ancestría tras el sync-back, los próximos releases no
  rompen la ancestría del tag por el método de merge. Métrica: releases con el tag no ancestro de
  `develop` tras el sync-back (objetivo 0), falsos positivos del hook (objetivo 0), bloqueos
  (`gate-block`) y bypass (`gate-bypass`) registrados. **Muestra: 6 releases completos** (con 3 la
  probabilidad de observar 0 fallos sin efecto es 63 %), con tope de 90 días para declararla "no
  evaluable". Reversa: 1 o más falsos positivos que traben un release legítimo sin salida clara, o 3
  o más bypass en 10 sesiones, se quita el hook de ambos `settings.json`. Salvaguarda
  (`.aura/rules/subagent-dispatch.md`): una muestra chica no autoriza endurecer ni extender el
  enforcement. Registrada en Engram con `topic_key: harness/review-gate`.

## Alternativas descartadas

- **Extender `pr-base-guard.ps1`** — mezcla responsabilidades y su fail-open contradice el fail-closed
  necesario.
- **Dot-source de `pr-base-guard.ps1` desde el hook nuevo** — acopla hooks y choca con
  `Get-OriginRepoSlug` (también lo define `git-guard.ps1`); se movieron las funciones compartidas a
  `gh-pr-parse.ps1` en un commit de refactor puro.
- **Método de merge estricto en todo el repo** — cambia la forma de trabajo de todos los PRs; es
  decisión del dueño.
- **Nivel 1 (`ask`) sin spike** — si el cliente ignora `ask`, el hook sale con exit 0 y cualquiera
  anula el gate sin humano.
- **Permitir `--auto` en `standard`** — el gate evalúa al encolar y no ve los commits posteriores.
- **Reimplementar `merge-base --is-ancestor` en `verify`** — dos fuentes que divergen.
- **Modo advisory como reversa** — no tiene diseño ni tests; la reversa es quitar el hook.
- **Que `CLAUDE.md` importe `merge-gate.md`** (decisión del dueño, 2026-12-02) — la regla se carga
  bajo demanda desde la fila del router y lleva `paths:` para no sumar al contexto siempre cargado;
  `merge-gate.md` queda en 3 500 B o menos y el detalle vive aquí.

## Consecuencias

- Mergear un PR de release con el método equivocado deja de ocurrir por omisión del agente; un
  desvío exige una acción deliberada y queda registrado.
- No promete imposibilidad. **No cubre:** la UI y la terminal del dueño (nivel 0); `git push origin
  HEAD:develop` por refspec (issue aparte del Epic #392); scripts, `bash -c`, `curl` o cualquier
  ejecución que oculte el comando al hook; invocaciones que `Find-SegmentInvocation` no reconoce
  (`gh.exe` o ruta absoluta); editar el hook, `settings.json` o su bloque `env` (`Edit(**)` está
  permitido: recomendación "Ask First" de `permissions.ask` para
  `Edit(.claude/settings*.json)` y `Edit(.claude/hooks/pr-merge-gate*)`, no incluida en este
  cambio); timeout del cliente, crash o ausencia de `pwsh`.
- **Residuos de la ronda 2:** (1) un alias de `gh` ya existente en `~/.config/gh/config.yml`
  (`gh m 241`): el gate bloquea crear el alias pero no lee la configuración; (2) intérpretes que no
  son shell (`python -c`, `node -e`, `make`, `just`, `git -c alias.x=!...`) y `Start-Process gh
  -ArgumentList "pr merge ..."`: no son comando de texto ni lanzador reconocido; (3) una palabra
  de texto con `pr merge` sin `gh` delante no se evalúa (decisión de la inversión de criterio: el
  costo es no cubrir un lanzador desconocido, el beneficio es no trabar `rg`, `grep`, `git log
  --grep`); (4) un comando de texto con `pr merge` y PR sin resolver se permite.
- "Enforcement duro real" requiere un status requerido más protección de rama (otro issue del
  Epic) y aun así `enforce_admins: false` lo puede saltar un admin. Este ADR entrega prevención
  contra la omisión del agente, no contra el desvío deliberado de quien controla el entorno.
- El agente no ejecuta `apply-branch-protection.sh --require-checks` ni `gh api PUT
  branches/*/protection`; `required_approving_review_count` sigue en 0 y `enforce_admins` en
  `false`.

## Archivos afectados

- `.claude/hooks/gh-pr-parse.ps1` — funciones compartidas movidas de `pr-base-guard.ps1`
  (`Get-MergeTarget` ahora reconoce `-R`, `-t`, `-b`, `-F` con `-cin`)
- `.claude/hooks/pr-merge-gate.ps1`, `.claude/hooks/pr-merge-gate.Tests.ps1` — hook y suite
- `.claude/hooks/pr-base-guard.ps1` — dot-source de `gh-pr-parse.ps1`
- `.claude/settings.json`, `integrations/claude-code/settings.json`,
  `skills/harness-update/scripts/apply-update.sh` — registro del hook
- `.claude/rules/merge-gate.md`, `protocols/router.md`, `AGENTS.md`,
  `skills/repo-integrity/manifest.txt` — regla bajo demanda
- `skills/agentic-dev-loop/scripts/cut-release.sh` y su suite, `skills/repo-integrity/scripts/check-release-drift.sh`
  y su suite — `verify` y bodies de release
- `skills/observability/scripts/log-process-error.sh` y su suite, `.aura/rules/process-error-log.md` —
  tipos `gate-bypass` y `gate-block`
- `agents/github.md`, `README.md`, `QUICKSTART.md` — documentación
