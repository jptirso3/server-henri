#!/usr/bin/env bash

set -Eeuo pipefail

cd "$(dirname "$0")"

PLAYIT_LOG="/tmp/playitd.log"
PLAYIT_STARTED=0

# Encerra o Playit quando o script terminar
cleanup() {
    local exit_code=$?

    trap - EXIT INT TERM

    if [[ "$PLAYIT_STARTED" == "1" ]]; then
        playit stop >/dev/null 2>&1 || \
        sudo pkill -TERM -x playitd >/dev/null 2>&1 || true
    fi

    exit "$exit_code"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Evita iniciar uma segunda instância
if pgrep -x playitd >/dev/null 2>&1; then
    echo "Playit já está em execução."
    echo "Execute 'playit stop' antes de iniciar novamente."
    exit 1
fi

# Prepara o sudo antes de iniciar o processo em background
sudo -v

echo "Iniciando Playit..."

# Inicia o daemon em segundo plano
sudo /usr/bin/playitd > "$PLAYIT_LOG" 2>&1 &

PLAYIT_STARTED=1

# Aguarda o daemon disponibilizar o socket IPC
READY=0

for attempt in {1..20}; do
    if playit status >/dev/null 2>&1; then
        READY=1
        break
    fi

    if ! pgrep -x playitd >/dev/null 2>&1; then
        break
    fi

    sleep 1
done

# Interrompe caso o Playit não tenha iniciado
if [[ "$READY" != "1" ]]; then
    echo "Falha ao iniciar o Playit."
    tail -n 30 "$PLAYIT_LOG" || true
    exit 1
fi

echo "Playit iniciado!"
echo "Iniciando servidor Minecraft..."

# Inicia o Minecraft em primeiro plano
bash ./start-minecraft.sh