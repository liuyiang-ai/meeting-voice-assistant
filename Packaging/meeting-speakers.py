#!/usr/bin/env python3
"""Run the installed OpenPlaud speaker diarizer on a local meeting audio track."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys

sys.dont_write_bytecode = True


def main():
    home = Path.home()
    openplaud = Path(os.environ.get("MEETING_SPEAKER_OPENPLAUD", home / "Projects/openplaud"))
    module_path = openplaud / "generate-speaker-context.py"
    if len(sys.argv) not in (3, 4) or not module_path.is_file():
        raise RuntimeError("missing OpenPlaud diarizer")
    sys.path.insert(0, str(openplaud))
    spec = importlib.util.spec_from_file_location("openplaud_meeting_speakers", module_path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    root = module.MODEL_TEST_ROOT
    environment = {
        **os.environ,
        "HF_HOME": str(root / "hf-home"),
        "HF_HUB_CACHE": str(root / "hf-cache"),
        "HF_HUB_DISABLE_TELEMETRY": "1",
        "HF_HUB_OFFLINE": "1",
        "PYANNOTE_METRICS_ENABLED": "false",
    }
    environment.pop("HF_TOKEN", None)
    result_path = Path(sys.argv[2])
    turns = module.run_diarization(
        Path(sys.argv[1]), result_path, model=module.DEFAULT_DIARIZATION_MODEL,
        min_speakers=1, max_speakers=6, ffmpeg_path=module.resolve_ffmpeg(),
        python_path=Path(sys.executable), env=environment, timeout=int(sys.argv[3]) if len(sys.argv) == 4 else 2700,
    )


    # The dual-track remote recording contains other participants. Use the local voice
    # profile on the single-track meeting recording, where the owner may be present.
    if Path(sys.argv[1]).name != "audio.wav" or not module.DEFAULT_PROFILE.is_file():
        return
    voice_path = result_path.with_name("speaker-voice-identification.json")
    try:
        voice = module.run_voice_identification(
            Path(sys.argv[1]), result_path, voice_path,
            profile_path=module.DEFAULT_PROFILE, model_dir=module.DEFAULT_SPEECHBRAIN_MODEL_DIR,
            yes_threshold=0.60, unsure_threshold=0.40, timeout=900,
        )
    except (OSError, RuntimeError, subprocess.TimeoutExpired):
        return
    finally:
        voice_path.unlink(missing_ok=True)
    verified = [entry["speaker"] for entry in voice["speakers"] if entry["label"] == "我"]
    if len(verified) == 1:
        turns["verified_self_speaker"] = verified[0]
        temporary = result_path.with_suffix(".tmp")
        temporary.write_text(json.dumps(turns, ensure_ascii=False), encoding="utf-8")
        temporary.chmod(0o600)
        temporary.replace(result_path)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"Speaker separation failed: {type(error).__name__}", file=sys.stderr)
        sys.exit(1)
