#!/usr/bin/python3
import sys, json, time, os
try:
    data = json.loads(sys.stdin.read() or '{}')
    evt = data.get('hook_event_name') or ''
    if evt == 'PreToolUse':
        evt = 'UserPromptSubmit'
    model = data.get('model') or ''
    if isinstance(model, dict):
        model = model.get('display_name') or model.get('id') or ''
    out = {
        'at': int(time.time() * 1000),
        'event': evt,
        'session': data.get('session_id') or '',
        'model': model,
        'notification': data.get('notification_type') or ''
    }
    path = os.path.expanduser('~/Library/Application Support/Aster/claude-activity.jsonl')
    os.makedirs(os.path.dirname(path), exist_ok=True)
    # 只留最近的一段，不让文件一直变大
    if os.path.exists(path) and os.path.getsize(path) > 1000000:
        with open(path, 'rb') as f:
            f.seek(-200000, 2)
            tail = f.read().split(b'\n', 1)[-1]
        with open(path + '.tmp', 'wb') as f:
            f.write(tail)
        os.replace(path + '.tmp', path)
    with open(path, 'a') as f:
        f.write(json.dumps(out) + '\n')
except Exception:
    pass
