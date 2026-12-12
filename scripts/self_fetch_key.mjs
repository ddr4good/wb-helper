// WorkBuddy 零介入凭证自取（skill 标准组件）
// 流程：重启应用(带 --inspect) → CDP 取 atRestSecretKey → 内存中解密登录态信封
//       → 写入 skill config/（600）→ 写 logs/self_fetch_result.json（供应用重启后新会话接续）
//       → 恢复应用普通启动
// 安全约定：atRestSecretKey 与明文 token 全程只在内存；stdout 只输出结构验证结果
// 用法: node scripts/self_fetch_key.mjs [--config-dir <dir>]
import { createDecipheriv, createHash } from 'node:crypto';
import { execFileSync, spawn } from 'node:child_process';
import { readFileSync, writeFileSync, mkdirSync, chmodSync, existsSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import net from 'node:net';

const PORT = 9229;
const IS_WIN = process.platform === 'win32';
const HOME = os.homedir();
const INFO = IS_WIN
  ? path.join(process.env.APPDATA || HOME,
      'CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info')
  : path.join(HOME,
      'Library/Application Support/CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info');
const SKILL_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const OUT_DIR = process.argv.includes('--config-dir')
  ? process.argv[process.argv.indexOf('--config-dir') + 1]
  : path.join(SKILL_DIR, 'config');
const RESULT_FILE = path.join(SKILL_DIR, 'logs', 'self_fetch_result.json');

const sleep = (ms) => new Promise(r => setTimeout(r, ms));

function fail(obj) {
  console.log(JSON.stringify(Object.assign({ ok: false }, obj)));
  process.exitCode = 1;   // 逻辑失败必须是非 0 退出，否则调用方误判成功
}

function waitPort(port, timeoutMs) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    const tryOnce = () => {
      const s = net.connect(port, '127.0.0.1');
      s.on('connect', () => { s.end(); resolve(true); });
      s.on('error', () => {
        s.destroy();
        if (Date.now() - t0 > timeoutMs) resolve(false);
        else setTimeout(tryOnce, 500);
      });
    };
    tryOnce();
  });
}

const b64d = (s) => Buffer.from(s + '='.repeat((-s.length) % 4), 'base64url');

function buildFieldAad(keyId) {
  const lp = (s) => {
    const b = Buffer.from(s, 'utf-8');
    const l = Buffer.alloc(4); l.writeUInt32BE(b.length);
    return Buffer.concat([l, b]);
  };
  const u32 = (v) => { const b = Buffer.alloc(4); b.writeUInt32BE(v); return b; };
  return Buffer.concat([
    Buffer.from('WB-AAD\x00', 'binary'), Buffer.from([1]),
    lp('WBEV1'), lp('sym-v1'), u32(1), lp(keyId),
    Buffer.from([2, 0, 0]),
  ]);
}

function gcmDecrypt(key, nonce, ct, tag, aad) {
  const d = createDecipheriv('aes-256-gcm', key, nonce);
  d.setAAD(aad);
  d.setAuthTag(tag);
  return Buffer.concat([d.update(ct), d.final()]);
}

async function cdpEvaluate(ws, id, expression) {
  return new Promise((resolve) => {
    const onMsg = (ev) => {
      const m = JSON.parse(ev.data);
      if (m.id === id) { ws.removeEventListener('message', onMsg); resolve(m); }
    };
    ws.addEventListener('message', onMsg);
    ws.send(JSON.stringify({ id, method: 'Runtime.evaluate',
      params: { expression, returnByValue: true } }));
    setTimeout(() => resolve(null), 20000);
  });
}

// ---- 平台相关的应用控制 ----
function appRunning() {
  try {
    if (IS_WIN) {
      const out = execFileSync('tasklist', ['/FI', 'IMAGENAME eq WorkBuddy.exe', '/NH'], { encoding: 'utf-8' });
      return out.toUpperCase().includes('WORKBUDDY.EXE');
    }
    execFileSync('pgrep', ['-f', 'WorkBuddy.app/Contents/MacOS/Electron']);
    return true;
  } catch { return false; }
}

function appQuit() {
  try {
    if (IS_WIN) {
      // 先优雅关闭（无 /F，发 WM_CLOSE）
      try { execFileSync('taskkill', ['/IM', 'WorkBuddy.exe']); } catch {}
    } else {
      try { execFileSync('osascript', ['-e', 'tell application "WorkBuddy" to quit']); } catch {}
    }
  } catch {}
}

function appKill() {
  try {
    if (IS_WIN) execFileSync('taskkill', ['/F', '/IM', 'WorkBuddy.exe']);
    else execFileSync('pkill', ['-KILL', '-f', 'WorkBuddy.app/Contents/MacOS/Electron']);
  } catch {}
}

function findWinExe() {
  // Squirrel 安装：%LOCALAPPDATA%\WorkBuddy\app-<version>\WorkBuddy.exe；也可能有顶层 stub
  const roots = [process.env.LOCALAPPDATA, process.env.PROGRAMFILES, process.env['PROGRAMFILES(X86)']]
    .filter(Boolean).map(d => path.join(d, 'WorkBuddy'));
  for (const root of roots) {
    try {
      const stub = path.join(root, 'WorkBuddy.exe');
      if (existsSync(stub)) return stub;
      const dirs = execFileSync('cmd', ['/c', 'dir /b /ad "app-*"'], { cwd: root, encoding: 'utf-8' })
        .split(/\r?\n/).filter(s => /^app-\d+\.\d+\.\d+/.test(s)).sort();
      for (let i = dirs.length - 1; i >= 0; i--) {
        const p = path.join(root, dirs[i], 'WorkBuddy.exe');
        if (existsSync(p)) return p;
      }
    } catch {}
  }
  return null;
}

function appLaunch(inspect) {
  if (IS_WIN) {
    const exe = findWinExe();
    if (!exe) throw new Error('未找到 WorkBuddy.exe（ expected %LOCALAPPDATA%\\WorkBuddy 下）');
    const args = inspect ? ` --inspect=127.0.0.1:${PORT}` : '';
    // start 派生独立进程，避免 cmd 等待
    execFileSync('cmd', ['/c', `start "" "${exe}"${args}`], { detached: true, stdio: 'ignore' });
  } else {
    const args = ['-a', 'WorkBuddy'];
    if (inspect) args.push('--args', `--inspect=127.0.0.1:${PORT}`);
    spawn('open', args, { detached: true, stdio: 'ignore' }).unref();
  }
}

async function main() {
  // 0. 确保应用在运行（未运行则没有意义——密钥只驻留客户端内存）
  if (!appRunning()) {
    fail({ stage: 'precheck', err: 'WorkBuddy 未运行，请先登录' });
    return;
  }

  // 1. 重启（带 --inspect）
  appQuit();
  for (let i = 0; i < 20 && appRunning(); i++) await sleep(1000);
  if (appRunning()) { appKill(); await sleep(2000); }
  try {
    appLaunch(true);
  } catch (e) {
    fail({ stage: 'launch', err: String(e.message || e) });
    return;
  }
  if (!(await waitPort(PORT, 60000))) {
    fail({ stage: 'inspect-port', err: '9229 未就绪' });
    return;
  }

  try {
    // 2. CDP 连接
    const list = await (await fetch(`http://127.0.0.1:${PORT}/json/list`)).json();
    const target = list.find(t => t.type === 'node') || list[0];
    const ws = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });

    // 3. 取 atRestSecretKey（值只存在于本变量，绝不输出）
    const r = await cdpEvaluate(ws, 1, `process.getBuiltinModule('node:module').createRequire('/')('electron').workbuddyStorage.loggerGet()`);
    ws.close();
    const payloadStr = r && r.result && r.result.result && r.result.result.value;
    if (!payloadStr) { fail({ stage: 'loggerGet', err: '无返回' }); return; }
    const payload = JSON.parse(payloadStr);
    const secret = payload.atRestSecretKey;
    if (!/^[A-Za-z0-9+/]{43}=$/.test(secret)) {
      fail({ stage: 'key-format', err: 'atRestSecretKey 形态不符' });
      return;
    }

    // 4. 内存中解密（key 指纹自校验 → 解信封）
    const key = createHash('sha256').update(secret, 'utf-8').digest();
    const keyId = createHash('sha256').update(key).digest('hex').slice(0, 16);

    const info = JSON.parse(readFileSync(INFO, 'utf-8'));
    const auth = info.auth || {};
    const uid = (info.account || {}).uid || '';
    const out = {};
    for (const field of ['accessToken', 'refreshToken']) {
      const v = auth[field];
      if (typeof v === 'string') { out[field] = v; continue; }
      const env = JSON.parse(b64d(v.envelope).toString('utf-8'));
      if (env.keyId !== keyId) {
        fail({ stage: 'fingerprint', field, err: `keyId ${keyId} != 信封 ${env.keyId}` });
        return;
      }
      out[field] = gcmDecrypt(key, b64d(env.nonce), b64d(env.ciphertext), b64d(env.authTag),
        buildFieldAad(env.keyId)).toString('utf-8');
    }

    // 5. 写入目标 config（600）
    mkdirSync(OUT_DIR, { recursive: true, mode: 0o700 });
    writeFileSync(path.join(OUT_DIR, 'token'), out.accessToken, { mode: 0o600 });
    writeFileSync(path.join(OUT_DIR, 'user_id'), uid, { mode: 0o600 });
    writeFileSync(path.join(OUT_DIR, 'refresh_token'), out.refreshToken, { mode: 0o600 });
    for (const f of ['token', 'user_id', 'refresh_token']) chmodSync(path.join(OUT_DIR, f), 0o600);

    // 6. 写结果文件（供应用重启后新会话的 Agent 接续）+ 结构验证输出（不含任何凭证值）
    const p = out.accessToken.split('.')[1];
    const claims = JSON.parse(b64d(p).toString('utf-8'));
    const result = {
      ok: true,
      time: new Date().toISOString(),
      uid_match_existing: null,
      token_three_segment: out.accessToken.split('.').length === 3,
      token_exp: new Date(claims.exp * 1000).toISOString().slice(0, 10),
      secret_keyId: keyId,
    };
    try {
      const prevUid = existsSync(path.join(OUT_DIR, 'user_id'))
        ? readFileSync(path.join(OUT_DIR, 'user_id'), 'utf-8').trim() : null;
      result.uid_match_existing = prevUid === null ? 'n/a(全新)' : prevUid === uid;
    } catch { result.uid_match_existing = 'unknown'; }
    try {
      mkdirSync(path.dirname(RESULT_FILE), { recursive: true, mode: 0o700 });
      writeFileSync(RESULT_FILE, JSON.stringify(result, null, 2), { mode: 0o600 });
      chmodSync(RESULT_FILE, 0o600);
    } catch {}
    console.log(JSON.stringify(result));
  } finally {
    // 7. 恢复普通启动
    appQuit();
    await sleep(2000);
    appKill();
    await sleep(2000);
    try { appLaunch(false); } catch {}
  }
}

main().catch(e => fail({ stage: 'exception', err: String(e) }));
