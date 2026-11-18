#!/usr/bin/env python3
"""Pearl neural text-to-speech server (Kokoro-82M through mlx-audio, Apple Silicon only).

The Pearl app starts this process once and keeps it warm. It speaks a JSON-lines protocol:

  request : {"id": "...", "text": "...", "voice": "bf_emma", "speed": 1.0}
  response: {"id": "...", "ok": true, "wav_path": "/var/folders/.../x.wav", "ms": 123}
            {"id": "...", "ok": false, "error": "..."}
  startup : {"ready": true, "voices": [...], "model": "..."}   (or {"ready": false, "error": "..."})

Responses are written in the order requests arrive. Protocol lines go to stdout only; library
output and diagnostics go to stderr. The WAV files live in a private temporary directory that is
removed when the server exits. The client deletes each WAV after playing it.

Usage:
  pearl_tts_server.py                serve requests on stdin/stdout
  pearl_tts_server.py --selftest     load the model once, synthesize a test phrase, exit 0 or 1
  pearl_tts_server.py --list-voices  print the supported voice ids and exit

Environment:
  PEARL_TTS_MODEL      Hugging Face model id (default mlx-community/Kokoro-82M-bf16)
  PEARL_TTS_NO_WARMUP  set to 1 to skip the warm-up synthesis that runs before the ready line
"""

from __future__ import annotations

import argparse
import atexit
import glob
import json
import os
import re
import shutil
import signal
import sys
import tempfile
import time
import traceback
import uuid

if sys.version_info < (3, 10):
    sys.stderr.write("pearl_tts_server.py needs Python 3.10 or newer.\n")
    sys.exit(2)

DEFAULT_MODEL = "mlx-community/Kokoro-82M-bf16"
SAMPLE_RATE = 24000
MAX_TEXT_CHARS = 1000
MAX_LINE_BYTES = 64 * 1024
MAX_ID_CHARS = 128
DEFAULT_VOICE = "bf_emma"
VOICES = ["bf_emma", "bf_isabella", "bm_george", "bm_lewis", "af_heart", "af_bella", "am_michael"]
VOICE_PATTERN = re.compile(r"^[a-z]{2}_[a-z0-9]{1,32}$")
SELFTEST_TEXT = "Pearl voice ready."
# The first synthesis per language builds the Kokoro pipeline and the spaCy/misaki text front end, which costs
# several seconds. Warming each language before the ready line keeps that cost out of the first user request.
WARMUP_TEXT = "Ready."
WARMUP_VOICES = ["bf_emma", "af_heart"]   # British and American Kokoro voices (lang codes 'b' and 'a')

# Keep the real stdout for protocol lines only. Anything a library prints goes to stderr.
_protocol_out = sys.stdout
sys.stdout = sys.stderr

_tmp_dir = None
_engine = None
_model_id = os.environ.get("PEARL_TTS_MODEL", "").strip() or DEFAULT_MODEL


def log(message):
    sys.stderr.write(f"[pearl-tts] {message}\n")
    sys.stderr.flush()


def send(obj):
    """Writes one protocol line and flushes it so the client sees it immediately."""
    _protocol_out.write(json.dumps(obj, ensure_ascii=False) + "\n")
    _protocol_out.flush()


def say(message):
    _protocol_out.write(message + "\n")
    _protocol_out.flush()


def work_dir():
    global _tmp_dir
    if _tmp_dir is None or not os.path.isdir(_tmp_dir):
        # mkdtemp creates the directory with mode 0700.
        _tmp_dir = tempfile.mkdtemp(prefix="pearl-tts-")
    return _tmp_dir


def cleanup():
    global _tmp_dir
    if _tmp_dir and os.path.isdir(_tmp_dir):
        shutil.rmtree(_tmp_dir, ignore_errors=True)
    _tmp_dir = None


def _terminate(signum, frame):
    cleanup()
    os._exit(0)


def load_engine():
    """Loads the model once. Later calls return the cached model."""
    global _engine
    if _engine is not None:
        return _engine
    try:
        from mlx_audio.tts.utils import load_model
    except ImportError as exc:
        raise RuntimeError(
            f"mlx-audio is not importable ({exc}). Run scripts/install_voice.sh to set up the voice environment."
        ) from exc
    started = time.monotonic()
    log(f"loading model {_model_id}")
    _engine = load_model(_model_id)
    log(f"model ready after {int((time.monotonic() - started) * 1000)} ms")
    return _engine


def _to_float32(audio):
    import numpy as np

    try:
        import mlx.core as mx

        if isinstance(audio, mx.array):
            audio = audio.astype(mx.float32)
    except ImportError:
        pass
    return np.asarray(audio, dtype=np.float32).reshape(-1)


class VoiceDependencyError(RuntimeError):
    """A Python dependency of the voice engine is missing. Retrying another API cannot fix it."""


# Kokoro language codes, taken from the first letter of the voice id (af_heart -> a, bm_george -> b).
LANG_BY_PREFIX = {"a": "a", "b": "b"}


def lang_code_for_voice(voice):
    lang = LANG_BY_PREFIX.get(voice[:1])
    if lang is None:
        raise ValueError(f"voice {voice!r} has no supported language prefix (a or b)")
    return lang


def synthesize_direct(text, voice, speed):
    """Synthesizes through the loaded model. Returns (samples, sample_rate)."""
    import numpy as np

    model = load_engine()
    try:
        # mlx_audio KokoroModel.generate(text, voice, speed, lang_code, ...) yields GenerationResult objects.
        results = model.generate(text=text, voice=voice, speed=speed, lang_code=lang_code_for_voice(voice))
        chunks = []
        rate = SAMPLE_RATE
        for result in results:
            audio = getattr(result, "audio", None)
            if audio is None:
                continue
            rate = int(getattr(result, "sample_rate", None) or rate)
            chunks.append(_to_float32(audio))
    except ImportError as exc:
        raise VoiceDependencyError(
            f"{exc}. Rerun scripts/install_voice.sh to install the Kokoro text-processing dependencies (misaki)."
        ) from exc
    if not chunks:
        raise RuntimeError("the model produced no audio")
    return np.concatenate(chunks), rate


def synthesize_via_file(text, voice, speed, out_path):
    """Fallback for mlx-audio versions whose model API differs: uses generate_audio to write a file.

    generate_audio(text, model=..., voice=..., speed=..., lang_code=..., file_prefix=..., ...) takes the
    already loaded model instance, so the weights are not loaded a second time.
    """
    from mlx_audio.tts.generate import generate_audio

    prefix = os.path.join(work_dir(), uuid.uuid4().hex)
    generate_audio(
        text=text,
        model=load_engine(),
        voice=voice,
        speed=speed,
        lang_code=lang_code_for_voice(voice),
        file_prefix=prefix,
        audio_format="wav",
        join_audio=True,
        verbose=False,
    )
    produced = sorted(glob.glob(prefix + "*.wav"))
    if not produced:
        raise RuntimeError("generate_audio produced no file")
    os.replace(produced[0], out_path)
    for extra in glob.glob(prefix + "*"):
        if os.path.exists(extra):
            os.remove(extra)


def synthesize(text, voice, speed):
    """Synthesizes text to a new WAV file in the work directory and returns its path."""
    import soundfile as sf

    out_path = os.path.join(work_dir(), uuid.uuid4().hex + ".wav")
    try:
        samples, rate = synthesize_direct(text, voice, speed)
        if samples.size == 0:
            raise RuntimeError("the model produced an empty waveform")
        sf.write(out_path, samples, rate, format="WAV", subtype="PCM_16")
    except VoiceDependencyError:
        if os.path.exists(out_path):
            os.remove(out_path)
        raise  # the file-based API needs the same dependency, so do not try it
    except Exception as direct_exc:  # noqa: BLE001 - try the file-based API before giving up
        log(f"direct synthesis failed ({direct_exc}); trying generate_audio")
        try:
            synthesize_via_file(text, voice, speed, out_path)
        except Exception as file_exc:  # noqa: BLE001
            if os.path.exists(out_path):
                os.remove(out_path)
            raise RuntimeError(f"synthesis failed: {direct_exc}; fallback failed: {file_exc}") from file_exc
    return out_path


def parse_request(req):
    """Validates one request. Returns (id, text, voice, speed). Raises ValueError on bad input."""
    if not isinstance(req, dict):
        raise ValueError("request must be a JSON object")
    rid = req.get("id", "")
    if not isinstance(rid, str) or len(rid) > MAX_ID_CHARS:
        raise ValueError(f"id must be a string of at most {MAX_ID_CHARS} characters")
    text = req.get("text")
    if not isinstance(text, str):
        raise ValueError("text must be a string")
    # Printable characters only. The text is data for the model and is never evaluated.
    text = "".join(ch if (ch.isprintable() or ch in "\n\t") else " " for ch in text).strip()
    if not text:
        raise ValueError("text is empty")
    text = text[:MAX_TEXT_CHARS]
    voice = req.get("voice", DEFAULT_VOICE)
    if not isinstance(voice, str) or not VOICE_PATTERN.match(voice):
        raise ValueError("voice must look like 'bf_emma'")
    speed = req.get("speed", 1.0)
    if isinstance(speed, bool) or not isinstance(speed, (int, float)):
        raise ValueError("speed must be a number")
    speed = min(2.0, max(0.5, float(speed)))
    return rid, text, voice, speed


def handle_line(line):
    try:
        req = json.loads(line.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        send({"id": "", "ok": False, "error": "invalid JSON"})
        return True
    rid = req.get("id", "") if isinstance(req, dict) else ""
    rid = rid if isinstance(rid, str) else ""
    if isinstance(req, dict) and req.get("cmd") == "ping":
        send({"id": rid, "ok": True, "pong": True})
        return True
    if isinstance(req, dict) and req.get("cmd") == "shutdown":
        return False
    try:
        rid, text, voice, speed = parse_request(req)
        started = time.monotonic()
        path = synthesize(text, voice, speed)
        send({"id": rid, "ok": True, "wav_path": path, "ms": int((time.monotonic() - started) * 1000)})
    except Exception as exc:  # noqa: BLE001 - every failure becomes a protocol error, never a crash
        log("request failed: " + "".join(traceback.format_exception_only(type(exc), exc)).strip())
        send({"id": rid, "ok": False, "error": f"{type(exc).__name__}: {exc}"})
    return True


def warm_up():
    """Synthesizes a short phrase per language and discards the output. Failures are logged, never fatal."""
    if os.environ.get("PEARL_TTS_NO_WARMUP", "").strip() == "1":
        log("warm-up skipped (PEARL_TTS_NO_WARMUP=1)")
        return
    started = time.monotonic()
    for voice in WARMUP_VOICES:
        step = time.monotonic()
        try:
            synthesize_direct(WARMUP_TEXT, voice, 1.0)
        except Exception as exc:  # noqa: BLE001 - a broken warm-up should not stop the server
            log(f"warm-up for {voice} failed: {exc}")
            continue
        log(f"warm-up for {voice} took {int((time.monotonic() - step) * 1000)} ms")
    log(f"warm-up finished in {int((time.monotonic() - started) * 1000)} ms")


def serve():
    work_dir()
    try:
        load_engine()
    except Exception as exc:  # noqa: BLE001
        send({"ready": False, "error": str(exc)})
        return 1
    warm_up()
    send({"ready": True, "voices": VOICES, "model": _model_id})

    while True:
        raw = sys.stdin.buffer.readline(MAX_LINE_BYTES)
        if not raw:
            break  # client closed stdin
        if not raw.endswith(b"\n") and len(raw) >= MAX_LINE_BYTES:
            # Discard the rest of an oversized line, then report it.
            while True:
                chunk = sys.stdin.buffer.readline(MAX_LINE_BYTES)
                if not chunk or chunk.endswith(b"\n"):
                    break
            send({"id": "", "ok": False, "error": "request too large"})
            continue
        line = raw.strip()
        if not line:
            continue
        if not handle_line(line):
            break
    return 0


def selftest():
    try:
        started = time.monotonic()
        path = synthesize(SELFTEST_TEXT, DEFAULT_VOICE, 1.0)
        elapsed_ms = int((time.monotonic() - started) * 1000)
        import soundfile as sf

        info = sf.info(path)
        say(f"Model: {_model_id}")
        say(
            f"Synthesized '{SELFTEST_TEXT}' in {elapsed_ms} ms "
            f"({info.duration:.2f} s of audio at {info.samplerate} Hz)."
        )
        say("Selftest passed.")
        return 0
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write(f"Selftest failed: {exc}\n")
        return 1


def main(argv=None):
    parser = argparse.ArgumentParser(description="Pearl neural TTS server (Kokoro via mlx-audio).")
    parser.add_argument("--selftest", action="store_true", help="load the model once and synthesize a test phrase")
    parser.add_argument("--list-voices", action="store_true", help="print the supported voices and exit")
    args = parser.parse_args(argv)

    signal.signal(signal.SIGTERM, _terminate)
    signal.signal(signal.SIGINT, _terminate)
    atexit.register(cleanup)

    if args.list_voices:
        say(json.dumps({"voices": VOICES, "default": DEFAULT_VOICE, "model": _model_id}))
        return 0
    if args.selftest:
        return selftest()
    try:
        return serve()
    except BrokenPipeError:
        return 0


if __name__ == "__main__":
    sys.exit(main())
