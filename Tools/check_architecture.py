#!/usr/bin/env python3
"""Страж архитектуры: правила из docs/REFACTORING_PLAN.md, которые не проверяет компилятор."""
import pathlib
import re
import sys

SOURCES = pathlib.Path(__file__).resolve().parent.parent / "AxrTube" / "Sources"
RULES = [
    # (что запрещено, где можно, почему)
    (r"\breplaceCurrentItem\(", {"PlaybackEngine.swift"}, "элемент плеера меняет только PlaybackEngine"),
    (r"\bAVPlayer\(\)", {"PlaybackEngine.swift"}, "AVPlayer создаёт только PlaybackEngine"),
    (r"\bownsPlayback\b|\bplaybackGeneration\b", {"CaptionsManager.swift"}, "работа привязывается к PlaybackSession"),
    (r"(?<![\w.])(self\.|vm\.)?player\.(play|pause|playImmediately)\(", {"PlaybackEngine.swift", "LocalDubbingManager.swift"},
     "запуск и паузу выполняет только PlaybackEngine"),
    (r"\bAVAudioSession\b", {"DeviceAudioSystem.swift", "AudioDiagnostics.swift", "LocalDubbingManager.swift",
                             "YTVoiceSearch.swift", "WebPlaybackAudioRecoveryController.swift"},
     "звуковую сессию приложения знает только DeviceAudioSystem"),
    (r"\bMPNowPlayingInfoCenter\b", {"NowPlayingController.swift", "TOSPlayerViewModel+NowPlaying.swift"},
     "экран блокировки обновляет только NowPlayingController"),
]


def main():
    bad = []
    for path in sorted(SOURCES.rglob("*.swift")):
        for number, line in enumerate(path.read_text().splitlines(), 1):
            code = line.split("//")[0]
            for pattern, allowed, why in RULES:
                if path.name not in allowed and re.search(pattern, code):
                    bad.append(f"{path.relative_to(SOURCES)}:{number}: {why}")
    print("\n".join(bad) if bad else "Архитектурные правила соблюдены")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
