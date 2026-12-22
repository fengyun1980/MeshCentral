#!/bin/bash
# 生成 MeshCentral 配置与应用入口配置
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

NODE_BIN=""
if [ -f "$ETC_DIR/node_path" ]; then NODE_BIN="$(cat "$ETC_DIR/node_path" 2>/dev/null)"; fi
if [ ! -x "$NODE_BIN" ]; then NODE_BIN="$(command -v node 2>/dev/null || true)"; fi
if [ ! -x "$NODE_BIN" ]; then
    echo "未找到 Node.js 22，无法生成 MeshCentral 配置。" > "${TRIM_TEMP_LOGFILE:-/dev/stderr}"
    exit 1
fi

FORCE="${FORCE:-0}" "$NODE_BIN" - "$CONFIG_FILE" "$UI_CONFIG" "$PORT" <<'JS' || exit 1
const fs = require('fs');
const os = require('os');
const crypto = require('crypto');
const [, , configFile, uiConfigFile, portArg] = process.argv;

const port = parseInt(portArg, 10) || 8443;
const force = process.env.FORCE === '1';
const clean = (v) => String(v == null ? '' : v).replace(/[\r\n]/g, '').trim();

// 只接受域名/IP 允许的字符，避免向导输入破坏 JSON
const hostname = os.hostname();
const pickHost = () => {
  const v = clean(process.env.wizard_server_name);
  if (/^[A-Za-z0-9._:-]{1,253}$/.test(v)) return v;
  if (/^[A-Za-z0-9._:-]{1,253}$/.test(hostname)) {
    // 主机名不含点时 MeshCentral 会进入 LAN-only 模式，补上 .local 以保持混合模式
    return hostname.includes('.') ? hostname : hostname + '.local';
  }
  return 'meshcentral.local';
};

const host = pickHost();
const title = clean(process.env.wizard_title) || 'MeshCentral';
const newAccounts = (clean(process.env.wizard_new_accounts) || 'true') !== 'false';

let config = {};
if (fs.existsSync(configFile)) {
  try { config = JSON.parse(fs.readFileSync(configFile, 'utf8')); } catch (e) { config = {}; }
}
if (!config || typeof config !== 'object' || Array.isArray(config)) config = {};

const oldSettings = (config.settings && typeof config.settings === 'object') ? config.settings : {};
const settings = Object.assign({}, oldSettings, {
  port,
  aliasPort: port,
  redirPort: 0,          // 不占用 80，避免与飞牛系统跳转端口冲突
  mpsPort: 4433,         // Intel AMT MPS
  selfUpdate: false,     // 由 fpk 统一升级，禁用内置自更新
  tlsOffload: false,
  compression: true
});
if (!settings.sessionKey) settings.sessionKey = crypto.randomBytes(24).toString('base64');
if (force || !settings.cert) settings.cert = host;
config.settings = settings;

const oldDomains = (config.domains && typeof config.domains === 'object') ? config.domains : {};
const oldRoot = (oldDomains[''] && typeof oldDomains[''] === 'object') ? oldDomains[''] : {};
const root = Object.assign({}, oldRoot);
if (force || !root.title) root.title = title;
if (force || root.newAccounts === undefined) root.newAccounts = newAccounts;
config.domains = Object.assign({}, oldDomains, { '': root });

fs.writeFileSync(configFile, JSON.stringify(config, null, 4) + '\n');

const uiConfig = {
  '.url': {
    'meshcentral.main': {
      'title': root.title || title,
      'icon': 'images/icon-{0}.png',
      'type': 'url',
      'protocol': 'https',
      'port': String(port),
      'url': '/',
      'allUsers': true
    }
  }
};
fs.mkdirSync(require('path').dirname(uiConfigFile), { recursive: true });
fs.writeFileSync(uiConfigFile, JSON.stringify(uiConfig, null, 4) + '\n');
JS

exit 0
