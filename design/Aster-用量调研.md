# Aster · 用量 / 余额 调研

日期：2026-12-18

## 结论

没有一个能问所有服务商的「我还有多少」接口。

要分三种数：

| 数 | 是什么 | 谁能给 |
|---|---|---|
| 余额 | 账户里还剩多少钱 | DeepSeek `/user/balance`；OpenRouter `/api/v1/credits` |
| 窗口用量 | 订阅套餐的 5 小时 / 周窗口，已用 % + 重置时间 | Claude Code 状态栏字段（Pro / Max / Ultra）；Codex app-server `account/rateLimits/read` |
| 本月估算 | API 响应里的 token × 价目表 | 各家 API 响应带 usage；组织 Admin API 可以查总账 |

包月订阅和个人版网页，大多没有公开 API。拿不到只给「打开用量页」，不造数字。

## 逐家

| 你在用什么 | 能拿到什么 | 怎么拿 | Aster 里 |
|---|---|---|---|
| Claude Code · Pro / Max / Ultra 订阅 | 5 小时 / 周窗口已用 %、重置时间 | 状态栏 JSON 的 `rate_limits.five_hour`、`seven_day` | 能自动 |
| Codex CLI / Codex 应用 · ChatGPT 套餐 | 速率窗口已用 %、重置时间、credits | 官方 app-server `account/rateLimits/read` / `account/rateLimits/updated` | 能自动 |
| ChatGPT 个人订阅 | 剩余额度、用量历史 | 只在 设置 → 用量 网页；个人版没有公开 API | 只给入口 |
| Claude 个人订阅（网页 / 桌面） | 订阅用量 | claude.ai → Settings → Usage | 只给入口 |
| OpenAI API | token / 请求 / 花费 | Organization Admin API（要管理员 Key） | 有管理员 Key 才自动 |
| Anthropic API | token / 花费 | Admin API（Console 组织 / Enterprise；个人 Console 建不了 Admin Key） | 有组织权限才自动 |
| DeepSeek API | 账户余额（含赠送）；每次 usage | 官方 `GET /user/balance`；总用量没接口，本地累计 | 余额能 |
| Gemini API | 每次响应的 usageMetadata（token） | 响应里自带；没有个人总用量接口 | 本地累计估算 |
| Gemini CLI | 当前会话 token、限额 | `/stats model` | 会话级 |
| Cursor · 个人 | 本周期用量 | Admin API 只有 Teams / Enterprise | 只给入口 |
| OpenRouter | 当前 Key 用量 / 限额；账户 credits | `GET /api/v1/key`、`GET /api/v1/credits` | 能自动 |
| GitHub Copilot | 组织 / 企业级 usage metrics | 企业级 API；个人只在设置里看 | 组织才有 |

## 岛上的「用量」组件

- **DeepSeek** → 余额
- **Claude Code / Codex** → 窗口 % + 重置时间
- **OpenAI API** → 有 Admin Key 才显示花费
- 没数字的 → 「打开用量页 ↗」
- 设置里能整个关掉（设置 → 用量与余额 → 在岛上显示用量）

订阅窗口不是钱；API 的 token 估算不是账单。写清楚，才不会被当成余额。

## 来源

- [Claude Code 状态栏字段（rate_limits）](https://code.claude.com/docs/zh-CN/statusline)
- [Claude Code 用量与费用](https://code.claude.com/docs/zh-CN/costs)
- [Codex app-server（account/rateLimits）](https://learn.chatgpt.com/docs/app-server)
- [OpenAI：用 ChatGPT 套餐使用 Codex](https://help.openai.com/en/articles/11369540-using-codex-with-your-chatgpt-plan)
- [OpenAI API 用量 / 花费](https://help.openai.com/en/articles/10478918-reviewing-api-usage-and-costs)
- [Claude 用量与成本 Analytics API](https://platform.claude.com/docs/en/manage-claude/usage-cost-analytics-api)
- [DeepSeek Get User Balance](https://api-docs.deepseek.com/api/get-user-balance)
- [Cursor Admin API](https://cursor.com/docs/account/teams/admin-api)
- [OpenRouter limits](https://openrouter.ai/docs/api_reference/limits)
- [Gemini CLI Quotas and pricing](https://geminicli.com/docs/resources/quota-and-pricing)
