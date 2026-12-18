#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
configuration="${MEETING_BUILD_CONFIGURATION:-debug}"
swift build -c "$configuration" --product MeetingVoiceAssistant
bin_dir=$(swift build -c "$configuration" --show-bin-path)
installed_app="$HOME/Applications/会议语音助手.app"
app=${MEETING_VOICE_APP_OUTPUT:-"$installed_app"}
identity=${MEETING_VOICE_SIGN_IDENTITY:--}
fluid_audio_runtime="$HOME/Library/Application Support/MeetingVoiceAssistant/FluidAudioRuntime"
fluid_audio_cli=${MEETING_SPEAKER_FLUIDAUDIO_CLI:-}
fluid_audio_notices=${MEETING_SPEAKER_FLUIDAUDIO_NOTICES:-}
if [[ -z "$fluid_audio_cli" && -x "$fluid_audio_runtime/bin/fluidaudiocli" ]]; then
    fluid_audio_cli="$fluid_audio_runtime/bin/fluidaudiocli"
    fluid_audio_notices="$fluid_audio_runtime/notices"
fi
if [[ -n "$fluid_audio_cli" && ( ! -f "$fluid_audio_cli" || ! -x "$fluid_audio_cli" ) ]]; then
    printf '%s\n' 'MEETING_SPEAKER_FLUIDAUDIO_CLI 必须指向现成可执行文件。' >&2
    exit 1
fi
if [[ -n "$fluid_audio_notices" && ! -d "$fluid_audio_notices" ]]; then
    printf '%s\n' 'MEETING_SPEAKER_FLUIDAUDIO_NOTICES 必须指向许可证目录。' >&2
    exit 1
fi

if [[ "$app" == "$installed_app" ]] && pgrep -x MeetingVoiceAssistant >/dev/null; then
    printf '%s\n' '请先退出菜单栏中的会议语音助手，再重新打包。' >&2
    exit 1
fi

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin_dir/MeetingVoiceAssistant" "$app/Contents/MacOS/MeetingVoiceAssistant"
install -m 644 Packaging/Info.plist "$app/Contents/Info.plist"
install -m 644 Packaging/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
install -m 644 Packaging/meeting-calendar.py "$app/Contents/Resources/meeting-calendar.py"
install -m 644 Packaging/meeting-speakers.py "$app/Contents/Resources/meeting-speakers.py"
install -m 644 Packaging/meeting-pi-agent.mjs "$app/Contents/Resources/meeting-pi-agent.mjs"
install -m 644 Packaging/meeting-qwen-asr.py "$app/Contents/Resources/meeting-qwen-asr.py"
fluid_audio_destination="$app/Contents/Helpers/fluidaudiocli"
if [[ -n "$fluid_audio_cli" ]]; then
    mkdir -p "$app/Contents/Helpers"
    if [[ ! "$fluid_audio_cli" -ef "$fluid_audio_destination" ]]; then
        install -m 755 "$fluid_audio_cli" "$fluid_audio_destination"
    fi
    if [[ -n "$fluid_audio_notices" ]]; then
        ditto "$fluid_audio_notices" "$app/Contents/Resources/FluidAudioNotices"
    fi
    codesign --force --sign "$identity" --timestamp=none "$fluid_audio_destination"
else
    if [[ -e "$fluid_audio_destination" && ! -f "$fluid_audio_destination" ]]; then
        printf '%s\n' 'Contents/Helpers/fluidaudiocli 不是普通文件，拒绝覆盖。' >&2
        exit 1
    fi
    rm -f "$fluid_audio_destination"
fi
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "$identity" --timestamp=none "$app"
codesign --verify --strict "$app"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Contents/Info.plist")
printf 'Release %s（构建 %s）\n' "$version" "$build"
printf '%s\n' "$app"
