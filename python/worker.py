#!/usr/bin/env python3
"""Convert one document to page-aware text JSON for the Rust app.

OCR modes (environment variable OCR_MODE):
  auto     (default) text PDFs go through the standard Docling pipeline without OCR;
           images and scanned PDFs with too little text fall back to Granite-Docling V2 500M.
  granite  always use Granite-Docling V2 500M for PDF and image inputs.
  standard legacy behavior: Docling standard pipeline with its built-in OCR.
"""

import gc
import json
import os
import sys
import traceback
from contextlib import redirect_stdout
from pathlib import Path

from docling.datamodel.base_models import InputFormat
from docling.datamodel.pipeline_options import (
    PdfPipelineOptions,
    VlmConvertOptions,
    VlmPipelineOptions,
)
from docling.document_converter import DocumentConverter, ImageFormatOption, PdfFormatOption

VLM_PRESET = "granite_docling_v2_500m"
IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".tif", ".tiff", ".bmp", ".webp"}


def log(message: str) -> None:
    print(f"[worker] {message}", file=sys.stderr, flush=True)


def make_progress_callback():
    """Reports per-page progress and pipeline phases to stderr for the Rust app."""
    last_key = {"value": None}
    phase_labels = {
        "initialize": "загрузка моделей",
        "build": "конвертация страниц",
        "assemble": "сборка документа",
        "enrich": "обогащение структуры",
    }

    def callback(event) -> None:
        try:
            kind = getattr(event, "kind", None)
            kind_value = getattr(kind, "value", str(kind))
            if kind_value == "page_completed":
                total = int(getattr(event, "total_pages", 0) or 0)
                done = int(getattr(event, "completed_pages", 0) or 0)
                if total > 0:
                    key = (done, total)
                    if key != last_key["value"]:
                        last_key["value"] = key
                        pct = int(round(100 * done / total))
                        log(f"Страницы: {done}/{total} ({pct}%)")
            elif kind_value == "phase_started":
                phase = getattr(event, "phase", None)
                phase_value = getattr(phase, "value", str(phase))
                label = phase_labels.get(phase_value)
                if label:
                    log(f"Этап Docling: {label}")
        except Exception:
            pass

    return callback


def standard_converter(*, ocr: bool) -> DocumentConverter:
    def options(option_cls):
        return option_cls(pipeline_options=PdfPipelineOptions(do_ocr=ocr))

    return DocumentConverter(
        format_options={
            InputFormat.PDF: options(PdfFormatOption),
            InputFormat.IMAGE: options(ImageFormatOption),
        }
    )


def vlm_format_options() -> dict:
    from docling.pipeline.vlm_pipeline import VlmPipeline

    def options(option_cls):
        return option_cls(
            pipeline_cls=VlmPipeline,
            pipeline_options=VlmPipelineOptions(
                vlm_options=VlmConvertOptions.from_preset(VLM_PRESET)
            ),
        )

    # Separate option objects so the VLM preset is never shared between
    # different input formats.
    return {
        InputFormat.PDF: options(PdfFormatOption),
        InputFormat.IMAGE: options(ImageFormatOption),
    }


def pages_from_result(result) -> list[dict]:
    pages: dict[int, list[str]] = {}
    for item, _level in result.document.iterate_items():
        text = getattr(item, "text", None)
        if not text and callable(getattr(item, "export_to_markdown", None)):
            try:
                text = item.export_to_markdown(doc=result.document)
            except Exception:
                text = None
        if not text or not text.strip():
            continue
        provenance = getattr(item, "prov", None) or []
        raw_page = getattr(provenance[0], "page_no", 1) if provenance else 1
        page = int(raw_page or 1)
        pages.setdefault(page, []).append(text.strip())
    return [{"page": p, "text": "\n".join(parts)} for p, parts in sorted(pages.items())]


def total_chars(pages: list[dict]) -> int:
    return sum(len(page["text"].strip()) for page in pages)


def convert_standard(path: Path, *, ocr: bool) -> tuple[list[dict], int]:
    with redirect_stdout(sys.stderr):
        result = standard_converter(ocr=ocr).convert(
            path, progress_callback=make_progress_callback()
        )
    page_count = len(getattr(result, "pages", None) or [])
    return pages_from_result(result), page_count


def convert_granite(path: Path) -> list[dict]:
    with redirect_stdout(sys.stderr):
        converter = DocumentConverter(format_options=vlm_format_options())
        result = converter.convert(path, progress_callback=make_progress_callback())
    return pages_from_result(result)


def convert_auto(path: Path, *, is_image: bool) -> list[dict]:
    if is_image:
        log("image input: using Granite-Docling V2 500M")
        return convert_granite(path)

    standard_pages, page_count = convert_standard(path, ocr=False)
    pages = max(page_count, len(standard_pages), 1)
    avg_chars = total_chars(standard_pages) / pages
    threshold = float(os.environ.get("OCR_AUTO_MIN_CHARS_PER_PAGE", "80"))
    if avg_chars >= threshold:
        log(f"text layer detected ({avg_chars:.0f} chars/page): standard pipeline")
        return standard_pages

    log(
        f"little text in the PDF text layer ({avg_chars:.0f} chars/page): "
        "trying Granite-Docling V2 500M"
    )
    del standard_pages
    gc.collect()
    try:
        granite_pages = convert_granite(path)
    except Exception:
        log("Granite-Docling failed; falling back to the standard pipeline with OCR")
        traceback.print_exc(file=sys.stderr)
        return convert_standard(path, ocr=True)[0]
    if total_chars(granite_pages) == 0:
        log("Granite-Docling returned no text; falling back to the standard pipeline with OCR")
        return convert_standard(path, ocr=True)[0]
    log(f"Granite-Docling extracted {total_chars(granite_pages)} chars")
    return granite_pages


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: worker.py FILE", file=sys.stderr)
        return 2

    path = Path(sys.argv[1])
    mode = os.environ.get("OCR_MODE", "auto").strip().lower()
    is_image = path.suffix.lower() in IMAGE_EXTENSIONS
    try:
        if path.suffix.lower() == ".pdf" or is_image:
            if mode == "granite":
                log("OCR_MODE=granite: using Granite-Docling V2 500M")
                pages = convert_granite(path)
            elif mode == "standard":
                pages = convert_standard(path, ocr=True)[0]
            else:
                if mode != "auto":
                    log(f"unknown OCR_MODE={mode!r}, using 'auto'")
                pages = convert_auto(path, is_image=is_image)
        else:
            pages = convert_standard(path, ocr=True)[0]
    except Exception as exc:
        traceback.print_exc(file=sys.stderr)
        print(f"Conversion failed: {exc}", file=sys.stderr)
        return 1

    print(json.dumps({"pages": pages}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
