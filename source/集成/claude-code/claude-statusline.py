#!/usr/bin/python3
import sys, json, os
try:
    raw = sys.stdin.read()
    data = json.loads(raw or '{}')
    base = os.path.expanduser('~/Library/Application Support/Aster')
    if isinstance(data, dict):
        with open(os.path.join(base, 'claude-rate-limits.json'), 'w') as f:
            json.dump(data, f)
    model = (data.get('model') or {}).get('display_name') or ''
    rl = data.get('rate_limits') or {}
    parts = []
    for k, label in (('five_hour', '5h'), ('seven_day', '周')):
        w = rl.get(k) or {}
        if isinstance(w, dict) and w.get('used_percentage') is not None:
            parts.append('%s %s%%' % (label, int(round(float(w['used_percentage'])))))
    print((model + ' · ' if model else '') + (' · '.join(parts) if parts else 'Aster'))
except Exception:
    print('Aster')
