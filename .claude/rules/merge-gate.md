---
paths:
  - ".claude/hooks/pr-merge-gate*"
  - ".claude/hooks/gh-pr-parse.ps1"
---

# Merge Gate — método de merge de PRs de release

Hook `.claude/hooks/pr-merge-gate.ps1` (PreToolUse, `Bash` y `PowerShell`, timeout 15 s). Detalle y
decisiones: `docs/aura/adr/ADR-012-gate-de-merge-para-prs-de-release.md`.

## Qué bloquea (exit 2, motivo por stdout y stderr)

- **R1:** `gh pr merge` de `release-promote` (base `main`, head `develop`) o `sync-back` (base
  `develop`, head `chore|fix/sync-back-*`) sin exactamente `--merge`/`-m`. Squash o rebase rompen
  la ancestría del tag en `develop`. Siguiente paso: repetir con `--merge`.
- **R4:** `--admin` en cualquier PR. **`--auto`** en PRs `standard`.
- **R0:** vías alternativas: `gh api` no-GET a `pulls/N/merge` o `merges`, y GraphQL con
  `mergePullRequest`/`enablePullRequestAutoMerge` o con la consulta fuera del comando
  (`query=@archivo`, `--input`). Usar `gh pr merge` para que el gate aplique.
- Un PR que no se resuelve (gh falla, timeout, deadline de 12 s) bloquea si el comando es `gh`.

## Bypass

- **Nivel 0:** el dueño mergea fuera del agente (UI o su terminal). Siempre disponible.
- **Nivel 2:** exportar `AURA_GATE_BYPASS=<motivo, mínimo 10 caracteres>` **antes** de iniciar
  Claude Code. Saltea R1, R4 y `--auto`, **no R0**. Escrito dentro del comando se ignora.
- Cada bypass queda como `gate-bypass` y cada bloqueo como `gate-block` en
  `.agent/memory/observability/process-errors.jsonl`. Un bypass aprobado no es un error del agente.
- Reversa: quitar el hook de ambos `settings.json`.

## Cobertura

| Cubre | No cubre |
|---|---|
| `gh pr merge` directo, con comillas u ofuscación | UI y terminal del dueño (nivel 0) |
| `gh api` de merge y GraphQL por texto | `git push origin HEAD:develop` (refspec) |
| `--admin`, `--auto`, método en promote/sync-back | Scripts, `bash -c`, `curl`; `gh.exe` o ruta absoluta |

**Residuos:** timeout del cliente, crash o ausencia de `pwsh` (el gate no corre); editar el hook,
`settings.json` o su bloque `env`; línea de heredoc que empieza literalmente por `gh pr merge`.
El agente no toca la protección de rama: solo la muestra como comando y espera al dueño.
