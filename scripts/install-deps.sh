#!/usr/bin/env bash
# Instala as dependências necessárias para desenvolver o BlueClaw.
# Uso: scripts/install-deps.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$REPO_ROOT/BlueClaw.xcodeproj"
MIN_XCODE_MAJOR=26
MIN_XCODE_MINOR=2

log()  { printf "\033[1;34m==>\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m!!\033[0m  %s\n" "$*" >&2; }
fail() { printf "\033[1;31mxx\033[0m  %s\n" "$*" >&2; exit 1; }

# 1. Sistema operacional
log "Verificando sistema operacional..."
if [[ "$(uname -s)" != "Darwin" ]]; then
  fail "BlueClaw só compila em macOS (Xcode é requerido)."
fi

# 2. Xcode Command Line Tools
log "Verificando Xcode Command Line Tools..."
if ! xcode-select -p >/dev/null 2>&1; then
  warn "Command Line Tools ausentes — rodando 'xcode-select --install'."
  xcode-select --install || true
  fail "Termine a instalação do Command Line Tools e rode o script de novo."
fi

# 3. Xcode (versão mínima 26.2)
log "Verificando Xcode..."
if ! command -v xcodebuild >/dev/null 2>&1; then
  fail "xcodebuild não encontrado — instale o Xcode ${MIN_XCODE_MAJOR}.${MIN_XCODE_MINOR}+ pela App Store."
fi

XCODE_VER="$(xcodebuild -version | head -n1 | awk '{print $2}')"
XCODE_MAJOR="${XCODE_VER%%.*}"
XCODE_REST="${XCODE_VER#*.}"
XCODE_MINOR="${XCODE_REST%%.*}"
[[ "$XCODE_MINOR" == "$XCODE_REST" && "$XCODE_MINOR" != "$XCODE_VER" ]] || XCODE_MINOR=0

if (( XCODE_MAJOR < MIN_XCODE_MAJOR )) ||
   { (( XCODE_MAJOR == MIN_XCODE_MAJOR )) && (( XCODE_MINOR < MIN_XCODE_MINOR )); }; then
  fail "Xcode $XCODE_VER encontrado, mas é necessário ${MIN_XCODE_MAJOR}.${MIN_XCODE_MINOR}+."
fi
log "Xcode $XCODE_VER OK."

# 4. xcode-select apontando para o Xcode (não para CLT)
DEV_DIR="$(xcode-select -p)"
if [[ "$DEV_DIR" != *"Xcode"*"Developer"* ]]; then
  warn "xcode-select aponta para '$DEV_DIR'."
  warn "Ajustando para /Applications/Xcode.app (precisa de sudo)."
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
fi

# 5. Aceitar licença do Xcode se necessário
if ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
  warn "Primeira execução do Xcode pendente — rodando 'xcodebuild -runFirstLaunch' (sudo)."
  sudo xcodebuild -runFirstLaunch
fi

# 6. Resolver pacotes Swift Package Manager
log "Resolvendo dependências SPM (Citadel, swift-nio, swift-crypto, ...)"
xcodebuild \
  -project "$PROJECT" \
  -scheme BlueClaw \
  -resolvePackageDependencies

log "Pronto. Abra BlueClaw.xcodeproj no Xcode e rode no simulador iOS 18+."
