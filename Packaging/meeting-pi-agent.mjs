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
    if (['--verify-name', '--search-name', '--doubao-name', '--doubao-policy', '--doubao-batch', '--parse-name-batch', '--source-body', '--source-excerpt'].includes(process.argv[2])) return;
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
    doubao: { server: 'doubao', name: 'doubao_chat', args: (query, budget) => ({ text: query, mode: 'fast', keep_conversation: false, ...budget }) }
};

async function mcp(server, operations, signal, environment = {}) {
    if (!codex) throw new Error('找不到 MCP 配置入口');
    const { stdout } = await exec(codex, ['mcp', 'get', server, '--json'], { timeout: 5_000, signal });
    const config = JSON.parse(stdout);
    const transport = config.transport;
    if (!config.enabled || transport?.type !== 'stdio') throw new Error('服务不可用');
    const extra = Object.fromEntries((transport.env_vars ?? [])
        .filter(key => process.env[key] !== undefined).map(key => [key, process.env[key]]));
    const configuredArgs = transport.args ?? [];
    const overridePath = server === 'doubao' ? process.env.DOUBAO_MCP_SERVER_PATH : undefined;
    let args = configuredArgs;
    if (overridePath !== undefined) {
        if (!overridePath.startsWith('/')) throw new Error('豆包隔离服务路径必须是绝对路径');
        const candidates = configuredArgs.map((value, index) => ({ value, index }))
            .filter(({ value }) => value.startsWith('/') && /\.(?:py|mjs|js)$/i.test(value));
        if (candidates.length !== 1) throw new Error('无法唯一定位已配置的豆包服务脚本');
        args = [...configuredArgs];
        args[candidates[0].index] = overridePath;
    }
    const child = spawn(transport.command, args, {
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

function validatePolicy(value, preset) {
    if (!value || !(30 <= value.execution_seconds && value.execution_seconds < value.client_seconds && value.client_seconds < value.outer_seconds && value.outer_seconds <= 720) || value.version !== 1 || value.preset !== preset ||
        !['execution_seconds', 'client_seconds', 'outer_seconds'].every(key => Number.isFinite(value[key]) && value[key] > 0)) {
        throw new Error('豆包预算策略无效');
    }
    return value;
}

async function negotiateBudget(preset, start = performance.now()) {
    const policyResult = await mcp('doubao', invoke => invoke('doubao_policy', { preset }),
        AbortSignal.timeout(15_000));
    const policy = validatePolicy(policyResult, preset);
    const remaining = (start + policy.outer_seconds * 1_000 - performance.now()) / 1_000;
    if (remaining <= 0) throw new Error('豆包外层预算已耗尽');
    return { policy, start, remaining };
}

async function callWithBudget(preset, toolCall, suppliedPolicy, detailedBatch = false) {
    const start = performance.now();
    const negotiated = suppliedPolicy
        ? { policy: validatePolicy(suppliedPolicy, preset), start,
            remaining: Math.min(suppliedPolicy.outer_seconds,
                Number.isFinite(suppliedPolicy.remaining_seconds) ? suppliedPolicy.remaining_seconds : suppliedPolicy.outer_seconds) }
        : await negotiateBudget(preset, start);
    const remaining = Math.min(negotiated.remaining,
        (negotiated.start + negotiated.policy.outer_seconds * 1_000 - performance.now()) / 1_000);
    if (remaining <= 0) throw new Error('豆包外层预算已耗尽');
    const clientMs = Math.floor(Math.min(remaining, negotiated.policy.client_seconds) * 1000);
    const deadline = performance.now() + clientMs;
    const budget = () => {
        const seconds = (deadline - performance.now()) / 1000;
        if (seconds < 30) throw new Error('豆包剩余预算不足');
        return { preset, version: 1, remaining_seconds: seconds };
    };
    const result = await toolCall(budget, AbortSignal.timeout(clientMs));
    if (process.env.DOUBAO_POLICY_DIAGNOSTICS === '1') {
        const { version, preset, execution_seconds, client_seconds, outer_seconds, queue_ms, chat_ms, delivery_state } = result?.diagnostics ?? {};
        process.stderr.write(JSON.stringify({ version, preset, execution_seconds, client_seconds, outer_seconds,
            queue_ms, chat_ms, delivery_state, failure: result?.failure, cleanup: result?.conversation_cleanup }) + '\n');
    }
    const failureCode = typeof result?.failure === 'string' ? result.failure : result?.failure?.code;
    if (!detailedBatch && ((typeof failureCode === 'string' && failureCode.length > 0) ||
        (typeof result?.error_code === 'string' && result.error_code.length > 0))) throw Object.assign(new Error('豆包调用失败'), {
            reason: failureCode || 'unknown_error', retry: result?.retry_after });
    const diagnostics = result?.diagnostics;
    if (!diagnostics || diagnostics.version !== 1 || diagnostics.preset !== preset ||
        !['execution_seconds', 'client_seconds', 'outer_seconds', 'queue_ms', 'chat_ms']
            .every(key => Number.isFinite(diagnostics[key])) ||
        typeof diagnostics.delivery_state !== 'string' ||
        !Object.hasOwn(result, 'conversation_cleanup') || !Object.hasOwn(result, 'failure') ||
        !Object.hasOwn(result, 'error_code')) throw new Error('豆包诊断信息无效');
    return result;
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
        !['人物', '公司', '组织', '术语', '产品', '模型', '作品'].includes(kind) || !Array.isArray(clues)) return null;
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
        const { mention, alternate, kind, budget } = JSON.parse(readFileSync(0, 'utf8'));
        const items = [{ id: 'single', mention, kind, alternate: alternate ?? '' }];
        validateNameBatch({ items });
        const result = await callWithBudget('single', (remaining, signal) =>
            mcp('doubao', invoke => invoke('doubao_resolve_names', { ...remaining(), items }), signal), budget);
        const row = result.results?.[0];
        const source = result.search_results?.flatMap(block => block.results ?? []).find(card => {
            try {
                const url = new URL(card.url);
                return url.protocol === 'https:' && !url.username && !url.password && !url.port &&
                    card.title && card.summary?.includes(row?.name);
            } catch { return false; }
        });
        const valid = !result.invalid_numbering && result.results?.length === 1 && row?.id === 'single'
            && row.status === 'success' && row.answer?.includes(row.name);
        const offset = Math.max(0, (source?.summary.indexOf(row?.name) ?? 0) - 100);
        send(valid && source ? { name: row.name, citationTitle: source.title, url: source.url,
            excerpt: source.summary.slice(offset, offset + 300) } : null);
    } catch {
        process.exitCode = 1;
    } finally {
        stdin.close();
    }
}

if (process.argv[2] === '--doubao-policy') {
    try {
        const input = JSON.parse(readFileSync(0, 'utf8'));
        const preset = input.preset;
        if (!['single', 'batch', 'pi'].includes(preset)) throw new Error('策略预设无效');
        const policy = await mcp('doubao', invoke => invoke('doubao_policy', { preset }), AbortSignal.timeout(15_000));
        send(validatePolicy(policy, preset));
    } catch {
        process.exitCode = 1;
    } finally {
        stdin.close();
    }
}

function validateNameBatch(input) {
    if (!Array.isArray(input?.items) || input.items.length < 1 || input.items.length > 6) throw new Error('无效批次');
    const ids = new Set();
    for (const item of input.items) {
        if (!item || ['id', 'mention', 'kind'].some(key => typeof item[key] !== 'string') ||
            (item.alternate !== undefined && typeof item.alternate !== 'string')) throw new Error('无效条目');
        if (!item.id.trim() || !item.kind.trim() || !item.mention.trim() || item.mention.length > 100 ||
            (item.alternate ?? '').length > 100 || /[\r\n]/.test(item.mention + item.kind + (item.alternate ?? ''))) throw new Error('条目无效');
        if (ids.has(item.id)) throw new Error('重复 ID');
        ids.add(item.id);
    }
}

if (process.argv[2] === '--parse-name-batch') {
    try {
        const input = JSON.parse(readFileSync(0, 'utf8'));
        validateNameBatch(input);
        if (typeof input.reply !== 'string' || !input.reply.trim()) throw new Error('缺少回复');
        const preset = input.preset ?? 'batch';
        if (!['single', 'batch', 'pi'].includes(preset)) throw new Error('策略预设无效');
        const parsed = await mcp('doubao', invoke => invoke('doubao_parse_answer', {
            version: 1, preset, items: input.items.map(({ id, mention, kind, alternate }) =>
                alternate === undefined ? { id, mention, kind } : { id, mention, kind, alternate }),
            reply: input.reply
        }), AbortSignal.timeout(15_000));
        if (!parsed || !Array.isArray(parsed.results)) throw new Error('解析结果无效');
        const parsedIDs = new Set();
        if (parsed.results.length !== input.items.length || parsed.results.some(result =>
            !input.items.some(item => item.id === result.id) || !['success', 'unresolved'].includes(result.status) ||
            parsedIDs.has(result.id) || !parsedIDs.add(result.id))) {
            throw new Error('解析结果条目无效');
        }
        if (input.detailed !== true && (parsed.invalid_numbering || (input.partial !== true && parsed.results.some(result => result.status !== 'success')))) {
            throw new Error('解析结果不完整');
        }
        if (input.detailed === true) send(parsed);
        else send(parsed.results.filter(result => result.status === 'success').map(({ id, name, answer }) => ({ id, name, answer })));
    } catch {
        process.exitCode = 1;
    } finally {
        stdin.close();
    }
}

if (process.argv[2] === '--doubao-batch') {
    try {
        const input = JSON.parse(readFileSync(0, 'utf8'));
        validateNameBatch(input);
        const spec = direct.doubao;
        const result = await callWithBudget('batch', (budget, signal) => mcp(spec.server,
            invoke => invoke('doubao_resolve_names', { ...budget(), items: input.items.map(({ id, mention, kind, alternate }) =>
                alternate === undefined ? { id, mention, kind } : { id, mention, kind, alternate }) }), signal), input.budget, input.detailed === true);
        if (!Array.isArray(result?.results) || result.invalid_numbering || result.results.length !== input.items.length) {
            throw new Error('豆包批量结果无效');
        }
        const ids = new Set();
        if (result.results.some(item => !input.items.some(source => source.id === item.id) ||
            !['success', 'unresolved'].includes(item.status) || ids.has(item.id) || !ids.add(item.id))) {
            throw new Error('豆包批量结果条目无效');
        }
        const suggestions = result.results.filter(item => item.status === 'success' &&
            typeof item.name === 'string' && item.name.trim() && typeof item.answer === 'string')
            .map(({ id, name, answer }) => ({ id, name, answer }));
        send(input.detailed === true ? {
            results: result.results, diagnostics: result.diagnostics, conversation_cleanup: result.conversation_cleanup,
            invalid_numbering: result.invalid_numbering, failure: result.failure, retry_after: result.retry_after
        } : suggestions);
    } catch (error) {
        process.stderr.write('豆包批量校名失败：' + (error?.name === 'TimeoutError' ? '超时' : error?.message === '缺少回复' ? '未收到回复' : '调用或解析失败') + '\n');
        process.exitCode = 1;
    } finally {
        stdin.close();
    }
}

// Only fetch public HTTPS pages. Pin the validated IPv4 address for this request;
// never follow redirects, inherit credentials, or pass meeting context to the site.
if (process.argv[2] === '--source-body') {
    try {
        const { lookup } = await import('node:dns/promises');
        const { isIP, BlockList } = await import('node:net');
        const { get } = await import('node:https');
        const { writeFileSync } = await import('node:fs');
        const target = new URL(JSON.parse(readFileSync(0, 'utf8')).url);
        if (target.protocol !== 'https:' || target.port || target.username || target.password ||
            isIP(target.hostname) || !/^[a-z0-9.-]+\.[a-z]{2,}$/i.test(target.hostname) ||
            /\.(local|localhost|internal|lan|home|test|invalid)$/i.test(target.hostname)) throw Error();
        const blocked = new BlockList();
        for (const [ip, bits] of [['0.0.0.0',8],['10.0.0.0',8],['100.64.0.0',10],['127.0.0.0',8],
            ['169.254.0.0',16],['172.16.0.0',12],['192.0.0.0',24],['192.0.2.0',24],['192.88.99.0',24],
            ['192.168.0.0',16],['198.18.0.0',15],['198.51.100.0',24],['203.0.113.0',24],['224.0.0.0',3]]) {
            blocked.addSubnet(ip, bits);
        }
        const { address } = await lookup(target.hostname, { family: 4 });
        if (blocked.check(address)) throw Error();
        const response = await new Promise((resolve, reject) => {
            get(target, { agent: false, family: 4, lookup: (_, opts, cb) => cb(null, address, 4),
                signal: AbortSignal.timeout(/\.pdf$/i.test(target.pathname) ? 20000 : 10000)
            }, resolve).on('error', reject);
        });
        const type = response.headers['content-type'] ?? '';
        if (response.statusCode !== 200 || !/^(application\/pdf|text\/(html|plain))\b/i.test(type)) {
            response.destroy();
            throw Error();
        }
        let size = 0;
        const chunks = [];
        for await (const chunk of response) {
            size += chunk.length;
            if (size > 16 * 1024 * 1024) throw Error();
            chunks.push(chunk);
        }
        const bytes = Buffer.concat(chunks);
        if (bytes.subarray(0, 5).toString() === '%PDF-') {
            writeFileSync('source.pdf', bytes, {flag:'wx', mode:0o600});
            send('pdf');
        } else {
            const text = new TextDecoder(/charset=["']?gb/i.test(type) ? 'gb18030' : 'utf-8').decode(bytes)
                .replace(/<(script|style|noscript)\b[^>]*>[\s\S]*?<\/\1>/gi, ' ')
                .replace(/<[^>]{1,2048}>/g, ' ').replace(/&nbsp;/gi, ' ').replace(/&amp;/g, '&')
                .replace(/\s+/g, ' ').trim();
            send(text.slice(0, 200000));
        }
    } catch { process.exitCode = 1; }
    finally { stdin.close(); }
}

if (process.argv[2] === '--source-excerpt') {
    try {
        const { url } = JSON.parse(readFileSync(0, 'utf8'));
        const canonical = raw => {
            try {
                const target = new URL(raw);
                if (target.protocol !== 'https:' || target.username || target.password) return null;
                target.hash = '';
                target.pathname = target.pathname.replace(/\/+$/, '') || '/';
                return target.href;
            } catch { return null; }
        };
        const source = canonical(url);
        if (!source || source.length > 400) throw new Error('来源链接无效');
        const spec = direct.searxng;
        const target = new URL(source);
        const terms = decodeURIComponent(target.pathname).match(/[\p{L}\p{N}]{2,}/gu)?.slice(-6).join(' ') ?? '';
        const excerpt = await mcp(spec.server, async invoke => {
            const site = 'site:' + target.hostname;
            const first = terms.split(' ')[0];
            const queries = new Set(['"' + source + '"', (site + ' ' + terms).trim(), (site + ' ' + first).trim()]);
            for (const query of queries) {
                const result = await invoke(spec.name, { query, top_k: 12 });
                if (!Array.isArray(result?.results)) continue;
                const hit = result.results.find(item => canonical(item.url) === source &&
                    typeof item.snippet === 'string' && item.snippet.trim().length >= 6);
                if (hit) return hit.snippet.trim().slice(0, 800);
            }
            return null;
        }, AbortSignal.timeout(7_000));
        send(excerpt);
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
    remember: '可选。异步提交公开研究线索，写清主体。提供已有链接即可，缺少链接时仅保留线索。不要发送私人材料、会议原话或推断。无需等待或重试。',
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
    const submitted = new Set();
    const failures = new Map();
    const seenQueries = new Map();
    const researchTime = (input.runSeconds ?? 600) * 800;
    const deadline = performance.now() + researchTime;
    const report = '请立即使用已有信息生成报告，明确标注缺口，不再补查。';
    const skip = text => ({ content: [{ type: 'text', text }], details: {} });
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
    // A running earlier app may load the updated helper before its next launch.
    if (input.tools.includes('doubao') && !input.doubaoPolicy && input.doubaoTimeoutSeconds) {
        try { input.doubaoPolicy = (await negotiateBudget('pi')).policy; }
        catch { /* Only this tool will report unavailable. */ }
    }
    const toolTimeoutSeconds = {
        codex: (input.codexTimeoutSeconds ?? 360) + 10,
        doubao: input.doubaoPolicy?.client_seconds,
        searxng: 12,
        rag: (input.qmdTimeoutSeconds ?? 20) + 2,
        research_mcp: 45,
        local_rag: 22,
        correct_research_subject: input.correctionTimeoutSeconds ?? 78,
        remember: 4,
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
            source: Type.Optional(Type.String({ maxLength: 2000, description: '最多四个已返回的 HTTPS 链接，空格或换行分隔。' }))
        },
        correct_research_subject: { name: Type.String({ minLength: 2, maxLength: 100 }), source: Type.String({ maxLength: 400 }) },
        meeting_context: {}
    };
    for (const name of selected) {
        terminalTools.push(sdk.defineTool({
            name, label: name, description: definitions[name],
            parameters: Type.Object(fields[name] ?? queryFields),
            async execute(_toolCallId, parameters, cancellation) {
                const remaining = Math.floor(deadline - performance.now());
                if (remaining <= 0) return skip(report);
                if (['searxng', 'doubao', 'research_mcp', 'codex', 'rag', 'local_rag'].includes(name)) {
                    if ((failures.get(name) ?? 0) >= 2) return skip('该渠道暂不可用，请改用已授权的其他渠道或直接交付。');
                    const query = JSON.stringify([name, parameters.query.trim()]);
                    if ((seenQueries.get(query) ?? 0) >= 2) return skip('同一查询已执行两次，使用现有结果继续。');
                    seenQueries.set(query, (seenQueries.get(query) ?? 0) + 1);
                }
                if (name === 'remember') {
                    const key = JSON.stringify([parameters.fact.trim(), parameters.source?.trim()]);
                    if (submitted.has(key) || submitted.size >= 12) return skip('无需再提交记忆，请继续整理报告。');
                    submitted.add(key);
                } else if (['edit_caption', 'set_term', 'meeting_context', 'jev_route', 'correct_research_subject'].includes(name)) {
                    const limit = ['jev_route', 'correct_research_subject'].includes(name) ? 1 : 4;
                    if (++total > 12 || (limits.get(name) ?? 0) >= limit) {
                        return { content: [{ type: 'text', text: '本轮会内操作次数已用完。' }], details: {} };
                    }
                    limits.set(name, (limits.get(name) ?? 0) + 1);
                }
                const call = randomUUID();
                const signal = AbortSignal.any([sessionAbort.signal, cancellation ?? new AbortController().signal,
                    AbortSignal.timeout(Math.min(remaining, (toolTimeoutSeconds[name] ?? 22) * 1_000))]);
                send({ kind: 'step', id: call, name, status: 'running' });
                let status = 'completed';
                let value;
                let researchFailure;
                try {
                    if (Object.hasOwn(direct, name)) {
                        const spec = direct[name];
                        if (name === 'doubao') {
                            if (!input.doubaoPolicy) throw new Error('豆包策略不可用');
                            const ticket = await hostTool(call, 'doubao_reserve', {}, signal);
                            let failure = '', retry = 0;
                            try {
                                value = await callWithBudget('pi', (budget, budgetSignal) =>
                                    mcp(spec.server, invoke => invoke(spec.name, spec.args(parameters.query, budget())),
                                        AbortSignal.any([signal, budgetSignal])), input.doubaoPolicy);
                            } catch (error) {
                                failure = error.reason || 'transport_error';
                                retry = error.retry || 0;
                                throw error;
                            } finally {
                                await hostTool(call, 'doubao_finish', { ticket, failure, retry: String(retry) },
                                    AbortSignal.timeout(3000)).catch(() => {});
                            }
                        } else {
                            value = await mcp(spec.server, invoke => invoke(spec.name, spec.args(parameters.query)), signal);
                        }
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
                    failures.delete(name);
                    const detail = typeof value === 'string' ? value : JSON.stringify(value ?? {});
                    if (Object.hasOwn(direct, name) || name === 'research_mcp') {
                        send({ kind: 'evidence', id: call, name, text: detail.slice(0, 8_000) });
                    }
                    return { content: [{ type: 'text', text: detail.slice(0, 12_000) }], details: {} };
                } catch (error) {
                    status = signal.reason?.name === 'TimeoutError' || error?.code === 'timeout'
                        ? 'timeout' : signal.aborted ? 'cancelled' : 'unavailable';
                    if (status !== 'cancelled') failures.set(name, (failures.get(name) ?? 0) + 1);
                    if (name === 'doubao') {
                        const reason = error instanceof HostToolError ? error.message :
                            error.reason === 'rate_limited' ? '豆包限流，暂停调用。' : '豆包暂不可用。';
                        send({ kind: 'evidence', id: call, name, text: reason });
                        return skip(reason + '请使用其他已授权渠道或整理报告，不再调用豆包。');
                    }
                    if (researchFailure && status !== 'cancelled') {
                        const detail = status === 'timeout' ? `${researchFailure}（超时）` : researchFailure;
                        send({ kind: 'evidence', id: call, name, text: detail });
                        return { content: [{ type: 'text', text: detail }], details: {} };
                    }
                    if (name === 'remember') return skip('已跳过本条记录，无需重试，继续交付研究结果。');
                    if (['codex', 'rag', 'correct_research_subject'].includes(name) && error instanceof HostToolError) {
                        send({ kind: 'evidence', id: call, name, text: error.message });
                        return { content: [{ type: 'text', text: error.message + (name === 'correct_research_subject' ? ' 暂用原名称继续研究，注明歧义。' : ' 继续使用已有资料或其他获准渠道。') }], details: {} };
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
    const finishTimer = setTimeout(() => {
        session.setActiveToolsByName([]);
        session.steer(report).catch(() => {});
    }, Math.max(0, deadline - performance.now()));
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
        clearTimeout(finishTimer);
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
