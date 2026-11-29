"""Offline JSON-lines ASR worker with one model and bounded refinement batches."""
import argparse
import contextlib
import ctypes
import json
import math
import os
from pathlib import Path
import re
import sys
import threading
import time
import wave

# Set before importing any Hugging Face code. Download is a separate explicit step.
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
os.environ["TOKENIZERS_PARALLELISM"] = "false"
OUTPUT = sys.stdout
LOCK = threading.Lock()
DEFAULT_MEMORY_PERCENT = 75
LIMIT_STATE = {"bytes": 0, "percent": DEFAULT_MEMORY_PERCENT}
aligner_state = {"model": None, "path": None}
peak = 0


def emit(kind, **kwargs):
    with LOCK:
        OUTPUT.write(json.dumps({"type": kind, **kwargs}, ensure_ascii=False) + "\n")
        OUTPUT.flush()


class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_ubyte * 16),
                ("values", ctypes.c_uint64 * 18)]


def footprint():
    """Darwin rusage_info_v2. Includes compressed and Metal-accounted memory."""
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    lib.proc_pid_rusage.restype = ctypes.c_int
    result = Usage()
    if lib.proc_pid_rusage(os.getpid(), 2, ctypes.byref(result)) != 0:
        raise RuntimeError("Cannot read macOS physical footprint; refusing unmonitored ASR")
    return int(result.values[7])


def memory_percent(percent=None):
    if percent is None:
        percent = os.environ.get("LOCALVERBATIM_MEMORY_LIMIT_PERCENT")
    try:
        return min(95, max(50, int(percent)))
    except (TypeError, ValueError, OverflowError):
        return DEFAULT_MEMORY_PERCENT


def memory_limit(percent=None):
    # Both processes use the same installed RAM value. Standalone worker tests
    # and CLI callers derive it from the OS when the app does not supply it.
    configured = os.environ.get("LOCALVERBATIM_RAM_BYTES")
    ram = int(configured) if configured is not None else os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE")
    if ram <= 0:
        raise RuntimeError("Cannot determine installed RAM")
    return ram * memory_percent(percent) // 100


def update_memory_limit(percent=None):
    percent = memory_percent(percent)
    limit_bytes = memory_limit(percent)
    with LOCK:
        LIMIT_STATE.update(bytes=limit_bytes, percent=percent)
    return limit_bytes


def monitor():
    global peak
    next_report = 0
    while True:
        try:
            current = footprint()
            peak = max(peak, current)
            with LOCK:
                limit, percent = LIMIT_STATE["bytes"], LIMIT_STATE["percent"]
            if current >= limit:
                emit("error", message=f"为了防止电脑变卡，转写已在内存达到设定的 {percent}% 上限时自动暂停，当前录音会继续完整保存。稍后释放内存或调高上限后点击重试即可补齐文字。", fatal=True)
                os._exit(75)
            if time.monotonic() >= next_report:
                emit("memory", bytes=current, peak=peak)
                next_report = time.monotonic() + 1
        except Exception as exc:
            emit("error", message=str(exc), fatal=True)
            os._exit(76)
        time.sleep(0.05)


def read_audio(path):
    import numpy as np
    with wave.open(str(path), "rb") as f:
        if f.getframerate() != 16000 or f.getnchannels() != 1:
            raise ValueError("Expected mono 16000 Hz WAV")
        if f.getnframes() > 21 * 16000:
            raise ValueError("Audio chunk exceeds 21-second memory bound")
        width = f.getsampwidth()
        raw = f.readframes(f.getnframes())
    if width != 2:
        raise ValueError("Expected PCM16 WAV")
    return np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0


def voiced_islands(data, refining=False):
    """Find sustained speech-like energy and keep nearby utterances together."""
    import numpy as np

    frame = 320  # 20 ms at 16 kHz
    count = len(data) // frame
    if count < 7:
        return []
    rms = np.sqrt(np.mean(data[:count * frame].reshape(count, frame) ** 2, axis=1))
    noise_floor = min(0.005, float(np.percentile(rms, 15)))
    threshold = max(0.0045, noise_floor * 2.5)
    peak_threshold = max(0.008, noise_floor * 3.5)
    changes = np.diff(np.r_[False, rms >= threshold, False].astype(np.int8))
    starts = np.flatnonzero(changes == 1)
    ends = np.flatnonzero(changes == -1)
    padding, bridge = 5600, 28800 if refining else 32000
    islands = []
    for first, last in zip(starts, ends):
        if last - first < 7 or rms[first:last].max() < peak_threshold:
            continue
        start, end = max(0, int(first) * frame - padding), min(len(data), int(last) * frame + padding)
        if islands and start - islands[-1][1] <= bridge:
            islands[-1] = (islands[-1][0], end)
        else:
            islands.append((start, end))
    return islands


def recognition_spans(data):
    """Split at substantial internal pauses without dropping any samples.

    Qwen can stop after the first language or translate the second language
    when two utterances share one capture window. Independent pause-delimited
    decoding lets it detect each utterance's language. This is a bounded energy
    splitter, not speaker diarization or a trained voice activity detector.
    """
    import numpy as np
    length = len(data)
    if not length:
        return []
    frame = 320  # 20 ms at 16 kHz
    count = length // frame
    if count < 50:
        return [(0, length)]
    rms = np.sqrt(np.mean(data[:count * frame].reshape(count, frame) ** 2, axis=1))
    # Adapt to quiet speech; only split in gaps well below the voiced energy.
    threshold = max(0.00002, min(0.002, float(np.percentile(rms, 90)) * 0.05))
    quiet = rms < threshold
    changes = np.diff(np.r_[False, quiet, False].astype(np.int8))
    starts = np.flatnonzero(changes == 1)
    ends = np.flatnonzero(changes == -1)
    boundaries = [0]
    for start, end in zip(starts, ends):
        # Leading/trailing silence remains attached to its utterance. Require
        # 450 ms of quiet plus at least one second of audio on each side.
        if start == 0 or end == count or (end - start) * frame < 7200:
            continue
        midpoint = int((start + end) * frame // 2)
        if midpoint - boundaries[-1] >= 16000 and length - midpoint >= 16000:
            boundaries.append(midpoint)
    boundaries.append(length)
    # A one-second interjection decoded alone can become a spurious foreign
    # phrase. Retain context by requiring two seconds of speech-like energy
    # on both sides. This only merges spans; it never removes audio. Longer
    # English/Mandarin utterances still retain their language-switch boundary.
    cumulative = np.r_[0, np.cumsum(rms >= threshold)]
    guarded = [0]
    for end in boundaries[1:-1]:
        at = min(count, end // frame)
        previous = min(count, guarded[-1] // frame)
        if cumulative[at] - cumulative[previous] >= 100 and cumulative[-1] - cumulative[at] >= 100:
            guarded.append(end)
    guarded.append(length)
    return list(zip(guarded, guarded[1:]))


def read_refinement_audio(path, start_frame, frame_count):
    """Read only the requested bounded range from a finalized archive."""
    import numpy as np
    if type(start_frame) is not int or type(frame_count) is not int:
        raise ValueError("Refinement frame bounds must be integers")
    if start_frame < 0 or not 0 < frame_count <= 60 * 16000:
        raise ValueError("Refinement range exceeds the 60-second memory bound")
    with wave.open(str(path), "rb") as f:
        if (f.getframerate(), f.getnchannels(), f.getsampwidth()) != (16000, 1, 2):
            raise ValueError("Expected mono 16000 Hz PCM16 WAV")
        if start_frame + frame_count > f.getnframes():
            raise ValueError("Refinement range exceeds the recording")
        f.setpos(start_frame)
        raw = f.readframes(frame_count)
    if len(raw) != frame_count * 2:
        raise ValueError("Truncated refinement audio")
    return np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0


def parse_recognition_hints(job):
    """Bound optional meeting vocabulary/background before model prompting."""
    vocabulary = job.get("vocabulary") or ""
    context = job.get("context") or ""
    if not isinstance(vocabulary, str) or not isinstance(context, str):
        raise ValueError("Meeting vocabulary and context must be text")
    terms, seen = [], set()
    for term in re.split(r"[,，;；、\n\r]+", vocabulary[:2000]):
        term = term.strip()[:80]
        key = term.casefold()
        if term and key not in seen:
            terms.append(term)
            seen.add(key)
            if len(terms) == 40:
                break
    context = context[:1000].strip()
    hints = {}
    if terms:
        hints["hotwords"] = terms
    if context:
        hints["system_prompt"] = context
    return hints


def quality_problem(text, generated_tokens=None, budget=None):
    """Detect a decoder loop, not ordinary conversational repetition."""
    if isinstance(generated_tokens, int) and budget and generated_tokens >= budget:
        return "token_budget_exhausted"
    tokens = re.findall(r"[A-Za-z0-9]+(?:['’][A-Za-z]+)?|[\u3400-\u9fff]|[^\W_]", text.casefold())[:4096]
    if len(tokens) < 24:
        return None
    for width in range(1, min(8, len(tokens) // 8) + 1):
        for start in range(len(tokens) - width * 8 + 1):
            pattern = tokens[start:start + width]
            end = start + width
            while end + width <= len(tokens) and tokens[end:end + width] == pattern:
                end += width
            repeated = end - start
            if repeated >= 24 and repeated >= len(tokens) * 0.6 and repeated >= width * 8:
                return "repetition_loop"
    return None


def retry_spans(data):
    """Cover every sample with bounded short windows, preferring quiet cuts."""
    import numpy as np
    spans, start = [], 0
    while len(data) - start > 12 * 16000:
        low, high = start + 6 * 16000, start + 10 * 16000
        frame = 320
        values = data[low:high]
        count = len(values) // frame
        energy = np.mean(values[:count * frame].reshape(count, frame) ** 2, axis=1)
        quietest = int(np.argmin(energy))
        end = low + quietest * frame + frame // 2 if float(energy[quietest]) < 0.002 ** 2 else high
        spans.append((start, end)); start = end
    if start < len(data):
        spans.append((start, len(data)))
    return spans


class RecognitionQualityError(RuntimeError):
    def __init__(self, attempts):
        super().__init__("识别结果出现异常重复或长度溢出，自动重试仍未通过。未采用异常文字，录音和原稿保留，请重试或回听这一片段。")
        self.quality = {"status": "failed", "attempts": attempts}


def resolve_worker_language(raw):
    languages = {token.strip() for token in (raw or "").split(",") if token.strip()}
    return next(iter(languages)) if len(languages) == 1 else None


def recognition_decoder(model, data, language, refining, clear_cache, attempts):
    def decode(start, end, strategy, prompt, limit, penalty=None):
        options = {"repetition_penalty": penalty} if penalty else {}
        try:
            result = model.generate(data[start:end], language=language or None,
                max_tokens=limit, chunk_duration=60.0 if refining else 20.0,
                batch_size=1, verbose=False, **prompt, **options)
            text = result.text.strip()
            tokens = getattr(result, "generation_tokens", None)
            problem = quality_problem(text, tokens, limit)
            attempt = {"start": start / 16000, "end": end / 16000,
                       "strategy": strategy, "text": text, "tokens": tokens, "problem": problem}
            attempts.append(attempt)
            del result
            return {"start": start / 16000, "end": end / 16000, "text": text}, problem
        finally:
            clear_cache()

    return decode


def retry_recognition_span(decode, data, start, end, budget, attempts):
    part, problem = decode(start, end, "without_hints", {}, budget)
    if not problem:
        return [part]
    parts = []
    for first, last in retry_spans(data[start:end]):
        part, problem = decode(start + first, start + last, "short_retry", {}, 384, 1.1)
        if problem:
            raise RecognitionQualityError(attempts)
        parts.append(part)
    return parts


def recognize_guarded(model, data, language, hints, refining, clear_cache):
    """Try unchanged decoding first; repair only suspect output, never word-delete."""
    attempts, parts = [], []
    recovered = False
    budget = 1024 if refining else 512
    decode = recognition_decoder(model, data, language, refining, clear_cache, attempts)

    for start, end in ([(0, len(data))] if refining else recognition_spans(data)):
        part, problem = decode(start, end, "original", hints, budget)
        if not problem:
            parts.append(part); continue
        recovered = True
        parts.extend(retry_recognition_span(decode, data, start, end, budget, attempts))
    quality = {"status": "recovered", "attempts": attempts} if recovered else None
    return parts, quality


def joined_text(parts):
    return " ".join(part["text"] for part in parts if part["text"])


def unload_aligner():
    if aligner_state["model"] is not None:
        import mlx.core as mx
        aligner_state.update(model=None, path=None)
        mx.clear_cache()


def get_aligner(path):
    if not path or not (Path(path) / "config.json").is_file():
        unload_aligner()
        return None
    if aligner_state["path"] == path:
        return aligner_state["model"]
    unload_aligner()
    if footprint() + 1_800_000_000 >= LIMIT_STATE["bytes"]:
        print("Precise timestamps skipped: insufficient memory headroom.", file=sys.stderr)
        return None

    import mlx.core as mx
    from mlx_audio.stt import load
    try:
        with contextlib.redirect_stdout(sys.stderr):
            model = load(str(path))
            mx.eval(model.parameters())
        aligner_state.update(model=model, path=path)
        return model
    except Exception as exc:
        print(f"Could not load precise timestamps add-on: {exc}", file=sys.stderr)
        mx.clear_cache()
        return None


CJK = re.compile(r"[\u3400-\u9fff]")
ENGLISH_WORD = re.compile(r"[A-Za-z]+(?:['’][A-Za-z]+)?")
SENTENCE_END = re.compile(r"[。！？.!?][。！？.!?\s\"'”’」』）)\]]*$")
ABBREVIATION = re.compile(r"(?:\b(?:[a-z]\.){2,}|\b(?:mr|mrs|ms|dr|st|vs|etc|prof|fig)\.)$", re.I)
OPENING_PUNCTUATION = re.compile(r"""(?:[“‘「『（(\[]|(?<=\s)["'])+$""")


def aligned_tokens(text, items, duration):
    """Use the aligner's character filtering while retaining original indices."""
    kept = [(index, char) for index, char in enumerate(text) if char.isalnum() or char == "'"]
    tokens, cursor, last_end = [], 0, 0.0
    for item in items:
        end = cursor + len(item.text)
        if end == cursor or "".join(char for _, char in kept[cursor:end]) != item.text:
            raise ValueError("Alignment token does not match the transcript")
        if not (math.isfinite(item.start_time) and math.isfinite(item.end_time)):
            raise ValueError("Invalid alignment timestamp")
        start_time = min(duration, max(last_end, item.start_time))
        last_end = min(duration, max(start_time, item.end_time))
        tokens.append((kept[cursor][0], kept[end - 1][0] + 1, start_time, last_end))
        cursor = end
    if not tokens or cursor != len(kept):
        raise ValueError("Incomplete alignment")
    return tokens


def part_boundaries(text, tokens):
    """Keep opening quotes and brackets with the following utterance."""
    boundaries = [0]
    for previous, token in zip(tokens, tokens[1:]):
        start = token[0]
        opening = OPENING_PUNCTUATION.search(text[previous[1]:start])
        boundaries.append(previous[1] + opening.start() if opening else start)
    return boundaries + [len(text)]


def sentence_ranges(text, tokens, boundaries):
    first = 0
    short_sentence_ends = []
    # Each cut belongs to the following token. Preserve punctuation between
    # tokens in the preceding part, including closing quotes.
    for index in range(1, len(tokens)):
        char, _, start, _ = tokens[index]
        _, prev_char, _, prev_end = tokens[index - 1]
        gap = start - prev_end
        separator = text[prev_char:boundaries[index]]
        if gap >= 1.0:
            yield first, index, short_sentence_ends
            first = index
            short_sentence_ends = []
            continue
        terminal = SENTENCE_END.search(separator)
        sentence = terminal and not (
            ABBREVIATION.search(text[max(0, prev_char - 24):prev_char + terminal.start() + 1])
            or (separator == "." and text[prev_char - 1].isdigit() and text[char].isdigit())
        )
        if not sentence:
            continue
        part = text[boundaries[first]:boundaries[index]]
        if (gap >= 0.8 or prev_end - tokens[first][2] >= 6
                or len(CJK.findall(part)) >= 45 or len(ENGLISH_WORD.findall(part)) >= 20):
            yield first, index, short_sentence_ends
            first = index
            short_sentence_ends = []
        else:
            short_sentence_ends.append(index)
    yield first, len(tokens), short_sentence_ends


def long_pause_cuts(tokens, first, stop):
    """Find cuts at the longest internal pauses in unpunctuated speech."""
    if stop - first > 1 and tokens[stop - 1][3] - tokens[first][2] > 22:
        gap, cut = max((tokens[i][2] - tokens[i - 1][3], i) for i in range(first + 1, stop))
        if gap >= 0.5:
            yield from long_pause_cuts(tokens, first, cut)
            yield cut
            yield from long_pause_cuts(tokens, cut, stop)


def align_island_to_parts(aligner, audio, text, offset_sec):
    duration = len(audio) / 16000
    try:
        import mlx.core as mx
        with contextlib.redirect_stdout(sys.stderr):
            try:
                aligned = aligner.generate(audio, text=text, language="Chinese" if CJK.search(text) else "English")
            finally:
                mx.clear_cache()
        tokens = aligned_tokens(text, aligned.items, duration)
        boundaries = part_boundaries(text, tokens)
        parts = []
        for first, stop, short_sentence_ends in sentence_ranges(text, tokens, boundaries):
            cuts = [first]
            sentence_start = first
            for sentence_end in [*short_sentence_ends, stop]:
                cuts.extend(long_pause_cuts(tokens, sentence_start, sentence_end))
                sentence_start = sentence_end
            cuts.append(stop)
            for start, end in zip(cuts, cuts[1:]):
                left, right = boundaries[start], boundaries[end]
                parts.append({"start": round(offset_sec + tokens[start][2], 3),
                              "end": round(offset_sec + tokens[end - 1][3], 3),
                              "text": text[left:right].strip()})
        return parts
    except Exception as exc:
        print(f"Precise timestamps unavailable for this utterance: {exc}", file=sys.stderr)
        return [{"start": round(offset_sec, 3), "end": round(offset_sec + duration, 3), "text": text}]


def append_island(parts, attempts, audio, offset, decoded, quality, aligner):
    for part in decoded:
        if not part["text"]:
            continue
        start, end = part["start"], part["end"]
        if aligner is not None:
            clip = audio[round(start * 16000):round(end * 16000)]
            parts.extend(align_island_to_parts(aligner, clip, part["text"], offset + start))
        else:
            parts.append({**part, "start": round(offset + start, 3), "end": round(offset + end, 3)})
    if quality:
        for attempt in quality.get("attempts", []):
            attempts.append({**attempt, "start": offset + attempt["start"], "end": offset + attempt["end"]})


def recognize_islands(model, data, language, hints, refining, clear_cache, aligner_path=None):
    islands = voiced_islands(data, refining)
    texts, parts, attempts = [], [], []
    for start, end in islands:
        audio = data[start:end]
        decoded, quality = recognize_guarded(model, audio, language, hints, refining, clear_cache)
        text = joined_text(decoded)
        if text:
            texts.append(text)
        aligner = get_aligner(aligner_path) if refining and text else None
        append_island(parts, attempts, audio, start / 16000, decoded, quality, aligner)
    return " ".join(texts), parts, {"status": "recovered", "attempts": attempts} if attempts else None


def recognize_refinement_batch(model, audios, language, hints, clear_cache):
    results = []
    if len(audios) == 1 or not hasattr(model, "_generate_chunks_batched"):
        for audio in audios:
            try:
                parts, quality = recognize_guarded(model, audio, language, hints, True, clear_cache)
                results.append((joined_text(parts), parts, quality, None))
            except Exception as exc:
                results.append((None, [], None, exc))
        return results

    import numpy as np
    from mlx_audio.lm.sample_utils import make_sampler
    from mlx_audio.stt.utils import merge_hotwords

    budget = 1024
    system_prompt = merge_hotwords(hints.get("system_prompt"), hints.get("hotwords"))
    chunks = [(np.pad(audio, (0, 16000 - len(audio))) if len(audio) < 16000 else audio, 0.0)
              for audio in audios]
    sampler = make_sampler(0.0, 1.0, 0.0, min_tokens_to_keep=1, top_k=0)
    try:
        texts, gen_toks, _, processed = model._generate_chunks_batched(
            chunks, max_tokens=budget * len(chunks), sampler=sampler, logits_processors=None,
            language=language or None, system_prompt=system_prompt, batch_size=len(chunks), verbose=False,
        )
    finally:
        clear_cache()

    for i, audio in enumerate(audios):
        try:
            raw = texts[i]
            if not language:
                _, raw = model.extract_language(raw)
            text = raw.strip()
            problem = quality_problem(text, gen_toks[i], budget) if processed[i] else "token_budget_exhausted"
            part = {"start": 0.0, "end": len(audio) / 16000, "text": text}
            if problem is None:
                results.append((text, [part], None, None))
                continue
            attempts = [{**part, "strategy": "batched_original", "tokens": gen_toks[i], "problem": problem}]
            decode = recognition_decoder(model, audio, language, True, clear_cache, attempts)
            parts = retry_recognition_span(decode, audio, 0, len(audio), budget, attempts)
            results.append((joined_text(parts), parts, {"status": "recovered", "attempts": attempts}, None))
        except Exception as exc:
            results.append((None, [], None, exc))
    return results


def emit_job_error(item_id, exc):
    emit("error", id=item_id, message=str(exc), fatal=False, quality=getattr(exc, "quality", None))


def run_refinement_batch(model, job, items, emitted, clear_cache):
    required = {"id", "path", "start_frame", "frame_count"}
    if not isinstance(items, list) or not 1 <= len(items) <= 8 or any(
        not isinstance(item, dict) or not required.issubset(item) or not isinstance(item["id"], str) or not item["id"]
        for item in items
    ):
        raise ValueError("Expected 1–8 refinement items with an ID, path and frame bounds")
    ids = [item["id"] for item in items]
    if len(set(ids)) != len(ids):
        raise ValueError("Duplicate refinement item ID")

    hints = parse_recognition_hints(job)
    raw_language = job.get("language") or ""
    language = resolve_worker_language(raw_language)
    started = time.monotonic()
    islands, errors = [], {}
    texts = {item_id: [] for item_id in ids}
    parts = {item_id: [] for item_id in ids}
    attempts = {item_id: [] for item_id in ids}
    for item in items:
        item_id = item["id"]
        try:
            data = read_refinement_audio(item["path"], item["start_frame"], item["frame_count"])
        except Exception as exc:
            errors[item_id] = exc
            continue
        islands.extend((item_id, start, data[start:end]) for start, end in voiced_islands(data, refining=True))
    batch_size = min(4, len(items)) if len(items) > 1 else 4
    for first in range(0, len(islands), batch_size):
        group = [entry for entry in islands[first:first + batch_size] if entry[0] not in errors]
        if not group:
            continue
        try:
            with contextlib.redirect_stdout(sys.stderr):
                decoded = recognize_refinement_batch(model, [audio for _, _, audio in group],
                                                     language, hints, clear_cache)
            for (item_id, start, audio), (text, decoded_parts, quality, error) in zip(group, decoded, strict=True):
                if error is not None:
                    errors[item_id] = error
                    continue
                if text:
                    texts[item_id].append(text)
                aligner = get_aligner(job.get("aligner_path")) if text else None
                append_island(parts[item_id], attempts[item_id], audio, start / 16000,
                              decoded_parts, quality, aligner)
        except Exception as exc:
            errors.update({item_id: exc for item_id, _, _ in group})
    for item_id in ids:
        if item_id in errors:
            emit_job_error(item_id, errors[item_id])
        else:
            quality = {"status": "recovered", "attempts": attempts[item_id]} if attempts[item_id] else None
            emit("result", id=item_id, text=" ".join(texts[item_id]), language=raw_language,
                 seconds=round(time.monotonic() - started, 3), bytes=footprint(), peak=peak,
                 parts=parts[item_id], quality=quality)
        emitted.add(item_id)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--test-memory", action="store_true")
    args = parser.parse_args()
    model_path = Path(args.model).resolve()
    if not (model_path / "config.json").exists():
        emit("error", message="本地模型尚未安装，请运行 setup.command。", fatal=True)
        return 2
    footprint()  # Check before loading weights.
    limit_bytes = update_memory_limit()
    threading.Thread(target=monitor, daemon=True).start()
    emit("status", message="正在载入本地语音模型…")
    try:
        with contextlib.redirect_stdout(sys.stderr):
            import mlx.core as mx
            import numpy as np
            from mlx_audio.stt import load
            mx.set_cache_limit(64_000_000)
            mx.set_memory_limit(int(limit_bytes * 0.85))  # MLX guideline, not OS hard cap.
            model = load(str(model_path))
            mx.eval(model.parameters())
            if args.test_memory:
                emit("status", message="正在测试模型内存…")
                # Exercise a full second-pass input window without using any
                # meeting data or requiring audio permissions.
                time_axis = np.arange(60 * 16_000, dtype=np.float32) / 16_000
                sample = (0.05 * np.sin(2 * np.pi * 220 * time_axis)).astype(np.float32)
                model.generate(sample, max_tokens=96, chunk_duration=60.0, batch_size=1, verbose=False)
                mx.synchronize()
                emit("memory_test", peak=max(peak, footprint()))
                mx.clear_cache()
        emit("ready", bytes=footprint(), supports_batch=True)
    except Exception as exc:
        emit("error", message=f"模型载入失败：{exc}", fatal=True)
        return 1

    for line in sys.stdin:
        job = {}
        mode = None
        items = None
        emitted = set()
        try:
            job = json.loads(line)
            if not isinstance(job, dict):
                raise ValueError("Expected a JSON object")
            if job.get("command") == "shutdown":
                break
            if job.get("command") == "set_memory_limit":
                limit_bytes = update_memory_limit(job.get("percent"))
                mx.set_memory_limit(int(limit_bytes * 0.85))
                continue
            mode = job.get("mode", "live")
            if mode == "live" or not job.get("aligner_path") or footprint() >= LIMIT_STATE["bytes"] * 0.78:
                unload_aligner()
            if mode == "refinement_batch":
                items = job.get("items")
                run_refinement_batch(model, job, items, emitted, mx.clear_cache)
                continue
            if mode not in ("live", "refinement"):
                raise ValueError("Unknown transcription mode")
            hints = parse_recognition_hints(job)
            refining = mode == "refinement"
            data = read_refinement_audio(job["path"], job.get("start_frame"), job.get("frame_count")) if refining else read_audio(job["path"])
            started = time.monotonic()
            with contextlib.redirect_stdout(sys.stderr):
                text, parts, quality = recognize_islands(model, data, resolve_worker_language(job.get("language")), hints, refining,
                                                         mx.clear_cache, job.get("aligner_path"))
            emit("result", id=job["id"], text=text, language=job.get("language") or "",
                 seconds=round(time.monotonic() - started, 3), bytes=footprint(), peak=peak,
                 parts=parts, quality=quality)
        except Exception as exc:
            if mode == "refinement_batch" and isinstance(items, list):
                for item in items:
                    item_id = item.get("id") if isinstance(item, dict) else None
                    if isinstance(item_id, str) and item_id not in emitted:
                        emit_job_error(item_id, exc)
                        emitted.add(item_id)
            else:
                emit_job_error(job.get("id") if isinstance(job, dict) else None, exc)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
