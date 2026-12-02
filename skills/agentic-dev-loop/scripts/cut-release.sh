#!/usr/bin/env bash
# Encapsula el Proceso de Release de agents/github.md (seccion "Proceso de Release (tag) -
# sync-back obligatorio") en pasos idempotentes e invocables por separado, en vez de que el
# agente reconstruya la secuencia razonando cada vez. Nace de 2 incidentes reales: el drift de
# v2.2.0 fuera de la ancestria de develop (paso de sync-back omitido), y el bloqueo repetido de
# git-guard.ps1 al publicar el tag estando parado en main (releases v2.2.0 y v2.2.1). Ver
# Issue #136.
#
# git-guard.ps1 exime la invocacion literal de este script (no la sintaxis de git en si) para
# permitir que el paso "tag" publique el tag estando en main/develop -- la precision real de
# que ese push no mueva commits de la rama protegida sigue siendo .githooks/pre-push, que este
# script no bypasea ni necesita bypasear.
#
# El contenido del CHANGELOG.md (que se agrega, en que lenguaje) es redaccion humana/LLM y no
# lo genera este script -- solo valida que exista antes de continuar.
#
# Issue #394: el subcomando "verify" comprueba, tras el sync-back, que el tag sea ancestro de
# origin/develop (reusa check-release-drift.sh, no duplica la logica), y los cuerpos de los PRs
# de release se generan con las 5 secciones que exige validate-pr-body.sh y, en promote y
# sync-back, con la linea "Mergear con" (el metodo de merge lo exige pr-merge-gate.ps1).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/parse-pr-number.sh"

usage() {
  echo "Uso: cut-release.sh <changelog-pr|promote|tag|sync-back|verify> <owner>/<repo> <version> [args]" >&2
  exit 1
}

SUBCOMMAND="${1:?$(usage)}"
REPO="${2:?$(usage)}"
VERSION="${3:?$(usage)}"

BODY_FILE=""
trap 'if [ -n "$BODY_FILE" ]; then rm -f "$BODY_FILE"; fi' EXIT

case "$SUBCOMMAND" in

  changelog-pr)
    if ! git branch --show-current | grep -qx "develop"; then
      echo "Debe correrse estando en 'develop'." >&2
      exit 1
    fi
    # CHANGELOG.md nunca usa el prefijo "v" en sus encabezados (## [2.6.0], no ## [v2.6.0]) --
    # mismo criterio que el bump de plugin.json un poco mas abajo.
    changelog_version="${VERSION#v}"
    if ! grep -q "^## \[$changelog_version\]" CHANGELOG.md; then
      echo "CHANGELOG.md no tiene una seccion '## [$changelog_version]' -- agregala antes de correr este paso." >&2
      exit 1
    fi
    if git diff --quiet CHANGELOG.md && git diff --cached --quiet CHANGELOG.md; then
      echo "CHANGELOG.md no tiene cambios sin commitear -- nada que preparar." >&2
      exit 1
    fi

    branch="docs/changelog-$VERSION"
    if git show-ref --verify --quiet "refs/heads/$branch"; then
      echo "La rama '$branch' ya existe localmente." >&2
      exit 1
    fi

    git checkout -b "$branch"

    # Bump de .claude-plugin/plugin.json (sin el prefijo "v" del tag) -- sin esto el chequeo
    # de actualizacion para consumidores via plugin/marketplace (Issue #181) compara siempre
    # contra un numero de version que nunca cambia, porque el cache del marketplace de un
    # consumidor lee este mismo campo.
    if [ -f ".claude-plugin/plugin.json" ]; then
      plugin_version="${VERSION#v}"
      python3 - "$plugin_version" << 'PYTHON_PLUGIN_BUMP' || {
import json
import sys

version = sys.argv[1]
path = ".claude-plugin/plugin.json"
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    data["version"] = version
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
except Exception as e:
    raise ValueError(f"No se pudo bumpear .claude-plugin/plugin.json: {e}") from e
PYTHON_PLUGIN_BUMP
        echo "ERROR: Bump de .claude-plugin/plugin.json fallo" >&2
        exit 1
      }
      git add .claude-plugin/plugin.json
    fi

    git add CHANGELOG.md
    git commit -m "docs(changelog): preparar $VERSION"
    git push -u origin "$branch"

    BODY_FILE=$(mktemp)
    cat > "$BODY_FILE" << CHANGELOG_BODY_END
## Qué
Prepara CHANGELOG.md (y la versión de .claude-plugin/plugin.json, si existe) para el release $VERSION.

## Beneficio
El release $VERSION parte de un changelog revisado en un PR, no de un commit directo a develop.

## Por qué
Primer paso del release completo (cut-release.sh changelog-pr, promote, tag, sync-back y verify; ver agents/github.md, Proceso de Release).

## Cómo
Agrega la sección de $VERSION a CHANGELOG.md y sube la versión del plugin; no toca código.

## Testing
Cambio solo de documentación y metadatos: sin tests asociados. La ancestría del tag se comprueba al final con \`cut-release.sh verify\`.
CHANGELOG_BODY_END

    pr_output=$(gh pr create --repo "$REPO" --base develop --head "$branch" \
      --title "docs(changelog): preparar $VERSION" \
      --body-file "$BODY_FILE" 2>&1) || {
      echo "$pr_output" >&2
      exit 1
    }
    pr_number=$(echo "$pr_output" | parse_pr_number)
    if [ -z "$pr_number" ]; then
      echo "gh pr create no devolvio un numero de PR reconocible. Output: $pr_output" >&2
      exit 1
    fi
    echo "$pr_number"
    ;;

  promote)
    CHANGELOG_PR="${4:?Uso: cut-release.sh promote <owner>/<repo> <version> <changelog_pr_n>}"

    pr_state=$(gh pr view "$CHANGELOG_PR" --repo "$REPO" --json state --jq '.state') || {
      echo "No se pudo consultar el PR #$CHANGELOG_PR en $REPO." >&2
      exit 1
    }
    if [ "$pr_state" != "MERGED" ]; then
      echo "PR #$CHANGELOG_PR (changelog) no esta mergeado (state=$pr_state) -- mergealo antes de promover." >&2
      exit 1
    fi

    git checkout develop
    git pull origin develop --ff-only

    BODY_FILE=$(mktemp)
    cat > "$BODY_FILE" << PROMOTE_BODY_END
## Qué
Promueve develop a main para el release $VERSION.

## Beneficio
El release $VERSION queda en main con su historia de develop intacta, lista para taguear.

## Por qué
Segundo paso del release completo (ver agents/github.md, Proceso de Release). El detalle de cambios está en CHANGELOG.md.

## Cómo
PR de develop hacia main. Squash o rebase rompen la ancestría del tag en develop, por eso el merge debe ser un merge commit. Próximo paso tras mergear: cut-release.sh tag $REPO $VERSION.

Mergear con: \`gh pr merge <número de este PR> --merge\`

## Testing
Sin cambios de código propios: el contenido ya pasó por los PRs a develop. Tras el sync-back, \`cut-release.sh verify $REPO $VERSION\` comprueba la ancestría del tag.
PROMOTE_BODY_END

    pr_output=$(gh pr create --repo "$REPO" --base main --head develop \
      --title "chore(release): $VERSION" \
      --body-file "$BODY_FILE" 2>&1) || {
      echo "$pr_output" >&2
      exit 1
    }
    pr_number=$(echo "$pr_output" | parse_pr_number)
    if [ -z "$pr_number" ]; then
      echo "gh pr create no devolvio un numero de PR reconocible. Output: $pr_output" >&2
      exit 1
    fi
    echo "$pr_number"
    ;;

  tag)
    RELEASE_PR="${4:?Uso: cut-release.sh tag <owner>/<repo> <version> <release_pr_n>}"

    pr_state=$(gh pr view "$RELEASE_PR" --repo "$REPO" --json state --jq '.state') || {
      echo "No se pudo consultar el PR #$RELEASE_PR en $REPO." >&2
      exit 1
    }
    if [ "$pr_state" != "MERGED" ]; then
      echo "PR #$RELEASE_PR (release) no esta mergeado (state=$pr_state) -- mergealo antes de taguear." >&2
      exit 1
    fi
    merge_commit=$(gh pr view "$RELEASE_PR" --repo "$REPO" --json mergeCommit --jq '.mergeCommit.oid')
    if [ -z "$merge_commit" ] || [ "$merge_commit" == "null" ]; then
      echo "No se pudo resolver el merge commit del PR #$RELEASE_PR." >&2
      exit 1
    fi

    # Idempotencia/reintentabilidad (hallazgo de code-review, PR #331): el tag y el GitHub
    # Release se chequean y crean por separado. Si un run anterior murio DESPUES de crear el
    # tag pero ANTES de "gh release create" (network blip, auth transitoria), un reintento
    # debe detectar el tag ya existente, saltear su creacion, y todavia intentar el Release
    # -- nunca cortar antes de eso solo porque el tag ya existe.
    tag_exists=0
    if git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null; then
      tag_exists=1
    fi
    release_exists=0
    if gh release view "$VERSION" --repo "$REPO" >/dev/null 2>&1; then
      release_exists=1
    fi

    if [ "$tag_exists" -eq 1 ] && [ "$release_exists" -eq 1 ]; then
      echo "El tag '$VERSION' y el GitHub Release ya existen -- nada que hacer." >&2
      exit 1
    fi

    if [ "$tag_exists" -eq 0 ]; then
      git checkout main
      git pull origin main --ff-only
      git tag -a "$VERSION" -m "$VERSION" "$merge_commit"
      git push origin "refs/tags/$VERSION"
    fi

    if [ "$release_exists" -eq 0 ]; then
      gh release create "$VERSION" --repo "$REPO" --title "$VERSION" --generate-notes
    fi

    echo "$merge_commit"
    ;;

  sync-back)
    if ! git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null; then
      echo "El tag '$VERSION' no existe localmente -- correr el paso 'tag' primero." >&2
      exit 1
    fi

    branch="chore/sync-back-$VERSION"
    if git show-ref --verify --quiet "refs/heads/$branch"; then
      echo "La rama '$branch' ya existe localmente." >&2
      exit 1
    fi

    git checkout develop
    git pull origin develop --ff-only
    git checkout -b "$branch"
    git merge main --no-edit
    git push -u origin "$branch"

    BODY_FILE=$(mktemp)
    cat > "$BODY_FILE" << SYNCBACK_BODY_END
## Qué
Sync-back de main a develop tras cortar el tag $VERSION.

## Beneficio
El tag $VERSION queda en la ancestría de develop y git describe informa la versión correcta en los consumidores.

## Por qué
Sync-back obligatorio tras cortar el tag (ver agents/github.md, Proceso de Release).

## Cómo
Merge de main en la rama $branch y PR hacia develop.

Mergear con: \`gh pr merge <número de este PR> --merge\`

## Testing
Sin cambios de código propios. Tras mergear, correr \`cut-release.sh verify $REPO $VERSION\` para comprobar que el tag es ancestro de develop.
SYNCBACK_BODY_END

    pr_output=$(gh pr create --repo "$REPO" --base develop --head "$branch" \
      --title "fix(release): sync-back main a develop tras $VERSION" \
      --body-file "$BODY_FILE" 2>&1) || {
      echo "$pr_output" >&2
      exit 1
    }
    pr_number=$(echo "$pr_output" | parse_pr_number)
    if [ -z "$pr_number" ]; then
      echo "gh pr create no devolvio un numero de PR reconocible. Output: $pr_output" >&2
      exit 1
    fi
    echo "$pr_number"
    ;;

  verify)
    git fetch origin --tags --quiet
    git fetch origin main develop --quiet

    if ! git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null; then
      echo "El tag '$VERSION' no existe (ni local ni en origin) -- correr el paso 'tag' primero." >&2
      exit 1
    fi

    drift_script="$SCRIPT_DIR/../../repo-integrity/scripts/check-release-drift.sh"
    drift_out=$(MAIN_REF=origin/main DEVELOP_REF=origin/develop bash "$drift_script" 2>&1 || true)
    if echo "$drift_out" | grep -q '^DRIFT'; then
      echo "$drift_out" >&2
      echo "VERIFY FALLO: el tag no es ancestro de develop; el sync-back se mergeó como squash/rebase; rehacerlo con merge commit (ver PR #243)." >&2
      exit 1
    fi

    describe_tag=$(git describe --tags --abbrev=0 origin/develop 2>/dev/null || echo "")
    if [ "$describe_tag" != "$VERSION" ]; then
      echo "VERIFY FALLO: git describe --tags --abbrev=0 origin/develop devuelve '${describe_tag:-<nada>}', se esperaba '$VERSION'." >&2
      echo "El tag no es el último alcanzable desde develop; si el sync-back se mergeó como squash/rebase, rehacerlo con merge commit (ver PR #243)." >&2
      exit 1
    fi

    git describe --tags origin/develop
    ;;

  *)
    usage
    ;;
esac
