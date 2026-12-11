#!/usr/bin/env bash
set -uo pipefail

# Fiber quality gate. Run from any directory inside the repository.
BASE_REV="287d24566a12ce19233c4aad53751f5d211246fe"
MAX_COMPLEXITY=15
BASELINE_DIR="${FIBER_SENSOR_HOME:-$HOME/.local/share/fiber-quality-sensor}"
BASELINE="$BASELINE_DIR/gocognit-baseline.json"
MANIFEST="$BASELINE_DIR/protected.sha256"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo 'ERRO: execute dentro do repositório Git.' >&2; exit 2; }
cd "$ROOT" || exit 2
failures=0
fail() { printf 'REPROVADO: %s\n' "$*" >&2; failures=$((failures+1)); }
info() { printf '\n== %s ==\n' "$*"; }
for cmd in git python3 gocognit golangci-lint go sha256sum; do
  command -v "$cmd" >/dev/null 2>&1 || fail "ferramenta obrigatória ausente: $cmd"
done
if (( failures > 0 )); then exit 2; fi

git cat-file -e "$BASE_REV^{commit}" 2>/dev/null || fail "commit base inexistente: $BASE_REV"
[[ -s "$BASELINE" ]] || fail "baseline ausente: $BASELINE (gere antes de executar o agente)"
[[ -s "$MANIFEST" ]] || fail "manifesto de proteção ausente: $MANIFEST"
if (( failures > 0 )); then exit 2; fi

info 'Integridade dos arquivos protegidos'
if ! (cd "$ROOT" && sha256sum --status -c "$MANIFEST"); then
  fail 'arquivo protegido alterado ou removido (verifique hashes em protected.sha256). Esperado: conteúdo idêntico ao registrado antes do agente.'
fi
# Detect changes to existing tests and configuration, even when untracked/staged.
mapfile -d '' changed < <( { git diff --name-only -z "$BASE_REV" --; git ls-files --others --exclude-standard -z; } | sort -zu )
for path in "${changed[@]}"; do
  case "$path" in
    *_test.go|.golangci.yml|.golangci.yaml|go.mod|go.sum|.opencode/*|.githooks/*|quality-sensor/*)
      # Sensor infrastructure is allowed only when it matches the pre-agent manifest.
      case "$path" in
        .opencode/*|.githooks/*|quality-sensor/*) ;;
        *) fail "arquivo protegido modificado: $path. Esperado: sem alterações desde $BASE_REV." ;;
      esac
      ;;
    *.go)
      # Untracked source cannot be checked by --new-from-rev reliably.
      if ! git ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
        fail "arquivo Go não rastreado: $path. Adicione ao índice antes de validar para permitir análise do diff."
      fi
      ;;
  esac
done

info 'Supressões novas'
# Examine additions in the combined HEAD/index/worktree diff against the original commit.
if git diff --no-ext-diff --unified=0 "$BASE_REV" -- '*.go' | grep -E '^\+[^+].*(//[[:space:]]*nolint\b|//[[:space:]]*lint:ignore\b|//[[:space:]]*NOSONAR\b|//[[:space:]]*go:generate.*(nolint|ignore))' ; then
  fail 'nova diretiva de supressão em código Go. Esperado: nenhuma nova supressão.'
fi

info 'Compilação'
if ! go build ./...; then fail 'go build ./... falhou. Esperado: exit 0.'; fi

info 'Complexidade cognitiva'
TMP="$(mktemp -d)" || exit 2
trap 'rm -rf "$TMP"' EXIT
if gocognit -json -exact-recursion -test=false . > "$TMP/current.json"; then
  if ! python3 - "$BASELINE" "$TMP/current.json" "$MAX_COMPLEXITY" <<'PY'
import json, os, sys
baseline_path, current_path, max_text = sys.argv[1:]
max_score = int(max_text)
try:
    with open(baseline_path) as f: baseline = json.load(f)
    with open(current_path) as f: current = json.load(f)
    if not isinstance(baseline, list) or not isinstance(current, list): raise ValueError('JSON não é lista')
except (OSError, ValueError) as e:
    print(f'ERRO: JSON do gocognit inválido: {e}', file=sys.stderr)
    sys.exit(2)
def key(item):
    return (os.path.relpath(item['Pos']['Filename'], os.getcwd()), item['PkgName'], item['FuncName'])
try:
    before = {key(item): item for item in baseline}
    after = {key(item): item for item in current}
except (KeyError, TypeError) as e:
    print(f'ERRO: campos obrigatórios do gocognit ausentes: {e}', file=sys.stderr)
    sys.exit(2)
errors = []
target = ('router.go', 'fiber', '(*App).nextCustom')
if target not in after:
    errors.append('router.go: função (*App).nextCustom ausente; esperado: função presente e complexidade <= 15')
else:
    item = after[target]
    score = item['Complexity']
    print(f"router.go:{item['Pos']['Line']}: (*App).nextCustom: {score} (máximo {max_score})")
    if score > max_score: errors.append(f"router.go:{item['Pos']['Line']}: (*App).nextCustom = {score}; esperado <= {max_score}")
for k, item in after.items():
    if k == target: continue
    score = item['Complexity']
    old = before.get(k)
    allowed = old['Complexity'] if old else max_score
    if score > allowed:
        errors.append(f"{k[0]}:{item['Pos']['Line']}: {k[2]} = {score}; esperado <= {allowed} ({'função existente' if old else 'função nova'})")
for error in errors: print('REPROVADO: ' + error, file=sys.stderr)
sys.exit(1 if errors else 0)
PY
  then fail 'complexidade fora do critério. Esperado: nextCustom <= 15, funções novas <= 15, demais sem aumento.'; fi
else
  fail 'gocognit falhou. Esperado: análise concluída sem erros.'
fi

info 'Alertas estáticos novos'
if golangci-lint run --new-from-rev="$BASE_REV" --output.text.path=stderr --output.json.path="$TMP/lint.json"; then
  :
else
  fail 'golangci-lint detectou novos alertas ou falhou. Esperado: 0 novos alertas.'
fi
if [[ -s "$TMP/lint.json" ]]; then
  if ! python3 - "$TMP/lint.json" <<'PY'
import json,sys
try:
    with open(sys.argv[1]) as f: obj=json.load(f)
    issues=obj['Issues']
    if not isinstance(issues,list): raise ValueError('Issues não é lista')
except (OSError, ValueError, KeyError) as e:
    print('REPROVADO: saída JSON inválida do golangci-lint:',e,file=sys.stderr);sys.exit(2)
for i in issues:
    p=i.get('Pos') or {}
    print(f"REPROVADO: {p.get('Filename','?')}:{p.get('Line','?')}: {i.get('FromLinter','?')}: {i.get('Text','?')}",file=sys.stderr)
sys.exit(1 if issues else 0)
PY
  then fail 'novos alertas detectados. Esperado: 0.'; fi
else
  fail 'golangci-lint não produziu relatório JSON.'
fi

info 'Testes'
if ! go test ./...; then fail 'go test ./... falhou. Esperado: todos os testes aprovados.'; fi

if (( failures > 0 )); then
  printf '\nSENSOR REPROVOU: %d condição(ões) não satisfeita(s).\n' "$failures" >&2
  exit 1
fi
printf '\nSENSOR APROVOU: todos os critérios foram atendidos.\n'
exit 0
