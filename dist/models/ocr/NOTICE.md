# OCR Model Provenance

These files are consumed by the `sensorhub-process-ocr` module (`OnnxOcrEngine`).
All are licensed **Apache-2.0** (see LICENSE in this directory). No AGPL or other
copyleft model artifacts may be added here.

| file | upstream | source / provenance | sha256 |
|---|---|---|---|
| `det.onnx` | PaddleOCR `en_PP-OCRv3_det_infer` (DBNet text detection), ONNX conversion distributed by RapidOCR (RapidAI) | https://huggingface.co/SWHL/RapidOCR/resolve/main/PP-OCRv4/en_PP-OCRv3_det_infer.onnx | `f139598bc2af4e4b6fe98dec11574e30edfdd91fc94ac1425c18ace3bd5a866b` |
| `rec.onnx` | PaddleOCR `en_PP-OCRv3_rec_infer` (SVTR-LCNet CTC recognition, input height 48), ONNX conversion distributed by RapidOCR (RapidAI) | https://huggingface.co/SWHL/RapidOCR/resolve/main/PP-OCRv3/en_PP-OCRv3_rec_infer.onnx | `ef7abd8bd3629ae57ea2c28b425c1bd258a871b93fd2fe7c433946ade9b5d9ea` |
| `dict.txt` | PaddleOCR `en_dict.txt` recognition charset (95 entries; CTC blank is class 0, space is the class after the last dict entry) | https://raw.githubusercontent.com/PaddlePaddle/PaddleOCR/main/ppocr/utils/en_dict.txt | `5662df9d2d03f0e8ca0d3b0649d6acbab904b6a14b3d3521463c71c37c668ce3` |
| `stencil_det_fp32.onnx` | Mindee `docTR` `db_mobilenet_v3_large` (`Apache-2.0`) stride-4 oriented stencil & plate ROI detector (`640x384`, native `4:3` + `16:9` letterbox) | Clean-room `v3-WP` (21 ORNL-authorized operational cargo RPM lanes + verified `CC0` / US-Gov Public-Domain + procedural TrueType 3D training; [PROVENANCE.md](PROVENANCE.md)) | `60ef654a238d7476dba7843dd8b2f8ea1c127e1f2833b832f3188a09e10850dc` |
| `parseq_rec_int8.onnx` | Mindee `docTR` `parseq` (`Apache-2.0`) INT8 2D-attention scene-text recognizer (`32x128`, `QUInt8` dynamic quantized) | Clean-room `v3-WP` (2,073 optically/cross-camera verified operational cargo RPM stencil crops + procedural TrueType 3D container & plate training; [PROVENANCE.md](PROVENANCE.md)) | `ac1bf05fa4af5bc0fbfd82239f8330e1102d20f6a38143d926ecd34bbeb593b5` |
| `parseq_vocab.txt` | PARSeq character vocabulary | [PROVENANCE.md](PROVENANCE.md) | `2ba2a5f8c8937aa0e3a3cecaf6095879b7dbe4b345b4f3146d5f6e637f2a9437` |

Updated 2026-11-30.

- PaddleOCR: https://github.com/PaddlePaddle/PaddleOCR (Apache-2.0)
- RapidOCR ONNX conversions: https://github.com/RapidAI/RapidOCR (Apache-2.0)

To swap models (e.g. a fine-tuned container/plate recognizer), replace the files,
keep the same names, update this table, and re-run the `OnnxOcrEngineTest` golden
tests. The engine reads the recognition input height from the model, so 32-px
(v2) and 48-px (v3/v4) rec models both work.
