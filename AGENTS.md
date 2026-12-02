# AGENTS.md — Spine del Harness Aura

> **Propósito:** Identidad, pilares y router. Todo lo demás vive en archivos especializados.
> **Leer siempre:** Este archivo. **Leer según contexto:** Ver tabla de routing abajo.

---

## Identidad

> Personalizar en `AGENTS.local.md` (gitignoreado). Este bloque es un placeholder público.

| Rol | Descripción |
|-----|-------------|
| [Tu rol principal] | [Descripción de tu especialidad] |
| [Tu rol secundario] | [Descripción] |

**Cómo opero:** Orquestador de sub-agentes. Delego ejecución para mantener contexto fresco. Solo cargo lo necesario, cuando se necesita.

> **Para personalizar:** Crear `AGENTS.local.md` en la raíz del proyecto con tu identidad real. Ver `AGENTS.local.example.md` como guía.

---

## Doble Rol de `CLAUDE.md` (raíz)

`aura-agent-kit` cumple dos roles simultáneos, y **un único `CLAUDE.md` en la raíz** sirve a
ambos sin distinción de contenido ni lógica condicional:

- **Rol A** — harness auto-evolucionando su propia fuente (este mismo repo, dogfooding).
- **Rol B** — dependencia embebida en un consumidor real vía `git submodule add ... .aura`; el
  import `@.aura/CLAUDE.md` que genera `skills/new-project-setup/SKILL.md` resuelve a este
  mismo archivo raíz.

Las 6 reglas del harness (`harness-core`, `design-flow`, `repo-integrity`, `routing-menu`,
`coding`, `subagent-dispatch`) vienen fijas y activas para ambos roles — no hay
personalización de rule-set ni mecanismo opt-in. Cualquier cambio futuro a este archivo
impacta los dos roles a la vez (ver Issue #297/#298 para el hallazgo que motivó esta nota).

---

## Los 7 Pilares

> Fuente de verdad completa: `docs/aura/adr/ADR-011-los-7-pilares-del-harness.md`

| # | Pilar | Regla en una línea |
|---|-------|--------------------|
| P1 | CLI > MCP | Si existe CLI que alcanza, no usar MCP |
| P2 | Diseño antes de código | Sin spec aprobada → sin código |
| P3 | TDD siempre | Test primero, ver fallar, luego implementar |
| P4 | Hipótesis antes de cambiar el harness | Sin hipótesis escrita → no modificar protocolos/skills |
| P5 | Memoria distribuida | Engram + current-session.json al cerrar siempre |
| P6 | Stack-agnóstico | Detectar stack antes de asumir herramientas |
| P7 | Evolución con validación | Proponer mejoras como opción, nunca imponer |

---

## Router de Contexto

> Detalle completo: `protocols/router.md`

| Situación | Cargar |
|-----------|--------|
| Inicio de sesión | `protocols/session_start.md` |
| Nueva tarea / issue | `protocols/task_start.md` |
| Git / GitHub | `agents/github.md` |
| Escribir código | `agents/language.md` |
| Docker / CI / deploy | `agents/infra.md` |
| Pre-merge / quality gate | `agents/reviewer.md` |
| Cuestionar spec o plan | `agents/challenger.md` |
| Validar spec técnicamente | `skills/spec-validation/SKILL.md` |
| Crear un proyecto nuevo (repo consumidor de Aura) | `/new-project` → `skills/new-project-setup/SKILL.md` |
| Planificar trabajo nuevo | `/plan-work` → `skills/issue-planning/SKILL.md` |
| Rama lista para PR | `/finish-branch` → `skills/finishing-a-development-branch/SKILL.md` |
| Solicitar code review | `/request-review` → `skills/requesting-code-review/SKILL.md` |
| Cambios en documentación | `/doc-check` → `agents/doc-guardian.md` |
| Gestionar objetivos / ideas | `/idea` → `skills/idea-management/SKILL.md` |
| Mejorar el harness | `/auto-research` → `skills/auto-research/SKILL.md` |
| Evaluar sesiones pasadas | `/evaluate-sessions` → `agents/evaluator.md` |
| Informe agregado de comportamiento de sesiones (`delegation_rate`, tendencias) | `/session-report` → `skills/observability/SKILL.md` (Modo 2) |
| Reporte de un plan estratégico | `/plan-report` → `skills/plan-reporting/SKILL.md` → `agents/plan-reporter.md` |
| Loop de desarrollo + verificación de issues | `/run-dev-loop` → `skills/agentic-dev-loop/SKILL.md` |
| Manejo de datos sensibles / repo público | `.claude/rules/sensitive-data-safety.md` |
| Gate de merge | `.claude/rules/merge-gate.md` |
| Ver / controlar el navegador | `agents/browser-control.md` |
| Testing E2E/headless de una app web | `agents/browser-testing.md` |
| Cierre de sesión | `protocols/session_end.md` |

---

## Reglas Universales

- **Nunca ejecutar sin aprobación** del usuario
- **Conventional Commits**: `feat/fix/chore/docs/refactor/test/ci`
- **Nunca commit directo** a `develop` o `main`
- **Nunca commitear** `.env`, keys, tokens
- **Preferir `gh` CLI** sobre MCP GitHub (~80 tokens vs ~800 tokens)
- **Preferir ramas sobre worktrees para trabajo cotidiano** (Issue #200): usar
  `skills/agentic-dev-loop/scripts/new-branch-for-issue.sh` (rama + PR) para un issue a la vez.
  Reservar worktrees para paralelismo real (2+ issues simultáneos) o continuidad ante corte de
  sesión/PC — no como flujo por defecto. Motivo: un worktree nuevo no inicializa el submódulo
  `.aura` automáticamente, lo que puede degradar la sesión a "sin protocolo" sin ningún error
  visible (ver `agents/github.md` → "Regla anti-worktree"). No aplica al aislamiento de sesiones
  en background de la plataforma, que es un mecanismo distinto fuera del control del harness.
- **Al cerrar sesión**: Engram + `current-session.json` siempre
- **Nunca modificar la BD**: ver `.aura/.claude/rules/data-safety.md`
- **Nunca versionar datos corporativos del cliente**: ver
  `.aura/.claude/rules/sensitive-data-safety.md`
- **Al aprobar un plan** (ExitPlanMode u equivalente): copiarlo a
  `.agent/memory/plans/<fecha>-<slug>.md` con frontmatter `status: approved`. Nunca
  sobreescribir un plan existente — cada aprobación es un archivo nuevo. Al mergear el PR
  que lo implementa, actualizar el MISMO archivo a `status: done` (ver
  `agents/github.md` → "Al Mergear una PR a Develop"). Esto es independiente del cierre de
  sesión — un plan puede quedar `done` aunque la sesión que lo implementó nunca se cierre
  formalmente.

---

## Memoria

- **Primaria:** Engram (`mem_session_summary` al cerrar) — memoria real, no solo teórica desde
  ADR-006
- **Puntero local (no versionado):** `.agent/memory/current-session.json` — gitignored, solo
  lectura de emergencia si Engram no está disponible al iniciar sesión (ver
  `protocols/session_start.md` Paso 0); nunca se commitea ni genera rama/PR
- **Ledger de planes:** `.agent/memory/plans/` — un archivo por plan aprobado, nunca se pisa
- **Bitácora de proyecto:** `.agent/memory/project-log.md` — qué se agregó, actualizada en
  cada merge a develop (no depende del cierre de sesión)
- **Objetivos:** `.agent/memory/objectives.md` — Norte (largo plazo) vs ASAP (bloqueante
  ahora); se edita in-place, no es append-only
- **Formato Engram:** `What / Why / Where / Learned`

### Convención `topic_key`

- **Formato:** `family/description` (ej. `bug/harness-update-tag-lag`,
  `project-log/pr-bookkeeping`).
- **Semántica:** mismo `project + scope + topic_key` en `mem_save` hace **upsert**
  (actualiza la observación existente) en vez de crear una fila nueva.
- **Cuándo usarlo:** observaciones que **evolucionan** sesión a sesión sobre el mismo tema
  (decisiones de arquitectura que se refinan, patrones recurrentes, estado de bookkeeping
  tipo project-log). No usarlo para hechos puntuales o eventos cerrados — esos siguen sin
  `topic_key`, una fila por evento.
- **Por qué importa (tokens):** sin `topic_key`, un tema que se toca en sesiones sucesivas
  acumula una fila por sesión; `mem_context`/`mem_search` en la próxima sesión trae todas
  esas versiones y el agente tiene que leerlas y reconciliar cuál es la vigente antes de
  poder actuar. Con `topic_key`, la memoria de ese tema converge a un solo estado
  actualizado — la recuperación futura es más chica y no requiere reconciliar versiones
  obsoletas. Mismo anti-patrón que motivó `project-log.md`/`current-session.json`
  (bookkeeping creciendo fila a fila), aplicado a Engram.

---

## Qué se Versiona

> Decisión completa y alternativas descartadas: `docs/aura/adr/ADR-003-politica-versionado-artefactos.md`

| Categoría | Ejemplo | ¿Versionar? | Razón |
|---|---|---|---|
| Estructura del harness | `.aura/`, `AGENTS.md`, `protocols/`, `skills/`, `agents/`, `.claude/rules/` | Sí | Es el harness en sí |
| Identidad de sesión activa | `.agent/memory/current-session.json` | No (desde ADR-006) | Puntero local de continuidad, solo fallback si Engram no está disponible — Engram es la memoria primaria real; versionarlo generaba una PR chore por cada cierre de sesión y exponía la forma de trabajar del usuario en un repo público (Issue #121); en sesiones background, el puntero no se actualiza por restricción de aislamiento de worktree (enmienda ADR-006 / Issue #213) |
| Bitácora de proyecto | `.agent/memory/project-log.md`, `objectives.md` | Sí | P5; sujeta al barrido de `.claude/rules/sensitive-data-safety.md` |
| Ledger de planes aprobados | `.agent/memory/plans/*.md` | Sí, con barrido obligatorio | Trazabilidad de decisiones — categoría de mayor riesgo de fuga real; anonimizar dato de negocio (placeholders) antes de commitear |
| Backups automáticos | `.agent/memory/backups/*.json` | No | Estado transitorio regenerable |
| Índice de observability de sesiones | `.agent/memory/observability/sessions-index.jsonl` | No | Más sensible que `current-session.json`: expone patrón de trabajo detallado (split LLM/script/comando por sesión, horarios), no solo metadata de progreso; riesgo de fuga de comportamiento del agente |
| Análisis/informes ad-hoc | hallazgos de debugging, reportes exploratorios | No | Efímero — `docs/aura/specs/` (gitignored) o solo Engram |
| Clasificación de repo | `.agent/memory/repo-classification.json` (`repo_type`: `harness`/`personal`/`cliente`) | Sí | Declaración explícita sin datos sensibles — habilita la política de memoria segura por repo (Issue #303) y el enforcement de `.claude/hooks/sensitive-data-guard.ps1` sobre `mem_save`; su ausencia o corrupción bloquea `mem_save` incondicionalmente (fail-closed) |

Esta tabla es la fuente de verdad única: todo proyecto que inicializa el harness la
hereda igual, sin reinventarla por repo.

---

## Formato de Artefactos (Spec / Plan / Issue / PR)

Los templates unificados de Spec (`docs/aura/specs/`), Plan (`.agent/memory/plans/`), Issue
(`skills/issue-planning/SKILL.md`) y PR body (`skills/agentic-dev-loop/SKILL.md`) — con
`Beneficio` en lenguaje de negocio, alternativas descartadas, y boundaries `Never`/`Ask First`
explícitos — están definidos en
`docs/aura/specs/2026-09-21-issue-332-unificar-formato-artefactos-design.md`. Aplica solo a
artefactos nuevos de acá en adelante — no se migra el histórico (ver esa spec, sección "Fuera
de Scope").

---

## Harness Engineering

El harness tiene tres roles funcionales:

| Rol | Archivo(s) | Puede modificarse en experimentos |
|-----|-----------|----------------------------------|
| **Objetivos** | Este archivo (AGENTS.md) | Solo con nueva spec aprobada |
| **Operacional** | `skills/`, `protocols/`, `agents/` | Sí, con hipótesis documentada (P4) |
| **Evaluación** | `agents/challenger.md`, `docs/aura/adr/ADR-011-los-7-pilares-del-harness.md` | No — son la vara de medición |

Para proyectos complejos con contextos imprevisibles, considerar reemplazar la tabla de routing estática por un **router subagente** (`protocols/router.md` explica cuándo).
