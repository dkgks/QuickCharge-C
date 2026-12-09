#!/bin/sh
# sd_ovp_tick 单元测试：假 sysroot + 直接调用函数，不依赖真机。用法：sh tests/ovp-unit.sh
set -u
BASE=/tmp/qcovp
ROOT=$BASE/root
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$ROOT/ps/battery" "$ROOT/ps/usb" "$ROOT/oplus/battery" \
             "$ROOT/bl/panel0-backlight" "$ROOT/vot/UFCS_CURR" \
             "$ROOT/mms/ufcs" "$ROOT/mms/pps" "$ROOT/mms/vooc" "$ROOT/mms/pd" \
             "$BASE/data/run"
    printf 'Charging\n' >"$ROOT/ps/battery/status"
    printf '36000\n'    >"$ROOT/ps/battery/temp"
    printf '60\n'       >"$ROOT/ps/battery/capacity"
    printf '4100000\n'  >"$ROOT/ps/battery/voltage_now"
    printf '2000000\n'  >"$ROOT/ps/battery/current_now"
    printf '1\n'        >"$ROOT/ps/usb/online"
    printf '8850000\n'  >"$ROOT/ps/usb/voltage_now"
    printf '512\n'      >"$ROOT/bl/panel0-backlight/actual_brightness"
    for _m in ufcs pps vooc pd; do
        printf '0\n' >"$ROOT/mms/$_m/item_id"
        printf '0\n' >"$ROOT/mms/$_m/data"
    done
    cat >"$BASE/data/state.conf" <<'EOF'
temp_mode=static
shell_temp=30
log_level=2
EOF
}

run_ovp() {
    local n="${1:-1}"
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_VOTABLE=$ROOT/vot SD_MMS=$ROOT/mms MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1
           i=0; while [ "$i" -lt '"$n"' ]; do sd_ovp_tick; i=$((i+1)); done' 2>/dev/null
}
mv_()  { printf '%s\n' "$1" >"$ROOT/ps/battery/voltage_now"; }
on_()  { printf '%s\n' "$1" >"$ROOT/ps/usb/online"; }
hold() { [ -f "$BASE/data/run/ovp.hold" ] && echo yes || echo no; }

echo "[1] 软线：4575mV 连两拍才触发"
setup; mv_ 4575000; run_ovp 1
chk "单拍 4575mV → 不触发" "$(hold)" "no"
run_ovp 2
chk "同一进程连两拍 → 触发并锁存" "$(hold)" "yes"
chk "锁存里记了电压" "$(cut -d'|' -f2 "$BASE/data/run/ovp.hold" 2>/dev/null)" "4575"
chk "锁存里记了 soft" "$(cut -d'|' -f3 "$BASE/data/run/ovp.hold" 2>/dev/null)" "soft"

echo "[2] 硬线：4610mV 单拍立即触发"
setup; mv_ 4610000; run_ovp 1
chk "单拍 4610mV → 触发" "$(hold)" "yes"
chk "记的是 hard" "$(cut -d'|' -f3 "$BASE/data/run/ovp.hold" 2>/dev/null)" "hard"

echo "[3] 阈值下沿不能误触"
setup; mv_ 4574000; run_ovp 3
chk "4574mV 三拍 → 不触发" "$(hold)" "no"

setup; mv_ 4200000; run_ovp 3
chk "4200mV 三拍 → 不触发" "$(hold)" "no"

echo "[4] 锁存期间不重复动作"
setup; mv_ 4610000; run_ovp 1
_before=$(cut -d'|' -f1 "$BASE/data/run/ovp.hold" 2>/dev/null)
mv_ 4620000; run_ovp 2
chk "已锁存 → 电压再高也不重写" "$(cut -d'|' -f1 "$BASE/data/run/ovp.hold" 2>/dev/null)" "$_before"
chk "记录的值仍是首次的" "$(cut -d'|' -f2 "$BASE/data/run/ovp.hold" 2>/dev/null)" "4610"

echo "[5] 拔线解锁"
setup; mv_ 4610000; run_ovp 1
on_ 0; run_ovp 1
chk "拔线 → 锁存清掉" "$(hold)" "no"

echo "[6] 插着线但停充不解锁"
setup; mv_ 4610000; run_ovp 1
printf 'Not charging\n' >"$ROOT/ps/battery/status"
run_ovp 1
chk "online=1 且 Not charging → 仍锁存" "$(hold)" "yes"

echo "[7] 开关"
setup; printf 'ovp_guard=0\n' >>"$BASE/data/state.conf"; mv_ 4610000; run_ovp 3
chk "ovp_guard=0 → 不触发" "$(hold)" "no"

echo "[8] 自定义阈值"
setup; printf 'ovp_mv=4500\n' >>"$BASE/data/state.conf"; mv_ 4505000; run_ovp 2
chk "ovp_mv=4500 且 4505mV 两拍 → 触发" "$(hold)" "yes"

setup; printf 'ovp_mv=4600\n' >>"$BASE/data/state.conf"; mv_ 4575000; run_ovp 3
chk "ovp_mv=4600 时 4575mV 不算超标" "$(hold)" "no"
chk "但 4610 硬线仍然拦得住" "$(mv_ 4610000; run_ovp 1; hold)" "yes"

echo "[9] 2S 整包按芯数折算与 6000mV 边界"
setup; printf 'cells_mode=2\n' >>"$BASE/data/state.conf"
mv_ 6000000; run_ovp 3
chk "整包 6000mV → 单芯 3000mV，不误触发" "$(hold)" "no"
mv_ 8300000; run_ovp 3
chk "整包 8300mV → 单芯 4150mV，不触发" "$(hold)" "no"
mv_ 9200000; run_ovp 2
chk "整包 9200mV → 单芯 4600mV，两拍触发" "$(hold)" "yes"

echo "[10] 触发时撤 UFCS 票，锁存期间不再重夺"
setup
printf '1\n'       >"$ROOT/mms/ufcs/data"
printf '1500000\n' >"$ROOT/vot/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/vot/UFCS_CURR/force_active"
SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_VOTABLE=$ROOT/vot SD_MMS=$ROOT/mms MODDIR=$MOD \
sh -c '
    . "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1
    sd_uf_tick
    printf "4610000\n" >"$SD_PS/battery/voltage_now"
    sd_ovp_tick
    sd_uf_tick
' 2>/dev/null
chk "OVP 撤票后 force_active=0" "$(tr -d ' \r\n' <"$ROOT/vot/UFCS_CURR/force_active")" "0"
chk "OVP 撤票并锁存后 ufcs.lease 未重夺" "$([ -f "$BASE/data/run/ufcs.lease" ] && echo yes || echo no)" "no"

echo "[11] v3.1.29：ovp.hold 非空 uptime 时间戳 + 触发释放亮屏 FCC + 锁存阻断 sd_scr_tick"
setup
SD_UPTIME=12345 mv_ 4610000
SD_UPTIME=12345 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_VOTABLE=$ROOT/vot SD_MMS=$ROOT/mms MODDIR=$MOD \
sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; sd_ovp_tick' 2>/dev/null
chk "ovp.hold 首字段记录非空 uptime 时间戳" "$(cut -d'|' -f1 "$BASE/data/run/ovp.hold" 2>/dev/null)" "12345"

setup
printf '1\n'    >"$ROOT/oplus/battery/ignore_screen_state"
printf '3000\n' >"$BASE/data/run/fcc.norm"
printf '1500\n' >"$ROOT/oplus/battery/bcc_current"
printf '%s|0\n' "$ROOT/oplus/battery/ignore_screen_state" >"$BASE/data/run/scr.orig"
printf 'kernel\n' >"$BASE/data/run/scr.way"
printf '4610000\n' >"$ROOT/ps/battery/voltage_now"
SD_UPTIME=20000 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_CURR_NODES=$ROOT/oplus/battery/bcc_current SD_BL=$ROOT/bl SD_FB=$ROOT/none \
SD_VOTABLE=$ROOT/vot SD_MMS=$ROOT/mms MODDIR=$MOD \
sh -c '
    . "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1
    sd_ovp_tick
    sd_scr_tick
' 2>/dev/null
chk "OVP 触发调用 sd_scr_release 还原 ignore_screen_state=0" "$(tr -d ' \r\n' <"$ROOT/oplus/battery/ignore_screen_state")" "0"
chk "OVP 触发清理 scr.orig" "$([ -f "$BASE/data/run/scr.orig" ] && echo yes || echo no)" "no"
chk "OVP 锁存期间 sd_scr_tick 不写 FCC（保持 1500）" "$(tr -d ' \r\n' <"$ROOT/oplus/battery/bcc_current")" "1500"

# 拔线解锁后再插电，sd_scr_tick 恢复正常接管
printf '0\n' >"$ROOT/ps/usb/online"
run_ovp 1
printf '1\n' >"$ROOT/ps/usb/online"
printf '4100000\n' >"$ROOT/ps/battery/voltage_now"
SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_CURR_NODES=$ROOT/oplus/battery/bcc_current SD_BL=$ROOT/bl SD_FB=$ROOT/none \
SD_VOTABLE=$ROOT/vot SD_MMS=$ROOT/mms MODDIR=$MOD \
sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1; sd_scr_tick' 2>/dev/null
chk "拔线解锁后 sd_scr_tick 恢复顶回 3000" "$(tr -d ' \r\n' <"$ROOT/oplus/battery/bcc_current")" "3000"

# FCC 接管路径（now=3000 > orig=1500）：OVP 触发必须强制回滚至 1500，锁存期不再拉回 3000
setup
printf '3000\n' >"$BASE/data/run/fcc.norm"
printf '3000\n' >"$ROOT/oplus/battery/bcc_current"
printf '%s|1500\n' "$ROOT/oplus/battery/bcc_current" >"$BASE/data/run/scr.orig"
printf 'fcc\n' >"$BASE/data/run/scr.way"
printf '4610000\n' >"$ROOT/ps/battery/voltage_now"
SD_UPTIME=20100 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_CURR_NODES=$ROOT/oplus/battery/bcc_current SD_BL=$ROOT/bl SD_FB=$ROOT/none \
SD_VOTABLE=$ROOT/vot SD_MMS=$ROOT/mms MODDIR=$MOD \
sh -c '
    . "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1
    sd_ovp_tick
    sd_scr_tick
' 2>/dev/null
chk "OVP 触发强制回滚 FCC 3000→1500" "$(tr -d ' \r\n' <"$ROOT/oplus/battery/bcc_current")" "1500"
chk "OVP 回滚 FCC 后清理 scr.orig" "$([ -f "$BASE/data/run/scr.orig" ] && echo yes || echo no)" "no"

rm -rf "$BASE"
echo
printf '结果：通过 %s，失败 %s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
