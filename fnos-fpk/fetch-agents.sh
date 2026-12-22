#!/bin/bash
# 预下载 MeshCentral 默认 agent 二进制（GitHub releases），按 agents/agent-defaults.json 校验 sha384
# 用途：构建离线可用的 fpk，避免安装后因访问不了 GitHub 反复告警
# 用法：./fetch-agents.sh（缓存目录默认 cache/agents，可用 AGENT_CACHE 覆盖）
set -euo pipefail

cd "$(dirname "$0")"
SRC_DIR="$(cd .. && pwd)"
CACHE="${AGENT_CACHE:-$PWD/cache/agents}"
MANIFEST="$SRC_DIR/agents/agent-defaults.json"

[ -f "$MANIFEST" ] || { echo "缺少 $MANIFEST" >&2; exit 1; }
mkdir -p "$CACHE"

ok=0
fail=0
list="$(node -e '
const m = require(process.argv[1]);
for (const r of m.releases) for (const f of r.files) {
  console.log([r.tag, r.repository, f.asset, f.filename, f.size, f.sha384].join("\t"));
}' "$MANIFEST")"

while IFS=$'\t' read -r tag repo asset filename size sha384; do
    [ -n "${filename:-}" ] || continue
    dest="$CACHE/$filename"
    if [ -f "$dest" ] && [ "$(sha384sum "$dest" | cut -d' ' -f1)" = "$sha384" ]; then
        ok=$((ok + 1))
        continue
    fi
    url="https://github.com/$repo/releases/download/$tag/$asset"
    printf '==> 下载 %s\n' "$filename"
    if curl -fsSL --retry 3 --connect-timeout 15 --max-time 600 -o "$dest.part" "$url" \
        && [ "$(sha384sum "$dest.part" | cut -d' ' -f1)" = "$sha384" ]; then
        mv -f "$dest.part" "$dest"
        ok=$((ok + 1))
    else
        rm -f "$dest.part"
        fail=$((fail + 1))
        printf '    失败：%s\n' "$url" >&2
    fi
done <<< "$list"

printf '==> agent 缓存：%d 个可用，%d 个失败（%s）\n' "$ok" "$fail" "$CACHE"
[ "$fail" -eq 0 ]
