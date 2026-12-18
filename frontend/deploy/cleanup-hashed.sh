#!/usr/bin/env bash
# Limpa a pasta com hash do bucket (ex.: assets/): apaga o arquivo que está fora
# do build há mais de N dias. Nunca toca um arquivo do build atual.
#
# Uso: cleanup-hashed.sh <bucket> <pasta_local_do_build> <pasta_com_hash> <dias>
#   ex.: cleanup-hashed.sh hub-front-stg ./dist assets 30
#
# A data em que cada arquivo saiu do build fica no próprio bucket, em
# .deploy/superseded.tsv (uma linha "chave<TAB>epoch"). O LastModified do objeto
# não serve para isso: ele diz quando o arquivo subiu pela última vez, e num
# front com deploy raro o build anterior inteiro já teria mais de N dias no
# deploy seguinte. Sem o arquivo de estado (primeiro deploy, ou estado perdido),
# todo arquivo fora do build passa a contar a partir de agora.
#
# Sai sem apagar nada quando a pasta com hash não foi informada, não existe no
# build ou está vazia.
#
# Variáveis opcionais:
#   CLEANUP_DRY_RUN=true  só lista; não apaga nem grava o estado
#   CLEANUP_NOW=<epoch>   o "agora" da conta (para teste)
set -euo pipefail

STATE_KEY=".deploy/superseded.tsv"

bucket="${1:?bucket}"
dist="${2:?pasta do build}"
hashed="${3-}"
days="${4:?dias de retenção}"

hashed="${hashed#/}"
hashed="${hashed%/}"

if [ -z "$hashed" ]; then
  echo "Pasta com hash não informada: nada a limpar."
  exit 0
fi

if ! [[ "$days" =~ ^[0-9]+$ ]] || [ "$days" -lt 1 ]; then
  echo "::error::Dias de retenção inválido: '$days' (use um inteiro >= 1)."
  exit 1
fi

local_dir="$dist/$hashed"
if [ ! -d "$local_dir" ]; then
  echo "O build não tem '$hashed/': nada a limpar."
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# As listas são uma chave por linha e o estado separa por TAB. Um nome com TAB ou
# quebra de linha embaralharia as chaves, então com um nome assim nada é limpo.
skip_odd_names() {
  echo "::warning::Há arquivo com TAB ou quebra de linha no nome em '$hashed/': limpeza pulada."
  exit 0
}
if [ -n "$(find -L "$local_dir" -name $'*[\t\r\n]*' -print -quit)" ]; then
  skip_odd_names
fi

# Chaves do build atual, no formato do bucket (assets/nome-hash.js). O -L segue
# link simbólico, como o aws s3 sync faz ao subir.
(cd "$local_dir" && find -L . -type f | sed "s|^\./|$hashed/|") | LC_ALL=C sort -u > "$work/current"
if [ ! -s "$work/current" ]; then
  echo "A pasta '$hashed/' do build está vazia: nada a limpar."
  exit 0
fi

now="${CLEANUP_NOW:-$(date +%s)}"
cutoff=$(( now - days * 86400 ))

# Escreve em stdout as chaves do bucket que começam com o prefixo, página por página.
list_keys() {
  local prefix="$1" token="" args
  while :; do
    args=(s3api list-objects-v2 --bucket "$bucket" --prefix "$prefix" --max-keys 1000 --no-paginate --output json)
    if [ -n "$token" ]; then
      args+=(--continuation-token "$token")
    fi
    aws "${args[@]}" > "$work/page.json"
    if jq -e '[.Contents // [] | .[].Key | select(test("[\t\r\n]"))] | length > 0' "$work/page.json" > /dev/null; then
      : > "$work/odd"
    fi
    jq -r '.Contents // [] | .[].Key' "$work/page.json"
    token="$(jq -r 'if .IsTruncated then .NextContinuationToken // "" else "" end' "$work/page.json")"
    if [ -z "$token" ]; then
      break
    fi
  done
}

list_keys "$hashed/" > "$work/listed"
if [ -e "$work/odd" ]; then
  skip_odd_names
fi
LC_ALL=C sort -u "$work/listed" > "$work/bucket"

# Fora do build = está no bucket e não está no build atual.
LC_ALL=C comm -23 "$work/bucket" "$work/current" > "$work/orphans"

# Estado do deploy anterior: quando cada arquivo saiu do build.
: > "$work/state"
has_state=false
list_keys "$STATE_KEY" > "$work/state.listed"
if grep -qxF "$STATE_KEY" "$work/state.listed"; then
  has_state=true
  aws s3api get-object --bucket "$bucket" --key "$STATE_KEY" "$work/state" > /dev/null
fi

# Quem já estava no estado mantém a data; quem saiu do build agora ganha a de agora.
# Linha do estado sem epoch válido é ignorada (o arquivo volta a contar de agora).
awk -F'\t' -v now="$now" -v state="$work/state" '
  BEGIN {
    while ((getline line < state) > 0) {
      split(line, f, "\t")
      if (f[2] ~ /^[0-9]+$/) since[f[1]] = f[2]
    }
  }
  { print $0 "\t" (($0 in since) ? since[$0] : now) }
' "$work/orphans" > "$work/marked"

awk -F'\t' -v cutoff="$cutoff" '$2 <  cutoff { print $1 }' "$work/marked" > "$work/delete"
awk -F'\t' -v cutoff="$cutoff" '$2 >= cutoff'              "$work/marked" > "$work/keep"

count() { wc -l < "$1" | tr -d ' '; }
total=$(count "$work/delete")
fresh=$(awk -F'\t' -v now="$now" '$2 == now' "$work/marked" | wc -l | tr -d ' ')

echo "Limpeza de s3://$bucket/$hashed/: $(count "$work/bucket") no bucket, $(count "$work/current") no build atual, $(count "$work/orphans") fora do build ($fresh desde agora), $total para apagar (fora do build há mais de $days dias)."

if [ "$total" -gt 0 ]; then
  sed 's/^/  apagar: /' "$work/delete"
fi

if [ "${CLEANUP_DRY_RUN:-false}" = "true" ]; then
  echo "CLEANUP_DRY_RUN=true: nada foi apagado e o estado não foi gravado."
  exit 0
fi

# O estado vai antes do delete: se a gravação falhar, nada é apagado. Se o delete
# falhar depois, o arquivo que sobrou volta a contar de agora no próximo deploy.
if [ -s "$work/keep" ] || [ "$has_state" = "true" ]; then
  aws s3api put-object --bucket "$bucket" --key "$STATE_KEY" --body "$work/keep" \
    --content-type "text/plain" --cache-control "no-store" > /dev/null
fi

if [ "$total" -eq 0 ]; then
  exit 0
fi

# delete-objects aceita até 1000 chaves por chamada.
split -l 1000 "$work/delete" "$work/batch."
for batch in "$work"/batch.*; do
  jq -R -s '{Objects: (split("\n") | map(select(length > 0)) | map({Key: .})), Quiet: true}' "$batch" > "$work/req.json"
  aws s3api delete-objects --bucket "$bucket" --delete "file://$work/req.json" --output json > "$work/resp.json"
  # Com Quiet e sem erro a resposta pode vir vazia; -s trata isso como zero erros.
  errors=$(jq -s 'map(.Errors // []) | add // [] | length' "$work/resp.json")
  if [ "$errors" -gt 0 ]; then
    echo "::error::delete-objects devolveu $errors erro(s):"
    jq -r '.Errors // [] | .[] | "  \(.Key): \(.Code) \(.Message)"' "$work/resp.json"
    exit 1
  fi
done

echo "Apagados $total objeto(s) antigos de s3://$bucket/$hashed/."
