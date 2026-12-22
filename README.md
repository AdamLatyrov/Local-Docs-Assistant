# Local Docs Assistant

A small, local-first assistant for searching corporate documents and answering questions with document sources.

## Architecture

- Rust and Axum serve the web UI and API.
- SQLite stores document metadata and page-aware chunks; **Qdrant** stores the vector index (payload: `document_id`, `document_name`, `page`, `content`, `chunk_index`) and a **full-text BM25 index on `content`** (Snowball stemmer `russian`, `scoring: true`) created automatically from the stored payload.
- Ollama provides local BGE-M3 embeddings and a configurable Qwen model. Embeddings use the available accelerator by default (`EMBEDDING_NUM_GPU=-1`: Metal on macOS, CUDA on Windows/Linux if Ollama sees a GPU); set `0` to force CPU. Chat requests are sent with `think: false` (Qwen 3.5 thinking mode made answers many times slower) and `keep_alive: "15m"`.
- Long operations run as background jobs (`POST /api/documents` and `POST /api/chat` return `{"job_id": ...}`, `GET /api/jobs/{id}` reports stage, progress, detail and result). The UI polls the job and shows detailed stages (extraction/OCR, chunking, embeddings, indexing; embedding → Qdrant search → rerank → generation for chat).
- Greetings and politeness fillers ("Привет, расскажи мне…") are stripped from the question edges before embedding and reranking; a greeting-only message gets an instant greeting reply without calling the models.
- A small Docling Python worker extracts text. Scanned PDFs and images are processed by **Granite-Docling V2 500M** through Docling's VLM pipeline (MLX on Apple Silicon when run natively, Transformers in Docker). The worker is started as a child process by the Rust app, not exposed as a network service.
- **BGE Reranker v2 M3** (`python/reranker.py`, CPU) reorders the top candidates from Qdrant before they are sent to the LLM. Without a reranker URL the app falls back to vector order.
- The app binds to `127.0.0.1` by default.

Retrieval flow (hybrid search, `HYBRID_SEARCH=1`): cleaned question → BGE-M3 embedding (Ollama) → one Qdrant query with two prefetches: dense top-20 by cosine similarity (minimum score 0.25) **and** lexical BM25 top-20 over the `content` full-text index → Reciprocal Rank Fusion (RRF) → top-12 candidates → BGE Reranker v2 M3 (512 tokens per pair) → top-5 (minimum rerank score 0.1) → Qwen via Ollama (`think: false`) with `[S1]…[S5]` sources. The channels do not exclude each other: Qdrant queries both independently, unions their candidates and ranks them by RRF; if one channel returns nothing, the results of the other are used. With `HYBRID_SEARCH=0` only the dense channel is used; if hybrid search fails, the app automatically falls back to dense-only.

## OCR modes

`OCR_MODE` controls how PDFs and images are processed by `python/worker.py`:

- `auto` (default): text PDFs go through the standard Docling pipeline without OCR; images and PDFs with too little text layer (less than `OCR_AUTO_MIN_CHARS_PER_PAGE`, default 80 chars/page) are retried with Granite-Docling V2 500M. If Granite-Docling fails, the worker falls back to the standard pipeline with OCR.
- `granite`: always use Granite-Docling V2 500M for PDF and image inputs.
- `standard`: legacy behavior — Docling standard pipeline with its built-in OCR (RapidOCR).

Supported upload formats: PDF, DOCX, TXT, Markdown, PNG, JPG, TIFF.

## Requirements

- Rust stable and Cargo
- Python 3.11–3.13 recommended for Docling
- Ollama
- Qdrant (v1.20+)
- Linux, Windows, or macOS

For a low-memory CPU server, begin with a small Ollama model such as `qwen3.5:2b`; use `qwen3.5:4b` when RAM and latency allow. The model is selected with `LLM_MODEL`. Model and Docling files are downloaded locally on first use; the application sends no document or prompt to a cloud AI service.

## Setup (без Docker)

1. Install Ollama and pull the selected models:

   ```sh
   ollama pull bge-m3
   ollama pull qwen3.5:4b
   ```

2. Start Qdrant:

   ```sh
   docker run -d --name qdrant -p 127.0.0.1:6333:6333 -v qdrant-data:/qdrant/storage qdrant/qdrant:v1.20.4
   ```

3. Create and activate a Python virtual environment, then install the document worker:

   ```sh
   python3 -m venv .venv
   . .venv/bin/activate
   pip install -r python/requirements.txt -r python/requirements-ocr.txt
   ```

   On Windows, create the environment with `py -3.13 -m venv .venv` and activate it with `.venv\\Scripts\\Activate.ps1`. To pre-download Docling models for offline work: `python python/prefetch_models.py`.

4. Optional (recommended): install and run the reranker in a second terminal:

   ```sh
   pip install -r python/requirements-reranker.txt
   python python/reranker.py
   ```

5. Copy `.env.example` to `.env`, adjust model names if needed, and run:

   ```sh
   cargo run --release
   ```

6. Open `http://127.0.0.1:8080`.

## Docker: быстрый старт на MacBook (и Linux)

Приложение запускается через Docker Compose в трёх контейнерах: `app` (Rust + Docling + Granite-Docling OCR), `reranker` (BGE Reranker v2 M3 на CPU) и `qdrant` (векторная база). Ollama запускается **нативно на macOS** и даёт ускорение Metal — как и рекомендует архитектура.

### Что нужно

- macOS (Apple Silicon: M1–M5) с установленным и запущенным [Docker Desktop](https://www.docker.com/products/docker-desktop/) (или OrbStack).
- Установленная [Ollama](https://ollama.com/download): приложение Ollama или `brew install ollama`.
- ~25–30 ГБ свободного места на диске (образы с моделями + модели Ollama) и интернет при первом запуске.
- Ничего больше: Python, Rust, Docling, Granite-Docling, реранкер, Qdrant и их модели уже внутри образов.

### Запуск одной командой

```sh
bash start.sh
```

Скрипт (или `make up`, либо `./start.sh`, если файл исполняемый) сам:

1. проверит Docker и Ollama, при необходимости запустит `ollama serve`;
2. скачает модели `bge-m3` и модель ответов в Ollama (если их ещё нет);
3. выберет модель ответов: `qwen3.5:4b` по умолчанию или `qwen3.5:9b`, если в Mac ≥ 32 ГБ памяти (можно задать вручную через `LLM_MODEL`);
4. соберёт образы при первом запуске (15–25 минут: Rust, Docling, Granite-Docling, реранкер и модели) или сразу использует уже загруженные/собранные образы;
5. поднимет контейнеры и дождётся готовности Qdrant и реранкера;
6. откроет `http://127.0.0.1:8080` (только loopback) в браузере.

Ollama вызывается из контейнера по адресу `http://host.docker.internal:11434`, Qdrant и реранкер — по внутренней сети Docker (`qdrant:6333`, `reranker:8001`) и наружу не публикуются.

### Управление

| Команда | Что делает |
|---|---|
| `bash start.sh` / `make up` | запустить (при отсутствии образов — собрать) |
| `bash start.sh --build` | пересобрать образы и запустить |
| `bash start.sh logs` / `make logs` | логи приложения |
| `bash start.sh status` / `make status` | состояние контейнеров |
| `bash start.sh stop` / `make down` | остановить (данные сохраняются) |
| `bash start.sh reset` / `make reset` | остановить и удалить все документы и поисковый индекс |
| `make build` | пересобрать образы без кэша |

Документы и SQLite-база хранятся в Docker volume `assistant-data` (внутри контейнера — `/data`), векторный индекс — в volume `qdrant-data`.

### Настройки

Можно скопировать `.env.example` в `.env` и поменять нужные значения (compose читает `.env` как значения по умолчанию):

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `LLM_MODEL` | `qwen3.5:4b` (авто: `qwen3.5:9b` при RAM ≥ 32 ГБ) | модель ответов в Ollama |
| `EMBEDDING_MODEL` | `bge-m3` | модель эмбеддингов |
| `EMBEDDING_DIMENSION` | `1024` | размерность вектора (размер коллекции Qdrant) |
| `EMBEDDING_NUM_GPU` | `-1` | `-1` — разрешить Ollama использовать GPU/Metal для эмбеддингов; `0` — только CPU |
| `OCR_MODE` | `auto` | `auto` / `granite` / `standard` — см. раздел «OCR modes» |
| `QDRANT_COLLECTION` | `chunks` | имя коллекции Qdrant |
| `HYBRID_SEARCH` | `1` | `1` — гибридный поиск (dense + BM25, слияние RRF); `0` — только векторный поиск |
| `RETRIEVE_TOP_K` | `20` | сколько кандидатов забирать из каждого канала (dense и BM25) до слияния |
| `RERANK_CANDIDATES` | `12` | сколько кандидатов после RRF уходит в реранкер |
| `BM25_K` | `1.2` | насыщение частоты термина в BM25 |
| `BM25_B` | `0.75` | нормировка по длине фрагмента в BM25 (0–1) |
| `RERANK_TOP_K` | `5` | сколько фрагментов уходит в LLM после реранжирования |
| `RERANK_MIN_SCORE` | `0.1` | минимальная вероятность реранкера (0–1), ниже — фрагмент отбрасывается |
| `RERANK_MAX_LENGTH` | `512` | максимум токенов на пару «вопрос + фрагмент» в реранкере (меньше — быстрее на CPU) |
| `MAX_UPLOAD_MB` | `100` | лимит размера загружаемого файла |
| `APP_PORT` | `8080` | порт на `127.0.0.1` |
| `OMP_NUM_THREADS` | `4` | потоки Docling и реранкера в контейнерах |
| `OLLAMA_URL_DOCKER` | `http://host.docker.internal:11434` | адрес Ollama для контейнера |
| `RERANKER_URL_DOCKER` | `http://reranker:8001` | адрес реранкера для контейнера |
| `HF_ENDPOINT` | `https://huggingface.co` | зеркало Hugging Face для сборки образов (например, `https://hf-mirror.com`, если huggingface.co медленный) |

Переменные `HOST`, `PORT`, `DATABASE_PATH`, `DOCUMENTS_PATH`, `QDRANT_URL`, `RERANKER_URL`, `PYTHON_*` из `.env` относятся к прямому запуску бинарника и в Docker игнорируются (внутри контейнеров они фиксированы).

### Передать другому человеку на Mac

**Вариант 1 (рекомендуется): передать папку проекта (или GitHub-репозиторий).** Достаточно отправить репозиторий без `target/`, `.venv/`, `data/`, `resources/` и `.env`. Получатель ставит Docker Desktop и Ollama и выполняет `bash start.sh` — образы соберутся нативно под Apple Silicon (arm64), это самый надёжный путь. Для передачи через coding-агента (Codex) в репозитории лежат [`HANDOFF_PROMPT.md`](HANDOFF_PROMPT.md) (готовый промт) и [`AGENTS.md`](AGENTS.md) (инструкции для агента, читаются автоматически).

**Вариант 2: передать готовые образы.** На машине с той же архитектурой (arm64 → Apple Silicon):

```sh
docker buildx build --platform linux/arm64 -t local-docs-assistant:latest --load .
docker buildx build --platform linux/arm64 -f Dockerfile.reranker -t local-docs-assistant-reranker:latest --load .
docker pull --platform linux/arm64 qdrant/qdrant:v1.20.4
make save            # получится local-docs-assistant-docker.tar.gz (~8–10 ГБ)
```

Получатель на Mac:

```sh
make load            # или: docker load -i local-docs-assistant-docker.tar.gz
bash start.sh        # найдёт готовые образы и не будет их пересобирать
```

Образы, собранные на x86_64 (amd64), на Apple Silicon пойдут только через эмуляцию и будут медленными/нестабильными (PyTorch под Rosetta), поэтому для передачи на Mac собирайте `linux/arm64` или просто используйте вариант 1. Ollama-модели в образы не входят — `start.sh` скачает их на машине получателя.

### Если что-то не работает

- `Docker не запущен` — откройте Docker Desktop и дождитесь, пока он перейдёт в состояние Running.
- `Ollama недоступна` — запустите приложение Ollama или `ollama serve`. Проверьте, что контейнер видит Ollama: `docker compose exec app curl -s http://host.docker.internal:11434/api/tags`. Если изнутри контейнера ответа нет, разрешите Ollama слушать не только loopback: `launchctl setenv OLLAMA_HOST 0.0.0.0:11434` и перезапустите Ollama (порт 11434 станет доступен в локальной сети — учитывайте это).
- Состояние сервисов: `curl -s http://127.0.0.1:8080/health` покажет доступность Qdrant и реранкера (`"qdrant":true`, `"reranker":true`).
- Первый вопрос и первая загрузка документа идут дольше: Ollama загружает модель в память, Docling — свои модели, реранкер — модель BGE Reranker; распознавание сканов через Granite-Docling на CPU занимает заметно больше времени, чем текстовых PDF.
- Сборка образов идёт долго, если huggingface.co недоступен или медленный: задайте зеркало `HF_ENDPOINT=https://hf-mirror.com` (в `.env` или `HF_ENDPOINT=https://hf-mirror.com bash start.sh --build`).
- `docker compose logs -f app` покажет ошибки загрузки/индексации, `docker compose logs -f reranker` — логи реранкера.
- Если в Qdrant уже лежит коллекция другой размерности (например, после смены `EMBEDDING_MODEL`), удалите коллекцию или выполните `bash start.sh reset` и загрузите документы заново.

Подробное сравнение текущей реализации с архитектурным документом — в [`docs/architecture-compliance.md`](docs/architecture-compliance.md); обновлённый архитектурный документ — в [`docs/local-rag-architecture.md`](docs/local-rag-architecture.md); журнал версий и принятых решений (ADR, грабли, версии зависимостей) — в [`docs/decisions.md`](docs/decisions.md).

## Windows: локальная сборка и Docker

Проверено на Windows 11 (x64):

- **Rust**: установлены VS Build Tools 2022 (workload `VCTools` + Windows SDK 10.0.26100), поэтому `cargo check --locked` и `cargo build --release --locked` работают без WSL. Для сборки Linux-образов используется Docker.
- **Docker Desktop** установлен с WSL2-бэкендом (`--backend=wsl-2`), но настроен работать **только по требованию**:
  - автозапуск при входе в Windows отключён (ключ `HKCU\...\Run\Docker Desktop` удалён, в `%APPDATA%\Docker\settings-store.json` выставлены `AutoStart=false`, `OpenUIOnStartupDisabled=true`, `CheckForUpdates=false`, `AutoDownloadUpdates=false`);
  - служба `com.docker.service` переведена в ручной запуск (`Manual`) и не висит в фоне;
  - запуск — `scripts\windows\start-docker.cmd` (или ярлык Docker Desktop), полная остановка — `scripts\windows\stop-docker.cmd` (закрывает Docker Desktop, службу и WSL2-виртуалку);
  - если Docker Desktop после первого запуска вернул свои настройки — выполните `powershell -ExecutionPolicy Bypass -File scripts\windows\docker-autostart-off.ps1`.
- Компоненты WSL (`Microsoft-Windows-Subsystem-Linux`, `VirtualMachinePlatform`) включаются через DISM; после их включения нужна **одна перезагрузка** Windows, затем можно запускать Docker Desktop.
- Сборка образов под Apple Silicon из Windows: `docker buildx build --platform linux/arm64 -t local-docs-assistant:latest --load .` (и аналогично `-f Dockerfile.reranker`), либо проще передать коллеге папку проекта и собрать нативно на Mac через `bash start.sh`.

## Linux server

`deploy/local-docs-assistant.service` is a systemd template for a dedicated unprivileged user. Install the binary and Python worker under `/opt/local-docs-assistant`, create `/var/lib/local-docs-assistant`, then provide `/etc/local-docs-assistant.env` with at least:

```ini
HOST=127.0.0.1
DATABASE_PATH=/var/lib/local-docs-assistant/assistant.sqlite3
DOCUMENTS_PATH=/var/lib/local-docs-assistant/documents
PYTHON_EXECUTABLE=/opt/local-docs-assistant/.venv/bin/python
PYTHON_WORKER=/opt/local-docs-assistant/python/worker.py
QDRANT_URL=http://127.0.0.1:6333
RERANKER_URL=http://127.0.0.1:8001
LLM_MODEL=qwen3.5:2b
```

Keep the app, Ollama, Qdrant and the reranker bound to loopback. Do not add a public Nginx route until access control is in place; an SSH tunnel can be used for private demonstrations.

## Configuration

All settings come from environment variables or `.env`; see `.env.example`. Change `LLM_MODEL` to `qwen3.5:9b` or another Ollama model to swap the answer model. Set `EMBEDDING_NUM_GPU=-1` on systems where Ollama should use its available accelerator. Leave `RERANKER_URL` empty to disable reranking. The database and original uploaded files live under `data/` by default and are excluded from Git; Qdrant data lives in its own volume.

## Status

The upload, extraction (including Granite-Docling OCR for scans/images), indexing in Qdrant, semantic retrieval, BGE reranking, answer generation, source display, and deletion paths are implemented and verified end-to-end in Docker on Windows (linux/amd64; see `docs/decisions.md`, section 4). The Docker images for macOS (`linux/arm64`) have not been built yet — on Apple Silicon they are built natively by `bash start.sh`.
