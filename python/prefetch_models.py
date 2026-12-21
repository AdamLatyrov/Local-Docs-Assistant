#!/usr/bin/env python3
"""Pre-download Docling models used by the app into DOCLING_ARTIFACTS_PATH.

Downloads:
  - layout + tableformer (standard PDF pipeline)
  - RapidOCR (onnxruntime backend, default OCR engine) for the standard fallback
  - Granite-Docling V2 500M (VLM pipeline for scans and images)

Docling's own RapidOCR downloader uses a 5-second read timeout, which is too
short for the Modelscope CDN on slow links, so requests timeouts are raised and
every attempt is retried from the start (already downloaded files are skipped).
"""

import os
import sys
import time
from pathlib import Path

import requests

_original_get = requests.get


def _get_with_timeout(*args, **kwargs):
    kwargs.setdefault("timeout", (30, 180))
    return _original_get(*args, **kwargs)


requests.get = _get_with_timeout

from docling.utils.model_downloader import download_models  # noqa: E402


def main() -> int:
    default_dir = Path.home() / ".cache" / "docling" / "models"
    output_dir = Path(os.environ.get("DOCLING_ARTIFACTS_PATH") or default_dir)
    output_dir.mkdir(parents=True, exist_ok=True)
    attempts = max(1, int(os.environ.get("PREFETCH_ATTEMPTS", "5")))

    print(f"[prefetch] downloading Docling models into {output_dir}", file=sys.stderr, flush=True)
    for attempt in range(1, attempts + 1):
        try:
            download_models(
                output_dir=output_dir,
                with_layout=True,
                with_tableformer=True,
                with_form_field_classifier=False,
                with_code_formula=False,
                with_picture_classifier=False,
                with_rapidocr=True,
                rapidocr_models=["onnxruntime:ch"],
                with_easyocr=False,
                with_granite_docling_v2_500m=True,
                progress=True,
            )
            break
        except Exception as exc:  # retry the whole idempotent download
            print(
                f"[prefetch] attempt {attempt}/{attempts} failed: {exc}",
                file=sys.stderr,
                flush=True,
            )
            if attempt == attempts:
                raise
            time.sleep(5 * attempt)
    print(f"[prefetch] models are ready in {output_dir}", file=sys.stderr, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
