# Соответствие проекта архитектуре «Локальный AI-ассистент для работы с документами»

Сравнение текущего кода (`local-docs-assistant`) с обновлённым документом `local-rag-architecture.md` (копия — в `docs/local-rag-architecture.md`).

Обозначения: ✅ соответствует · 🟡 частично · ❌ не соответствует · ➕ добавлено сверх документа

## 1. MVP (раздел 2.1 архитектуры)

| Компонент | По документу (MVP) | Сейчас в проекте | Статус |
|---|---|---|---|
| Обработка документов | Docling: стандартный пайплайн для текстовых PDF/DOCX/TXT/MD, VLM-пайплайн для сканов и изображений | `python/worker.py`: стандартный `DocumentConverter` без OCR для текстовых PDF (режим `auto`), VLM-пайплайн для сканов/изображений | ✅ |
| OCR / Document AI | Granite-Docling V2 500M (Transformers в Docker / MLX нативно на Mac), авто-подключение для сканов, откат на встроенный OCR | `python/worker.py`: `VlmConvertOptions.from_preset("granite_docling_v2_500m")` + `VlmPipeline`; `OCR_MODE=auto/granite/standard`; fallback на стандартный пайплайн; модели предзагружены в Docker-образе | ✅ |
| Embedding | BGE-M3 через Ollama | `bge-m3` через Ollama `/api/embed`, батчи по 16, размерность 1024 (`EMBEDDING_DIMENSION`), `EMBEDDING_NUM_GPU` настраивается | ✅ |
| Поисковая база | Qdrant, косинусная метрика, payload с документом/страницей/текстом | Коллекция Qdrant (`QDRANT_COLLECTION`, по умолчанию `chunks`): создаётся автоматически, точки с payload `document_id/document_name/page/content/chunk_index`, поиск через `/points/query`, удаление по фильтру `document_id`, payload-индекс по `document_id` | ✅ |
| Reranker | BGE Reranker v2 M3 (CPU), топ-20 → топ-5 с порогом | `python/reranker.py` (HTTP-сервис, `POST /rerank`, sigmoid-вероятности), отдельный контейнер `reranker`; в чате: топ-20 из Qdrant → реранжирование → порог `RERANK_MIN_SCORE=0.1` → топ-5 в LLM; при недоступности — откат на порядок Qdrant | ✅ |
| Языковая модель | Qwen 3.5 4B / 9B через Ollama | Ollama `/api/chat`, `LLM_MODEL` (по умолчанию `qwen3.5:4b`; `start.sh` на Mac с ≥ 32 ГБ RAM выбирает `qwen3.5:9b`), `num_ctx=8192` | ✅ |
| Запуск моделей | Ollama нативно на хосте (Metal), остальное — в Docker | Ollama на хосте Mac, контейнер обращается по `host.docker.internal:11434`; docling/reranker/qdrant — в Docker Compose | ✅ |
| Backend | Rust (Axum) + Python-воркер Docling и Python-сервис реранкера | `src/main.rs` (Axum, SQLite, REST-клиенты к Ollama/Qdrant/реранкеру), `python/worker.py`, `python/reranker.py` | ✅ |
| Интерфейс | HTML + JavaScript (одна статическая страница) | `static/index.html`: загрузка документов (PDF/DOCX/TXT/MD/PNG/JPG/TIFF), список документов, чат, источники | ✅ |
| Хранение данных | SQLite (метаданные и чанки) + Qdrant (векторный индекс) + локальный диск; история чатов не сохраняется | `documents` и `chunks(document_id, point_id, page, content)` в SQLite; векторы — в Qdrant; файлы — в `data/documents`; история чатов не хранится | ✅ |
| Запуск и эксплуатация | Docker Compose (`app`, `reranker`, `qdrant`), `start.sh` | `Dockerfile`, `Dockerfile.reranker`, `docker-compose.yml`, `start.sh`, `Makefile`, health-check `GET /health` | ✅ |
| Health-check | не описан | `GET /health` возвращает статус БД, Qdrant и реранкера; Docker `HEALTHCHECK` | ➕ |

## 2. Что изменилось по сравнению с первым MVP

- **Поиск**: вместо полного перебора эмбеддингов в SQLite — Qdrant (REST API из Rust, без новых крейтов). Старая таблица `chunks` с колонкой `embedding` при первом запуске пересоздаётся; документы, загруженные в старом MVP, нужно загрузить заново.
- **OCR**: добавлен Granite-Docling V2 500M (Docling VLM pipeline). В режиме `auto` текстовые PDF обрабатываются быстрым стандартным пайплайном без OCR, а изображения и сканы (мало текста в текстовом слое) — через Granite-Docling. Добавлена загрузка изображений (PNG/JPG/TIFF).
- **Reranker**: добавлен отдельный Python-сервис `python/reranker.py` с моделью BAAI/bge-reranker-v2-m3 (CPU), в compose — сервис `reranker`. В чате из Qdrant берётся топ-20, после реранжирования — топ-5 с порогом 0.1. Если сервис недоступен, чат продолжает работать в порядке векторного поиска.
- **Docker**: образы `local-docs-assistant` (Rust + Docling/Granite) и `local-docs-assistant-reranker` (BGE Reranker), сервис `qdrant` (`qdrant/qdrant:v1.20.4`), модели Docling/Granite и реранкера предзагружены в образы.
- **Гибридный поиск** (22.12.2026, ADR-016): к dense-каналу BGE-M3 добавлен лексический **BM25** — полнотекстовый payload-индекс Qdrant по `content` (Snowball `russian`, `scoring: true`), оба канала опрашиваются одним запросом (`prefetch` dense топ-20 + BM25 топ-20), результаты объединяются **RRF**, затем существующий реранкер → топ-5. Включается `HYBRID_SEARCH=1` (по умолчанию), при `0` или ошибке — фолбэк на dense-only; индекс строится из уже сохранённого payload, перезагрузка документов не требуется. Закрывает пункт «гибридный поиск» из открытых вопросов MVP.

## 3. Отличия от полноценной системы (раздел 3 архитектуры)

Это осознанные упрощения MVP, зафиксированные в обновлённом документе:

- Backend: Rust + Python вместо Spring Boot + Spring AI + Python.
- Интерфейс: статическая HTML/JS-страница вместо React.
- Хранение: SQLite + Qdrant вместо PostgreSQL + Qdrant; нет истории чатов, версий документов.
- Нет пользователей/ролей (Spring Security), очередей переиндексации, мониторинга, резервного копирования, VLM для графиков/схем (Qwen 3.5 в визуальном режиме), vLLM.
- Нет отдельного режима с формальным вердиктом «соответствует / не соответствует»: ассистент отвечает в свободной форме с источниками; вердикт можно запросить вопросом в чате, но без структурированного формата и сохранения проверок.

## 4. Проверка

- `cargo check --locked` и `cargo build --release --locked` — проходят на Windows после установки Build Tools 2022 (MSVC 14.44) и Windows SDK 10.0.26100 (см. `decisions.md`, ADR-012).
- `rustfmt --check src/main.rs` — форматирование в порядке.
- `python -m py_compile python/worker.py python/reranker.py python/prefetch_models.py` — синтаксис Python в порядке.
- Docker Desktop 4.103 (WSL2) настроен на ручной запуск/без автообновлений; после перезагрузки Windows запущен вручную.
- `docker compose build` (linux/amd64) — образы `local-docs-assistant:latest` (6.86 ГБ) и `local-docs-assistant-reranker:latest` (5.52 ГБ) собраны. Сборка под `linux/arm64` для Mac ещё не выполнялась — на Apple Silicon надёжнее собрать нативно через `bash start.sh`.
- End-to-end тест в Docker на Windows (Ollama на хосте, `bge-m3` + `qwen3.5:4b`): `/health` → `qdrant:true, ollama:true, reranker:true`; загрузка `contract.txt` и `scan.png` (Granite-Docling V2 500M) и вопросы по ним → верные ответы с источниками; удаление документов удалило их из SQLite и Qdrant. После включения GPU (RTX 4060 Laptop, CUDA 13.2), `think:false`, очистки приветствий из вопроса и асинхронных задач `/api/jobs` «тёплый» ответ чата занимает ~22–26 с (реранжер на CPU ~20 с, генерация на GPU 1–5 с), вопрос-приветствие — 0,06 с, загрузка txt на 18 фрагментов — ~10 с. Подробности — в `decisions.md`, раздел 4.
