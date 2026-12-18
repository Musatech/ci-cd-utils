#!/usr/bin/env bash
# Apaga da pasta com hash do bucket (ex.: assets/) os objetos que não estão no
# build atual e têm mais de N dias. Nunca toca um arquivo do build atual.
#
# Uso: cleanup-hashed.sh <bucket> <pasta_local_do_build> <pasta_com_hash> <dias>
#   ex.: cleanup-hashed.sh hub-front-stg ./dist assets 30
#
# Sai sem apagar nada quando a pasta com hash não foi informada, não existe no
# build ou está vazia. Variável opcional: CLEANUP_DRY_RUN=true só lista.
set -euo pipefail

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

# Chaves do build atual, no formato do bucket (assets/nome-hash.js).
(cd "$local_dir" && find . -type f | sed "s|^\./|$hashed/|") | LC_ALL=C sort -u > "$work/current"
if [ ! -s "$work/current" ]; then
  echo "A pasta '$hashed/' do build está vazia: nada a limpar."
  exit 0
fi

cutoff=$(( $(date +%s) - days * 86400 ))

# Lista o prefixo página por página e guarda as chaves mais velhas que o corte.
: > "$work/old"
token=""
pages=0
listed=0
while :; do
  args=(s3api list-objects-v2 --bucket "$bucket" --prefix "$hashed/" --max-keys 1000 --no-paginate --output json)
  if [ -n "$token" ]; then
    args+=(--continuation-token "$token")
  fi
  aws "${args[@]}" > "$work/page.json"
  pages=$((pages + 1))
  listed=$((listed + $(jq '.Contents // [] | length' "$work/page.json")))

  # LastModified vem como 2026-12-18T10:00:00+00:00 ou 2026-12-18T10:00:00.000Z.
  jq -r --argjson cutoff "$cutoff" '
    .Contents // [] | .[]
    | select((.LastModified | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) < $cutoff)
    | .Key' "$work/page.json" >> "$work/old"

  token="$(jq -r '.NextContinuationToken // empty' "$work/page.json")"
  truncated="$(jq -r '.IsTruncated // false' "$work/page.json")"
  if [ "$truncated" != "true" ] || [ -z "$token" ]; then
    break
  fi
done

# Candidatos = velhos que não estão no build atual.
LC_ALL=C sort -u "$work/old" > "$work/old.sorted"
LC_ALL=C comm -23 "$work/old.sorted" "$work/current" > "$work/delete"
total=$(wc -l < "$work/delete" | tr -d ' ')

echo "Limpeza de s3://$bucket/$hashed/: $listed objetos em $pages página(s), $(wc -l < "$work/current" | tr -d ' ') no build atual, $total para apagar (mais de $days dias e fora do build)."

if [ "$total" -eq 0 ]; then
  exit 0
fi

sed 's/^/  apagar: /' "$work/delete"

if [ "${CLEANUP_DRY_RUN:-false}" = "true" ]; then
  echo "CLEANUP_DRY_RUN=true: nada foi apagado."
  exit 0
fi

# delete-objects aceita até 1000 chaves por chamada.
split -l 1000 "$work/delete" "$work/batch."
for batch in "$work"/batch.*; do
  jq -R -s '{Objects: (split("\n") | map(select(length > 0)) | map({Key: .})), Quiet: true}' "$batch" > "$work/req.json"
  aws s3api delete-objects --bucket "$bucket" --delete "file://$work/req.json" --output json > "$work/resp.json"
  errors=$(jq '.Errors // [] | length' "$work/resp.json")
  if [ "$errors" -gt 0 ]; then
    echo "::error::delete-objects devolveu $errors erro(s):"
    jq -r '.Errors[] | "  \(.Key): \(.Code) \(.Message)"' "$work/resp.json"
    exit 1
  fi
done

echo "Apagados $total objeto(s) antigos de s3://$bucket/$hashed/."
