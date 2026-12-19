#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
README="$ROOT_DIR/README.md"
APP="$ROOT_DIR/macos/BGMManager/main.swift"

check_pair() {
    local description="$1"
    local readme_pattern="$2"
    local app_pattern="$3"

    if ! grep -Fq -- "$readme_pattern" "$README"; then
        echo "README missing: $description ($readme_pattern)" >&2
        return 1
    fi
    if ! grep -Fq -- "$app_pattern" "$APP"; then
        echo "App missing: $description ($app_pattern)" >&2
        return 1
    fi
}

check_pair "URL add flow" "Add URL..." '"Add URL..."'
check_pair "song submenu" '`Songs`' '"Songs"'
check_pair "song management submenu" '`Edit Songs`' '"Edit Songs"'
check_pair "song rename" '`Rename...`' '"Rename..."'
check_pair "song delete" '`Delete...`' '"Delete..."'
check_pair "three-hour default" "デフォルトでは、3時間タイマー" "timerDuration: TimeInterval = 10800"
check_pair "compact status display" "ざっくりした進捗" "updateStatusTitle"
check_pair "minimal low-memory concept" "コンセプトはミニマル、省メモリ" "AVPlayer"
check_pair "audio-only cache" "音声のみを保存" "ba[ext=m4a][abr<=128]"
check_pair "live resolved at play time" "ライブ配信は再生時に解決" "ba/b[height<=144]/b"
check_pair "no mpv or Homebrew" "mpvもHomebrewも不要" "Homebrew are no longer needed"
check_pair "focus loop concept" "集中用の1曲ループ" "playShuffle"
check_pair "shuffle loop" '`Shuffle`' '"Shuffle"'
check_pair "pause semantics" '`Pause`は同じ曲の同じ位置から戻る' '"Pause"'
check_pair "stop semantics" '`Stop`は再生を終了' '"Stop"'
check_pair "timer keeps elapsed playback" "開始からの合計時間としてタイマーを延長" "seconds <= playbackElapsed()"
check_pair "song list location" "songs.json" "songs.json"
check_pair "cache location" "cache/<videoID>.m4a" "cacheDir"
check_pair "direct links" "直リンク" "direct: true"
check_pair "left click toggles playback" "左クリック" "statusButtonClicked"
check_pair "right click opens menu" "右クリック" ".rightMouseUp"
check_pair "cache survives restart" "ダウンロードは曲ごとに初回だけ" "isCached"
check_pair "crossfade loop" "クロスフェード" "beginCrossfade"

echo "README contract checks passed."
