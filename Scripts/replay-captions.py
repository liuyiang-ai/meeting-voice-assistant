#!/usr/bin/env python3
"""Replay fixed synthesized fixtures through the production caption recognizer."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import platform
import subprocess
import sys
import tempfile
import unicodedata
import urllib.error
import urllib.request
import wave
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
FIXTURE_PATH = Path(__file__).with_name("caption-replay-fixtures.json")
RECOGNIZER_PATH = ROOT / "Sources" / "MeetingVoiceAssistant" / "NemotronSpeechRecognizer.swift"
HARNESS_PATH = Path(__file__).with_name("CaptionReplay.swift")
READY_URL = "http://127.0.0.1:8080/ready"
SAMPLE_RATE = 16_000
FRAME_SAMPLES = 1_600
FRAME_BUFFER_CAPACITY = 16
FIXTURE_PROCESS_TIMEOUT_SECONDS = 120
COMMAND_TIMEOUT_SECONDS = 90
NORMALIZATION_DESCRIPTION = "NFKC, casefold, remove whitespace; preserve punctuation"
SPEECH_INTERVAL_DESCRIPTION = (
    "Each interval spans one synthesized utterance WAV and excludes inserted silence. "
    "System voices can include unmarked leading or trailing silence, so exact speech boundaries are estimates."
)
REPRODUCIBILITY_NOTE = (
    "Audio is synthesized at runtime with the recorded macOS system voice and rate. Voice assets and rendered "
    "durations can change across macOS versions; exact speech boundaries are not guaranteed."
)
MEASUREMENT_LIMITATIONS = (
    "Latency ends at production recognizer callbacks; it does not measure subtitle UI rendering or screen paint."
)


class ReplayError(Exception):
    pass


def normalize_text(value: str) -> str:
    normalized = unicodedata.normalize("NFKC", value).casefold()
    return "".join(character for character in normalized if not character.isspace())


def character_edit_distance(reference: str, actual: str) -> int:
    """Levenshtein distance over normalized Unicode code points."""
    if len(reference) < len(actual):
        reference, actual = actual, reference
    previous = list(range(len(actual) + 1))
    for ref_index, ref_character in enumerate(reference, start=1):
        current = [ref_index]
        for actual_index, actual_character in enumerate(actual, start=1):
            current.append(
                min(
                    current[-1] + 1,
                    previous[actual_index] + 1,
                    previous[actual_index - 1] + (ref_character != actual_character),
                )
            )
        previous = current
    return previous[-1]


def run_command(
    command: list[str],
    *,
    purpose: str,
    timeout: float,
    cwd: Path | None = None,
) -> subprocess.CompletedProcess[str]:
    try:
        result = subprocess.run(
            command,
            cwd=cwd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError as error:
        raise ReplayError(f"Required command for {purpose} was not found: {command[0]}") from error
    except subprocess.TimeoutExpired as error:
        raise ReplayError(f"Command timed out during {purpose} after {timeout:g}s.") from error
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        if len(detail) > 2_000:
            detail = detail[-2_000:]
        suffix = f" Details: {detail}" if detail else ""
        raise ReplayError(f"Command failed during {purpose} (exit {result.returncode}).{suffix}")
    return result


def check_backend_ready() -> None:
    try:
        direct_opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with direct_opener.open(READY_URL, timeout=2.0) as response:
            status = response.status
    except urllib.error.HTTPError as error:
        raise ReplayError(
            f"Caption service is not ready: GET {READY_URL} returned HTTP {error.code}. "
            "Start the NeMo caption service with the existing Scripts/nemo-caption-backend.sh "
            "serve workflow; replay-captions.py does not start services."
        ) from error
    except (urllib.error.URLError, TimeoutError, OSError) as error:
        reason = getattr(error, "reason", error)
        raise ReplayError(
            f"Caption service is not ready at {READY_URL} ({reason}). Start the NeMo caption service "
            "with the existing Scripts/nemo-caption-backend.sh serve workflow; "
            "replay-captions.py does not start services."
        ) from error
    if not 200 <= status < 300:
        raise ReplayError(
            f"Caption service is not ready: GET {READY_URL} returned HTTP {status}. "
            "Start the NeMo caption service with the existing Scripts/nemo-caption-backend.sh "
            "serve workflow; replay-captions.py does not start services."
        )


def load_fixture_data() -> dict[str, Any]:
    try:
        with FIXTURE_PATH.open("r", encoding="utf-8") as fixture_file:
            data = json.load(fixture_file)
    except (OSError, json.JSONDecodeError) as error:
        raise ReplayError(f"Could not read fixture definitions from {FIXTURE_PATH}: {error}") from error
    if data.get("schemaVersion") != 1 or not isinstance(data.get("fixtures"), list):
        raise ReplayError("Fixture definitions must use schemaVersion 1 and contain a fixtures list.")
    identifiers = [fixture.get("id") for fixture in data["fixtures"]]
    if len(identifiers) < 5 or len(set(identifiers)) != len(identifiers):
        raise ReplayError("Fixture definitions must contain at least five uniquely named cases.")
    for fixture in data["fixtures"]:
        if (
            not fixture.get("id")
            or fixture.get("language") not in {"mandarinChinese", "english"}
            or not fixture.get("voice")
            or not isinstance(fixture.get("rate"), int)
            or not fixture.get("utterances")
            or any(not item.get("text") or not item.get("anchor") for item in fixture["utterances"])
        ):
            raise ReplayError(f"Fixture {fixture.get('id', '<unknown>')} is missing a required field.")
        pauses = fixture.get("pauseAfterUtteranceSeconds", [])
        if len(pauses) != len(fixture["utterances"]) - 1 or any(float(value) < 0 for value in pauses):
            raise ReplayError(f"Fixture {fixture['id']} must define one nonnegative pause between utterances.")
    return data


def synthesize_utterance(
    text: str,
    voice: str,
    rate: int,
    directory: Path,
    fixture_id: str,
    utterance_index: int,
) -> tuple[bytes, int]:
    with tempfile.NamedTemporaryFile(
        prefix=f"{fixture_id}-{utterance_index}-", suffix=".aiff", dir=directory, delete=False
    ) as aiff_file:
        aiff_path = Path(aiff_file.name)
    with tempfile.NamedTemporaryFile(
        prefix=f"{fixture_id}-{utterance_index}-", suffix=".wav", dir=directory, delete=False
    ) as wave_file:
        wave_path = Path(wave_file.name)
    try:
        run_command(
            ["/usr/bin/say", "-v", voice, "-r", str(rate), "-o", str(aiff_path), "--", text],
            purpose=f"synthesizing fixture {fixture_id}",
            timeout=COMMAND_TIMEOUT_SECONDS,
        )
        run_command(
            ["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff_path), str(wave_path)],
            purpose=f"converting fixture {fixture_id} to 16 kHz mono PCM",
            timeout=COMMAND_TIMEOUT_SECONDS,
        )
        try:
            with wave.open(str(wave_path), "rb") as audio_file:
                properties = (
                    audio_file.getnchannels(),
                    audio_file.getsampwidth(),
                    audio_file.getframerate(),
                    audio_file.getcomptype(),
                )
                frame_count = audio_file.getnframes()
                pcm = audio_file.readframes(frame_count)
        except (wave.Error, OSError) as error:
            raise ReplayError(f"Could not read synthesized WAV for fixture {fixture_id}: {error}") from error
        if properties != (1, 2, SAMPLE_RATE, "NONE"):
            raise ReplayError(
                f"Synthesized WAV for fixture {fixture_id} has format {properties}; "
                "expected mono, 16-bit, 16 kHz uncompressed PCM."
            )
        if frame_count <= 0 or len(pcm) != frame_count * 2:
            raise ReplayError(f"Synthesized WAV for fixture {fixture_id} contains no complete PCM frames.")
        return pcm, frame_count
    finally:
        aiff_path.unlink(missing_ok=True)
        wave_path.unlink(missing_ok=True)


def synthesize_fixture(fixture: dict[str, Any], directory: Path) -> tuple[Path, dict[str, Any]]:
    pcm_parts: list[bytes] = []
    intervals: list[dict[str, int]] = []
    current_sample = 0
    pauses = fixture.get("pauseAfterUtteranceSeconds", [])
    for index, utterance in enumerate(fixture["utterances"]):
        pcm, sample_count = synthesize_utterance(
            utterance["text"], fixture["voice"], fixture["rate"], directory, fixture["id"], index
        )
        start_sample = current_sample
        pcm_parts.append(pcm)
        current_sample += sample_count
        intervals.append(
            {"utteranceIndex": index, "startSample": start_sample, "endSample": current_sample}
        )
        if index < len(pauses):
            pause_samples = round(float(pauses[index]) * SAMPLE_RATE)
            pcm_parts.append(b"\0\0" * pause_samples)
            current_sample += pause_samples

    wave_path = directory / f"{fixture['id']}.wav"
    with wave.open(str(wave_path), "wb") as audio_file:
        audio_file.setnchannels(1)
        audio_file.setsampwidth(2)
        audio_file.setframerate(SAMPLE_RATE)
        audio_file.writeframes(b"".join(pcm_parts))

    duration = current_sample / SAMPLE_RATE
    strict_duration = fixture.get("mustExceedAudioDurationSeconds")
    if strict_duration is not None and duration <= float(strict_duration):
        raise ReplayError(
            f"Fixture {fixture['id']} synthesized to {duration:.3f}s; it must exceed "
            f"{float(strict_duration):g}s at the selected system voice and rate."
        )
    manifest = {
        "id": fixture["id"],
        "language": fixture["language"],
        "audioSampleCount": current_sample,
        "audioDurationSeconds": duration,
        "utterances": fixture["utterances"],
        "speechIntervals": intervals,
    }
    return wave_path, manifest


def build_harness(directory: Path, *, build_app: bool = True) -> Path:
    if build_app:
        run_command(
            ["swift", "build", "--product", "MeetingVoiceAssistant"],
            purpose="building the production app modules needed by the replay harness",
            timeout=300,
            cwd=ROOT,
        )
    bin_output = run_command(
        ["swift", "build", "--show-bin-path"],
        purpose="locating Swift package build products",
        timeout=60,
        cwd=ROOT,
    ).stdout.strip()
    if not bin_output:
        raise ReplayError("swift build --show-bin-path returned an empty path.")
    bin_path = Path(bin_output.splitlines()[-1]).expanduser()
    module_path = bin_path / "Modules"
    object_files = sorted((bin_path / "MeetingCore.build").glob("*.swift.o"))
    object_files += sorted((bin_path / "MeetingCapture.build").glob("*.swift.o"))
    if not module_path.is_dir() or not object_files:
        raise ReplayError(
            f"Expected Swift modules and MeetingCore/MeetingCapture object files under {bin_path}."
        )

    binary_path = directory / "caption-replay"
    command = [
        "swiftc",
        "-swift-version",
        "6",
        "-I",
        str(module_path),
        str(HARNESS_PATH),
        str(HARNESS_PATH.with_name("CaptionPipelineReplay.swift")),
        str(RECOGNIZER_PATH),
        *(str(ROOT / "Sources" / "MeetingVoiceAssistant" / name) for name in (
            "CaptionSentenceAssembler.swift", "CaptionReadingRows.swift", "SubtitleStore.swift", "SubtitleTranslationClient.swift",
            "HySubtitleTranslator.swift",
            "WhisperCorrectionController.swift", "WhisperInferenceClient.swift", "MeetingArchive.swift", "MeetingResearchClient.swift",
            "MeetingSpeakerSeparation.swift", "OwnedChildProcess.swift", "MeetingNoteExport.swift",
        )),
        *(str(path) for path in object_files),
        "-o",
        str(binary_path),
    ]
    run_command(
        command,
        purpose="compiling the temporary Swift replay harness",
        timeout=180,
        cwd=ROOT,
    )
    return binary_path


def speech_active_stall(draft_times: list[float], intervals: list[dict[str, int]]) -> float:
    active_offset = 0.0
    active_points: list[float] = []
    for interval in intervals:
        start = interval["startSample"] / SAMPLE_RATE
        end = interval["endSample"] / SAMPLE_RATE
        active_points.extend((active_offset, active_offset + (end - start)))
        for timestamp in draft_times:
            if start <= timestamp <= end:
                active_points.append(active_offset + timestamp - start)
        active_offset += end - start
    active_points = sorted(set(active_points))
    return max((later - earlier for earlier, later in zip(active_points, active_points[1:])), default=0.0)


def unique_utterance_final_latencies(
    utterances: list[dict[str, str]], intervals: list[dict[str, int]], final_segments: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    normalized_anchors = [normalize_text(utterance["anchor"]) for utterance in utterances]
    matches: list[list[int]] = []
    for anchor in normalized_anchors:
        matches.append(
            [
                index
                for index, segment in enumerate(final_segments)
                if anchor and anchor in normalize_text(segment["text"])
            ]
        )
    final_reference_counts: dict[int, int] = {}
    for candidates in matches:
        if len(candidates) == 1:
            final_reference_counts[candidates[0]] = final_reference_counts.get(candidates[0], 0) + 1

    result: list[dict[str, Any]] = []
    for index, utterance in enumerate(utterances):
        candidates = matches[index]
        unique = len(candidates) == 1 and final_reference_counts.get(candidates[0]) == 1
        interval_end = intervals[index]["endSample"] / SAMPLE_RATE
        matched_final = candidates[0] if unique else None
        callback_time = final_segments[matched_final]["elapsedSeconds"] if matched_final is not None else None
        result.append(
            {
                "utteranceIndex": index,
                "anchorPhrase": utterance["anchor"],
                "utteranceEndSeconds": interval_end,
                "finalSegmentIndex": matched_final,
                "finalCallbackElapsedSeconds": callback_time,
                "latencySeconds": callback_time - interval_end if callback_time is not None else None,
                "correspondence": "unique" if unique else "missing_or_ambiguous",
            }
        )
    return result


def make_fixture_record(
    fixture: dict[str, Any], manifest: dict[str, Any], harness_result: dict[str, Any]
) -> tuple[dict[str, Any], int, int]:
    expected_text = " ".join(utterance["text"] for utterance in fixture["utterances"])
    final_text = harness_result["finalText"]
    normalized_reference = normalize_text(expected_text)
    normalized_final = normalize_text(final_text)
    edits = character_edit_distance(normalized_reference, normalized_final)
    reference_count = len(normalized_reference)
    phrases = fixture.get("referencePhrases", [])
    phrase_checks = [
        {"phrase": phrase, "matched": normalize_text(phrase) in normalized_final}
        for phrase in phrases
    ]
    intervals = manifest["speechIntervals"]
    draft_times = harness_result["draftElapsedSeconds"]
    finals = harness_result["finalSegments"]
    eof_seconds = harness_result["eofElapsedSeconds"]
    final_timing = []
    for index, segment in enumerate(finals):
        timestamp = segment["elapsedSeconds"]
        relation = "before" if timestamp < eof_seconds else "after" if timestamp > eof_seconds else "at"
        final_timing.append(
            {
                "segmentIndex": index,
                "elapsedSeconds": timestamp,
                "relativeToEOF": relation,
            }
        )
    before_count = sum(entry["relativeToEOF"] == "before" for entry in final_timing)
    after_count = sum(entry["relativeToEOF"] == "after" for entry in final_timing)
    unique_latencies = unique_utterance_final_latencies(fixture["utterances"], intervals, finals)
    recognition = {
        "ready": harness_result["ready"],
        "receivedFirstSamples": harness_result["receivedFirstSamples"],
        "audioEOFSeconds": eof_seconds,
        "draftEventCount": len(draft_times),
        "firstNonemptyDraftLatencySeconds": min(draft_times) if draft_times else None,
        "longestDraftUpdateStallDuringSpeechSeconds": speech_active_stall(draft_times, intervals),
        "finalText": final_text,
        "finalSegments": finals,
        "finalSegmentTiming": final_timing,
        "finalBeforeEOFCount": before_count,
        "finalAfterEOFCount": after_count,
        "finalRelativeToEOF": (
            "none"
            if not final_timing
            else "all_before"
            if before_count == len(final_timing)
            else "all_after"
            if after_count == len(final_timing)
            else "mixed_or_at_eof"
        ),
        "utteranceEndToFinal": unique_latencies,
    }
    record = {
        "type": "fixture",
        "schemaVersion": 1,
        "fixture": {
            "id": fixture["id"],
            "language": fixture["language"],
            "referenceText": expected_text,
            "utterances": fixture["utterances"],
            "referencePhrases": phrases,
            "speechIntervals": [
                {
                    "utteranceIndex": interval["utteranceIndex"],
                    "startSeconds": interval["startSample"] / SAMPLE_RATE,
                    "endSeconds": interval["endSample"] / SAMPLE_RATE,
                    "startSample": interval["startSample"],
                    "endSample": interval["endSample"],
                }
                for interval in intervals
            ],
            "audioDurationSeconds": manifest["audioDurationSeconds"],
            "synthesis": {
                "operatingSystem": platform.platform(),
                "macOSVersion": platform.mac_ver()[0],
                "voice": fixture["voice"],
                "rateWordsPerMinute": fixture["rate"],
                "sampleRateHz": SAMPLE_RATE,
                "channels": 1,
                "format": "WAVE, signed 16-bit little-endian PCM",
                "speechIntervalMethod": SPEECH_INTERVAL_DESCRIPTION,
                "reproducibilityLimits": REPRODUCIBILITY_NOTE,
            },
        },
        "recognition": recognition,
        "comparison": {
            "normalization": NORMALIZATION_DESCRIPTION,
            "referenceCharacterCount": reference_count,
            "editDistance": edits,
            "characterErrorRate": edits / reference_count if reference_count else None,
            "phraseChecks": phrase_checks,
        },
        "measurementLimitations": MEASUREMENT_LIMITATIONS,
    }
    return record, edits, reference_count


def nearest_rank(values: list[float], percentile: int) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    rank = math.ceil((percentile / 100) * len(ordered))
    return ordered[max(0, rank - 1)]


def json_line(value: dict[str, Any]) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def parse_args(fixtures: list[dict[str, Any]]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Synthesize fixed speech fixtures and replay them through the production Nemotron recognizer. "
            "Requires a caller-started service whose local /ready endpoint returns HTTP 2xx."
        )
    )
    parser.add_argument(
        "--fixture",
        action="append",
        choices=[fixture["id"] for fixture in fixtures],
        help="Select a fixture, repeat to select more (default: all in file order).",
    )
    parser.add_argument(
        "--output",
        type=Path,
        help="Also write the emitted JSON Lines records to this path after a complete successful run.",
    )
    parser.add_argument("--pipeline", choices=("baseline", "whisper", "compare"),
                        help="Replay through sentence assembly with optional local Whisper correction.")
    parser.add_argument("--automatic-language", action="store_true",
                        help="Send auto to Nemotron and, when enabled, to Whisper.")
    parser.add_argument("--translate", action="store_true",
                        help="Send synthetic finalized subtitles to OpenCode Go via local Pi credentials.")
    return parser.parse_args()


def run_prepared_fixture(
    binary: Path,
    fixture: dict[str, Any],
    wave_path: Path,
    manifest_path: Path,
    manifest: dict[str, Any],
    *,
    input_pcm_sha256: str | None = None,
    speech_contexts_path: Path | None = None,
    pipeline: str | None = None,
    translate: bool = False,
    automatic_language: bool = False,
) -> dict[str, Any]:
    command = [str(binary), "--wave", str(wave_path), "--manifest", str(manifest_path)]
    if speech_contexts_path is not None:
        command.extend(["--speech-contexts", str(speech_contexts_path)])
    if automatic_language:
        command.append("--automatic-language")
    if pipeline:
        command.extend(["--pipeline", pipeline])
    if translate:
        command.append("--translate")
    try:
        result = subprocess.run(
            command,
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=FIXTURE_PROCESS_TIMEOUT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired as error:
        raise ReplayError(
            f"Replay process for fixture {fixture['id']} exceeded the "
            f"{FIXTURE_PROCESS_TIMEOUT_SECONDS}s per-fixture timeout."
        ) from error
    if result.returncode != 0:
        detail = result.stderr.strip()
        if len(detail) > 2_000:
            detail = detail[-2_000:]
        suffix = f" Details: {detail}" if detail else ""
        raise ReplayError(f"Replay failed for fixture {fixture['id']} (exit {result.returncode}).{suffix}")
    try:
        harness_result = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ReplayError(
            f"Replay harness for fixture {fixture['id']} did not emit one clean JSON object."
        ) from error
    if harness_result.get("fixtureID") != fixture["id"]:
        raise ReplayError(f"Replay harness returned a mismatched fixture ID for {fixture['id']}.")
    if not harness_result.get("ready"):
        raise ReplayError(f"Replay harness did not confirm recognizer readiness for fixture {fixture['id']}.")
    if not harness_result.get("receivedFirstSamples"):
        raise ReplayError(f"Replay harness did not feed audio samples for fixture {fixture['id']}.")
    if harness_result.get("eofElapsedSeconds") is None:
        raise ReplayError(f"Replay harness did not record EOF for fixture {fixture['id']}.")
    if not harness_result.get("draftElapsedSeconds"):
        raise ReplayError(
            f"No nonempty draft was received for fixture {fixture['id']}; the service may lack "
            "full_partial_transcript support."
        )
    if not harness_result.get("finalSegments") or not harness_result.get("finalText"):
        raise ReplayError(f"No final transcript was received for fixture {fixture['id']}.")
    record = make_fixture_record(fixture, manifest, harness_result)[0]
    if input_pcm_sha256 is not None:
        record["fixture"]["inputPCMSHA256"] = input_pcm_sha256
    if pipeline:
        snapshot = harness_result["pipeline"]
        if snapshot["pendingTranslations"] or snapshot["pendingWhisperWork"]:
            raise ReplayError(f"Pipeline did not settle for fixture {fixture['id']}.")
        reference = normalize_text(record["fixture"]["referenceText"])
        hypothesis = normalize_text(snapshot["finalText"])
        snapshot["finalCharacterEdits"] = character_edit_distance(reference, hypothesis)
        record["pipeline"] = snapshot
    return record


def run_fixture(binary: Path, fixture: dict[str, Any], directory: Path) -> dict[str, Any]:
    wave_path, manifest = synthesize_fixture(fixture, directory)
    manifest_path = directory / f"{fixture['id']}.json"
    with manifest_path.open("w", encoding="utf-8") as manifest_file:
        json.dump(manifest, manifest_file, ensure_ascii=False, sort_keys=True)
    return run_prepared_fixture(binary, fixture, wave_path, manifest_path, manifest)


def aggregate_record(records: list[dict[str, Any]]) -> dict[str, Any]:
    draft_latencies = [
        record["recognition"]["firstNonemptyDraftLatencySeconds"] for record in records
    ]
    draft_stalls = [
        record["recognition"]["longestDraftUpdateStallDuringSpeechSeconds"] for record in records
    ]
    final_latencies = [
        entry["latencySeconds"]
        for record in records
        for entry in record["recognition"]["utteranceEndToFinal"]
        if entry["correspondence"] == "unique" and entry["latencySeconds"] is not None
    ]
    total_edits = sum(record["comparison"]["editDistance"] for record in records)
    total_reference_characters = sum(
        record["comparison"]["referenceCharacterCount"] for record in records
    )
    def percentile_summary(values: list[float]) -> dict[str, Any]:
        return {
            "sampleCount": len(values),
            "p50NearestRank": nearest_rank(values, 50),
            "p95NearestRank": nearest_rank(values, 95),
        }

    return {
        "type": "aggregate",
        "schemaVersion": 1,
        "fixtureCount": len(records),
        "metrics": {
            "firstNonemptyDraftLatencySeconds": percentile_summary(draft_latencies),
            "longestDraftUpdateStallDuringSpeechSeconds": percentile_summary(draft_stalls),
            "utteranceEndToFinalSeconds": percentile_summary(final_latencies),
            "characterErrorRate": {
                "editDistance": total_edits,
                "referenceCharacterCount": total_reference_characters,
                "cer": total_edits / total_reference_characters if total_reference_characters else None,
            },
        },
        "percentileMethod": "nearest rank: sorted[ceil(p * n) - 1]",
        "measurementLimitations": MEASUREMENT_LIMITATIONS,
        "reproducibilityLimits": REPRODUCIBILITY_NOTE,
    }


def main() -> int:
    try:
        data = load_fixture_data()
        arguments = parse_args(data["fixtures"])
        if arguments.translate and not arguments.pipeline:
            raise ReplayError("--translate requires --pipeline.")
        selected = (
            [fixture for fixture in data["fixtures"] if fixture["id"] in arguments.fixture]
            if arguments.fixture
            else data["fixtures"]
        )
        if sys.platform != "darwin":
            raise ReplayError("Caption replay requires macOS /usr/bin/say and /usr/bin/afconvert.")
        check_backend_ready()

        records: list[dict[str, Any]] = []
        with tempfile.TemporaryDirectory(prefix="caption-replay-") as temporary_directory:
            directory = Path(temporary_directory)
            binary = build_harness(directory)
            for fixture in selected:
                if arguments.pipeline or arguments.automatic_language:
                    wave_path, manifest = synthesize_fixture(fixture, directory)
                    manifest_path = directory / f"{fixture['id']}.json"
                    manifest_path.write_text(json_line(manifest), encoding="utf-8")
                    with wave.open(str(wave_path), "rb") as audio:
                        digest = hashlib.sha256(audio.readframes(audio.getnframes())).hexdigest()
                    modes = ("baseline", "whisper") if arguments.pipeline == "compare" else (arguments.pipeline,)
                    fixture_records = [run_prepared_fixture(
                        binary, fixture, wave_path, manifest_path, manifest,
                        input_pcm_sha256=digest, pipeline=mode, translate=arguments.translate,
                        automatic_language=arguments.automatic_language,
                    ) for mode in modes]
                else:
                    fixture_records = [run_fixture(binary, fixture, directory)]
                for record in fixture_records:
                    records.append(record)
                    print(json_line(record), flush=True)
        groups = [[record for record in records if record["pipeline"]["whisperEnabled"] == enabled]
                  for enabled in (False, True)] if arguments.pipeline else [records]
        aggregates = []
        for group in filter(None, groups):
            aggregate = aggregate_record(group)
            if arguments.pipeline:
                aggregate["pipelineWhisper"] = group[0]["pipeline"]["whisperEnabled"]
                aggregate["pipelineFinalCharacterEdits"] = sum(row["pipeline"]["finalCharacterEdits"] for row in group)
                first_translations = []
                for record in group:
                    seen = set()
                    for event in record["pipeline"]["events"]:
                        segment = event["segmentID"]
                        delay = event.get("wordEndToEventSeconds")
                        if segment not in seen and event.get("translation") and delay is not None:
                            first_translations.append(delay)
                            seen.add(segment)
                aggregate["pipelineInitialTranslationFromWordEnd"] = {
                    "sampleCount": len(first_translations),
                    "p50Seconds": nearest_rank(first_translations, 50),
                    "p95Seconds": nearest_rank(first_translations, 95),
                }
            aggregates.append(aggregate)
            print(json_line(aggregate), flush=True)
        output_lines = [json_line(record) for record in records + aggregates]
        sys.stdout.flush()
        if arguments.output:
            try:
                arguments.output.write_text("\n".join(output_lines) + "\n", encoding="utf-8")
            except OSError as error:
                raise ReplayError(f"Could not write JSON Lines output to {arguments.output}: {error}") from error
        return 0
    except ReplayError as error:
        print(f"caption replay: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
