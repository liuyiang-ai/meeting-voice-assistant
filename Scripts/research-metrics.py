"""Read one meeting's journals locally. Never include names, captions, IDs, or raw errors."""
import argparse
from collections import Counter, defaultdict
import json
from math import ceil, isfinite
from pathlib import Path

FIELDS = {
    "audioConsumer": ("maxFrameIntervalUs",),
    "audioWrite": ("maxQueueUs", "maxWriteAndIndexUs"),
    "recognitionPressure": ("backlogMs", "finals"),
    "candidateSave": ("writeMs", "bytes", "rows"),
    "researchSave": ("writeMs", "bytes", "tasks"),
    "nameBatch": ("queueMs", "chatMs", "items"),
    "researchDiscovery": ("waitMs", "computeMs", "queued", "deferred"),
    "candidateAdded": ("elapsedMs",),
    "researchRecall": ("available", "selected", "crossTask"),
    "discoveryReplay": ("pending", "deferred"),
    "candidateNameLookup": (), "audioCaptureGap": (), "captionFramesDropped": ("count",),
    "captionQueueDrops": ("count",), "discoveryExhausted": (), "qwenRecovered": (),
    "qwenWindowUntranscribed": (), "discoveryReceipt": (), "nameLookupCacheHit": (),
}
OUTCOMES = {"matched", "suggested", "timeout", "timeout_unknown", "invalid_or_unknown",
            "failed", "noMatch", "identity_rejected", "no_clear_preference", "ambiguous_preference",
            "rate_limited", "auth_expired", "empty_reply", "missing_number", "budget_exhausted"}


def summarize(directory):
    counts, values, outcomes = Counter(), defaultdict(list), Counter()
    paths = [directory / name for name in ("events.jsonl", "audio-diagnostics.jsonl")]
    if not paths[0].is_file():
        raise FileNotFoundError("未找到本场会议事件文件")
    for path in paths:
        if not path.is_file():
            continue
        with path.open("rb") as stream:
            for line in stream:
                try:
                    event = json.loads(line)
                    kind, payload = event["type"], event["payload"]
                    if not isinstance(kind, str) or not isinstance(payload, dict):
                        continue
                    if kind not in FIELDS:
                        continue
                    if kind == "candidateAdded" and payload.get("afterMeeting"):
                        counts["afterMeetingAdded"] += 1
                        continue
                    counts[kind] += 1
                    if kind == "candidateNameLookup":
                        status = payload.get("status")
                        outcomes[status if status in OUTCOMES else "other"] += 1
                    for key in FIELDS[kind]:
                        if key in payload:
                            number = float(payload[key])
                            if isfinite(number):
                                values[kind + "." + key].append(number)
                except (ValueError, KeyError, TypeError, OverflowError):
                    counts["invalidRecords"] += 1
    metrics = {}
    for name, series in values.items():
        series.sort()
        metrics[name] = dict(samples=len(series), p95=series[ceil(.95 * len(series)) - 1],
                             maximum=series[-1], total=sum(series))
    return dict(counts=dict(counts), nameOutcomes=dict(outcomes), metrics=metrics)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    print(json.dumps(summarize(parser.parse_args().directory), indent=2, sort_keys=True))
