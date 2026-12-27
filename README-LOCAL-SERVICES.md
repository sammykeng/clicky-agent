# Clicky — local services (STT / TTS / worker)

## Cấu trúc

| Service | Port | Vai trò | LaunchAgent |
|---|---|---|---|
| STT | 8788 | Whisper large-v3-turbo (MLX) — nhận dạng giọng nói tiếng Việt, local, miễn phí | `com.clicky.stt` |
| TTS | 8789 | Piper — text-to-speech, RTF ~0.04 (nhanh hơn realtime ~25x) | `com.clicky.tts` |
| Worker | 8787 | API trung gian — app gọi `/stt`, `/tts` tại đây | `com.clicky.worker` |

App Clicky (`leanring-buddy`) đọc `VoiceTranscriptionProvider = whisper` trong
Info.plist → PTT (giữ phím nói) gửi WAV tới worker `/stt` → whisper server.

## Bật / Tắt / Kiểm tra

```bash
~/Documents/clicky-agent/clicky-services.sh start     # bật cả 3 (tự chạy khi login)
~/Documents/clicky-agent/clicky-services.sh stop      # tắt cả 3
~/Documents/clicky-agent/clicky-services.sh restart   # khởi động lại
~/Documents/clicky-agent/clicky-services.sh status    # kiểm tra còn sống không
```

Tự động khởi động khi mở máy: đã cấu hình qua LaunchAgents
(`~/Library/LaunchAgents/com.clicky.*.plist`, RunAtLoad + KeepAlive — service
crash sẽ được launchd tự bật lại). Không cần làm gì thêm.

## Log

```
~/Documents/clicky-agent/logs/stt.out.log    ~/Documents/clicky-agent/logs/stt.err.log
~/Documents/clicky-agent/logs/tts.out.log    ~/Documents/clicky-agent/logs/tts.err.log
~/Documents/clicky-agent/logs/worker.out.log ~/Documents/clicky-agent/logs/worker.err.log
```

## Test nhanh bằng tay

```bash
# STT: gửi file WAV, nhận text tiếng Việt
curl -s -X POST http://127.0.0.1:8787/stt -H "content-type: audio/wav" --data-binary @/tmp/vi_4s.wav

# TTS: gửi text, nhận WAV
curl -s -X POST http://127.0.0.1:8787/tts -H "content-type: application/json" \
  -d '{"text":"xin chào"}' -o /tmp/out.wav
```

## Thay đổi provider STT

`~/Documents/clicky-agent/leanring-buddy/Info.plist`:
- `whisper` — local Whisper (mặc định, miễn phí, không cần API key)
- `assemblyai` — AssemblyAI (cần key trong worker/.dev.vars)
- `openai` — OpenAI (cần key)
- `apple` — nhận dạng có sẵn của macOS

## Model STT

Whisper model `mlx-community/whisper-large-v3-turbo` (~1.5GB) tự tải lần đầu
khi chạy server, cache ở `~/.cache/huggingface`. Lần đầu có thể chậm; các lần
sau model resident trong RAM nên ~1.7s cho clip 4s.
