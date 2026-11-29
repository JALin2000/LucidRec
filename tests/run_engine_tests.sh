#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/localverbatim-engine-tests.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/runtime/bin" "$scratch/engine" "$scratch/models/Qwen3-ASR-1.7B-bf16"
mkdir -p "$scratch/models/Qwen3-ASR-1.7B-8bit"
ln -s "${LOCALVERBATIM_TEST_PYTHON:-$project/runtime/bin/python}" "$scratch/runtime/bin/python"
echo '{}' > "$scratch/models/Qwen3-ASR-1.7B-bf16/config.json"
touch "$scratch/models/Qwen3-ASR-1.7B-bf16/model.safetensors"
cp "$scratch/models/Qwen3-ASR-1.7B-bf16/config.json" "$scratch/models/Qwen3-ASR-1.7B-8bit/config.json"
touch "$scratch/models/Qwen3-ASR-1.7B-8bit/model.safetensors"
cat > "$scratch/engine/worker.py" <<'PY'
import json, os, signal, sys, time

fixture = os.environ["LOCALVERBATIM_TEST_WORKER"]
if fixture.startswith("exit"):
    print('{"type":"error","message":"immediate-exit-detail","fatal":true}',
          end="" if fixture == "exit-trailing" else "\n", flush=True)
    sys.exit(1)

def emit(**event):
    print(json.dumps(event), flush=True)

percent = int(os.environ["LOCALVERBATIM_MEMORY_LIMIT_PERCENT"])
modern = fixture == "batch"
emit(**({"type": "ready", "supports_batch": True} if modern else {"type": "ready"}))
for line in sys.stdin:
    job=json.loads(line)
    if job.get('command')=='shutdown':break
    if job.get("command") == "set_memory_limit":
        assert modern
        percent = job["percent"]
        emit(type="memory", bytes=int(os.environ["LOCALVERBATIM_RAM_BYTES"]) * percent * 80 // 10000)
        continue
    mode = job["mode"]
    if modern:
        assert ("aligner_path" in job) == (mode != "live" and percent == 95)
    if mode == "refinement_batch":
        assert modern and 2 <= len(job["items"]) <= 4
        assert all((item["start_frame"], item["frame_count"]) == (0, 16000) for item in job["items"])
        items = job["items"]
        if items[0]["path"] == "/mixed-batch":
            assert job["language"] == "English" and job["vocabulary"] == "API" and job["context"] == "context"
            emit(type="error", id="unknown", message="ignore this", fatal=False)
            emit(type="error", id=items[1]["id"], message="one failed", fatal=False)
            items = items[:1]
        elif items[0]["path"] == "/partial-batch":
            print(json.dumps({"type": "result", "id": items[0]["id"], "text": mode}), end="", flush=True)
            sys.exit(0)
        elif items[0]["path"] == "/slow-ignore-term":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            time.sleep(5)
        for item in items:
            parts = [{"start": 0.1, "end": 0.9, "text": "Timed words."}] if item["path"] == "/mixed-batch" else []
            emit(type="result", id=item["id"], text=mode, parts=parts)
        continue
    if job['path']=='/slow-ignore-term':
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        time.sleep(5)
    time.sleep(0.05)
    if '/quality-' in job['id']:
        failed = '/quality-failure' in job['id']
        print(json.dumps({'type':'error' if failed else 'result','id':job['id'],'text':'Recovered actual speech','message':'quality retry failed','fatal':False,'quality':{'status':'failed' if failed else 'recovered','attempts':[{'text':'Okay. ' * 100}]}}),flush=True)
        continue
    if job['path']=='/force-error':
        print(json.dumps({'type':'error','id':job['id'],'message':'moved archive','fatal':False}),flush=True)
        continue
    emit(type="result", id=job["id"], text=f"{mode}:{percent}", language="", seconds=0.05)
PY
cat > "$scratch/engine/manage_model.py" <<'PY'
import argparse, json, sys
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("--destination", type=Path, required=True)
parser.add_argument("--variant", required=True)
parser.add_argument("--download-source", required=True)
args = parser.parse_args()
assert args.download_source == "cn_mirror"
if args.variant == "aligner_8bit":
    folder = args.destination / "Qwen3-ForcedAligner-0.6B-8bit"
    folder.mkdir()
    for name in ("config.json", "model.safetensors"):
        (folder / name).touch()
    print(json.dumps({"phase": "downloading", "endpoint": "https://hf-mirror.com", "fraction": 0.5}))
    sys.exit(0)

print('{"phase":"failed","message":"installer-exit-detail"}', end="", flush=True)
sys.exit(1)
PY
swiftc -swift-version 5 -target arm64-apple-macos15.0 -parse-as-library \
  -module-cache-path "${LOCALVERBATIM_TEST_MODULE_CACHE:-$scratch/modules}" \
  "$project/Sources/LocalVerbatim/AudioCapture.swift" "$project/Sources/LocalVerbatim/Models.swift" "$project/Sources/LocalVerbatim/MeetingFiles.swift" "$project/Sources/LocalVerbatim/FillerReducer.swift" \
  "$project/Sources/LocalVerbatim/AppSettings.swift" "$project/Sources/LocalVerbatim/AsyncTimeout.swift" \
  "$project/Sources/LocalVerbatim/Localization.swift" "$project/Sources/LocalVerbatim/TranscriptionEngine.swift" \
  "$project/Sources/LocalVerbatim/ModelManager.swift" "$project/Sources/LocalVerbatim/StorageMigration.swift" \
  "$project/tests/test_engine.swift" -o "$scratch/check"
for fixture in legacy exit-newline exit-trailing batch installer; do
  LOCALVERBATIM_ROOT="$scratch" LOCALVERBATIM_TEST_WORKER="$fixture" "$scratch/check"
done
