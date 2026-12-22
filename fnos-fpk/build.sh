#!/bin/bash
# 构建 MeshCentral 飞牛应用包：./build.sh
# 依赖：Node.js（用于安装依赖）、fnpack（https://developer.fnnas.com/docs/cli/fnpack）
set -euo pipefail

cd "$(dirname "$0")"
PROJECT_DIR="$(pwd)"
SRC_DIR="$(cd .. && pwd)"
RUNTIME_DST="app/meshcentral"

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

# 3. 权限
chmod +x cmd/* app/scripts/*.sh

# 4. 打包
if command -v fnpack >/dev/null 2>&1; then
    echo "==> fnpack 打包"
    if [ "${FNPACK_NOSIGN:-0}" = "1" ]; then
        fnpack build -d . --nosign
    else
        fnpack build -d .
    fi
    echo "==> 完成，产物：$PROJECT_DIR/meshcentral.fpk"
else
    cat >&2 <<'EOF'
未找到 fnpack，无法生成 .fpk。
请从 https://developer.fnnas.com/docs/cli/fnpack 下载对应平台的可执行文件放入 PATH。
fnpack 1.3.x 默认要求开发者证书（fnpack cert import）；本地调试可用 FNPACK_NOSIGN=1 ./build.sh 生成无签名包。
EOF
    exit 1
fi
