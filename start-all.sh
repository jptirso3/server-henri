#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$SCRIPT_DIR"

# -----------------------------------------------------------------------------
# Configurações
# -----------------------------------------------------------------------------
GIT_LOG="${GIT_LOG:-/tmp/minecraft-autocommit.log}"
MINECRAFT_LOCAL_PORT="${MINECRAFT_LOCAL_PORT:-25565}"
MINECRAFT_START_TIMEOUT="${MINECRAFT_START_TIMEOUT:-180}"
MINECRAFT_SHUTDOWN_TIMEOUT="${MINECRAFT_SHUTDOWN_TIMEOUT:-120}"
AUTOSAVE_INTERVAL="${AUTOSAVE_INTERVAL:-1800}"
PLAYIT_START_TIMEOUT="${PLAYIT_START_TIMEOUT:-90}"
PLAYIT_TUNNEL_TIMEOUT="${PLAYIT_TUNNEL_TIMEOUT:-90}"

PLAYIT_MODE=""                 # systemd | standalone
PLAYIT_STARTED=0
PLAYIT_ACTIVE_BEFORE=0
SERVER_STARTED=0
MINECRAFT_LAUNCHED=0
CLEANUP_RUNNING=0
CLEANUP_FAILED=0

COMMIT_PID=""
MINECRAFT_PID=""
PLAYIT_PID=""
PLAYIT_HOST=""
PLAYIT_PORT=""
PLAYITD_BIN=""
PLAYIT_SOCKET=""
PLAYIT_SECRET_PATH=""
PLAYIT_LOG=""

# -----------------------------------------------------------------------------
# Utilitários
# -----------------------------------------------------------------------------
log() {
    printf '[%s] %s\n' "$(TZ=America/Sao_Paulo date '+%Y-%m-%dT%H:%M:%S%:z')" "$*"
}

is_systemd_available() {
    command -v systemctl >/dev/null 2>&1 \
        && [[ -d /run/systemd/system ]] \
        && systemctl show-environment >/dev/null 2>&1
}

is_playit_installed() {
    dpkg-query -W -f='${Status}' playit 2>/dev/null \
        | grep -q '^install ok installed$'
}

process_is_running() {
    local pid="$1"
    local state

    [[ -n "$pid" ]] || return 1
    state="$(ps -o stat= -p "$pid" 2>/dev/null | awk 'NR == 1 { print $1 }')"
    [[ -n "$state" && "$state" != Z* && "$state" != X* ]]
}

playit_cli() {
    if [[ "$PLAYIT_MODE" == "standalone" ]]; then
        playit --socket-path "$PLAYIT_SOCKET" "$@"
    else
        playit "$@"
    fi
}

# Lê o status textual do CLI. O comando `playit status` pode retornar código 0
# mesmo quando o daemon não está disponível; por isso validamos os campos.
read_playit_status() {
    playit_cli status 2>&1 || true
}

status_has_fields() {
    grep -Eiq '^[[:space:]]*Phase:' <<< "$1" \
        && grep -Eiq '^[[:space:]]*Secret configured:[[:space:]]*(true|false)' <<< "$1"
}

status_secret_configured() {
    grep -Eiq '^[[:space:]]*Secret configured:[[:space:]]*true' <<< "$1"
}

status_phase() {
    sed -nE 's/^[[:space:]]*Phase:[[:space:]]*(.*)$/\1/p' <<< "$1" | head -n 1
}

status_is_running() {
    [[ "$(status_phase "$1" | tr '[:upper:]' '[:lower:]')" == "running" ]]
}

# -----------------------------------------------------------------------------
# Preparação do ambiente
# -----------------------------------------------------------------------------
prepare_environment() {
    log "Atualizando repositório Git..."
    if ! timeout 120 git pull --ff-only; then
        echo "Falha no git pull. Verifique a conexão, o branch e as alterações locais."
        return 1
    fi

    log "Atualizando lista de pacotes..."
    if ! sudo apt update; then
        echo "Falha ao atualizar os repositórios APT."
        return 1
    fi

    log "Instalando dependências..."
    if ! sudo apt install -y --no-install-recommends \
        ca-certificates curl gpg python3 util-linux coreutils dnsutils procps; then
        echo "Falha ao instalar as dependências do sistema."
        return 1
    fi

    if ! command -v dig >/dev/null 2>&1; then
        echo "O comando dig não está disponível após a instalação do dnsutils."
        return 1
    fi

    if ! is_playit_installed; then
        echo "Playit não encontrado. Instalando pelo repositório oficial..."

        if ! sudo install -d -m 0755 /usr/share/keyrings; then
            echo "Não foi possível preparar o diretório de chaves APT."
            return 1
        fi

        if ! curl -fsSL https://packages.playit.gg/keys/playit.gpg \
            | gpg --dearmor \
            | sudo tee /usr/share/keyrings/playit.gpg >/dev/null; then
            echo "Falha ao baixar ou instalar a chave GPG do Playit."
            return 1
        fi

        if ! sudo chmod 0644 /usr/share/keyrings/playit.gpg; then
            echo "Não foi possível ajustar as permissões da chave GPG."
            return 1
        fi

        if ! sudo curl -fsSL \
            -o /etc/apt/sources.list.d/playit.list \
            https://packages.playit.gg/repo-files/playit-debian.list; then
            echo "Falha ao configurar o repositório APT do Playit."
            return 1
        fi

        if ! sudo apt update || ! sudo apt install -y --no-install-recommends playit; then
            echo "Falha ao instalar o Playit."
            return 1
        fi

        echo "Playit instalado com sucesso."
        if [[ "$PLAYIT_MODE" == "systemd" ]] \
            && [[ "$PLAYIT_ACTIVE_BEFORE" == "0" ]] \
            && systemctl is-active --quiet playit; then
            PLAYIT_STARTED=1
        fi
    else
        echo "Playit já está instalado."
    fi

    for required_command in git sudo apt dpkg-query python3 dig flock timeout pgrep; do
        if ! command -v "$required_command" >/dev/null 2>&1; then
            echo "Dependência ausente: $required_command"
            return 1
        fi
    done

    if ! command -v playit >/dev/null 2>&1; then
        echo "O CLI do Playit não foi encontrado após a instalação."
        return 1
    fi

    if [[ ! -f "$SCRIPT_DIR/start-minecraft.sh" ]]; then
        echo "start-minecraft.sh não foi encontrado."
        return 1
    fi

    if ! command -v java >/dev/null 2>&1; then
        echo "Java não foi encontrado no PATH."
        return 1
    fi

    echo "Ambiente preparado."
}

# -----------------------------------------------------------------------------
# Inicialização e configuração do Playit
# -----------------------------------------------------------------------------
start_playit() {
    if is_systemd_available; then
        PLAYIT_MODE="systemd"
        PLAYIT_SOCKET="/run/playit/playitd.sock"

        if systemctl is-active --quiet playit; then
            echo "Serviço Playit já está em execução."
        else
            echo "Iniciando serviço Playit via systemd..."
            if ! sudo systemctl start playit; then
                echo "Não foi possível iniciar o serviço Playit."
                sudo journalctl -u playit -n 30 --no-pager || true
                return 1
            fi
            PLAYIT_STARTED=1
        fi
        return 0
    fi

    PLAYIT_MODE="standalone"

    if pgrep -x playitd >/dev/null 2>&1; then
        echo "Já existe um processo playitd em execução fora do systemd."
        echo "Encerre essa instância manualmente antes de iniciar este script."
        return 1
    fi

    if command -v playitd >/dev/null 2>&1; then
        PLAYITD_BIN="$(command -v playitd)"
    elif [[ -x /opt/playit/playitd ]]; then
        PLAYITD_BIN="/opt/playit/playitd"
    else
        echo "O binário playitd não foi encontrado."
        return 1
    fi

    local runtime_base
    runtime_base="${XDG_RUNTIME_DIR:-/tmp}"
    local runtime_dir="$runtime_base/playit-server-henri-${UID}"

    if ! mkdir -p "$runtime_dir"; then
        echo "Não foi possível criar o diretório temporário do Playit."
        return 1
    fi
    if ! chmod 0700 "$runtime_dir"; then
        echo "Não foi possível proteger o diretório temporário do Playit."
        return 1
    fi

    PLAYIT_SOCKET="$runtime_dir/playitd.sock"
    PLAYIT_SECRET_PATH="$SCRIPT_DIR/playit.toml"
    PLAYIT_LOG="$SCRIPT_DIR/playitd.log"

    if ! rm -f "$PLAYIT_SOCKET"; then
        echo "Não foi possível remover um socket antigo do Playit."
        return 1
    fi

    echo "Iniciando Playit sem systemd..."
    "$PLAYITD_BIN" \
        --secret-path "$PLAYIT_SECRET_PATH" \
        --socket-path "$PLAYIT_SOCKET" \
        --log-path "$PLAYIT_LOG" &
    PLAYIT_PID=$!
    PLAYIT_STARTED=1

    return 0
}

ensure_playit_account() {
    local status_output=""
    local phase=""
    local ready=0

    echo "Aguardando o agente Playit disponibilizar o IPC..."
    for ((attempt = 1; attempt <= PLAYIT_START_TIMEOUT; attempt++)); do
        status_output="$(read_playit_status)"
        if status_has_fields "$status_output"; then
            phase="$(status_phase "$status_output" | tr '[:upper:]' '[:lower:]')"
            if [[ "$phase" == "running" || "$phase" == "waiting for secret" ]] \
                || grep -Eiq 'invalid secret|has invalid secret|disabled over limit' <<< "$phase"; then
                ready=1
                break
            fi
        fi

        if [[ "$PLAYIT_MODE" == "standalone" ]] \
            && [[ -n "$PLAYIT_PID" ]] \
            && ! process_is_running "$PLAYIT_PID"; then
            echo "O processo playitd encerrou durante a inicialização."
            cat "$PLAYIT_LOG" 2>/dev/null || true
            return 1
        fi

        sleep 1
    done

    if [[ "$ready" != "1" ]]; then
        echo "Não foi possível consultar o estado do agente Playit."
        printf '%s\n' "$status_output"
        if [[ "$PLAYIT_MODE" == "systemd" ]]; then
            sudo journalctl -u playit -n 30 --no-pager || true
        else
            cat "$PLAYIT_LOG" 2>/dev/null || true
        fi
        return 1
    fi

    phase="$(status_phase "$status_output")"

    if grep -Eiq 'invalid secret|has invalid secret' <<< "$phase $status_output"; then
        echo "O Playit encontrou uma credencial inválida."
        echo "O script não substituirá a credencial automaticamente."
        echo "Verifique o agente e, caso deseje vinculá-lo novamente, execute 'playit reset' e depois rode este script."
        return 1
    fi

    if grep -Eiq 'disabled over limit|over the agent limit' <<< "$phase $status_output"; then
        echo "O limite de agentes da conta Playit foi atingido."
        printf '%s\n' "$status_output"
        return 1
    fi

    if grep -Eiq 'waiting for secret' <<< "$phase" \
        || ! status_secret_configured "$status_output"; then
        echo
        echo "========================================"
        echo " CONTA PLAYIT NÃO VINCULADA"
        echo "========================================"
        echo "Será iniciado o assistente oficial de configuração."
        echo "Abra o link exibido, entre na sua conta Playit e autorize este agente."
        echo "========================================"
        echo

        if ! playit_cli setup; then
            echo "A configuração do Playit não foi concluída."
            return 1
        fi

        ready=0
        for ((attempt = 1; attempt <= PLAYIT_START_TIMEOUT; attempt++)); do
            status_output="$(read_playit_status)"
            phase="$(status_phase "$status_output")"

            if status_secret_configured "$status_output" \
                && status_is_running "$status_output"; then
                ready=1
                break
            fi

            if grep -Eiq 'invalid secret|has invalid secret|disabled over limit' <<< "$phase $status_output"; then
                break
            fi

            sleep 1
        done

        if [[ "$ready" != "1" ]]; then
            echo "O Playit não confirmou que o agente está operacional após o setup."
            printf '%s\n' "$status_output"
            return 1
        fi

        if [[ "$PLAYIT_MODE" == "standalone" && -f "$PLAYIT_SECRET_PATH" ]]; then
            if ! chmod 0600 "$PLAYIT_SECRET_PATH"; then
                echo "Não foi possível proteger o arquivo de credenciais do Playit."
                return 1
            fi
        fi

        echo "Conta Playit vinculada com sucesso!"
    else
        # Quando existe uma credencial válida, ainda aguardamos o estado running.
        if ! status_is_running "$status_output"; then
            ready=0
            for ((attempt = 1; attempt <= PLAYIT_START_TIMEOUT; attempt++)); do
                status_output="$(read_playit_status)"
                phase="$(status_phase "$status_output")"

                if status_secret_configured "$status_output" \
                    && status_is_running "$status_output"; then
                    ready=1
                    break
                fi

                if grep -Eiq 'invalid secret|has invalid secret|disabled over limit' <<< "$phase $status_output"; then
                    break
                fi

                sleep 1
            done

            if [[ "$ready" != "1" ]]; then
                echo "O Playit não alcançou o estado running."
                printf '%s\n' "$status_output"
                return 1
            fi
        fi

        echo "Agente Playit configurado e em execução."
    fi
}

# Consulta os túneis pelo IPC. A versão é lida do handshake para não depender
# de um número de protocolo fixo entre versões do agente.
get_playit_host() {
    PLAYIT_SOCKET="$PLAYIT_SOCKET" \
    MINECRAFT_LOCAL_PORT="$MINECRAFT_LOCAL_PORT" \
    PLAYIT_TUNNEL_TIMEOUT="$PLAYIT_TUNNEL_TIMEOUT" \
    python3 - <<'PY'
import json
import os
import socket
import sys
import time

socket_path = os.environ["PLAYIT_SOCKET"]
local_port = int(os.environ["MINECRAFT_LOCAL_PORT"])
timeout = int(os.environ["PLAYIT_TUNNEL_TIMEOUT"])
deadline = time.monotonic() + timeout
last_problem = "O túnel ainda não apareceu no estado do agente."

try:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(5)
        sock.connect(socket_path)

        stream = sock.makefile("rwb")
        raw_greeting = stream.readline()
        if not raw_greeting:
            raise RuntimeError("O Playit encerrou a conexão IPC antes do handshake.")

        greeting = json.loads(raw_greeting)
        protocol = greeting.get("data", {}).get("protocol", {})
        ipc_version = protocol.get("ipc_version")
        if not isinstance(ipc_version, int):
            raise RuntimeError("O handshake IPC não informou uma versão válida.")

        request_id = 0
        while time.monotonic() < deadline:
            request_id += 1
            request = {
                "ipc_version": ipc_version,
                "request_id": request_id,
                "request": {"type": "get_state"},
            }

            stream.write((json.dumps(request) + "\n").encode())
            stream.flush()

            raw_response = stream.readline()
            if not raw_response:
                raise RuntimeError("O Playit encerrou a conexão durante a consulta IPC.")

            envelope = json.loads(raw_response)
            data = envelope.get("data", {})
            response = data.get("response", {})

            if data.get("request_id", request_id) != request_id:
                last_problem = "O Playit respondeu a uma solicitação IPC diferente."
                time.sleep(1)
                continue

            if response.get("type") != "state":
                last_problem = f"Resposta IPC inesperada: {response}"
                time.sleep(1)
                continue

            state_data = response.get("data", {})
            state = state_data.get("state")

            if state in ("starting", "stopping"):
                last_problem = f"Playit está no estado {state}."
                time.sleep(1)
                continue

            if state == "error":
                error = state_data.get("error", {})
                retryable = isinstance(error, dict) and error.get("retryable") is True
                message = error.get("message", "erro sem detalhes") if isinstance(error, dict) else str(error)
                last_problem = f"Playit reportou erro: {message}"
                if retryable:
                    time.sleep(1)
                    continue
                raise RuntimeError(last_problem)

            if state != "running":
                raise RuntimeError(f"Playit não está em execução: {state}")

            tunnels = state_data.get("data", {}).get("tunnels", [])
            for tunnel in tunnels:
                destination = str(tunnel.get("destination", ""))
                if (
                    not tunnel.get("is_disabled", True)
                    and destination.endswith(f":{local_port}")
                ):
                    address = tunnel.get("display_address")
                    if address:
                        print(address)
                        sys.exit(0)

            last_problem = (
                f"Playit está rodando, mas ainda não encontrou um túnel ativo "
                f"para a porta local {local_port}."
            )
            time.sleep(1)

    raise RuntimeError(last_problem)

except Exception as error:
    print(f"Erro ao consultar Playit: {error}", file=sys.stderr)
    sys.exit(1)
PY
}

# Descobre o destino e a porta pública pelo registro DNS SRV.
get_playit_port() {
    local host="$1"
    local srv_output=""
    local srv_record=""
    local priority weight port target

    for ((attempt = 1; attempt <= PLAYIT_TUNNEL_TIMEOUT; attempt++)); do
        srv_output="$(dig +time=2 +tries=1 +short SRV "_minecraft._tcp.${host}" 2>&1 || true)"
        srv_record="$(awk 'NF == 4 { print; exit }' <<< "$srv_output")"

        if [[ -n "$srv_record" ]]; then
            read -r priority weight port target <<< "$srv_record"

            if [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) \
                && [[ -n "$target" ]] && [[ "$target" != "." ]]; then
                PLAYIT_HOST="${target%.}"
                PLAYIT_PORT="$port"
                return 0
            fi

            echo "Resposta DNS SRV inválida: $srv_record"
            return 1
        fi

        sleep 1
    done

    echo "Registro DNS SRV não encontrado para ${host} após ${PLAYIT_TUNNEL_TIMEOUT}s."
    [[ -z "$srv_output" ]] || echo "Última resposta: $srv_output"
    return 1
}

# -----------------------------------------------------------------------------
# Backups Git
# -----------------------------------------------------------------------------
commit_changes() {
    local reason="$1"
    local timestamp
    local diff_status

    timestamp="$(TZ=America/Sao_Paulo date '+%Y-%m-%dT%H:%M:%S%:z')"
    echo "[$timestamp] Verificando alterações..."

    if ! git add -A; then
        echo "Falha ao adicionar arquivos ao índice Git."
        return 1
    fi

    if git diff --cached --quiet; then
        echo "Nenhuma alteração para commit."
        return 0
    else
        diff_status=$?
        if [[ "$diff_status" -ne 1 ]]; then
            echo "Falha ao verificar as alterações staged."
            return 1
        fi
    fi

    if GIT_AUTHOR_DATE="$timestamp" \
        GIT_COMMITTER_DATE="$timestamp" \
        git commit -m "chore: ${reason} - ${timestamp}"; then
        echo "Commit criado: $timestamp"
        return 0
    fi

    echo "Falha ao criar commit."
    return 1
}

push_changes() {
    echo "Enviando commits para o GitHub..."
    if timeout 120 git push; then
        echo "Push realizado com sucesso."
        return 0
    fi

    echo "Falha no push. O próximo ciclo tentará novamente."
    return 1
}

periodic_commit_loop() {
    local sleep_pid=""

    stop_commit_loop() {
        if [[ -n "$sleep_pid" ]] && kill -0 "$sleep_pid" 2>/dev/null; then
            kill -TERM "$sleep_pid" 2>/dev/null || true
            wait "$sleep_pid" 2>/dev/null || true
        fi
        exit 0
    }

    trap stop_commit_loop TERM INT

    while true; do
        sleep "$AUTOSAVE_INTERVAL" &
        sleep_pid=$!
        if ! wait "$sleep_pid"; then
            exit 0
        fi
        sleep_pid=""

        echo "Iniciando backup automático..."
        if commit_changes "autosave"; then
            push_changes || true
        else
            echo "Falha no backup automático. Tentará novamente no próximo ciclo."
        fi
    done
}

# -----------------------------------------------------------------------------
# Encerramento
# -----------------------------------------------------------------------------
wait_for_process_exit() {
    local pid="$1"
    local timeout_seconds="$2"

    local second
    for ((second = 0; second < timeout_seconds; second++)); do
        if ! process_is_running "$pid"; then
            return 0
        fi
        sleep 1
    done

    return 1
}

cleanup() {
    local exit_code=$?
    local timestamp

    if [[ "$CLEANUP_RUNNING" == "1" ]]; then
        return
    fi
    CLEANUP_RUNNING=1

    set +e
    trap - EXIT INT TERM HUP

    timestamp="$(TZ=America/Sao_Paulo date '+%Y-%m-%dT%H:%M:%S%:z')"

    echo
    echo "========================================"
    if [[ "$SERVER_STARTED" == "1" ]]; then
        echo "Servidor Minecraft encerrando."
    else
        echo "Inicialização interrompida."
    fi
    echo "Data: $timestamp"
    echo "========================================"

    # Encerra o Minecraft primeiro. Como start-minecraft.sh usa exec, este PID
    # é o próprio Java e o SIGTERM permite que o shutdown hook salve o mundo.
    if [[ -n "$MINECRAFT_PID" ]]; then
        if process_is_running "$MINECRAFT_PID"; then
            echo "Solicitando encerramento normal do Minecraft..."
            kill -TERM "$MINECRAFT_PID" 2>/dev/null

            if ! wait_for_process_exit "$MINECRAFT_PID" "$MINECRAFT_SHUTDOWN_TIMEOUT"; then
                echo "Minecraft não encerrou em ${MINECRAFT_SHUTDOWN_TIMEOUT}s. Enviando SIGKILL..."
                kill -KILL "$MINECRAFT_PID" 2>/dev/null
            fi
        fi
        wait "$MINECRAFT_PID" 2>/dev/null
    fi
    MINECRAFT_PID=""

    if [[ "$SERVER_STARTED" == "1" ]]; then
        echo "Enviando notificação offline ao Discord..."
        bash "$SCRIPT_DIR/discord_offline.sh"             || echo "Falha ao enviar notificação offline."
    fi

    if [[ -n "$COMMIT_PID" ]]; then
        echo "Encerrando agendamento de commits..."
        kill -TERM "$COMMIT_PID" 2>/dev/null
        wait "$COMMIT_PID" 2>/dev/null
        COMMIT_PID=""
    fi

    # Para somente o agente Playit iniciado por esta execução.
    if [[ "$PLAYIT_STARTED" == "1" ]]; then
        echo "Encerrando agente Playit iniciado por este script..."

        if [[ "$PLAYIT_MODE" == "standalone" ]]; then
            playit_cli stop >/dev/null 2>&1 || true
            if [[ -n "$PLAYIT_PID" ]]; then
                if process_is_running "$PLAYIT_PID" \
                    && ! wait_for_process_exit "$PLAYIT_PID" 10; then
                    kill -TERM "$PLAYIT_PID" 2>/dev/null
                    if ! wait_for_process_exit "$PLAYIT_PID" 5; then
                        kill -KILL "$PLAYIT_PID" 2>/dev/null
                    fi
                fi
                wait "$PLAYIT_PID" 2>/dev/null
            fi
            PLAYIT_PID=""
        elif [[ "$PLAYIT_MODE" == "systemd" ]]; then
            playit stop >/dev/null 2>&1 || true

            for ((attempt = 0; attempt < 10; attempt++)); do
                if ! systemctl is-active --quiet playit; then
                    break
                fi
                sleep 1
            done

            if systemctl is-active --quiet playit; then
                sudo systemctl stop playit >/dev/null 2>&1 || CLEANUP_FAILED=1
            fi
        fi
    fi

    # O commit final acontece depois que o Java terminou de salvar e fechar os
    # arquivos. O push também é tentado quando não houve alterações novas.
    if [[ "$SERVER_STARTED" == "1" || "$MINECRAFT_LAUNCHED" == "1" ]]; then
        echo
        echo "Criando backup final..."
        if commit_changes "server-shutdown"; then
            if ! push_changes; then
                CLEANUP_FAILED=1
            fi
        else
            echo "Commit final falhou. Push cancelado."
            CLEANUP_FAILED=1
        fi
    fi

    echo
    echo "Finalização concluída."

    if [[ "$exit_code" -eq 0 && "$CLEANUP_FAILED" -ne 0 ]]; then
        exit_code=1
    fi

    exit "$exit_code"
}

# -----------------------------------------------------------------------------
# Execução principal
# -----------------------------------------------------------------------------
for required_command in git sudo apt dpkg-query; do
    if ! command -v "$required_command" >/dev/null 2>&1; then
        echo "Dependência ausente: $required_command"
        exit 1
    fi
done

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "O diretório atual não é um repositório Git."
    exit 1
fi

if [[ ! "$MINECRAFT_LOCAL_PORT" =~ ^[0-9]+$ ]] \
    || (( MINECRAFT_LOCAL_PORT < 1 || MINECRAFT_LOCAL_PORT > 65535 )); then
    echo "MINECRAFT_LOCAL_PORT deve ser uma porta entre 1 e 65535."
    exit 1
fi

for numeric_setting in MINECRAFT_START_TIMEOUT MINECRAFT_SHUTDOWN_TIMEOUT AUTOSAVE_INTERVAL PLAYIT_START_TIMEOUT PLAYIT_TUNNEL_TIMEOUT; do
    setting_value="${!numeric_setting}"
    if [[ ! "$setting_value" =~ ^[1-9][0-9]*$ ]]; then
        echo "$numeric_setting deve ser um inteiro positivo."
        exit 1
    fi
done

if ! command -v flock >/dev/null 2>&1; then
    echo "O comando flock não foi encontrado. Instale o pacote util-linux."
    exit 1
fi

# Impede que duas instâncias deste gerenciador sejam executadas no mesmo repo.
LOCK_FILE="$(git rev-parse --git-path server-henri.lock)"
mkdir -p "$(dirname "$LOCK_FILE")"
exec 8>"$LOCK_FILE"
if ! flock -n 8; then
    echo "Já existe uma instância deste servidor em execução."
    exit 1
fi

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Detecta o gerenciador antes da instalação, para registrar corretamente quem
# iniciou o serviço Playit.
if is_systemd_available; then
    PLAYIT_MODE="systemd"
    if systemctl is-active --quiet playit; then
        PLAYIT_ACTIVE_BEFORE=1
    fi
fi

sudo -v

if ! prepare_environment; then
    echo "Não foi possível preparar o ambiente. Inicialização cancelada."
    exit 1
fi

# A instalação APT pode iniciar o serviço automaticamente.
if [[ "$PLAYIT_MODE" == "systemd" ]] \
    && [[ "$PLAYIT_ACTIVE_BEFORE" == "0" ]] \
    && systemctl is-active --quiet playit; then
    PLAYIT_STARTED=1
fi

if ! start_playit; then
    echo "Não foi possível iniciar o agente Playit."
    exit 1
fi

if ! ensure_playit_account; then
    echo "Não foi possível preparar o agente Playit. Inicialização cancelada."
    exit 1
fi

echo "Consultando túnel Playit..."
if ! PLAYIT_HOST="$(get_playit_host)"; then
    echo "Não foi possível obter o endereço público do túnel."
    exit 1
fi

if [[ -z "$PLAYIT_HOST" ]]; then
    echo "O Playit não retornou um endereço público válido."
    exit 1
fi

echo "Consultando porta pública..."
if ! get_playit_port "$PLAYIT_HOST"; then
    echo "Não foi possível descobrir a porta pública."
    exit 1
fi

# Inicia o Minecraft. start-minecraft.sh deve usar exec para que este PID seja
# o processo Java real.
echo
echo "Iniciando servidor Minecraft..."
bash "$SCRIPT_DIR/start-minecraft.sh" < /dev/tty &
MINECRAFT_PID=$!
MINECRAFT_LAUNCHED=1

echo "Aguardando a porta local ${MINECRAFT_LOCAL_PORT}..."
READY=0
for ((attempt = 1; attempt <= MINECRAFT_START_TIMEOUT; attempt++)); do
    if ! process_is_running "$MINECRAFT_PID"; then
        echo "O processo do Minecraft encerrou antes de ficar online."
        wait "$MINECRAFT_PID" || true
        MINECRAFT_PID=""
        exit 1
    fi

    if timeout 1 bash -c "</dev/tcp/127.0.0.1/${MINECRAFT_LOCAL_PORT}" 2>/dev/null; then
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

echo "Enviando notificação online ao Discord..."
bash "$SCRIPT_DIR/discord_notify.sh" "${PLAYIT_HOST}:${PLAYIT_PORT}"     || echo "Falha ao enviar notificação online."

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

echo "Agendamento de commits iniciado (${AUTOSAVE_INTERVAL} segundos)."
periodic_commit_loop >> "$GIT_LOG" 2>&1 &
COMMIT_PID=$!

# Mantém o script aguardando o processo Java.
if wait "$MINECRAFT_PID"; then
    MINECRAFT_PID=""
    exit 0
else
    minecraft_exit_code=$?
    MINECRAFT_PID=""
    exit "$minecraft_exit_code"
fi
