# syntax=docker/dockerfile:1

# ---------- Stage 1: build the Rust backend ----------
FROM rust:1-bookworm AS builder

WORKDIR /build

# Cache dependency compilation separately from application sources.
COPY Cargo.toml Cargo.lock ./
RUN mkdir -p src \
    && echo 'fn main() {}' > src/main.rs \
    && cargo build --release --locked \
    && rm -rf src

COPY src ./src
COPY static ./static
RUN touch src/main.rs && cargo build --release --locked

# ---------- Stage 2: runtime with Python + Docling ----------
FROM python:3.12-slim-bookworm AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH=/opt/venv/bin:$PATH \
    HOME=/home/app \
    HF_HOME=/opt/hf-cache \
    HF_HUB_DISABLE_TELEMETRY=1 \
    DOCLING_CACHE_DIR=/opt/docling \
    DOCLING_ARTIFACTS_PATH=/opt/docling/models \
    OMP_NUM_THREADS=4

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        libgl1 \
        libglib2.0-0 \
        libgomp1 \
    && rm -rf /var/lib/apt/lists/*

# Docling runs inside a dedicated virtualenv. Install CPU-only PyTorch from the
# official index first: the default PyPI wheels on x86_64 pull multi-GB CUDA
# libraries that are useless in this container (works on linux/amd64 and arm64).
RUN python -m venv /opt/venv
COPY python/requirements.txt /tmp/requirements.txt
RUN pip install --upgrade pip \
    && pip install --index-url https://download.pytorch.org/whl/cpu torch torchvision \
    && pip install -r /tmp/requirements.txt

# RapidOCR (the default OCR engine inside Docling's standard pipeline) runs on
# the onnxruntime backend, which is a separate Docling extra.
COPY python/requirements-ocr.txt /tmp/requirements-ocr.txt
RUN pip install -r /tmp/requirements-ocr.txt

# Create the unprivileged app user before downloading models, so every
# downloaded file is owned by the user that runs the container. This keeps
# Docker layers single-copy (no chown copy-up of multi-hundred-MB weights).
RUN useradd --create-home --uid 10001 --shell /usr/sbin/nologin app \
    && mkdir -p /opt/docling/models /opt/hf-cache /data /app/python \
    && chown -R app:app /opt/docling /opt/hf-cache /home/app /data

COPY python/prefetch_models.py /usr/local/bin/prefetch_models.py

USER app

# Optional Hugging Face mirror for the build (e.g. https://hf-mirror.com);
# models are still verified by the models themselves and by RapidOCR hashes.
ARG HF_ENDPOINT=https://huggingface.co

# Pre-download Docling layout/tableformer/OCR models (RapidOCR) and the
# Granite-Docling V2 500M VLM (used for scans and images) so the first upload
# works without downloading anything from the internet.
RUN HF_ENDPOINT=${HF_ENDPOINT} python /usr/local/bin/prefetch_models.py

# ---------- Application ----------
WORKDIR /app

COPY --from=builder /build/target/release/local-docs-assistant /usr/local/bin/local-docs-assistant
COPY python/worker.py /app/python/worker.py

ENV HOST=0.0.0.0 \
    PORT=8080 \
    DATABASE_PATH=/data/assistant.sqlite3 \
    DOCUMENTS_PATH=/data/documents \
    PYTHON_EXECUTABLE=/opt/venv/bin/python \
    PYTHON_WORKER=/app/python/worker.py \
    OLLAMA_URL=http://host.docker.internal:11434 \
    EMBEDDING_MODEL=bge-m3 \
    EMBEDDING_NUM_GPU=0 \
    LLM_MODEL=qwen3.5:4b \
    MAX_UPLOAD_MB=100 \
    OCR_MODE=auto

EXPOSE 8080
VOLUME ["/data"]

HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
    CMD curl -fsS http://127.0.0.1:8080/health || exit 1

ENTRYPOINT ["local-docs-assistant"]
