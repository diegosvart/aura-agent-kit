#!/usr/bin/env bash
# check-release-drift.Tests.sh — Tests para check-release-drift.sh (Issue #394, caso C5)
#
# Contrato bajo test:
#   - Sin MAIN_REF/DEVELOP_REF en el entorno el comportamiento es el historico: resuelve
#     main/develop (o origin/main, origin/develop) y emite "DRIFT: ..." si el ultimo tag
#     alcanzable desde main no es ancestro de develop; vacio si no hay drift. Exit 0 siempre.
#   - Con MAIN_REF/DEVELOP_REF exportadas, compara contra esas refs en vez de las historicas
#     (lo usa cut-release.sh verify con origin/main y origin/develop).

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

test_count=0
pass_count=0
fail_count=0

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/check-release-drift.sh"

assert_eq() {
    local test_name=$1 expected=$2 actual=$3
    test_count=$((test_count + 1))
    if [ "$expected" = "$actual" ]; then
        echo -e "${GREEN}✓ PASS${NC} — $test_name"
        pass_count=$((pass_count + 1))
    else
        echo -e "${RED}✗ FAIL${NC} — $test_name"
        echo "  Expected: $expected"
        echo "  Got:      $actual"
        fail_count=$((fail_count + 1))
    fi
}

assert_contains() {
    local test_name=$1 needle=$2 haystack=$3
    test_count=$((test_count + 1))
    if printf '%s' "$haystack" | grep -qF -- "$needle"; then
        echo -e "${GREEN}✓ PASS${NC} — $test_name"
        pass_count=$((pass_count + 1))
    else
        echo -e "${RED}✗ FAIL${NC} — $test_name"
        echo "  Expected to contain: $needle"
        echo "  Got:                 $haystack"
        fail_count=$((fail_count + 1))
    fi
}

# Fixture: main con el commit M1 taggeado v1.0.0.
#   branch 'develop'    contiene el tag (merge de main)        -> sin drift
#   branch 'dev-squash' NO contiene el tag (commit equivalente) -> drift
FIXTURE_DIR="$(dirname "$SCRIPT_PATH")/.tmp-test-fixture-release-drift-$$"
mkdir -p "$FIXTURE_DIR"
(
    cd "$FIXTURE_DIR" || exit 1
    git init -q
    git config user.email "test@example.com"
    git config user.name "Test User"
    git config core.autocrlf false
    git checkout -q -b main
    echo base > base.txt
    git add base.txt
    git commit -q -m "base"
    git checkout -q -b develop
    echo dev > dev.txt
    git add dev.txt
    git commit -q -m "develop"
    git checkout -q -b dev-squash
    git checkout -q main
    echo release > release.txt
    git add release.txt
    git commit -q -m "release"
    git tag -a v1.0.0 -m v1.0.0
    git checkout -q develop
    git merge -q main --no-edit
    git checkout -q dev-squash
    echo release > release.txt
    git add release.txt
    git commit -q -m "release (squash simulado)"
    git checkout -q main
) > /dev/null 2>&1

run_script() {
    (cd "$FIXTURE_DIR" && env "$@" bash "$SCRIPT_PATH" 2>&1)
}

# --- C5a: sin variables, tag ancestro de develop -> salida vacia ------------------------------
out=$(cd "$FIXTURE_DIR" && env -u MAIN_REF -u DEVELOP_REF bash "$SCRIPT_PATH" 2>&1)
assert_eq "C5: sin MAIN_REF/DEVELOP_REF y sin drift: salida vacia" "" "$out"

# --- C5b: sin variables, develop sin el tag -> DRIFT ------------------------------------------
(cd "$FIXTURE_DIR" && git branch -q -f develop dev-squash) > /dev/null 2>&1
out=$(cd "$FIXTURE_DIR" && env -u MAIN_REF -u DEVELOP_REF bash "$SCRIPT_PATH" 2>&1)
assert_contains "C5: sin variables y con drift: imprime DRIFT con el tag" "DRIFT: el tag 'v1.0.0'" "$out"

# --- C5c: con variables, las refs indicadas mandan (develop local con drift, ref sin drift) -----
(cd "$FIXTURE_DIR" && git branch -q ok-dev main) > /dev/null 2>&1
out=$(run_script MAIN_REF=main DEVELOP_REF=ok-dev)
assert_eq "C5: con DEVELOP_REF apuntando a una rama que contiene el tag: salida vacia" "" "$out"

# --- C5d: con variables, develop local sin drift pero DEVELOP_REF sin el tag -> DRIFT ----------
(cd "$FIXTURE_DIR" && git branch -q -f develop main) > /dev/null 2>&1
out=$(run_script MAIN_REF=main DEVELOP_REF=dev-squash)
assert_contains "C5: con DEVELOP_REF sin el tag: imprime DRIFT aunque develop local este bien" "DRIFT:" "$out"

# --- C5e: con variables, MAIN_REF manda (el ultimo tag se calcula sobre esa ref) ---------------
(cd "$FIXTURE_DIR" && git branch -q no-tag-main dev-squash) > /dev/null 2>&1
out=$(run_script MAIN_REF=no-tag-main DEVELOP_REF=dev-squash)
assert_eq "C5: con MAIN_REF sin ningun tag alcanzable: salida vacia" "" "$out"

# --- C5f: refs inexistentes -> salida vacia, exit 0 (informativo) -------------------------------
(cd "$FIXTURE_DIR" && env MAIN_REF=no-existe DEVELOP_REF=tampoco bash "$SCRIPT_PATH" > "$FIXTURE_DIR/out.txt" 2>&1; echo $? > "$FIXTURE_DIR/rc.txt")
assert_eq "C5: refs inexistentes: exit 0" "0" "$(cat "$FIXTURE_DIR/rc.txt")"

rm -rf "$FIXTURE_DIR"

echo ""
echo "=== Resumen de tests ==="
echo "Total: $test_count"
echo -e "${GREEN}Pass: $pass_count${NC}"
echo -e "${RED}Fail: $fail_count${NC}"

if [ $fail_count -ne 0 ]; then
    exit 1
fi
exit 0
