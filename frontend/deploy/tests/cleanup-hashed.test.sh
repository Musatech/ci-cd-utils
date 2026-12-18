#!/usr/bin/env bash
# shellcheck disable=SC2015 # pass e fail sempre retornam 0
# Teste do cleanup-hashed.sh com um `aws` falso. Não fala com a AWS.
# Precisa de bash e jq. Rode: bash frontend/deploy/tests/cleanup-hashed.test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../cleanup-hashed.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; fails=$((fails + 1)); }

# --- aws falso -------------------------------------------------------------
# Lê o bucket de $FAKE_BUCKET (linhas "chave<TAB>LastModified"), devolve
# list-objects-v2 em páginas de $FAKE_PAGE_SIZE e registra cada chamada em
# $FAKE_LOG. delete-objects grava as chaves em $FAKE_DELETED.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/aws" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "aws $*" >> "$FAKE_LOG"
[ "$1" = "s3api" ] || { echo "stub: comando inesperado: $*" >&2; exit 99; }
op="$2"; shift 2
prefix=""; token=""; delete_file=""
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) prefix="$2"; shift 2 ;;
    --continuation-token) token="$2"; shift 2 ;;
    --delete) delete_file="${2#file://}"; shift 2 ;;
    --no-paginate) shift ;;
    *) shift 2 ;;
  esac
done
case "$op" in
  list-objects-v2)
    start="${token:-0}"
    jq -R -s --arg prefix "$prefix" --argjson start "$start" --argjson size "${FAKE_PAGE_SIZE:-2}" '
      split("\n") | map(select(length > 0) | split("\t") | {Key: .[0], LastModified: .[1]})
      | map(select(.Key | startswith($prefix))) as $all
      | ($all[$start:$start + $size]) as $page
      | {Contents: $page, KeyCount: ($page | length), IsTruncated: (($start + $size) < ($all | length))}
      + (if ($start + $size) < ($all | length) then {NextContinuationToken: (($start + $size) | tostring)} else {} end)
      | if (.Contents | length) == 0 then del(.Contents) else . end' "$FAKE_BUCKET"
    ;;
  delete-objects)
    jq -r '.Objects[].Key' "$delete_file" >> "$FAKE_DELETED"
    if [ -n "${FAKE_DELETE_ERROR:-}" ]; then
      jq -n --arg k "$(jq -r '.Objects[0].Key' "$delete_file")" '{Errors: [{Key: $k, Code: "AccessDenied", Message: "stub"}]}'
    else
      echo '{}'
    fi
    ;;
  *) echo "stub: operação inesperada: $op" >&2; exit 99 ;;
esac
STUB
chmod +x "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH"

# Data N dias atrás, nos dois formatos que a AWS CLI devolve.
ago_z()    { jq -nr --argjson d "$1" '(now - $d * 86400) | floor | todateiso8601 | sub("Z$"; ".000Z")'; }
ago_plus() { jq -nr --argjson d "$1" '(now - $d * 86400) | floor | todateiso8601 | sub("Z$"; "+00:00")'; }

setup() {
  export FAKE_LOG="$tmp/log" FAKE_DELETED="$tmp/deleted" FAKE_BUCKET="$tmp/bucket"
  : > "$FAKE_LOG"; : > "$FAKE_DELETED"; : > "$FAKE_BUCKET"
  rm -rf "$tmp/dist"; mkdir -p "$tmp/dist"
  unset FAKE_PAGE_SIZE FAKE_DELETE_ERROR CLEANUP_DRY_RUN || true
}
obj() { printf '%s\t%s\n' "$1" "$2" >> "$FAKE_BUCKET"; }
build_file() { mkdir -p "$tmp/dist/$(dirname "$1")"; echo x > "$tmp/dist/$1"; }
run() { set +e; bash "$script" "$@" > "$tmp/out" 2>&1; rc=$?; set -e; }

# --- 1. caso principal, com paginação --------------------------------------
setup
build_file assets/index-NEW.js
build_file assets/vendor-SAME.js         # não mudou de nome: segue no build
build_file assets/sub/chunk-NEW.js        # subpasta
build_file index.html
obj assets/index-NEW.js        "$(ago_z 0)"
obj assets/vendor-SAME.js      "$(ago_plus 200)"   # velho, mas no build atual
obj assets/sub/chunk-NEW.js    "$(ago_z 90)"       # velho, mas no build atual
obj assets/index-OLD1.js       "$(ago_z 45)"       # velho e fora do build: apaga
obj assets/index-OLD2.js       "$(ago_plus 31)"    # velho e fora do build: apaga
obj assets/sub/chunk-OLD.js    "$(ago_z 60)"       # velho e fora do build: apaga
obj assets/index-RECENT.js     "$(ago_z 29)"       # fora do build, mas novo: fica
obj assets/index-YESTERDAY.js  "$(ago_plus 1)"     # fora do build, mas novo: fica
obj index.html                 "$(ago_z 400)"      # fora do prefixo: nunca listado
obj favicon.png                "$(ago_z 400)"
run my-bucket "$tmp/dist" assets 30
expected="$(printf '%s\n' assets/index-OLD1.js assets/index-OLD2.js assets/sub/chunk-OLD.js | LC_ALL=C sort)"
got="$(LC_ALL=C sort "$FAKE_DELETED")"
[ "$rc" -eq 0 ] && pass "1. sai com 0" || { fail "1. sai com $rc"; cat "$tmp/out"; }
[ "$got" = "$expected" ] && pass "1. apaga só o velho fora do build" || { fail "1. apagou: [$got] esperado: [$expected]"; cat "$tmp/out"; }
for k in assets/index-NEW.js assets/vendor-SAME.js assets/sub/chunk-NEW.js; do
  grep -qxF "$k" "$FAKE_DELETED" && fail "1. apagou arquivo do build atual: $k" || pass "1. não apaga o build atual: $k"
done
for k in assets/index-RECENT.js assets/index-YESTERDAY.js; do
  grep -qxF "$k" "$FAKE_DELETED" && fail "1. apagou objeto novo: $k" || pass "1. não apaga objeto novo: $k"
done
pages=$(grep -c 'list-objects-v2' "$FAKE_LOG")
[ "$pages" -eq 4 ] && pass "1. paginou (4 páginas de 2)" || fail "1. páginas: $pages, esperado 4"
grep -q -- '--continuation-token 6' "$FAKE_LOG" && pass "1. repassa o continuation token" || fail "1. não repassou o token"
grep -q -- '--prefix assets/' "$FAKE_LOG" && pass "1. lista só o prefixo assets/" || fail "1. prefixo errado"

# --- 2. pasta com hash não informada: nada acontece -------------------------
setup; build_file assets/a.js; obj assets/old.js "$(ago_z 99)"
run my-bucket "$tmp/dist" "" 30
[ "$rc" -eq 0 ] && [ ! -s "$FAKE_LOG" ] && pass "2. sem pasta informada, nenhuma chamada à AWS" || fail "2. chamou a AWS ou falhou ($rc)"

# --- 3. pasta ausente no build (ex.: CRA chamado com o padrão assets) --------
setup; build_file static/js/main.abc.js; obj assets/old.js "$(ago_z 99)"
run my-bucket "$tmp/dist" assets 30
[ "$rc" -eq 0 ] && [ ! -s "$FAKE_LOG" ] && pass "3. pasta ausente no build, nenhuma chamada" || fail "3. chamou a AWS ou falhou ($rc)"

# --- 4. pasta vazia no build: não apaga tudo ---------------------------------
setup; mkdir -p "$tmp/dist/assets"; obj assets/old.js "$(ago_z 99)"
run my-bucket "$tmp/dist" assets 30
[ "$rc" -eq 0 ] && [ ! -s "$FAKE_LOG" ] && pass "4. pasta vazia no build, nenhuma chamada" || fail "4. chamou a AWS ou falhou ($rc)"

# --- 5. dias inválidos ---------------------------------------------------------
for d in 0 -3 abc 1.5; do
  setup; build_file assets/a.js; obj assets/old.js "$(ago_z 99)"
  run my-bucket "$tmp/dist" assets "$d"
  [ "$rc" -ne 0 ] && [ ! -s "$FAKE_DELETED" ] && pass "5. dias '$d' recusado sem apagar" || fail "5. dias '$d' aceito ($rc)"
done

# --- 6. ensaio a seco ------------------------------------------------------------
setup; build_file assets/a.js; obj assets/old.js "$(ago_z 99)"
CLEANUP_DRY_RUN=true run my-bucket "$tmp/dist" assets 30
[ "$rc" -eq 0 ] && [ ! -s "$FAKE_DELETED" ] && grep -q 'apagar: assets/old.js' "$tmp/out" \
  && pass "6. dry run lista e não apaga" || fail "6. dry run ($rc)"

# --- 7. erro no delete-objects falha o passo ------------------------------------
setup; build_file assets/a.js; obj assets/old.js "$(ago_z 99)"
FAKE_DELETE_ERROR=1 run my-bucket "$tmp/dist" assets 30
[ "$rc" -ne 0 ] && grep -q 'AccessDenied' "$tmp/out" && pass "7. erro do S3 falha o passo" || fail "7. erro engolido ($rc)"

# --- 8. mais de 1000 para apagar: lotes de 1000 ---------------------------------
setup; build_file assets/a.js; obj assets/a.js "$(ago_z 99)"
old="$(ago_z 40)"
for i in $(seq 1 1205); do printf 'assets/old-%04d.js\t%s\n' "$i" "$old"; done >> "$FAKE_BUCKET"
export FAKE_PAGE_SIZE=1000
run my-bucket "$tmp/dist" assets 30
calls=$(grep -c 'delete-objects' "$FAKE_LOG"); n=$(wc -l < "$FAKE_DELETED" | tr -d ' ')
[ "$rc" -eq 0 ] && [ "$calls" -eq 2 ] && [ "$n" -eq 1205 ] && ! grep -qxF assets/a.js "$FAKE_DELETED" \
  && pass "8. 1205 objetos em 2 lotes, build atual intacto" || fail "8. rc=$rc chamadas=$calls apagados=$n"

# --- 9. bucket sem nada no prefixo ------------------------------------------------
setup; build_file assets/a.js
run my-bucket "$tmp/dist" assets 30
[ "$rc" -eq 0 ] && [ ! -s "$FAKE_DELETED" ] && pass "9. prefixo vazio no bucket" || fail "9. ($rc)"

# --- 10. barra no nome da pasta (static/) ------------------------------------------
setup; build_file static/js/main.new.js; obj static/js/main.new.js "$(ago_z 99)"; obj static/js/main.old.js "$(ago_z 99)"
run my-bucket "$tmp/dist" /static/ 30
[ "$rc" -eq 0 ] && [ "$(cat "$FAKE_DELETED")" = "static/js/main.old.js" ] && pass "10. '/static/' normalizado, CRA" || { fail "10. ($rc) apagou: $(cat "$FAKE_DELETED")"; cat "$tmp/out"; }

echo
if [ "$fails" -eq 0 ]; then echo "Todos os testes passaram."; else echo "$fails teste(s) falharam."; exit 1; fi
