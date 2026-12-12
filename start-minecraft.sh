#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$SCRIPT_DIR"

MINECRAFT_JAR="${MINECRAFT_JAR:-fabric-server-mc.1.21.1-loader.0.20.1-launcher.1.1.2.jar}"
MINECRAFT_MIN_RAM="${MINECRAFT_MIN_RAM:-2G}"
MINECRAFT_MAX_RAM="${MINECRAFT_MAX_RAM:-6G}"

if ! command -v java >/dev/null 2>&1; then
    echo "Java não foi encontrado no PATH." >&2
    exit 1
fi

if [[ ! -f "$MINECRAFT_JAR" ]]; then
    echo "Arquivo do servidor não encontrado: $MINECRAFT_JAR" >&2
    exit 1
fi

if [[ ! "$MINECRAFT_MIN_RAM" =~ ^[1-9][0-9]*[mMgG]$ ]] \
    || [[ ! "$MINECRAFT_MAX_RAM" =~ ^[1-9][0-9]*[mMgG]$ ]]; then
    echo "Memória inválida. Use valores como 2G, 4G ou 512M." >&2
    exit 1
fi

# exec faz o Java assumir este PID, permitindo que start.sh o monitore e encerre
# corretamente com SIGTERM. AlwaysPreTouch foi removido para evitar reservar
# toda a heap antecipadamente em containers com memória limitada.
exec java \
    "-Xms${MINECRAFT_MIN_RAM}" \
    "-Xmx${MINECRAFT_MAX_RAM}" \
    -XX:+UseG1GC \
    -XX:+ParallelRefProcEnabled \
    -XX:MaxGCPauseMillis=200 \
    -XX:+UnlockExperimentalVMOptions \
    -XX:+DisableExplicitGC \
    -XX:G1NewSizePercent=30 \
    -XX:G1MaxNewSizePercent=40 \
    -XX:G1HeapRegionSize=8M \
    -XX:G1ReservePercent=20 \
    -XX:G1HeapWastePercent=5 \
    -XX:G1MixedGCCountTarget=4 \
    -XX:InitiatingHeapOccupancyPercent=15 \
    -XX:G1MixedGCLiveThresholdPercent=90 \
    -XX:G1RSetUpdatingPauseTimePercent=5 \
    -XX:SurvivorRatio=32 \
    -XX:+PerfDisableSharedMem \
    -XX:MaxTenuringThreshold=1 \
    -Daikars.new.flags=true \
    -Dusing.aikars.flags=https://mcutils.com \
    -jar "$MINECRAFT_JAR" \
    --nogui
