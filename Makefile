QDRANT_IMAGE ?= qdrant/qdrant:v1.20.4
IMAGES ?= local-docs-assistant:latest local-docs-assistant-reranker:latest $(QDRANT_IMAGE)
TAR ?= local-docs-assistant-docker.tar.gz

.PHONY: up down logs status build reset save load

up:
	bash start.sh

down:
	docker compose down

logs:
	docker compose logs -f app

status:
	docker compose ps

build:
	docker compose build --no-cache

reset:
	docker compose down -v

# Export the locally built images to a tar.gz for handing over to another Mac
# with the same CPU architecture (arm64 -> Apple Silicon).
save:
	docker save $(IMAGES) | gzip > $(TAR)
	@echo "Saved $(IMAGES) to $(TAR)"

# Import images on the target machine, then run: bash start.sh
load:
	gzip -dc $(TAR) | docker load
