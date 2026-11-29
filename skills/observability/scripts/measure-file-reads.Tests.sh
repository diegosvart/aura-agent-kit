#!/usr/bin/env bash
# measure-file-reads.Tests.sh — Tests para measure-file-reads.sh (Issue #395, casos R1-R17)
#
# TDD (P3): este archivo se escribio ANTES de que existiera measure-file-reads.sh; la fase RED
# se verifico corriendolo sin el script (todos los casos deben fallar) y recien despues se
# implemento el script hasta GREEN.
#
# Fixtures sinteticos: skills/observability/scripts/fixtures/reads-*.jsonl (sin contenido de
# transcripts reales). Convencion: harness casero como session-report.Tests.sh.
# Los tests de error (R4, R11) usan un directorio temporal que se limpia con rm -f + rmdir.

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

test_count=0
pass_count=0
fail_count=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/measure-file-reads.sh"
FIXTURES_DIR="$SCRIPT_DIR/fixtures"

if [[ ! -f "$SCRIPT_PATH" ]]; then
    echo -e "${RED}✗ FAIL${NC} — script no encontrado: $SCRIPT_PATH"
    exit 1
fi

TMP_DIR="$(mktemp -d)"
# shellcheck disable=SC2329  # invocada indirectamente via trap EXIT
cleanup() {
    rm -f "$TMP_DIR"/* 2>/dev/null
    rmdir "$TMP_DIR" 2>/dev/null
}
trap cleanup EXIT

LAST_STDOUT=""
LAST_STDERR=""
LAST_EXIT=0

run_script() {
    local out_file="$TMP_DIR/out.txt" err_file="$TMP_DIR/err.txt"
    bash "$SCRIPT_PATH" "$@" > "$out_file" 2> "$err_file"
    LAST_EXIT=$?
    LAST_STDOUT="$(cat "$out_file")"
    LAST_STDERR="$(cat "$err_file")"
}

indent() {
    local line
    while IFS= read -r line; do
        printf '    %s\n' "$line"
    done <<< "$1"
}

report() {
    local name=$1 ok=$2
    test_count=$((test_count + 1))
    if [[ $ok -eq 1 ]]; then
        echo -e "${GREEN}✓ PASS${NC} — $name"
        pass_count=$((pass_count + 1))
    else
        echo -e "${RED}✗ FAIL${NC} — $name"
        echo "  exit=$LAST_EXIT"
        echo "  stdout:"
        indent "$LAST_STDOUT"
        echo "  stderr:"
        indent "$LAST_STDERR"
        fail_count=$((fail_count + 1))
    fi
}

# Corre el script contra un fixture y verifica exit 0 + cada linea esperada presente (linea completa).
assert_lines() {
    local name=$1 fixture=$2
    shift 2
    run_script "$FIXTURES_DIR/$fixture"
    local ok=1
    [[ $LAST_EXIT -eq 0 ]] || ok=0
    local expected
    for expected in "$@"; do
        grep -qxF -- "$expected" <<< "$LAST_STDOUT" || { ok=0; echo "  falta linea: $expected"; }
    done
    report "$name" $ok
}

# Igual que assert_lines pero ademas exige que NINGUNA linea coincida con el regex dado.
assert_no_line_matching() {
    local name=$1 fixture=$2 regex=$3
    run_script "$FIXTURES_DIR/$fixture"
    local ok=1
    [[ $LAST_EXIT -eq 0 ]] || ok=0
    if grep -qE -- "$regex" <<< "$LAST_STDOUT"; then ok=0; fi
    report "$name" $ok
}

# --- R1: 3 Read de session_start.md (4.000/400/400 chars); el api-request-blob duplicado no cuenta ---
assert_lines "R1 relecturas: READ/REREAD/TOTAL/LIFECYCLE sobre session_start.md" reads-sample.jsonl \
    "READ 1200 3 protocols/session_start.md" \
    "REREAD_TOKENS_EST 200" \
    "TOTAL_READ_TOKENS_EST 1200" \
    "LIFECYCLE_PROTOCOL_TOKENS_EST 1200"

# --- R1b: orden fijo de las lineas del contrato ---
run_script "$FIXTURES_DIR/reads-sample.jsonl"
order="$(cut -d' ' -f1 <<< "$LAST_STDOUT" | uniq | paste -sd' ' -)"
expected_order="READ TOTAL_READ_TOKENS_EST REREAD_TOKENS_EST LIFECYCLE_PROTOCOL_TOKENS_EST SESSION_START_READ SESSION_END_READ ANNEX_TRIGGER_STATS AGENT_PROMPTS READ_BEFORE_DELEGATE CALLS"
ok=0
[[ "$order" == "$expected_order" ]] && ok=1
[[ $ok -eq 0 ]] && echo "  orden obtenido: $order"
report "R1b orden fijo de las lineas de salida" $ok

# --- R2: otro archivo (800 chars en bloques de texto + imagen) sube TOTAL 200 y no toca LIFECYCLE ---
assert_lines "R2 otro archivo suma 200 al total y no al lifecycle (bloques de texto, imagen ignorada)" reads-other-file.jsonl \
    "READ 200 1 docs/aura/specs/other.md" \
    "TOTAL_READ_TOKENS_EST 1400" \
    "LIFECYCLE_PROTOCOL_TOKENS_EST 1200"

# --- R3: llamadas de cumplimiento ---
assert_lines "R3 CALLS cuenta mem_*, current-session.json y session-end-gather" reads-calls.jsonl \
    "CALLS mem_context=1 mem_get_observation=1 mem_session_summary=1 current_session_write=1 session_end_gather=1"

# --- R4: transcript vacio o inexistente ---
: > "$TMP_DIR/empty.jsonl"
run_script "$TMP_DIR/empty.jsonl"
ok=1
[[ $LAST_EXIT -eq 1 && -z "$LAST_STDOUT" && -n "$LAST_STDERR" ]] || ok=0
report "R4a transcript vacio: stdout vacio, mensaje en stderr, exit 1" $ok

run_script "$TMP_DIR/no-existe.jsonl"
ok=1
[[ $LAST_EXIT -eq 1 && -z "$LAST_STDOUT" && -n "$LAST_STDERR" ]] || ok=0
report "R4b transcript inexistente: stdout vacio, mensaje en stderr, exit 1" $ok

run_script
ok=1
[[ $LAST_EXIT -eq 1 && -z "$LAST_STDOUT" && "$LAST_STDERR" == *"Uso"* ]] || ok=0
report "R4c sin argumento: uso en stderr, exit 1" $ok

# --- R5: SESSION_START_READ / SESSION_END_READ ---
assert_lines "R5 SESSION_START_READ 1000 1 y SESSION_END_READ 400 1" reads-start-end.jsonl \
    "SESSION_START_READ 1000 1" \
    "SESSION_END_READ 400 1" \
    "LIFECYCLE_PROTOCOL_TOKENS_EST 1400"

# --- R6: ANNEX_TRIGGER_STATS desde el JSON del hook (string escapado), ignorando Read ---
assert_lines "R6a hook con harness_update_available=true y repo_integrity vacio" reads-hook-a.jsonl \
    "ANNEX_TRIGGER_STATS hook_json=present harness_update_available=true repo_integrity_nonempty=false"
assert_lines "R6b sin JSON de hook" reads-hook-b.jsonl \
    "ANNEX_TRIGGER_STATS hook_json=absent harness_update_available=absent repo_integrity_nonempty=absent"
assert_lines "R6c hook con harness_update_available=false y repo_integrity con contenido" reads-hook-c.jsonl \
    "ANNEX_TRIGGER_STATS hook_json=present harness_update_available=false repo_integrity_nonempty=true"
assert_lines "R6d claves en prosa dentro de un Read de session_start.md no cuentan como hook" reads-hook-d.jsonl \
    "ANNEX_TRIGGER_STATS hook_json=absent harness_update_available=absent repo_integrity_nonempty=absent"

# --- R7: AGENT_PROMPTS (cantidad y mediana) ---
assert_lines "R7 AGENT_PROMPTS 3 200" reads-agents.jsonl \
    "AGENT_PROMPTS 3 200"

# --- R8: READ_BEFORE_DELEGATE ---
assert_lines "R8 un Agent menciona un archivo ya leido, el otro no" reads-delegate.jsonl \
    "READ_BEFORE_DELEGATE 1" \
    "AGENT_PROMPTS 2 42"

# --- R9: rutas de Windows con backslashes ---
assert_lines "R9 backslashes: current_session_write, session_end_gather y ruta normalizada" reads-windows.jsonl \
    "CALLS mem_context=0 mem_get_observation=0 mem_session_summary=0 current_session_write=1 session_end_gather=1" \
    "SESSION_START_READ 100 1" \
    "READ 100 1 C:/repo/protocols/session_start.md"

# --- R10: FINDING cuando el anexo mencionado no se leyo y el disparador esta activo ---
run_script "$FIXTURES_DIR/reads-annex-missing.jsonl"
ok=1
[[ $LAST_EXIT -eq 0 ]] || ok=0
grep -q '^FINDING ANNEX-TRIGGER-WITHOUT-READ: protocols/session_start_warnings.md ' <<< "$LAST_STDOUT" || ok=0
report "R10a anexo warnings no leido con disparador activo emite FINDING" $ok

assert_lines "R10b con el Read del anexo: ANNEX_READS y sin FINDING" reads-annex-read.jsonl \
    "ANNEX_READS protocols/session_start_warnings.md 1"
assert_no_line_matching "R10c con el Read del anexo no hay FINDING" reads-annex-read.jsonl '^FINDING '
assert_no_line_matching "R10d sin anexos mencionados nunca se emite FINDING" reads-sample.jsonl '^FINDING '

# --- R11: python3 ausente o stub de la tienda de Windows ---
STUB_DIR="$TMP_DIR/stubbin"
mkdir -p "$STUB_DIR"
printf '#!/bin/sh\necho "Python was not found; run without arguments to install from the Microsoft Store" >&2\nexit 9\n' > "$STUB_DIR/python3"
chmod +x "$STUB_DIR/python3"
out_file="$TMP_DIR/out.txt"; err_file="$TMP_DIR/err.txt"
PATH="$STUB_DIR:$PATH" bash "$SCRIPT_PATH" "$FIXTURES_DIR/reads-sample.jsonl" > "$out_file" 2> "$err_file"
LAST_EXIT=$?
LAST_STDOUT="$(cat "$out_file")"
LAST_STDERR="$(cat "$err_file")"
ok=1
[[ $LAST_EXIT -eq 1 && -z "$LAST_STDOUT" && "$LAST_STDERR" == *"python3 no disponible"* ]] || ok=0
rm -f "$STUB_DIR/python3"
rmdir "$STUB_DIR" 2>/dev/null
report "R11 python3 stub: stderr 'python3 no disponible', exit 1" $ok

# --- R13: tool_result escrito antes que su tool_use (orden anomalo observado en transcripts reales) ---
assert_lines "R13 resultado antes del tool_use igual se contabiliza" reads-out-of-order.jsonl \
    "READ 100 1 docs/out-of-order.md" \
    "TOTAL_READ_TOKENS_EST 100"

# --- R14: el JSON del hook solo cuenta en texto inyectado; tool_result de Bash o texto del asistente no ---
assert_lines "R14 JSON del hook dentro de tool_result de Bash y de texto del asistente no cuenta" reads-hook-e.jsonl     "ANNEX_TRIGGER_STATS hook_json=absent harness_update_available=absent repo_integrity_nonempty=absent"

# --- R15: FINDING por cada disparador y su negativo ---
assert_lines "R15a repo_integrity con contenido dispara FINDING del anexo warnings" reads-annex-integrity.jsonl     "FINDING ANNEX-TRIGGER-WITHOUT-READ: protocols/session_start_warnings.md (disparador repo_integrity_nonempty=true activo y el anexo no se leyó)"
assert_lines "R15b hook_json=absent dispara FINDING del anexo fallback" reads-annex-fallback.jsonl     "FINDING ANNEX-TRIGGER-WITHOUT-READ: protocols/session_start_fallback.md (disparador hook_json=absent activo y el anexo no se leyó)"
assert_no_line_matching "R15c hook presente y sin alertas: ni fallback ni warnings emiten FINDING" reads-annex-quiet.jsonl '^FINDING '

# --- R16: mediana (no media) de AGENT_PROMPTS: 100/150/1000 caracteres -> 150 (la media daria 416) ---
assert_lines "R16 AGENT_PROMPTS usa la mediana con prompts asimetricos" reads-agents-skew.jsonl     "AGENT_PROMPTS 3 150"

# --- R17: lineas duplicadas del mismo tool_use (sesion reanudada) no se cuentan dos veces ---
assert_lines "R17 tool_use duplicado (mismo id) cuenta una sola vez: Read, Agent y mem_context" reads-duplicate.jsonl     "READ 100 1 docs/dup.md"     "TOTAL_READ_TOKENS_EST 100"     "AGENT_PROMPTS 1 60"     "CALLS mem_context=1 mem_get_observation=0 mem_session_summary=0 current_session_write=0 session_end_gather=0"

# --- Sin escrituras: el script solo emite a stdout/stderr ---
before="$(find "$FIXTURES_DIR" "$SCRIPT_DIR" -type f | sort | md5sum)"
run_script "$FIXTURES_DIR/reads-sample.jsonl"
after="$(find "$FIXTURES_DIR" "$SCRIPT_DIR" -type f | sort | md5sum)"
ok=0
[[ "$before" == "$after" && $LAST_EXIT -eq 0 ]] && ok=1
report "R12 el script no crea archivos junto a los fixtures ni al script" $ok

echo ""
echo "Resultado: $pass_count/$test_count pasaron, $fail_count fallaron"
[[ $fail_count -eq 0 ]] || exit 1
exit 0
