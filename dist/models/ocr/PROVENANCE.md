# OSCAR `sensorhub-process-ocr` Optional Tier-0 Model Bundle (`v3-WP`) — Commercial Provenance & License Notice

## 1. Commercial Vendor Redistribution Summary
All models and vocabularies in this bundle are **100% compatible with commercial modification, bundling, and resale** alongside OSCAR (`MPL-2.0`):

| File | Architecture / Role | Upstream Base & License | Training Data Provenance |
| :--- | :--- | :--- | :--- |
| `det.onnx`, `rec.onnx`, `dict.txt` | PP-OCRv3 DBNet + SVTR-LCNet CTC | PaddleOCR (`Apache-2.0`) | Unmodified upstream Apache-2.0 release |
| `stencil_det_fp32.onnx` | Stride-4 Oriented Stencil & Plate ROI Detector (`640x384`, native `4:3` + `16:9` letterbox) | Mindee `docTR` `db_mobilenet_v3_large` (`Apache-2.0`, zero ImageNet weights) | **21 ORNL-authorized operational cargo RPM lanes** (`1981` real positive portal frames / `2073` multi-orientation boxes + `929` real portal hard negatives across daytime color, monochrome Night-IR, 180-deg inverted roofs, dual 20-ft containers, and oblique side cameras; cross-validated on a strict 15-train / 5-unseen-lane split before final all-lane export) + **146 verified CC0 / US-Gov Public-Domain** outdoor photographs (`1` real CC0 container + `141` clean backgrounds) + procedural TrueType 3D corrugated steel & plate renders |
| `parseq_rec_int8.onnx`, `parseq_vocab.txt` | INT8 2D-Attention Scene-Text Recognizer (`32x128`, `QUInt8` dynamic quantized) | Mindee `docTR` `parseq` (`Apache-2.0`) | Fine-tuned on **`2073` optically/cross-camera verified real ORNL cargo RPM stencil crops** (21 lanes: upright, 180-deg deskewed, vertical, weathered steel, Night-IR) + procedural TrueType 3D container & license-plate renders |

## 2. Explicit Clean-Room Attestations
- **Zero YouTube / Web-Scraped Video Frames:** No YouTube videos, frames, or crops were accessed or loaded during training (used strictly as a held-out offline generalization benchmark).
- **Zero Raw Operational Footage Distributed:** Only derived neural network weights (`.onnx`) and vocabularies are packaged; zero raw ORNL portal frames or video clips are committed to any public repository.
- **Zero Non-Commercial Dataset Weights:** Zero ImageNet-1K (`torchvision`) checkpoints were used; the detector backbone is initialized strictly from `mindee/doctr` (`Apache-2.0`).
- **Zero Copyleft / AGPL Dependencies:** Zero `ultralytics` (`AGPL-3.0`) code or weights were used anywhere in training, export, or inference.
