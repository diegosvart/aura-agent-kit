# Registro de ADRs

> Índice de Architecture Decision Records del harness. Cada ADR captura una decisión, su
> problema y las alternativas descartadas — el residuo permanente de un spec efímero
> (`docs/aura/specs/`, gitignored). Ver `docs/aura/adr/ADR-TEMPLATE.md` para el formato.

| # | Título | Fecha | Estado | Área |
|---|--------|-------|--------|------|
| [001](ADR-001-task-checkpoint.md) | Protocolo de checkpoint mid-session tras cerrar una unidad de trabajo | 2026-05-14 | accepted | harness |
| [002](ADR-002-adr-en-finish-branch.md) | Integrar escritura de ADR en el flujo de finish-branch | 2026-08-01 | accepted | harness |
| [003](ADR-003-politica-versionado-artefactos.md) | Política de versionado de artefactos generados por el agente | 2026-08-01 | accepted | harness |
| [004](ADR-004-session-start-detecta-prs-abiertas.md) | session_start.md consulta PRs abiertas contra GitHub, no solo estado local | 2026-08-04 | accepted | harness |
| [005](ADR-005-superficie-reportes-observability.md) | Exponer reportes de observability en session_start y al cerrar el loop | 2026-08-04 | accepted | harness |
| [006](ADR-006-eliminar-pr-chore-bookkeeping.md) | Eliminar PRs chore de bookkeeping — Engram como memoria primaria real | 2026-08-17 | accepted | harness |
| [007](ADR-007-repo-integrity-manifest.md) | Manifest estático para el check de integridad de archivos del repo | 2026-08-18 | accepted | harness |
| [008](ADR-008-plugin-nativo-claude-code.md) | Registrar aura-agent-kit como plugin nativo de Claude Code | 2026-09-01 | accepted | harness |
| [009](ADR-009-canal-unificado-actualizacion-harness.md) | Unificar aplicación de actualización del harness entre canal submodule y plugin | 2026-09-02 | accepted | harness |
| [010](ADR-010-agent-browser-e2e-testing.md) | Incorporar agent-browser como capability de testing E2E/headless | 2026-09-02 | accepted | harness |
| [011](ADR-011-los-7-pilares-del-harness.md) | Los 7 Pilares del harness como registro permanente | 2026-09-14 | accepted | harness |
| [012](ADR-012-gate-de-merge-para-prs-de-release.md) | Gate de método de merge para PRs de release (pr-merge-gate) | 2026-12-02 | accepted | harness |

## Estados posibles

- `proposed` — decisión propuesta, aún no implementada
- `accepted` — decisión tomada e implementada
- `superseded` — reemplazada por un ADR posterior (referenciar cuál)
- `deprecated` — ya no aplica, sin reemplazo directo
