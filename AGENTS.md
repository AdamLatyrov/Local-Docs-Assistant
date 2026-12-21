# AGENTS.md — инструкции для coding-агента (Codex и др.)

Этот файл читается автоматически. Твоя задача — развернуть проект **Local Docs Assistant** на MacBook пользователя (целевая машина: macOS, Apple Silicon) и убедиться, что он работает. Действуй по шагам, проверяй каждый шаг, сообщай пользователю о прогрессе.

## Что это за проект

Локальный помощник по документам (RAG) без облачных AI-сервисов:

- **Backend**: Rust (Axum) + SQLite (метаданные и чанки) — `src/main.rs`; API асинхронное: `POST /api/documents` и `POST /api/chat` возвращают `202 {"job_id": ...}`, прогресс — `GET /api/jobs/{job_id}`.
- **Qdrant** — векторный индекс (коллекция `chunks`, косинус, 1024 измерения).
- **Docling** (`python/worker.py`) — извлечение текста; сканы и изображения — через **Granite-Docling V2 500M** (`OCR_MODE=auto|granite|standard`).
- **BGE Reranker v2 M3** (`python/reranker.py`, отдельный контейнер `reranker`) — переранжирование кандидатов.
- **Ollama** (нативно на macOS, Metal) — эмбеддинги `bge-m3` и LLM `qwen3.5:4b` / `qwen3.5:9b`.
- **Интерфейс**: `http://127.0.0.1:8080` (статика встроена в бинарник, `static/index.html`).
- Подробности: `README.md`, `docs/decisions.md` (ADR и грабли), `docs/local-rag-architecture.md`.

Всё приложение (Rust + Python/Docling + Granite + реранкер) собирается и работает в Docker; на хосте Mac нужны только **Docker Desktop (или OrbStack)** и **Ollama**. Не устанавливай Rust/Python локально для запуска.

## Требования к машине

- macOS на Apple Silicon (`uname -m` → `arm64`; на Intel тоже заведётся, но медленнее).
- Запущенный Docker Desktop или OrbStack (`docker info` отвечает).
- Ollama (`ollama --version`; приложение Ollama или `brew install ollama`).
- ~30 ГБ свободного места на диске и интернет при первом запуске (скачиваются образы/модели).
- Свободный порт `8080` (меняется через `APP_PORT` в `.env`).

## Шаги развёртывания

1. **Проверь окружение** (не устанавливай ничего молча — сначала скажи пользователю, что нужно установить, и получи согласие):
   ```sh
   uname -m
   docker info
   ollama --version
   ```
   Если нет Docker — установи Docker Desktop / OrbStack (например, `brew install --cask docker` или `brew install orbstack`) и попроси пользователя запустить приложение. Если нет Ollama — `brew install ollama` (или приложение с https://ollama.com/download) и запусти `ollama serve`/приложение Ollama.

2. **Убедись, что репозиторий на месте.** Если проект ещё не скачан — склонируй репозиторий (URL пользователь даст вместе с промтом) в удобную папку, например `~/Projects/local-docs-assistant`, и перейди в корень (там лежат `start.sh`, `docker-compose.yml`, `AGENTS.md`).

3. **Запусти проект одной командой** из корня репозитория:
   ```sh
   bash start.sh
   ```
   Скрипт сам: проверит Docker и Ollama, при необходимости запустит `ollama serve`, скачает модели Ollama (`bge-m3` и LLM; на Mac с ≥ 32 ГБ RAM выберет `qwen3.5:9b`, иначе `qwen3.5:4b`; можно задать `LLM_MODEL` в `.env`), соберёт образы при первом запуске (15–25 минут) или использует уже собранные/загруженные, поднимет контейнеры `app`, `reranker`, `qdrant`, дождётся готовности и откроет браузер.

   Если загрузка с `huggingface.co` идёт медленно или недоступна — используй зеркало:
   ```sh
   HF_ENDPOINT=https://hf-mirror.com bash start.sh --build
   ```
   (или пропиши `HF_ENDPOINT=https://hf-mirror.com` в `.env`).

4. **Проверь, что всё работает**:
   ```sh
   curl -s http://127.0.0.1:8080/health
   ```
   Ожидаемый ответ: JSON со `"status":"ok"`, `"qdrant":true`, `"reranker":true`, `"ollama":true`. Открой `http://127.0.0.1:8080` — должен открыться интерфейс «Помощник по документам».

   Быстрый smoke-тест через API (подставь любой небольшой текстовый файл, например `README.md`):
   ```sh
   curl -s -F "file=@README.md" http://127.0.0.1:8080/api/documents
   # → {"job_id":"...", ...}; опрашивай статус:
   curl -s http://127.0.0.1:8080/api/jobs/<JOB_ID>
   # дождись "state":"done" и "result.chunks" > 0
   curl -s -X POST -H "Content-Type: application/json" \
        -d '{"question":"О чём этот документ?"}' http://127.0.0.1:8080/api/chat
   # → {"job_id":"..."}; опрашивай /api/jobs/<JOB_ID> до "state":"done":
   #    в "result" будут "answer" и "sources" с document_name/page/excerpt
   ```
   После проверки можно удалить тестовый документ в интерфейсе (кнопка «Удалить») или через `DELETE /api/documents/<id>`.

5. **Расскажи пользователю**, что готово: открой `http://127.0.0.1:8080`, как загружать документы (PDF, DOCX, TXT, Markdown, PNG, JPG, TIFF; сканы распознаются через Granite-Docling), что первый вопрос/первая загрузка идут дольше, и как остановить (`bash start.sh stop`, данные сохраняются).

## Полезные команды

| Команда | Что делает |
|---|---|
| `bash start.sh` | запустить (при отсутствии образов — собрать) |
| `bash start.sh --build` | пересобрать образы и запустить |
| `bash start.sh logs` | логи приложения |
| `bash start.sh status` | статус контейнеров |
| `bash start.sh stop` | остановить (данные в volume сохраняются) |
| `bash start.sh reset` | ⚠️ остановить и **удалить все документы и индекс** (volumes) |
| `docker compose logs -f app` / `reranker` | подробные логи |

## Ограничения и безопасность

- **Не коммить и не пушь** `.env`, `data/`, `resources/`, `*.tar.gz` — они в `.gitignore`; не добавляй секреты в репозиторий.
- **Не запускай** `bash start.sh reset` и `docker compose down -v` без явного согласия пользователя — это удаляет все загруженные документы и индекс.
- Не меняй модель эмбеддингов/`EMBEDDING_DIMENSION` без необходимости; при смене модели коллекцию Qdrant нужно пересоздать (иначе ошибка размерности).
- Не удаляй `docs/decisions.md` — там зафиксированы принятые решения и уже пройденные грабли.
- Ollama должна работать **нативно на macOS** (Metal), не в Docker.

## Если что-то не работает

- `Docker не запущен` → открой Docker Desktop / OrbStack и дождись состояния Running.
- `Ollama недоступна` → запусти приложение Ollama или `ollama serve`. Проверь, что контейнер её видит:
  `docker compose exec app curl -s http://host.docker.internal:11434/api/tags`.
  Если из контейнера ответа нет — разреши Ollama слушать не только loopback: `launchctl setenv OLLAMA_HOST 0.0.0.0:11434` и перезапусти Ollama (порт 11434 станет доступен в локальной сети — предупреди пользователя).
- Долгая сборка образов → это в основном скачивание моделей; задай `HF_ENDPOINT=https://hf-mirror.com` (см. шаг 3).
- `Приложение не ответило на /health` или ошибки при загрузке → `docker compose logs --tail 100 app` и `docker compose logs --tail 100 reranker`;
  `curl -s http://127.0.0.1:8080/health` покажет, какой сервис недоступен.
- Порт 8080 занят → добавь `APP_PORT=8081` в `.env`, перезапусти `bash start.sh` и используй `http://127.0.0.1:8081`.
- Образы для Mac должны собираться нативно под `linux/arm64` (так и делает `start.sh`); не используй образы/архивы, собранные на x86_64.
