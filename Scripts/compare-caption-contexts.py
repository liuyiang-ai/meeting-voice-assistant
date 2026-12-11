#!/usr/bin/env python3
"""Compare Nemotron replay results at fixed streaming right-context profiles."""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import wave
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
REPLAY_PATH = Path(__file__).with_name("replay-captions.py")
BACKEND_DEFAULT = (
    Path.home()
    / "Library"
    / "Application Support"
    / "MeetingVoiceAssistant"
    / "NeMoCaption-v0.3.0"
    / "bin"
    / "nemo-speech"
)
READY_URL = "http://127.0.0.1:8080/ready"
HOST = "127.0.0.1"
PORT = 8080
MODEL_NAME = ".nemotron-3.5-asr-streaming-0.6b.q8_0.gguf"
ENDPOINTING_STOP_HISTORY_EOU_MS = 800
EXPECTED_ENCODER_FRAME_MS = 80
READY_TIMEOUT_SECONDS = 30.0
TERMINATE_TIMEOUT_SECONDS = 10.0
KILL_WAIT_TIMEOUT_SECONDS = 5.0
PROFILES = ((160, 1), (320, 3), (560, 6))


def load_replay_module() -> Any:
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("caption_replay_helpers", REPLAY_PATH)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load replay helpers from {REPLAY_PATH}.")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


replay = load_replay_module()


def parse_args(fixtures: list[dict[str, Any]]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Compare the same synthesized caption fixtures using Nemotron streaming right-context "
            "profiles for 160, 320, and 560 ms. Starts and stops only its own local backend process."
        )
    )
    parser.add_argument(
        "--output",
        required=True,
        type=Path,
        help="New or empty output directory under the caller's current working directory.",
    )
    parser.add_argument(
        "--backend",
        type=Path,
        help=f"Patched nemo-speech executable (default: {BACKEND_DEFAULT}).",
    )
    parser.add_argument(
        "--model",
        type=Path,
        help="Nemotron 3.5 0.6B Q8_0 GGUF file; defaults to the local NeMo cache, then the Hugging Face cache.",
    )
    parser.add_argument(
        "--fixture",
        choices=[fixture["id"] for fixture in fixtures],
        help="Run only this fixture for a smoke comparison (default: all fixtures in file order).",
    )
    return parser.parse_args()


def resolve_path(value: Path, purpose: str) -> Path:
    path = value.expanduser().resolve()
    if not path.is_file():
        raise replay.ReplayError(f"{purpose} is not a file: {path}")
    return path


def default_model_cache_root() -> Path:
    hub_cache = os.environ.get("HF_HUB_CACHE") or os.environ.get("HUGGINGFACE_HUB_CACHE")
    if hub_cache:
        return Path(hub_cache).expanduser()
    hf_home = os.environ.get("HF_HOME")
    if hf_home:
        return Path(hf_home).expanduser() / "hub"
    return Path.home() / ".cache" / "huggingface" / "hub"


def discover_default_model() -> Path:
    model_name = "nemotron-3.5-asr-streaming-0.6b.q8_0.gguf"
    nemo_cache = (
        Path.home() / "Library" / "Caches" / "NeMoSpeech" / "models" / "nvidia"
        / "nemotron-3.5-asr-streaming-0.6b"
    )
    native_candidates = {path.resolve() for path in nemo_cache.glob(f"*/{model_name}") if path.is_file()}
    if len(native_candidates) == 1:
        return next(iter(native_candidates))
    if len(native_candidates) > 1:
        raise replay.ReplayError(f"Found multiple local NeMo models under {nemo_cache}. Pass --model.")

    cache_root = default_model_cache_root()
    candidates: dict[Path, Path] = {}
    if cache_root.is_dir():
        for repository in cache_root.glob("models--*"):
            if "nemotron" not in repository.name.casefold():
                continue
            for snapshot in (repository / "snapshots").glob("*"):
                for path in snapshot.glob(model_name):
                    resolved = path.resolve()
                    if resolved.is_file():
                        candidates[resolved] = resolved
    if len(candidates) == 1:
        return next(iter(candidates.values()))
    if not candidates:
        reason = "No matching Nemotron 3.5 streaming 0.6B Q8_0 GGUF file was found"
    else:
        reason = f"Found {len(candidates)} matching Nemotron cache files"
    raise replay.ReplayError(
        f"{reason} under {nemo_cache} or {cache_root}. Pass the exact local GGUF file with --model."
    )


def prepare_output_directory(requested: Path) -> Path:
    caller_cwd = Path.cwd().resolve()
    requested = requested.expanduser()
    if not requested.is_absolute():
        requested = caller_cwd / requested
    output = requested.resolve()
    if output == caller_cwd or caller_cwd not in output.parents:
        raise replay.ReplayError(
            f"Output must be a directory below the caller's current directory ({caller_cwd}): {output}"
        )
    if output.exists():
        if not output.is_dir():
            raise replay.ReplayError(f"Output path is not a directory: {output}")
        if any(output.iterdir()):
            raise replay.ReplayError(f"Refusing to overwrite non-empty output directory: {output}")
    else:
        output.mkdir(parents=True)
    return output


def ensure_port_available() -> None:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener_check:
        listener_check.settimeout(0.5)
        if listener_check.connect_ex((HOST, PORT)) == 0:
            raise replay.ReplayError(f"{HOST}:{PORT} is occupied; comparison refused without stopping the existing process")
    probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        # The previous profile can leave a closed connection in TCP TIME_WAIT.
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        probe.bind((HOST, PORT))
    except OSError as error:
        raise replay.ReplayError(
            f"Cannot bind {HOST}:{PORT}; comparison refused without stopping the existing process ({error})"
        ) from error
    finally:
        probe.close()


def pcm_sha256(wave_path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with wave.open(str(wave_path), "rb") as audio_file:
            properties = (
                audio_file.getnchannels(),
                audio_file.getsampwidth(),
                audio_file.getframerate(),
                audio_file.getcomptype(),
            )
            if properties != (1, 2, replay.SAMPLE_RATE, "NONE"):
                raise replay.ReplayError(
                    f"Prepared WAV {wave_path} has format {properties}; expected mono 16-bit PCM at "
                    f"{replay.SAMPLE_RATE} Hz."
                )
            while chunk := audio_file.readframes(65_536):
                digest.update(chunk)
    except (wave.Error, OSError) as error:
        raise replay.ReplayError(f"Could not hash PCM samples in {wave_path}: {error}") from error
    return digest.hexdigest()


def prepare_fixtures(
    fixtures: list[dict[str, Any]], directory: Path
) -> dict[str, dict[str, Any]]:
    prepared: dict[str, dict[str, Any]] = {}
    for fixture in fixtures:
        wave_path, manifest = replay.synthesize_fixture(fixture, directory)
        manifest_path = directory / f"{fixture['id']}.json"
        with manifest_path.open("w", encoding="utf-8") as manifest_file:
            json.dump(manifest, manifest_file, ensure_ascii=False, sort_keys=True)
            manifest_file.write("\n")
        prepared[fixture["id"]] = {
            "fixture": fixture,
            "wavePath": wave_path,
            "manifest": manifest,
            "manifestPath": manifest_path,
            "inputPCMSHA256": pcm_sha256(wave_path),
        }
    return prepared


def server_command(backend: Path, model: Path, right_context: int) -> list[str]:
    return [
        str(backend),
        "serve",
        "--host",
        HOST,
        "--port",
        str(PORT),
        "--asr-model",
        str(model),
        "--asr.model.name",
        MODEL_NAME,
        "--asr.endpointing.enable=true",
        "--asr.endpointing.stop_history_eou_ms",
        str(ENDPOINTING_STOP_HISTORY_EOU_MS),
        "--asr.streaming.rnnt_right_context",
        str(right_context),
        "--no-ui",
    ]


def wait_until_ready(process: subprocess.Popen[str], log_path: Path) -> None:
    class RejectRedirects(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, request: Any, response: Any, code: int, message: str, headers: Any, new_url: str) -> None:
            return None

    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), RejectRedirects())
    deadline = time.monotonic() + READY_TIMEOUT_SECONDS
    last_problem = "no response"
    while time.monotonic() < deadline:
        return_code = process.poll()
        if return_code is not None:
            raise replay.ReplayError(
                f"Backend exited with status {return_code} before readiness; server log: {log_path}"
            )
        try:
            with opener.open(READY_URL, timeout=1.0) as response:
                if 200 <= response.status < 300:
                    if process.poll() is None:
                        return
                    raise replay.ReplayError(
                        f"Backend exited immediately after readiness; server log: {log_path}"
                    )
                last_problem = f"HTTP {response.status}"
        except urllib.error.HTTPError as error:
            last_problem = f"HTTP {error.code}"
        except (urllib.error.URLError, TimeoutError, OSError) as error:
            last_problem = str(getattr(error, "reason", error))
        time.sleep(0.25)
    if process.poll() is not None:
        raise replay.ReplayError(
            f"Backend exited before readiness; server log: {log_path}"
        )
    raise replay.ReplayError(
        f"Backend did not become ready at {READY_URL} within {READY_TIMEOUT_SECONDS:g}s "
        f"(last response: {last_problem}); server log: {log_path}"
    )


def stop_owned_process(process: subprocess.Popen[str]) -> str | None:
    if process.poll() is not None:
        return None
    try:
        process.terminate()
        process.wait(timeout=TERMINATE_TIMEOUT_SECONDS)
        return None
    except subprocess.TimeoutExpired:
        try:
            process.kill()
            process.wait(timeout=KILL_WAIT_TIMEOUT_SECONDS)
            return None
        except subprocess.TimeoutExpired:
            return (
                f"Owned backend process {process.pid} did not exit after terminate and kill; "
                "it is the only process this CLI signaled."
            )
        except OSError as error:
            if process.poll() is not None:
                process.wait()
                return None
            return f"Could not stop owned backend process {process.pid}: {error}"
    except OSError as error:
        if process.poll() is not None:
            process.wait()
            return None
        return f"Could not terminate owned backend process {process.pid}: {error}"


STREAM_GEOMETRY_RE = re.compile(
    r"mode=streaming head=rnnt left=(?P<left>\d+) center=(?P<center>\d+) "
    r"right=(?P<right>\d+) attention=(?P<attention>\d+) encoder-frames step=(?P<step>\d+)ms"
)


def inspect_server_log(log_path: Path, expected_right_context: int) -> tuple[dict[str, Any], list[str]]:
    try:
        lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError as error:
        raise replay.ReplayError(f"Could not read server log {log_path}: {error}") from error

    expected_step = EXPECTED_ENCODER_FRAME_MS * (expected_right_context + 1)
    observations = []
    for line in lines:
        match = STREAM_GEOMETRY_RE.search(line)
        if match:
            observations.append({
                "rightContextFrames": int(match["right"]),
                "decodeStepMilliseconds": int(match["step"]),
                "rawLine": line,
            })

    mismatches = []
    if not observations:
        mismatches.append("No RNNT streaming geometry in server log")
    for value in observations:
        if (value["rightContextFrames"], value["decodeStepMilliseconds"]) != (expected_right_context, expected_step):
            mismatches.append(f"Expected right={expected_right_context}, step={expected_step}ms: {value['rawLine']}")

    evidence = {
        "logPath": str(log_path),
        "rawEvidenceLines": [value["rawLine"] for value in observations],
        "expectedRightContextFrames": expected_right_context,
        "expectedDecodeStepMilliseconds": expected_step,
        "observations": observations,
        "status": "mismatch" if mismatches else "matched",
    }
    return evidence, mismatches


def profile_configuration(
    latency_ms: int, right_context: int, backend: Path, model: Path, log_path: Path
) -> dict[str, Any]:
    return {
        "targetLatencyMilliseconds": latency_ms,
        "rnntRightContextArgument": right_context,
        "expectedEffectiveRightContextSteps": right_context + 1,
        "expectedEncoderFrameMilliseconds": EXPECTED_ENCODER_FRAME_MS,
        "effectiveContextMilliseconds": EXPECTED_ENCODER_FRAME_MS * (right_context + 1),
        "backend": str(backend),
        "model": str(model),
        "modelName": MODEL_NAME,
        "host": HOST,
        "port": PORT,
        "endpointingEnabled": True,
        "stopHistoryEouMilliseconds": ENDPOINTING_STOP_HISTORY_EOU_MS,
        "serverLog": str(log_path),
    }


def percentile_summary(values: list[float]) -> dict[str, Any]:
    return {
        "sampleCount": len(values),
        "p50NearestRank": replay.nearest_rank(values, 50),
        "p95NearestRank": replay.nearest_rank(values, 95),
    }


def final_counts_for_fixture(record: dict[str, Any]) -> dict[str, int]:
    timings = record["recognition"]["finalSegmentTiming"]
    return {
        "finalSegmentCount": len(timings),
        "finalBeforeEofCount": sum(entry["relativeToEOF"] == "before" for entry in timings),
        "finalAtEofCount": sum(entry["relativeToEOF"] == "at" for entry in timings),
        "finalAfterEofCount": sum(entry["relativeToEOF"] == "after" for entry in timings),
    }


def summarize_profile(
    latency_ms: int,
    right_context: int,
    records: list[dict[str, Any]],
    configuration: dict[str, Any],
    log_evidence: dict[str, Any],
) -> dict[str, Any]:
    by_id = {record["fixture"]["id"]: record for record in records}
    first_drafts = [
        record["recognition"]["firstNonemptyDraftLatencySeconds"]
        for record in records
        if record["recognition"]["firstNonemptyDraftLatencySeconds"] is not None
    ]
    speech_stalls = [
        record["recognition"]["longestDraftUpdateStallDuringSpeechSeconds"] for record in records
    ]
    ending_latencies: list[float] = []
    all_utterance_final_latencies: list[float] = []
    for record in records:
        utterance_latencies = record["recognition"]["utteranceEndToFinal"]
        if utterance_latencies:
            ending = utterance_latencies[-1]
            if ending["correspondence"] == "unique" and ending["latencySeconds"] is not None:
                ending_latencies.append(ending["latencySeconds"])
        all_utterance_final_latencies.extend(
            entry["latencySeconds"]
            for entry in utterance_latencies
            if entry["correspondence"] == "unique" and entry["latencySeconds"] is not None
        )

    total_edits = sum(record["comparison"]["editDistance"] for record in records)
    total_reference_characters = sum(
        record["comparison"]["referenceCharacterCount"] for record in records
    )
    mixed_terms = by_id.get("mandarin_english_terms")
    mixed_checks = mixed_terms["comparison"]["phraseChecks"] if mixed_terms else []
    natural_pause = by_id.get("mandarin_natural_pause")
    short_pause = by_id.get("mandarin_short_pause")
    stop_tail = by_id.get("english_stop_tail")
    stop_tail_checks = stop_tail["comparison"]["phraseChecks"] if stop_tail else []
    stop_tail_text = stop_tail["recognition"]["finalText"] if stop_tail else ""
    stop_anchor = "Stop"

    return {
        "targetLatencyMilliseconds": latency_ms,
        "rnntRightContextArgument": right_context,
        "configuration": {**configuration, "serverLogEvidence": log_evidence},
        "fixtureCount": len(records),
        "metrics": {
            "firstDraftLatencySeconds": percentile_summary(first_drafts),
            "endingLatencySeconds": {
                "definition": "last utterance end to its uniquely matched final callback per fixture",
                **percentile_summary(ending_latencies),
            },
            "speechStallSeconds": percentile_summary(speech_stalls),
            "allUniqueUtteranceEndToFinalSeconds": percentile_summary(all_utterance_final_latencies),
            "characterErrorRate": {
                "numeratorEditDistance": total_edits,
                "denominatorReferenceCharacters": total_reference_characters,
                "cer": total_edits / total_reference_characters if total_reference_characters else None,
            },
            "exactMixedTermMatches": {
                "matchedCount": sum(bool(item["matched"]) for item in mixed_checks),
                "termCount": len(mixed_checks),
                "checks": mixed_checks,
            },
            "pauseFinalCounts": {
                "naturalPause": final_counts_for_fixture(natural_pause) if natural_pause else None,
                "shortPause": final_counts_for_fixture(short_pause) if short_pause else None,
            },
            "stopTailChecks": {
                "phraseChecks": stop_tail_checks,
                "finalTranscriptEndsWithStop": (
                    replay.normalize_text(stop_tail_text).endswith(replay.normalize_text(stop_anchor))
                    if stop_tail
                    else None
                ),
                "finalTranscript": stop_tail_text,
            },
        },
    }


def write_jsonl_line(file: Any, value: dict[str, Any]) -> None:
    file.write(replay.json_line(value) + "\n")
    file.flush()


def run_profile(
    latency_ms: int,
    right_context: int,
    selected: list[dict[str, Any]],
    prepared: dict[str, dict[str, Any]],
    backend: Path,
    model: Path,
    binary: Path,
    output: Path,
) -> dict[str, Any]:
    profile_id = f"profile-{latency_ms}ms-r{right_context}"
    log_path = output / "logs" / f"{profile_id}-server.log"
    jsonl_path = output / f"{profile_id}.jsonl"
    log_path.parent.mkdir(parents=True, exist_ok=True)
    configuration = profile_configuration(latency_ms, right_context, backend, model, log_path)
    command = server_command(backend, model, right_context)
    process: subprocess.Popen[str] | None = None
    profile_result: dict[str, Any] | None = None
    problem: Exception | None = None
    try:
        with jsonl_path.open("w", encoding="utf-8") as records_file:
            try:
                ensure_port_available()
            except replay.ReplayError as error:
                log_path.write_text(
                    f"No backend started: {error}\n", encoding="utf-8"
                )
                raise

            with log_path.open("w", encoding="utf-8", errors="replace") as server_log:
                try:
                    process = subprocess.Popen(
                        command,
                        cwd=ROOT,
                        stdout=server_log,
                        stderr=subprocess.STDOUT,
                        text=True,
                        close_fds=True,
                    )
                except OSError as error:
                    server_log.write(f"Could not start backend: {error}\n")
                    server_log.flush()
                    raise replay.ReplayError(
                        f"Could not start backend executable {backend}: {error}"
                    ) from error

                wait_until_ready(process, log_path)
                records: list[dict[str, Any]] = []
                for fixture in selected:
                    if process.poll() is not None:
                        raise replay.ReplayError(
                            f"Backend exited during {fixture['id']} with status {process.returncode}."
                        )
                    item = prepared[fixture["id"]]
                    record = replay.run_prepared_fixture(
                        binary,
                        fixture,
                        item["wavePath"],
                        item["manifestPath"],
                        item["manifest"],
                        input_pcm_sha256=item["inputPCMSHA256"],
                    )
                    record["configuration"] = configuration
                    records.append(record)
                    write_jsonl_line(records_file, record)
                    sys.stdout.write(replay.json_line(record) + "\n")
                    sys.stdout.flush()

                if process.poll() is not None:
                    raise replay.ReplayError(
                        f"Backend exited after replay with status {process.returncode}."
                    )
                cleanup_error = stop_owned_process(process)
                if cleanup_error:
                    raise replay.ReplayError(cleanup_error)
                process = None
                server_log.flush()
                log_evidence, mismatches = inspect_server_log(log_path, right_context)
                if mismatches:
                    raw_lines = log_evidence["rawEvidenceLines"]
                    raw_excerpt = json.dumps(raw_lines, ensure_ascii=False)
                    raise replay.ReplayError(
                        "; ".join(mismatches)
                        + f". Raw relevant log lines: {raw_excerpt}. Full server log: {log_path}"
                    )

                aggregate = replay.aggregate_record(records)
                aggregate["configuration"] = {**configuration, "serverLogEvidence": log_evidence}
                aggregate["targetLatencyMilliseconds"] = latency_ms
                aggregate["rnntRightContextArgument"] = right_context
                write_jsonl_line(records_file, aggregate)
                profile_result = summarize_profile(
                    latency_ms, right_context, records, configuration, log_evidence
                )

    except Exception as error:
        problem = error
    finally:
        cleanup_error = stop_owned_process(process) if process is not None else None

    if problem is not None or cleanup_error is not None:
        detail = str(problem) if problem is not None else "profile ran, but backend cleanup failed"
        cleanup_detail = f" Cleanup: {cleanup_error}" if cleanup_error else ""
        raise replay.ReplayError(
            f"{profile_id} failed: {detail}{cleanup_detail}. "
            f"Completed fixture records, if any, remain in {jsonl_path}; server log: {log_path}"
        ) from problem
    if profile_result is None:
        raise replay.ReplayError(
            f"{profile_id} ended without a result; inspect {jsonl_path} and {log_path}."
        )
    return profile_result


def main() -> int:
    try:
        data = replay.load_fixture_data()
        arguments = parse_args(data["fixtures"])
        selected = (
            [fixture for fixture in data["fixtures"] if fixture["id"] == arguments.fixture]
            if arguments.fixture
            else data["fixtures"]
        )
        if sys.platform != "darwin":
            raise replay.ReplayError("Caption comparison requires macOS /usr/bin/say and /usr/bin/afconvert.")
        backend = resolve_path(arguments.backend or BACKEND_DEFAULT, "Backend executable")
        if not os.access(backend, os.X_OK):
            raise replay.ReplayError(f"Backend is not executable: {backend}")
        model = resolve_path(arguments.model, "Model file") if arguments.model else discover_default_model()
        output = prepare_output_directory(arguments.output)
        ensure_port_available()

        results: list[dict[str, Any]] = []
        with tempfile.TemporaryDirectory(prefix="caption-context-compare-") as temporary_directory:
            working = Path(temporary_directory)
            binary = replay.build_harness(working)
            prepared = prepare_fixtures(selected, working)
            for latency_ms, right_context in PROFILES:
                profile_result = run_profile(
                    latency_ms,
                    right_context,
                    selected,
                    prepared,
                    backend,
                    model,
                    binary,
                    output,
                )
                results.append(profile_result)

        comparison = {
            "schemaVersion": 1,
            "profiles": results,
            "inputAudio": {
                "fixtureCount": len(selected),
                "sha256ByFixture": {
                    fixture_id: item["inputPCMSHA256"] for fixture_id, item in prepared.items()
                },
                "reuse": "The same prepared WAVE and manifest were passed to all profiles.",
            },
            "percentileMethod": "nearest rank: sorted[ceil(p * n) - 1]",
            "normalization": replay.NORMALIZATION_DESCRIPTION,
            "measurementLimitations": replay.MEASUREMENT_LIMITATIONS,
            "reproducibilityLimits": replay.REPRODUCIBILITY_NOTE,
        }
        report_path = output / "comparison.json"
        try:
            report_path.write_text(
                json.dumps(comparison, ensure_ascii=False, sort_keys=True, indent=2) + "\n",
                encoding="utf-8",
            )
        except OSError as error:
            raise replay.ReplayError(f"Could not write comparison summary {report_path}: {error}") from error
        sys.stdout.write(json.dumps(comparison, ensure_ascii=False, sort_keys=True) + "\n")
        return 0
    except (replay.ReplayError, OSError, RuntimeError, ValueError) as error:
        print(f"caption context comparison: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
