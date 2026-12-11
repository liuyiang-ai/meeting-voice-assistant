#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
prefix="$HOME/Library/Application Support/MeetingVoiceAssistant/NeMoCaption-v0.3.0"
upstream=20999cc921d2b14aa58708f61756a8b2e787ba20

case "$#" in
    2) ;;
    *) echo "Usage: $0 build <NeMo-v0.3.0-checkout> | serve <local-Q8-GGUF>" >&2; exit 2 ;;
esac

case "$1" in
    build)
        src="$(cd "$2" && pwd)"
        patch="$root/Scripts/nemo-full-partial-v0.3.0.patch"
        [[ "$(git -C "$src" rev-parse HEAD)" == "$upstream" ]]
        if git -C "$src" apply --check "$patch"; then
            git -C "$src" apply "$patch"
        else
            git -C "$src" apply --reverse --check "$patch"
        fi
        # See upstream scripts/build_sentencepiece_static.sh for the pinned
        # SentencePiece archive under .deps/sentencepiece.
        build="$src/build-meeting-captions"
        cmake -S "$src" -B "$build" -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON \
            -DNEMO_SPEECH_GGML_PATCHED=OFF -DNEMO_SPEECH_BUILD_HTTP=ON -DNEMO_SPEECH_BUILD_GRPC=OFF \
            -DNEMO_SPEECH_BUILD_TTS=OFF -DNEMO_SPEECH_BUILD_NMT=OFF -DNEMO_SPEECH_BUILD_DIAR=OFF \
            -DNEMO_SPEECH_BUILD_SPEECHLM=OFF -DNEMO_SPEECH_BUILD_TESTS=OFF
        cmake --build "$build" --parallel 8
        stage="$build/stage"
        cmake --install "$build" --prefix "$stage"
        omp="$(sed -n 's/^OpenMP_libomp_LIBRARY:FILEPATH=//p' "$build/CMakeCache.txt")"
        if [[ -f "$omp" ]]; then install -m 755 "$omp" "$stage/lib/libomp.dylib"; fi
        "$stage/bin/nemo-speech" --version
        if [[ -e "$prefix" ]]; then
            echo "Existing backend remains at $prefix. New build: $stage"
        else
            mkdir -p "$(dirname "$prefix")"
            ditto "$stage" "$prefix"
            echo "Installed: $prefix"
        fi
        ;;
    serve)
        [[ -f "$2" ]]
        exec "$prefix/bin/nemo-speech" serve --host 127.0.0.1 --port 8080 --asr-model "$2" \
            --asr.model.name '.nemotron-3.5-asr-streaming-0.6b.q8_0.gguf' \
            --asr.endpointing.enable=true --asr.endpointing.stop_history_eou_ms 800 --no-ui
        ;;
    *) echo "Unknown action: $1" >&2; exit 2 ;;
esac
