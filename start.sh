
#!/usr/bin/env bash

set -Eeuo pipefail

cd "$(dirname "$0")"

PLAYIT_LOG="/tmp/playitd.log"
GIT_LOG="/tmp/minecraft-autocommit.log"

MINECRAFT_LOCAL_PORT=25565
PLAYIT_STARTED=0
SERVER_STARTED=0

COMMIT_PID=""
MINECRAFT_PID=""
PLAYIT_HOST=""
PLAYIT_PORT=""

# Consulta o estado do Playit via IPC v3


get_playit_host() {
    python3 - <<'PY'
import socket
import json
import sys
import time

path = "/run/playit/playitd.sock"

try:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5)
        s.connect(path)

        f = s.makefile("rwb")

        greeting = json.loads(f.readline())

        if greeting.get("data", {}).get("protocol", {}).get("ipc_version") != 3:
            raise RuntimeError("Versão IPC inesperada.")

        for attempt in range(30):
            request = {
                "ipc_version": 3,
                "request_id": attempt + 1,
                "request": {"type": "get_state"}
            }

            f.write((json.dumps(request) + "\n").encode())
            f.flush()

            raw_response = json.loads(f.readline())
            result = raw_response.get("data", {}).get("response", {})

            if result.get("type") != "state":
                raise RuntimeError(
                    f"Resposta inesperada do Playit: {result}"
                )

            state_data = result.get("data", {})
            state = state_data.get("state")

            if state == "starting":
                time.sleep(1)
                continue

            if state != "running":
                raise RuntimeError(
                    f"Playit não está em execução: {state}"
                )

            tunnels = state_data.get("data", {}).get("tunnels", [])

            for tunnel in tunnels:
                if (
                    not tunnel.get("is_disabled", True)
                    and tunnel.get("destination", "").endswith(":25565")
                ):
                    address = tunnel.get("display_address")

                    if not address:
                        raise RuntimeError("Túnel sem endereço público.")

                    print(address)
                    sys.exit(0)

            raise RuntimeError(
                "Playit está rodando, mas nenhum túnel ativo foi encontrado para a porta 25565."
            )

        raise RuntimeError(
            "Playit não ficou pronto após 30 segundos."
        )

except Exception as e:
    print(f"Erro ao consultar Playit: {e}", file=sys.stderr)
    sys.exit(1)
PY
}



# Descobre a porta pública pelo registro DNS SRV
get_playit_port() {
    local host="$1"
    local srv_record

    srv_record="$(dig +time=3 +tries=2 +short SRV \
        "_minecraft._tcp.${host}" | head -n 1)"

    if [[ -z "$srv_record" ]]; then
        echo "Registro DNS SRV não encontrado."
        return 1
    fi

    local priority weight port target
    read -r priority weight port target <<< "$srv_record"

    if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ -z "$target" ]] || [[ "$target" == "." ]]; then
        echo "Resposta DNS SRV inválida: $srv_record"
        return 1
    fi

    PLAYIT_HOST="${target%.}"
    PLAYIT_PORT="$port"
}

# Cria commits com bloqueio para evitar concorrência
commit_changes() (
    local reason="$1"
    local timestamp
    local git_dir

    git_dir="$(git rev-parse --git-dir)"

    exec 9>"$git_dir/minecraft-autocommit.lock"
    flock -x 9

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
)

# Commits automáticos a cada 30 minutos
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

# Finalização
cleanup() {
    local exit_code=$?

    set +e
    trap - EXIT INT TERM

    local timestamp
    timestamp="$(TZ=America/Sao_Paulo date '+%Y-%m-%dT%H:%M:%S%:z')"

    echo
    echo "========================================"

    if [[ "$SERVER_STARTED" == "1" ]]; then
        echo "Servidor Minecraft encerrado."
    else
        echo "Inicialização interrompida."
    fi

    echo "Data: $timestamp"
    echo "========================================"

    # Encerra o Minecraft caso ainda esteja rodando
    if [[ -n "$MINECRAFT_PID" ]] && kill -0 "$MINECRAFT_PID" 2>/dev/null; then
        echo "Encerrando processo do Minecraft..."
        kill -TERM "$MINECRAFT_PID" 2>/dev/null
        wait "$MINECRAFT_PID" 2>/dev/null
    fi

    # Encerra commits automáticos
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

    # Commit final e push somente se o servidor ficou online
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

# Verificações iniciais
if pgrep -x playitd >/dev/null 2>&1; then
    echo "Playit já está em execução."
    exit 1
fi

if [[ ! -f "./start-minecraft.sh" ]]; then
    echo "start-minecraft.sh não encontrado."
    exit 1
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Diretório não é um repositório Git."
    exit 1
fi

for command in python3 dig flock timeout; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "Dependência ausente: $command"
        echo "Instale com: sudo apt install dnsutils util-linux coreutils"
        exit 1
    fi
done

# Prepara sudo antes de iniciar os processos
sudo -v

# Instala os traps somente depois das verificações
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Inicia Playit
echo "Iniciando Playit..."

sudo /usr/bin/playitd > "$PLAYIT_LOG" 2>&1 &
PLAYIT_STARTED=1

# Aguarda o daemon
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

# Obtém domínio público
echo "Consultando túnel Playit..."

if ! PLAYIT_HOST="$(get_playit_host)"; then
    echo "Não foi possível obter o endereço do túnel."
    exit 1
fi

# Obtém porta pública
echo "Consultando porta pública..."

if ! get_playit_port "$PLAYIT_HOST"; then
    echo "Não foi possível descobrir a porta pública."
    exit 1
fi

# Inicia Minecraft
echo
echo "Iniciando servidor Minecraft..."

bash ./start-minecraft.sh &
MINECRAFT_PID=$!

# Aguarda a porta local ficar disponível
echo "Aguardando o Minecraft iniciar..."

READY=0

for attempt in {1..180}; do
    if ! kill -0 "$MINECRAFT_PID" 2>/dev/null; then
        echo "O processo do Minecraft encerrou antes de ficar online."
        wait "$MINECRAFT_PID" || true
        exit 1
    fi

    if timeout 1 bash -c \
        "</dev/tcp/127.0.0.1/$MINECRAFT_LOCAL_PORT" 2>/dev/null; then
        READY=1
        break
    fi

    sleep 1
done

if [[ "$READY" != "1" ]]; then
    echo "Tempo limite aguardando o Minecraft."
    exit 1
fi

SERVER_STARTED=1

# Exibe endereço público
echo
echo "========================================"
echo "       MINECRAFT SERVER ONLINE"
echo "========================================"
echo
echo "Endereço: ${PLAYIT_HOST}:${PLAYIT_PORT}"
echo
echo "Compartilhe esse endereço com os jogadores!"
echo
echo "========================================"

# Inicia commits automáticos
echo "Agendamento de commits iniciado (30 minutos)."

periodic_commit_loop >> "$GIT_LOG" 2>&1 &
COMMIT_PID=$!

# Mantém o script aguardando o servidor
if wait "$MINECRAFT_PID"; then
    exit 0
else
    exit $?
fi
