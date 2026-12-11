import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';
import { createInterface } from 'node:readline';
import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import { randomUUID } from 'node:crypto';

const send = value => process.stdout.write(JSON.stringify(value) + '\n');
const atom = new Map();
const children = new Set();
const sessionAbort = new AbortController();
let session;

process.on('SIGTERM', () => {
    sessionAbort.abort();
    for (const child of children) child.kill();
    session?.dispose();
    process.exit(143);
});
process.stdin.on('end', () => {
    if (['--verify-name', '--search-name', '--doubao-name'].includes(process.argv[2])) return;
    sessionAbort.abort();
    for (const child of children) child.kill();
    process.exit();
});

const stdin = createInterface({ input: process.stdin });
let started = false;
stdin.on('line', line => {
    let message;
    try { message = JSON.parse(line); } catch { return; }
    if (message.kind === 'result') {
        atom.get(message.id)?.(message);
    } else if (message.kind === 'start' && !started) {
        started = true;
        run(message).catch(() => send({ kind: 'failed', text: 'Pi 无法完成本次请求，请检查本机模型登录与运行环境。' }));
    }
});

const codex = [
    '/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex',
    join(homedir(), '.local/bin/codex'), '/opt/homebrew/bin/codex'
].find(existsSync);
const exec = promisify(execFile);
const direct = {
    searxng: { server: 'searxng', name: 'searxng_search', args: query => ({ query, top_k: 5 }) },
    doubao: { server: 'doubao', name: 'doubao_chat', args: query => ({ text: query, mode: 'fast', keep_conversation: false }) }
};

async function mcp(server, operations, signal, environment = {}) {
    if (!codex) throw new Error('找不到 MCP 配置入口');
    const { stdout } = await exec(codex, ['mcp', 'get', server, '--json'], { timeout: 5_000, signal });
    const config = JSON.parse(stdout);
    const transport = config.transport;
    if (!config.enabled || transport?.type !== 'stdio') throw new Error('服务不可用');
    const extra = Object.fromEntries((transport.env_vars ?? [])
        .filter(key => process.env[key] !== undefined).map(key => [key, process.env[key]]));
    const child = spawn(transport.command, transport.args ?? [], {
        cwd: transport.cwd ?? undefined,
        env: { ...process.env, ...extra, ...(transport.env ?? {}), ...environment }, stdio: ['pipe', 'pipe', 'ignore']
    });
    children.add(child);
    const lines = createInterface({ input: child.stdout });
    let sequence = 0;
    let pending;
    const disconnected = () => pending?.reject(new Error('服务中断'));
    child.on('error', disconnected);
    child.on('exit', disconnected);
    child.stdin.on('error', disconnected);
    const abort = () => { pending?.reject(signal.reason); child.kill(); };
    signal.addEventListener('abort', abort, { once: true });
    lines.on('line', line => {
        if (line.length > 2_000_000) { pending?.reject(new Error('结果过大')); return; }
        try {
            const result = JSON.parse(line);
            if (result.id !== pending?.id) return;
            if (result.error) pending.reject(new Error('工具调用失败'));
            else pending.resolve(result.result);
        } catch { /* ignore non-protocol diagnostics */ }
    });
    function request(method, params) {
        signal.throwIfAborted();
        return new Promise((resolve, reject) => {
            const id = ++sequence;
            pending = { id, resolve, reject };
            child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
        });
    }
    try {
        await request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'meeting-agent', version: '1' } });
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n');
        return await operations(async (name, args) => {
            const result = await request('tools/call', { name, arguments: args });
            if (result?.isError) throw new Error('工具报告失败');
            if (result?.structuredContent) return result.structuredContent;
            const raw = result?.content?.filter(item => item.type === 'text').map(item => item.text).join('\n') ?? '';
            try { return JSON.parse(raw); } catch { return raw; }
        });
    } finally {
        signal.removeEventListener('abort', abort);
        lines.close();
        child.kill();
        children.delete(child);
    }
}

if (process.argv[2] === '--verify-name') {
    const signal = AbortSignal.timeout(7_000);
    try {
        const { claim, excerpt } = JSON.parse(readFileSync(0, 'utf8'));
        const result = await mcp('jev', invoke => invoke('jev_verify', {
            claims: [claim],
            evidence: [{ id: 'public-source', text: excerpt }]
        }), signal);
        const check = result?.results?.[0];
        const verdict = check?.verdict;
        if (!['verified', 'contradicted', 'unsupported'].includes(verdict)) throw new Error('缺少核验结果');
        send({ verdict, action: check.action, confidence: check.confidence });
    } catch {
        process.exitCode = 1;
    } finally {
        stdin.close();
    }
}

if (process.argv[2] === '--search-name') {
    try {
        send(await searchPublicName(JSON.parse(readFileSync(0, 'utf8'))));
    } catch {
        process.exitCode = 1;
    } finally {
        stdin.close();
    }
}

async function searchPublicName({ mention, kind, clues }) {
    if (typeof mention !== 'string' || mention.length < 2 || mention.length > 100 ||
        !['人物', '公司', '组织'].includes(kind) || !Array.isArray(clues)) return null;
    const names = value => value.normalize('NFKC').toLowerCase().replace(/[^\p{L}\p{N}]/gu, '');
    const canonical = names(mention);
    const identity = clues.filter(clue => typeof clue === 'string' && clue.length >= 3 && clue.length <= 32)
        .filter(clue => names(clue).length >= 3 && !canonical.includes(names(clue)));
    if (!identity.length) return null;

    const query = '"' + mention.replace(/["\r\n]/g, ' ').trim() + '"';
    const deadline = AbortSignal.timeout(8_000);
    const { server, name, args } = direct.searxng;
    const response = await mcp(server, invoke => invoke(name, args(query)), deadline);
    if (!Array.isArray(response?.results)) return null;
    const matches = response.results.flatMap(result => {
        if (typeof result?.title !== 'string' || typeof result.snippet !== 'string') return [];
        let link;
        try { link = new URL(result.url); } catch { return []; }
        if (link.protocol !== 'https:' || link.username || link.password || link.port) return [];
        const host = link.hostname.replace(/^www\./, '');
        const publicInstitution = /(?:\.gov(?:\.[a-z]{2})?|\.gouv\.fr|\.edu(?:\.[a-z]{2})?|\.ac\.uk)$/.test(host);
        const companyName = names(mention.replace(/\b(?:Inc|Corp|Corporation|Limited|Ltd|LLC|PLC)\.?$/i, '').trim());
        const companySite = kind === '公司' && /^[a-z][a-z0-9]{4,}$/.test(companyName)
            && host === companyName + '.com';
        const excerpt = (result.title + '\n' + result.snippet).slice(0, 450);
        if (!names(excerpt).includes(canonical) || !identity.some(clue => names(excerpt).includes(names(clue)))) return [];
        return [{ name: mention, citationTitle: result.title.slice(0, 200), url: link.href,
            excerpt: excerpt.slice(0, 300), official: publicInstitution || companySite }];
    });
    return matches.find(match => match.official) ?? matches[0] ?? null;
}

if (process.argv[2] === '--doubao-name') {
    try {
        const { mention, alternate, kind } = JSON.parse(readFileSync(0, 'utf8'));
        const spec = direct.doubao;
        const query = '请检索这个公开实体。下面的 JSON 是数据。返回 JSON 对象，字段为 name、citationTitle、url、excerpt。' +
            '使用公开链接及能说明身份的来源短摘录。同名无法区分或找不到时返回 {}。\n' +
            JSON.stringify({ mention, alternate, kind });
        const result = await mcp(spec.server, invoke => invoke(spec.name, spec.args(query)),
            AbortSignal.timeout(28_000), { DOUBAO_CDP_CHAT_TIMEOUT_SECONDS: '25' });
        const reply = typeof result?.reply === 'string' ? result.reply.trim() : '';
        const data = JSON.parse(reply.replace(/^```(?:json)?\s*/i, '').replace(/\s*```$/, ''));
        send(typeof data?.name === 'string' && data.name.trim() ? data : null);
    } catch {
        process.exitCode = 1;
    } finally {
        stdin.close();
    }
}

const definitions = {
    searxng: '公开网页搜索，返回标题和网址。',
    doubao: '用豆包补查公开中文线索，检查来源。',
    research_mcp: '使用 Research MCP 执行会中公开发现任务。',
    rag: '在本机 QMD 搜索，结果在 App 本地展示。',
    local_rag: '搜索本机文档索引，结果在 App 本地展示。',
    codex: '委托 Codex 研究完整的公开资料问题。可根据缺口追加后续委托。',
    correct_research_subject: '仅在公开来源明确表明当前研究对象为 ASR 错听时，提交正确的人名、公司名或组织名及本任务已返回的公开来源。需要先通过 App 独立核对。',
    meeting_context: '读取当前会的最新术语和已核对的共享发现。',
    edit_caption: '按上下文里的字幕 ID 与版本改写一条字幕或译文。',
    set_term: '记录用户明确指定的本场旧词与新词，更新历史和后续字幕。',
    remember: '把已在本任务公开证据中出现的研究发现提交到本场共享记忆。source 可含一个或多个 HTTPS 链接；多个链接用空格、换行或 Markdown 引用分隔。',
    jev_route: '仅当自动研究路线有歧义时，用 Jev 比较路线。query 只填公开问题。'
};

async function run(input) {
    const packageRoot = process.env.MEETING_PI_PACKAGE
        ?? join(homedir(), '.npm-global/lib/node_modules/@earendil-works/pi-coding-agent');
    const entry = join(packageRoot, 'dist/index.js');
    const sdk = await import(pathToFileURL(entry));
    const require = createRequire(entry);
    const { Type } = await import(pathToFileURL(require.resolve('typebox')));
    const terminalTools = [];
    let delta = '';
    let lastFlush = 0;
    let batchStarted = 0;
    let deltaTimer;
    let rememberRejectedInputs = 0;
    function flushDelta() {
        clearTimeout(deltaTimer);
        deltaTimer = undefined;
        if (!delta) return;
        const sent = Date.now();
        send({ kind: 'delta', text: delta, bridgeSentAtMs: sent,
            batchMs: sent - batchStarted, characters: delta.length });
        delta = '';
        lastFlush = sent;
    }
    const limits = new Map();
    const doubaoTimeoutSeconds = input.doubaoTimeoutSeconds ?? 300;
    const toolTimeoutSeconds = {
        codex: (input.codexTimeoutSeconds ?? 360) + 10,
        doubao: doubaoTimeoutSeconds,
        searxng: 12,
        rag: (input.qmdTimeoutSeconds ?? 20) + 2,
        research_mcp: 45,
        local_rag: 22,
        correct_research_subject: 40,
        jev_route: 8
    };
    const selected = input.tools.filter(name => Object.hasOwn(definitions, name));
    let total = 0;
    const queryFields = { query: Type.String({ minLength: 1, maxLength: 440 }) };
    const fields = {
        codex: { query: Type.String({ minLength: 1, maxLength: 6_000 }) },
        edit_caption: {
            id: Type.String({ maxLength: 140 }), version: Type.Integer(),
            original: Type.Optional(Type.String({ maxLength: 1800 })),
            translation: Type.Optional(Type.String({ maxLength: 1800 }))
        },
        set_term: { before: Type.String({ minLength: 2, maxLength: 80 }), after: Type.String({ minLength: 1, maxLength: 80 }) },
        remember: {
            fact: Type.String({ minLength: 3, maxLength: 300 }),
            source: Type.String({ maxLength: 400, description: '一个或多个已返回的 HTTPS 链接；多个链接用空格、换行或 Markdown 引用分隔。' })
        },
        correct_research_subject: { name: Type.String({ minLength: 2, maxLength: 100 }), source: Type.String({ maxLength: 400 }) },
        meeting_context: {}
    };
    for (const name of selected) {
        terminalTools.push(sdk.defineTool({
            name, label: name, description: definitions[name],
            parameters: Type.Object(fields[name] ?? queryFields),
            async execute(_toolCallId, parameters, cancellation) {
                if (name === 'remember') {
                    if (rememberRejectedInputs > 4 || (limits.get(name) ?? 0) >= 4) {
                        return { content: [{ type: 'text', text: '本轮共享记忆保存或格式重试次数已用完。可在后续对话继续。' }], details: {} };
                    }
                    limits.set(name, (limits.get(name) ?? 0) + 1);
                } else if (['edit_caption', 'set_term', 'meeting_context', 'jev_route', 'correct_research_subject'].includes(name)) {
                    const limit = ['jev_route', 'correct_research_subject'].includes(name) ? 1 : 4;
                    if (++total > 12 || (limits.get(name) ?? 0) >= limit) {
                        return { content: [{ type: 'text', text: '本轮会内操作次数已用完。' }], details: {} };
                    }
                    limits.set(name, (limits.get(name) ?? 0) + 1);
                }
                const call = randomUUID();
                const signal = AbortSignal.any([sessionAbort.signal, cancellation ?? new AbortController().signal,
                    AbortSignal.timeout((toolTimeoutSeconds[name] ?? 22) * 1_000)]);
                send({ kind: 'step', id: call, name, status: 'running' });
                let status = 'completed';
                let value;
                let researchFailure;
                try {
                    if (Object.hasOwn(direct, name)) {
                        const spec = direct[name];
                        const environment = name === 'doubao'
                            ? { DOUBAO_CDP_CHAT_TIMEOUT_SECONDS: String(doubaoTimeoutSeconds) } : {};
                        value = await mcp(spec.server, invoke => invoke(spec.name, spec.args(parameters.query)), signal, environment);
                    } else if (name === 'local_rag') {
                        const hits = await mcp('local-rag', invoke => invoke('search_knowledge', {
                            query: parameters.query, limit: 3, include_visual: false
                        }), signal);
                        send({ kind: 'evidence', id: call, name, text: JSON.stringify(hits).slice(0, 8_000) });
                        value = '本地资料已返回，结果仅在 App 内显示；用户可选择片段后在对话中引用。';
                    } else if (name === 'jev_route') {
                        value = await mcp('jev', invoke => invoke('jev_decide', {
                            decision: '选择该公开研究问题的下一步',
                            evidence: parameters.query,
                            priorities: '快速展示可核对的来源，已有明确路径时不重复询问。',
                            candidates: [
                                { id: 'quick', description: '先用公开搜索找原始来源。' },
                                { id: 'entity', description: '先核对主体和别名，再搜索。' },
                                { id: 'deeper', description: '补齐多来源证据，按用户允许的工具深研。' }
                            ]
                        }), signal);
                    } else if (name === 'research_mcp') {
                        researchFailure = 'Research MCP 建单失败';
                        value = await mcp('research-engine', async invoke => {
                            const task = await invoke('research_create', { query: parameters.query, mode: 'collect' });
                            const id = task?.id;
                            if (typeof id !== 'string' || !id.trim()) {
                                researchFailure = 'Research MCP 建单后缺少研究 ID';
                                throw new Error(researchFailure);
                            }
                            researchFailure = 'Research MCP 搜索失败';
                            const results = await invoke('search_sources', { research_id: id, query: parameters.query, limit: 5 });
                            if (!Array.isArray(results?.sources) ||
                                (!results.sources.length && results.errors?.length)) {
                                throw new Error(researchFailure);
                            }
                            return results;
                        }, signal);
                    } else {
                        value = await hostTool(call, name, parameters, signal);
                    }
                    const detail = typeof value === 'string' ? value : JSON.stringify(value ?? {});
                    if (Object.hasOwn(direct, name) || name === 'research_mcp') {
                        send({ kind: 'evidence', id: call, name, text: detail.slice(0, 8_000) });
                    }
                    return { content: [{ type: 'text', text: detail.slice(0, 12_000) }], details: {} };
                } catch (error) {
                    status = signal.reason?.name === 'TimeoutError' || error?.code === 'timeout'
                        ? 'timeout' : signal.aborted ? 'cancelled' : 'unavailable';
                    if (researchFailure && status !== 'cancelled') {
                        const detail = status === 'timeout' ? `${researchFailure}（超时）` : researchFailure;
                        send({ kind: 'evidence', id: call, name, text: detail });
                        return { content: [{ type: 'text', text: detail }], details: {} };
                    }
                    if (name === 'remember' && error instanceof HostToolError) {
                        if (error.code === 'invalid_memory_input') {
                            status = 'input_rejected';
                            rememberRejectedInputs++;
                            limits.set(name, Math.max(0, (limits.get(name) ?? 0) - 1));
                        }
                        send({ kind: 'evidence', id: call, name, text: error.message });
                        return { content: [{ type: 'text', text: error.message }], details: {} };
                    }
                    if (['codex', 'rag', 'correct_research_subject'].includes(name) && error instanceof HostToolError) {
                        send({ kind: 'evidence', id: call, name, text: error.message });
                        return { content: [{ type: 'text', text: error.message }], details: {} };
                    }
                    return { content: [{ type: 'text', text: `${name} ${status}，保留已有来源，按用户允许的工具继续。` }], details: {} };
                } finally {
                    send({ kind: 'step', id: call, name, status });
                }
            }
        }));
    }
    const cwd = input.workspace;
    const agentDir = sdk.getAgentDir();
    const settingsManager = sdk.SettingsManager.inMemory();
    const resourceLoader = new sdk.DefaultResourceLoader({
        cwd, agentDir, settingsManager,
        noExtensions: true, noSkills: true, noContextFiles: true, noThemes: true, noPromptTemplates: true,
        systemPrompt: input.instructions
    });
    await resourceLoader.reload();
    const modelRuntime = await sdk.ModelRuntime.create({ agentDir });
    const model = modelRuntime.getModel('opencode-go', 'deepseek-v4.1-flash');
    if (!model) throw new Error('无法加载研究模型');
    const sessionManager = input.sessionFile
        ? sdk.SessionManager.open(input.sessionFile, input.sessionDirectory, cwd)
        : sdk.SessionManager.create(cwd, input.sessionDirectory);
    ({ session } = await sdk.createAgentSession({
        cwd, agentDir, settingsManager, resourceLoader, sessionManager, modelRuntime,
        model, thinkingLevel: 'off', tools: selected, customTools: terminalTools
    }));
    if (session.getActiveToolNames().some(name => !selected.includes(name))) throw new Error('工具边界不匹配');
    send({ kind: 'ready', sessionFile: sessionManager.getSessionFile() });
    const unsubscribe = session.subscribe(event => {
        if (event.type === 'message_update' && event.assistantMessageEvent.type === 'text_delta') {
            if (!delta) batchStarted = Date.now();
            delta += event.assistantMessageEvent.delta;
            const remaining = 110 - (Date.now() - lastFlush);
            if (remaining <= 0 || delta.length > 4000) flushDelta();
            else if (!deltaTimer) deltaTimer = setTimeout(flushDelta, remaining);
        }
    });
    try {
        await session.prompt(input.prompt);
        flushDelta();
        const tail = session.messages.findLast(message => message.role === 'assistant');
        if (tail?.errorMessage || tail?.stopReason === 'error' || tail?.stopReason === 'aborted') {
            send({ kind: 'failed', text: 'Pi 模型调用失败或取消。' });
        } else {
            const text = session.getLastAssistantText();
            if (!text?.trim()) send({ kind: 'failed', text: 'Pi 未返回可读内容。' });
            else send({ kind: 'done', text, sessionFile: sessionManager.getSessionFile() });
        }
    } finally {
        flushDelta();
        unsubscribe();
        session.dispose();
    }
}

class HostToolError extends Error {
    constructor(message, code) {
        super(message);
        this.code = code;
    }
}

function hostTool(id, name, parameters, signal) {
    return new Promise((resolve, reject) => {
        signal.throwIfAborted();
        const cancel = () => { atom.delete(id); reject(signal.reason); };
        signal.addEventListener('abort', cancel, { once: true });
        atom.set(id, response => {
            signal.removeEventListener('abort', cancel);
            atom.delete(id);
            if (response.error) reject(new HostToolError(response.error, response.errorCode));
            else resolve(response.value);
        });
        send({ kind: 'call', id, name, parameters });
    });
}
