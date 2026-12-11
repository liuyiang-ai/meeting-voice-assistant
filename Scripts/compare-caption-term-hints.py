#!/usr/bin/env python3
"""Run a local A/B replay for Nemotron Mandarin speech-context hints."""

from __future__ import annotations

import importlib.util
import json
import math
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
PROFILE_SCRIPT = Path(__file__).with_name("compare-caption-contexts.py")
BACKEND_VERSION_PART = "NeMoCaption-v0.3.0"
TARGET_PHRASES = ["Python", "WebSocket", "Nemotron 3.5"]
POSITIVE_FIXTURE_ID = "mandarin_english_terms"
NEGATIVE_FIXTURE_ID = "mandarin_phonetic_negative"
MANDARIN_CONTROL_IDS = [
    "mandarin_long_continuous",
    "mandarin_natural_pause",
    "mandarin_short_pause",
    "mandarin_decimal_percent",
]
LATENCY_MILLISECONDS = 160
RIGHT_CONTEXT_FRAMES = 1
SUPPORTED_BOOSTS = {1.0, 2.0, 3.0}
BOOSTING_DISABLED_LOG_MARKER = "RNNT word boosting requested but no phrases could be tokenized"
OUTPUT_FILES = {"comparison.json", "no-hints.jsonl", "hints.jsonl"}
LOG_FILES = {"no-hints-server.log", "hints-server.log"}


def load_profile_module() -> Any:
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("caption_profile_helpers", PROFILE_SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load comparison helpers from {PROFILE_SCRIPT}.")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


profiles = load_profile_module()
replay = profiles.replay


def parse_args() -> Any:
    import argparse

    parser = argparse.ArgumentParser(
        description=(
            "Compare no speech hints with Python, WebSocket, and Nemotron 3.5 at a selected "
            "boost strength on the local 160 ms Nemotron profile."
        )
    )
    parser.add_argument(
        "--output",
        required=True,
        type=Path,
        help="New or empty output directory below the caller's current directory.",
    )
    parser.add_argument(
        "--model",
        type=Path,
        help="Nemotron Q8_0 GGUF to test; defaults to the single local NeMo cache model.",
    )
    parser.add_argument(
        "--boost",
        required=True,
        type=float,
        choices=sorted(SUPPORTED_BOOSTS),
        help="Supported experimental values: 1.0, 2.0, or 3.0.",
    )
    return parser.parse_args()


def selected_fixtures(data: dict[str, Any]) -> list[dict[str, Any]]:
    fixtures = {fixture["id"]: fixture for fixture in data["fixtures"]}
    required = [POSITIVE_FIXTURE_ID, NEGATIVE_FIXTURE_ID, *MANDARIN_CONTROL_IDS]
    missing = [fixture_id for fixture_id in required if fixture_id not in fixtures]
    if missing:
        raise replay.ReplayError(f"Required A/B fixtures are missing: {', '.join(missing)}.")

    chosen = [fixtures[fixture_id] for fixture_id in required]
    if any(fixture["language"] != "mandarinChinese" for fixture in chosen):
        raise replay.ReplayError("Every fixture in the term-hint experiment must be Mandarin.")

    positive_reference = replay.normalize_text(
        " ".join(item["text"] for item in fixtures[POSITIVE_FIXTURE_ID]["utterances"])
    )
    missing_positive_terms = [
        phrase for phrase in TARGET_PHRASES if replay.normalize_text(phrase) not in positive_reference
    ]
    if missing_positive_terms:
        raise replay.ReplayError(
            "The positive mixed-language fixture no longer contains all target phrases: "
            + ", ".join(missing_positive_terms)
        )

    negative_reference = replay.normalize_text(
        " ".join(item["text"] for item in fixtures[NEGATIVE_FIXTURE_ID]["utterances"])
    )
    present_negative_terms = [
        phrase for phrase in TARGET_PHRASES if replay.normalize_text(phrase) in negative_reference
    ]
    if present_negative_terms:
        raise replay.ReplayError(
            "The phonetic-negative authored reference contains target phrases: "
            + ", ".join(present_negative_terms)
        )
    return chosen


def validate_output_target(requested: Path) -> Path:
    caller_cwd = Path.cwd().resolve()
    requested = requested.expanduser()
    output = (requested if requested.is_absolute() else caller_cwd / requested).resolve()
    if output == caller_cwd or caller_cwd not in output.parents:
        raise replay.ReplayError(
            f"Output must be a directory below the caller's current directory ({caller_cwd}): {output}"
        )
    if output.exists():
        if not output.is_dir():
            raise replay.ReplayError(f"Output path is not a directory: {output}")
        unexpected = {entry.name for entry in output.iterdir()} - OUTPUT_FILES - {"logs"}
        if unexpected:
            raise replay.ReplayError(
                f"Refusing to overwrite unrelated output entries under {output}: "
                + ", ".join(sorted(unexpected))
            )
        for entry in output.iterdir():
            if entry.is_symlink():
                raise replay.ReplayError(f"Refusing to overwrite symlink in output path: {entry}")
            if entry.name == "logs":
                if not entry.is_dir():
                    raise replay.ReplayError(f"Output logs path is not a directory: {entry}")
                unexpected_logs = {child.name for child in entry.iterdir()} - LOG_FILES
                if unexpected_logs:
                    raise replay.ReplayError(
                        f"Refusing to overwrite unrelated log files under {entry}: "
                        + ", ".join(sorted(unexpected_logs))
                    )
                if any(child.is_symlink() or not child.is_file() for child in entry.iterdir()):
                    raise replay.ReplayError(f"Refusing to overwrite non-file log entries under {entry}.")
            elif not entry.is_file():
                raise replay.ReplayError(f"Refusing to overwrite non-file output entry: {entry}")
    return output


def target_term_checks(record: dict[str, Any]) -> list[dict[str, Any]]:
    reference = replay.normalize_text(record["fixture"]["referenceText"])
    actual = replay.normalize_text(record["recognition"]["finalText"])
    checks = []
    for phrase in TARGET_PHRASES:
        normalized = replay.normalize_text(phrase)
        reference_count = reference.count(normalized)
        transcript_count = actual.count(normalized)
        over_insertion_count = max(0, transcript_count - reference_count)
        checks.append(
            {
                "phrase": phrase,
                "referencePresent": reference_count > 0,
                "transcriptPresent": transcript_count > 0,
                "referenceOccurrenceCount": reference_count,
                "transcriptOccurrenceCount": transcript_count,
                "overInsertionCount": over_insertion_count,
                "exactMatch": reference_count > 0 and transcript_count == reference_count,
                "falseInsertion": over_insertion_count > 0,
            }
        )
    return checks


def write_jsonl_line(file: Any, value: dict[str, Any]) -> None:
    file.write(replay.json_line(value) + "\n")
    file.flush()


def reject_disabled_word_boosting_if_logged(log_path: Path) -> None:
    server_log = log_path.read_text(encoding="utf-8", errors="replace")
    if BOOSTING_DISABLED_LOG_MARKER in server_log:
        raise replay.ReplayError(
            "The pinned backend accepted speech_contexts but disabled RNNT word boosting "
            "because none of the phrases could be tokenized. This run cannot measure hint efficacy."
        )


def summarize_condition(records: list[dict[str, Any]]) -> dict[str, Any]:
    expected_matches = [
        check
        for record in records
        for check in record["comparison"]["targetTermChecks"]
        if check["referencePresent"]
    ]
    false_insertions = [
        {
            "fixtureID": record["fixture"]["id"],
            "phrase": check["phrase"],
            "expectedOccurrences": check["referenceOccurrenceCount"],
            "actualOccurrences": check["transcriptOccurrenceCount"],
            "extraOccurrences": check["overInsertionCount"],
        }
        for record in records
        for check in record["comparison"]["targetTermChecks"]
        if check["falseInsertion"]
    ]
    edit_distance = sum(record["comparison"]["editDistance"] for record in records)
    reference_characters = sum(
        record["comparison"]["referenceCharacterCount"] for record in records
    )
    first_draft_callbacks = [
        record["recognition"]["firstNonemptyDraftLatencySeconds"]
        for record in records
        if record["recognition"]["firstNonemptyDraftLatencySeconds"] is not None
    ]
    final_callbacks = [
        item["latencySeconds"]
        for record in records
        for item in record["recognition"]["utteranceEndToFinal"]
        if item["correspondence"] == "unique" and item["latencySeconds"] is not None
    ]
    return {
        "fixtureCount": len(records),
        "targetExactMatches": {
            "matched": sum(check["exactMatch"] for check in expected_matches),
            "expected": len(expected_matches),
            "checks": [
                {
                    "fixtureID": record["fixture"]["id"],
                    **check,
                }
                for record in records
                for check in record["comparison"]["targetTermChecks"]
                if check["referencePresent"]
            ],
        },
        "falseInsertions": {
            "count": len(false_insertions),
            "events": false_insertions,
        },
        "strictCER": {
            "editDistance": edit_distance,
            "referenceCharacters": reference_characters,
            "cer": edit_distance / reference_characters if reference_characters else None,
            "normalization": replay.NORMALIZATION_DESCRIPTION,
        },
        "callbackLatencySeconds": {
            "firstNonemptyDraft": {
                "sampleCount": len(first_draft_callbacks),
                "p50NearestRank": replay.nearest_rank(first_draft_callbacks, 50),
                "p95NearestRank": replay.nearest_rank(first_draft_callbacks, 95),
                "perFixture": {
                    record["fixture"]["id"]: record["recognition"]["firstNonemptyDraftLatencySeconds"]
                    for record in records
                },
            },
            "utteranceEndToFinal": {
                "sampleCount": len(final_callbacks),
                "p50NearestRank": replay.nearest_rank(final_callbacks, 50),
                "p95NearestRank": replay.nearest_rank(final_callbacks, 95),
            },
        },
    }


def run_condition(
    *,
    condition_id: str,
    speech_contexts: list[dict[str, Any]],
    selected: list[dict[str, Any]],
    prepared: dict[str, dict[str, Any]],
    binary: Path,
    backend: Path,
    model: Path,
    working: Path,
    output: Path,
) -> dict[str, Any]:
    log_path = output / "logs" / f"{condition_id}-server.log"
    jsonl_path = output / f"{condition_id}.jsonl"
    context_path = working / f"{condition_id}-speech-contexts.json"
    context_path.write_text(json.dumps(speech_contexts, ensure_ascii=False) + "\n", encoding="utf-8")
    log_path.parent.mkdir(parents=True, exist_ok=True)
    configuration = {
        **profiles.profile_configuration(
            LATENCY_MILLISECONDS, RIGHT_CONTEXT_FRAMES, backend, model, log_path
        ),
        "speechContexts": speech_contexts,
        "condition": condition_id,
    }
    process: subprocess.Popen[str] | None = None
    result: dict[str, Any] | None = None
    problem: Exception | None = None
    try:
        profiles.ensure_port_available()
        with jsonl_path.open("w", encoding="utf-8") as records_file:
            with log_path.open("w", encoding="utf-8", errors="replace") as server_log:
                try:
                    process = subprocess.Popen(
                        profiles.server_command(backend, model, RIGHT_CONTEXT_FRAMES),
                        cwd=ROOT,
                        stdout=server_log,
                        stderr=subprocess.STDOUT,
                        text=True,
                        close_fds=True,
                    )
                except OSError as error:
                    raise replay.ReplayError(f"Could not start pinned backend {backend}: {error}") from error

                profiles.wait_until_ready(process, log_path)
                records = []
                for fixture in selected:
                    if process.poll() is not None:
                        raise replay.ReplayError(
                            f"Owned backend exited during {fixture['id']} with status {process.returncode}."
                        )
                    item = prepared[fixture["id"]]
                    if profiles.pcm_sha256(item["wavePath"]) != item["inputPCMSHA256"]:
                        raise replay.ReplayError(f"Prepared PCM changed before replay for {fixture['id']}.")
                    record = replay.run_prepared_fixture(
                        binary,
                        fixture,
                        item["wavePath"],
                        item["manifestPath"],
                        item["manifest"],
                        input_pcm_sha256=item["inputPCMSHA256"],
                        speech_contexts_path=context_path,
                    )
                    record["configuration"] = configuration
                    record["comparison"]["targetTermChecks"] = target_term_checks(record)
                    records.append(record)
                    write_jsonl_line(records_file, record)
                    if speech_contexts:
                        reject_disabled_word_boosting_if_logged(log_path)

                if process.poll() is not None:
                    raise replay.ReplayError(
                        f"Owned backend exited after replay with status {process.returncode}."
                    )
                cleanup_error = profiles.stop_owned_process(process)
                if cleanup_error:
                    raise replay.ReplayError(cleanup_error)
                process = None
                server_log.flush()
                if speech_contexts:
                    reject_disabled_word_boosting_if_logged(log_path)
                log_evidence, mismatches = profiles.inspect_server_log(log_path, RIGHT_CONTEXT_FRAMES)
                if mismatches:
                    raise replay.ReplayError("; ".join(mismatches))
                aggregate = replay.aggregate_record(records)
                aggregate["configuration"] = {**configuration, "serverLogEvidence": log_evidence}
                aggregate["targetTermSummary"] = summarize_condition(records)
                write_jsonl_line(records_file, aggregate)
                result = {
                    "configuration": {**configuration, "serverLogEvidence": log_evidence},
                    "records": records,
                    "summary": summarize_condition(records),
                    "jsonl": str(jsonl_path),
                }
    except Exception as error:
        problem = error
    finally:
        cleanup_error = profiles.stop_owned_process(process) if process is not None else None

    if problem is not None or cleanup_error is not None:
        detail = str(problem) if problem is not None else "condition ended, but owned backend cleanup failed"
        cleanup_detail = f" Cleanup: {cleanup_error}" if cleanup_error else ""
        raise replay.ReplayError(
            f"{condition_id} failed: {detail}{cleanup_detail}. "
            f"Partial records, if any, remain in {jsonl_path}; server log: {log_path}"
        ) from problem
    if result is None:
        raise replay.ReplayError(f"{condition_id} ended without a comparison result.")
    return result


def main() -> int:
    try:
        arguments = parse_args()
        if not math.isfinite(arguments.boost) or arguments.boost not in SUPPORTED_BOOSTS:
            raise replay.ReplayError("Boost must be one of 1.0, 2.0, or 3.0.")
        if sys.platform != "darwin":
            raise replay.ReplayError("Caption comparison requires macOS /usr/bin/say and /usr/bin/afconvert.")

        backend = profiles.resolve_path(profiles.BACKEND_DEFAULT, "Pinned NeMo-Speech.cpp v0.3.0 backend")
        if BACKEND_VERSION_PART not in backend.parts or not os.access(backend, os.X_OK):
            raise replay.ReplayError(f"Pinned backend is missing, unexecutable, or not v0.3.0: {backend}")
        version = replay.run_command(
            [str(backend), "--version"], purpose="verifying the pinned backend version", timeout=10
        ).stdout.strip()
        if "0.3.0" not in version:
            raise replay.ReplayError(f"Pinned backend reports an unexpected version: {version!r}")
        model = (
            profiles.resolve_path(arguments.model, "Nemotron 3.5 Q8_0 GGUF")
            if arguments.model
            else profiles.discover_default_model()
        )
        if model.stat().st_size == 0:
            raise replay.ReplayError(f"Pinned Nemotron model is empty: {model}")

        profiles.ensure_port_available()
        output = validate_output_target(arguments.output)
        data = replay.load_fixture_data()
        selected = selected_fixtures(data)
        output.mkdir(parents=True, exist_ok=True)

        results: dict[str, Any] = {}
        with tempfile.TemporaryDirectory(prefix="caption-term-hints-") as temporary_directory:
            working = Path(temporary_directory)
            binary = replay.build_harness(working, build_app=False)
            prepared = profiles.prepare_fixtures(selected, working)
            conditions = [
                ("no-hints", []),
                ("hints", [{"phrases": TARGET_PHRASES, "boost": arguments.boost}]),
            ]
            for condition_id, speech_contexts in conditions:
                results[condition_id] = run_condition(
                    condition_id=condition_id,
                    speech_contexts=speech_contexts,
                    selected=selected,
                    prepared=prepared,
                    binary=binary,
                    backend=backend,
                    model=model,
                    working=working,
                    output=output,
                )
                for fixture_id, item in prepared.items():
                    if profiles.pcm_sha256(item["wavePath"]) != item["inputPCMSHA256"]:
                        raise replay.ReplayError(f"Prepared PCM changed after {condition_id}: {fixture_id}.")

        no_hints = {record["fixture"]["id"]: record for record in results["no-hints"]["records"]}
        hints = {record["fixture"]["id"]: record for record in results["hints"]["records"]}
        for fixture_id in no_hints:
            no_hash = no_hints[fixture_id]["fixture"].get("inputPCMSHA256")
            hints_hash = hints[fixture_id]["fixture"].get("inputPCMSHA256")
            prepared_hash = prepared[fixture_id]["inputPCMSHA256"]
            if not no_hash or no_hash != hints_hash or no_hash != prepared_hash:
                raise replay.ReplayError(f"A/B PCM SHA-256 mismatch for {fixture_id}.")

        comparison = {
            "schemaVersion": 1,
            "experiment": "Nemotron streaming speech-context hints",
            "speech": "All fixtures are synthetic macOS system TTS; no human-checked or real-meeting audio was evaluated.",
            "profile": {
                "targetLatencyMilliseconds": LATENCY_MILLISECONDS,
                "rnntRightContextArgument": RIGHT_CONTEXT_FRAMES,
                "expectedEncoderFrameMilliseconds": profiles.EXPECTED_ENCODER_FRAME_MS,
                "model": str(model),
                "backend": str(backend),
            },
            "conditions": results,
            "inputAudio": {
                "fixtureCount": len(prepared),
                "sha256ByFixture": {
                    fixture_id: item["inputPCMSHA256"] for fixture_id, item in prepared.items()
                },
                "reuse": "Each fixture was synthesized once and the same prepared WAVE and manifest were reused in both conditions.",
                "pairedHashesVerified": True,
            },
            "normalization": replay.NORMALIZATION_DESCRIPTION,
            "measurementLimitations": replay.MEASUREMENT_LIMITATIONS,
            "reproducibilityLimits": replay.REPRODUCIBILITY_NOTE,
        }
        report_path = output / "comparison.json"
        report_path.write_text(
            json.dumps(comparison, ensure_ascii=False, sort_keys=True, indent=2) + "\n",
            encoding="utf-8",
        )
        print(
            json.dumps(
                {
                    "comparison": str(report_path),
                    "pairedPCMHashesVerified": True,
                    "noHints": results["no-hints"]["summary"],
                    "hints": results["hints"]["summary"],
                },
                ensure_ascii=False,
                sort_keys=True,
            )
        )
        return 0
    except (replay.ReplayError, OSError, RuntimeError, ValueError) as error:
        print(f"caption term-hint comparison: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
