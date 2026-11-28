#!/usr/bin/env bash
# Ratchet de presupuesto de contexto (Issue #396, Epic #358, C0b). Fija un tope de tamano a los
# protocolos de ciclo de vida y a la memoria que se carga siempre (CLAUDE.md + sus @import +
# .claude/rules sin frontmatter `paths:`), y detecta instrucciones que mandan releer lo ya
# cargado, leer un log sin limite, perder un paso/marcador de protocolo o dejar un anexo huerfano.
#
# Uso: check-context-budget.sh [--strict]
# Config (relativa a la raiz del repo): skills/repo-integrity/context-budget.txt y
# skills/repo-integrity/protocol-steps.txt. Si falta alguno: sin salida, exit 0 (fail-open).
# Salida: un hallazgo por linea (OVERSIZE, REREAD-IMPORTED, UNBOUNDED-READ, MISSING-STEP,
# MISSING-MARKER, ANNEX-UNREFERENCED); vacio si todo esta en orden.
# Exit code: 0 (informativo, como los demas check-*.sh); con --strict, 1 si hubo hallazgos.
# Alcance: chequeos estaticos; no saben si el agente leera un anexo en tiempo de ejecucion.
#
# Rendimiento: en Windows/Git Bash cada fork cuesta decenas de ms y este chequeo corre dentro de
# run-all-tests (timeout por suite), asi que se agrupa el trabajo en pocos awk (uno por tarea)
# y el resto usa solo builtins de bash.
set -uo pipefail

STRICT=0
[ "${1:-}" = "--strict" ] && STRICT=1

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || echo ".")
BUDGET="$REPO_ROOT/skills/repo-integrity/context-budget.txt"
STEPS="$REPO_ROOT/skills/repo-integrity/protocol-steps.txt"

[ -f "$BUDGET" ] && [ -f "$STEPS" ] || exit 0
cd "$REPO_ROOT" || exit 0

FOUND=0

emit_block() {
  [ -n "$1" ] || return 0
  printf '%s\n' "$1"
  FOUND=1
}

# --- Conjunto "ya cargado" -----------------------------------------------------------------------
# @ruta de CLAUDE.md fuera de backticks y de bloques de codigo (relativas al directorio del
# archivo que las contiene; un nivel) mas .claude/rules/*.md sin frontmatter `paths:`.
# Un solo awk emite "I <ruta>" por cada @import y "R <ruta>" por cada regla sin paths:.
shopt -s nullglob
rule_files=(.claude/rules/*.md)
shopt -u nullglob
claude_file=()
[ -f CLAUDE.md ] && claude_file=(CLAUDE.md)

candidates=""
if [ "${#claude_file[@]}" -gt 0 ] || [ "${#rule_files[@]}" -gt 0 ]; then
  candidates=$(awk '
    function normalize(dir, rel,   n, i, p, sp, out, parts) {
      n = split(dir "/" rel, parts, "/")
      sp = 0
      for (i = 1; i <= n; i++) {
        p = parts[i]
        if (p == "" || p == ".") continue
        if (p == "..") { if (sp == 0) return ""; sp--; continue }
        stack[++sp] = p
      }
      out = ""
      for (i = 1; i <= sp; i++) out = out (i > 1 ? "/" : "") stack[i]
      return out
    }
    FNR == 1 {
      isclaude = (FILENAME == "CLAUDE.md"); fence = 0
      if (!isclaude) { names[++nr] = FILENAME; fm = ($0 ~ /^---[ \t\r]*$/); if (fm) next }
    }
    isclaude {
      sub(/\r$/, "")
      if ($0 ~ /^[ \t]*(```|~~~)/) { fence = !fence; next }
      if (fence) next
      line = $0
      gsub(/`[^`]*`/, " ", line)
      n = split(line, w, /[ \t]+/)
      for (i = 1; i <= n; i++) {
        t = w[i]
        if (substr(t, 1, 1) != "@") continue
        t = substr(t, 2)
        sub(/[.,;:)]+$/, "", t)
        if (t == "" || t ~ /^[\/~]/ || t !~ /^[A-Za-z0-9_.\/-]+$/) continue
        r = normalize(".", t)
        if (r != "") print "I " r
      }
      next
    }
    fm { if ($0 ~ /^---[ \t\r]*$/) fm = 0; else if ($0 ~ /^paths:/) haspaths[FILENAME] = 1 }
    END { for (i = 1; i <= nr; i++) if (!(names[i] in haspaths)) print "R " names[i] }
  ' "${claude_file[@]}" "${rule_files[@]}")
fi

existing=""
seen=$'\n'
while IFS= read -r entry; do
  c="${entry:2}"
  [ -n "$c" ] || continue
  case "$seen" in *$'\n'"$c"$'\n'*) continue ;; esac
  seen="$seen$c"$'\n'
  [ -f "$c" ] && existing="$existing$c"$'\n'
done <<< "$candidates"

ignored=""
if [ -n "$existing" ]; then
  ignored=$(printf '%s' "$existing" | git check-ignore --stdin 2>/dev/null || true)
fi

IMPORTED=""
IMPORTED_LIST=()
ign=$'\n'"$ignored"$'\n'
while IFS= read -r c; do
  [ -n "$c" ] || continue
  case "$ign" in *$'\n'"$c"$'\n'*) continue ;; esac
  IMPORTED="$IMPORTED$c"$'\n'
  IMPORTED_LIST+=("$c")
done <<< "$existing"

# --- Lectura de context-budget.txt ----------------------------------------------------------------
LOGS=""
cfg_keys=()
cfg_vals=()
measure=("${IMPORTED_LIST[@]}")
while read -r line || [ -n "$line" ]; do
  line="${line%$'\r'}"
  [ -z "$line" ] && continue
  case "$line" in \#*) continue ;; esac
  read -r key val _ <<< "$line"
  case "$key" in
    @log)
      [ -n "$val" ] && LOGS="$LOGS$val"$'\n'
      ;;
    @imported-total)
      [ -n "$val" ] && { cfg_keys+=("$key"); cfg_vals+=("$val"); }
      ;;
    @*) ;;
    *)
      if [ -n "$val" ] && [ -f "$key" ]; then
        cfg_keys+=("$key"); cfg_vals+=("$val"); measure+=("$key")
      fi
      ;;
  esac
done < "$BUDGET"

# Bytes sin \r (equivale a `tr -d '\r' < f | wc -c`, para que CRLF y LF den lo mismo). Un solo
# awk en LC_ALL=C con RS de un caracter ausente lee cada archivo como un unico registro.
declare -A SIZE
if [ "${#measure[@]}" -gt 0 ]; then
  while read -r name size; do
    SIZE["$name"]="$size"
  done < <(LC_ALL=C awk -v RS='\001' '{ gsub(/\r/, ""); print FILENAME, length($0) }' "${measure[@]}")
fi

oversize_out=""
imported_total=0
for p in "${IMPORTED_LIST[@]}"; do
  imported_total=$((imported_total + ${SIZE[$p]:-0}))
done
for i in "${!cfg_keys[@]}"; do
  key="${cfg_keys[$i]}"
  max="${cfg_vals[$i]}"
  if [ "$key" = "@imported-total" ]; then
    size="$imported_total"
  else
    size="${SIZE[$key]:-0}"
  fi
  if [ "$size" -gt "$max" ]; then
    oversize_out="${oversize_out}OVERSIZE: ${key} ${size}B > ${max}B"$'\n'
  fi
done
emit_block "${oversize_out%$'\n'}"

# --- REREAD-IMPORTED y UNBOUNDED-READ ----------------------------------------------------------
shopt -s nullglob
reviewed=("${claude_file[@]}" protocols/*.md commands/*.md skills/*/SKILL.md)
shopt -u nullglob

if [ "${#reviewed[@]}" -gt 0 ]; then
  review_out=$(IMP="$IMPORTED" LOGS="$LOGS" awk '
    function has_path(s, p,   start, i, b, a) {
      start = 1
      while ((i = index(substr(s, start), p)) > 0) {
        i += start - 1
        b = (i > 1) ? substr(s, i - 1, 1) : " "
        a = substr(s, i + length(p), 1)
        if (b !~ /[A-Za-z0-9_.\/-]/ && a !~ /[A-Za-z0-9_-]/) return 1
        start = i + 1
      }
      return 0
    }
    function report(kind, p,   key) {
      key = FILENAME ":" FNR ":" kind ":" p
      if (key in seen) return
      seen[key] = 1
      print kind ": " FILENAME ":" FNR ": " p
    }
    BEGIN {
      ni = split(ENVIRON["IMP"], imp, "\n")
      nl = split(ENVIRON["LOGS"], lg, "\n")
    }
    FNR == 1 { fence = 0; intable = 0; col = 0 }
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence { next }
    {
      low = tolower(line)
      marked = (index(low, "ya importado") > 0 || index(low, "ya cargado") > 0)

      isitem = 0; item = ""; first = ""; verb = 0
      if (match(line, /^[ \t]*([-*]|[0-9]+\.)[ \t]+/)) {
        isitem = 1
        item = substr(line, RLENGTH + 1)
        if (match(item, /^`[^`]+`/)) first = substr(item, 2, RLENGTH - 2)
        t = item
        sub(/^\*\*/, "", t)
        if (t ~ /^(Leer|Cargar|Read)([ :,]|$)/) verb = 1
      }

      if (isitem && !marked) {
        for (k = 1; k <= ni; k++) {
          p = imp[k]
          if (p == "") continue
          if (first == p || (verb && has_path(line, p))) report("REREAD-IMPORTED", p)
        }
      }

      if (isitem && first != "" && line !~ /limit/ && line !~ /(u|ú)ltimas [0-9]+/) {
        for (k = 1; k <= nl; k++) {
          l = lg[k]
          if (l == "") continue
          if (first == l || (length(first) > length(l) && substr(first, length(first) - length(l)) == "/" l)) report("UNBOUNDED-READ", l)
        }
      }

      if (line ~ /^[ \t]*\|/) {
        nc = split(line, cell, "|")
        if (!intable) {
          for (c = 2; c <= nc; c++) {
            if (cell[c] ~ /Archivos a cargar/) { col = c; intable = 1; break }
          }
        } else if (line !~ /^[ \t|:-]+$/ && !marked && col > 0) {
          for (k = 1; k <= ni; k++) {
            p = imp[k]
            if (p == "") continue
            if (has_path(cell[col], p)) report("REREAD-IMPORTED", p)
          }
        }
      } else {
        intable = 0; col = 0
      }
    }' "${reviewed[@]}")
  emit_block "$review_out"
fi

# --- MISSING-STEP y MISSING-MARKER (un solo awk; lee cada protocolo una vez) ---------------------
steps_out=$(awk '
  function load(path,   l, n) {
    if (path in loaded) return loaded[path]
    n = 0
    while ((getline l < path) > 0) { sub(/\r$/, "", l); lines[path, ++n] = l }
    close(path)
    count[path] = n
    loaded[path] = (n > 0)
    return loaded[path]
  }
  { sub(/\r$/, "") }
  /^[ \t]*($|#)/ { next }
  {
    directive = $1; path = $2
    if (!load(path)) next
    if (directive == "step") {
      for (f = 3; f <= NF; f++) {
        id = $f; p = "## Paso " id; found = 0
        for (j = 1; j <= count[path]; j++) {
          if (substr(lines[path, j], 1, length(p)) == p) {
            r = substr(lines[path, j], length(p) + 1)
            if (substr(r, 1, 1) == " " || index(r, "—") == 1) { found = 1; break }
          }
        }
        if (!found) print "MISSING-STEP: " path ": Paso " id
      }
    } else if (directive == "marker") {
      text = $0
      sub(/^[ \t]*marker[ \t]+[^ \t]+[ \t]+/, "", text)
      if (text == "" || text == $0) next
      found = 0
      for (j = 1; j <= count[path]; j++) if (index(lines[path, j], text) > 0) { found = 1; break }
      if (!found) print "MISSING-MARKER: " path ": " text
    }
  }' "$STEPS")
emit_block "$steps_out"

# --- ANNEX-UNREFERENCED ----------------------------------------------------------------------------
annex_out=""
shopt -s nullglob
for annex in protocols/session_start_*.md protocols/session_end_*.md; do
  case "$annex" in
    protocols/session_start_*) core="protocols/session_start.md" ;;
    *) core="protocols/session_end.md" ;;
  esac
  [ -f "$core" ] || continue
  read -r -d '' core_text < "$core"
  case "$core_text" in
    *"${annex##*/}"*) ;;
    *) annex_out="${annex_out}ANNEX-UNREFERENCED: ${annex}"$'\n' ;;
  esac
done
shopt -u nullglob
emit_block "${annex_out%$'\n'}"

[ "$STRICT" -eq 1 ] && [ "$FOUND" -eq 1 ] && exit 1
exit 0
