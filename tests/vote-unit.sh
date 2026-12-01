#!/bin/sh
# 协议电流投票接管（vote）单元测试
# 用法：sh tests/vote-unit.sh
set -u
BASE=/tmp/qcv
B=$BASE/sys
MOD=$BASE/mod
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

SRC=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$BASE/data" "$MOD" "$B/votable/UFCS_CURR" "$B/votable/PPS_CURR" "$B/ps/battery" "$B/mms"
    ln -s "$SRC/lib" "$MOD/lib"
    printf '3000\n' >"$B/votable/UFCS_CURR/force_val"
    printf '0\n'    >"$B/votable/UFCS_CURR/force_active"
    printf '3000\n' >"$B/votable/PPS_CURR/force_val"
    printf '0\n'    >"$B/votable/PPS_CURR/force_active"
    printf '4000000\n' >"$B/ps/battery/voltage_now"
    printf 'Charging\n' >"$B/ps/battery/status"
    printf '330\n' >"$B/ps/battery/temp"
}

run() {
    SD_DATA=$BASE/data MODDIR=$MOD SD_PS=$B/ps SD_VOTABLE=$B/votable SD_OPLUS_MMS=$B/mms \
    sh -c '
        . "$MODDIR/lib/qc.sh"
        qc_boot_id() { printf "BOOT-A"; }
        sd_proto_resolve() { _sd_proto=${P:-}; _sd_proto_why="stub"; }
        '"$1" 2>/dev/null
}

val() { cat "$B/votable/UFCS_CURR/$1" 2>/dev/null; }

echo "[1] 开关默认关：一轮下来不碰节点"
setup
run 'sd_vote_tick'
chk "force_val 未变" "$(val force_val)" "3000"
chk "force_active 未变" "$(val force_active)" "0"
[ -f "$BASE/data/vote.lease" ] && bad "关着也写了租约" || ok "没有租约"

echo "[2] 亮屏 + UFCS 在线：接管并写租约"
setup
run 'P=ufcs; sd_state_set vote_mode screen; _sd_screen_on=1; sd_vote_tick'
chk "写入初始票" "$(val force_val)" "1500"
chk "已激活" "$(val force_active)" "1"
chk "租约记了原值" "$(cat "$BASE/data/vote.lease" 2>/dev/null)" "ufcs 3000 BOOT-A"

echo "[3] 电压偏低：按步进加票，且不超过上限"
setup
printf '3800000\n' >"$B/ps/battery/voltage_now"
chk "2000 加一档" "$(run 'P=ufcs; _sd_vote_on=1; _sd_vote_proto=ufcs; _sd_vote_ma=2000; _sd_vote_at=0
        printf "ufcs 3000 BOOT-A\n" >"$SD_DATA/vote.lease"
        sd_vote_adjust; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "2200"
setup
printf '3800000\n' >"$B/ps/battery/voltage_now"
chk "到上限不再加" "$(run 'P=ufcs; _sd_vote_on=1; _sd_vote_proto=ufcs; _sd_vote_ma=10900; _sd_vote_at=0
        printf "ufcs 3000 BOOT-A\n" >"$SD_DATA/vote.lease"
        sd_vote_adjust; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "3000"

echo "[4] 电压偏高：减票，但不低于 1000"
setup
printf '4500000\n' >"$B/ps/battery/voltage_now"
chk "2000 减一档" "$(run 'P=ufcs; _sd_vote_on=1; _sd_vote_proto=ufcs; _sd_vote_ma=2000; _sd_vote_at=0
        printf "ufcs 3000 BOOT-A\n" >"$SD_DATA/vote.lease"
        sd_vote_adjust; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "1800"
setup
printf '4500000\n' >"$B/ps/battery/voltage_now"
chk "已在 1000 不再降" "$(run 'P=ufcs; _sd_vote_on=1; _sd_vote_proto=ufcs; _sd_vote_ma=1000; _sd_vote_at=0
        printf "ufcs 3000 BOOT-A\n" >"$SD_DATA/vote.lease"
        sd_vote_adjust; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "3000"

echo "[5] force_active 写不进去：回滚 force_val 并挂起本次开机"
setup
rm -f "$B/votable/UFCS_CURR/force_active"
mkdir "$B/votable/UFCS_CURR/force_active"
run 'P=ufcs; sd_state_set vote_mode screen; _sd_screen_on=1; sd_vote_tick'
chk "票值已回滚" "$(val force_val)" "3000"
[ -f "$BASE/data/run/vote.hold" ] && ok "写了 hold" || bad "没写 hold"
rmdir "$B/votable/UFCS_CURR/force_active"
printf '0\n' >"$B/votable/UFCS_CURR/force_active"

echo "[6] 温度到 42℃：撤销并冷却，不再写"
setup
printf '425\n' >"$B/ps/battery/temp"
run 'P=ufcs; sd_state_set vote_mode screen; _sd_screen_on=1
     printf "ufcs 3000 BOOT-A\n" >"$SD_DATA/vote.lease"
     printf "1500" >"$SD_VOTABLE/UFCS_CURR/force_val"; printf "1" >"$SD_VOTABLE/UFCS_CURR/force_active"
     _sd_vote_on=1; _sd_vote_proto=ufcs
     sd_vote_tick'
chk "已撤销" "$(val force_active)" "0"
chk "票值复原" "$(val force_val)" "3000"
[ -f "$BASE/data/run/vote.cool" ] && ok "写了冷却" || bad "没写冷却"
[ -f "$BASE/data/vote.lease" ] && bad "租约没删" || ok "租约已删"

echo "[7] 息屏（screen 模式）：交还系统"
setup
run 'P=ufcs; sd_state_set vote_mode screen; _sd_screen_on=1; sd_vote_apply ufcs'
run 'P=ufcs; sd_state_set vote_mode screen; _sd_screen_on=0; sd_vote_tick'
chk "已撤销" "$(val force_active)" "0"
chk "票值复原" "$(val force_val)" "3000"

echo "[8] always 模式息屏也保持"
setup
run 'P=ufcs; sd_state_set vote_mode always; _sd_screen_on=0; sd_vote_tick'
chk "仍然接管" "$(val force_active)" "1"

echo "[9] 系统收回 force_active：放弃并不再抢"
setup
: >"$BASE/data/log.txt"
run 'P=ufcs; sd_state_set vote_mode screen; _sd_screen_on=1; sd_vote_apply ufcs
     printf "0" >"$SD_VOTABLE/UFCS_CURR/force_active"
     sd_vote_tick'
chk "不再写 1" "$(val force_active)" "0"
[ -f "$BASE/data/run/vote.hold" ] && ok "标记 hold" || bad "没标记 hold"
chk "日志写明已交还" "$(grep -c "已交还" "$BASE/data/log.txt" 2>/dev/null)" "1"

echo "[10] 协议切到 VOOC：撤销"
setup
run 'P=ufcs; sd_state_set vote_mode always; _sd_screen_on=1; sd_vote_apply ufcs'
run 'P=vooc; sd_state_set vote_mode always; _sd_screen_on=1; sd_vote_tick'
chk "已撤销" "$(val force_active)" "0"
chk "票值复原" "$(val force_val)" "3000"

echo "[11] 跨开机残留：只删文件，不动节点"
setup
printf 'ufcs 3000 BOOT-OLD\n' >"$BASE/data/vote.lease"
run 'sd_vote_recover'
[ -f "$BASE/data/vote.lease" ] && bad "租约没删" || ok "租约已删"
chk "不去碰上一轮的内核状态" "$(val force_active)" "0"

echo "[12] 同一次开机的残留：撤销"
setup
printf 'ufcs 3000 BOOT-A\n' >"$BASE/data/vote.lease"
printf '1500\n' >"$B/votable/UFCS_CURR/force_val"
printf '1\n' >"$B/votable/UFCS_CURR/force_active"
run 'sd_vote_recover'
chk "force_active 归零" "$(val force_active)" "0"
chk "票值复原" "$(val force_val)" "3000"
[ -f "$BASE/data/vote.lease" ] && bad "租约没删" || ok "租约已删"

echo "[13] PPS：上限跟着协议走（默认 5800）"
setup
chk "PPS 默认上限" "$(run 'sd_vote_max pps')" "5800"
chk "UFCS 默认上限" "$(run 'sd_vote_max ufcs')" "10900"
run 'sd_state_set vote_max 4000'
chk "用户上限生效" "$(run 'sd_vote_max pps')" "4000"

echo "[14] 入口接线：函数加载 / 守护循环 / CLI / 帮助"
grep -q 'sd_vote_tick' "$SRC/lib/qc.sh" && ok "qc.sh 包含投票实现" || bad "qc.sh 缺投票函数"
grep -q 'sd_vote_tick' "$SRC/service.sh" && ok "守护循环接了 sd_vote_tick" || bad "守护没接"
grep -q 'sd_vote_recover' "$SRC/service.sh" && ok "启动清残留" || bad "启动没清残留"
grep -q 'vote)' "$SRC/action.sh" && ok "CLI 有 vote 子命令" || bad "CLI 没接"
grep -q 'sd_vote_release "守护退出"' "$SRC/service.sh" && ok "退出撤销" || bad "退出没撤销"
grep -q 'vote \[status|on|always|off\]' "$SRC/action.sh" && ok "帮助有说明" || bad "帮助没写"

echo "[15] 额外修复：双电芯串联电压折半 & Full 满电交还"
setup
printf '7600000\n' >"$B/ps/battery/voltage_now"
chk "2S 7600mV(折半 3800mV) 加一档" "$(run 'P=ufcs; _sd_vote_on=1; _sd_vote_proto=ufcs; _sd_vote_ma=2000; _sd_vote_at=0
        printf "ufcs 3000 BOOT-A\n" >"$SD_DATA/vote.lease"
        sd_vote_adjust; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "2200"
setup
run 'P=ufcs; sd_state_set vote_mode always; _sd_screen_on=1; sd_vote_apply ufcs'
printf 'Full\n' >"$B/ps/battery/status"
run 'P=ufcs; sd_state_set vote_mode always; _sd_screen_on=1; sd_vote_tick'
chk "Full 满电态撤销接管" "$(val force_active)" "0"

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
