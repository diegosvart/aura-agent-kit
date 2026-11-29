#!/usr/bin/env bash
# measure-file-reads.sh — Mide cuantos tokens estimados gasto una sesion de Claude Code en `Read`
# (Issue #395, parte del Epic #358).
#
# Uso:
#   bash skills/observability/scripts/measure-file-reads.sh <transcript.jsonl>
#
# Solo escribe a stdout (datos) y stderr (errores); nunca crea ni modifica archivos. No esta
# cableado a ningun hook: se corre a demanda para comparar antes/despues de cada recorte de
# contexto del harness.
#
# Windows (Issue #351, M8): correr siempre desde Git Bash, no desde el relay de WSL. La ruta del
# transcript se pasa a Python convertida con `cygpath -w` cuando existe, y SIEMPRE por variable
# de entorno (TRANSCRIPT_PATH_READS), nunca interpolada en el heredoc (precedente Issue #205:
# un backslash de Windows dentro de un heredoc sin comillas corrompe la ruta).
#
# Definiciones (todas sobre lineas `assistant`/`user` del JSONL; las lineas `api-request*`
# duplican el contenido y se ignoran):
#   - Un Read es un tool_use de nombre `Read`; su costo es el tool_result con el mismo
#     tool_use_id (el resultado puede estar escrito una linea antes que su tool_use: se
#     asocia por id sin depender del orden, anomalia observada en transcripts reales).
#     tokens_est = floor(caracteres_del_resultado / 4) por lectura; si el resultado es una lista
#     de bloques, los caracteres son la suma de los bloques de tipo `text`. Es un LIMITE
#     INFERIOR (no incluye overhead de formato ni imagenes). Un Read sin tool_result no se
#     cuenta (no hay costo observable).
#   - Relectura = toda lectura 2+ del mismo file_path (barras normalizadas a `/`).
#   - Ciclo de vida = basename session_start*.md, session_end*.md o task_start.md.
#     SESSION_START_READ / SESSION_END_READ cubren solo session_start.md / session_end.md
#     exactos; los anexos (session_start_*.md, session_end_*.md) salen en ANNEX_READS.
#   - ANNEX_TRIGGER_STATS busca el JSON del hook de inicio solo en texto inyectado (lineas que no
#     son assistant ni resultados de herramientas): los protocolos nombran esas claves en su
#     prosa y un Read de ellos haria que hook_json saliera siempre `present`.
#
# Salida (orden fijo, una linea por dato):
#   READ <tokens_est> <n_lecturas> <ruta>          (por archivo, tokens descendentes)
#   TOTAL_READ_TOKENS_EST <n>
#   REREAD_TOKENS_EST <n>
#   LIFECYCLE_PROTOCOL_TOKENS_EST <n>
#   SESSION_START_READ <tokens_est> <n_lecturas>
#   SESSION_END_READ <tokens_est> <n_lecturas>
#   ANNEX_READS <ruta> <n_lecturas>                (cero o mas)
#   ANNEX_TRIGGER_STATS hook_json=<present|absent> harness_update_available=<true|false|absent> repo_integrity_nonempty=<true|false|absent>
#   AGENT_PROMPTS <n> <mediana_de_caracteres>
#   READ_BEFORE_DELEGATE <n>
#   CALLS mem_context=<n> mem_get_observation=<n> mem_session_summary=<n> current_session_write=<n> session_end_gather=<n>
#   FINDING ANNEX-TRIGGER-WITHOUT-READ: <anexo> (...)   (cero o mas)
#
# Errores (stderr, exit 1, stdout vacio): sin argumento, transcript inexistente o vacio,
# python3 ausente o stub de la tienda de Windows.

set -uo pipefail

if [[ $# -ne 1 ]]; then
    echo "Uso: measure-file-reads.sh <transcript.jsonl>" >&2
    exit 1
fi

TRANSCRIPT="$1"

if [[ ! -f "$TRANSCRIPT" ]]; then
    echo "ERROR: transcript no existe: $TRANSCRIPT" >&2
    exit 1
fi

if [[ ! -s "$TRANSCRIPT" ]]; then
    echo "ERROR: transcript vacio: $TRANSCRIPT" >&2
    exit 1
fi

py_probe="$(python3 -c "import sys" 2>&1)"
if [[ $? -ne 0 || "$py_probe" == *"Python was not found"* ]]; then
    echo "ERROR: python3 no disponible (¿stub de la tienda de Windows?)" >&2
    exit 1
fi

if command -v cygpath > /dev/null 2>&1; then
    TRANSCRIPT="$(cygpath -w "$TRANSCRIPT")"
fi

TRANSCRIPT_PATH_READS="$TRANSCRIPT" python3 << 'EOPYTHON'
import json
import os
import re
import sys

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8")

transcript_path = os.environ["TRANSCRIPT_PATH_READS"]

LIFECYCLE_RE = re.compile(r"^(session_start[^/]*|session_end[^/]*|task_start)\.md$", re.IGNORECASE)
ANNEX_FILE_RE = re.compile(r"^session_(start|end)_.+\.md$", re.IGNORECASE)
ANNEX_MENTION_RE = re.compile(r"session_(?:start|end)_[A-Za-z0-9_\-]+\.md")
CURRENT_SESSION_RE = re.compile(r"(^|[/\\])current-session\.json$")
KEY_BRANCH_RE = re.compile(r'"branch"\s*:')
KEY_ISSUES_RE = re.compile(r'"issues_ready"\s*:')
KEY_VISIBILITY_RE = re.compile(r'"repo_visibility"\s*:')
KEY_HARNESS_RE = re.compile(r'"harness_update_available"\s*:\s*(true|false)')
KEY_INTEGRITY_RE = re.compile(r'"repo_integrity"\s*:\s*')
EMPTY_VALUE_RE = re.compile(r'^(\[\s*\]|""|null|\{\s*\})')

CALL_NAMES = ("mem_context", "mem_get_observation", "mem_session_summary")


def norm(path):
    return path.replace("\\", "/")


def basename(path):
    return norm(path).rsplit("/", 1)[-1]


def tool_name_is(name, target):
    return name == target or name.endswith("__" + target)


def result_chars(content):
    if isinstance(content, str):
        return len(content)
    total = 0
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                text = block.get("text")
                if isinstance(text, str):
                    total += len(text)
    return total


def result_text(content):
    if isinstance(content, str):
        return content
    parts = []
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str):
                parts.append(block["text"])
    return "\n".join(parts)


def iter_strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from iter_strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from iter_strings(item)


def median_floor(values):
    ordered = sorted(values)
    n = len(ordered)
    if n == 0:
        return 0
    mid = n // 2
    if n % 2:
        return ordered[mid]
    return (ordered[mid - 1] + ordered[mid]) // 2


reads = []
seen_tool_ids = set()
results = {}
annex_mentions = {}
touched_paths = set()
touched_bases = set()
agent_prompt_lens = []
read_before_delegate = 0
calls = {name: 0 for name in CALL_NAMES}
calls["current_session_write"] = 0
calls["session_end_gather"] = 0
hook_texts = []

with open(transcript_path, encoding="utf-8", errors="replace") as handle:
    for raw in handle:
        raw = raw.strip()
        if not raw:
            continue
        try:
            obj = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue
        line_type = obj.get("type")
        if not isinstance(line_type, str) or line_type.startswith("api-request"):
            continue
        message = obj.get("message")
        content = message.get("content") if isinstance(message, dict) else None
        blocks = content if isinstance(content, list) else []

        if line_type == "assistant":
            for block in blocks:
                if not isinstance(block, dict) or block.get("type") != "tool_use":
                    continue
                tool_id = block.get("id")
                if tool_id in seen_tool_ids:
                    continue
                seen_tool_ids.add(tool_id)
                name = block.get("name") or ""
                tool_input = block.get("input")
                if not isinstance(tool_input, dict):
                    tool_input = {}
                if name == "Read":
                    file_path = tool_input.get("file_path")
                    if isinstance(file_path, str):
                        reads.append((tool_id, norm(file_path)))
                        touched_paths.add(norm(file_path).lower())
                        touched_bases.add(basename(file_path).lower())
                elif name == "Write":
                    file_path = tool_input.get("file_path")
                    if isinstance(file_path, str):
                        touched_paths.add(norm(file_path).lower())
                        touched_bases.add(basename(file_path).lower())
                        if CURRENT_SESSION_RE.search(file_path):
                            calls["current_session_write"] += 1
                elif name == "Agent":
                    prompt = tool_input.get("prompt")
                    prompt = prompt if isinstance(prompt, str) else ""
                    agent_prompt_lens.append(len(prompt))
                    lowered = norm(prompt).lower()
                    hit = any(path in lowered for path in touched_paths if path)
                    if not hit:
                        hit = any(len(base) >= 6 and base in lowered for base in touched_bases)
                    if hit:
                        read_before_delegate += 1
                elif name in ("Bash", "PowerShell"):
                    command = tool_input.get("command")
                    if isinstance(command, str) and "session-end-gather.ps1" in command:
                        calls["session_end_gather"] += 1
                for call_name in CALL_NAMES:
                    if tool_name_is(name, call_name):
                        calls[call_name] += 1
            continue

        has_tool_result = False
        for block in blocks:
            if isinstance(block, dict) and block.get("type") == "tool_result":
                has_tool_result = True
                tool_id = block.get("tool_use_id")
                if tool_id not in results:
                    results[tool_id] = result_chars(block.get("content"))
                    text = result_text(block.get("content"))
                    if "session_" in text:
                        annex_mentions[tool_id] = set(ANNEX_MENTION_RE.findall(text))
        if not has_tool_result:
            hook_texts.extend(iter_strings(obj))

per_file = {}
for tool_id, path in reads:
    if tool_id not in results:
        continue
    tokens = results[tool_id] // 4
    entry = per_file.setdefault(path, {"tokens": 0, "n": 0, "reread": 0, "ids": []})
    if entry["n"] >= 1:
        entry["reread"] += tokens
    entry["tokens"] += tokens
    entry["n"] += 1
    entry["ids"].append(tool_id)

total_tokens = sum(e["tokens"] for e in per_file.values())
reread_tokens = sum(e["reread"] for e in per_file.values())
lifecycle_tokens = sum(e["tokens"] for p, e in per_file.items() if LIFECYCLE_RE.match(basename(p)))


def exact_group(target):
    tokens = 0
    count = 0
    for path, entry in per_file.items():
        if basename(path).lower() == target:
            tokens += entry["tokens"]
            count += entry["n"]
    return tokens, count


start_tokens, start_n = exact_group("session_start.md")
end_tokens, end_n = exact_group("session_end.md")

annex_reads = sorted(
    (path, entry["n"]) for path, entry in per_file.items() if ANNEX_FILE_RE.match(basename(path))
)

hook_present = False
harness_value = "absent"
integrity_value = "absent"
for text in hook_texts:
    candidates = [text]
    if '\\"' in text:
        candidates.append(text.replace('\\"', '"'))
    for candidate in candidates:
        if KEY_BRANCH_RE.search(candidate) or KEY_ISSUES_RE.search(candidate) or KEY_VISIBILITY_RE.search(candidate):
            hook_present = True
        if harness_value == "absent":
            match = KEY_HARNESS_RE.search(candidate)
            if match:
                harness_value = match.group(1)
        if integrity_value == "absent":
            match = KEY_INTEGRITY_RE.search(candidate)
            if match:
                rest = candidate[match.end():]
                try:
                    decoded, _ = json.JSONDecoder().raw_decode(rest)
                    empty = decoded in ([], {}, "", None)
                except ValueError:
                    empty = bool(EMPTY_VALUE_RE.match(rest))
                integrity_value = "false" if empty else "true"

hook_state = "present" if hook_present else "absent"

mentioned_annexes = set()
for path, entry in per_file.items():
    if basename(path).lower() in ("session_start.md", "session_end.md"):
        for tool_id in entry["ids"]:
            mentioned_annexes.update(annex_mentions.get(tool_id, ()))

read_bases = {basename(path).lower() for path in per_file}
findings = []
for annex in sorted(mentioned_annexes):
    if annex.lower() in read_bases:
        continue
    trigger = None
    if "fallback" in annex and hook_state == "absent":
        trigger = "hook_json=absent"
    elif "warnings" in annex:
        if harness_value == "true":
            trigger = "harness_update_available=true"
        elif integrity_value == "true":
            trigger = "repo_integrity_nonempty=true"
    if trigger:
        findings.append(
            "FINDING ANNEX-TRIGGER-WITHOUT-READ: protocols/%s (disparador %s activo y el anexo no se leyó)"
            % (annex, trigger)
        )

ordered_files = sorted(per_file.items(), key=lambda item: (-item[1]["tokens"], item[0]))
out = []
for path, entry in ordered_files:
    out.append("READ %d %d %s" % (entry["tokens"], entry["n"], path))
out.append("TOTAL_READ_TOKENS_EST %d" % total_tokens)
out.append("REREAD_TOKENS_EST %d" % reread_tokens)
out.append("LIFECYCLE_PROTOCOL_TOKENS_EST %d" % lifecycle_tokens)
out.append("SESSION_START_READ %d %d" % (start_tokens, start_n))
out.append("SESSION_END_READ %d %d" % (end_tokens, end_n))
for path, count in annex_reads:
    out.append("ANNEX_READS %s %d" % (path, count))
out.append(
    "ANNEX_TRIGGER_STATS hook_json=%s harness_update_available=%s repo_integrity_nonempty=%s"
    % (hook_state, harness_value, integrity_value)
)
out.append("AGENT_PROMPTS %d %d" % (len(agent_prompt_lens), median_floor(agent_prompt_lens)))
out.append("READ_BEFORE_DELEGATE %d" % read_before_delegate)
out.append(
    "CALLS mem_context=%d mem_get_observation=%d mem_session_summary=%d current_session_write=%d session_end_gather=%d"
    % (
        calls["mem_context"],
        calls["mem_get_observation"],
        calls["mem_session_summary"],
        calls["current_session_write"],
        calls["session_end_gather"],
    )
)
out.extend(findings)
sys.stdout.write("\n".join(out) + "\n")
EOPYTHON
