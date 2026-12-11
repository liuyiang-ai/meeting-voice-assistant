#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")/.." && pwd)
source_tree=$(cd "${1:?Supply the pinned FluidAudio checkout}" && pwd)
cli="$source_tree/Sources/FluidAudioCLI"
install -m 644 "$project/Packaging/meeting-speaker-stream.swift" "$cli/MeetingSpeakerStream.swift"
python3 - "$cli/FluidAudioCLI.swift" <<'PY'
from pathlib import Path
import sys

file = Path(sys.argv[1])
source = file.read_text()
if 'case "meeting-speaker-stream":' not in source:
    anchor = '        case "lseend":'
    if source.count(anchor) != 1:
        raise SystemExit("FluidAudio CLI command layout changed")
    command = '''        case "meeting-speaker-stream":
            do {
                try await MeetingSpeakerStream.run(arguments: Array(arguments.dropFirst(2)))
            } catch {
                cliLogger.error("Meeting speaker worker failed: \\(error)")
                exit(1)
            }
'''
    file.write_text(source.replace(anchor, command + anchor, 1))
PY
swift build --package-path "$source_tree" -c release --product fluidaudiocli
