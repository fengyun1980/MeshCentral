#!/bin/bash
# 探测可用 Node.js 运行时（MeshCentral 要求 >= 22.21.1）
# 成功：stdout 输出 node 绝对路径；同时把路径记录到 etc/node_path 与 var/.node_path
# 失败：把具体原因写入 TRIM_TEMP_LOGFILE（无则 stderr），返回 1
# 说明：安装期 install_init 记录的路径可能因目录重建而丢失，运行期必须自行兜底探测
set -u

ETC_DIR="${TRIM_PKGETC:-}"
DATA_DIR="${TRIM_PKGVAR:-}"

report() {
    if [ -n "${TRIM_TEMP_LOGFILE:-}" ]; then
        printf '%s\n' "$1" > "$TRIM_TEMP_LOGFILE" 2>/dev/null || true
    else
        printf '%s\n' "$1" >&2
    fi
}

version_ok() {
    local v="$1" major minor patch
    v="${v#v}"
    major="$(printf '%s' "$v" | cut -d. -f1)"
    minor="$(printf '%s' "$v" | cut -d. -f2)"
    patch="$(printf '%s' "$v" | cut -d. -f3 | cut -d- -f1 | cut -d+ -f1)"
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
    case "$patch" in ''|*[!0-9]*) patch=0 ;; esac
    if [ "$major" -gt 22 ]; then return 0; fi
    [ "$major" -eq 22 ] || return 1
    if [ "$minor" -gt 21 ]; then return 0; fi
    [ "$minor" -eq 21 ] || return 1
    [ "$patch" -ge 1 ] && return 0
    return 1
}

CANDIDATES=""
SEEN=" "
CHECKED=0
SEEN_VER=""

add_candidate() {
    local c="$1"
    [ -n "$c" ] || return 0
    case "$SEEN" in *" $c "*) return 0 ;; esac
    SEEN="$SEEN$c "
    CANDIDATES="$CANDIDATES$c"$'\n'
}

# 1. 向导/环境指定、安装期记录（etc 与 var 两处）
[ -n "${MC_NODE_PATH:-}" ] && add_candidate "$MC_NODE_PATH"
[ -n "${wizard_node_path:-}" ] && add_candidate "$wizard_node_path"
for f in "${ETC_DIR:+$ETC_DIR/node_path}" "${DATA_DIR:+$DATA_DIR/.node_path}"; do
    [ -n "$f" ] && [ -f "$f" ] && add_candidate "$(cat "$f" 2>/dev/null)"
done

# 2. 当前 PATH 与登录 shell 的 PATH（应用运行时的 PATH 往往很精简）
add_candidate "$(command -v node 2>/dev/null || true)"
add_candidate "$(bash -lc 'command -v node' 2>/dev/null || true)"

# 3. 常见安装位置
for c in \
    /usr/local/bin/node /usr/bin/node /bin/node \
    /opt/node/bin/node /opt/nodejs/bin/node /usr/local/node/bin/node \
    /usr/local/apps/@appcenter/nodejs/target/bin/node \
    /usr/local/apps/@appcenter/NodeJS/target/bin/node; do
    add_candidate "$c"
done

# 4. nvm / n / 应用中心私有目录（通配，飞牛 Node 应用在 @appcenter/<app>/bin/node）
for c in \
    "${HOME:-/root}"/.nvm/versions/node/*/bin/node \
    /root/.nvm/versions/node/*/bin/node \
    /home/*/.nvm/versions/node/*/bin/node \
    /usr/local/n/versions/node/*/bin/node \
    /vol*/@appcenter/*/bin/node \
    /vol*/@appcenter/*/target/bin/node \
    /vol*/@appcenter/*/*/bin/node \
    /usr/local/apps/@appcenter/*/bin/node \
    /usr/local/apps/@appcenter/*/target/bin/node \
    /vol*/@appdata/*/bin/node; do
    [ -e "$c" ] && add_candidate "$c"
done

# 5. 兜底搜索（限时，避免拖慢启动）
if command -v timeout >/dev/null 2>&1; then
    while IFS= read -r c; do add_candidate "$c"; done <<EOF
$(timeout 10 find /usr/local /opt /usr/trim /root/.nvm /home /vol*/@appcenter -maxdepth 5 -type f -name node 2>/dev/null | head -30)
EOF
fi

FOUND=""
while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    [ -x "$candidate" ] || continue
    CHECKED=$((CHECKED + 1))
    ver="$("$candidate" -v 2>&1)" || continue
    [ -n "$ver" ] || continue
    [ -z "$SEEN_VER" ] && SEEN_VER="$ver"
    if version_ok "$ver"; then
        FOUND="$candidate"
        FOUND_VER="$ver"
        break
    fi
done <<EOF
$CANDIDATES
EOF

if [ -z "$FOUND" ]; then
    if [ -n "$SEEN_VER" ]; then
        report "检测到的 Node.js 版本为 $SEEN_VER，低于 MeshCentral 要求的 22.21.1。
请把 Node.js 升级到 22.21.1 或更高版本，再重新安装本应用；也可在应用配置中填写新版 node 的绝对路径。
（已检查 $CHECKED 个路径，PATH=$PATH）"
    else
        report "未检测到可用的 Node.js。
MeshCentral 需要 Node.js 22.21.1 或更高版本。请先在飞牛应用中心安装 Node.js 22，再重新安装本应用。
若已安装仍提示此项：SSH 登录后执行  which node  &&  node -v ，把输出的绝对路径填写到应用配置的“Node.js 路径”中。
（已检查 $CHECKED 个路径，PATH=$PATH）"
    fi
    exit 1
fi

# 以应用用户身份确认 node 可执行，提前暴露私有目录权限问题（root 运行时）
if [ "$(id -u)" = "0" ] && [ -n "${TRIM_USERNAME:-}" ] && id "$TRIM_USERNAME" >/dev/null 2>&1; then
    if ! su -s /bin/sh "$TRIM_USERNAME" -c "'$FOUND' -v" >/dev/null 2>&1; then
        report "检测到的 Node.js 无法被应用用户 $TRIM_USERNAME 执行：
$FOUND
通常是该目录权限受限（应用中心应用私有目录）。请任选一种后重试：
1) SSH 执行：sudo chmod -R o+rX $(dirname "$(dirname "$FOUND")")
2) 把 Node.js 装到 /usr/local 下，并在应用配置的“Node.js 路径”中填写其 node 绝对路径。"
        exit 1
    fi
fi

[ -n "$ETC_DIR" ] && printf '%s\n' "$FOUND" > "$ETC_DIR/node_path" 2>/dev/null || true
[ -n "$DATA_DIR" ] && printf '%s\n' "$FOUND" > "$DATA_DIR/.node_path" 2>/dev/null || true
printf '%s' "$FOUND"
exit 0
