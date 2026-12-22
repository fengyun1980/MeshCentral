#!/bin/bash
# 构建 MeshCentral 飞牛应用包：./build.sh
# 依赖：Node.js（用于安装依赖）、fnpack（https://developer.fnnas.com/docs/cli/fnpack）
#
# 版本规则（manifest 的 version 由构建时注入，构建结束自动还原 manifest）：
#   manifest version = <MeshCentral 版本>[-<PKG_REV>]
#   MeshCentral 版本取自 ../package.json，可用 APP_VERSION 覆盖
#   PKG_REV 为 fpk 封装层修订号，取自 ./PKG_REV，可用 PKG_REV 覆盖；0 表示不带后缀
#   例：PKG_REV=3 且 MeshCentral 1.3.2 → version = 1.3.2-3
#
# 产物：meshcentral.fpk（fnpack 固定名）与 dist/meshcentral-<version>.fpk（按版本归档）
# 只看版本号：VERSION_ONLY=1 ./build.sh
set -euo pipefail

cd "$(dirname "$0")"
PROJECT_DIR="$(pwd)"
SRC_DIR="$(cd .. && pwd)"
RUNTIME_DST="app/meshcentral"

SRC_VERSION="$(node -p "require('$SRC_DIR/package.json').version" 2>/dev/null || true)"
[ -n "$SRC_VERSION" ] || { echo "无法读取 $SRC_DIR/package.json 的版本号" >&2; exit 1; }

APP_VERSION="${APP_VERSION:-$SRC_VERSION}"
PKG_REV="${PKG_REV:-$(cat PKG_REV 2>/dev/null || echo 0)}"
case "$PKG_REV" in
    ''|*[!0-9]*) echo "PKG_REV 必须是数字：$PKG_REV" >&2; exit 1 ;;
esac
if [ "$PKG_REV" = "0" ]; then
    MANIFEST_VERSION="$APP_VERSION"
else
    MANIFEST_VERSION="$APP_VERSION-$PKG_REV"
fi

echo "==> MeshCentral $SRC_VERSION，封装修订 $PKG_REV → manifest version=$MANIFEST_VERSION"
if [ "${VERSION_ONLY:-0}" = "1" ]; then
    echo "$MANIFEST_VERSION"
    exit 0
fi
echo "==> 源码目录：$SRC_DIR"

# 1. 依赖（MeshCentral 依赖均为纯 JS，无需编译）
if [ ! -d "$SRC_DIR/node_modules" ]; then
    echo "==> node_modules 缺失，执行 npm install --omit=dev"
    (cd "$SRC_DIR" && npm install --omit=dev --no-audit --no-fund)
fi

# 2. 暂存运行时到 app/meshcentral（安装后对应 target/meshcentral）
echo "==> 暂存运行时文件"
rm -rf "$RUNTIME_DST"
mkdir -p "$RUNTIME_DST"
for item in amt bin rdp views emails agents public translate node_modules; do
    [ -e "$SRC_DIR/$item" ] || { echo "缺少源码文件：$item" >&2; exit 1; }
    cp -a "$SRC_DIR/$item" "$RUNTIME_DST/"
done
cp -a "$SRC_DIR"/*.js "$RUNTIME_DST"/
cp -a "$SRC_DIR/package.json" "$SRC_DIR/LICENSE" "$SRC_DIR/readme.md" \
      "$SRC_DIR/sample-config.json" "$SRC_DIR/sample-config-advanced.json" "$RUNTIME_DST/"
chmod +x "$RUNTIME_DST/bin/meshcentral"

# 3. 界面翻译：MeshCentral 仓库不自带 views/translations，需从 translate/translate.json 预生成
LANGS="${FNPK_LANGS:-zh-chs zh-cht}"
if [ ! -f "$RUNTIME_DST/views/translations/default_zh-chs.handlebars" ]; then
    echo "==> 生成界面翻译（首次较慢）"
    (cd "$RUNTIME_DST" && NODE_OPTIONS=--max-old-space-size=2048 node meshcentral.js --translate >/dev/null 2>&1 || true)
    rm -rf "$RUNTIME_DST/meshcentral-data"
fi
for f in "$RUNTIME_DST"/views/translations/*_zh-*.handlebars; do
    [ -e "$f" ] || continue
    keep=0
    for l in $LANGS; do case "$(basename "$f")" in *"_$l.handlebars") keep=1 ;; esac; done
    [ "$keep" = 1 ] || rm -f "$f"
done
echo "==> 界面语言：$LANGS（$(ls "$RUNTIME_DST/views/translations" 2>/dev/null | wc -l) 个翻译文件）"

# 4. 内置默认 agent 二进制，离线安装后不再依赖 GitHub（FNPK_AGENTS=none 可跳过）
if [ "${FNPK_AGENTS:-all}" != "none" ]; then
    if bash ./fetch-agents.sh; then
        cp -f cache/agents/* "$RUNTIME_DST/agents/"
        echo "==> 已内置 $(ls cache/agents | wc -l) 个 agent 文件"
    else
        echo "==> 警告：部分 agent 未能下载，安装后仍会尝试联网获取" >&2
    fi
fi

# 5. 权限
chmod +x cmd/* app/scripts/*.sh

# 6. 临时注入版本号（构建结束后还原，避免仓库里的 manifest 被改动）
MANIFEST_BACKUP="$(mktemp)"
cp manifest "$MANIFEST_BACKUP"
restore_manifest() { cp -f "$MANIFEST_BACKUP" manifest; rm -f "$MANIFEST_BACKUP"; }
trap restore_manifest EXIT

sed -i -E "s/^version([[:space:]]*)=.*/version\1= ${MANIFEST_VERSION}/" manifest
sed -i -E "s/^changelog([[:space:]]*)=.*/changelog\1= 基于 MeshCentral ${SRC_VERSION}，封装修订 ${PKG_REV}/" manifest
echo "==> 注入版本：$(grep -E '^version' manifest)"

# 7. 打包
if ! command -v fnpack >/dev/null 2>&1; then
    cat >&2 <<'EOF'
未找到 fnpack，无法生成 .fpk。
请从 https://developer.fnnas.com/docs/cli/fnpack 下载对应平台的可执行文件放入 PATH。
fnpack 1.3.x 默认要求开发者证书（fnpack cert import）；本地调试可用 FNPACK_NOSIGN=1 ./build.sh 生成无签名包。
EOF
    exit 1
fi

echo "==> fnpack 打包"
if [ "${FNPACK_NOSIGN:-0}" = "1" ]; then
    fnpack build -d . --nosign
else
    fnpack build -d .
fi

# 8. 按版本归档
mkdir -p dist
cp -f meshcentral.fpk "dist/meshcentral-${MANIFEST_VERSION}.fpk"
echo "==> 完成"
echo "    当前产物：$PROJECT_DIR/meshcentral.fpk"
echo "    版本归档：$PROJECT_DIR/dist/meshcentral-${MANIFEST_VERSION}.fpk"
