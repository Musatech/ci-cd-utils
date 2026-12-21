#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check avalia a expressão com eval, depois de rodar
# Teste do cleanup-hashed.sh com um `aws` falso. Não fala com a AWS.
# Precisa de bash e jq. Rode: bash frontend/deploy/tests/cleanup-hashed.test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../cleanup-hashed.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

STATE_KEY=".deploy/superseded.tsv"
DAY=86400
T0=1800000000   # um "agora" fixo; cada cenário anda a partir dele

fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; fails=$((fails + 1)); }

# --- aws falso -------------------------------------------------------------
# O bucket é a pasta $FAKE_S3 (um arquivo por chave). list-objects-v2 devolve
# páginas de $FAKE_PAGE_SIZE; cada chamada fica em $FAKE_LOG e cada chave
# apagada em $FAKE_DELETED.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/aws" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "aws $*" >> "$FAKE_LOG"
[ "$1" = "s3api" ] || { echo "stub: comando inesperado: $*" >&2; exit 99; }
op="$2"; shift 2
prefix=""; token=""; delete_file=""; key=""; body=""; outfile=""
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) prefix="$2"; shift 2 ;;
    --continuation-token) token="$2"; shift 2 ;;
    --delete) delete_file="${2#file://}"; shift 2 ;;
    --key) key="$2"; shift 2 ;;
    --body) body="$2"; shift 2 ;;
    --no-paginate) shift ;;
    --*) shift 2 ;;
    *) outfile="$1"; shift ;;
  esac
done
case "$op" in
  list-objects-v2)
    start="${token:-0}"
    (cd "$FAKE_S3" && find . -type f | sed 's|^\./||' | LC_ALL=C sort) \
      | jq -R -s --arg prefix "$prefix" --argjson start "$start" --argjson size "${FAKE_PAGE_SIZE:-2}" '
        split("\n") | map(select(length > 0) | select(startswith($prefix)) | {Key: .}) as $all
        | ($all[$start:$start + $size]) as $page
        | if ($all | length) == 0 then empty else
            {Contents: $page, IsTruncated: (($start + $size) < ($all | length))}
            + (if ($start + $size) < ($all | length) then {NextContinuationToken: (($start + $size) | tostring)} else {} end)
          end'
    ;;
  get-object)
    [ -z "${FAKE_GET_ERROR:-}" ] || { echo "stub: AccessDenied" >&2; exit 254; }
    cp "$FAKE_S3/$key" "$outfile"; echo '{}'
    ;;
  put-object)
    [ -z "${FAKE_PUT_ERROR:-}" ] || { echo "stub: AccessDenied" >&2; exit 254; }
    mkdir -p "$FAKE_S3/$(dirname "$key")"; cp "$body" "$FAKE_S3/$key"; echo '{}'
    ;;
  delete-objects)
    if [ -n "${FAKE_DELETE_ERROR:-}" ]; then
      jq -n --arg k "$(jq -r '.Objects[0].Key' "$delete_file")" '{Errors: [{Key: $k, Code: "AccessDenied", Message: "stub"}]}'
    else
      jq -r '.Objects[].Key' "$delete_file" | while IFS= read -r k; do
        rm -f "$FAKE_S3/$k"; echo "$k" >> "$FAKE_DELETED"
      done
      # Com Quiet e sem erro a AWS CLI não imprime nada.
    fi
    ;;
  *) echo "stub: operação inesperada: $op" >&2; exit 99 ;;
esac
STUB
chmod +x "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH"

setup() {
  export FAKE_LOG="$tmp/log" FAKE_DELETED="$tmp/deleted" FAKE_S3="$tmp/s3"
  : > "$FAKE_LOG"; : > "$FAKE_DELETED"
  rm -rf "$tmp/s3" "$tmp/dist"; mkdir -p "$tmp/s3" "$tmp/dist"
  unset FAKE_PAGE_SIZE FAKE_DELETE_ERROR FAKE_GET_ERROR FAKE_PUT_ERROR CLEANUP_DRY_RUN || true
}
obj() { mkdir -p "$FAKE_S3/$(dirname "$1")"; echo x > "$FAKE_S3/$1"; }
build_file() { mkdir -p "$tmp/dist/$(dirname "$1")"; echo x > "$tmp/dist/$1"; }
state() { mkdir -p "$FAKE_S3/.deploy"; printf '%s\t%s\n' "$1" "$2" >> "$FAKE_S3/$STATE_KEY"; }   # chave, epoch
has() { [ -f "$FAKE_S3/$1" ]; }
state_of() { awk -F'\t' -v k="$1" '$1 == k { print $2 }' "$FAKE_S3/$STATE_KEY" 2>/dev/null; }
# Um deploy: troca o build local, "sobe" os arquivos e roda a limpeza no instante dado.
deploy() {  # deploy <epoch> <arquivo>...
  local at="$1"; shift
  rm -rf "$tmp/dist"; mkdir -p "$tmp/dist"
  for f in "$@"; do build_file "$f"; obj "$f"; done
  : > "$FAKE_DELETED"
  run_at "$at" my-bucket "$tmp/dist" assets 30
}
run_at() { local at="$1"; shift; set +e; CLEANUP_NOW="$at" bash "$script" "$@" > "$tmp/out" 2>&1; rc=$?; set -e; }
check() { if eval "$2"; then pass "$1"; else fail "$1"; cat "$tmp/out"; fi; }

# --- 1. deploy frequente: o arquivo sai 30 dias depois de sair do build -------
setup
deploy "$T0" assets/index-A.js assets/vendor-SAME.js assets/sub/chunk-A.js
check "1. primeiro deploy: nada fora do build, nada apagado" '[ "$rc" -eq 0 ] && [ ! -s "$FAKE_DELETED" ] && ! has "$STATE_KEY"'
deploy $((T0 + 1 * DAY)) assets/index-B.js assets/vendor-SAME.js assets/sub/chunk-B.js
check "1. segundo deploy: o build anterior fica no bucket" '[ "$rc" -eq 0 ] && has assets/index-A.js && has assets/sub/chunk-A.js'
check "1. e passa a contar de agora no estado" '[ "$(state_of assets/index-A.js)" = "$((T0 + 1 * DAY))" ] && [ -z "$(state_of assets/vendor-SAME.js)" ]'
deploy $((T0 + 20 * DAY)) assets/index-C.js assets/vendor-SAME.js assets/sub/chunk-C.js
check "1. 19 dias depois: A e B continuam" 'has assets/index-A.js && has assets/index-B.js && [ ! -s "$FAKE_DELETED" ]'
check "1. a data de A não anda" '[ "$(state_of assets/index-A.js)" = "$((T0 + 1 * DAY))" ] && [ "$(state_of assets/index-B.js)" = "$((T0 + 20 * DAY))" ]'
deploy $((T0 + 32 * DAY)) assets/index-D.js assets/vendor-SAME.js assets/sub/chunk-D.js
expected="$(printf '%s\n' assets/index-A.js assets/sub/chunk-A.js | LC_ALL=C sort)"
check "1. 31 dias depois de sair: só A é apagado" '[ "$rc" -eq 0 ] && [ "$(LC_ALL=C sort "$FAKE_DELETED")" = "$expected" ]'
check "1. B, C, o build atual e o arquivo que nunca mudou ficam" 'has assets/index-B.js && has assets/index-C.js && has assets/index-D.js && has assets/vendor-SAME.js && has assets/sub/chunk-D.js'
check "1. A sai do estado; B e C seguem com a data deles" '[ -z "$(state_of assets/index-A.js)" ] && [ "$(state_of assets/index-B.js)" = "$((T0 + 20 * DAY))" ] && [ "$(state_of assets/index-C.js)" = "$((T0 + 32 * DAY))" ]'

# --- 2. deploy raro: o build anterior NÃO some no deploy seguinte ------------
setup
deploy "$T0" assets/index-A.js assets/chunk-A.js
deploy $((T0 + 180 * DAY)) assets/index-B.js assets/chunk-B.js
check "2. deploy 180 dias depois: o build anterior fica" '[ "$rc" -eq 0 ] && [ ! -s "$FAKE_DELETED" ] && has assets/index-A.js && has assets/chunk-A.js'
deploy $((T0 + 200 * DAY)) assets/index-C.js assets/chunk-C.js
check "2. 20 dias depois: ainda fica" '[ ! -s "$FAKE_DELETED" ] && has assets/index-A.js'
deploy $((T0 + 211 * DAY)) assets/index-D.js assets/chunk-D.js
check "2. 31 dias depois de sair: A é apagado, B e C não" '! has assets/index-A.js && ! has assets/chunk-A.js && has assets/index-B.js && has assets/index-C.js'

# --- 3. bucket que vem da action antiga, sem estado ---------------------------
setup
obj assets/index-OLD.js; obj assets/chunk-OLD.js; obj index.html; obj favicon.png
deploy "$T0" assets/index-NEW.js
check "3. sem estado: nada apagado, tudo conta de agora" '[ "$rc" -eq 0 ] && [ ! -s "$FAKE_DELETED" ] && [ "$(state_of assets/index-OLD.js)" = "$T0" ] && [ "$(state_of assets/chunk-OLD.js)" = "$T0" ]'
check "3. o estado só tem chave da pasta com hash" '! grep -q "index.html\|favicon" "$FAKE_S3/$STATE_KEY"'

# --- 4. arquivo que volta para o build deixa de contar -------------------------
setup
deploy "$T0" assets/index-A.js
deploy $((T0 + 1 * DAY)) assets/index-B.js
deploy $((T0 + 2 * DAY)) assets/index-A.js          # voltou (revert)
check "4. voltou ao build: sai do estado" '[ -z "$(state_of assets/index-A.js)" ] && [ "$(state_of assets/index-B.js)" = "$((T0 + 2 * DAY))" ]'
deploy $((T0 + 40 * DAY)) assets/index-C.js
check "4. e ao sair de novo conta do zero" 'has assets/index-A.js && [ "$(state_of assets/index-A.js)" = "$((T0 + 40 * DAY))" ] && ! has assets/index-B.js'

# --- 5. paginação da listagem ---------------------------------------------------
setup
for i in 1 2 3 4 5 6 7; do obj "assets/old-$i.js"; done
build_file assets/new.js; obj assets/new.js
run_at "$T0" my-bucket "$tmp/dist" assets 30
pages=$(grep -c -- '--prefix assets/' "$FAKE_LOG")
check "5. listou as 8 chaves em 4 páginas de 2" '[ "$rc" -eq 0 ] && [ "$pages" -eq 4 ] && [ "$(wc -l < "$FAKE_S3/$STATE_KEY" | tr -d " ")" -eq 7 ]'
check "5. repassa o continuation token" 'grep -q -- "--continuation-token 6" "$FAKE_LOG"'

# --- 6. pasta com hash não informada, ausente ou vazia: nenhuma chamada --------
setup; build_file assets/a.js; obj assets/old.js; state assets/old.js 1
run_at "$T0" my-bucket "$tmp/dist" "" 30
check "6. sem pasta informada, nenhuma chamada à AWS" '[ "$rc" -eq 0 ] && [ ! -s "$FAKE_LOG" ]'
setup; build_file static/js/main.abc.js; obj assets/old.js; state assets/old.js 1
run_at "$T0" my-bucket "$tmp/dist" assets 30
check "6. pasta ausente no build (CRA com o padrão assets), nenhuma chamada" '[ "$rc" -eq 0 ] && [ ! -s "$FAKE_LOG" ]'
setup; mkdir -p "$tmp/dist/assets"; obj assets/old.js; state assets/old.js 1
run_at "$T0" my-bucket "$tmp/dist" assets 30
check "6. pasta vazia no build, nenhuma chamada" '[ "$rc" -eq 0 ] && [ ! -s "$FAKE_LOG" ]'

# --- 7. dias inválidos -------------------------------------------------------------
for d in 0 -3 abc 1.5; do
  setup; build_file assets/a.js; obj assets/old.js; state assets/old.js 1
  run_at "$T0" my-bucket "$tmp/dist" assets "$d"
  check "7. dias '$d' recusado sem apagar" '[ "$rc" -ne 0 ] && has assets/old.js'
done

# --- 8. ensaio a seco: lista, não apaga e não grava o estado ------------------------
setup; build_file assets/a.js; obj assets/a.js; obj assets/old.js; obj assets/new-orphan.js; state assets/old.js 1
before="$(cat "$FAKE_S3/$STATE_KEY")"
set +e; CLEANUP_DRY_RUN=true CLEANUP_NOW="$T0" bash "$script" my-bucket "$tmp/dist" assets 30 > "$tmp/out" 2>&1; rc=$?; set -e
check "8. dry run lista e não mexe em nada" '[ "$rc" -eq 0 ] && has assets/old.js && grep -q "apagar: assets/old.js" "$tmp/out" && [ "$(cat "$FAKE_S3/$STATE_KEY")" = "$before" ] && ! grep -q "put-object\|delete-objects" "$FAKE_LOG"'

# --- 9. erros da AWS falham o passo -------------------------------------------------
setup; build_file assets/a.js; obj assets/a.js; obj assets/old.js; state assets/old.js 1
export FAKE_DELETE_ERROR=1; run_at "$T0" my-bucket "$tmp/dist" assets 30
check "9. erro no delete-objects falha o passo" '[ "$rc" -ne 0 ] && grep -q AccessDenied "$tmp/out" && has assets/old.js'
setup; build_file assets/a.js; obj assets/a.js; obj assets/old.js; state assets/old.js 1
export FAKE_PUT_ERROR=1; run_at "$T0" my-bucket "$tmp/dist" assets 30
check "9. erro ao gravar o estado falha antes de apagar" '[ "$rc" -ne 0 ] && has assets/old.js && ! grep -q delete-objects "$FAKE_LOG"'
setup; build_file assets/a.js; obj assets/a.js; obj assets/old.js; state assets/old.js 1
export FAKE_GET_ERROR=1; run_at "$T0" my-bucket "$tmp/dist" assets 30
check "9. erro ao ler o estado falha sem apagar" '[ "$rc" -ne 0 ] && has assets/old.js && ! grep -q "put-object\|delete-objects" "$FAKE_LOG"'

# --- 10. linha estragada no estado: o arquivo volta a contar de agora ----------------
setup; build_file assets/a.js; obj assets/a.js; obj assets/x.js; obj assets/y.js
state assets/x.js "não-é-data"; printf 'assets/y.js\n' >> "$FAKE_S3/$STATE_KEY"
run_at "$T0" my-bucket "$tmp/dist" assets 30
check "10. estado inválido não apaga; conta de agora" '[ "$rc" -eq 0 ] && has assets/x.js && has assets/y.js && [ "$(state_of assets/x.js)" = "$T0" ] && [ "$(state_of assets/y.js)" = "$T0" ]'

# --- 11. mais de 1000 para apagar: lotes de 1000 ---------------------------------------
setup; build_file assets/a.js; obj assets/a.js
mkdir -p "$FAKE_S3/assets" "$FAKE_S3/.deploy"
for i in $(seq 1 1205); do
  k="$(printf 'assets/old-%04d.js' "$i")"; : > "$FAKE_S3/$k"; printf '%s\t1\n' "$k"
done > "$FAKE_S3/$STATE_KEY"
export FAKE_PAGE_SIZE=1000
run_at "$T0" my-bucket "$tmp/dist" assets 30
calls=$(grep -c 'delete-objects' "$FAKE_LOG"); n=$(wc -l < "$FAKE_DELETED" | tr -d ' ')
check "11. 1205 objetos em 2 lotes, build atual intacto" '[ "$rc" -eq 0 ] && [ "$calls" -eq 2 ] && [ "$n" -eq 1205 ] && has assets/a.js && [ ! -s "$FAKE_S3/$STATE_KEY" ]'

# --- 12. barra no nome da pasta (static/), CRA ------------------------------------------
setup; build_file static/js/main.new.js; obj static/js/main.new.js; obj static/js/main.old.js; state static/js/main.old.js 1
run_at "$T0" my-bucket "$tmp/dist" /static/ 30
check "12. '/static/' normalizado" '[ "$rc" -eq 0 ] && [ "$(cat "$FAKE_DELETED")" = "static/js/main.old.js" ] && has static/js/main.new.js'

# --- 13. link simbólico no build: o sync sobe o arquivo, então ele é do build ---------
setup; build_file assets/a.js; obj assets/a.js; echo x > "$tmp/dist/real.js"; ln -s ../real.js "$tmp/dist/assets/link.js"
obj assets/link.js; state assets/link.js 1
run_at "$T0" my-bucket "$tmp/dist" assets 30
check "13. arquivo que é link no build não é apagado" '[ "$rc" -eq 0 ] && has assets/link.js && [ ! -s "$FAKE_DELETED" ]'

# --- 14. nome com TAB: a limpeza é pulada inteira ----------------------------------------
tab="$(printf '\t')"
setup; build_file assets/x; obj assets/x; obj "assets/x${tab}1"; obj assets/old.js; state assets/old.js 1
run_at "$T0" my-bucket "$tmp/dist" assets 30
check "14. chave com TAB no bucket: nada apagado, estado intacto" '[ "$rc" -eq 0 ] && has assets/x && has assets/old.js && grep -q "limpeza pulada" "$tmp/out" && ! grep -q "put-object\|delete-objects" "$FAKE_LOG"'
setup; build_file assets/a.js; build_file "assets/b${tab}c.js"; obj assets/old.js; state assets/old.js 1
run_at "$T0" my-bucket "$tmp/dist" assets 30
check "14. arquivo com TAB no build: nenhuma chamada à AWS" '[ "$rc" -eq 0 ] && has assets/old.js && [ ! -s "$FAKE_LOG" ]'

echo
if [ "$fails" -eq 0 ]; then echo "Todos os testes passaram."; else echo "$fails teste(s) falharam."; exit 1; fi
