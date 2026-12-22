# Журнал версий и архитектурных решений (Decision Log)

Документ фиксирует, **от чего мы идём**, **какие решения приняли и почему**, какие компромиссы и грабли уже пройдены — чтобы не повторять ошибки и не возвращаться к отвергнутым вариантам.

Правило: любое значимое изменение стека, модели, схемы хранения или способа запуска добавляется сюда новой записью (дата, статус, контекст, решение, последствия). Архитектурный обзор — в `local-rag-architecture.md`, матрица соответствия — в `architecture-compliance.md`.

## 1. Версии (этапы)

| Версия | Дата | Что входит | Чем отличается от предыдущей |
|---|---|---|---|
| **MVP 0.1** | 20.12.2026 | Rust (Axum) + статический HTML/JS; SQLite (документы, чанки, эмбеддинги в JSON); косинусный поиск полным перебором в памяти; Docling со встроенным OCR; Ollama (BGE-M3 + Qwen 3.5 4B/9B); systemd-юнит | Первая рабочая версия: загрузка → извлечение → индексация → поиск → ответ с источниками → удаление |
| **MVP 0.2** | 21.12.2026 | **Qdrant** (векторный индекс); **BGE Reranker v2 M3** (Python HTTP-сервис, отдельный Docker-образ); **Granite-Docling V2 500M** через Docling VLM pipeline (`OCR_MODE=auto/granite/standard`), загрузка PNG/JPG/TIFF; Docker Compose (`app`, `reranker`, `qdrant`), `Dockerfile`, `Dockerfile.reranker`, `start.sh`, `Makefile` (`save`/`load`), `GET /health`, обновлённые документы | Поиск вынесен в Qdrant; добавлены реранкер (топ-20 → топ-5) и OCR для сканов; появился воспроизводимый запуск в Docker на MacBook и передача коллеге |

### Зафиксированные версии зависимостей (на 21.12.2026)

| Компонент | Версия / диапазон | Где зафиксировано |
|---|---|---|
| Rust | edition 2024; `Cargo.lock` в репозитории | `Cargo.toml`, `Cargo.lock` |
| Rust-образ сборки | `rust:1-bookworm` | `Dockerfile` |
| Python (образы) | `python:3.12-slim-bookworm` | `Dockerfile`, `Dockerfile.reranker` |
| Docling | `docling[vlm]>=2.159,<2.160` | `python/requirements.txt` |
| Transformers | `>=5.23,<6` (нужен для GraniteDocling V2 500M) | `python/requirements.txt`, `python/requirements-reranker.txt` |
| PyTorch | оба образа: CPU-колёса `+cpu` из `download.pytorch.org/whl/cpu` (torch 2.16.0+cpu и torchvision 0.29.1+cpu в образе приложения, torch 2.16.0+cpu в реранкере) | `Dockerfile*` |
| Qdrant | `qdrant/qdrant:v1.20.4` | `docker-compose.yml`, `Makefile` |
| Ollama-модели | `bge-m3` (эмбеддинги, 1024 dim); `qwen3.5:4b` по умолчанию, `qwen3.5:9b` при RAM ≥ 32 ГБ | `.env.example`, `start.sh` |
| Reranker-модель | `BAAI/bge-reranker-v2-m3` (предзагружена в образ) | `Dockerfile.reranker` |
| OCR-модель | `ibm-granite/granite-docling-v2-500m` (предзагружена в образ) | `Dockerfile` |

## 2. Архитектурные решения (ADR)

### ADR-001. Всё локально, без облачных AI-сервисов
**Статус:** принято.
**Контекст:** корпоративные документы нельзя отправлять в облако; целевое железо — MacBook и ПК без обязательной GPU.
**Решение:** LLM, эмбеддинги, реранкер, OCR и поиск работают локально. Интернет нужен только для первой загрузки моделей и образов.
**Последствия:** нужно управлять памятью и последовательностью загрузки моделей; на слабом CPU ответы и OCR медленнее.

### ADR-002. Ollama — нативно на macOS, остальное — в Docker
**Статус:** принято.
**Контекст:** в Docker на Mac нет доступа к Metal; архитектура прямо рекомендует запускать Ollama в macOS.
**Решение:** Ollama (LLM + BGE-M3) работает на хосте; контейнер приложения ходит в неё по `http://host.docker.internal:11434`. Docling/Granite-Docling, реранкер и Qdrant — в Docker Compose. На Linux/Windows Ollama может быть и в контейнере — меняется только `OLLAMA_URL_DOCKER`.
**Последствия:** на Mac пользователь ставит Docker Desktop + Ollama; при недоступности Ollama из контейнера — см. «Грабли» (launchctl setenv OLLAMA_HOST).

### ADR-003. Бэкенд: Rust (Axum) + Python-воркеры вместо Spring Boot + Python
**Статус:** принято для MVP; в полной системе (раздел 3 архитектуры) остаётся Spring Boot + Spring AI.
**Контекст:** нужен лёгкий сервис на одном бинарнике, работающий на ноутбуке с минимальным потреблением памяти.
**Решение:** HTTP/API/оркестрация — Rust + Axum; тяжёлые ML-задачи — отдельные Python-процессы/сервисы (Docling-воркер запускается как дочерний процесс, реранкер — отдельный HTTP-сервис).
**Последствия:** меньше памяти и проще упаковка; но стек расходится с целевым корпоративным, и при развитии в полноценную систему потребуется либо сохранить Rust как отдельный сервис, либо мигрировать на Spring Boot.

### ADR-004. Интерфейс: статический HTML/JS вместо React
**Статус:** принято для MVP; React — в полной системе.
**Контекст:** нужен простой чат, загрузка документов и источники без сборки фронтенда.
**Решение:** один `static/index.html` встраивается в бинарник через `include_str!`.
**Последствия:** нулевая сборка и минимальные зависимости; нет компонентности и богатого UI (история чатов, админка — только при переходе на React).

### ADR-005. Хранение: SQLite + Qdrant + диск; без PostgreSQL и истории чатов в MVP
**Статус:** принято для MVP; PostgreSQL — в полной системе.
**Контекст:** SQLite уже хранил метаданные и чанки; для одного пользователя этого достаточно.
**Решение:** SQLite хранит `documents` (id, name, stored_path, created_at) и `chunks` (document_id, point_id, page, content); Qdrant — векторы и payload (`document_id`, `document_name`, `page`, `content`, `chunk_index`); оригиналы файлов — на диске. История чатов не сохраняется.
**Последствия:** простое развёртывание; часть метаданных дублируется в payload Qdrant ради быстрого формирования источников; при смене модели эмбеддингов нужен сброс коллекции.

### ADR-006. Поиск: Qdrant через REST, без отдельного Rust-крейта
**Статус:** принято (MVP 0.2).
**Контекст:** косинусный перебор всех чанков в памяти и эмбеддинги в JSON-колонке SQLite не масштабируются; по архитектуре нужен Qdrant. Крейт `qdrant-client` не проверялся в сборке (на машине разработки не было линкера).
**Решение:** REST-вызовы к Qdrant через уже используемый `reqwest`: идемпотентное создание коллекции (`EMBEDDING_DIMENSION`, по умолчанию 1024, метрика Cosine), upsert батчами по 64, поиск через `POST /points/query`, удаление по фильтру `document_id` (`POST /points/delete`), payload-индекс `document_id` создаётся при создании коллекции. При старте приложение до 15 секунд ждёт готовности Qdrant.
**Последствия:** нет новых зависимостей Rust; запросы к Qdrant — по HTTP. При смене размерности эмбеддингов коллекцию нужно пересоздать (`bash start.sh reset`).

### ADR-007. Реранкер: BGE Reranker v2 M3 отдельным Python-сервисом на CPU
**Статус:** принято (MVP 0.2).
**Контекст:** по архитектуре нужен реранкер BGE Reranker v2 M3; в Ollama нет штатного rerank-эндпоинта; тянуть ONNX/модель в Rust-бинарь — лишний риск сборки.
**Решение:** `python/reranker.py` — минимальный HTTP-сервис на стандартной библиотеке (`ThreadingHTTPServer`), `GET /health` и `POST /rerank` (sigmoid-вероятности по парам «вопрос + фрагмент», `RERANK_MAX_LENGTH=1024`, батчи по 8, блокировка вокруг инференса). Отдельный образ `Dockerfile.reranker` с CPU-колёсами PyTorch и предзагруженной моделью. В чате: топ-20 из Qdrant (порог косинуса 0.25) → реранжирование → порог `RERANK_MIN_SCORE=0.1` → топ-5 в LLM. Если реранкер не настроен или недоступен — используется порядок векторного поиска.
**Последствия:** модель грузится один раз при старте контейнера (~2.3 ГБ весов в образе); инференс на CPU медленнее GPU, но для одного пользователя приемлем; без реранкера система деградирует, а не падает.

### ADR-008. OCR: Granite-Docling V2 500M через Docling VLM pipeline, режим `auto`
**Статус:** принято (MVP 0.2).
**Контекст:** встроенный OCR Docling (RapidOCR; в Docling 2.159 он входит в `standard`, а EasyOCR — отдельный extra) слабее на сканах и сложной вёрстке; по архитектуре нужен Granite-Docling V2 500M. Прогонять все текстовые PDF через VLM дорого и медленно.
**Решение:** `python/worker.py`, `OCR_MODE=auto` (по умолчанию):
- текстовые PDF — стандартный пайплайн Docling **без OCR**; если в текстовом слое ≥ `OCR_AUTO_MIN_CHARS_PER_PAGE` (80) символов на страницу, он и используется;
- изображения (PNG/JPG/TIFF) и сканы PDF — VLM-пайплайн `granite_docling_v2_500m` (`VlmConvertOptions.from_preset`, `VlmPipeline`);
- при сбое Granite-Docling — откат на стандартный пайплайн с OCR (RapidOCR).
Режимы `granite` (всегда VLM) и `standard` (старое поведение) оставлены для отладки. Движок Docling `AUTO_INLINE`: в Docker (Linux) — Transformers на CPU, при нативном запуске на Mac — MLX. Модели (layout, tableformer, rapidocr, granite_docling_v2_500m) предзагружены в образ.
**Последствия:** сканы распознаются качественнее без отдельного сервиса; OCR на CPU заметно медленнее текстовых PDF; образ вырос примерно на 1.2 ГБ; нужны `docling[vlm]>=2.159,<2.160` и `transformers>=5.23` (иначе нет архитектуры `GraniteDoclingForConditionalGeneration`).

### ADR-009. Docker-образы: раздельные, с предзагруженными моделями, non-root
**Статус:** принято.
**Контекст:** коллеге нужно передать проект так, чтобы «всё работало сразу», без установки Python/Rust/Docling и без скачивания моделей при первом документе.
**Решение:** multi-stage `Dockerfile` (сборка Rust на `rust:1-bookworm`, runtime на `python:3.12-slim-bookworm`), отдельный `Dockerfile.reranker`; модели Docling/Granite и BGE Reranker запекаются в образы; контейнеры работают от пользователя `app` (uid 10001); `HEALTHCHECK` через `/health`. Ollama-модели в образы не входят — их тянет `start.sh` (они большие и обновляются независимо).
**Последствия:** образы большие (приложение + реранкер + Qdrant ~ 8–10 ГБ в сжатом tar), зато первый запуск работает без скачивания моделей. Собирать нужно под `linux/arm64` для Apple Silicon (x86 через эмуляцию/PyTorch под Rosetta — медленно и рискованно).

### ADR-010. Запуск одной командой: `start.sh`, авто-выбор LLM, ожидание готовности
**Статус:** принято.
**Контекст:** передача другому человеку на MacBook; нельзя требовать ручной настройки.
**Решение:** `bash start.sh` проверяет Docker и Ollama (при необходимости запускает `ollama serve`), тянет `bge-m3` и LLM (`qwen3.5:4b`, а при RAM ≥ 32 ГБ — `qwen3.5:9b`, если `LLM_MODEL` не задан), собирает образы только если их нет (или передан `--build`), поднимает compose, ждёт `/health` и готовности Qdrant/реранкера, открывает браузер. Есть `stop`, `logs`, `status`, `reset`; `make save`/`make load` упаковывают/загружают все три образа.
**Последствия:** порт публикуется только на `127.0.0.1`; секреты и `.env` не попадают в образ (`.dockerignore`); данные живут в volumes `assistant-data` и `qdrant-data`.

### ADR-011. Переменные `.env`: разделение «нативный запуск» и «Docker»
**Статус:** принято.
**Контекст:** `.env` для нативного запуска содержит `HOST=127.0.0.1`, `OLLAMA_URL=http://127.0.0.1:11434`, `QDRANT_URL=http://127.0.0.1:6333`, что ломает контейнеры.
**Решение:** compose фиксирует внутренние адреса и имена хостов (`qdrant:6333`, `reranker:8001`, `0.0.0.0`) и использует отдельные переопределения `OLLAMA_URL_DOCKER` и `RERANKER_URL_DOCKER`. Остальные параметры (модели, `OCR_MODE`, `APP_PORT`, `RETRIEVE_TOP_K`, `RERANK_TOP_K`, `RERANK_MIN_SCORE`, `RERANK_MAX_LENGTH`, `OMP_NUM_THREADS`) читаются из `.env` как значения по умолчанию.
**Последствия:** копирование `.env.example` в `.env` безопасно и для нативного запуска, и для Docker.

### ADR-012. Windows-машина разработки: MSVC + Docker Desktop по требованию
**Статус:** выполнено и проверено (21.12.2026): после перезагрузки WSL2 заработал, Docker Desktop запущен вручную, настройки автозапуска/автообновлений сохранились (Docker Desktop перечитал `settings-store.json`, Run-ключ не вернул); образы собраны, end-to-end тест пройден (см. раздел 5).
**Контекст:** нужно собирать Rust-код и Docker-образы локально на Windows, не держа Docker постоянно в фоне и без автообновлений.
**Решение:** установлены Visual Studio Build Tools 2022 (workload `VCTools` + Windows SDK 10.0.26100), `cargo check --locked` и `cargo build --release --locked` проходят. Установлен Docker Desktop 4.103 с WSL2-бэкендом (`--backend=wsl-2`), компоненты WSL и `VirtualMachinePlatform` включены через DISM. Автозапуск Docker Desktop отключён (удалён ключ `HKCU\...\Run`, в `settings-store.json` — `AutoStart=false`, `OpenUIOnStartupDisabled=true`, `CheckForUpdates=false`, `AutoDownloadUpdates=false`), служба `com.docker.service` — `Manual`. Запуск — вручную (`scripts/windows/start-docker.cmd` или ярлык Docker Desktop), полная остановка — `scripts/windows/stop-docker.cmd` (Docker Desktop + служба + `wsl --shutdown`). Повторное применение настроек — `scripts/windows/docker-autostart-off.ps1`.
**Последствия:** для первого запуска WSL2 и Docker требуется перезагрузка Windows; после неё Docker работает только когда явно запущен. Образы для коллеги на Apple Silicon собирать `--platform linux/arm64` (на x64 — через эмуляцию) или передать папку проекта и собрать нативно на Mac через `bash start.sh`.

### ADR-013. GPU-ускорение Ollama и отключение «размышлений» Qwen
**Статус:** принято и проверено (21.12.2026).
**Контекст:** на рабочем ноутбуке (Honor DRA-XX, Intel Core Ultra 7 155H + NVIDIA RTX 4060 Laptop 8 ГБ) ответы чата занимали 2–5 минут. Выяснилось: дискретная GPU была **отключена в Windows** (код 22 `CM_PROB_DISABLED`), поэтому Ollama грузила `qwen3.5:4b` и `bge-m3` на 100% CPU; кроме того, Qwen 3.5 — «думающая» модель, и без `think:false` она тратила десятки секунд на скрытые reasoning-токены (150 с против 0,5 с на коротком тесте после отключения).
**Решение:** устройство NVIDIA включено через `Enable-PnpDevice` (админ), после чего Ollama 0.40.21 обнаружила `CUDA0` (compute 8.9, CUDA 13.2, 8 ГиБ VRAM) и грузит обе модели на 100% GPU (`qwen3.5:4b` ~3.1 ГБ + `bge-m3` ~0.7–1.2 ГБ). В запрос `/api/chat` добавлены `"think": false` и `"keep_alive": "15m"`; в `/api/embed` — `"keep_alive": "15m"`. Значение по умолчанию `EMBEDDING_NUM_GPU` изменено с `0` на `-1` (использовать доступный ускоритель; на Mac это Metal, на Windows/Linux — CUDA при наличии).
**Последствия:** на Mac с Metal всё работает так же без изменений; на этом ноутбуке GPU включена постоянно (влияет на энергопотребление). Если Ollama не видит GPU — проверить Диспетчер устройств (устройство не должно быть отключено) и что `nvidia-smi` работает.

### ADR-014. Фоновые задачи с прогрессом и очистка вопроса для поиска
**Статус:** принято и проверено (21.12.2026).
**Контекст:** загрузка/индексация (особенно 352-страничный УК РФ) и ответ чата выполнялись в одном HTTP-запросе без статусов: пользователь видел «Загружаю и индексирую…» или пустоту минутами. Вопросы вида «Привет. Расскажи мне главный принцип Конституции» отправляли приветствие в эмбеддинг и ухудшали поиск.
**Решение:**
- `POST /api/documents` и `POST /api/chat` теперь сразу возвращают `202 {"job_id": ...}`; работа идёт в `tokio::spawn`, прогресс хранится в `AppState.jobs` (`kind`, `state`, `stage`, `stage_label`, `progress`, `processed/total`, `detail`, `elapsed_ms`, `result`, `error`). `GET /api/jobs` и `GET /api/jobs/{id}` отдают статус; завершённые задачи живут час.
- Загрузка: этапы `extracting` (stderr Docling-воркера читается построчно и показывается в `detail`) → `chunking` → `embedding` (батчи по 16, `processed/total` и проценты 30–85%) → `indexing` (Qdrant + SQLite). Чат: `embedding` → `searching` → `reranking` → `generating`.
- `clean_question` удаляет с краёв вопроса приветствия и вежливые обороты («привет», «здравствуйте», «добрый день», «пожалуйста», «подскажи/скажи/расскажи», «мне», «можешь» и т.п.), сохраняя исходные словоформы; вопрос из одного приветствия получает мгновенный ответ без вызова моделей.
- После замеров (см. раздел 4) уменьшены defaults: `RETRIEVE_TOP_K=10` (было 20) и `RERANK_MAX_LENGTH=512` (было 1024) — реранкер на CPU был главным узким местом (~55 с на 20 длинных фрагментов). `EMBEDDING_NUM_GPU=-1` теперь означает «не передавать `num_gpu` в Ollama» (авто/GPU): оказалось, что явный `num_gpu: -1` в `/api/embed` заставляет Ollama держать bge-m3 на CPU; при `>= 0` значение передаётся как раньше.
- `GET /health` дополнительно сообщает `ollama`.
- Интерфейс (`static/index.html`) переработан: карточки загрузок с этапом, прогресс-баром, процентами, `processed/total`, деталями Docling и таймером; карточки документов (тип, страницы, фрагменты, размер, дата, удаление); в чате — статус-карточка с этапами, прогрессом, деталями и секундами, раскрывающиеся источники с релевантностью, подсказки-примеры вопросов, drag&drop и множественный выбор файлов.
**Последствия:** API стал асинхронным (клиенты должны опрашивать `/api/jobs/{id}`); старая загрузка, начатая до обновления, не отслеживается новым UI, но её результат сохраняется в БД/Qdrant как обычно.

### ADR-015. Передача проекта: GitHub-репозиторий + `AGENTS.md` + готовый промт; без Docker Hub
**Статус:** принято (21.12.2026).
**Контекст:** нужно передать проект коллеге на MacBook так, чтобы он «вставил промт в Codex и всё заработало».
**Решение:**
- Исходники — в GitHub-репозиторий (по умолчанию **private**, доступ через collaborator; public — только после согласования). Промт без кода бесполезен, поэтому связка: ссылка на репозиторий + `HANDOFF_PROMPT.md`.
- `AGENTS.md` в корне репозитория — инструкции для coding-агента (Codex читает его автоматически): проверить Docker/Ollama, запустить `bash start.sh` (при медленном HF — `HF_ENDPOINT=https://hf-mirror.com`), проверить `/health` и end-to-end через `/api/jobs`, ограничения (не коммитить `.env`/`data/`/`resources/`, не запускать `reset` без согласия) и типовые проблемы.
- `HANDOFF_PROMPT.md` — готовый текст сообщения коллеге для вставки в Codex (репозиторий или архив).
- **Docker Hub/registry сейчас не используем:** образы приложения и реранкера ~12 ГБ (с моделями), для Mac нужна сборка `linux/arm64` (на x86-хосте её ещё нет), а `bash start.sh` нативно собирает образы на Mac и надёжнее; плюс приватный корпоративный код не стоит публиковать в публичный registry. Позже для широкой раздачи можно добавить GitHub Actions (multi-arch buildx) с публикацией в приватный `ghcr.io`.
**Последствия:** коллеге нужны только Docker Desktop и Ollama; обновления передаются через `git pull`. `resources/` (тестовые документы) и архивы образов исключены из Git через `.gitignore`. Для публикации с этого ПК нужен установленный Git (сейчас `git` не установлен, репозиторий `.git` инициализирован без коммитов).

### ADR-016. Гибридный поиск: dense (BGE-M3) + BM25 (Qdrant full-text index) + RRF
**Статус:** принято и проверено (22.12.2026).
**Контекст:** dense-only поиск плохо ловит точные номера статей/пунктов, артикулы и аббревиатуры. В Qdrant v1.20.4 есть полнотекстовый payload-индекс с BM25-scoring (`scoring: true`), серверным стеммингом Snowball (`russian`) и гибридными запросами (`prefetch` + `fusion: rrf`). Это позволяет добавить лексический канал без нового сервиса, без sparse-векторов и без перезагрузки документов: индекс строится из уже сохранённого payload-поля `content`.
**Решение:**
- `qdrant_ensure_collection` один раз за запуск (флаг `content_index_ready`) создаёт индекс `content`: `{"type":"text","scoring":true,"stemmer":{"type":"snowball","language":"russian"}}`; для существующих 671 точки Qdrant проиндексировал `content` сразу, без повторной загрузки.
- `qdrant_search` при `HYBRID_SEARCH=1` отправляет один запрос `POST /points/query`: `prefetch[0]` — dense-вектор (лимит `RETRIEVE_TOP_K=20`, `score_threshold=0.25`), `prefetch[1]` — текстовый BM25-запрос по `content` (`using: "content"`, лимит 20, `scoring.bm25 = {k: BM25_K=1.2, b: BM25_B=0.75}`), `query: {"fusion":"rrf"}`, `limit: RERANK_CANDIDATES=12`. Порог косинуса применяется только к dense-каналу (BM25-канал возвращает только фрагменты с совпавшими словами). Если гибридный запрос не удался — автоматический фолбэк на dense-only с порогом 0.25.
- `process_chat` передаёт в поиск очищенный вопрос (`clean_question`), этап в UI называется «Гибридный поиск (вектор + BM25)», в детали показывается число кандидатов после RRF. Реранкер и генерация не менялись; в источниках `score` по-прежнему вероятность реранкера.
- Настройки: `HYBRID_SEARCH` (1/0), `RETRIEVE_TOP_K` (20 на канал), `RERANK_CANDIDATES` (12), `BM25_K` (1.2), `BM25_B` (0.75); проброшены в `docker-compose.yml`, `.env.example`, `start.sh`, README.
- Стемминг Snowball выбран вместо лемматизации (pymorphy): он встроен в Qdrant и быстр, для совпадения словоформ в BM25 достаточен; смысловые синонимы закрывает dense-канал + реранкер.
**Последствия:** задержка Qdrant растёт на единицы миллисекунд, новых зависимостей и образов нет; полнотекстовый индекс чуть увеличивает размер коллекции; стеммер грубее лемматизатора (редкие омонимичные основы могут склеиваться); переход на learned sparse (SPLADE/miniCOIL) или ColBERT остаётся возможным развитием.

## 3. Грабли и принятые меры (не повторять)

| Проблема | Причина | Мера |
|---|---|---|
| `cargo check` падал с `linker link.exe not found` на Windows | В Build Tools 2022 были установлены только VC Tools без Windows SDK; `setup.exe` при запуске через PowerShell-массив аргументов получил `--installPath C:\Program` (пробел в пути) и выходил с кодом 87/1 | Передавать `--installPath` строкой с кавычками; доустановить workload `VCTools` с `--includeRecommended` (MSVC + Windows SDK). В качестве альтернативы собирать в Linux-контейнере |
| Установка Windows SDK падала с ошибкой 1304 на `CommunicationBlockingContract.winmd` | В 32-битном реестре `HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots\KitsRoot10` указывал на `...\Windows Kits\10\Assessment and Deployment Kit\` (следствие нестандартной установки ADK), из-за чего путь к файлу получался ровно 260 символов (> MAX_PATH для MSI) | Исправлено значение `KitsRoot10` на `C:\Program Files (x86)\Windows Kits\10\` (бэкап — `kits-roots-backup.reg`), после чего SDK установился; `cargo check --locked` и `cargo build --release --locked` проходят |
| Docker на Windows не работает без WSL2 | По умолчанию компоненты `Microsoft-Windows-Subsystem-Linux` и `VirtualMachinePlatform` отключены | Включить DISM `Microsoft-Windows-Subsystem-Linux` и `VirtualMachinePlatform`, `wsl --update`, `wsl --set-default-version 2` (нужна перезагрузка), затем Docker Desktop 4.103 с `--backend=wsl-2`; пользователь добавлен в `docker-users` |
| Docker Desktop не должен работать и обновляться в фоне | По умолчанию установщик добавляет `HKCU\...\Run\Docker Desktop`, а Docker Desktop проверяет/скачивает обновления и держит службу `com.docker.service` | Удалён Run-ключ, в `%APPDATA%\Docker\settings-store.json` выставлены `AutoStart=false`, `OpenUIOnStartupDisabled=true`, `CheckForUpdates=false`, `AutoDownloadUpdates=false` (+ варианты ключей новых версий), служба `com.docker.service` переведена в `Manual`; скрипты `scripts/windows/docker-autostart-off.ps1`, `start-docker.cmd`, `stop-docker.cmd` |
| Контейнер не видит Ollama на Mac | Ollama слушает только `127.0.0.1` | `host.docker.internal` в Docker Desktop обычно работает; если нет — `launchctl setenv OLLAMA_HOST 0.0.0.0:11434` и перезапуск Ollama |
| `.env` с `OLLAMA_URL=127.0.0.1` ломает контейнер | Внутри контейнера `127.0.0.1` — это сам контейнер | Отдельные `*_DOCKER`-переменные и жёстко заданные адреса в `docker-compose.yml` (ADR-011) |
| Старые документы пропали после перехода на Qdrant | Старая таблица `chunks` хранила эмбеддинги в SQLite; новая схема без колонки `embedding` | `init_db` пересоздаёт таблицу `chunks`, документы нужно загрузить заново |
| Ошибка Qdrant о несовпадении размерности | Коллекция создана под другую `EMBEDDING_DIMENSION` / модель эмбеддингов | `bash start.sh reset` или удалить коллекцию и переиндексировать |
| `docling>=2.0,<3.0` не тянет VLM-зависимости | В Docling 2.15x VLM-движок вынесен в extra `vlm`; Granite-Docling V2 500M требует `transformers>=5.23` | В требованиях: `docling[vlm]>=2.159,<2.160`, `transformers>=5.23,<6` |
| PyTorch из PyPI на x86 тянет CUDA | Колёса PyPI для x86 включают CUDA-зависимости | Для реранкера — `--index-url https://download.pytorch.org/whl/cpu` |
| `docling-tools models download` без аргументов качает лишние модели | Скачивается предопределённый набор (включая code/formula/picture classifier) | Явный список: `layout tableformer rapidocr granite_docling_v2_500m` |
| Сборка образа падала на предзагрузке моделей: `ModuleNotFoundError: No module named 'easyocr'` | В Docling 2.159 EasyOCR вынесен в отдельный extra (`docling[easyocr]`) и не входит в `docling[vlm]`; штатный OCR по умолчанию — RapidOCR | EasyOCR убран из списка предзагрузки и из требований; используется RapidOCR |
| Предзагрузка RapidOCR падала с `ReadTimeout` к `cdn-lfs-cn-1.modelscope.cn` | Штатный `docling-tools models download` качает RapidOCR-модели с Modelscope с таймаутом чтения 5 с; на медленном канале не укладывается; также в `docling[vlm]` не входит `onnxruntime` (бэкенд RapidOCR по умолчанию) | Отдельный `python/prefetch_models.py`: увеличенные таймауты `requests`, ретраи, явный формат `onnxruntime:ch`, только нужные модели (layout, tableformer, rapidocr, granite_docling_v2_500m); `python/requirements-ocr.txt` с `onnxruntime>=1.24.1,<2` (отдельный слой Docker, чтобы не инвалидировать кэш pip) |
| Загрузка моделей с Hugging Face идёт очень медленно (160–540 КБ/с) | Маршрут до huggingface.co с этой сети медленный | Build-arg `HF_ENDPOINT` (по умолчанию `https://huggingface.co`), для сборки можно задать зеркало `https://hf-mirror.com` (быстрее в ~3–10 раз); передаётся в оба образа через `docker-compose.yml` / `.env` / переменную окружения |
| Ollama грузит модели на 100% CPU, хотя RTX 4060 есть | Дискретная GPU была отключена в Windows (код 22 `CM_PROB_DISABLED`); `nvidia-smi` без прав администратора не помогает диагностике | Включить устройство (`Enable-PnpDevice` от админа), перезапустить Ollama, убедиться по логу `library=CUDA` и `ollama ps` → `100% GPU`; `EMBEDDING_NUM_GPU` по умолчанию `-1` |
| Ответ чата 2–5 минут при коротком вопросе | Qwen 3.5 — thinking-модель: без `think:false` генерирует скрытые reasoning-токены; в `/api/chat` Ollama не передавался `think:false` | В запрос `/api/chat` добавлено `"think": false` (и `"keep_alive": "15m"`); на тесте время короткого ответа упало со 150 с до 0,5 с |
| Загрузка и чат «висят» без статусов | Всё выполнялось синхронно в одном HTTP-запросе, UI показывал одну строку | Фоновые задачи `/api/jobs` с этапами, процентами, `processed/total`, деталями и таймером (ADR-014) |
| Приветствие в вопросе портит эмбеддинг | «Привет. Расскажи мне…» целиком уходило в BGE-M3 и реранкер | `clean_question` срезает приветствия/вежливые обороты по краям; вопрос-приветствие получает мгновенный ответ |
| `/health` реранкера «мигает» во время долгого запроса | Однопоточный `HTTPServer` блокировался на инференсе | `ThreadingHTTPServer` + `threading.Lock` вокруг инференса |
| Образ с x86 не подходит для Mac | PyTorch/модели под другую архитектуру, эмуляция медленная | Собирать/сохранять `linux/arm64` (`docker buildx build --platform linux/arm64`); проще — передать папку и собрать нативно на Mac |
| Секреты и данные попадают в образ | Контекст сборки включает `.env`, `data/`, `target/` | `.dockerignore` |
| Python-воркер и реранкер — разные окружения | Реранкеру не нужен Docling, а приложению — transformers для VLM (он есть) | Отдельный `Dockerfile.reranker` и `python/requirements-reranker.txt` |

## 4. Фактическая проверка (Windows 11, Docker Desktop 4.103, 21.12.2026)

- `cargo check --locked`, `cargo build --release --locked` — успешно; smoke-тест бинарника: `/health`, `/api/documents`, `/` отвечают.
- `docker compose build` (linux/amd64) — успешно: `local-docs-assistant:latest` (6.86 ГБ), `local-docs-assistant-reranker:latest` (5.52 ГБ); образ Qdrant `qdrant/qdrant:v1.20.4` (297 МБ).
- Сборка с `HF_ENDPOINT=https://hf-mirror.com` (скорость загрузки моделей ~8–12 МБ/с против 160–540 КБ/с с huggingface.co); без зеркала сборка затягивается на часы.
- `docker compose up -d`: `app` — healthy, `/health` → `{"qdrant":true,"reranker":true,"status":"ok"}`.
- Загрузка `contract.txt` (3 абзаца, текстовый документ): 19 с, 1 чанк; вопрос «Какой срок оплаты установлен в договоре с поставщиком?» → верный ответ с `[S1]`, источник `contract.txt` стр. 1, скор реранкера 0.9856; время ответа 135 с (Qwen 3.5 4B на CPU ноутбука).
- Загрузка `scan.png` (сгенерированный «скан» с русским текстом): 104 с, 1 чанк; сработал Granite-Docling V2 500M (`OCR_MODE=auto`, изображение → VLM-пайплайн); вопрос «Сколько лет хранятся бухгалтерские документы?» → верный ответ с `[S1]`, источник `scan.png` стр. 1, скор реранкера 0.9990; время ответа 49 с.
- Удаление `scan.png`: `DELETE /api/documents/{id}` → 200 `{"deleted":true}`; документ исчез из SQLite, в Qdrant осталась 1 точка (`points_count: 1`, коллекция `chunks`, 1024, Cosine, payload-индекс `document_id` создан).
- Примечание: при сборке без зеркала на этом канале вылезли две проблемы, уже исправленные в Dockerfile/requirements: отсутствие `onnxruntime` для RapidOCR и 5-секундный таймаут загрузки моделей RapidOCR с Modelscope (решается `python/prefetch_models.py` с ретраями). На Mac с быстрым доступом к huggingface.co зеркало не нужно.
- После включения GPU (RTX 4060 Laptop, CUDA 13.2) и доработок чата (21.12.2026): «Привет» → мгновенный ответ за 0,06 с без вызова моделей; вопрос «Привет. Расскажи мне главный принцип Конституции Российской Федерации.» — очищен до «главный принцип Конституции Российской Федерации.», эмбеддинг+поиск 0,2 с. До оптимизации реранжер на CPU занимал 55–61 с (20×1024), холодная генерация 82 с, «тёплый» ответ — 58 с; после `RETRIEVE_TOP_K=10`, `RERANK_MAX_LENGTH=512` и исправления GPU-режима эмбеддингов (без явного `num_gpu` в `/api/embed` Ollama держит bge-m3 и qwen3.5:4b на 100% GPU): «тёплый» ответ ~22–26 с (эмбеддинг+поиск ~0,2 с, реранжер ~20 с, генерация 0,8–4,5 с), первый после старта — ~34 с (загрузка bge-m3 в VRAM ~7 с).
- Большие PDF: Docling в контейнере идёт на CPU (CPU-колёса PyTorch, 4 ядра, ~400% CPU) — УК РФ (352 стр.) обрабатывается ~12–15 минут, затем эмбеддинги на GPU ~1 минута. Чтобы не было «застывших 6%», в `python/worker.py` передан `progress_callback` Docling (`page_completed` → строки `[worker] Страницы: X/Y (Z%)`), а Rust парсит их в прогресс 6→28% этапа `extracting`; `elapsed_ms` завершённых задач теперь фиксируется (`finished_ms`).
- Гибридный поиск (22.12.2026): Qdrant создал индекс `content` (text, `scoring: bm25`, stemmer `snowball/russian`) на всех 671 существующих точках без перезагрузки документов. Вопрос «Какое наказание предусмотрено статьей 105 Уголовного кодекса Российской Федерации?»: этап «Гибридный поиск (вектор + BM25)» — dense-топ-20 + BM25-топ-20 → RRF → 12 кандидатов, реранжер оставил 3 фрагмента (лучший скор 0.874, стр. 70 УК РФ), «тёплый» ответ 31,5 с (из них ~27 с — реранкер на CPU, генерация 4,4 с, эмбеддинг+поиск ~0,2 с); ошибок/фолбэков в логах нет. «Привет» — 0,06 с.
- Асинхронная загрузка проверена: `POST /api/documents` → 202 + `job_id`; txt на 18 фрагментов — этапы `extracting` 6% → `embedding` 30% (0/18 → 16/18) → `done` за 9–11 с, детали Docling больше не показывают строки DeprecationWarning; `scan.png` через Granite-Docling (`ImageFormatOption` вместо устаревшего `PdfFormatOption` для изображений) — 112 с (≈90 с генерация VLM на CPU + 1 с эмбеддинг на GPU), вопрос по скану — 21,8 с, верный ответ «5 лет [S1]». Тестовые документы после проверки удалены, в базе осталась только Конституция (41 фрагмент).

## 5. Открытые вопросы и следующие шаги

- **Гибридный поиск**: реализован (ADR-016) — dense BGE-M3 + BM25 по full-text индексу Qdrant + слияние RRF. Дальнейшее развитие: learned sparse (SPLADE/miniCOIL) или ColBERT-реранкер (late interaction) вторым этапом.
- **История чатов** и PostgreSQL/React/роли — при переходе к полноценной системе (раздел 3 архитектуры).
- **Режим вердикта «соответствует / не соответствует»**: отдельного структурированного режима проверки по чек-листу пока нет.
- **MLX-OCR нативно на Mac** (без Docker) и замер скорости Granite-Docling на CPU против MLX.
- **Автотесты и CI** для Rust/Python и сборки образов под `linux/arm64` и `linux/amd64`.
- **Проверка на реальных сканах** и подбор `OCR_AUTO_MIN_CHARS_PER_PAGE` / `RERANK_MIN_SCORE` по результатам.
