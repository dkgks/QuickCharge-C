#!/bin/sh
# sd_module_state 三态：ok 运行中 / reboot 刚装完等重启 / dead 没跑起来
# 用法：sh tests/state-unit.sh
set -u
BASE=/tmp/qcs
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=$(cd "$(dirname "$0")/.." && pwd)
MU=/data/adb/modules_update/quickcharge

up() {
    if [ -n "${SD_UPTIME:-}" ]; then printf '%s' "$SD_UPTIME"; return 0; fi
    u=$(cut -d. -f1 /proc/uptime 2>/dev/null)
    case "$u" in ''|*[!0-9]*) u=100 ;; esac
    printf '%s' "$u"
}
[ "$(up)" -lt 400 ] && export SD_UPTIME=1000

setup() {
    stop_daemon
    rm -rf "$BASE" "$MU"
    mkdir -p "$BASE/data/run" "$BASE/mod"
    ln -sfn "$MOD/lib" "$BASE/mod/lib"
    cat >"$BASE/mod/module.prop" <<'EOF'
id=quickcharge
name=Quick Charge
version=3.1.25-c
versionCode=3012500
author=Xiaohao
description=test
EOF
    cat >"$BASE/mod/service.sh" <<'EOF'
#!/system/bin/sh
sleep 60
EOF
}

# 起一个 cmdline 里带 service.sh 的进程，冒充守护
start_daemon() {
    sh "$BASE/mod/service.sh" &
    D_PID=$!
    sleep 0.2
    printf '%s\n' "$D_PID" >"$BASE/data/run/daemon.pid"
}

stop_daemon() {
    [ -n "${D_PID:-}" ] && kill "$D_PID" 2>/dev/null
    D_PID=""
}

hb() {  # $1=多少秒前的心跳
    printf '%s %s\n' "$(( $(up) - $1 ))" "${D_PID:-$$}" >"$BASE/data/run/hb"
}

run_sh() {
    SD_DATA=$BASE/data MODDIR=$MOD sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; '"$1" 2>/dev/null
}
state() { run_sh 'sd_module_state; printf "%s" "$_sd_ms"'; }
why()   { run_sh 'sd_module_state; printf "%s" "$_sd_ms_why"'; }

printf '模块状态三态\n'

# 1) 守护在跑、心跳新鲜 → ok
setup; start_daemon; hb 3
chk "守护存活且 3s 前心跳" "$(state)" ok
case "$(why)" in *"pid=$D_PID"*) ok "原因里带 pid" ;; *) bad "原因里没 pid：$(why)" ;; esac

# 2) 守护存活但 300s 没心跳 → dead（卡死，不该报运行中）
setup; start_daemon; hb 300
chk "守护 300s 没心跳" "$(state)" dead
case "$(why)" in *"没有心跳"*) ok "原因说明心跳停了" ;; *) bad "原因不明确：$(why)" ;; esac

# 3) pid 文件指向已死进程，但这次开机跑过启动脚本 → dead
setup
run_sh 'sd_boot_mark'
printf '999999\n' >"$BASE/data/run/daemon.pid"
chk "机跑过、守护没起" "$(state)" dead

# 4) 从没跑过启动脚本（全新安装没重启）→ reboot
setup
chk "没有 boot 标记" "$(state)" reboot

# 5) 安装脚本留了 need_reboot → reboot
setup
run_sh 'sd_boot_mark'
: >"$BASE/data/need_reboot"
chk "need_reboot 存在" "$(state)" reboot

# 6) 有 boot 标记但比本次开机早（上一轮重启留下的）→ reboot
setup
printf '%s\n' "$(( $(up) - 20 ))" >"$BASE/data/.boot_id"
chk "标记来自上一次开机" "$(state)" reboot

# 7) 更新包还在 modules_update → reboot
setup
mkdir -p "$MU" && { : >"$MU/module.prop"; } 2>/dev/null
if [ -f "$MU/module.prop" ]; then
    run_sh 'sd_boot_mark'
    chk "modules_update 在场" "$(state)" reboot
    rm -rf "$MU"
else
    printf '  skip modules_update（无法写入 %s）\n' "$MU"
fi

# 8) boot 标记正好落在本次开机 → 不会误判成 reboot
setup
run_sh 'sd_boot_mark'
chk "刚写完 boot 标记" "$(state)" dead
chk "boot_seen" "$(run_sh 'sd_boot_seen && echo 1 || echo 0')" 1

# 9) 没守护也不该把 dot 的状态搞错：ok 一定带心跳说明
setup; start_daemon; hb 1
case "$(why)" in *"心跳"*|*"刚启动"*) ok "ok 态原因可读" ;; *) bad "ok 态原因：$(why)" ;; esac

# 10) boot_id 变化时，即使 uptime 相近也判为新开机 → reboot
setup
SD_BOOT_ID="boot-aaa" run_sh 'sd_boot_mark'
chk "同 boot_id 时 boot_seen=1" "$(SD_BOOT_ID=boot-aaa run_sh 'sd_boot_seen && echo 1 || echo 0')" 1
chk "跨开机 boot_id 变化时判 reboot" "$(SD_BOOT_ID=boot-bbb state)" reboot

# 11) sd_state_load 重置 4 个标志位 + sd_state_dump 归一 log_level
setup
printf 'shell_temp_manual=1\nchg_unlock=1\noverrides_off=1\noverrides_manual=1\nlog_level=4\n' >"$BASE/data/state.conf"
chk "sd_state_dump 归一 log_level=4 -> 2" "$(run_sh 'sd_state_dump')" "shell_temp_manual=1 chg_unlock=1 overrides_off=1 overrides_manual=1 log_level=2"
chk "sd_state_load 重载清空已删键" "$(run_sh 'sd_state_load; : >"$SD_STATE"; sd_state_load; printf "%s:%s:%s:%s" "$(sd_state_get shell_temp_manual 0)" "$(sd_state_get chg_unlock 0)" "$(sd_state_get overrides_off 0)" "$(sd_state_get overrides_manual 0)"')" "0:0:0:0"

# 12) sd_state_set PID 锁：清理死 PID 残留锁并正确解锁
setup
mkdir -p "$BASE/data/.state.lock"
printf '999999\n' >"$BASE/data/.state.lock/pid"
run_sh 'sd_state_set tick 20'
chk "死 PID 锁被回收并成功写入" "$(run_sh 'sd_state_get tick 15')" "20"
chk "写入后锁目录已释放" "$(test -e "$BASE/data/.state.lock" && echo kept || echo clean)" "clean"

setup
printf 'tick=15\n' >"$BASE/data/state.conf"
mkdir -p "$BASE/data/.state.lock"
printf '%s\n' "$$" >"$BASE/data/.state.lock/pid"
out=$(run_sh 'sleep() { return 0; }; sd_state_set tick 25; rc=$?; printf "%s:%s" "$rc" "$(sd_state_get tick 15)"')
chk "活 PID 持锁超时返回 1 且不改内存态" "$out" "1:15"
chk "活 PID 持锁超时不覆盖磁盘 state.conf" "$(tr -d ' \r\n' <"$BASE/data/state.conf")" "tick=15"
rm -rf "$BASE/data/.state.lock"

# 13) action.sh reboot-safe 清 mw.hold/mw.state 且重置 phase.pfs step=reset
setup
mkdir -p "$BASE/data/run"
: >"$BASE/data/run/mw.hold"
: >"$BASE/data/run/mw.state"
printf 'up=10 boot=abc step=safe-mode moddir=/m\n' >"$BASE/data/phase.pfs"
SD_DATA=$BASE/data SD_MODDIR=$BASE/mod SD_NO_DAEMON=1 sh "$MOD/action.sh" reboot-safe >/dev/null 2>&1
chk "reboot-safe 清理 mw.hold" "$(test -e "$BASE/data/run/mw.hold" && echo kept || echo gone)" "gone"
chk "reboot-safe 清理 mw.state" "$(test -e "$BASE/data/run/mw.state" && echo kept || echo gone)" "gone"
chk "reboot-safe 原子重置 phase.pfs step=reset" "$(grep -c 'step=reset' "$BASE/data/phase.pfs" 2>/dev/null || echo 0)" "1"

# 14) action.sh core off 先落盘 state.conf 再清 scope 且不误停 noncore
setup
printf 'core_temp=45\nnoncore_temp=42\n' >"$BASE/data/state.conf"
SD_DATA=$BASE/data SD_MODDIR=$BASE/mod SD_NO_DAEMON=1 SD_ZONE_GLOB="$BASE/nozones/*" sh "$MOD/action.sh" core off >/dev/null 2>&1
chk "core off 后 core_temp=off 且保留 noncore_temp=42" \
    "$(run_sh 'printf "%s:%s" "$(sd_state_get core_temp)" "$(sd_state_get noncore_temp)"')" "off:42"

# 15) v3.1.33：sd_state_load 无换行末行/CRLF + sd_state_set 原子写回不损坏反斜杠/不拼接末行 + batt_stop 默认值
setup
printf 'temp_mode=static\r\nshell_temp=28' >"$BASE/data/state.conf"
chk "sd_state_load 兼容 CRLF 与无换行末行" \
    "$(run_sh 'printf "%s:%s:%s:%s" "$(sd_state_get temp_mode)" "$(sd_state_get shell_temp)" "$(sd_state_get batt_stop)" "$(sd_state_get batt_stop_chg)"')" \
    "static:28:44:40"
run_sh 'sd_state_set batt_stop 46'
chk "sd_state_set 追加不与无换行末行拼接" \
    "$(run_sh 'printf "%s:%s" "$(sd_state_get shell_temp)" "$(sd_state_get batt_stop)"')" "28:46"
run_sh 'sd_state_set hz_prev_peak '\''a\nb\\c'\'''
chk "sd_state_set ENVIRON 写回保留原始反斜杠" \
    "$(run_sh 'sd_state_get hz_prev_peak')" 'a\nb\\c'

stop_daemon
rm -rf "$BASE" "$MU"
printf '\n通过 %s，失败 %s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
