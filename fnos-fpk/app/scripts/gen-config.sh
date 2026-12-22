#!/bin/bash
# 生成 MeshCentral 配置、导入证书（支持飞牛系统证书）与应用入口配置
# 调用方可传入向导变量（wizard_*）、FORCE=1 强制刷新站点设置
set -u

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
APPDEST="${TRIM_APPDEST:-$(dirname "$SELF_DIR")}"
DATA_DIR="${TRIM_PKGVAR:?TRIM_PKGVAR 未设置}"
ETC_DIR="${TRIM_PKGETC:-$DATA_DIR}"

fail() {
    if [ -n "${TRIM_TEMP_LOGFILE:-}" ]; then printf '%s\n' "$1" > "$TRIM_TEMP_LOGFILE" 2>/dev/null || true; fi
    exit 1
}

port_valid() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$1" -lt 1025 ] || [ "$1" -gt 65535 ] || [ "$1" -eq 4433 ]; then return 1; fi
    return 0
}

# 端口优先级：配置向导 > 安装时保存的端口 > manifest 默认端口
PORT="${TRIM_SERVICE_PORT:-8443}"
if [ -f "$ETC_DIR/port" ]; then
    SAVED_PORT="$(tr -dc '0-9' < "$ETC_DIR/port" 2>/dev/null || true)"
    if port_valid "$SAVED_PORT"; then PORT="$SAVED_PORT"; fi
fi
if [ -n "${wizard_port:-}" ]; then
    if ! port_valid "$wizard_port"; then
        fail "端口 ${wizard_port} 不可用：请填写 1025-65535 之间的端口，且不要使用 4433（Intel AMT MPS 端口）。"
    fi
    PORT="$wizard_port"
fi
printf '%s\n' "$PORT" > "$ETC_DIR/port" 2>/dev/null || true

CONFIG_FILE="$DATA_DIR/meshcentral-data/config.json"
UI_CONFIG="$APPDEST/ui/config"

mkdir -p "$DATA_DIR/meshcentral-data" "$DATA_DIR/meshcentral-files" "$APPDEST/ui"

# node 探测与 install_init 共用一套逻辑，失败原因已由 find-node.sh 写入错误日志
if ! NODE_BIN="$(bash "$SELF_DIR/find-node.sh")"; then
    exit 1
fi

# 先确认 node 能被当前用户执行，避免只显示“配置失败”
if ! NODE_PROBE="$("$NODE_BIN" -v 2>&1)"; then
    {
        echo "Node.js 无法执行：$NODE_BIN"
        echo "$NODE_PROBE"
        echo "请确认运行应用的用户（$(id -un)）对该文件及其所在目录有执行权限，或在安装向导中改填其他 node 路径。"
    } > "${TRIM_TEMP_LOGFILE:-/dev/stderr}"
    exit 1
fi

NODE_ERR="$DATA_DIR/gen-config.err"
FORCE="${FORCE:-0}" "$NODE_BIN" - "$CONFIG_FILE" "$UI_CONFIG" "$PORT" "$ETC_DIR" <<'JS' 2> "$NODE_ERR"
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const [, , configFile, uiConfigFile, portArg, etcDir] = process.argv;

const port = parseInt(portArg, 10) || 8443;
const force = process.env.FORCE === '1';
const clean = (v) => String(v == null ? '' : v).replace(/[\r\n]/g, '').trim();
const isHost = (v) => /^[A-Za-z0-9._:-]{1,253}$/.test(v);
const sourceFile = path.join(etcDir, 'cert_source');

// 主机名不含点时 MeshCentral 会进入 LAN-only 模式，补上 .local 以保持混合模式
function defaultHost() {
  const hn = os.hostname();
  if (!isHost(hn)) return 'meshcentral.local';
  return hn.includes('.') ? hn : hn + '.local';
}

// 读取并校验证书/私钥，返回 PEM 与域名
function loadPair(certFile, keyFile) {
  if (!fs.existsSync(certFile)) throw new Error('证书文件不存在：' + certFile);
  if (!fs.existsSync(keyFile)) throw new Error('私钥文件不存在：' + keyFile);
  const certPem = fs.readFileSync(certFile, 'utf8').trim();
  const keyPem = fs.readFileSync(keyFile, 'utf8').trim();
  if (certPem.indexOf('-----BEGIN CERTIFICATE-----') !== 0) throw new Error('证书不是 PEM 格式（需要包含完整证书链的 fullchain 文件）：' + certFile);
  if (!/-----BEGIN [A-Z ]*PRIVATE KEY-----/.test(keyPem)) throw new Error('私钥不是 PEM 格式（暂不支持 .pfx / 加密私钥）：' + keyFile);

  let x509, keyObject;
  try {
    x509 = new crypto.X509Certificate(certPem);
    keyObject = crypto.createPrivateKey(keyPem);
  } catch (ex) {
    throw new Error('证书或私钥解析失败：' + (ex.message || ex));
  }
  if (!x509.checkPrivateKey(keyObject)) throw new Error('证书与私钥不匹配，请确认两者配套。');
  if (x509.validTo && new Date(x509.validTo) < new Date()) throw new Error('证书已于 ' + x509.validTo + ' 过期。');

  const match = /CN=([^\n,]+)/.exec(x509.subject);
  return { certPem, keyPem, cn: match ? match[1].trim() : null };
}

function writePair(dataPath, pair) {
  fs.mkdirSync(dataPath, { recursive: true });
  fs.writeFileSync(path.join(dataPath, 'webserver-cert-public.crt'), pair.certPem + '\n', { mode: 0o644 });
  fs.writeFileSync(path.join(dataPath, 'webserver-cert-private.key'), pair.keyPem + '\n', { mode: 0o600 });
}

function writeSource(certFile, keyFile, type) {
  try { fs.writeFileSync(sourceFile, [certFile, keyFile, type].join('\n') + '\n'); } catch (ex) { }
}

function readSource() {
  try {
    const lines = fs.readFileSync(sourceFile, 'utf8').split('\n').map((s) => s.trim()).filter(Boolean);
    if (lines.length >= 2) return { cert: lines[0], key: lines[1], type: lines[2] || 'manual' };
  } catch (ex) { }
  return null;
}

// 在飞牛系统里寻找已配置的证书：先看证书配置文件，再兜底扫描证书目录
function detectSystemCert() {
  const certPaths = [];
  const seen = new Set();
  const add = (p) => {
    if (!p || seen.has(p)) return;
    seen.add(p);
    if (!/\.(crt|pem)$/i.test(p)) return;
    try { if (fs.statSync(p).isFile()) certPaths.push(p); } catch (ex) { }
  };

  for (const conf of ['/usr/trim/etc/network_gateway_cert.conf', '/usr/trim/etc/network_cert_all.conf']) {
    try {
      const text = fs.readFileSync(conf, 'utf8');
      const found = text.match(/\/[A-Za-z0-9._\-\/]+\.(?:crt|pem)/g) || [];
      for (const p of found) add(p);
    } catch (ex) { }
  }

  const base = '/usr/trim/var/trim_connect/ssls';
  try {
    for (const domain of fs.readdirSync(base)) {
      const domainDir = path.join(base, domain);
      let ids = [];
      try { ids = fs.readdirSync(domainDir); } catch (ex) { continue; }
      for (const id of ids) {
        const certDir = path.join(domainDir, id);
        let files = [];
        try {
          if (!fs.statSync(certDir).isDirectory()) continue;
          files = fs.readdirSync(certDir);
        } catch (ex) { continue; }
        const full = files.find((f) => f.toLowerCase() === 'fullchain.crt');
        if (full) add(path.join(certDir, full));
        const leaf = files.find((f) => /\.(crt|pem)$/i.test(f) && f.toLowerCase() !== 'fullchain.crt');
        if (leaf) add(path.join(certDir, leaf));
      }
    }
  } catch (ex) { }

  for (const certFile of certPaths) {
    const keyFile = findKeyFor(certFile);
    if (!keyFile) continue;
    try { return { cert: certFile, key: keyFile, pair: loadPair(certFile, keyFile) }; } catch (ex) { }
  }
  return null;
}

function findKeyFor(certFile) {
  const dir = path.dirname(certFile);
  const stem = path.basename(certFile).replace(/\.(crt|pem)$/i, '');
  const candidates = [path.join(dir, stem + '.key'), path.join(dir, stem + '.pem')];
  try {
    for (const file of fs.readdirSync(dir)) {
      if (/\.key$/i.test(file)) candidates.push(path.join(dir, file));
    }
  } catch (ex) { }
  for (const candidate of candidates) {
    try { if (fs.statSync(candidate).isFile()) return candidate; } catch (ex) { }
  }
  return null;
}

function main() {
  const dataPath = path.dirname(configFile);
  const manualCert = clean(process.env.wizard_cert_file);
  const manualKey = clean(process.env.wizard_cert_key);
  const systemFlag = clean(process.env.wizard_use_system_cert);

  let certCN = null;
  // 仅刷新已记录的证书来源时不去改 settings.cert，避免覆盖用户手填的域名
  let refreshOnly = false;

  if (manualCert || manualKey) {
    if (!manualCert || !manualKey) throw new Error('证书文件与私钥文件需要同时填写。');
    const pair = loadPair(manualCert, manualKey);
    writePair(dataPath, pair);
    writeSource(manualCert, manualKey, 'manual');
    certCN = pair.cn;
  } else if (systemFlag === 'true') {
    // 明确要求使用飞牛系统证书：找不到时回退自签，不阻断安装
    const found = detectSystemCert();
    if (found) {
      writePair(dataPath, found.pair);
      writeSource(found.cert, found.key, 'system');
      certCN = found.pair.cn;
    }
  } else {
    const source = readSource();
    if (source) {
      // 仅刷新已记录的来源：不改 settings.cert，避免覆盖用户手填的域名
      refreshOnly = true;
      let refreshed = false;
      let lastError = null;
      try {
        const pair = loadPair(source.cert, source.key);
        writePair(dataPath, pair);
        certCN = pair.cn;
        refreshed = true;
      } catch (ex) { lastError = ex; }

      // 飞牛重新上传证书后目录会换随机数，原路径失效时重新扫描一次
      if (!refreshed && source.type === 'system') {
        const found = detectSystemCert();
        if (found) {
          writePair(dataPath, found.pair);
          writeSource(found.cert, found.key, 'system');
          certCN = found.pair.cn;
          refreshed = true;
        }
      }

      if (!refreshed && !fs.existsSync(path.join(dataPath, 'webserver-cert-public.crt'))) {
        throw new Error('证书来源已不可用：' + (lastError ? lastError.message : source.cert));
      }
    }
  }

  let config = {};
  if (fs.existsSync(configFile)) {
    try { config = JSON.parse(fs.readFileSync(configFile, 'utf8')); } catch (ex) { config = {}; }
  }
  if (!config || typeof config !== 'object' || Array.isArray(config)) config = {};

  const oldSettings = (config.settings && typeof config.settings === 'object') ? config.settings : {};

  // 访问方式：all=直连+反代（默认）；loopback=仅飞牛网关访问。回源协议：https（默认）/ http（网关做 TLS 终结）
  const accessFile = path.join(etcDir, 'access');
  const access = { expose: 'all', proto: 'https' };
  try {
    const lines = fs.readFileSync(accessFile, 'utf8').split('\n').map((s) => s.trim()).filter(Boolean);
    if (lines[0] === 'all' || lines[0] === 'loopback') access.expose = lines[0];
    if (lines[1] === 'https' || lines[1] === 'http') access.proto = lines[1];
  } catch (ex) { }
  const wantExpose = clean(process.env.wizard_web_expose);
  if (wantExpose === 'all' || wantExpose === 'loopback') access.expose = wantExpose;
  const wantProto = clean(process.env.wizard_gateway_proto);
  if (wantProto === 'https' || wantProto === 'http') access.proto = wantProto;
  try { fs.writeFileSync(accessFile, access.expose + '\n' + access.proto + '\n'); } catch (ex) { }

  const settings = Object.assign({}, oldSettings, {
    port,
    aliasPort: port,
    redirPort: 0,          // 不占用 80，避免与飞牛系统跳转端口冲突
    mpsPort: 4433,         // Intel AMT MPS
    selfUpdate: false,     // 由 fpk 统一升级，禁用内置自更新
    agentTimeStampServer: false, // 不访问时间戳服务器，避免内网/离线环境启动时长时间等待
    tlsOffload: access.proto === 'http',
    compression: true
  });

  if (access.expose === 'loopback') { settings.portBind = '127.0.0.1'; } else { delete settings.portBind; }

  // 仅反代访问或 HTTP 回源时，web 端口不能再承载 agent，给 agent 单独开 TLS 端口
  if (access.expose === 'loopback' || access.proto === 'http') {
    settings.agentPort = 8444;
    settings.agentPortTls = true;
    settings.agentAliasPort = 8444;
  } else {
    delete settings.agentPort;
    delete settings.agentPortTls;
    delete settings.agentAliasPort;
  }

  if (!settings.sessionKey) settings.sessionKey = crypto.randomBytes(24).toString('base64');

  // 域名优先级：向导填写 > 证书 CN > 已保存值 > 主机名
  const providedHost = clean(process.env.wizard_server_name);
  if (isHost(providedHost)) {
    settings.cert = providedHost;
  } else if (certCN && !refreshOnly) {
    settings.cert = certCN;
  } else if (!settings.cert) {
    settings.cert = certCN || defaultHost();
  }
  config.settings = settings;

  const title = clean(process.env.wizard_title);
  // 默认关闭注册：首个管理员账号创建后，登录页不再出现“创建一个”入口
  const newAccountsRaw = clean(process.env.wizard_new_accounts).toLowerCase();
  const newAccounts = ['true', '1', 'on', 'yes'].indexOf(newAccountsRaw) >= 0;

  const oldDomains = (config.domains && typeof config.domains === 'object') ? config.domains : {};
  const oldRoot = (oldDomains[''] && typeof oldDomains[''] === 'object') ? oldDomains[''] : {};
  const root = Object.assign({}, oldRoot);
  if (!root.title) root.title = title || 'MeshCentral';
  else if (force && title) root.title = title;
  if (force || root.newAccounts === undefined) root.newAccounts = newAccounts;

  // 浏览器 Origin 校验：设置了 settings.cert 后 MeshCentral 只接受该域名，
  // 用 IP 访问控制台时 WebSocket 会被判定 invalidorigin（页面提示 Invalid origin in HTTP request），
  // 因此显式列出允许的来源：证书域名、主机名、本机所有 IPv4。
  const allowed = new Set();
  const addOrigin = (v) => {
    const s = clean(v).toLowerCase().replace(/^\[|\]$/g, '');
    if (s && /^[a-z0-9._:-]{1,253}$/.test(s)) allowed.add(s);
  };
  addOrigin(settings.cert);
  addOrigin(certCN);
  addOrigin(clean(process.env.wizard_server_name));
  addOrigin(os.hostname());
  addOrigin(os.hostname() + '.local');
  addOrigin('localhost');
  addOrigin('127.0.0.1');
  try {
    const ifaces = os.networkInterfaces();
    for (const name of Object.keys(ifaces)) {
      for (const info of (ifaces[name] || [])) {
        if (info && !info.internal && info.address) addOrigin(info.address);
      }
    }
  } catch (ex) { }
  root.allowedorigin = Array.from(allowed);

  config.domains = Object.assign({}, oldDomains, { '': root });

  fs.writeFileSync(configFile, JSON.stringify(config, null, 4) + '\n');

  const uiConfig = {
    '.url': {
      'meshcentral.main': {
        'title': root.title || title || 'MeshCentral',
        'icon': 'images/icon-{0}.png',
        'type': 'url',
        'protocol': access.proto === 'http' ? 'http' : 'https',
        'port': String(port),
        'url': '/',
        'allUsers': true
      }
    }
  };
  try {
    fs.mkdirSync(path.dirname(uiConfigFile), { recursive: true });
    fs.writeFileSync(uiConfigFile, JSON.stringify(uiConfig, null, 4) + '\n');
  } catch (ex) {
    // 桌面入口配置写不进去不影响应用启动
    console.error('警告：无法写入桌面入口配置 ' + uiConfigFile + '：' + (ex.message || ex));
  }
}

try {
  main();
} catch (ex) {
  const message = (ex && ex.message) ? ex.message : String(ex);
  if (process.env.TRIM_TEMP_LOGFILE) {
    try { fs.writeFileSync(process.env.TRIM_TEMP_LOGFILE, message + '\n'); } catch (ignore) { }
  }
  console.error(message);
  process.exit(1);
}
JS

NODE_RC=$?
if [ "$NODE_RC" -ne 0 ]; then
    if [ -n "${TRIM_TEMP_LOGFILE:-}" ] && [ ! -s "$TRIM_TEMP_LOGFILE" ]; then
        {
            echo "生成 MeshCentral 配置时出错（Node.js ${NODE_PROBE:-unknown}）："
            cat "$NODE_ERR" 2>/dev/null
        } > "$TRIM_TEMP_LOGFILE"
    fi
    exit 1
fi

# 安装脚本可能以 root 运行，把生成的文件交还给应用用户
if [ "$(id -u)" = "0" ] && [ -n "${TRIM_USERNAME:-}" ] && [ -n "${TRIM_GROUPNAME:-}" ]; then
    chown -R "$TRIM_USERNAME:$TRIM_GROUPNAME" "$DATA_DIR/meshcentral-data" "$APPDEST/ui" 2>/dev/null || true
fi

exit 0
