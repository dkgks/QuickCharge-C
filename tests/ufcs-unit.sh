#!/bin/sh
# UFCS/PPS 自动提流单测：协议识别、自动接管、交还条件、控制律边界、双电芯与联动
# 用法：sh tests/ufcs-unit.sh
set -u
BASE=/tmp/qcu
MOD=$BASE/mod
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

SRC=$(cd "$(dirname "$0")/.." && pwd)

setup() {
    rm -rf "$BASE"
    mkdir -p "$BASE/data" "$BASE/ps/battery" "$BASE/vot/UFCS_CURR" "$BASE/vot/PPS_CURR" \
             "$BASE/mms/ufcs" "$BASE/mms/pps" "$BASE/mms/vooc" "$BASE/mms/pd" "$BASE/chg" "$MOD"
    ln -sfn "$SRC/lib" "$MOD/lib"
    printf 'Charging\n'         >"$BASE/ps/battery/status"
    printf '4400000\n'          >"$BASE/ps/battery/voltage_now"
    printf '330\n'              >"$BASE/ps/battery/temp"
    printf '50\n'               >"$BASE/ps/battery/capacity"
    printf '1500\n'             >"$BASE/vot/UFCS_CURR/force_val"
    printf '0\n'                >"$BASE/vot/UFCS_CURR/force_active"
    printf '1500\n'             >"$BASE/vot/PPS_CURR/force_val"
    printf '0\n'                >"$BASE/vot/PPS_CURR/force_active"
    : >"$BASE/chg/charge_technology"
    local p
    for p in ufcs pps vooc pd; do
        printf '0\n' >"$BASE/mms/$p/item_id"
        printf '0\n' >"$BASE/mms/$p/data"
    done
}

mms_on() { printf '1\n' >"$BASE/mms/$1/data"; }

run() {
    SD_DATA=$BASE/data MODDIR=$MOD SD_PS=$BASE/ps SD_VOTABLE=$BASE/vot \
    SD_MMS=$BASE/mms SD_OPLUS_CHG=$BASE/chg SD_OPLUS_USB=$BASE/chg \
    sh -c '. "$MODDIR/lib/qc.sh"; '"$1" 2>/dev/null
}

echo "[1] 协议识别：MMS 在线位优先"
setup; mms_on ufcs
chk "ufcs 在线" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
setup; mms_on pps
chk "pps 在线" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "pps"
setup; mms_on ufcs; mms_on pps
chk "两条同时在线判 unknown" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "unknown"
setup
printf '13\n' >"$BASE/chg/charge_technology"
chk "MMS 全离线退回 tech" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "vooc"
setup
printf '14\n' >"$BASE/chg/charge_technology"
chk "tech=14 残留 force_val(active=0) 判 SVOOC(vooc)" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "vooc"
setup
printf '15\n' >"$BASE/chg/charge_technology"
rm -rf "$BASE/vot/UFCS_CURR" "$BASE/vot/PPS_CURR"
chk "tech=15 判 ufcs" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
setup
printf '16\n' >"$BASE/chg/charge_technology"
rm -rf "$BASE/vot/UFCS_CURR" "$BASE/vot/PPS_CURR"
chk "tech=16 判 pd" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "pd"
setup
printf '14\n' >"$BASE/chg/charge_technology"
printf '1500\n' >"$BASE/vot/UFCS_CURR/val"
chk "tech=14 + votable val>0 判 ufcs" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
setup
printf '14\n' >"$BASE/chg/charge_technology"
printf '2000\n' >"$BASE/vot/PPS_CURR/val"
chk "tech=14 + PPS val>0 判 pps" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "pps"
setup
printf '14\n' >"$BASE/chg/charge_technology"
printf '1500\n' >"$BASE/vot/UFCS_CURR/val"
printf 'SUPERVOOC\n' >"$BASE/chg/real_type"
chk "VOOC 字样压过 votable" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "vooc"
setup
printf '14\n' >"$BASE/chg/charge_technology"
printf '1\n' >"$BASE/vot/UFCS_CURR/force_active"
chk "未自持租约时 force_active=1 判 ufcs" "$(run 'sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
chk "自持租约且无 val 不自锁死在 ufcs" "$(run 'mkdir -p "$SD_RUN"; printf "ufcs 1500 ma\n" >"$SD_RUN/ufcs.lease"
        sd_proto_resolve; printf %s "$_sd_proto"')" "vooc"

echo "[2] 缓存失效：协议变了要能重判"
setup; mms_on ufcs
chk "不 forget 停在旧结论" "$(run 'sd_proto_resolve
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_proto_resolve; printf %s "$_sd_proto"')" "ufcs"
chk "forget 之后认新的" "$(run 'sd_proto_resolve
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_proto_forget; sd_proto_resolve; printf %s "$_sd_proto"')" "vooc"

echo "[3] 自动接管：检测到公有快充就写票，不需要开关"
setup; mms_on ufcs
chk "force_active 置 1" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "1"
chk "lease 落盘" "$(run 'sd_uf_tick; test -f "$SD_RUN/ufcs.lease" && echo yes')" "yes"
chk "lease 记了原始票值与单位" "$(run 'sd_uf_tick; cat "$SD_RUN/ufcs.lease"')" "ufcs 1500 ma"
setup; mms_on pps
chk "PPS 走 PPS 节点" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/PPS_CURR/force_active"')" "1"
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
chk "force_val=0 不接管不猜 1200" "$(run 'sd_uf_tick
        printf "%s:%s:%s:%s" "$(cat "$SD_VOTABLE/UFCS_CURR/force_active")" "$(cat "$SD_VOTABLE/UFCS_CURR/force_val")" \
            "$(test -f "$SD_RUN/ufcs.soft" && echo soft || echo no)" "$(test -f "$SD_RUN/ufcs.hold" && echo hold || echo no)"')" "0:0:soft:no"
setup; mms_on ufcs
printf 'bad\n' >"$BASE/vot/UFCS_CURR/force_val"
chk "force_val 不可读落 soft 不落 hold" "$(run 'sd_uf_tick
        printf "%s:%s:%s" "$(cat "$SD_VOTABLE/UFCS_CURR/force_active")" \
            "$(test -f "$SD_RUN/ufcs.soft" && echo soft || echo no)" "$(test -f "$SD_RUN/ufcs.hold" && echo hold || echo no)"')" "0:soft:no"
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
chk "soft 退避期内阻断、期满恢复、拔线清零" "$(run 'SD_UPTIME=1000 sd_uf_tick
        printf "1500\n" >"$SD_VOTABLE/UFCS_CURR/force_val"
        SD_UPTIME=1010 sd_uf_tick; a1=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        SD_UPTIME=1025 sd_uf_tick; a2=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        printf "%s:%s" "$a1" "$a2"')" "0:1"
setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
chk "拔线清除 ufcs.soft" "$(run 'SD_UPTIME=1000 sd_uf_tick
        printf "Discharging\n" >"$SD_PS/battery/status"
        SD_UPTIME=1010 sd_uf_tick
        test -f "$SD_RUN/ufcs.soft" && echo kept || echo cleared')" "cleared"
setup; mms_on ufcs
chk "cool 冷却期内阻断、300s 后恢复" "$(run 'SD_UPTIME=2000 sd_uf_cool
        SD_UPTIME=2100 sd_uf_tick; a1=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        SD_UPTIME=2300 sd_uf_tick; a2=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        printf "%s:%s" "$a1" "$a2"')" "0:1"
setup; mms_on ufcs
chk "跨重启 uptime 回绕自动清 soft 与 cool" "$(run 'mkdir -p "$SD_RUN"
        printf "50000\n" >"$SD_RUN/ufcs.soft"
        printf "50000\n" >"$SD_RUN/ufcs.cool"
        SD_UPTIME=60 sd_uf_tick
        cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "1"
setup; mms_on ufcs
run 'sd_uf_tick' >/dev/null
chk "跨进程 sd_uf_line 显示实际票值" "$(run 'sd_uf_line')" "ufcs 接管中 1500mA"
chk "停用状态行带恢复提示" "$(run 'rm -f "$SD_RUN/ufcs.lease"; sd_state_set ufcs_auto 0; sd_uf_line')" "已停用（action.sh ufcs on 可恢复）"

echo "[4] 不该接管的情形"
setup; mms_on vooc
chk "私有快充不写" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
printf 'Discharging\n' >"$BASE/ps/battery/status"
chk "没在充电不写" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
chk "手动停用不写" "$(run 'sd_state_set ufcs_auto 0; sd_uf_tick
        cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
chk "息屏不接管" "$(run '_sd_screen_on=0; sd_uf_tick
        cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"

echo "[5] 交还：超温、换协议、拔线、息屏、系统收回"
setup; mms_on ufcs
printf '430\n' >"$BASE/ps/battery/temp"
chk "43℃ 不接管并保持 0" "$(run 'sd_uf_tick; sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
chk "43℃ 无 lease" "$(run 'sd_uf_tick; sd_uf_tick; test -f "$SD_RUN/ufcs.lease" || echo gone')" "gone"
setup; mms_on ufcs
chk "接管后升温到 43℃ 交还并写冷却时间" "$(run 'sd_uf_tick
        printf "430\n" >"$SD_PS/battery/temp"
        sd_uf_tick
        fa=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        test -s "$SD_RUN/ufcs.cool" && ! test -f "$SD_RUN/ufcs.lease" && printf "%s:cool" "$fa"')" "0:cool"
setup; mms_on ufcs
chk "换回 VOOC 交还" "$(run 'sd_uf_tick
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
chk "息屏时交还" "$(run 'sd_uf_tick
        _sd_screen_on=0; sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
setup; mms_on ufcs
chk "UFCS 直切 PPS 释放旧节点租约" "$(run 'sd_uf_tick
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/pps/data"
        sd_uf_tick
        printf "%s:%s" "$(cat "$SD_VOTABLE/UFCS_CURR/force_active")" "$(test -f "$SD_RUN/ufcs.lease" && echo kept || echo gone)"')" "0:gone"
setup; mms_on ufcs
chk "电池温度不可读 fail-closed（未接管拒接/已接管交还）" "$(run 'rm -f "$SD_PS/battery/temp"
        sd_uf_tick; a1=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        printf "330\n" >"$SD_PS/battery/temp"; sd_uf_tick
        am=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        rm -f "$SD_PS/battery/temp"; sd_uf_tick
        a2=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        printf "%s:%s:%s" "$a1" "$am" "$a2"')" "0:1:0"
setup; mms_on ufcs
chk "系统收回 active 先补写，连丢 3 拍放手并冷却" "$(run 'sd_uf_tick
        printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; sd_uf_tick
        r1="$(cat "$SD_VOTABLE/UFCS_CURR/force_active"):$(test -f "$SD_RUN/ufcs.lease" && echo L || echo G)"
        printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; sd_uf_tick
        r2="$(cat "$SD_VOTABLE/UFCS_CURR/force_active"):$(test -f "$SD_RUN/ufcs.lease" && echo L || echo G)"
        printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; sd_uf_tick
        r3="$(test -f "$SD_RUN/ufcs.lease" && echo L || echo G):$(test -s "$SD_RUN/ufcs.cool" && echo C || echo N)"
        printf "%s|%s|%s" "$r1" "$r2" "$r3"')" "1:L|1:L|G:C"
setup; mms_on ufcs
printf '3800000\n' >"$BASE/ps/battery/voltage_now"
chk "原票值写回" "$(run 'sd_uf_tick; sd_uf_tick
        printf "0\n" >"$SD_MMS/ufcs/data"; printf "1\n" >"$SD_MMS/vooc/data"
        sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "1500"

echo "[6] 控制律：比例步进与边界"
chk "死区不动"             "$(run 'sd_uf_next 2000 4400; printf %s "$_sd_uf_next"')" "2000"
chk "死区边缘 +50 不动"     "$(run 'sd_uf_next 3000 4350; printf %s "$_sd_uf_next"')" "3000"
chk "低于目标 400mV 升 100" "$(run 'sd_uf_next 2000 4000; printf %s "$_sd_uf_next"')" "2100"
chk "超压 100mV 快降 1000"  "$(run 'sd_uf_next 6000 4500; printf %s "$_sd_uf_next"')" "5000"
chk "超压 200mV 降到下限"   "$(run 'sd_uf_next 2000 4600; printf %s "$_sd_uf_next"')" "800"
chk "升流单步封顶 200"      "$(run 'sd_uf_next 1000 3000; printf %s "$_sd_uf_next"')" "1200"
chk "降流单步封顶 3000"     "$(run 'sd_uf_next 5000 6400; printf %s "$_sd_uf_next"')" "2000"
chk "下限 800"              "$(run 'sd_uf_next 1200 6400; printf %s "$_sd_uf_next"')" "800"
chk "上限 6000"             "$(run 'sd_uf_next 5900 3000; printf %s "$_sd_uf_next"')" "6000"

echo "[7] 参数边界"
chk "目标电压越界回落 4400" "$(run 'sd_state_set ufcs_mv 5000; sd_uf_mv')" "4400"
chk "目标电压 4300 原样"    "$(run 'sd_state_set ufcs_mv 4300; sd_uf_mv')" "4300"
chk "熔断温度越界回落 42"   "$(run 'sd_state_set ufcs_t 70; sd_uf_tmax')" "42"
chk "熔断温度 56 越界回落 42（上限 55）" "$(run 'sd_state_set ufcs_t 56; sd_uf_tmax')" "42"
chk "熔断温度 0 禁止回落 42" "$(run 'sd_state_set ufcs_t 0; sd_uf_tmax')" "42"
chk "熔断温度 55 上界原样"   "$(run 'sd_state_set ufcs_t 55; sd_uf_tmax')" "55"
chk "熔断温度 50 原样"      "$(run 'sd_state_set ufcs_t 50; sd_uf_tmax')" "50"

echo "[8] 单位兼容 / 双电芯折半 / 模糊节点扫描"
setup
printf '1500000\n' >"$BASE/vot/UFCS_CURR/force_val"
mms_on ufcs
chk "接管后仍是 µA 量级" "$(run 'sd_uf_tick; v=$(cat "$SD_VOTABLE/UFCS_CURR/force_val")
        [ "$v" -gt 100000 ] && echo ua || echo ma')" "ua"
setup; mms_on ufcs
printf '7600000\n' >"$BASE/ps/battery/voltage_now"
chk "双电芯 7600mV 折半 3800mV 升 150mA" "$(run 'sd_uf_tick; sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "1650"
setup; mms_on ufcs
printf '5500000\n' >"$BASE/ps/battery/voltage_now"
chk "双电芯低压 5500mV 折半 2750mV 升流封顶 200mA" "$(run 'sd_uf_tick; sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "1700"
setup; mms_on ufcs
rm -rf "$BASE/vot/UFCS_CURR"
mkdir -p "$BASE/vot/UFCS_DISABLE" "$BASE/vot/UFCS_VOL"
printf '1500\n' >"$BASE/vot/UFCS_DISABLE/force_val"
printf '0\n' >"$BASE/vot/UFCS_DISABLE/force_active"
printf '1500\n' >"$BASE/vot/UFCS_VOL/force_val"
printf '0\n' >"$BASE/vot/UFCS_VOL/force_active"
chk "模糊扫描排除 UFCS_DISABLE 与 UFCS_VOL" "$(run 'sd_uf_tick
        printf "%s:%s" "$(cat "$SD_VOTABLE/UFCS_DISABLE/force_active")" "$(cat "$SD_VOTABLE/UFCS_VOL/force_active")"')" "0:0"
mkdir -p "$BASE/vot/ufcs_curr_alt"
printf '1500\n' >"$BASE/vot/ufcs_curr_alt/force_val"
printf '0\n' >"$BASE/vot/ufcs_curr_alt/force_active"
chk "模糊扫描跳过 DISABLE 命中 ufcs_curr_alt" "$(run 'sd_uf_tick
        printf "%s:%s" "$(cat "$SD_VOTABLE/UFCS_DISABLE/force_active")" "$(cat "$SD_VOTABLE/ufcs_curr_alt/force_active")"')" "0:1"
setup; mms_on ufcs
printf '1500000\n' >"$BASE/vot/UFCS_CURR/force_val"
chk "µA 节点回滚不降级为 mA" "$(run 'chmod 444 "$SD_VOTABLE/UFCS_CURR/force_active"
        sd_uf_tick || true
        cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "1500000"
setup; mms_on ufcs
printf '6000000\n' >"$BASE/vot/UFCS_CURR/force_val"
printf '3800000\n' >"$BASE/ps/battery/voltage_now"
chk "恒流段 CC 守卫：µA 节点被清 0 后按 µA 写回 6000000" "$(run 'sd_uf_tick
        printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_val"
        sd_uf_tick
        cat "$SD_VOTABLE/UFCS_CURR/force_val"')" "6000000"
setup; mms_on ufcs
printf '6000\n' >"$BASE/vot/UFCS_CURR/force_val"
printf '3800000\n' >"$BASE/ps/battery/voltage_now"
chk "恒流段持续被内核钳位 3000mA：3 次重试后接受防死循环" "$(run 'sd_uf_tick
        for _i in 1 2 3 4; do
            printf "3000\n" >"$SD_VOTABLE/UFCS_CURR/force_val"
            sd_uf_tick
        done
        cat "$SD_RUN/ufcs.state"')" "ufcs 3000 3800"

echo "[9] 联动：FCC 亮屏让位 / hot_cutoff 交还 / 回滚保护"
setup; mms_on ufcs
chk "ufcs.lease 在位时 sd_scr_tick 让位" "$(run 'sd_uf_tick
        mkdir -p "$SD_PS/battery"
        : >"$SD_RUN/scr.orig"
        printf "%s|1000000\n" "$SD_PS/battery/constant_charge_current_max" >"$SD_RUN/scr.orig"
        printf "1000000\n" >"$SD_PS/battery/constant_charge_current_max"
        sd_state_set temp_mode charge
        sd_scr_tick
        test -f "$SD_RUN/scr.orig" || echo yielded')" "yielded"
setup; mms_on ufcs
chk "force_active 写入失败回滚原票值" "$(run 'chmod 444 "$SD_VOTABLE/UFCS_CURR/force_active"
        sd_uf_tick || true
        fa=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
        fv=$(cat "$SD_VOTABLE/UFCS_CURR/force_val")
        test -f "$SD_RUN/ufcs.hold" && [ "$fa" = 0 ] && [ "$fv" = 1500 ] && echo rolled')" "rolled"

echo "[10] 接线：守护分片、面板方案 A 开关、命令可用"
grep -q 'sd_uf_tick' "$SRC/lib/qc.sh" && ok "qc.sh 包含 ufcs 引擎" || bad "qc.sh 缺 ufcs"
grep -q 'sd_uf_tick' "$SRC/service.sh" && ok "守护调用 tick" || bad "守护没调用"
grep -q 'sd_uf_recover' "$SRC/service.sh" && ok "开机复位接管" || bad "没有复位"
grep -q 'sd_uf_release "守护退出"' "$SRC/service.sh" && ok "退出时撤票" || bad "退出不撤票"
grep -q 'id="ufV"' "$SRC/webroot/index.html" && ok "面板有提流状态" || bad "面板没有状态"
grep -q 'id="ufAuto"' "$SRC/webroot/index.html" && ok "面板有方案 A 开关" || bad "面板缺开关"
grep -q 'id="voteBtn"' "$SRC/webroot/index.html" && bad "残留旧 voteBtn" || ok "已清理旧 voteBtn"
grep -q '"proto":"%s"' "$SRC/action.sh" && ok "json 输出协议" || bad "没输出协议"
grep -q 'ufcs mv <4000-4600>' "$SRC/action.sh" && ok "命令行有 ufcs" || bad "命令行没有"

echo "[11] P0/P1 加固：vusb<4V 静默跳过 / read-before-clear / 抖动容错不绕过温控 / 60s 收回冷却 / 600s 软退避日志节流 / uninstall"
setup; mms_on ufcs
printf '3500000\n' >"$BASE/chg/voltage_now"
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
out=$(run 'sd_uf_tick
    printf "%s:%s:%s" \
        "$(cat "$SD_VOTABLE/UFCS_CURR/force_active")" \
        "$(test -f "$SD_RUN/ufcs.soft" && echo soft || echo no)" \
        "$(grep -c "UFCS 票值" "$SD_LOG" 2>/dev/null || echo 0)"')
chk "vusb<4V 时 sd_uf_engage 静默跳过不写 soft 也不记日志" "$out" "0:no:0"

setup; mms_on ufcs
out=$(run '
    sd_uf_tick
    printf "2500\n" >"$SD_VOTABLE/UFCS_CURR/force_val"
    _fa_before_read=0
    sd_uf_read() {
        _fa_before_read=$(tr -d " \r\n" <"$1/force_active")
        _sd_uf_val=2500; _sd_uf_u=ma; return 0
    }
    sd_uf_release "test"
    printf "%s:%s" "$_fa_before_read" "$(cat "$SD_VOTABLE/UFCS_CURR/force_val")"
')
chk "sd_uf_release 先读 force_val (active=1) 再清 active 并还原 1500" "$out" "1:1500"

setup; mms_on ufcs
out=$(run '
    sd_uf_tick
    printf "1\n" >"$SD_MMS/pps/data"   # both ufcs & pps on -> unknown
    sd_uf_tick; k1=$(test -f "$SD_RUN/ufcs.lease" && echo L || echo G)
    sd_uf_tick; k2=$(test -f "$SD_RUN/ufcs.lease" && echo L || echo G)
    printf "430\n" >"$SD_PS/battery/temp"
    sd_uf_tick; k3=$(test -f "$SD_RUN/ufcs.lease" && echo L || echo G)
    printf "%s:%s:%s" "$k1" "$k2" "$k3"
')
chk "unknown 抖动容错 2 拍保留租约，超温 43℃ 仍立即交还" "$out" "L:L:G"

setup; mms_on ufcs
out=$(run '
    SD_UPTIME=2000 sd_uf_tick
    printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; SD_UPTIME=2002 sd_uf_tick
    printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; SD_UPTIME=2004 sd_uf_tick
    printf "0\n" >"$SD_VOTABLE/UFCS_CURR/force_active"; SD_UPTIME=2006 sd_uf_tick
    SD_UPTIME=2040 sd_uf_tick; a1=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
    SD_UPTIME=2070 sd_uf_tick; a2=$(cat "$SD_VOTABLE/UFCS_CURR/force_active")
    printf "%s:%s" "$a1" "$a2"
')
chk "系统收回 force_active 走 60s 冷却（40s 阻断、64s 恢复）" "$out" "0:1"

setup; mms_on ufcs
printf '0\n' >"$BASE/vot/UFCS_CURR/force_val"
out=$(run '
    printf "log_level=2\n" >"$SD_STATE"
    sd_state_load
    SD_UPTIME=1000 sd_uf_tick
    SD_UPTIME=1030 sd_uf_tick
    SD_UPTIME=1650 sd_uf_tick
    grep -c "UFCS 票值" "$SD_LOG" 2>/dev/null || echo 0
')
chk "soft 退避信息日志 600s 节流（1000/1030 只记 1 条，1650 记第 2 条）" "$out" "2"

setup; mkdir -p "$BASE/data/run" "$BASE/proc"
printf 'ufcs 1500 ma\n' >"$BASE/data/run/ufcs.lease"
printf '1\n' >"$BASE/vot/UFCS_CURR/force_active"
printf '2400\n' >"$BASE/vot/UFCS_CURR/force_val"
printf '38000\n' >"$BASE/proc/shell-temp"
SD_DATA=$BASE/data SD_VOTABLE=$BASE/vot SD_SPOOF_DIR=$BASE/none MODDIR=$BASE/nomod \
    sh "$SRC/uninstall.sh" 2>/dev/null
chk "uninstall 释放 UFCS active=0" "$(tr -d ' \r\n' <"$BASE/vot/UFCS_CURR/force_active")" "0"
chk "uninstall 还原 UFCS 原票值 1500" "$(tr -d ' \r\n' <"$BASE/vot/UFCS_CURR/force_val")" "1500"
chk "uninstall 不清零 shell-temp" "$(tr -d ' \r\n' <"$BASE/proc/shell-temp")" "38000"

echo "[12] v3.1.27 回归：ufcs.unit (>12000 锁 ua) 与接管立即释放 scr.orig"
setup; mms_on ufcs
printf '15000\n' >"$BASE/vot/UFCS_CURR/force_val"
out=$(run '
    sd_uf_read "$SD_VOTABLE/UFCS_CURR"
    printf "%s:%s:%s" "$_sd_uf_val" "$_sd_uf_u" "$(tr -d " \r\n" <"$SD_DATA/ufcs.unit" 2>/dev/null)"
')
chk "sd_uf_read 15000 (>12000) 判为 15mA(ua) 并持久化 ufcs.unit" "$out" "15:ua:ua"

printf '10000\n' >"$BASE/vot/UFCS_CURR/force_val"
out2=$(run 'sd_uf_read "$SD_VOTABLE/UFCS_CURR"; printf "%s:%s" "$_sd_uf_val" "$_sd_uf_u"')
chk "持久化 ufcs.unit=ua 后新进程读 10000 仍判为 10mA(ua)" "$out2" "10:ua"

setup; mms_on ufcs
mkdir -p "$BASE/ps/battery"
printf '1000000\n' >"$BASE/ps/battery/constant_charge_current_max"
printf '%s|1000000\n' "$BASE/ps/battery/constant_charge_current_max" >"$BASE/data/run/scr.orig"
out=$(run 'sd_uf_tick; test -f "$SD_RUN/scr.orig" && echo kept || echo released')
chk "sd_uf_tick 接管时立即释放亮屏 FCC (清理 scr.orig)" "$out" "released"

echo "[13] v3.1.31 回归：高电量 >=70% 不接管 / 逼近红线急降 1500 与温和交还"
setup; mms_on ufcs
printf '70\n' >"$BASE/ps/battery/capacity"
chk "70% 边界不接管" "$(run 'sd_uf_tick; printf "%s:%s" "$(cat "$SD_VOTABLE/UFCS_CURR/force_active")" "$([ -f "$SD_RUN/ufcs.lease" ] && echo L || echo G)"')" "0:G"
printf '71\n' >"$BASE/ps/battery/capacity"
chk "71% 高电量不接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "0"
printf '69\n' >"$BASE/ps/battery/capacity"
chk "69% 正常接管" "$(run 'sd_uf_tick; cat "$SD_VOTABLE/UFCS_CURR/force_active"')" "1"

setup; mms_on ufcs
printf '4000\n' >"$BASE/vot/UFCS_CURR/force_val"
printf '4150000\n' >"$BASE/ps/battery/voltage_now"
out_ov=$(run '
    sd_uf_tick
    printf "4520000\n" >"$SD_PS/battery/voltage_now"
    sd_uf_tick
    v1=$(cat "$SD_VOTABLE/UFCS_CURR/force_val")
    l1=$([ -f "$SD_RUN/ufcs.lease" ] && echo L || echo G)
    printf "4540000\n" >"$SD_PS/battery/voltage_now"
    sd_uf_tick
    l2=$([ -f "$SD_RUN/ufcs.lease" ] && echo L || echo G)
    c2=$(awk "{print \$2}" "$SD_RUN/ufcs.cool" 2>/dev/null)
    h2=$([ -f "$SD_RUN/ovp.hold" ] && echo H || echo N)
    printf "%s:%s|%s:%s:%s" "$v1" "$l1" "$l2" "${c2:-0}" "$h2"
')
chk "超目标 120mV 急压 1500mA 且到 ovp-35 温和交还 (60s 冷却、不写 ovp.hold)" "$out_ov" "1500:L|G:60:N"

rm -rf "$BASE"
echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
