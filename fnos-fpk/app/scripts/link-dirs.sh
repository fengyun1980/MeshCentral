#!/bin/bash
# 把 MeshCentral 运行时数据目录链接到应用数据区（TRIM_PKGVAR），升级后需重新执行
set -u

APPDEST="${TRIM_APPDEST:?TRIM_APPDEST 未设置}"
DATA_DIR="${TRIM_PKGVAR:?TRIM_PKGVAR 未设置}"
APP_ROOT="$(dirname "$APPDEST")"
RUNTIME="$APPDEST/meshcentral"

[ -d "$RUNTIME" ] || { echo "程序目录不存在：$RUNTIME" > "${TRIM_TEMP_LOGFILE:-/dev/stderr}"; exit 1; }

mkdir -p "$DATA_DIR"/meshcentral-data "$DATA_DIR"/meshcentral-files \
         "$DATA_DIR"/meshcentral-recordings "$DATA_DIR"/meshcentral-web "$DATA_DIR"/meshcentral-backups

# 备份目录优先放到声明的共享目录，方便在文件管理里取走备份
if [ -d "$APP_ROOT/shares/meshcentral-backup" ]; then
    BACKUP_DIR="$APP_ROOT/shares/meshcentral-backup"
else
    BACKUP_DIR="$DATA_DIR/meshcentral-backups"
fi
mkdir -p "$BACKUP_DIR"

link_dir() {
    local name="$1" target="$2"
    if [ -L "$APPDEST/$name" ]; then rm -f "$APPDEST/$name"; fi
    if [ -e "$APPDEST/$name" ] && [ ! -L "$APPDEST/$name" ]; then
        # 历史版本的实体目录：内容搬到数据区后删除空目录
        cp -a "$APPDEST/$name/." "$target/" 2>/dev/null || true
        rmdir "$APPDEST/$name" 2>/dev/null || true
    fi
    ln -sfn "$target" "$APPDEST/$name"
}

link_dir meshcentral-data "$DATA_DIR/meshcentral-data"
link_dir meshcentral-files "$DATA_DIR/meshcentral-files"
link_dir meshcentral-recordings "$DATA_DIR/meshcentral-recordings"
link_dir meshcentral-web "$DATA_DIR/meshcentral-web"
link_dir meshcentral-backups "$BACKUP_DIR"

# 安装脚本以 root 运行时，把数据目录交还给应用用户
if [ -n "${TRIM_USERNAME:-}" ] && [ -n "${TRIM_GROUPNAME:-}" ]; then
    chown -R "$TRIM_USERNAME:$TRIM_GROUPNAME" \
        "$DATA_DIR"/meshcentral-data "$DATA_DIR"/meshcentral-files \
        "$DATA_DIR"/meshcentral-recordings "$DATA_DIR"/meshcentral-web \
        "$DATA_DIR"/meshcentral-backups "$BACKUP_DIR" 2>/dev/null || true
fi

exit 0
