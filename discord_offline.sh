#!/usr/bin/env bash
set -euo pipefail
for cmd in curl jq; do
    command -v "$cmd" >/dev/null || { echo "Dependência ausente: $cmd" >&2; exit 1; }
done
# Carrega o .env local (arquivo confiável, com sintaxe Bash).
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
if [[ -f "$SCRIPT_DIR/.env" ]]; then
    source "$SCRIPT_DIR/.env"
fi
: "${DISCORD_WEBHOOK_URL:?Configure DISCORD_WEBHOOK_URL no arquivo .env}"

jq -n --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{username:"Minecraft Monitor",allowed_mentions:{parse:[]},embeds:[{title:"🔴 Servidor Offline",description:"O servidor de Minecraft foi encerrado e está indisponível para conexão.",color:15548997,fields:[{name:"Status",value:"Offline",inline:true}],footer:{text:"Minecraft • Monitoramento automático"},timestamp:$timestamp}]}' | curl --silent --show-error --fail --max-time 10 -X POST "$DISCORD_WEBHOOK_URL" -H 'Content-Type: application/json' --data-binary @-
printf '\nNotificação enviada com sucesso!\n'
