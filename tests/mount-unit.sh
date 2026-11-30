#!/bin/sh
# 挂载存活判定单元测试：真实查 mounts/mountinfo + 三态判定 + 元模块分支
# 用法：sh tests/mount-unit.sh
set -u
BASE=/tmp/qcm
ROOT=$BASE/root
MOD=$BASE/mod
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

SRC=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$BASE/data" "$BASE/adb/modules" "$MOD" "$ROOT/vendor/etc"
    ln -s "$SRC/lib" "$MOD/lib"
    mkdir -p "$MOD/files/vendor/etc"
    printf 'rewritten\n' >"$MOD/files/vendor/etc/a.xml"
    printf 'rewritten\n' >"$MOD/files/vendor/etc/b.xml"
    printf '/vendor/etc/a.xml\n/vendor/etc/b.xml\n' >"$BASE/data/mounts.list"
    : >"$BASE/proc.mounts"
    : >"$BASE/proc.mountinfo"
    : >"$BASE/data/state.conf"
}

alive() {
    SD_DATA=$BASE/data MODDIR=$MOD SD_ROOT=$ROOT SD_PS=$ROOT/ps \
    SD_ADB=$BASE/adb SD_PROC_MOUNTS=$BASE/proc.mounts SD_MOUNTINFO=$BASE/proc.mountinfo \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_mounts_alive' 2>/dev/null
    echo "rc=$?"
}

state() {
    SD_DATA=$BASE/data MODDIR=$MOD SD_ROOT=$ROOT SD_PS=$ROOT/ps \
    SD_ADB=$BASE/adb SD_PROC_MOUNTS=$BASE/proc.mounts SD_MOUNTINFO=$BASE/proc.mountinfo \
    sh -c '. "$MODDIR/lib/qc.sh"; qc_overrides_state' 2>/dev/null
}

echo "[1] 仅内容一致但未实际挂载（不再误报存活）"
setup
printf 'rewritten\n' >"$ROOT/vendor/etc/a.xml"
printf 'rewritten\n' >"$ROOT/vendor/etc/b.xml"
chk "未挂载判定为 no" "$(state)" "no"
chk "sd_mounts_alive 返回 1" "$(alive | tail -1)" "rc=1"

echo "[2] 全部目标都在 proc/mounts 中"
setup
printf '/dev/block /vendor/etc/a.xml ext4 ro 0 0\n' >"$BASE/proc.mounts"
printf '/dev/block /vendor/etc/b.xml ext4 ro 0 0\n' >>"$BASE/proc.mounts"
chk "全挂上判定为 yes" "$(state)" "yes"
chk "sd_mounts_alive 返回 0" "$(alive | tail -1)" "rc=0"

echo "[3] 仅部分目标挂载（三态 partial）"
setup
printf '/dev/block /vendor/etc/a.xml ext4 ro 0 0\n' >"$BASE/proc.mounts"
chk "部分挂载判定为 partial" "$(state)" "partial"
chk "sd_mounts_alive 返回 0" "$(alive | tail -1)" "rc=0"

echo "[4] mountinfo root 字段命中覆盖层目录"
setup
printf '10 1 0:1 %s/files/vendor/etc/a.xml /vendor/etc/a.xml ro - tmpfs tmpfs rw\n' "$MOD" >"$BASE/proc.mountinfo"
chk "mountinfo 命中判定为 partial" "$(state)" "partial"

echo "[5] 元模块（NoMount）：nm.list 与 system 目录俱在"
setup
mkdir -p "$BASE/adb/modules/meta-nomount" "$MOD/system/vendor/etc"
printf '/vendor/etc/a.xml\n' >"$BASE/data/nm.list"
chk "nomount 判定为 yes" "$(state)" "yes"
: >"$BASE/data/nm.list"
chk "nomount 但 nm.list 为空判定为 no" "$(state)" "no"

echo "[6] 空清单与 overrides_off=1"
setup
: >"$BASE/data/mounts.list"
chk "空清单返回 no" "$(state)" "no"
setup
printf '/dev/block /vendor/etc/a.xml ext4 ro 0 0\n/dev/block /vendor/etc/b.xml ext4 ro 0 0\n' >"$BASE/proc.mounts"
printf 'overrides_off=1\n' >"$BASE/data/state.conf"
chk "overrides_off=1 返回 no" "$(state)" "no"

echo "[7] 空目录残骸判空：sd_ovr_file_count 为 0"
setup
rm -rf "$MOD/files"
mkdir -p "$MOD/files/vendor/etc"
chk "空子目录不算有效产物" "$(SD_DATA=$BASE/data MODDIR=$MOD sh -c '. "$MODDIR/lib/qc.sh"; sd_ovr_file_count' 2>/dev/null)" "0"

echo "[8] NoMount 残局细分与 sd_nm_adopt 复原 nm.list"
setup
mkdir -p "$BASE/adb/modules/meta-nomount" "$MOD/system/vendor/etc"
: >"$BASE/data/nm.list"
printf 'x\n' >"$MOD/system/vendor/etc/a.xml"
why_str=$(SD_DATA=$BASE/data MODDIR=$MOD SD_ADB=$BASE/adb sh -c '. "$MODDIR/lib/qc.sh"; qc_overrides_state_fill; printf "%s" "$_qc_mnt_why"' 2>/dev/null)
echo "$why_str" | grep -q '清单丢了' && ok "细分残局：镜像在但 nm.list 为空" || bad "残局原因错：$why_str"
SD_DATA=$BASE/data MODDIR=$MOD SD_ADB=$BASE/adb sh -c '. "$MODDIR/lib/qc.sh"; sd_nm_adopt' 2>/dev/null
chk "sd_nm_adopt 复原 nm.list" "$(cat "$BASE/data/nm.list" | tr -d ' \r\n')" "vendor/etc/a.xml"

echo "[9] NoMount 健康检查与锁保护（ver 失败不发 del）"
setup
mkdir -p "$BASE/adb/modules/meta-nomount" "$BASE/target" "$MOD/system/${BASE#/}/target"
printf 'real\n' >"$BASE/target/t.xml"
printf 'patched\n' >"$MOD/system/${BASE#/}/target/t.xml"
printf '%s/target/t.xml\n' "${BASE#/}" >"$BASE/data/nm.list"
cat >"$BASE/adb/modules/meta-nomount/nm" <<EOS
#!/bin/sh
printf '%s\n' "\$*" >>"$BASE/nm.calls"
[ "\$1" = ver ] && exit "\${NM_VER_RC:-0}"
exit 0
EOS
chmod +x "$BASE/adb/modules/meta-nomount/nm"
NM_VER_RC=0 SD_DATA=$BASE/data MODDIR=$MOD SD_ADB=$BASE/adb sh -c '. "$MODDIR/lib/qc.sh"; sd_nm_reload' 2>/dev/null
chk "nm ver 正常时执行 del 与 add" "$(grep -cE '^(del|add) ' "$BASE/nm.calls" 2>/dev/null)" "2"
: >"$BASE/nm.calls"
rc_bad=0
NM_VER_RC=1 SD_DATA=$BASE/data MODDIR=$MOD SD_ADB=$BASE/adb sh -c '. "$MODDIR/lib/qc.sh"; sd_nm_reload' 2>/dev/null || rc_bad=$?
chk "nm ver 失败时拒绝注入" "$rc_bad" "1"
chk "nm ver 失败时不发 del" "$(grep -c '^del ' "$BASE/nm.calls" 2>/dev/null)" "0"

echo "[10] sd_mount_watch 尊重 safe-mode、退避与 mw.hold 熔断"
setup
printf 'up=10 step=safe-mode\n' >"$BASE/data/phase.pfs"
: >"$BASE/data/built.id"
SD_DATA=$BASE/data MODDIR=$MOD SD_ADB=$BASE/adb SD_PROC_MOUNTS=$BASE/proc.mounts SD_MOUNTINFO=$BASE/proc.mountinfo SD_MW_UP=200 \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; sd_mount_watch' 2>/dev/null
[ ! -f "$BASE/data/run/mw.state" ] && ok "safe-mode 不触发自动补挂" || bad "safe-mode 竟写入 mw.state"

rm -f "$BASE/data/phase.pfs"
mkdir -p "$BASE/adb/modules/meta-nomount"
cat >"$BASE/adb/modules/meta-nomount/nm" <<'EOS'
#!/bin/sh
exit 1
EOS
chmod +x "$BASE/adb/modules/meta-nomount/nm"
SD_DATA=$BASE/data MODDIR=$MOD SD_ADB=$BASE/adb SD_PROC_MOUNTS=$BASE/proc.mounts SD_MOUNTINFO=$BASE/proc.mountinfo SD_MW_UP=200 SD_NM_BOOT_GRACE=180 \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; sd_mount_watch' 2>/dev/null
[ -f "$BASE/data/run/mw.hold" ] && ok "超过 boot grace 后 NoMount 无响应写入 mw.hold 熔断" || bad "未写入 mw.hold"

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
