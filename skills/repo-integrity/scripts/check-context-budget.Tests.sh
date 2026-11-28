#!/usr/bin/env bash
# check-context-budget.Tests.sh — Tests para check-context-budget.sh (Issue #396, Epic #358, C0b)
# TDD: este archivo se escribe ANTES de que exista check-context-budget.sh. Se espera que los
# tests que exigen salida fallen hasta que el script se implemente (fase RED).
#
# Contrato bajo test:
#   Uso: check-context-budget.sh [--strict], cwd en cualquier parte del repo.
#   Lee skills/repo-integrity/context-budget.txt y skills/repo-integrity/protocol-steps.txt
#   (relativos a la raiz del repo). Si falta alguno: sin salida, exit 0 (fail-open).
#   Imprime un hallazgo por linea (OVERSIZE, REREAD-IMPORTED, UNBOUNDED-READ, MISSING-STEP,
#   MISSING-MARKER, ANNEX-UNREFERENCED); sin hallazgos: stdout vacio. Exit 0 siempre salvo
#   con --strict y hallazgos (exit 1).

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

test_count=0
pass_count=0
fail_count=0

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/check-context-budget.sh"
OUTER_DIR="$(mktemp -d)"
REPO="$OUTER_DIR/repo"
trap 'rm -rf "$OUTER_DIR"' EXIT

CFG_BUDGET="$REPO/skills/repo-integrity/context-budget.txt"
CFG_STEPS="$REPO/skills/repo-integrity/protocol-steps.txt"

new_fixture() {
    rm -rf "$REPO"
    mkdir -p "$REPO/protocols" "$REPO/skills/repo-integrity" "$REPO/.claude/rules"
    (
        cd "$REPO" || exit 1
        git init -q
    )
    printf '# sin entradas\n' > "$CFG_BUDGET"
    printf '# sin directivas\n' > "$CFG_STEPS"
}

put() {
    local rel=$1
    local content=$2
    case "$rel" in */*) mkdir -p "$REPO/${rel%/*}" ;; esac
    printf '%s' "$content" > "$REPO/$rel"
}

pad_bytes() {
    printf '%*s' "$1" '' | tr ' ' 'x'
}

check() {
    local test_name=$1
    local expected_output=$2
    local expected_exit=$3
    shift 3

    test_count=$((test_count + 1))
    local output exit_code
    output=$(cd "$REPO" && bash "$SCRIPT_PATH" "$@" 2>&1)
    exit_code=$?

    if [ "$output" = "$expected_output" ] && [ "$exit_code" -eq "$expected_exit" ]; then
        echo -e "${GREEN}✓ PASS${NC} — $test_name"
        pass_count=$((pass_count + 1))
    else
        echo -e "${RED}✗ FAIL${NC} — $test_name"
        echo "  Expected (exit $expected_exit): $expected_output"
        echo "  Got (exit $exit_code): $output"
        fail_count=$((fail_count + 1))
    fi
}

# --- T1: import presente, protocolo sin menciones -> vacio ------------------------------------
new_fixture
put CLAUDE.md $'@AGENTS.md\n'
put AGENTS.md $'# agents\n'
put protocols/session_start.md $'# Session Start\n'
check "T1 sin menciones: vacio, exit 0" "" 0

# --- T2: item de lista cuyo primer token es la ruta ya importada ------------------------------
new_fixture
put CLAUDE.md $'@AGENTS.md\n'
put AGENTS.md $'# agents\n'
put protocols/session_start.md $'# Session Start\n\n- `AGENTS.md` (este archivo, si no se cargo antes)\n'
check "T2 reread (primer token): reporta" \
    "REREAD-IMPORTED: protocols/session_start.md:3: AGENTS.md" 0
check "T2 reread con --strict: exit 1" \
    "REREAD-IMPORTED: protocols/session_start.md:3: AGENTS.md" 1 --strict

# --- T2b: item numerado que empieza con verbo de lectura y contiene la ruta -------------------
new_fixture
put CLAUDE.md $'@AGENTS.md\n'
put AGENTS.md $'# agents\n'
put protocols/session_start.md $'# Session Start\n\n1. Leer contexto (AGENTS.md, current-session.json si existe)\n2. Guardar notas de AGENTS.md aparte\n'
check "T2b reread (verbo de lectura): reporta solo el item que empieza con verbo" \
    "REREAD-IMPORTED: protocols/session_start.md:3: AGENTS.md" 0

# --- T3: misma linea con marca ya importado ---------------------------------------------------
new_fixture
put CLAUDE.md $'@AGENTS.md\n'
put AGENTS.md $'# agents\n'
put protocols/session_start.md $'# Session Start\n\n- `AGENTS.md` (ya importado por CLAUDE.md, no releer)\n'
check "T3 con marca 'ya importado': vacio" "" 0

# --- T4: import entre backticks no cuenta como importado --------------------------------------
new_fixture
put CLAUDE.md $'Leer y ejecutar `@protocols/session_start.md`.\n'
put protocols/session_start.md $'# Session Start\n\n- `protocols/session_start.md`\n'
check "T4 import entre backticks no estaba importado: vacio" "" 0

# --- T5: fila de tabla bajo "Archivos a cargar" ------------------------------------------------
new_fixture
put CLAUDE.md $'# claude\n'
put .claude/rules/x.md $'# regla x\n'
put protocols/router.md $'| Situacion | Archivos a cargar | Trigger |\n|---|---|---|\n| Regla | `.claude/rules/x.md` | trigger |\n'
check "T5 fila de router con regla cargada: reporta" \
    "REREAD-IMPORTED: protocols/router.md:3: .claude/rules/x.md" 0
put protocols/router.md $'| Situacion | Archivos a cargar | Trigger |\n|---|---|---|\n| Regla | `.claude/rules/x.md` | trigger (ya cargado) |\n'
check "T5 con marca en la celda Trigger: vacio" "" 0

# --- T5b: regla con frontmatter paths: no se carga siempre -------------------------------------
new_fixture
put CLAUDE.md $'# claude\n'
put .claude/rules/y.md $'---\npaths:\n  - "src/**"\n---\n# regla y\n'
put protocols/router.md $'| Situacion | Archivos a cargar | Trigger |\n|---|---|---|\n| Regla | `.claude/rules/y.md` | trigger |\n'
check "T5b regla con frontmatter paths: no cuenta como cargada: vacio" "" 0

# --- T6: lectura sin limite de un log -----------------------------------------------------------
new_fixture
printf '@log project-log.md\n' > "$CFG_BUDGET"
put CLAUDE.md $'# claude\n'
put protocols/session_start.md $'# Session Start\n\nLeer en paralelo:\n- `.agent/memory/project-log.md` (si existe) — que se agrego\n'
check "T6 log leido sin limite: reporta" \
    "UNBOUNDED-READ: protocols/session_start.md:4: project-log.md" 0

# --- T6b: el log mencionado en medio de la frase no se marca -----------------------------------
new_fixture
printf '@log project-log.md\n' > "$CFG_BUDGET"
put CLAUDE.md $'# claude\n'
put protocols/session_start.md $'# Session Start\n\n2. Guardar el bloque de `project-log.md` en Engram\n'
check "T6b log mencionado en medio de la frase: vacio" "" 0

# --- T7: lectura del log con limit --------------------------------------------------------------
new_fixture
printf '@log project-log.md\n' > "$CFG_BUDGET"
put CLAUDE.md $'# claude\n'
put protocols/session_start.md $'# Session Start\n\n- `.agent/memory/project-log.md` (Read con `limit: 80`)\n'
check "T7 log con limit: vacio" "" 0

# --- T8: archivo sobre su tope ------------------------------------------------------------------
new_fixture
printf 'protocols/session_start.md 100\n' > "$CFG_BUDGET"
put CLAUDE.md $'# claude\n'
put protocols/session_start.md "$(pad_bytes 149)"$'\n'
check "T8 archivo de 150 B con tope 100: OVERSIZE" \
    "OVERSIZE: protocols/session_start.md 150B > 100B" 0
printf 'protocols/session_start.md 150\n' > "$CFG_BUDGET"
check "T8 archivo justo en el tope: vacio" "" 0

# --- T9: total de importados sobre su tope ------------------------------------------------------
new_fixture
printf '@imported-total 100\n' > "$CFG_BUDGET"
put CLAUDE.md $'@a.md\n@b.md\n'
put a.md "$(pad_bytes 99)"$'\n'
put b.md "$(pad_bytes 49)"$'\n'
check "T9 importados suman 150 B con tope 100: OVERSIZE" \
    "OVERSIZE: @imported-total 150B > 100B" 0

# --- T10: encabezado de paso ausente ------------------------------------------------------------
new_fixture
printf 'step protocols/session_start.md 0 1 2\n' > "$CFG_STEPS"
put CLAUDE.md $'# claude\n'
put protocols/session_start.md $'## Paso 0 — a\n\n## Paso 1 — b\n'
check "T10 falta '## Paso 2': MISSING-STEP" \
    "MISSING-STEP: protocols/session_start.md: Paso 2" 0

# --- T10b: el id debe ir seguido de espacio o de em dash ----------------------------------------
new_fixture
printf 'step protocols/session_start.md 1 3\n' > "$CFG_STEPS"
put CLAUDE.md $'# claude\n'
put protocols/session_start.md $'## Paso 10 — x\n\n## Paso 3.5 — y\n'
check "T10b 'Paso 1' no coincide con 'Paso 10', ni 'Paso 3' con 'Paso 3.5'" \
    $'MISSING-STEP: protocols/session_start.md: Paso 1\nMISSING-STEP: protocols/session_start.md: Paso 3' 0

# --- T11: falta context-budget.txt -> fail-open ---------------------------------------------------
new_fixture
rm -f "$CFG_BUDGET"
put CLAUDE.md $'@AGENTS.md\n'
put AGENTS.md $'# agents\n'
put protocols/session_start.md $'# Session Start\n\n- `AGENTS.md` (este archivo)\n'
check "T11 sin context-budget.txt: vacio, exit 0" "" 0 --strict
new_fixture
rm -f "$CFG_STEPS"
put CLAUDE.md $'@AGENTS.md\n'
put AGENTS.md $'# agents\n'
put protocols/session_start.md $'# Session Start\n\n- `AGENTS.md` (este archivo)\n'
check "T11b sin protocol-steps.txt: vacio, exit 0" "" 0 --strict

# --- T12: CRLF en protocolos y en los .txt: mismos bytes, mismos hallazgos ----------------------
CRLF_EXPECTED=$'OVERSIZE: protocols/session_start.md 150B > 100B\nREREAD-IMPORTED: protocols/session_start.md:2: AGENTS.md\nMISSING-STEP: protocols/session_start.md: Paso 2'
PROTOCOL_BODY="## Paso 1 — a
- \`AGENTS.md\` x
$(pad_bytes 117)
"
new_fixture
printf 'protocols/session_start.md 100\n@log project-log.md\n' > "$CFG_BUDGET"
printf 'step protocols/session_start.md 1 2\n' > "$CFG_STEPS"
put CLAUDE.md $'@AGENTS.md\n'
put AGENTS.md $'# agents\n'
put protocols/session_start.md "$PROTOCOL_BODY"
check "T12 variante LF: hallazgos esperados" "$CRLF_EXPECTED" 0

new_fixture
printf 'protocols/session_start.md 100\r\n@log project-log.md\r\n' > "$CFG_BUDGET"
printf 'step protocols/session_start.md 1 2\r\n' > "$CFG_STEPS"
printf '@AGENTS.md\r\n' > "$REPO/CLAUDE.md"
printf '# agents\r\n' > "$REPO/AGENTS.md"
printf '%s' "$PROTOCOL_BODY" | sed 's/$/\r/' > "$REPO/protocols/session_start.md"
check "T12 variante CRLF: mismos bytes y mismos hallazgos que LF" "$CRLF_EXPECTED" 0

# --- T13: @ inexistente, gitignored o fuera del repo no cuentan ---------------------------------
new_fixture
printf '@imported-total 40\n' > "$CFG_BUDGET"
put CLAUDE.md $'@AGENTS.md\n@../AGENTS.local.md\n@NOEXISTE.md\n@LOCAL.md\n'
put AGENTS.md "$(pad_bytes 39)"$'\n'
put LOCAL.md "$(pad_bytes 999)"$'\n'
printf '%s\n' "$(pad_bytes 999)" > "$OUTER_DIR/AGENTS.local.md"
printf 'LOCAL.md\n' > "$REPO/.gitignore"
check "T13 solo AGENTS.md cuenta (40 B): vacio con tope 40" "" 0
printf '@imported-total 39\n' > "$CFG_BUDGET"
check "T13 el total es exactamente 40 B (sin inexistente, gitignored ni externo)" \
    "OVERSIZE: @imported-total 40B > 39B" 0

# --- T13b: reglas de .claude/rules sin paths: suman al total, sin duplicar ----------------------
new_fixture
printf '@imported-total 10\n' > "$CFG_BUDGET"
put CLAUDE.md $'@.claude/rules/r1.md\n'
put .claude/rules/r1.md "$(pad_bytes 29)"$'\n'
put .claude/rules/r2.md "$(pad_bytes 19)"$'\n'
put .claude/rules/r3.md $'---\npaths:\n  - "x"\n---\n'"$(pad_bytes 99)"$'\n'
check "T13b r1 (importada y en rules) una sola vez + r2; r3 con paths excluida" \
    "OVERSIZE: @imported-total 50B > 10B" 0

# --- T14: marcador ausente del protocolo nucleo aunque este en un anexo -------------------------
new_fixture
printf 'marker protocols/session_start.md DETENER\n' > "$CFG_STEPS"
put CLAUDE.md $'# claude\n'
put protocols/session_start.md $'# Session Start\nVer protocols/session_start_gates.md\n'
put protocols/session_start_gates.md $'DETENER si hay problema\n'
check "T14 DETENER solo en el anexo: MISSING-MARKER" \
    "MISSING-MARKER: protocols/session_start.md: DETENER" 0
put protocols/session_start.md $'# Session Start\nVer protocols/session_start_gates.md\nDETENER\n'
check "T14 DETENER en el nucleo: vacio" "" 0

# --- T15: anexo no mencionado por el protocolo nucleo -------------------------------------------
new_fixture
put CLAUDE.md $'# claude\n'
put protocols/session_start.md $'# Session Start\n'
put protocols/session_start_warnings.md $'# anexo\n'
check "T15 anexo sin referencia: ANNEX-UNREFERENCED" \
    "ANNEX-UNREFERENCED: protocols/session_start_warnings.md" 0
put protocols/session_start.md $'# Session Start\nSi hay avisos, leer session_start_warnings.md\n'
check "T15 anexo referenciado: vacio" "" 0

echo ""
echo "=== Resumen de tests ==="
echo "Total: $test_count"
echo -e "${GREEN}Pass: $pass_count${NC}"
echo -e "${RED}Fail: $fail_count${NC}"

if [ $fail_count -ne 0 ]; then
    exit 1
fi
exit 0
