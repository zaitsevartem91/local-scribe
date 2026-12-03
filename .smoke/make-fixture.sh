#!/bin/bash
# Generate local synthetic speech only; never play audio or access a microphone.
set -euo pipefail
fixture_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
/usr/bin/python3 - "$fixture_dir" <<'PY'
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

directory = Path(sys.argv[1])
rate = 16_000
gap_frames = 9_600  # Exactly 0.600 seconds of added silence between turns.
turns = [
    ("A", "Daniel", "Good morning, Sarah. We need to review the project schedule today. The first prototype should be ready for testing next Friday."),
    ("B", "Samantha", "Good morning, David. Friday works for me. I have finished the design review, and I will send the updated documents this afternoon."),
    ("A", "Daniel", "Thank you, Sarah. Please include the customer feedback in those documents. We should discuss the remaining questions before our team meeting on Monday."),
    ("B", "Samantha", "That sounds good. I will prepare a short summary of the feedback and share it with everyone. Let us meet again tomorrow morning."),
]

boundaries = []
position = 0
with tempfile.TemporaryDirectory(prefix="fixture-", dir=directory) as temporary:
    work = Path(temporary)
    with wave.open(str(directory / "conversation.wav"), "wb") as combined:
        combined.setnchannels(1)
        combined.setsampwidth(2)
        combined.setframerate(rate)
        for index, (speaker, voice, text) in enumerate(turns):
            aiff_path = work / (str(index) + ".aiff")
            wav_path = work / (str(index) + ".wav")
            subprocess.run(["/usr/bin/say", "-v", voice, "-r", "160", "-o", str(aiff_path), text], check=True)
            subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff_path), str(wav_path)], check=True)
            with wave.open(str(wav_path), "rb") as source:
                assert (source.getnchannels(), source.getsampwidth(), source.getframerate()) == (1, 2, rate)
                frames = source.getnframes()
                combined.writeframes(source.readframes(frames))
            boundaries.append((index + 1, speaker, voice, position, position + frames, text))
            position += frames
            if index < len(turns) - 1:
                combined.writeframes(bytes(gap_frames * 2))
                position += gap_frames

duration = position / rate
lines = [
    "LocalScribe synthetic two-speaker offline integration fixture",
    "Source: installed macOS say voices, generated locally; no real person was recorded.",
    "Audio: conversation.wav, mono 16 kHz signed 16-bit PCM.",
    "Speaker A: Daniel (English, United Kingdom); Speaker B: Samantha (English, United States).",
    "Four alternating turns, two turns per voice; speaking rate 160 words per minute.",
    "Exactly 0.600 seconds of added silence between clips; clips also include natural synthesized pauses.",
    "Timestamps below delimit generated clips, not manually measured phoneme boundaries.",
    "Expected speaker relationship: turns 1 and 3 share one identity; turns 2 and 4 share another.",
    "Diarizer IDs may be permuted. Synthetic voices are a smoke fixture, not a natural-call accuracy benchmark.",
    "Total duration: %.3f seconds (%d samples)." % (duration, position),
    "",
]
for index, speaker, voice, start, end, text in boundaries:
    lines.append("Turn %d | Speaker %s | %s | %.3f–%.3f s | samples [%d, %d)" % (index, speaker, voice, start / rate, end / rate, start, end))
    lines.append(text)
    if index < len(turns):
        lines.append("Added silence: %.3f–%.3f s | samples [%d, %d)" % (end / rate, (end + gap_frames) / rate, end, end + gap_frames))
    lines.append("")
(directory / "expected.txt").write_text("\n".join(lines), encoding="utf-8")
print("Generated %s (%.3f seconds)" % (directory / "conversation.wav", duration))
if not 30 <= duration <= 45:
    raise SystemExit("Fixture duration is outside the intended 30–45 second range.")
PY
