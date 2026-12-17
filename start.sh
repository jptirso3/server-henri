#!/usr/bin/env bash

set -e

# Acessa o diretório do próprio script
cd "$(dirname "$0")"

echo "Atualizando repositório..."
git pull --ff-only

echo "Iniciando servidor..."
exec bash ./start-all.sh