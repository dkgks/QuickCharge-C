#!/bin/sh
# 诊断日志两档化（默认 2）+ customize 迁移 + sd_tier_report 全矩阵单元测试
# 用法：sh tests/tiers-log-unit.sh
set -u
BASE=/tmp/qctl
ROOT=$BASE/root
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=${MODDIR:-$(cd "$(dirname "$0")/.." && pwd)}

setup() {
    rm -rf "$BASE"
    mkdir -p "$ROOT/ps/battery" "$ROOT/ps/usb" \
             "$ROOT/oplus/battery" "$ROOT/oplus/usb" "$ROOT/oplus/charger" \
             "$ROOT/mms/ufcs" "$ROOT/mms/pps" "$ROOT/mms/vooc" "$ROOT/mms/pd" \
             "$ROOT/vot" "$BASE/data" "$BASE/adb" "$BASE/fakebin" "$BASE/mod"
    ln -sfn "$MOD/lib" "$BASE/mod/lib"
    cp "$MOD/module.prop" "$MOD/action.sh" "$MOD/customize.sh" "$BASE/mod/"
    printf 'Charging\n' >"$ROOT/ps/battery/status"
    printf '34000\n'    >"$ROOT/ps/battery/temp"
    printf '40\n'       >"$ROOT/ps/battery/capacity"
    printf '4200000\n'  >"$ROOT/ps/battery/voltage_now"
    printf -- '-3000\n' >"$ROOT/ps/battery/current_now"
    printf '8850000\n'  >"$ROOT/ps/usb/voltage_now"
    printf '1\n'        >"$ROOT/ps/usb/online"
    local p
    for p in ufcs pps vooc pd; do
        printf '0\n' >"$ROOT/mms/$p/item_id"
        printf '0\n' >"$ROOT/mms/$p/data"
    done
    printf '1\n' >"$ROOT/mms/ufcs/data"
}

run_sh() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_OPLUS_USB=$ROOT/oplus/usb SD_MMS=$ROOT/mms SD_VOTABLE=$ROOT/vot \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_ZONE_GLOB="$ROOT/zones/thermal_zone*" \
    SD_ADB=$BASE/adb SD_NO_DAEMON=1 MODDIR=$BASE/mod \
    sh -c '. "$MODDIR/lib/qc.sh"; '"$1" 2>"$BASE/err.txt"
}

run_act() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_OPLUS_USB=$ROOT/oplus/usb SD_MMS=$ROOT/mms SD_VOTABLE=$ROOT/vot \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_ZONE_GLOB="$ROOT/zones/thermal_zone*" \
    SD_ADB=$BASE/adb SD_NO_DAEMON=1 SD_MODDIR=$BASE/mod \
    sh "$BASE/mod/action.sh" "$@" 2>"$BASE/err.txt"
}

echo "[1] 默认 log_level=2 与 sd_state_load 两档归一"
setup
rm -f "$BASE/data/state.conf"
chk "无 state.conf 时 sd_state_load 默认 _st_log_level=2" \
    "$(run_sh 'sd_state_load; printf "%s:%s:%s" "$_st_log_level" "$_sd_lv" "$(sd_state_get log_level)"')" "2:2:2"
run_sh 'sd_state_load; sd_chg_snapshot 1' >/dev/null
chk "无 state.conf 时默认记录充电快照" "$(grep -c '\[chg\]' "$BASE/data/log.txt" 2>/dev/null || echo 0)" "1"

setup
printf 'log_level=4\n' >"$BASE/data/state.conf"
chk "历史 log_level=4 加载归一为 2" \
    "$(run_sh 'sd_state_load; printf "%s:%s" "$_st_log_level" "$_sd_lv"')" "2:2"
run_sh 'sd_state_load; sd_info test "info_ok"; sd_dbg test "dbg_drop"' >/dev/null
grep -q 'info_ok' "$BASE/data/log.txt" 2>/dev/null && ok "归一后 I 级正常落盘" || bad "归一后丢了 I 级"
grep -q 'dbg_drop' "$BASE/data/log.txt" 2>/dev/null && bad "归一后仍落了 D 级" || ok "归一后 D 级不再刷盘"

setup
printf 'log_level=1\n' >"$BASE/data/state.conf"
chk "历史 log_level=1 加载归一为 2" \
    "$(run_sh 'sd_state_load; printf "%s:%s" "$_st_log_level" "$_sd_lv"')" "2:2"

setup
printf 'log_level=0\n' >"$BASE/data/state.conf"
chk "log_level=0 保持关闭" \
    "$(run_sh 'sd_state_load; printf "%s:%s" "$_st_log_level" "$_sd_lv"')" "0:0"
run_sh 'sd_state_load; sd_info test "no_i"; sd_err test "keep_e"' >/dev/null
grep -q 'no_i' "$BASE/data/log.txt" 2>/dev/null && bad "level=0 竟写了 I" || ok "level=0 不写 I"
grep -q 'keep_e' "$BASE/data/log.txt" 2>/dev/null && ok "level=0 仍保留 E" || bad "level=0 丢了 E"

echo "[2] sd_set_log 关键字映射与 action.sh status/json/level"
setup
chk "sd_set_log off → 0" "$(run_sh 'sd_state_load; sd_set_log off >/dev/null; sd_state_get log_level')" "0"
chk "sd_set_log on → 2"  "$(run_sh 'sd_state_load; sd_set_log on >/dev/null; sd_state_get log_level')" "2"
chk "sd_set_log 4 → 2"   "$(run_sh 'sd_state_load; sd_set_log 4 >/dev/null; sd_state_get log_level')" "2"
chk "sd_set_log 1 → 2"   "$(run_sh 'sd_state_load; sd_set_log 1 >/dev/null; sd_state_get log_level')" "2"
chk "sd_set_log 关闭 → 0" "$(run_sh 'sd_state_load; sd_set_log 关闭 >/dev/null; sd_state_get log_level')" "0"
chk "sd_set_log 开启 → 2" "$(run_sh 'sd_state_load; sd_set_log 开启 >/dev/null; sd_state_get log_level')" "2"
rc_bad=0
run_sh 'sd_state_load; sd_set_log bogus >/dev/null' || rc_bad=$?
chk "sd_set_log 非法参数返回 1" "$rc_bad" "1"

setup
rm -f "$BASE/data/state.conf"
st_out=$(run_act status)
echo "$st_out" | grep -q '诊断日志  开启（详细）' && ok "无 state.conf 时 status 显示开启（详细）" || bad "status 错：$st_out"
js_out=$(run_act json)
echo "$js_out" | grep -q '"level":"2"' && echo "$js_out" | grep -q '"log_level":2' \
    && ok "无 state.conf 时 json 输出 level=2" || bad "json 错：$js_out"

lv_out=$(run_act level off)
echo "$lv_out" | grep -q '诊断日志 -> 关闭' && ok "action.sh level off 输出关闭" || bad "level off 错：$lv_out"
run_act status | grep -q '诊断日志  关闭' && ok "level off 后 status 显示关闭" || bad "level off 后 status 错"
run_act json | grep -q '"log_level":0' && ok "level off 后 json 输出 log_level=0" || bad "level off 后 json 错"

lv_out=$(run_act level)
echo "$lv_out" | grep -q '诊断日志 -> 开启（详细）' && ok "action.sh level 默认开启（详细）" || bad "level 默认错：$lv_out"

echo "[3] customize.sh 新装默认 2 与 defrev 6→7 升级迁移"
run_customize() {
    cat >"$BASE/fakebin/getprop" <<'EOF'
#!/bin/sh
case "$1" in
    ro.product.odm.manufacturer) echo OPPO ;;
    ro.product.model) echo TEST ;;
    ro.soc.model) echo SM8750 ;;
    ro.build.version.release) echo 15 ;;
    *) echo "" ;;
esac
EOF
    chmod +x "$BASE/fakebin/getprop"
    PATH="$BASE/fakebin:$PATH" MODPATH="$BASE/mod" SD_DATA="$BASE/data" \
    SD_ROOT="$ROOT" SD_ADB="$BASE/adb" SD_PS="$ROOT/ps" \
    SD_ZONE_GLOB="$ROOT/zones/thermal_zone*" \
    sh -c 'ui_print() { :; }; . "$MODPATH/customize.sh"' >/dev/null 2>&1
}

setup
rm -f "$BASE/data/state.conf"
run_customize
chk "新装 state.conf 写入 log_level=2" "$(sed -n 's/^log_level=//p' "$BASE/data/state.conf")" "2"
chk "新装 state.conf 写入 defrev=7"    "$(sed -n 's/^defrev=//p' "$BASE/data/state.conf")" "7"

setup
printf 'defrev=6\nlog_level=1\n' >"$BASE/data/state.conf"
run_customize
chk "升级 defrev=6 log_level=1 → 2" "$(sed -n 's/^log_level=//p' "$BASE/data/state.conf")" "2"
chk "升级后 defrev=7"               "$(sed -n 's/^defrev=//p' "$BASE/data/state.conf")" "7"

setup
printf 'defrev=6\nlog_level=4\n' >"$BASE/data/state.conf"
run_customize
chk "升级 defrev=6 log_level=4 → 2" "$(sed -n 's/^log_level=//p' "$BASE/data/state.conf")" "2"

setup
printf 'defrev=6\nlog_level=0\n' >"$BASE/data/state.conf"
run_customize
chk "升级 defrev=6 log_level=0 保留关闭" "$(sed -n 's/^log_level=//p' "$BASE/data/state.conf")" "0"

echo "[4] tiers 单位精度（mA vs µA / chg_current_max / 前导 0）与两行窄排版"
setup
printf '5000000\n' >"$ROOT/ps/battery/constant_charge_current_max"
printf '4400\n'    >"$ROOT/ps/battery/bcc_current"
printf '2000\n'    >"$ROOT/ps/battery/input_current_limit"
printf '100000\n'  >"$ROOT/ps/usb/current_max"
printf '5000\n'    >"$ROOT/oplus/battery/current_max"
printf '4400\n'    >"$ROOT/oplus/battery/chg_current_max"
printf '0800\n'    >"$ROOT/oplus/usb/current_max"
out=$(run_sh 'sd_tier_report')
err=$(cat "$BASE/err.txt")
chk "tiers 执行零 stderr（含 0800）" "$err" ""
echo "$out" | grep -q 'constant_charge_current_max  5000mA' && ok "µA 5000000 → 5000mA" || bad "FCC 错：$out"
echo "$out" | grep -q 'bcc_current                  4400mA' && ok "bcc_current 4400 → 4400mA（不再变 4mA）" || bad "bcc_current 错：$out"
echo "$out" | grep -q 'input_current_limit          2000mA' && ok "input_current_limit 2000 → 2000mA" || bad "input_current_limit 错：$out"
echo "$out" | grep -q 'usb/current_max              100mA'  && ok "USB 100000µA → 100mA" || bad "usb 100000µA 错：$out"
echo "$out" | grep -q 'current_max                  5000mA' && ok "oplus current_max 5000 → 5000mA" || bad "oplus current_max 错：$out"
echo "$out" | grep -q 'chg_current_max              4400mA' && ok "chg_current_max 4400 → 4400mA" || bad "chg_current_max 错：$out"
echo "$out" | grep -q 'usb/current_max              800mA'  && ok "oplus usb 0800 → 800mA（剥前导 0）" || bad "oplus usb 错：$out"
echo "$out" | grep -q '\[oplus\] 驱动侧充电电流上限'        && ok "oplus 节点带 [oplus] 标记" || bad "缺 [oplus] 标记：$out"

setup
printf '500\n' >"$ROOT/oplus/battery/current_max"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q 'current_max                  500mA' && ok "<1000 mA (500) 保留 mA 单位" || bad "500mA 错：$out"

echo "[5] charge_control_limit 档位 vs µA/mA 判定"
setup
printf '4\n'  >"$ROOT/ps/battery/charge_control_limit"
printf '16\n' >"$ROOT/ps/battery/charge_control_limit_max"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q 'charge_control_limit         4 ' && ok "档位 4 原样展示为 4" || bad "档位展示错：$out"
echo "$out" | grep -q 'thermal HAL 限流档位 4' && ok "档位 4 判读为档位 4（不再报 0mA）" || bad "档位判读错：$out"
echo "$out" | grep -q '0mA' && bad "档位 4 误出现 0mA：$out" || ok "不含误导性 0mA"

setup
printf '1500000\n' >"$ROOT/ps/battery/charge_control_limit"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q 'thermal HAL 写入了 1500mA' && ok "µA 1500000 判读为 1500mA" || bad "µA limit 错：$out"

setup
printf '2000\n' >"$ROOT/ps/battery/charge_control_limit"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q 'thermal HAL 写入了 2000mA' && ok "mA 2000 判读为 2000mA" || bad "mA limit 错：$out"

echo "[6] _sd_tier_verdict 单边缺失不报错、混单位不误报、防 INT_MAX 溢出、chg_current_max 兜底"
setup
printf '4400000\n' >"$ROOT/ps/battery/constant_charge_current_max"
out=$(run_sh 'sd_tier_report')
chk "仅有 fcc 无 cmax 时零 stderr" "$(cat "$BASE/err.txt")" ""

setup
printf '5000000\n' >"$ROOT/ps/battery/current_max"
out=$(run_sh 'sd_tier_report')
chk "仅有 cmax 无 fcc 时零 stderr" "$(cat "$BASE/err.txt")" ""

setup
printf '5000\n'    >"$ROOT/oplus/battery/constant_charge_current_max"
printf '5000000\n' >"$ROOT/ps/battery/current_max"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q '没有节点在压' && ok "混单位 5000mA vs 5000000µA 不误报" || bad "混单位误报：$out"

setup
printf '3000000\n' >"$ROOT/ps/battery/constant_charge_current_max"
printf '5000\n'    >"$ROOT/oplus/battery/chg_current_max"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q 'FCC 3000mA，低于上限 5000mA' \
    && ok "缺 current_max 时回退 chg_current_max 且跨单位精准比对" || bad "回退比对错：$out"

setup
printf '2147483647\n' >"$ROOT/ps/battery/constant_charge_current_max"
printf '5000000\n'    >"$ROOT/ps/battery/current_max"
out=$(run_sh 'sd_tier_report')
chk "INT_MAX 哨兵零 stderr" "$(cat "$BASE/err.txt")" ""
echo "$out" | grep -q '没有节点在压' && ok "INT_MAX 哨兵不溢出不误报" || bad "INT_MAX 误报：$out"

echo "[7] power_supply + oplus_chg 双探不遮蔽 & cool_down 1/≥2 区分"
setup
printf '0\n' >"$ROOT/ps/battery/thermal_charging"
printf '1\n' >"$ROOT/oplus/battery/thermal_charging"
out=$(run_sh 'sd_tier_report')
cnt_th=$(printf '%s\n' "$out" | grep -c 'thermal_charging')
[ "$cnt_th" -ge 2 ] && ok "两处 thermal_charging 同时展示不遮蔽" || bad "oplus thermal_charging 被遮蔽：$out"
echo "$out" | grep -q '系统温控正在限充（thermal_charging=1）' \
    && ok "power_supply=0 不遮蔽 oplus_chg=1 限流判定" || bad "未命中 oplus thermal_charging：$out"

setup
printf '1\n' >"$ROOT/oplus/battery/oplus_cool_down"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q 'oplus_cool_down' && ok "探测到 oplus_cool_down" || bad "漏掉 oplus_cool_down：$out"
echo "$out" | grep -q '仅 10W 限制（cool_down=1' && ok "cool_down=1 区分 10W 用户侧限制" || bad "cool_down=1 判读错：$out"

setup
printf '3\n' >"$ROOT/oplus/charger/cool_down"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q '驱动降流档 cool_down=3' && ok "charger/cool_down=3 命中驱动降流档" || bad "cool_down=3 错：$out"

echo "[8] 未充电守卫、协议缓存刷新与 sd_probe 文案"
setup
printf 'Discharging\n' >"$ROOT/ps/battery/status"
printf '0\n'           >"$ROOT/ps/usb/online"
printf '4\n'           >"$ROOT/ps/battery/charge_control_limit"
printf '3\n'           >"$ROOT/oplus/battery/cool_down"
out=$(run_sh 'sd_tier_report')
echo "$out" | grep -q '当前没在充电，上面输入侧的数值是待机默认值' && ok "未充电提示待机默认值" || bad "缺未充电提示：$out"
echo "$out" | grep -q '限流点：当前未充电，插电后再判定' && ok "未充电跳过误判限流点" || bad "未充电仍报假限流：$out"
echo "$out" | grep -q '驱动降流档' && bad "未充电竟报驱动降流档：$out" || ok "未充电无假降流结论"

setup
out2=$(run_sh 'sd_tier_report >/dev/null
    printf "0\n" >"$SD_MMS/ufcs/data"
    printf "1\n" >"$SD_MMS/vooc/data"
    sd_tier_report')
echo "$out2" | grep -q '协议 vooc' && ok "sd_tier_report 重判前清协议缓存（ufcs→vooc）" || bad "协议缓存陈旧：$out2"

setup
pr_out=$(run_sh 'sd_probe')
echo "$pr_out" | grep -q '模块会写 force_val 提流' && ok "sd_probe votable 文案已更新" || bad "sd_probe 文案陈旧：$pr_out"

echo "[9] WebUI 与 customize.sh 静态检查"
grep -q 'id="logDetail">开启</button>' "$MOD/webroot/index.html" && ok "WebUI 按钮文案为开启" || bad "WebUI 按钮未更新"
grep -q 'apply("level on"' "$MOD/webroot/index.html" && grep -q 'apply("level off"' "$MOD/webroot/index.html" \
    && ok "WebUI 发送 level on/off" || bad "WebUI 命令未对齐"
grep -q 'GPLv3 开源免费' "$MOD/customize.sh" && ok "customize.sh 许可证头为 GPLv3" || bad "customize.sh 缺 GPLv3 头"

rm -rf "$BASE"
echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
