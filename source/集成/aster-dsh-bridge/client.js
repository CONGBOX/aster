window.__ModuleLoader__.load({
  id: '@local/aster-dsh-bridge',
  factory() {
    const BRIDGE_URL = 'http://127.0.0.1:8787/sync';
    const MAX_MESSAGES = 32;
    const POLL_MS = 550;
    const SESSION_CHECK_MS = 400;

    function contentText(content) {
      if (!Array.isArray(content)) return '';
      return content
        .filter(block => block && block.type === 'text' && typeof block.text === 'string')
        .map(block => block.text)
        .join('\n')
        .trim();
    }

    function clip(text, max) {
      return text.length > max ? `${text.slice(0, max)}…` : text;
    }

    function currentSessionId() {
      const nodes = [...document.querySelectorAll('[data-conversation-session]')];
      const visible = nodes.filter(node => node instanceof HTMLElement && node.offsetParent !== null);
      const node = visible[visible.length - 1] || nodes[nodes.length - 1];
      const value = node?.getAttribute('data-conversation-session');
      return value && value.trim() ? value : null;
    }

    return {
      inject: ['sessions', 'jobs', 'uiWorkspace'],
      apply(ctx) {
        let wanted = null;
        let reference = null;
        let binding = null;
        let eventUnsubscribe = null;
        let snapshotUnsubscribe = null;
        let jobsStop = null;
        let jobsUnsubscribe = null;
        let disposed = false;
        let syncing = false;
        let account = { signedIn: false, name: '', contact: '', avatarUrl: '', wallets: [], bonusWallets: [], usageUrl: '', topUpUrl: '' };
        let previousRunningSessions = new Map();
        const doneQueue = [];
        let doneEvent = null;
        let doneTimer = null;

        const readDomAccount = () => {
          try {
            const buttons = [...document.querySelectorAll('button[aria-haspopup="menu"]')]
              .filter(button => button.querySelector('img'));
            const button = buttons[buttons.length - 1];
            if (!button) return null;
            const img = button.querySelector('img');
            const name = (button.textContent || '').trim().replace(/\s+/g, ' ');
            const avatarUrl = img?.currentSrc || img?.src || '';
            if (!name && !avatarUrl) return null;
            return { name, avatarUrl };
          } catch {
            return null;
          }
        };

        const mergeDomAccount = () => {
          const dom = readDomAccount();
          if (!dom) return;
          if (!account.name && dom.name) account.name = dom.name;
          if (!account.avatarUrl && dom.avatarUrl) account.avatarUrl = dom.avatarUrl;
        };

        const refreshAccount = async () => {
          try {
            const accountUi = ctx.get?.('accountUi');
            const remote = ctx.get?.('remote');
            const localeService = ctx.get?.('locale');
            const snapshot = accountUi?.getSnapshot?.() || {};
            const view = snapshot.view;
            const signedIn = view?.status === 'credential-stored';
            const locale = localeService?.getSnapshot?.()?.active || 'zh-CN';
            const meta = accountUi?.clientMetadata?.(locale);
            account = {
              signedIn,
              name: '',
              contact: '',
              avatarUrl: '',
              wallets: [],
              bonusWallets: [],
              usageUrl: view?.links?.usageUrl || '',
              topUpUrl: view?.links?.topUpUrl || '',
            };
            if (!signedIn) return;
            // accountUi already owns the authorized, coalesced balance/profile reads used by
            // the settings page; consume that snapshot instead of issuing a second Remote call.
            const details = snapshot.details;
            if (details?.profile?.status === 'ready') {
              const profile = details.profile.value;
              account.name = profile?.name || '';
              account.contact = profile?.contact || '';
              account.avatarUrl = profile?.avatarUrl || '';
            }
            if (details?.balance?.status === 'ready') {
              account.wallets = Array.isArray(details.balance.value) ? Array.from(details.balance.value) : [];
              account.bonusWallets = Array.isArray(details.balance.bonusWallets) ? Array.from(details.balance.bonusWallets) : [];
            }
            // Fallback when the account UI has no wallet rows (including a failed/stale
            // balance snapshot). The direct API is what the settings page itself uses.
            if (account.wallets.length === 0 && meta && remote?.account?.getBalance) {
              const balanceResult = await remote.account.getBalance(meta).catch(() => null);
              if (balanceResult?.ok && balanceResult.value?.status === 'ready') {
                account.wallets = Array.isArray(balanceResult.value.value) ? Array.from(balanceResult.value.value) : [];
                account.bonusWallets = Array.isArray(balanceResult.value.bonusWallets) ? Array.from(balanceResult.value.bonusWallets) : [];
              }
            }
            if (!details?.profile && meta && remote?.account?.getProfile) {
              const profileResult = await remote.account.getProfile(meta).catch(() => null);
              if (profileResult?.ok && profileResult.value?.status === 'ready') {
                const profile = profileResult.value.value;
                account.name = profile?.name || '';
                account.contact = profile?.contact || '';
                account.avatarUrl = profile?.avatarUrl || '';
              }
            }
            mergeDomAccount();
          } catch {
            // Account information is optional; keep the last safe snapshot.
          }
        };

        const release = () => {
          try { eventUnsubscribe?.(); } catch {}
          try { snapshotUnsubscribe?.(); } catch {}
          try { jobsUnsubscribe?.(); } catch {}
          try { jobsStop?.(); } catch {}
          try { reference?.release(); } catch {}
          eventUnsubscribe = null;
          snapshotUnsubscribe = null;
          jobsUnsubscribe = null;
          jobsStop = null;
          binding = null;
          reference = null;
        };

        const collectMessages = () => {
          const snapshot = binding?.eventSource?.getSnapshot?.();
          const entries = snapshot?.entries ?? [];
          const out = [];
          let liveText = '';
          for (const entry of entries) {
            if (entry?.type === 'transient') {
              const chunk = entry.event?.data?.chunk;
              if (chunk?.type === 'text-delta' && typeof chunk.text === 'string') liveText += chunk.text;
              continue;
            }
            if (entry?.type !== 'event') continue;
            const event = entry.event;
            if (event?.type === 'user/message') {
              const sourceKind = event.data?.source?.kind;
              if (sourceKind && sourceKind !== 'user') continue;
              const text = contentText(event.data?.content);
              if (text) out.push({ id: `u-${event.seq}`, role: 'user', text: clip(text, 4000), time: event.time });
            } else if (event?.type === 'assistant/message') {
              const text = contentText(event.data?.message?.content);
              if (text) out.push({
                id: `a-${event.seq}`,
                role: 'assistant',
                text: clip(text, 8000),
                time: event.time,
                interrupted: event.data?.interrupted === true,
              });
            }
          }
          if (liveText.trim()) {
            out.push({ id: 'live', role: 'assistant', text: clip(liveText.trim(), 8000), time: Date.now(), streaming: true });
          }
          return out.slice(-MAX_MESSAGES);
        };

        const currentJobs = () => {
          if (!wanted) return [];
          try {
            const snap = ctx.jobs?.state?.getSnapshot?.();
            const rows = snap?.rows?.[String(wanted)] ?? [];
            return rows.map(job => ({
              id: String(job.id),
              label: String(job.label || job.kind || '任务'),
              kind: String(job.kind || ''),
              status: String(job.status || ''),
              progress: job.progress ? String(job.progress) : '',
              detail: job.detail ? String(job.detail) : '',
              startedAt: Number(job.startedAt || 0),
              finishedAt: Number(job.finishedAt || 0),
            }));
          } catch {
            return [];
          }
        };

        const sessionList = () => {
          try {
            const list = ctx.sessions.list.getSnapshot();
            return list.ids.map(id => {
              const row = list.byId[id];
              const rawTitle = String(row?.displayTitle || '').trim();
              const title = !rawTitle || rawTitle === 'default-workspace' ? '未命名会话' : rawTitle;
              const current = id === wanted;
              return {
                id: String(id),
                title,
                running: row?.running === true,
                updatedAt: Number(row?.updatedAt || 0),
                current,
                blank: row?.blank === true,
                subagent: row?.origin === 'subagent' || row?.parentId != null,
              };
            }).filter(row => (row.current || (!row.blank && !row.subagent)))
              .sort((a, b) => b.updatedAt - a.updatedAt).slice(0, 14);
          } catch {
            return [];
          }
        };

        const approvalActions = (button) => {
          const label = (button.textContent || '').trim();
          if (!label) return null;
          if (/拒绝|reject|deny|拒否|ablehnen|rejeter|rechazar|rejeitar|отклонить/i.test(label)) return { choice: 'reject', label };
          if (/始终允许|always|常に許可|immer zulassen|toujours autoriser|permitir siempre|sempre permitir|разрешить всегда/i.test(label)) return { choice: 'always', label };
          if (/允许|allow|許可|erlauben|autoriser|permitir|permitir uma vez|разрешить/i.test(label)) return { choice: 'allow', label };
          return null;
        };

        const readPendingApproval = () => {
          try {
            const element = document.querySelector('[data-approval-key]');
            if (!element) return null;
            const id = element.getAttribute('data-approval-key') || '';
            const body = element.querySelector('[data-approval-scroll]') || element;
            const title = (body?.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 280);
            const actions = [];
            for (const button of element.querySelectorAll('button')) {
              const action = approvalActions(button);
              if (action && !actions.some(item => item.choice === action.choice)) actions.push(action);
            }
            return actions.length ? { id, title, actions } : null;
          } catch {
            return null;
          }
        };

        const answerApproval = (id, choice) => {
          try {
            const elements = [...document.querySelectorAll('[data-approval-key]')];
            const element = elements.find(node => node.getAttribute('data-approval-key') === id) || elements[0];
            if (!element) return;
            for (const button of element.querySelectorAll('button')) {
              const action = approvalActions(button);
              if (action?.choice === choice) {
                button.click();
                return;
              }
            }
          } catch {
            // The approval disappeared between sync and answer.
          }
        };

        const readPendingQuestion = () => {
          try {
            const card = document.querySelector('[data-question-key]');
            if (!card) return null;
            const id = card.getAttribute('data-question-key') || '';
            const heading = card.querySelector('h2[id^="question-"]');
            const title = (heading?.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 320);
            const buttons = [...card.querySelectorAll('[data-option-row] button[role="radio"], [data-option-row] button[role="checkbox"]')];
            if (!buttons.length) return null;
            const options = buttons.map(button => ({
              label: button.getAttribute('aria-label') || (button.textContent || '').trim(),
              selected: button.getAttribute('aria-checked') === 'true',
            }));
            const multi = buttons[0]?.getAttribute('role') === 'checkbox';
            const pager = (card.textContent || '').match(/(\d+)\s*\/\s*(\d+)/);
            return {
              id,
              title,
              options,
              multi,
              index: pager ? Number(pager[1]) : 1,
              total: pager ? Number(pager[2]) : 1,
            };
          } catch {
            return null;
          }
        };

        const answerQuestion = (id, selected, skip) => {
          try {
            const cards = [...document.querySelectorAll('[data-question-key]')];
            const card = cards.find(node => node.getAttribute('data-question-key') === id) || cards[0];
            if (!card) return;
            const buttons = [...card.querySelectorAll('[data-option-row] button[role="radio"], [data-option-row] button[role="checkbox"]')];
            if (skip) {
              const skipButton = [...card.querySelectorAll('button')].find(button => /跳过|skip|saltar|sauter|überspringen|saltar|pular|пропустить/i.test(button.textContent || ''));
              skipButton?.click();
              return;
            }
            const pagerBefore = (card.textContent || '').match(/(\d+)\s*\/\s*(\d+)/)?.[0] || '';
            const want = new Set(selected);
            for (const button of buttons) {
              const label = button.getAttribute('aria-label') || (button.textContent || '').trim();
              const isSelected = button.getAttribute('aria-checked') === 'true';
              if (want.has(label) && !isSelected) button.click();
            }
            setTimeout(() => {
              const current = [...document.querySelectorAll('[data-question-key]')]
                .find(node => node.getAttribute('data-question-key') === id) || card;
              const pagerAfter = (current.textContent || '').match(/(\d+)\s*\/\s*(\d+)/)?.[0] || '';
              // Single-select advances on its own; do not submit the next question.
              if (pagerBefore && pagerAfter && pagerBefore !== pagerAfter) return;
              const all = [...current.querySelectorAll('button')];
              all[all.length - 1]?.click();
            }, 90);
          } catch {
            // The question card may have advanced between sync and answer.
          }
        };

        const workspaceName = (cwd) => {
          const base = String(cwd || '').split('/').filter(Boolean).pop() || '';
          if (!base) return '';
          const aliases = { create: 'Create', work: 'Work', memory: 'Memory', date: 'Date' };
          return aliases[base.toLowerCase()] || (base.charAt(0).toUpperCase() + base.slice(1));
        };

        const sessionWorkspace = (sessionId) => {
          if (!sessionId) return '';
          try {
            const list = ctx.sessions.list.getSnapshot();
            return workspaceName(list.byId?.[String(sessionId)]?.cwd);
          } catch {
            return '';
          }
        };

        const queueWorkspaceDone = (workspace) => {
          if (!workspace) return;
          if (doneEvent?.workspace === workspace || doneQueue.includes(workspace)) return;
          doneQueue.push(workspace);
        };

        const pumpWorkspaceDone = (pendingWorkspace) => {
          if (pendingWorkspace || doneTimer) return;
          if (!doneQueue.length) { doneEvent = null; return; }
          const workspace = doneQueue.shift();
          doneEvent = { id: `done-${Date.now()}-${workspace}`, kind: 'done', workspace };
          doneTimer = setTimeout(() => {
            doneTimer = null;
            doneEvent = null;
            void sync();
          }, 3000);
        };

        const readWorkspaceConversations = () => {
          try {
            const list = ctx.sessions.list.getSnapshot();
            const counts = new Map();
            const runningSessions = new Map();
            const currentRunning = binding?.session?.getSnapshot?.().running === true;
            for (const id of list.ids) {
              const row = list.byId?.[id];
              if (!row || row.blank || row.origin === 'subagent' || row.parentId != null) continue;
              const workspace = workspaceName(row.cwd);
              if (!workspace) continue;
              const running = row.running === true || (String(id) === String(wanted) && currentRunning);
              if (running) {
                counts.set(workspace, (counts.get(workspace) || 0) + 1);
                runningSessions.set(String(id), workspace);
              }
            }
            for (const [id, workspace] of previousRunningSessions) {
              if (!runningSessions.has(id)) queueWorkspaceDone(workspace);
            }
            previousRunningSessions = runningSessions;
            const workspaces = [...counts.entries()]
              .map(([name, count]) => ({ name, count }))
              .filter(row => row.count > 0);
            return {
              workspaces,
              total: workspaces.reduce((sum, row) => sum + row.count, 0),
            };
          } catch {
            return { workspaces: [], total: 0 };
          }
        };

        const readBackgroundPending = () => {
          try {
            const uiSession = ctx.get?.('uiSession');
            const status = uiSession?.sessionStatus?.getSnapshot?.();
            if (!status) return [];
            const list = ctx.sessions.list.getSnapshot();
            const rows = [];
            for (const [sessionId, entry] of status) {
              if (String(sessionId) === String(wanted)) continue;
              const pending = entry?.pendingInteraction;
              if (!pending) continue;
              const row = list.byId?.[String(sessionId)] || list.byId?.[sessionId];
              rows.push({
                sessionId: String(sessionId),
                title: String(row?.displayTitle || '未命名会话'),
                workspace: workspaceName(row?.cwd),
                kind: String(pending.kind || 'confirmation'),
                key: String(pending.key || ''),
              });
            }
            rows.sort((a, b) => a.title.localeCompare(b.title, 'zh-CN'));
            return rows;
          } catch {
            return [];
          }
        };

        const buildPayload = () => {
          mergeDomAccount();
          const conversationInfo = readWorkspaceConversations();
          const backgroundPending = readBackgroundPending();
          const pendingApproval = readPendingApproval();
          const pendingQuestion = readPendingQuestion();
          const currentWorkspace = sessionWorkspace(wanted);
          let pendingWorkspace = backgroundPending.find(row => row.workspace)?.workspace || '';
          if (!pendingWorkspace && currentWorkspace && (pendingApproval || pendingQuestion)) pendingWorkspace = currentWorkspace;
          pumpWorkspaceDone(pendingWorkspace);
          const workspaceEvent = pendingWorkspace
            ? { id: `pending-${pendingWorkspace}`, kind: 'pending', workspace: pendingWorkspace }
            : doneEvent;
          const workspacePayload = {
            workspaceConversations: conversationInfo.workspaces,
            workspaceConversationTotal: conversationInfo.total,
            workspaceEvent,
          };
          if (!wanted) {
            return { sessionId: null, title: '', running: false, status: 'idle', messages: [], jobs: [], sessions: sessionList(), account, pendingApproval: null, pendingQuestion: null, backgroundPending, ...workspacePayload, activeJob: null, updatedAt: Date.now() };
          }
          const snapshot = binding?.session?.getSnapshot?.() ?? {};
          const jobs = currentJobs();
          const runningJobs = jobs.filter(job => job.status === 'running' || job.status === 'stopping');
          const running = snapshot.running === true || runningJobs.length > 0;
          let title = '';
          try {
            title = ctx.sessions.list.getSnapshot().byId[wanted]?.displayTitle ?? '';
          } catch {}
          const activeJob = runningJobs[0];
          return {
            sessionId: wanted,
            title: title || '',
            running,
            status: running ? 'working' : 'idle',
            titleText: activeJob?.label || (snapshot.running ? 'DSH 正在执行' : ''),
            model: document.querySelector('.dsh-model-name')?.textContent?.trim() || '',
            messages: collectMessages(),
            jobs,
            sessions: sessionList(),
            account,
            pendingApproval,
            pendingQuestion,
            backgroundPending,
            ...workspacePayload,
            activeJob: activeJob || null,
            updatedAt: Date.now(),
          };
        };

        const handleCommand = async (command) => {
          if (!command || typeof command.type !== 'string') return;
          try {
            if (command.type === 'send') {
              if (!binding) return;
              const text = typeof command.text === 'string' ? command.text.trim() : '';
              const content = [];
              if (command.image && typeof command.image.data === 'string') {
                content.push({
                  type: 'image',
                  mediaType: String(command.image.mediaType || 'image/png'),
                  data: String(command.image.data),
                  name: command.image.name ? String(command.image.name) : undefined,
                });
              } else if (command.file && typeof command.file.data === 'string') {
                const fileUpload = ctx.get?.('fileUpload');
                if (!fileUpload || !wanted) return;
                const binary = atob(String(command.file.data));
                const bytes = new Uint8Array(binary.length);
                for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
                const blob = new Blob([bytes], { type: String(command.file.mediaType || 'application/octet-stream') });
                const uploaded = await fileUpload.upload(wanted, blob, command.file.name ? String(command.file.name) : undefined);
                if (!uploaded?.ok) return;
                content.push({ type: 'file', receiptId: uploaded.value.receiptId });
              }
              if (text) content.unshift({ type: 'text', text });
              else if (content.length) content.unshift({ type: 'text', text: '请查看附件' });
              if (!content.length) return;
              await binding.session.prompt(content, 'queue');
            } else if (command.type === 'command') {
              if (!binding || typeof command.line !== 'string') return;
              const line = command.line.trim();
              if (line.startsWith('/') && line.length > 1) await binding.session.command(line);
            } else if (command.type === 'stop') {
              if (binding) await binding.session.cancel();
            } else if (command.type === 'select' && typeof command.sessionId === 'string') {
              ctx.uiWorkspace?.openSession?.(command.sessionId);
            } else if (command.type === 'new') {
              ctx.uiWorkspace?.startSession?.();
            } else if (command.type === 'approval' && typeof command.id === 'string' && typeof command.choice === 'string') {
              answerApproval(command.id, command.choice);
            } else if (command.type === 'question' && typeof command.id === 'string') {
              answerQuestion(command.id, Array.isArray(command.selected) ? command.selected.map(String) : [], command.skip === true);
            }
          } catch (error) {
            console.warn('[aster-bridge] command failed', command.type, error);
          }
        };

        const sync = async () => {
          if (disposed || syncing) return;
          syncing = true;
          try {
            const payload = buildPayload();
            const response = await fetch(BRIDGE_URL, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify(payload),
              cache: 'no-store',
            });
            if (!response.ok) return;
            const result = await response.json().catch(() => null);
            const commands = Array.isArray(result?.commands) ? result.commands : [];
            for (const command of commands) await handleCommand(command);
          } catch {
            // Aster app may be closed or rebuilding.
          } finally {
            syncing = false;
          }
        };

        const bindTo = async (sessionId) => {
          release();
          if (disposed || !sessionId) return;
          const ref = ctx.sessions.retain(sessionId, { source: 'controllerOperation' });
          reference = ref;
          try {
            await ref.ready;
          } catch {
            if (reference === ref) release();
            return;
          }
          if (disposed || reference !== ref) return;
          binding = ref.binding;
          eventUnsubscribe = binding.eventSource.subscribe(() => {});
          snapshotUnsubscribe = binding.session.subscribe(() => {});
          try {
            jobsStop = ctx.jobs.watchRows(sessionId);
            jobsUnsubscribe = ctx.jobs.state.subscribe(() => {});
          } catch {
            jobsStop = null;
            jobsUnsubscribe = null;
          }
          void sync();
        };

        const checkSession = () => {
          if (disposed) return;
          const next = currentSessionId();
          if (next === wanted) return;
          wanted = next;
          if (!next) {
            release();
            void sync();
            return;
          }
          void bindTo(next);
        };

        checkSession();
        void refreshAccount();
        const accountTimer = setInterval(() => { void refreshAccount(); }, 45000);
        const accountChange = ctx.on?.('account-ui/change', () => { void refreshAccount(); });
        const checkTimer = setInterval(checkSession, SESSION_CHECK_MS);
        const syncTimer = setInterval(() => { void sync(); }, POLL_MS);

        ctx.effect(() => () => {
          disposed = true;
          clearInterval(checkTimer);
          clearInterval(syncTimer);
          clearInterval(accountTimer);
          try { accountChange?.(); } catch {}
          release();
          if (doneTimer) { clearTimeout(doneTimer); doneTimer = null; }
        }, 'aster-dsh-bridge timers');
      },
    };
  },
});
