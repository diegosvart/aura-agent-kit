# Observabilidad — Acceso a Datos de Uso/Tokens y Métrica de Esfuerzo

> **Propósito:** documentar dónde vive el dato real de consumo (tokens, tool calls,
> duración) de una sesión de Claude Code, y qué métrica usar para medir esfuerzo/trabajo de
> forma objetiva — para evaluar el desempeño del harness (¿un cambio de skill/protocolo
> redujo el costo real de una tarea repetida?), no solo su resultado cualitativo.
> **Origen:** investigación puntual en `crawler-mcp-diagram` (2026-08-03), documentada acá
> porque aplica a cualquier proyecto que use este harness, no solo a ese repo.

---

## Las 4 capas de acceso al dato

| Capa | Qué da | Cómo acceder | Cuándo usarla |
|---|---|---|---|
| **`/usage`** (comando interactivo) | % de límite de plan consumido, breakdown por subagent-type y por MCP server, ventana de 24h | Solo TUI — **sin flag de exportación a JSON documentado** | Chequeo rápido manual, no para análisis programático |
| **JSONL crudo por sesión** | `usage.input_tokens` / `output_tokens` / `cache_creation_input_tokens` / `cache_read_input_tokens` por mensaje, más el modelo usado | `~/.claude/projects/<proyecto>/<sessionId>.jsonl` — requiere parseo manual (jq/python) | Análisis retrospectivo puntual de una sesión específica |
| **OpenTelemetry (oficial)** | Métricas `claude_code.token.usage` y `claude_code.cost.usage`, exportables a cualquier colector OTLP (Prometheus, Grafana, etc.) | `CLAUDE_CODE_ENABLE_TELEMETRY=1` + `OTEL_METRICS_EXPORTER=otlp` (o `prometheus`/`console`) vía variables de entorno o `settings.json` → `env`. Ver `code.claude.com/docs/en/monitoring-usage.md` | **Ruta oficial** para dashboards/alertas/análisis agregado continuo |
| **`<usage>` de `task-notification`** | `subagent_tokens`, `tool_uses`, `duration_ms` por agente lanzado dentro de la sesión actual | Ya viene en cada notificación de finalización de un agente — no requiere configuración | Medir el costo de **una tarea/issue específico** dentro de una orquestación, sin salir de la sesión |

`~/.claude/stats-cache.json` existe pero solo trae actividad diaria agregada
(`messageCount`/`sessionCount`/`toolCallCount`) — **no trae tokens**, no sirve para esto.

**No hay** (a la fecha de esta investigación) una herramienta community/oficial documentada
tipo "ccusage" mencionada en la documentación de Claude Code — la ruta oficial para consumo
programático es OTEL.

---

## Métrica de esfuerzo recomendada

Tokens totales por sí solos son un proxy ruidoso: `cache_read_input_tokens` puede dominar el
total sin reflejar trabajo nuevo (es contexto reusado desde cache, no razonamiento nuevo).

**Recomendación: métrica compuesta de 3 ejes, no un solo número:**

1. **`output_tokens`** (o `subagent_tokens` si se usa el dato de `task-notification`, que ya
   es un agregado razonable) — proxy principal de "cuánto generó" el agente.
2. **`tool_uses`** — proxy de cuántas acciones reales tomó (lecturas, ediciones, comandos).
   Dos tareas con tokens similares pero `tool_uses` muy distinto probablemente tienen
   complejidad real distinta.
3. **`duration_ms`** — desempate terciario, útil para detectar tareas que se estancaron
   (duración alta con tokens/tool_uses bajos = señal de bloqueo, no de trabajo).

**Uso concreto:** al comparar "¿este cambio de skill redujo el costo de esta tarea
repetida?", comparar los 3 ejes antes/después — no solo el total de tokens. Ver
`agents/complexity-tiering.md` para cómo esto informa la elección de tier de modelo.

---

## Medición de lecturas (`measure-file-reads.sh`, Issue #395)

`/usage` y `sessions.jsonl` miden lo que **genera** el agente; no dicen cuánto **entra** por
`Read`. `skills/observability/scripts/measure-file-reads.sh` lo estima a partir de un
transcript (`~/.claude/projects/<proyecto>/<session_id>.jsonl`):

```
bash skills/observability/scripts/measure-file-reads.sh <transcript.jsonl>
```

Se corre desde Git Bash (no desde el relay de WSL), solo escribe a stdout/stderr y no está
cableado a hooks. Salida, una línea por dato y en este orden:

| Línea | Significado |
|---|---|
| `READ <tokens> <n> <ruta>` | por archivo, tokens descendentes |
| `TOTAL_READ_TOKENS_EST` / `REREAD_TOKENS_EST` | total y suma de las lecturas 2+ del mismo `file_path` |
| `LIFECYCLE_PROTOCOL_TOKENS_EST` | `session_start*`, `session_end*`, `task_start` |
| `SESSION_START_READ` / `SESSION_END_READ` | `<tokens> <n_lecturas>` de `session_start.md` / `session_end.md` |
| `ANNEX_READS <ruta> <n>` | lecturas de `session_start_*.md` / `session_end_*.md` |
| `ANNEX_TRIGGER_STATS` | `hook_json`, `harness_update_available`, `repo_integrity_nonempty` del JSON del hook de inicio |
| `AGENT_PROMPTS <n> <mediana>` | llamadas a `Agent` y mediana de caracteres de su `prompt` |
| `READ_BEFORE_DELEGATE <n>` | `Agent` cuyo prompt nombra un archivo ya leído/escrito (indicador, no veredicto) |
| `CALLS ...` | `mem_context`, `mem_get_observation`, `mem_session_summary`, escrituras de `current-session.json`, `session-end-gather.ps1` |
| `FINDING ANNEX-TRIGGER-WITHOUT-READ: <anexo> (...)` | el protocolo menciona un anexo, su disparador está activo y no se leyó |

**Limitaciones:**

- `tokens_est = floor(caracteres del tool_result / 4)` por lectura: es un **límite inferior**
  (sin overhead de formato ni imágenes) y no equivale a lo que muestra `/context`. El factor
  real bytes/token de resultados de `Read` se calibra con la medición manual M0 del Issue #395
  (sesión interactiva con `/context`), no con este script.
- El `Read` tiene un tope por llamada (se observó un corte a 25.000 tokens): una lectura
  truncada se mide truncada.
- `ANNEX_TRIGGER_STATS` solo mira texto inyectado (ni mensajes del asistente ni resultados de
  herramientas): los protocolos nombran esas claves en su prosa y un `Read` de ellos
  marcaría siempre `hook_json=present`. Sin hook en el transcript sale `absent`.
- Las líneas `api-request*` del transcript duplican el contenido y se ignoran; el
  `tool_result` se asocia por `tool_use_id` aunque venga escrito antes que su `tool_use`.
- Un `Read` sin `tool_result` no se cuenta. `python3` ausente o stub de la tienda de Windows
  termina con `ERROR: python3 no disponible` (exit 1), igual que un transcript vacío o inexistente.
- La salida lleva rutas reales: nunca versionarla ni publicarla tal cual (repo público). Para
  informar una baseline, solo agregados numéricos (`.claude/rules/sensitive-data-safety.md`).

---

## Dónde va la evidencia de cada caso real

Este doc es referencia estable — no un log. **No agregar acá números de sesiones
concretas.** La evidencia de un caso real (tokens/tool_uses/duration de un bloque de
trabajo específico) va en el `docs/aura/experiments/` del proyecto que la generó (local,
gitignored por diseño — ver `skills/auto-research/SKILL.md`), no en este archivo
compartido entre todos los proyectos que consumen el harness. Ejemplo de ese patrón:
`crawler-mcp-diagram` documentó su propio caso (bloque de 11 issues Cash Flow,
2026-08-03) en `docs/aura/experiments/2026-08-04-tiering-fuera-del-loop.md` de ese repo,
no acá.

---

## Checklist de auditoría de consumo en un proyecto consumidor

Antes de asumir que un proyecto consumidor "ya sigue las reglas del harness" porque su
documentación las menciona, correr este checklist — cada punto se detectó con evidencia real en
al menos un proyecto consumidor, no es especulativo (`.agent/memory/plans/2026-08-25-optimizar-tokens-proyectos-consumidores.md`).

1. **Versión del harness al día.** `git -C .aura fetch origin && git -C .aura log HEAD..origin/main --oneline`.
   Si hay commits pendientes, ninguna corrección de harness aplicada en otro proyecto llega al
   consumidor hasta actualizar el submódulo. Chequeo trivial, siempre primero.

2. **`current-session.json` — patrón ADR-006 completo, no a medias.** No basta con que
   `.gitignore` lo mencione: correr `git ls-files .agent/memory/current-session.json` en el
   proyecto consumidor. Si devuelve la ruta, sigue trackeado — la exclusión es un no-op y el
   archivo se sigue commiteando en cada cierre de sesión. Requiere `git rm --cached` explícito,
   una vez.

3. **Agentes especializados definidos vs. usados de verdad.** Un proyecto puede tener agentes
   dedicados en `.claude/agents/` y una matriz de delegación documentada — y aun así la sesión
   activa correr todo inline. Este gap no se detecta leyendo documentación, solo mirando el
   historial real de tool-calls de la sesión (o el reporte de `process-session.sh` si está
   wired, punto 5). Señal concreta: ¿el test runner del proyecto corrió vía `Bash` directo en la
   sesión principal, habiendo un agente dedicado a exactamente eso?

4. **Documentación de convenciones duplicada.** Si la misma regla (convención de commits, flujo
   de ramas) aparece completa en 3+ archivos que se cargan siempre en contexto (no on-demand),
   cada sesión paga ese costo fijo aunque la tarea no lo necesite. Buscar duplicación real
   (mismo contenido, no solo mismo tema), no solo referencias cruzadas.

5. **Instrumentación de medición.** Sin `skills/observability/` wired (captura de
   `session_id`/`transcript_path` + `process-session.sh`), cualquier afirmación de "esto bajó el
   consumo" es percepción, no dato. No bloqueante desde el día uno, pero si el proyecto va a
   iterar varias veces sobre optimización de contexto, wire-earlo temprano paga solo.
