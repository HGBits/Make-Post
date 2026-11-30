#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' 'CALL' >> "$CURL_LOG"
while (($#)); do
  case "$1" in
    -d) printf '%s\n' "$2" >> "$CURL_PAYLOADS"; shift 2 ;;
    -F)
      if [[ "$2" == payload_json\=* ]]; then
        f="${2#payload_json=<}"; f="${f%%;type=*}"; cat "$f" >> "$CURL_PAYLOADS"
      elif [[ "$2" == files\[*\]=@* ]]; then
        printf 'ATTACHMENT\n' >> "$CURL_PAYLOADS"
      fi
      shift 2 ;;
    *) shift ;;
  esac
done
status=204
if [[ -n "${CURL_STATUS_FILE:-}" && -s "$CURL_STATUS_FILE" ]]; then
  IFS= read -r status < "$CURL_STATUS_FILE"
  tail -n +2 "$CURL_STATUS_FILE" > "$CURL_STATUS_FILE.next"
  mv "$CURL_STATUS_FILE.next" "$CURL_STATUS_FILE"
fi
if [[ "$status" == 429 ]]; then printf '{\"retry_after\":0}\n429'; else printf '\n%s' "$status"; fi
CURL
cat > "$TMP/bin/sleep" <<'SLEEP'
#!/usr/bin/env bash
exit 0
SLEEP
chmod +x "$TMP/bin/curl" "$TMP/bin/sleep"
export PATH="$TMP/bin:$PATH"
export CURL_LOG="$TMP/calls" CURL_PAYLOADS="$TMP/payloads"
export MSG_WEBHOOKS_FILE="$TMP/webhooks" MSG_WEBHOOKS_LOG="$TMP/log"
cat > "$MSG_WEBHOOKS_FILE" <<'HOOKS'
# test
# discord
https://discord.com/api/webhooks/test/test
# fluxer
fluxer|https://fluxer.app/api/webhooks/test/test
# stoat
stoat|https://stoat.chat/api/webhooks/test/test
HOOKS
chmod 600 "$MSG_WEBHOOKS_FILE"
cat > "$TMP/common.md" <<'POST'
---
title: Post comum
classification: +14
excerpt: Resumo comum
---
# Post comum
Corpo de teste.
POST
cat > "$TMP/adult.md" <<'POST'
---
title: Post adulto
classification: 18+
excerpt: Resumo público
---
![Capa do Post](capa.png)
CORPO PRIVADO ADULTO
POST
printf 'arquivo anexado\n' > "$TMP/anexo.zip"

# Help: opções preservadas presentes e interfaces removidas ausentes.
HELP="$(bash -c 'source "$1"; _send_msg_help tudo' _ "$ROOT/sender-web.sh")"
for opt in '--to' '--file' '--mention' '--color' '--listar' '--url' '--help'; do
  grep -q -- "$opt" <<< "$HELP" || { echo "FAIL: help sem $opt"; exit 1; }
done
if grep -Eq -- '--raw|--blog|--forcar-18' <<< "$HELP"; then echo 'FAIL: opção obsoleta no help'; exit 1; fi

# Post comum e todas as três plataformas.
: > "$CURL_PAYLOADS"; : > "$CURL_LOG"
bash -c 'source "$1"; send_msg Elegante "$2" --color "#123456" --to "discord,fluxer,stoat"' _ "$ROOT/sender-web.sh" "$TMP/common.md" >/dev/null
grep -q 'Corpo de teste' "$CURL_PAYLOADS"
[[ "$(grep -c '^CALL$' "$CURL_LOG")" -eq 3 ]]

# Post sem assets, com --file: anexo continua independente de capa/imagens.
: > "$CURL_PAYLOADS"; : > "$CURL_LOG"
bash -c 'source "$1"; send_msg Simples "$2" -f "$3" --to discord' _ "$ROOT/sender-web.sh" "$TMP/common.md" "$TMP/anexo.zip" >/dev/null
grep -q 'Corpo de teste' "$CURL_PAYLOADS"
grep -q 'ATTACHMENT' "$CURL_PAYLOADS"
[[ "$(grep -c '^CALL$' "$CURL_LOG")" -eq 1 ]]

# Adulto sem TTY: publica aviso/resumo, não envia corpo/capa/anexo.
: > "$CURL_PAYLOADS"; : > "$CURL_LOG"
bash -c 'source "$1"; send_msg Elegante "$2" -f "$3" --to discord' _ "$ROOT/sender-web.sh" "$TMP/adult.md" "$TMP/anexo.zip" </dev/null >/dev/null
grep -q 'Resumo público' "$CURL_PAYLOADS"
if grep -Eq 'CORPO PRIVADO|capa.png|ATTACHMENT:' "$CURL_PAYLOADS"; then echo 'FAIL: vazamento adulto sem TTY'; exit 1; fi

# Recusa explícita em pseudo-terminal: mantém resumo/link, sem corpo, capa ou anexos.
: > "$CURL_PAYLOADS"; : > "$CURL_LOG"
printf 'n\n' | script -qec "bash -c 'source \"$ROOT/sender-web.sh\"; send_msg Elegante \"$TMP/adult.md\" -f \"$TMP/anexo.zip\" --to discord'" /dev/null >/dev/null
grep -q 'Resumo público' "$CURL_PAYLOADS"
if grep -Eq 'CORPO PRIVADO|capa.png|ATTACHMENT' "$CURL_PAYLOADS"; then echo 'FAIL: conteúdo +18 enviado após recusa'; exit 1; fi

# Adulto confirmado em pseudo-terminal: corpo e capa seguem no embed.
: > "$CURL_PAYLOADS"; : > "$CURL_LOG"
printf 's\n' | script -qec "bash -c 'source \"$ROOT/sender-web.sh\"; send_msg Elegante \"$TMP/adult.md\" --file \"$TMP/anexo.zip\" --to discord'" /dev/null >/dev/null
grep -q 'CORPO PRIVADO ADULTO' "$CURL_PAYLOADS"
grep -q 'capa.png' "$CURL_PAYLOADS"
grep -q 'ATTACHMENT' "$CURL_PAYLOADS"

# Opções preservadas: --mention, --color, --url, --listar e --help.
: > "$CURL_PAYLOADS"; : > "$CURL_LOG"
bash -c 'source "$1"; send_msg Alerta "$2" --mention "deploy pronto" --color 123456 --url "https://site.test/post" --to discord' _ "$ROOT/sender-web.sh" "$TMP/common.md" >/dev/null
grep -q 'deploy pronto' "$CURL_PAYLOADS"
grep -q 'https://site.test/post' "$CURL_PAYLOADS"
: > "$CURL_PAYLOADS"; : > "$CURL_LOG"
bash -c 'source "$1"; send_msg Dinamico "$2" --to discord' _ "$ROOT/sender-web.sh" "$TMP/common.md" >/dev/null
grep -q 'Post comum' "$CURL_PAYLOADS"
: > "$CURL_LOG"
bash -c 'source "$1"; send_msg --listar' _ "$ROOT/sender-web.sh" >/dev/null
[[ ! -s "$CURL_LOG" ]]
bash -c 'source "$1"; send_msg --help opcoes' _ "$ROOT/sender-web.sh" | grep -q -- '--mention'

# Rate limit 429 e falha 5xx: cada cenário deve repetir uma vez e recuperar.
: > "$CURL_PAYLOADS"; : > "$CURL_LOG"
printf '429\n204\n' > "$TMP/statuses"
CURL_STATUS_FILE="$TMP/statuses" bash -c 'source "$1"; send_msg Elegante "$2" --to discord' _ "$ROOT/sender-web.sh" "$TMP/common.md" >/dev/null
grep -q 'CALL' "$CURL_LOG"
[[ "$(grep -c '^CALL$' "$CURL_LOG")" -eq 2 ]]
: > "$CURL_LOG"
printf '500\n204\n' > "$TMP/statuses"
CURL_STATUS_FILE="$TMP/statuses" bash -c 'source "$1"; send_msg Elegante "$2" --to discord' _ "$ROOT/sender-web.sh" "$TMP/common.md" >/dev/null
[[ "$(grep -c '^CALL$' "$CURL_LOG")" -eq 2 ]]

# Arquivo sem front matter é recusado antes de qualquer envio.
printf 'markdown sem front matter\n' > "$TMP/raw.md"
: > "$CURL_LOG"
if bash -c 'source "$1"; send_msg Simples "$2" --to discord' _ "$ROOT/sender-web.sh" "$TMP/raw.md" >/dev/null 2>&1; then
  echo 'FAIL: Markdown sem front matter aceito'; exit 1
fi
[[ ! -s "$CURL_LOG" ]]

echo 'OK: help/opções, destinos, --file sem assets, +18 confirmado/recusado/sem TTY, retries 429/5xx e front matter obrigatório.'
