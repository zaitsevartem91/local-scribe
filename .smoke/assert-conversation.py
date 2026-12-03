import json
from pathlib import Path
segments = json.loads((Path(__file__).parent / 'output/result.json').read_text())
turns = [(0, 8.79), (9.39, 17.774), (18.374, 28.233), (28.833, 36.283)]
ids = []
for start, end in turns:
    overlap = {}
    for seg in segments:
        duration = max(0, min(end, seg['end']) - max(start, seg['start']))
        overlap[seg['speakerID']] = overlap.get(seg['speakerID'], 0) + duration
    ids.append(max(overlap, key=overlap.get))
assert ids[0] == ids[2] and ids[1] == ids[3] and ids[0] != ids[1], ids
assert len(set(s['speakerID'] for s in segments)) == 2, segments
assert all(s['speakerID'] != 'unknown' for s in segments), segments
text = ' '.join(s['text'] for s in segments).lower()
for phrase in ['project schedule', 'design review', 'customer feedback', 'tomorrow morning']:
    assert phrase in text, phrase
assert all(0 <= s['start'] <= s['end'] <= 36.283 for s in segments)
print('PASS: expected A–B–A–B identities, exactly two speakers, all four transcript phrases, bounded timestamps')
