# Third-Party Open-Source Notices

This project incorporates or integrates with the following open-source projects (documented here for project attribution rather than inside the application UI):

## Speech Recognition (Voice Input)
- **sherpa-onnx** (`k2-fsa/sherpa-onnx`)
  - URL: https://github.com/k2-fsa/sherpa-onnx
  - License: Apache-2.0 License
  - Purpose: Ultra-low-latency local ONNX runtime used for real-time live streaming preview while speaking.
- **SenseVoice** (`FunAudioLLM/SenseVoice`, `SenseVoiceSmall` INT8)
  - URL: https://github.com/FunAudioLLM/SenseVoice
  - License: MIT License (source code) / FunASR Model License Agreement (pretrained model weights; downloaded locally by the user on demand and not redistributed in this repository)
  - Purpose: Multilingual (Chinese, English, Japanese, Korean, Cantonese) real-time speech recognition model for live streaming input preview.
- **faster-whisper** (`SYSTRAN/faster-whisper`)
  - URL: https://github.com/SYSTRAN/faster-whisper
  - License: MIT License
  - Purpose: High-accuracy final-pass multilingual speech recognition (Chinese, English, Japanese, and ZH/EN/JA code-switching) using CTranslate2 with Whisper `initial_prompt` conversation-context biasing.
- **OpenAI Whisper** (`openai/whisper`)
  - URL: https://github.com/openai/whisper
  - License: MIT License
  - Purpose: Pretrained multilingual acoustic/ASR model weights (`small`) used by `faster-whisper`.
- **CTranslate2** (`OpenNMT/CTranslate2`)
  - URL: https://github.com/OpenNMT/CTranslate2
  - License: MIT License
  - Purpose: Fast INT8/FP16 Transformer inference engine powering `faster-whisper`.
- **pypinyin** (`mozillazg/python-pinyin`)
  - URL: https://github.com/mozillazg/python-pinyin
  - License: MIT License
  - Purpose: Chinese Pinyin phonetic similarity matching for dynamic conversation-context homophone correction.

## Core Runtime & UI Frameworks
- **Rust / Tokio / Axum / Rusqlite** (MIT / Apache-2.0): Local multi-agent Rust Hub, WebSocket gateway, and SQLite reader.
- **miniz_oxide / adler2** (MIT / Apache-2.0) provide zlib compression for the initial encrypted session list.
- **Flutter / mobile_scanner / flutter_markdown_plus / web_socket_channel** (BSD-3-Clause / MIT): Cross-platform mobile client, QR scanning, and Markdown rendering.
- **OpenAI Codex CLI (`codex app-server`)**: Official local JSON-RPC protocol for Codex Desktop thread/project synchronization.
