
#!/usr/bin/env bash

set -Eeuo pipefail

cd "$(dirname "$0")"

PLAYIT_LOG="/tmp/playitd.log"
GIT_LOG="/tmp/minecraft-autocommit.log"

PLAYIT_STARTED=0
SERVER_STARTED=0
COMMIT_PID=""

# Cria um commit com data e horário
commit_changes() {
    local reason="$1"
    local timestamp

    timestamp="$(TZ=America/Sao_Paulo date '+%Y-%m-%dT%H:%M:%S%:z')"

    echo "[$timestamp] Verificando alterações..."

    if ! git add -A; then
        echo "Falha ao adicionar arquivos."
        return 1
    fi

    if git diff --cached --quiet; then
        echo "Nenhuma alteração para commit."
        return 0
    fi

    if GIT_AUTHOR_DATE="$timestamp" \
       GIT_COMMITTER_DATE="$timestamp" \
       git commit -m "chore: $reason - $timestamp"; then

        echo "Commit criado: $timestamp"
        return 0
    else
        echo "Falha ao criar commit."
        return 1
    fi
}

# Cria commits a cada 30 minutos
periodic_commit_loop() {
    trap 'exit 0' TERM INT

    while true; do
        sleep 1800 &
        local sleep_pid=$!

        wait "$sleep_pid" || exit 0

        echo "Iniciando commit automático..."

        if ! commit_changes "autosave"; then
            echo "Falha no commit automático. Tentará novamente em 30 minutos."
        fi
    done
}

# Finalização automática
cleanup() {
    local exit_code=$?

    set +e
    trap - EXIT INT TERM

    local timestamp
    timestamp="$(TZ=America/Sao_Paulo date '+%Y-%m-%dT%H:%M:%S%:z')"

    echo
    echo "========================================"
    echo "Servidor Minecraft encerrado."
    echo "Data: $timestamp"
    echo "========================================"

    # Encerra o agendamento de commits
    if [[ -n "$COMMIT_PID" ]]; then
        echo "Encerrando agendamento de commits..."

        kill -TERM "$COMMIT_PID" 2>/dev/null
        wait "$COMMIT_PID" 2>/dev/null

        COMMIT_PID=""
    fi

    # Encerra Playit
    if [[ "$PLAYIT_STARTED" == "1" ]]; then
        echo "Encerrando Playit..."

        sudo pkill -TERM -x playitd 2>/dev/null

        for attempt in {1..5}; do
            pgrep -x playitd >/dev/null || break
            sleep 1
        done
    fi

    # Commit final e push
    if [[ "$SERVER_STARTED" == "1" ]]; then
        echo
        echo "Criando commit final..."

        if commit_changes "server-shutdown"; then
            echo "Enviando alterações para GitHub..."

            if git push; then
                echo "Push realizado com sucesso!"
            else
                echo "Falha no push."
            fi
        else
            echo "Commit final falhou. Push cancelado."
        fi
    fi

    echo
    echo "Finalização concluída."

    exit "$exit_code"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Verifica se já existe um Playit ativo
if pgrep -x playitd >/dev/null 2>&1; then
    echo "Playit já está em execução."
    exit 1
fi

# Verifica arquivos
if [[ ! -f "./start-minecraft.sh" ]]; then
    echo "start-minecraft.sh não encontrado."
    exit 1
fi

# Verifica repositório Git
if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Diretório não é um repositório Git."
    exit 1
fi

# Prepara sudo
sudo -v

# Inicia Playit
echo "Iniciando Playit..."

sudo /usr/bin/playitd > "$PLAYIT_LOG" 2>&1 &

PLAYIT_STARTED=1

# Aguarda conexão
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

if [[ "$READY" != "1" ]]; then
    echo "Falha ao iniciar Playit."
    tail -n 30 "$PLAYIT_LOG" || true
    exit 1
fi

echo "Playit iniciado!"

# Inicia commits automáticos em segundo plano
echo "Agendamento de commits iniciado (30 minutos)."

periodic_commit_loop >> "$GIT_LOG" 2>&1 &
COMMIT_PID=$!

# Inicia Minecraft
echo "Iniciando servidor Minecraft..."

SERVER_STARTED=1

bash ./start-minecraft.sh
