#!/usr/bin/env bash
# One-command launcher for Local Docs Assistant (Docker + native Ollama).
# Designed for macOS (Apple Silicon) and Linux. Works with Docker Desktop,
# OrbStack or Colima + the `docker compose` plugin.
set -euo pipefail

cd "$(dirname "$0")"

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Использование: ./start.sh [команда] [--build]

Команды:
  up        собрать образ (если его ещё нет), запустить приложение и открыть браузер (по умолчанию)
  stop      остановить контейнер (данные сохраняются)
  logs      показать логи приложения
  status    показать состояние контейнера
  reset     остановить контейнер и удалить все загруженные документы и индекс

Флаги:
  --build   пересобрать образ перед запуском
EOF
}

ACTION="up"
BUILD=0
for arg in "$@"; do
  case "$arg" in
    --build|--rebuild) BUILD=1 ;;
    up|start|stop|down|logs|reset|status) ACTION="$arg" ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Неизвестный аргумент: $arg (см. ./start.sh --help)" ;;
  esac
done

APP_IMAGE="local-docs-assistant:latest"
RERANKER_IMAGE="local-docs-assistant-reranker:latest"
OLLAMA_LOCAL_URL="${OLLAMA_LOCAL_URL:-http://127.0.0.1:11434}"

# --- Load .env (simple KEY=VALUE lines) without overriding exported vars ---
if [[ -f .env ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ -z "$line" || "$line" == \#* || "$line" != *=* ]]; then
      continue
    fi
    key="${line%%=*}"
    value="${line#*=}"
    key="$(printf '%s' "$key" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    value="$(printf '%s' "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")"
    case "$key" in
      LLM_MODEL|EMBEDDING_MODEL|EMBEDDING_DIMENSION|EMBEDDING_NUM_GPU|MAX_UPLOAD_MB|APP_PORT|OLLAMA_URL_DOCKER|OMP_NUM_THREADS|NO_OPEN|QDRANT_COLLECTION|RERANKER_URL_DOCKER|HYBRID_SEARCH|RETRIEVE_TOP_K|RERANK_CANDIDATES|BM25_K|BM25_B|RERANK_TOP_K|RERANK_MIN_SCORE|RERANK_MAX_LENGTH|OCR_MODE|HF_ENDPOINT)
        if ! printenv "$key" >/dev/null 2>&1; then
          export "$key=$value"
        fi
        ;;
    esac
  done < .env
fi

# --- Pick a sensible default answer model if none is configured ---
if [[ -z "${LLM_MODEL:-}" ]]; then
  RAM_GB=0
  if command -v sysctl >/dev/null 2>&1; then
    BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
    RAM_GB=$(( BYTES / 1024 / 1024 / 1024 ))
  fi
  if [[ "$RAM_GB" -ge 32 ]]; then
    LLM_MODEL="qwen3.5:9b"
  else
    LLM_MODEL="qwen3.5:4b"
  fi
  export LLM_MODEL
fi
: "${EMBEDDING_MODEL:=bge-m3}"; export EMBEDDING_MODEL
: "${APP_PORT:=8080}"; export APP_PORT

# --- Docker / Compose checks ---
command -v docker >/dev/null 2>&1 || fail "Docker не найден. Установите Docker Desktop: https://www.docker.com/products/docker-desktop/"
docker info >/dev/null 2>&1 || fail "Docker не запущен. Откройте Docker Desktop (или OrbStack) и повторите ./start.sh"

if docker compose version >/dev/null 2>&1; then
  compose() { docker compose "$@"; }
elif command -v docker-compose >/dev/null 2>&1; then
  compose() { docker-compose "$@"; }
else
  fail "Не найден 'docker compose'. Обновите Docker Desktop."
fi

ensure_ollama() {
  command -v ollama >/dev/null 2>&1 || fail "Ollama не найдена. Установите: brew install ollama (или приложение с https://ollama.com/download), затем повторите ./start.sh"
  if ! curl -fsS "$OLLAMA_LOCAL_URL/api/tags" >/dev/null 2>&1; then
    say "Ollama не отвечает — запускаю 'ollama serve' в фоне..."
    nohup ollama serve >"${TMPDIR:-/tmp}/local-docs-assistant-ollama.log" 2>&1 &
    local i
    for i in $(seq 1 30); do
      sleep 1
      if curl -fsS "$OLLAMA_LOCAL_URL/api/tags" >/dev/null 2>&1; then break; fi
    done
  fi
  curl -fsS "$OLLAMA_LOCAL_URL/api/tags" >/dev/null 2>&1 || fail "Ollama недоступна по $OLLAMA_LOCAL_URL. Запустите приложение Ollama и повторите ./start.sh"
}

model_present() {
  local model="$1" want="$1"
  if [[ "$model" != *:* ]]; then want="$model:latest"; fi
  curl -fsS "$OLLAMA_LOCAL_URL/api/tags" | tr -d '[:space:]' | grep -q "\"name\":\"$want\""
}

ensure_model() {
  local model="$1"
  if model_present "$model"; then
    say "Модель $model уже есть в Ollama"
  else
    say "Скачиваю модель $model (ollama pull $model) — это может занять несколько минут..."
    ollama pull "$model" || fail "Не удалось скачать модель $model"
  fi
}

start_app() {
  ensure_ollama
  ensure_model "$EMBEDDING_MODEL"
  ensure_model "$LLM_MODEL"

  if [[ "$BUILD" == "1" ]] \
    || ! docker image inspect "$APP_IMAGE" >/dev/null 2>&1 \
    || ! docker image inspect "$RERANKER_IMAGE" >/dev/null 2>&1; then
    say "Собираю Docker-образы (первая сборка занимает 15–25 минут: Rust, Docling, Granite-Docling, реранкер и модели)..."
    compose build
  fi

  say "Запускаю контейнеры (приложение, Qdrant, реранкер)..."
  compose up -d --no-build

  local i ok=0 health=""
  for i in $(seq 1 60); do
    health="$(curl -fsS "http://127.0.0.1:${APP_PORT}/health" 2>/dev/null || true)"
    if [[ -n "$health" ]]; then ok=1; break; fi
    sleep 1
  done
  if [[ "$ok" != "1" ]]; then
    warn "Приложение не ответило на /health за 60 секунд. Последние строки лога:"
    compose logs --tail 40 app || true
    exit 1
  fi

  health_ready() {
    [[ "$1" == *'"qdrant":true'* ]] && { [[ "$1" == *'"reranker":true'* ]] || [[ "$1" == *'"reranker":"disabled"'* ]]; }
  }
  if ! health_ready "$health"; then
    say "Жду готовности Qdrant и реранкера (загрузка модели BGE Reranker)..."
    for i in $(seq 1 120); do
      health="$(curl -fsS "http://127.0.0.1:${APP_PORT}/health" 2>/dev/null || true)"
      if health_ready "$health"; then break; fi
      sleep 1
    done
    if ! health_ready "$health"; then
      warn "Qdrant или реранкер ещё не готовы. Приложение запущено и будет использовать их по мере готовности."
    fi
  fi

  say "Готово: http://127.0.0.1:${APP_PORT}  (модель ответов: ${LLM_MODEL}, эмбеддинги: ${EMBEDDING_MODEL}, Qdrant + BGE Reranker, OCR: ${OCR_MODE:-auto})"
  if [[ "${NO_OPEN:-0}" != "1" ]] && command -v open >/dev/null 2>&1; then
    open "http://127.0.0.1:${APP_PORT}" || true
  fi
}

case "$ACTION" in
  up|start) start_app ;;
  stop|down)
    compose down
    say "Контейнеры остановлены. Данные сохранены в volume 'assistant-data' и 'qdrant-data'."
    ;;
  logs) compose logs -f app ;;
  status) compose ps ;;
  reset)
    compose down -v
    say "Контейнеры и все данные (документы и поисковый индекс) удалены."
    ;;
esac
