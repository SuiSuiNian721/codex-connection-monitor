import { lstat, open, opendir } from 'node:fs/promises';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { createHash } from 'node:crypto';
import { SessionTitleReader } from './session-titles.mjs';

const MAX_LINE_BYTES = 256 * 1024;
const FILE_BUDGET = 1024 * 1024;
const POLL_BUDGET = 8 * 1024 * 1024;
const CHUNK_BYTES = 64 * 1024;
const PREVIEW_BYTES = 128 * 1024;
const INACTIVE_MS = 30 * 60 * 1000;
const MAX_RESPONSES = 2048;
const MAX_MESSAGES = 20;
const MEASUREMENT_NOTE = '端到端平均吞吐包含推理和工具等待，不代表实时纯生成速度。';
const identifier = (value) => typeof value === 'string' && value.length > 0 && value.length <= 256 && !/[\x00-\x1f]/.test(value) ? value : null;
const number = (value) => typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : null;
const count = (value) => Number.isSafeInteger(value) && value >= 0 ? value : null;
const timestamp = (value) => typeof value === 'string' && Number.isFinite(Date.parse(value)) ? new Date(value).toISOString() : null;
const maximum = (left, right) => left === null ? right : right === null ? left : Math.max(left, right);
const bounded = (value, fallback, limit) => Number.isInteger(value) && value > 0 ? Math.min(value, limit) : fallback;
const identity = (info) => `${info.dev}:${info.ino}:${info.birthtimeMs}`;
const turnKey = (sessionId, turnId) => JSON.stringify([sessionId, turnId]);
const dayDirectories = (root, day) => [
  join(root, String(day.getFullYear()), String(day.getMonth() + 1).padStart(2, '0'), String(day.getDate()).padStart(2, '0')),
  join(root, String(day.getUTCFullYear()), String(day.getUTCMonth() + 1).padStart(2, '0'), String(day.getUTCDate()).padStart(2, '0')),
];

// 仅在索引不可用时遍历实际存在的日期目录。每层收集完即关闭目录句柄。
async function* historyDays(root) {
  async function folders(parent, pattern) {
    const names = [];
    try {
      const info = await lstat(parent);
      if (!info.isDirectory() || info.isSymbolicLink()) return names;
      const stream = await opendir(parent);
      let visited = 0;
      for await (const entry of stream) {
        if (entry.isDirectory() && !entry.isSymbolicLink() && pattern.test(entry.name)) names.push(join(parent, entry.name));
        if (++visited >= 1024) break;
      }
    } catch { /* 可选的旧目录不可读时继续轮询近期文件。 */ }
    return names.sort().reverse();
  }
  for (const year of await folders(root, /^\d{4}$/)) {
    for (const month of await folders(year, /^(0[1-9]|1[0-2])$/)) {
      yield* await folders(month, /^(0[1-9]|[12]\d|3[01])$/);
    }
  }
}

// 索引只提供候选路径。目录层级、链接和会话头仍需分别核对。
function rolloutPath(root, value) {
  if (typeof value !== 'string' || !isAbsolute(value)) return null;
  const path = resolve(process.platform === 'win32' ? value.replace(/^\\\\\?\\(?=[a-z]:\\)/i, '') : value);
  const parts = relative(root, path).split(sep);
  return parts.length === 4 && /^\d{4}$/.test(parts[0]) && /^\d{2}$/.test(parts[1]) && /^\d{2}$/.test(parts[2]) &&
    /^[^<>:"/\\|?*\x00-\x1f]+\.jsonl$/.test(parts[3]) ? path : null;
}
const labelText = (value, limit = 256) => typeof value === 'string'
  ? [...value.replace(/[\x00-\x1f\x7f]/g, ' ').replace(/\s+/g, ' ').trim()].slice(0, limit).join('') || null : null;
const metadata = (payload) => ({
  model: identifier(payload.model),
  effort: identifier(payload.effort ?? payload.reasoning_effort),
  provider: identifier(payload.model_provider_id ?? payload.model_provider),
});
const epochTimestamp = (value) => count(value) !== null && value <= 8640000000000000 ? new Date(value).toISOString() : null;
const taskTimestamp = (value) => timestamp(value) ?? (count(value) !== null ? epochTimestamp(value * 1000) : null);
const messageOrder = (left, right) => Number(right.phase === 'final_answer') - Number(left.phase === 'final_answer')
  || (Date.parse(right.completedAt) || right.observedAt) - (Date.parse(left.completedAt) || left.observedAt)
  || right.observedAt - left.observedAt;

function measureMessage(payload, at) {
  const { item } = payload;
  let characters = 0;
  let validContent = Array.isArray(item.content);
  if (validContent) {
    for (const part of item.content) {
      if (part?.type !== 'Text') continue;
      if (typeof part.text !== 'string') { validContent = false; break; }
      // Count Unicode code points, including whitespace and punctuation. Do not
      // retain a message body or split it into a persistent character array.
      for (const character of part.text) characters++;
    }
  }
  if (!validContent) characters = null;
  const startedAt = epochTimestamp(payload.started_at_ms);
  const completedAt = epochTimestamp(payload.completed_at_ms);
  const missingTiming = payload.started_at_ms == null || payload.completed_at_ms == null;
  const durationMs = startedAt && completedAt && payload.completed_at_ms >= payload.started_at_ms ? payload.completed_at_ms - payload.started_at_ms : null;
  const reason = missingTiming ? 'missing-timing'
    : !startedAt || !completedAt || !(durationMs > 0) ? 'invalid-timing'
      : durationMs < 1000 ? 'short-window'
        : !validContent ? 'invalid-content'
          : characters === 0 ? 'empty-output' : null;
  return {
    itemId: item.id, phase: item.phase, startedAt, completedAt, durationMs, characters,
    charactersPerSecond: reason === null ? characters * 1000 / durationMs : null,
    reason, observedAt: at ? Date.parse(at) : 0,
  };
}

export class TelemetryCollector {
  #home;
  #lookbackDays;
  #maxFiles;
  #maxTurns;
  #files = new Map();
  #turns = new Map();
  #warnings = new Set();
  #source = { scannedFiles: 0, errors: 0, truncatedFiles: 0, pendingFiles: 0 };
  #updatedAt = null;
  #polling = null;
  #sequence = 0;
  #readCursor = 0;
  #sessionTitles;
  #getLiveThreadIds;
  #historyDays = null;

  constructor({ codexHome, lookbackDays = 3, maxFiles = 80, maxTurns = 200, getLiveThreadIds = () => [] }) {
    this.#home = resolve(codexHome);
    this.#lookbackDays = bounded(lookbackDays, 3, 31);
    this.#maxFiles = bounded(maxFiles, 80, 500);
    this.#maxTurns = bounded(maxTurns, 200, 2000);
    this.#sessionTitles = new SessionTitleReader({ codexHome: this.#home });
    this.#getLiveThreadIds = getLiveThreadIds;
  }

  async poll() {
    // Concurrent status requests share one cursor update.
    if (!this.#polling) this.#polling = this.#poll().finally(() => { this.#polling = null; });
    return this.#polling;
  }

  async #poll() {
    const candidates = await this.#discover();
    const retained = new Set(candidates.map(({ path }) => path));
    for (const path of this.#files.keys()) if (!retained.has(path)) this.#files.delete(path);
    this.#source.scannedFiles = candidates.length;
    let remaining = POLL_BUDGET;
    const spent = new Map();
    const read = async (candidate, budget) => {
      const used = spent.get(candidate) ?? 0;
      try {
        const bytes = await this.#read(candidate, Math.min(budget, FILE_BUDGET - used, remaining));
        remaining -= bytes;
        spent.set(candidate, used + bytes);
      } catch (error) {
        if (error.code !== 'ENOENT') this.#error('部分会话文件读取失败；统计可能不完整。');
      }
    };
    // 最新文件先拿到文件头和尾部事件，至少留一半总预算给轮转补读。
    for (const candidate of candidates) {
      if (remaining < POLL_BUDGET / 2 + 2 * PREVIEW_BYTES) break;
      const file = this.#files.get(candidate.path);
      if (!file || (file.offset < candidate.info.size && file.previewSize !== candidate.info.size)) {
        await read(candidate, 2 * PREVIEW_BYTES);
      }
    }
    // Rotate the read order so a large growing file cannot starve other tracked files.
    const start = candidates.length ? this.#readCursor % candidates.length : 0;
    let visited = 0;
    for (; visited < candidates.length && remaining > 0; visited++) {
      const candidate = candidates[(start + visited) % candidates.length];
      if (!spent.has(candidate) || this.#files.get(candidate.path)?.pending) await read(candidate, FILE_BUDGET);
    }
    this.#readCursor = start + visited;
    this.#source.pendingFiles = candidates.filter(({ path, info }) => (this.#files.get(path)?.readThrough ?? 0) < info.size).length;
    this.#trim();
    await this.#sessionTitles.poll(this.#orderedTurns().flatMap(turn => [turn.sessionId, turn.parentSessionId]));
    this.#updatedAt = new Date().toISOString();
  }

  async #discover() {
    const paths = new Set();
    const directories = new Set();
    const root = join(this.#home, 'sessions');
    const now = Date.now();
    let live = new Set();
    try { live = new Set(this.#getLiveThreadIds().filter(identifier).slice(0, 40)); }
    catch { /* 实时接口暂不可用时继续使用历史索引和目录。 */ }
    const owners = new Map();
    const checked = new Map();
    const safeDay = async directory => {
      for (const part of [root, dirname(dirname(directory)), dirname(directory), directory]) {
        if (!checked.has(part)) {
          const info = await lstat(part).catch(() => null);
          checked.set(part, Boolean(info?.isDirectory() && !info.isSymbolicLink()));
        }
        if (!checked.get(part)) return false;
      }
      return true;
    };
    for (let offset = 0; offset < this.#lookbackDays; offset++) {
      for (const directory of dayDirectories(root, new Date(now - offset * 86400000))) directories.add(directory);
    }
    const since = now - this.#lookbackDays * 86400000;
    const indexed = await this.#sessionTitles.recentRollouts([...live], since, this.#maxFiles);
    const fallback = new Set();
    if (indexed === null) {
      this.#historyDays ??= historyDays(root);
      while (fallback.size < 8) {
        const day = await this.#historyDays.next();
        if (day.done) { this.#historyDays = null; break; }
        if (!directories.has(day.value)) fallback.add(day.value);
      }
    } else this.#historyDays = null;
    for (const [id, value] of indexed ?? []) {
      const path = rolloutPath(root, value);
      if (!path) continue;
      paths.add(path);
      owners.set(path, id);
    }
    // Node 20 或索引暂时不可用时，UUIDv7 时间只用于定位目录，不能替代文件头。
    const liveDays = new Map();
    for (const id of live) {
      if (!/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id)) continue;
      const created = new Date(parseInt(id.replaceAll('-', '').slice(0, 12), 16));
      for (const directory of dayDirectories(root, created)) {
        if (directories.has(directory)) continue;
        if (!liveDays.has(directory)) liveDays.set(directory, []);
        liveDays.get(directory).push(id);
      }
    }
    for (const [path, file] of this.#files) {
      // A completion can arrive in a different file after context rotation.
      file.active = this.#turns.get(turnKey(file.sessionId, file.currentTurn))?.status === 'running';
      if (file.active || file.pending || live.has(file.sessionId) || (indexed === null && file.mtimeMs >= since)) paths.add(path);
    }
    let entries = 0;
    const discoveryLimit = Math.max(1024, this.#maxFiles * 16);
    for (const directory of new Set([...liveDays.keys(), ...directories, ...fallback])) {
      if (entries >= discoveryLimit) break;
      if (!await safeDay(directory)) continue;
      try {
        const stream = await opendir(directory);
        for await (const entry of stream) {
          entries++;
          if (entry.isFile() && entry.name.endsWith('.jsonl')) {
            const path = join(directory, entry.name);
            const owner = liveDays.get(directory)?.find(id => entry.name.includes(id));
            if (owner) owners.set(path, owner);
            if (owner || directories.has(directory) || fallback.has(directory)) paths.add(path);
          }
          if (entries >= discoveryLimit) { this.#warn('目录发现达到上限，部分历史文件未纳入统计。'); break; }
        }
      } catch (error) {
        if (error.code !== 'ENOENT') this.#error('部分会话目录无法读取；统计可能不完整。');
      }
    }
    const candidates = [];
    for (const path of paths) {
      try {
        if (!await safeDay(dirname(path))) continue;
        const info = await lstat(path);
        const file = this.#files.get(path);
        const owner = owners.get(path) ?? file?.owner;
        if (fallback.has(dirname(path)) && info.mtimeMs < since && !file && !live.has(owner)) continue;
        if (info.isFile() && !info.isSymbolicLink()) candidates.push({ path, info, owner,
          live: live.has(owner ?? file?.sessionId), active: Boolean(file?.active && now - info.mtimeMs < INACTIVE_MS) });
      } catch (error) {
        if (error.code !== 'ENOENT') this.#error('部分会话文件无法检查；统计可能不完整。');
      }
    }
    const newest = (a, b) => b.info.mtimeMs - a.info.mtimeMs || a.path.localeCompare(b.path);
    candidates.sort(newest);
    const reserved = new Set(candidates.slice(0, Math.ceil(this.#maxFiles / 4)));
    candidates.sort((a, b) => Number(b.live) - Number(a.live) || Number(reserved.has(b)) - Number(reserved.has(a)) ||
      Number(b.active) - Number(a.active) || newest(a, b));
    if (candidates.length > this.#maxFiles) this.#warn('文件数量超过保留上限，仅统计已跟踪的活动文件和最近文件。');
    return candidates.slice(0, this.#maxFiles);
  }

  async #read({ path, info, owner }, budget) {
    const handle = await open(path, 'r');
    try {
      if (identity(await handle.stat()) !== identity(info)) return 0;
      let file = this.#files.get(path);
      let replaced = file && (file.identity !== identity(info) || info.size < file.offset || info.size < file.readThrough ||
        (owner && owner !== file.owner && owner !== file.sessionId));
      if (file?.anchor && !replaced) replaced = await this.#anchor(handle, file.offset) !== file.anchor;
      if (!file || replaced) {
        if (replaced) {
          this.#source.truncatedFiles++;
          this.#warn('检测到会话文件截断或替换，已从文件开头重新识别。');
        }
        file = { identity: identity(info), offset: 0, anchor: null, skipping: false, oversized: false, sessionId: null, currentTurn: null, active: false, pending: false, settings: {}, displayMetadata: {}, headerSeen: false, inheritedHistory: false, historyStart: null };
        this.#files.set(path, file);
      }
      file.owner = owner;
      file.mtimeMs = info.mtimeMs;
      let position = file.offset;
      let pending = Buffer.alloc(0);
      let consumed = 0;
      const preview = info.size - position > budget && file.previewSize !== info.size && budget >= 2 * PREVIEW_BYTES;
      const forwardBudget = preview ? budget - PREVIEW_BYTES : budget;
      while (consumed < forwardBudget && position < info.size) {
        const buffer = Buffer.allocUnsafe(Math.min(CHUNK_BYTES, forwardBudget - consumed, info.size - position));
        const { bytesRead } = await handle.read(buffer, 0, buffer.length, position);
        if (!bytesRead) break;
        consumed += bytesRead;
        position += bytesRead;
        let begin = 0;
        while (begin < bytesRead) {
          const newline = buffer.indexOf(10, begin);
          const end = newline < 0 || newline >= bytesRead ? bytesRead : newline;
          const segment = buffer.subarray(begin, end);
          if (!file.skipping) {
            if (pending.length + segment.length > MAX_LINE_BYTES) {
              pending = Buffer.alloc(0);
              file.skipping = true;
              if (!file.oversized) { file.oversized = true; this.#source.truncatedFiles++; }
              this.#warn('已跳过超过 256 KiB 的记录，统计可能不完整。');
            } else {
              pending = pending.length ? Buffer.concat([pending, segment]) : Buffer.from(segment);
            }
          }
          if (end < bytesRead) {
            if (!file.skipping && pending.length) this.#parse(pending, file);
            pending = Buffer.alloc(0);
            file.skipping = false;
            file.offset = position - bytesRead + end + 1;
            begin = end + 1;
          } else {
            if (file.skipping) file.offset = position;
            break;
          }
        }
      }
      // Incomplete lines are reread from their byte boundary next time. No raw
      // conversation fragment is retained in collector state between polls.
      file.pending = file.offset < info.size;
      file.readThrough = position;
      file.backlog = position < info.size;
      file.anchor = file.offset ? await this.#anchor(handle, file.offset) : null;
      if (preview && file.headerSeen && file.sessionId) {
        consumed += await this.#readTail(handle, info.size, file);
        file.previewSize = info.size;
      }
      return consumed;
    } finally {
      await handle.close();
    }
  }

  async #readTail(handle, size, file) {
    // 预读不推进顺序游标，也不沿用跳过区间之前的轮次或模型设置。
    // 补读会再次遇到这些事件，沿用同一套响应 ID 去重和整轮累计逻辑。
    const buffer = Buffer.allocUnsafe(PREVIEW_BYTES);
    const { bytesRead } = await handle.read(buffer, 0, PREVIEW_BYTES, size - PREVIEW_BYTES);
    const tail = { ...file, currentTurn: null, settings: {}, displayMetadata: { ...file.displayMetadata }, preview: true, totals: new Map() };
    let begin = buffer.subarray(0, bytesRead).indexOf(10) + 1;
    while (begin > 0 && begin < bytesRead) {
      const end = buffer.indexOf(10, begin);
      if (end < 0 || end >= bytesRead) break;
      if (end > begin) this.#parse(buffer.subarray(begin, end), tail);
      begin = end + 1;
    }
    return bytesRead;
  }

  async #anchor(handle, offset) {
    const length = Math.min(128, offset);
    const buffer = Buffer.alloc(length);
    const { bytesRead } = await handle.read(buffer, 0, length, offset - length);
    return createHash('sha256').update(buffer.subarray(0, bytesRead)).digest('hex');
  }

  #parse(buffer, file) {
    let row;
    try { row = JSON.parse(buffer.toString('utf8')); } catch { this.#error('存在无法解析的 JSONL 记录，已跳过。'); return; }
    if (!row || !row.payload || typeof row.payload !== 'object') return;
    const payload = row.payload;
    const at = timestamp(row.timestamp);
    const firstHeader = row.type === 'session_meta' && !file.headerSeen;
    if (firstHeader) {
      file.headerSeen = true;
      file.inheritedHistory = Object.hasOwn(payload, 'subagent_history_start_ordinal') || identifier(payload.forked_from_id) !== null;
      file.historyStart = count(payload.subagent_history_start_ordinal);
    }
    // Fork files begin with their owner's header, then a copied parent history
    // that can contain another session_meta. Only the declared live suffix
    // belongs to this file's owner; missing boundaries must never invent usage.
    if (!firstHeader && file.inheritedHistory) {
      const ordinal = count(row.ordinal);
      if (file.historyStart === null || ordinal === null) {
        this.#warn('无法确认继承历史边界，已跳过无法归属的记录；统计可能不完整。');
        return;
      }
      if (ordinal < file.historyStart) return;
    }
    if (row.type === 'session_meta') {
      const sessionId = identifier(payload.id) ?? identifier(payload.session_id);
      if ((file.owner && sessionId !== file.owner) || (file.preview && sessionId !== file.sessionId)) {
        this.#warn('索引或预读会话头与线程归属不一致，已跳过不匹配的记录。');
        if (!file.inheritedHistory || firstHeader) file.sessionId = null;
        return;
      }
      if (file.inheritedHistory && !firstHeader && sessionId !== file.sessionId) {
        this.#warn('会话头与文件线程归属不一致，已忽略冲突记录。');
        return;
      }
      if (file.sessionId !== sessionId) { file.currentTurn = null; file.active = false; file.settings = {}; file.displayMetadata = {}; }
      file.sessionId = sessionId;
      // Only the owner header that survived the fork boundary checks may supply
      // display metadata. Never derive a label from a prompt or copied history.
      const parentSessionId = identifier(payload.parent_thread_id);
      const agentLabel = labelText(payload.agent_nickname) ?? labelText(payload.agent_path);
      if (parentSessionId && parentSessionId !== sessionId) file.displayMetadata.parentSessionId = parentSessionId;
      if (agentLabel) file.displayMetadata.agentLabel = agentLabel;
      const provider = identifier(payload.model_provider);
      if (provider) file.settings.provider = provider;
      return;
    }
    if (Object.hasOwn(payload, 'thread_id') && identifier(payload.thread_id) !== file.sessionId) {
      this.#warn('记录的线程归属与文件不一致，已跳过；统计可能不完整。');
      return;
    }
    if (row.type === 'event_msg' && payload.type === 'thread_settings_applied') {
      const settings = metadata(payload.thread_settings ?? payload);
      for (const [name, value] of Object.entries(settings)) if (value !== null) file.settings[name] = value;
      const current = this.#turns.get(turnKey(file.sessionId, file.currentTurn));
      if (current?.status === 'running') this.#applyMetadata(current, settings, at);
      return;
    }
    const kind = row.type === 'event_msg' ? payload.type : row.type;
    if (!['task_started', 'turn_context', 'token_usage_record', 'task_complete', 'turn_aborted', 'task_interrupted', 'task_failed', 'item_completed'].includes(kind)) return;
    if (kind === 'item_completed' && (row.type !== 'event_msg' || payload.item?.type !== 'AgentMessage'
      || !identifier(payload.item.id) || !['final_answer', 'commentary'].includes(payload.item.phase))) return;
    // Identity must be explicit: a file's last turn is unsafe for usage arriving
    // after compaction, parallel work, or an interrupted turn.
    const id = identifier(payload.turn_id);
    if (!file.sessionId || !id) return;
    const key = turnKey(file.sessionId, id);
    let turn = this.#turns.get(key);
    if (!turn) {
      turn = { id, sessionId: file.sessionId, parentSessionId: null, agentLabel: null, startedAt: null, completedAt: null, status: 'running', model: null, effort: null, provider: null, durationMs: null, ttftMs: null, outputTotal: null, reasoningTotal: null, responses: new Map(), responseOverflow: false, messages: new Map(), warnings: new Set(), metadataAt: {}, lastActivity: 0, sequence: ++this.#sequence };
      this.#turns.set(key, turn);
    }
    turn.parentSessionId ??= file.displayMetadata.parentSessionId ?? null;
    turn.agentLabel ??= file.displayMetadata.agentLabel ?? null;
    turn.lastActivity = Math.max(turn.lastActivity, at ? Date.parse(at) : 0);
    this.#applyMetadata(turn, file.settings, at, true);
    if (kind === 'task_started' || kind === 'turn_context') {
      file.currentTurn = id;
      file.active = turn.status === 'running';
      if (kind === 'task_started') {
        const startedAt = taskTimestamp(payload.started_at) ?? at;
        if (startedAt && (!turn.startedAt || startedAt < turn.startedAt)) turn.startedAt = startedAt;
      } else {
        this.#applyMetadata(turn, metadata(payload), at);
      }
    } else if (kind === 'token_usage_record') {
      this.#usage(turn, payload);
      if (file.preview && payload.turn_token_usage) {
        file.totals.set(id, {
          output: count(payload.turn_token_usage.output_tokens),
          reasoning: count(payload.turn_token_usage.reasoning_output_tokens),
        });
      }
    } else if (kind === 'item_completed') {
      if (!turn.messages.has(payload.item.id)) {
        const measurement = measureMessage(payload, at);
        turn.messages.set(measurement.itemId, measurement);
        if (turn.messages.size > MAX_MESSAGES) {
          // Keep final answers ahead of commentary so progress messages cannot
          // evict the only explicit final result of a turn.
          const retained = [...turn.messages.values()].sort(messageOrder).slice(0, MAX_MESSAGES);
          turn.messages = new Map(retained.map((entry) => [entry.itemId, entry]));
        }
      }
    } else {
      const terminalAt = at ? Date.parse(at) : 0;
      if (terminalAt < (turn.terminalAt ?? 0)) return;
      turn.terminalAt = terminalAt;
      // 预读到结束事件时，文件头的累计值可能早于尚未补读的增量。
      turn.previewTotals = file.preview ? file.totals.get(id) ?? {} : null;
      turn.status = kind === 'task_complete' ? 'completed' : kind === 'task_failed' ? 'failed' : 'interrupted';
      turn.completedAt = taskTimestamp(payload.completed_at) ?? at ?? turn.completedAt;
      turn.startedAt ??= taskTimestamp(payload.started_at);
      turn.durationMs = number(payload.duration_ms) ?? turn.durationMs;
      turn.ttftMs = number(payload.time_to_first_token_ms) ?? turn.ttftMs;
      if (file.currentTurn === id) file.active = false;
    }
    if (this.#turns.size > this.#maxTurns * 2) this.#trim();
  }

  #applyMetadata(turn, values, at, onlyMissing = false) {
    for (const name of ['model', 'effort', 'provider']) {
      if (!values[name] || (onlyMissing && turn[name])) continue;
      const age = at ? Date.parse(at) : 0;
      if (turn[name] === null || age >= (turn.metadataAt[name] ?? 0)) {
        turn[name] = values[name];
        turn.metadataAt[name] = age;
      }
    }
  }

  #usage(turn, payload) {
    const total = payload.turn_token_usage;
    if (total && typeof total === 'object') {
      // Turn counters are cumulative snapshots, including across context files.
      turn.outputTotal = maximum(turn.outputTotal, count(total.output_tokens));
      turn.reasoningTotal = maximum(turn.reasoningTotal, count(total.reasoning_output_tokens));
    }
    const responseId = identifier(payload.response_id);
    const usage = payload.usage;
    if (!responseId || !usage || typeof usage !== 'object') return;
    const previous = turn.responses.get(responseId);
    if (!previous && turn.responses.size >= MAX_RESPONSES) {
      turn.responseOverflow = true;
      turn.warnings.add('响应明细达到保留上限；缺少整轮累计值时不计算 token 总量。');
      return;
    }
    turn.responses.set(responseId, {
      output: maximum(previous?.output ?? null, count(usage.output_tokens)),
      reasoning: maximum(previous?.reasoning ?? null, count(usage.reasoning_output_tokens)),
    });
  }

  #orderedTurns() {
    return [...this.#turns.values()].sort((a, b) => b.lastActivity - a.lastActivity || b.sequence - a.sequence);
  }

  #trim() {
    if (this.#turns.size <= this.#maxTurns) return;
    const ordered = this.#orderedTurns();
    for (const turn of ordered.slice(this.#maxTurns)) this.#turns.delete(turnKey(turn.sessionId, turn.id));
    this.#warn('轮次数量超过保留上限，仅保留最近活动记录。');
  }

  #warn(message) { if (this.#warnings.size < 16) this.#warnings.add(message); }
  #error(message) { this.#source.errors++; this.#warn(message); }

  #sessionTitle(turn) {
    const ownTitle = this.#sessionTitles.get(turn.sessionId);
    if (ownTitle || !turn.agentLabel) return ownTitle;
    const parentTitle = this.#sessionTitles.get(turn.parentSessionId);
    if (!parentTitle) return labelText(`子任务 ${turn.agentLabel}`);
    // Reserve room for the explicit subtask label even when the parent title is long.
    const suffix = labelText(`子任务 ${turn.agentLabel}`, 252);
    return `${labelText(parentTitle, 256 - [...suffix].length - 3)} · ${suffix}`;
  }

  snapshot() {
    const pending = new Set();
    const recent = new Set();
    for (const file of this.#files.values()) {
      if (file.backlog) pending.add(file.sessionId);
      if (Date.now() - file.mtimeMs <= INACTIVE_MS) recent.add(turnKey(file.sessionId, file.currentTurn));
    }
    return {
      updatedAt: this.#updatedAt,
      source: { ...this.#source },
      turns: this.#orderedTurns().map((turn) => {
        const syncing = pending.has(turn.sessionId);
        let status = turn.status;
        if (status === 'running') {
          if (syncing) status = 'syncing';
          else if (Date.now() - turn.lastActivity > INACTIVE_MS && !recent.has(turnKey(turn.sessionId, turn.id))) status = 'incomplete';
        }
        const sum = (field) => {
          if (syncing || turn.responseOverflow || !turn.responses.size) return null;
          let result = 0;
          for (const response of turn.responses.values()) {
            if (response[field] === null) return null;
            result += response[field];
          }
          return Number.isSafeInteger(result) ? result : null;
        };
        const preview = syncing && turn.previewTotals;
        const outputTokens = preview ? preview.output ?? null : turn.outputTotal ?? sum('output');
        const reasoningTokens = preview ? preview.reasoning ?? null : turn.reasoningTotal ?? sum('reasoning');
        const selectedMessage = [...turn.messages.values()].sort(messageOrder)[0];
        const messageOutput = selectedMessage ? {
          itemId: selectedMessage.itemId, phase: selectedMessage.phase,
          startedAt: selectedMessage.startedAt, completedAt: selectedMessage.completedAt,
          durationMs: selectedMessage.durationMs, characters: selectedMessage.characters,
          charactersPerSecond: selectedMessage.charactersPerSecond, reason: selectedMessage.reason,
        } : null;
        const warnings = [MEASUREMENT_NOTE, ...turn.warnings];
        if (outputTokens === null) warnings.push('缺少可归属本轮的 token 用量，无法计算平均吞吐。');
        if (turn.ttftMs === null) warnings.push('来源未提供首 token 耗时。');
        if (turn.durationMs === null) warnings.push('来源未提供整轮耗时。');
        return {
          id: turn.id, sessionId: turn.sessionId,
          sessionTitle: this.#sessionTitle(turn),
          startedAt: turn.startedAt, completedAt: turn.completedAt, status,
          model: turn.model, effort: turn.effort, provider: turn.provider,
          outputTokens, reasoningTokens, durationMs: turn.durationMs, ttftMs: turn.ttftMs,
          throughputTps: turn.status === 'completed' && outputTokens !== null && turn.durationMs > 0 ? outputTokens * 1000 / turn.durationMs : null,
          messageOutput,
          warnings,
        };
      }),
      warnings: this.#source.pendingFiles > 0
        ? ['历史记录同步中，剩余 ' + this.#source.pendingFiles + ' 个文件。', ...this.#warnings] : [...this.#warnings],
    };
  }
}
