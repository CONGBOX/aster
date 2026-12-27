# Claude Code 亮灯

在 Aster 的「设置 › 亮灯与通知」里打开「Claude Code」开关，再把 Claude 完全退出重开就行。关掉开关就断开。

- 只看得到在这台 Mac 上跑的任务。Claude 对话、Claude Code 的云端任务在别的电脑上跑，不会亮。
- 开关只改 `~/.claude/settings.json` 里 Aster 自己的几行，其余原样保留。每次改之前，会在旁边留一份 `settings.json.aster-时间` 的备份。
- Aster 只记时间和状态，不记对话内容。

`claude-activity.py` 和 `claude-statusline.py` 是旧版的接法，留着只为了不影响以前接过的电脑。
