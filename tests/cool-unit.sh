#!/bin/sh
# sd_cool_tick & shell_apply 单元测试：假 sysroot + 直接调用函数，不依赖真机
# 用法：sh tests/cool-unit.sh
set -u
BASE=/tmp/qcu
ROOT=$BASE/root
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }

MOD=${MODDIR:-$(cd "$(dirname "$0")/.." && pwd)}

setup() {
    rm -rf "$BASE"
    mkdir -p "$ROOT/ps/battery" "$ROOT/oplus/battery" "$ROOT/bl/panel0-backlight" "$ROOT/proc" "$ROOT/zones" "$BASE/data"
    printf 'Charging\n' >"$ROOT/ps/battery/status"
    printf '34000\n'    >"$ROOT/ps/battery/temp"
    printf '40\n'       >"$ROOT/ps/battery/capacity"
    printf '512\n'      >"$ROOT/bl/panel0-backlight/actual_brightness"
    printf '7\n'        >"$ROOT/oplus/battery/cool_down"
    # 默认给一个「确实被降流」的电流：电流读不到时 cool_tick 不再动节点，
    # 没这一行所有用例都会因为「不知道电流」而跳过。
    printf '1500000\n'  >"$ROOT/ps/battery/current_now"
    cat >"$BASE/data/state.conf" <<'EOF'
temp_mode=static
shell_temp=30
log_level=3
EOF
}

# 每次新起子 shell，避免函数间状态残留
run_cool() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_SHELL_TEMP=$ROOT/proc/shell-temp \
    SD_ZONE_GLOB="$ROOT/zones/thermal_zone*" MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=$1; sd_cool_tick' _ "$1" 2>/dev/null
}

run_qc() {
    ROOT=$ROOT SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_SHELL_TEMP=$ROOT/proc/shell-temp \
    SD_ZONE_GLOB="$ROOT/zones/thermal_zone*" MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; '"$1" 2>/dev/null
}

cool() { cat "$ROOT/oplus/battery/cool_down" | tr -d ' \r\n'; }
setb() { printf '%s\n' "$2" >"$ROOT/ps/battery/$1"; }
setcool() { printf '%s\n' "$1" >"$ROOT/oplus/battery/cool_down"; }
mkz() { mkdir -p "$ROOT/zones/$1"; printf '%s\n' "$2" >"$ROOT/zones/$1/type"; printf '%s\n' "$3" >"$ROOT/zones/$1/temp"; [ $# -ge 4 ] && printf '%s\n' "$4" >"$ROOT/zones/$1/emul_temp"; }

echo "[1] 只读：任何电流/温度/电量/屏幕都不改 cool_down"
# 3.0~3.1.12 这里会写 0。三次实测全是净损失，3.1.13 起只读，下面每个场景都必须原样不动。
setup; run_cool 1
chk "34℃/40% → 不动" "$(cool)" "7"

setup; setb temp 46000; run_cool 1
chk "46℃ → 不动" "$(cool)" "7"

setup; setb temp 49000; run_cool 1
chk "49℃ → 不动" "$(cool)" "7"

setup; setb capacity 90; run_cool 1
chk "90% → 不动" "$(cool)" "7"

setup; setb capacity 90; setb temp 46000; run_cool 1
chk "90% 且 46℃ → 不动" "$(cool)" "7"

echo "[1b] 电流高低都不写"
setup; setb current_now 4300000; run_cool 1
chk "4.3A 满速 → 不动" "$(cool)" "7"

setup; setb current_now 1500000; run_cool 1
chk "1.5A（看着像被降流）→ 不动" "$(cool)" "7"

setup; setb current_now 368000; run_cool 1
chk "368mA（一加 15 那种极端低流）→ 不动" "$(cool)" "7"

setup; setb current_now 2499000; run_cool 1
chk "2499mA（旧 2.5A 闸的边界）→ 不动" "$(cool)" "7"

setup; rm -f "$ROOT/ps/battery/current_now"; run_cool 1
chk "没有 current_now → 不动" "$(cool)" "7"

echo "[1c] 档位原样保留，一个字节都不写"
setup; setcool 3; run_cool 1
chk "档位 3 → 还是 3" "$(cool)" "3"

setup; setcool 13; run_cool 1
chk "档位 13（亮屏上限）→ 还是 13" "$(cool)" "13"

setup; setcool 0; run_cool 1
chk "已经是 0 → 保持 0" "$(cool)" "0"

echo "[1d] 只读也要留痕：档位变了记一条，不变不重复"
run_seq() {   # $1 = 两轮之间要不要改档位
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_SHELL_TEMP=$ROOT/proc/shell-temp \
    SD_ZONE_GLOB="$ROOT/zones/thermal_zone*" MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1
           sd_cool_tick
           [ -n "$1" ] && printf "%s\n" "$1" >"$SD_OPLUS_CHG/cool_down"
           sd_cool_tick' _ "$1" 2>/dev/null
}
logc() { grep -ac '\[charge\] cool=' "$BASE/data/log.txt" 2>/dev/null || echo 0; }

setup; setcool 7; run_seq ""
chk "两轮同档位只记 1 条" "$(logc)" "1"

setup; setcool 7; run_seq 3
chk "档位 7→3 记 2 条" "$(logc)" "2"

setup; setcool 3; run_seq 0
chk "档位 3→0 也记" "$(logc)" "2"

chk "日志里有档位与归因" \
    "$(grep -acE 'cool=3 cause=.*' "$BASE/data/log.txt" 2>/dev/null || echo 0)" "1"

echo "[2] 不该动的场景"
setup; run_cool 0
chk "灭屏同样不动" "$(cool)" "7"

setup; setb status Discharging; run_cool 1
chk "未充电 → 不动" "$(cool)" "7"

setup
printf 'cool_guard=0\n' >>"$BASE/data/state.conf"
run_cool 1
chk "残留的 cool_guard 键不影响（写回路径已删）" "$(cool)" "7"

echo "[3] 屏幕判定：任一亮度节点有值就算亮屏"
run_screen() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_screen_tick; sd_screen_tick; echo "$_sd_screen_on"' 2>/dev/null
}

setup; mkdir -p "$ROOT/bl/dsi-backlight"
printf '0\n'   >"$ROOT/bl/dsi-backlight/actual_brightness"
chk "panel0=0 但 dsi=512 → 亮" "$(run_screen)" "1"

setup; mkdir -p "$ROOT/bl/dsi-backlight"
printf '0\n'   >"$ROOT/bl/dsi-backlight/actual_brightness"
printf '0\n'   >"$ROOT/bl/panel0-backlight/actual_brightness"
chk "全部为 0 → 灭" "$(run_screen)" "0"

setup; rm -rf "$ROOT/bl"
chk "无亮度节点 → 按亮屏" "$(run_screen)" "1"

echo "[4] 节点缺失与幂等"
setup; rm -f "$ROOT/oplus/battery/cool_down"; run_cool 1
chk "无 cool_down 节点不报错" "$?" "0"

setup; setcool 0; run_cool 1
chk "已是 0 时保持" "$(cool)" "0"

echo "[5] 亮屏快充 FCC 死区"
FCC=$ROOT/oplus_chg/battery/chg_current_max
run_scr() {
    SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_CURR_NODES=$FCC SD_BL=$ROOT/bl SD_FB=$ROOT/none MODDIR=$MOD \
    sh -c '. "$MODDIR/lib/qc.sh"; sd_state_load; _sd_st_loaded=1; _sd_screen_on=1; sd_scr_apply >/dev/null; cat "$SD_CURR_NODES"' 2>/dev/null
}

setup; mkdir -p "$BASE/data/run" "$ROOT/oplus_chg/battery"
printf '2000\n' >"$BASE/data/run/fcc.norm"
printf '1500\n' >"$FCC"
chk "1500 在死区内 → 不写" "$(run_scr | tr -d ' \r\n')" "1500"

setup; mkdir -p "$BASE/data/run" "$ROOT/oplus_chg/battery"
printf '2000\n' >"$BASE/data/run/fcc.norm"
printf '1400\n' >"$FCC"
chk "1400 低于 3/4 → 写回 2000" "$(run_scr | tr -d ' \r\n')" "2000"

setup; mkdir -p "$BASE/data/run" "$ROOT/oplus_chg/battery"
printf '2000\n' >"$BASE/data/run/fcc.norm"
printf '2300\n' >"$FCC"
chk "2300 已超目标 → 不动" "$(run_scr | tr -d ' \r\n')" "2300"

echo "[6] /proc/shell-temp 格式自动探测与写入"
setup
printf 'shell_back:38000\n' >"$ROOT/proc/shell-temp"
run_qc 'sd_shell_apply 30'
chk "name 格式探测并缓存" "$(tr -d ' \r\n' <"$BASE/data/run/shell.fmt")" "name"
chk "name 格式写入 shell_back:30000" "$(tr -d ' \r\n' <"$ROOT/proc/shell-temp")" "shell_back:30000"

setup
printf '0 38000\n' >"$ROOT/proc/shell-temp"
run_qc 'sd_shell_apply 30'
chk "idx 格式探测并缓存" "$(tr -d ' \r\n' <"$BASE/data/run/shell.fmt")" "idx"
chk "idx 格式写入 9 30000" "$(tr -d '\r\n' <"$ROOT/proc/shell-temp")" "9 30000"

setup
printf '38000\n' >"$ROOT/proc/shell-temp"
run_qc 'sd_shell_apply 30'
chk "plain 格式探测并缓存" "$(tr -d ' \r\n' <"$BASE/data/run/shell.fmt")" "plain"
chk "plain 格式写入 30000" "$(tr -d ' \r\n' <"$ROOT/proc/shell-temp")" "30000"

# 缓存生效验证：run/shell.fmt 已是 name 时不因文件内容改写而重判
printf '0 38000\n' >"$ROOT/proc/shell-temp"
printf 'name\n' >"$BASE/data/run/shell.fmt"
chk "复用 shell.fmt 缓存" "$(run_qc 'sd_shell_fmt_detect; printf "%s" "$_sd_sh_fmt"')" "name"

# 归零时不写 /proc/shell-temp，避免进低温保护
setup
mkz thermal_zone0 shell_back 30000 30000
printf '38000\n' >"$ROOT/proc/shell-temp"
run_qc 'sd_shell_apply 0'
chk "归零不写 proc/shell-temp" "$(tr -d ' \r\n' <"$ROOT/proc/shell-temp")" "38000"
chk "归零 emul_temp 写 0" "$(tr -d ' \r\n' <"$ROOT/zones/thermal_zone0/emul_temp")" "0"

echo "[6b] /proc/shell-temp 无换行读取、回读校验与 plain->idx 自动回退"
setup
printf '39329' >"$ROOT/proc/shell-temp"
chk "无换行读取 39329 -> 39" "$(run_qc 'sd_shell_proc_temp && printf "%s" "$_sd_rv"')" "39"
printf '0 25000\n1 26000\n' >"$ROOT/proc/shell-temp"
chk "idx 多行读取取最大值 26" "$(run_qc 'sd_shell_proc_temp && printf "%s" "$_sd_rv"')" "26"
printf 'shell_back:28000\n' >"$ROOT/proc/shell-temp"
chk "name 格式读取 28" "$(run_qc 'sd_shell_proc_temp && printf "%s" "$_sd_rv"')" "28"

setup
mkz thermal_zone0 shell_back 25000 0
printf '39329' >"$ROOT/proc/shell-temp"
out=$(run_qc 'sd_shell_reads >/dev/null; sd_shell_verify 25 && echo ok || echo "fail:${_sd_sh_max:-?}"')
chk "emul=25 但 proc/shell-temp=39329 判校验失败" "$out" "fail:39"

setup
mkz thermal_zone0 shell_back 25000 0
printf '39329' >"$ROOT/proc/shell-temp"
run_qc '
    sd_shell_proc_write_fmt() {
        local fmt="$1" ms="$2" i=0
        case "$fmt" in
            plain) return 0 ;;   # 模拟 RMX5200 内核忽略 plain 写入（节点保持 39329）
            idx|none)
                while [ "$i" -lt 10 ]; do
                    printf "%s %s\n" "$i" "$ms" >"$SD_SHELL_TEMP" 2>/dev/null
                    i=$((i + 1))
                done
                return 0 ;;
            name)
                printf "shell_back:%s\n" "$ms" >"$SD_SHELL_TEMP" 2>/dev/null ;;
        esac
    }
    sd_shell_apply 25
'
chk "plain 写入无效自动切换 shell.fmt 为 idx" "$(tr -d ' \r\n' <"$BASE/data/run/shell.fmt")" "idx"
chk "自动切 idx 后写入 9 25000" "$(tr -d '\r\n' <"$ROOT/proc/shell-temp")" "9 25000"
st=$(tr -d '\r\n' <"$BASE/data/run/shell.state")
echo "$st" | grep -q 'ok=1' && echo "$st" | grep -q 'fmt=idx' \
    && ok "切换 idx 后 shell.state ok=1 fmt=idx" || bad "切换 idx 后状态错: $st"
grep -q '自动切换为 idx' "$BASE/data/log.txt" 2>/dev/null \
    && ok "日志记录 plain -> idx 自动切换" || bad "日志未记录切换"

echo "[7] 壳温三路识别与回读校验 (<=2℃ 容差)"
setup
mkz thermal_zone0 shell_back 38000 0
run_qc 'sd_shell_apply 30'
chk "emul_temp 写入 30000" "$(tr -d ' \r\n' <"$ROOT/zones/thermal_zone0/emul_temp")" "30000"
st=$(tr -d '\r\n' <"$BASE/data/run/shell.state")
echo "$st" | grep -q 'ok=0' && echo "$st" | grep -q 'why=no_effect' \
    && ok "temp 未降时 ok=0 why=no_effect" || bad "未压住判定错: $st"

printf '30000\n' >"$ROOT/zones/thermal_zone0/temp"
run_qc 'sd_shell_apply 30'
st=$(tr -d '\r\n' <"$BASE/data/run/shell.state")
echo "$st" | grep -q 'ok=1' && echo "$st" | grep -q 'why=ok' \
    && ok "temp=30000 时 ok=1 why=ok" || bad "压住判定错: $st"

printf '32000\n' >"$ROOT/zones/thermal_zone0/temp"
run_qc 'sd_shell_apply 30'
st=$(tr -d '\r\n' <"$BASE/data/run/shell.state")
echo "$st" | grep -q 'ok=1' && echo "$st" | grep -q 'why=ok' \
    && ok "temp=32000 (<=2℃ 容差) 时 ok=1 why=ok" || bad "2℃ 容差判定错: $st"

printf '33000\n' >"$ROOT/zones/thermal_zone0/temp"
run_qc 'sd_shell_apply 30'
st=$(tr -d '\r\n' <"$BASE/data/run/shell.state")
echo "$st" | grep -q 'ok=0' && echo "$st" | grep -q 'why=no_effect' \
    && ok "temp=33000 (>2℃) 时 ok=0 why=no_effect" || bad "超容差判定错: $st"

echo "[8] 同目标复检：压住后被外部改回能察觉并重写"
setup
mkz thermal_zone0 shell_back 30000 0
run_qc '
    sd_shell_apply 30
    printf "39000\n" >"$ROOT/zones/thermal_zone0/temp"
    printf "0\n" >"$ROOT/zones/thermal_zone0/emul_temp"
    sd_shell_apply 30
'
chk "被改回 39000 后重新写 emul_temp=30000" "$(tr -d ' \r\n' <"$ROOT/zones/thermal_zone0/emul_temp")" "30000"
st=$(tr -d '\r\n' <"$BASE/data/run/shell.state")
echo "$st" | grep -q 'ok=0' && echo "$st" | grep -q 'why=no_effect' \
    && ok "复检失败写回 shell.state ok=0 why=no_effect" || bad "复检状态错: $st"

echo "[9] 连字符 shell-back 识别与最热一路判定"
setup
mkz thermal_zone0 shell-back 31000 0
chk "shell-back 被 sd_shell_scan 识别 (_sd_sh_n=1)" \
    "$(run_qc 'sd_shell_scan; printf "%s" "$_sd_sh_n"')" "1"
mkz thermal_zone1 shell_front 28000 0
mkz thermal_zone2 shell_frame 35000 0
chk "三路取最热 35℃" \
    "$(run_qc '_sd_scanned=0; sd_zone_scan; sd_shell_reads >/dev/null; printf "%s" "$_sd_sh_max"')" "35"

echo "[10] sd_pwr_cause 5 态归因与 (cur, cause) 去重"
setup; sed -i 's/temp_mode=static/temp_mode=off/' "$BASE/data/state.conf"
chk "temp_mode=off → spoof_off" "$(run_qc 'sd_pwr_cause 6; printf "%s" "$_sd_pwr_cause"')" "spoof_off"

setup
chk "cool=0 → ok" "$(run_qc 'sd_pwr_cause 0; printf "%s" "$_sd_pwr_cause"')" "ok"
chk "cool=1 → low_power" "$(run_qc 'sd_pwr_cause 1; printf "%s" "$_sd_pwr_cause"')" "low_power"

mkdir -p "$BASE/data/run"
printf 'ok=0 why=no_effect fmt=none up=10 max=38\n' >"$BASE/data/run/shell.state"
chk "cool=6 且 ok=0 → spoof_failed" "$(run_qc 'sd_pwr_cause 6; printf "%s" "$_sd_pwr_cause"')" "spoof_failed"

printf 'ok=1 why=ok fmt=none up=10 max=30\n' >"$BASE/data/run/shell.state"
chk "cool=6 且 ok=1 → thermal" "$(run_qc 'sd_pwr_cause 6; printf "%s" "$_sd_pwr_cause"')" "thermal"

# 同档位 cool=6 但归因由 thermal 变为 spoof_failed 时应再次记录并告警
setup; mkdir -p "$BASE/data/run"
setcool 6
printf 'ok=1 why=ok fmt=none up=10 max=30\n' >"$BASE/data/run/shell.state"
run_qc '
    sd_cool_tick
    printf "ok=0 why=no_effect fmt=none up=11 max=38\n" >"$SD_DATA/run/shell.state"
    sd_cool_tick
'
chk "cool 不变但 cause 变化时记录 2 条" "$(logc)" "2"
grep -q 'cause=spoof_failed' "$BASE/data/log.txt" && ok "日志记录 spoof_failed" || bad "缺 spoof_failed"

echo "[11] hot_cutoff (42-55℃) 与 state.conf dyn→static 兼容"
setup
cat >"$BASE/data/state.conf" <<'EOF'
temp_mode=dyn
shell_temp=30
hot_cutoff=45
log_level=3
EOF
mkz thermal_zone0 shell_back 30000 30000
setb temp 46000
run_qc '
    sd_hot_cutoff_chk
    printf "cut1=%s emul=%s\n" "$_sd_hot_cut" "$(tr -d " \r\n" <"$ROOT/zones/thermal_zone0/emul_temp")"
    printf "41000\n" >"$SD_PS/battery/temp"
    sd_hot_cutoff_chk
    printf "cut2=%s\n" "$_sd_hot_cut"
' >"$BASE/hc.out"
grep -q 'cut1=1 emul=0' "$BASE/hc.out" && ok "hot_cutoff 46>=45 触发并归零 emul_temp" || bad "hot_cutoff 触发错: $(cat "$BASE/hc.out")"
grep -q 'cut2=0' "$BASE/hc.out" && ok "hot_cutoff 41<=42 滞回解除" || bad "hot_cutoff 滞回错: $(cat "$BASE/hc.out")"
chk "dyn 兼容不清空 state.conf" "$(run_qc 'sd_state_get temp_mode')" "dyn"
chk "dyn 下 sd_pwr_cause 不误判 spoof_off" "$(run_qc 'sd_pwr_cause 0; printf "%s" "$_sd_pwr_cause"')" "ok"

echo "[12] charge 模式自动电池温区伪装与 ColorOS bcc_current 回退"
setup
sed -i 's/temp_mode=static/temp_mode=charge/' "$BASE/data/state.conf"
mkz thermal_zone0 battery 35000 0
setb temp 36000
run_qc '
    export SD_SPOOF_DIR="$SD_DATA/spoof"
    mount() { [ "$1" = "-o" ] && cp -f "$3" "$4" || cp -f "$2" "$3"; }
    umount() { return 0; }
    sd_charge_batt_spoof
    printf "sp1=%s real1=%s tgt1=%s\n" "${_sd_batt_sp_on:-0}" "${_sd_batt_sp_real:-}" "$(tr -d " \r\n" <"'"$ROOT"'/zones/thermal_zone0/temp")"
' >"$BASE/cb.out"
grep -q 'sp1=1 real1=36 tgt1=30000' "$BASE/cb.out" && ok "charge 模式真实 36℃ 自动伪装电池温区 30℃" || bad "charge 自动伪装错: $(cat "$BASE/cb.out")"
setb temp 43000
run_qc '
    export SD_SPOOF_DIR="$SD_DATA/spoof"
    mount() { return 0; }
    umount() { return 0; }
    _sd_batt_sp_on=1; _sd_charge_batt_sp=1
    sd_charge_batt_spoof
    printf "sp2=%s hot=%s\n" "${_sd_batt_sp_on:-0}" "${_sd_charge_batt_hot:-0}"
' >"$BASE/cb2.out"
grep -q 'sp2=0 hot=1' "$BASE/cb2.out" && ok "电池 >=42℃ 自动撤销伪装保护安全" || bad "42℃ 安全撤回错: $(cat "$BASE/cb2.out")"

printf '4000\n' >"$ROOT/oplus/battery/bcc_current"
chk "bcc_current 识别为 FCC 候选" \
    "$(run_qc '_sd_curr_nodes=""; sd_scr_fcc_node && printf "%s" "${_sd_sf##*/}"')" \
    "bcc_current"

# ---------------------------------------------------------------- 熔断残留
_stale=""
for _f in sd_sentinel_guard sd_guard_read_v sd_batt_guard_v sd_batt_best_v \
          sd_sentinel_best_v SD_BATT_HARD SD_UNLOCK_HARD; do
    grep -q "$_f" "$MOD/lib/qc.sh" 2>/dev/null && _stale="$_stale $_f"
done
chk "熔断读数链与硬上限常量已删净" "$_stale" ""
if grep -q 'battery_limit' "$MOD/lib/qc.sh" 2>/dev/null; then
    bad "battery_limit 仍在（应已删除）"
else
    ok "battery_limit 配置项已删除"
fi

echo "[13] module.prop NUL 检测防误杀与损坏保护"
setup
mkdir -p "$BASE/mod"
cat >"$BASE/mod/module.prop" <<'EOF'
id=quickcharge
name=Quick Charge
version=3.1.25-c
versionCode=3012500
channel=c
author=Xiaohao
description=QC·欧加真温控与充电改写
EOF
out=$(run_qc 'MODDIR="'"$BASE/mod"'"; sd_prop_has_nul "$MODDIR/module.prop" && echo nul || echo clean; sd_prop_fix "$MODDIR/module.prop"')
chk "含大量字符 0 的 UTF-8 module.prop 不误判为 NUL" "$out" "clean"
[ ! -e "$BASE/mod/module.prop.utf16.bak" ] && ok "健康 UTF-8 不生成 .utf16.bak" || bad "误生成 .utf16.bak"
chk "sd_prop_fix 后保留完整 name" "$(run_qc 'sd_prop_get name "'"$BASE/mod/module.prop"'"')" "Quick Charge"

# 真 UTF-16LE（带大量 0x00）应转回并校验键齐全；不可解码含 NUL 文件不得覆盖原件
if command -v iconv >/dev/null 2>&1; then
    iconv -f UTF-8 -t UTF-16LE "$BASE/mod/module.prop" >"$BASE/mod/prop.u16"
    mv -f "$BASE/mod/prop.u16" "$BASE/mod/module.prop"
    chk "真 UTF-16LE 被检出含 NUL" \
        "$(run_qc 'sd_prop_has_nul "'"$BASE/mod/module.prop"'" && echo nul || echo clean')" "nul"
    run_qc 'MODDIR="'"$BASE/mod"'"; sd_prop_fix "$MODDIR/module.prop"'
    [ -f "$BASE/mod/module.prop.utf16.bak" ] && ok "真 UTF-16LE 转换前保留 .utf16.bak" || bad "缺少 .utf16.bak"
    chk "真 UTF-16LE 恢复后读出 version=3.1.25-c" \
        "$(run_qc 'sd_prop_get version "'"$BASE/mod/module.prop"'"')" "3.1.25-c"
fi

printf 'abc\000def\n' >"$BASE/mod/bad.prop"
run_qc 'MODDIR="'"$BASE/mod"'"; sd_prop_fix "'"$BASE/mod/bad.prop"'"'
[ ! -e "$BASE/mod/bad.prop.utf16.bak" ] && grep -q 'abc' "$BASE/mod/bad.prop" 2>/dev/null \
    && ok "缺 id/name/version 的含 NUL 文件拒绝改写" || bad "无效含 NUL 文件被误覆盖"

# sd_sync_desc 保留全部头字段，且对缺 id/name 文件拒绝写回
cat >"$BASE/mod/module.prop" <<'EOF'
id=quickcharge
name=Quick Charge
version=3.1.25-c
versionCode=3012500
author=Xiaohao
description=old
EOF
run_qc 'MODDIR="'"$BASE/mod"'"; sd_sync_desc'
grep -q '^id=quickcharge$' "$BASE/mod/module.prop" \
    && grep -q '^name=Quick Charge$' "$BASE/mod/module.prop" \
    && grep -q '^version=3\.1\.25-c$' "$BASE/mod/module.prop" \
    && grep -q '^author=Xiaohao$' "$BASE/mod/module.prop" \
    && ! grep -q '^description=old$' "$BASE/mod/module.prop" \
    && grep -q '^description=.' "$BASE/mod/module.prop" \
    && ok "sd_sync_desc 更新 description 同时保留全部元信息" || bad "sd_sync_desc 破坏了 module.prop: $(cat "$BASE/mod/module.prop")"

printf 'description=only\n' >"$BASE/mod/broken.prop"
mv -f "$BASE/mod/broken.prop" "$BASE/mod/module.prop"
run_qc 'MODDIR="'"$BASE/mod"'"; sd_sync_desc'
chk "缺 id/name 时 sd_sync_desc 拒绝重写" "$(tr -d '\r\n' <"$BASE/mod/module.prop")" "description=only"

echo "[14] noncore 排除热源 + spoof 清单撤销 + hot_cutoff 不重挂"
setup
chk "noncore 排除 pa 热源" "$(run_qc 'sd_zone_in_scope rf_pa noncore && echo yes || echo no')" "no"
chk "noncore 排除 wifi 热源" "$(run_qc 'sd_zone_in_scope wifi_therm noncore && echo yes || echo no')" "no"
mkz thermal_zone0 battery 34000 0
mkz thermal_zone1 bms 35000 0
out=$(run_qc '
    export SD_SPOOF_DIR="$SD_DATA/spoof"
    mount() { [ "$1" = "-o" ] && cp -f "$3" "$4" || cp -f "$2" "$3"; }
    umount() { [ "$1" = "-l" ] && shift; printf "%s\n" "$1" >>"$SD_DATA/umounts.log"; return 0; }
    sd_spoof_apply core 45 >/dev/null
    : >"$SD_DATA/umounts.log"
    has_list=$(test -s "$SD_RUN/spoof.core.list" && echo yes || echo no)
    sd_spoof_clear_scope core
    left_list=$(test -e "$SD_RUN/spoof.core.list" && echo yes || echo no)
    u_cnt=$(grep -c "thermal_zone1/temp" "$SD_DATA/umounts.log" 2>/dev/null || echo 0)
    printf "%s:%s:%s" "$has_list" "$left_list" "$u_cnt"
')
chk "core fallback 清单落盘并精确撤销一次" "$out" "yes:no:1"

setup
mkz thermal_zone0 cpu-0 40000 0
setb temp 46000
printf 'temp_mode=static\nshell_temp=30\ncore_temp=45\nhot_cutoff=45\nlog_level=2\n' >"$BASE/data/state.conf"
out=$(run_qc '
    export SD_SPOOF_DIR="$SD_DATA/spoof"
    mount() { [ "$1" = "-o" ] && cp -f "$3" "$4" || cp -f "$2" "$3"; }
    umount() { return 0; }
    sd_spoof_apply core 45 >/dev/null
    sd_hot_cutoff_chk
    test -e "$SD_RUN/spoof.core.list" && echo remounted || echo cleared
')
chk "hot_cutoff 撤销 core 后不重挂" "$out" "cleared"

echo "[15] sd_transform 不可读返回 2 + 负缓存 300s TTL + 亮屏回写上限恢复"
setup
chk "sd_transform 不可读源返回 2" "$(run_qc 'sd_transform "'"$BASE/missing.xml"'" "'"$BASE/out.xml"'"; printf "%s" "$?"')" "2"
setup; rm -f "$ROOT/oplus/battery/cool_down"
out=$(run_qc '
    SD_UPTIME=1000
    sd_cool_node && r1=hit || r1=miss
    printf "0\n" >"$SD_OPLUS_CHG/cool_down"
    SD_UPTIME=1100
    sd_cool_node && r2=hit || r2=miss
    SD_UPTIME=1350
    sd_cool_node && r3=hit || r3=miss
    printf "%s:%s:%s" "$r1" "$r2" "$r3"
')
chk "sd_cool_node 负缓存 300s TTL 重探" "$out" "miss:miss:hit"

setup; mkdir -p "$BASE/data/run" "$ROOT/oplus_chg/battery"
SC=$ROOT/oplus_chg/battery/step_charging_current
printf '1000\n' >"$SC"
chk "step_charging_current 识别为 mA" "$(run_qc '_sd_curr_unit "'"$SC"'" 0; printf "%s" "$_sd_unit"')" "ma"
setup; mkdir -p "$BASE/data/run" "$ROOT/ps/battery"
printf '2000\n' >"$BASE/data/run/fcc.norm"
printf '50\n' >"$ROOT/ps/battery/constant_charge_current_max"
out=$(run_qc '
    SD_CURR_NODES="'"$ROOT/ps/battery/constant_charge_current_max"'"
    _sd_screen_on=1
    _r_cnt=0
    sd_read1() {
        case "$1" in
            *constant_charge_current_max)
                _r_cnt=$((_r_cnt + 1))
                if [ "$_r_cnt" -ge 3 ]; then _sd_rv=9000000; else _sd_rv=50; fi
                return 0 ;;
        esac
        return 1
    }
    sd_scr_apply
    rc=$?
    printf "%s:%s:%s" "$rc" "$(tr -d " \r\n" <"'"$ROOT/ps/battery/constant_charge_current_max"'")" "$(grep -c constant_charge_current_max "$SD_SCR_BAD" 2>/dev/null || echo 0)"
')
chk "sd_scr_apply 回读越界(>3*tgt) 恢复原值并标坏" "$out" "1:50:1"

echo "[16] ColorOS usb 回退 + 14000uA 涓流不放大 + 掉功率/降档监听 + sd_hz_readpair"
setup
mkdir -p "$ROOT/ps/usb" "$ROOT/oplus/usb"
printf '0\n' >"$ROOT/ps/usb/voltage_now"
printf '9000000\n' >"$ROOT/oplus/usb/voltage_now"
printf '500000\n' >"$ROOT/oplus/usb/current_now"
chk "sd_usb_present 跳过 ps 假 0 命中 oplus_usb" \
    "$(run_qc 'SD_OPLUS_USB="'"$ROOT/oplus/usb"'"; sd_usb_present && echo yes || echo no')" "yes"

setup
mkdir -p "$ROOT/oplus/usb"
printf '14000\n' >"$ROOT/oplus/usb/current_now"
chk "14000uA 涓流在 raw_imax=2000000 下不被放大为 14A" \
    "$(run_qc 'SD_OPLUS_USB="'"$ROOT/oplus/usb"'"; sd_chg_input_v 1 1 2000000 && printf "%s" "$_sd_rv"')" "14000"

setup
mkdir -p "$ROOT/oplus/usb"
printf '9000000\n' >"$ROOT/oplus/usb/voltage_now"
printf '2000000\n' >"$ROOT/oplus/usb/current_max"
printf '4000000\n' >"$ROOT/ps/battery/voltage_now"
printf -- '-6000000\n' >"$ROOT/ps/battery/current_now"
out=$(run_qc '
    SD_OPLUS_USB="'"$ROOT/oplus/usb"'"
    sd_pwr_drop_watch
    printf "5000000\n" >"$SD_OPLUS_USB/voltage_now"
    printf -- "-500000\n" >"$SD_PS/battery/current_now"
    sd_pwr_drop_watch
    printf -- "-5000000\n" >"$SD_PS/battery/current_now"
    sd_pwr_drop_watch
    printf "%s:%s:%s" \
        "$(grep -c "输入降档" "$SD_LOG" 2>/dev/null || echo 0)" \
        "$(grep -c "掉功率" "$SD_LOG" 2>/dev/null || echo 0)" \
        "$(grep -c "功率恢复" "$SD_LOG" 2>/dev/null || echo 0)"
')
chk "掉功率/输入降档/功率恢复各记 1 条" "$out" "1:1:1"

out=$(run_qc '
    settings() { printf "peak_refresh_rate=120.0\r\nmin_refresh_rate=60.0\r\n"; }
    sd_hz_readpair
    printf "%s:%s" "$_hz_peak" "$_hz_min"
')
chk "sd_hz_readpair 剥离 CR 正确读出峰值/最小刷新率" "$out" "120.0:60.0"

out=$(run_qc '
    hz=keep; n=keep
    sd_desc_text >/dev/null
    printf "%s:%s" "$hz" "$n"
')
chk "sd_desc_text 不泄漏全局 hz/n" "$out" "keep:keep"

setup
mkdir -p "$ROOT/oplus/usb" "$ROOT/ps/usb"
printf '9000000\n' >"$ROOT/oplus/usb/voltage_now"
printf '2000\n' >"$ROOT/oplus/usb/current_max"
printf '500000\n' >"$ROOT/ps/usb/current_max"
out=$(run_qc 'SD_OPLUS_USB="'"$ROOT/oplus/usb"'"; sd_check | grep -E "输入" | tr -s " "')
echo "$out" | grep -q '9.00V' && echo "$out" | grep -q '上限 2.00A' \
    && ok "sd_check 优先读 oplus_usb/current_max 并归一 mA" || bad "sd_check 输入三件套错: $out"

echo "[17] v3.1.27 回归：emul_ok / real_temp / cur.unit 防误放大 / scr_read_ma / 相对掉功率 / customize 无弹窗"
setup
out=$(run_qc '
    sd_shell_apply() { _sd_sh_ok=0; return 0; }
    sd_shell_emul 25
    a=$_sd_emul_ok
    sd_shell_apply() { _sd_sh_ok=1; return 0; }
    sd_shell_emul 25
    b=$_sd_emul_ok
    printf "%s:%s" "$a" "$b"
')
chk "sd_shell_emul 仅在 _sd_sh_ok=1 时置 _sd_emul_ok=1" "$out" "0:1"

setup
mkz thermal_zone3 xo-therm 37000
out=$(run_qc '
    mkdir -p "$SD_RUN"
    printf "25000\n" >"$SD_RUN/thermal_zone3.temp"
    printf "37\n" >"$SD_RUN/thermal_zone3.real"
    printf "25000\n" >"'"$ROOT"'/zones/thermal_zone3/temp"
    sd_zone_real_v "'"$ROOT"'/zones/thermal_zone3"
    r=$_sd_rv
    sd_spoof_unlink "'"$ROOT"'/zones/thermal_zone3"
    [ ! -e "$SD_RUN/thermal_zone3.real" ] && u=gone || u=kept
    printf "%s:%s" "$r" "$u"
')
chk "sd_zone_real_v 命中挂前真实温度 37 且 sd_spoof_unlink 清理 .real" "$out" "37:gone"

setup
printf 'Discharging\n' >"$ROOT/ps/battery/status"
printf '8000\n' >"$ROOT/ps/battery/current_now"
chk "Discharging 8000uA 不误放大为 8000mA" \
    "$(run_qc 'sd_chg_current_v && printf "%s" "$_sd_rv"')" "8000"

printf 'Charging\n' >"$ROOT/ps/battery/status"
printf -- '-6000000\n' >"$ROOT/ps/battery/current_now"
run_qc 'sd_chg_current_v >/dev/null'
chk "大电流样本锁定 cur.unit=ua" "$(tr -d ' \r\n' <"$BASE/data/cur.unit" 2>/dev/null)" "ua"

printf '8000\n' >"$ROOT/ps/battery/current_now"
chk "锁定 cur.unit=ua 后 Charging 8000uA 仍保持 8000" \
    "$(run_qc 'sd_chg_current_v && printf "%s" "$_sd_rv"')" "8000"

printf '50000\n' >"$ROOT/ps/battery/constant_charge_current_max"
printf '3000\n' >"$ROOT/oplus/battery/bcc_current"
chk "sd_scr_read_ma uA 节点 50000->50mA 且 bcc_current 白名单 3000->3000mA" \
    "$(run_qc '
        sd_scr_read_ma "'"$ROOT"'/ps/battery/constant_charge_current_max"; x=$_sd_rv
        sd_scr_read_ma "'"$ROOT"'/oplus/battery/bcc_current"; y=$_sd_rv
        printf "%s:%s" "$x" "$y"
    ')" "50:3000"

setup
mkdir -p "$ROOT/oplus/usb"
printf '9000000\n' >"$ROOT/oplus/usb/voltage_now"
printf '4000000\n' >"$ROOT/ps/battery/voltage_now"
printf -- '-20000000\n' >"$ROOT/ps/battery/current_now"
out=$(run_qc '
    SD_OPLUS_USB="'"$ROOT/oplus/usb"'"
    sd_pwr_drop_watch
    printf "5000000\n" >"$SD_OPLUS_USB/voltage_now"
    printf -- "-2500000\n" >"$SD_PS/battery/current_now"
    sd_pwr_drop_watch
    cat "$SD_LOG" 2>/dev/null
')
echo "$out" | grep -q '掉功率 80W→10W' && ok "相对折半掉功率 80W→10W（≥4W）触发" || bad "相对掉功率未触发: $out"
echo "$out" | grep -q 'vote=.*fcc=.*lease=' && ok "掉功率/降档日志含 vote/fcc/lease 详情" || bad "掉功率日志缺详情: $out"

grep -q '疑似冲突' "$MOD/customize.sh" && bad "customize.sh 仍含冲突模块扫描告警" || ok "customize.sh 已移除冲突模块误报扫描"
grep -qE 'SD_QQ_URL|am start' "$MOD/customize.sh" && bad "customize.sh 误合入 QQ 群弹窗" || ok "customize.sh 无 QQ 群跳浏览器弹窗"

echo "[18] v3.1.28 回归：慢开机不退出 / _sd_temp_fail / uninstall -a / WebUI 6项 / ovp CLI"
grep -q '继续启动（守护内会再等一轮）' "$MOD/service.sh" && ok "service.sh 慢开机超时继续启动" || bad "service.sh 仍含 boot 超时退出"
grep -q 'boot_completed 未在 60s 内就绪，退出' "$MOD/service.sh" && bad "service.sh 残留超时退出" || ok "service.sh 无超时退出残留"
grep -q '_sd_temp_fail=\$((_sd_temp_fail + 1))' "$MOD/service.sh" && ok "service.sh _sd_temp_fail 正确递增" || bad "service.sh 缺 _sd_temp_fail 递增"
grep -qE 'grep -qaE .*service\\\.sh\|qcmon' "$MOD/uninstall.sh" && ok "uninstall.sh 使用 grep -qaE 读 cmdline" || bad "uninstall.sh cmdline 未用 -a"
grep -q 'ovp.hold' "$MOD/uninstall.sh" && ok "uninstall.sh 清理 ovp.hold" || bad "uninstall.sh 未清 ovp.hold"
for _pat in 'max="100"' 'lastBatt' 'textContent = summary' 'hzCustom' '3000' '读数失败'; do
    grep -q "$_pat" "$MOD/webroot/index.html" && ok "index.html 含 $_pat" || bad "index.html 缺 $_pat"
done

setup
SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$MOD \
    sh "$MOD/action.sh" ovp 4500 >/dev/null 2>&1
chk "action.sh ovp 4500 写入 state.conf" \
    "$(grep '^ovp_mv=' "$BASE/data/state.conf" | cut -d= -f2)" "4500"
chk "action.sh status 显示电压红线 4500mV" \
    "$(SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
       SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$MOD \
       sh "$MOD/action.sh" status 2>/dev/null | grep -c '电压红线  4500mV')" "1"

echo "[19] v3.1.29 回归：tech 14/15/16 / mountinfo 去/data前缀 / now<last 跨开机 / normal_current_now 沉底 / 3s 充电防抖 / unlock 充电闸+回读+20s观测 / odd 归因 / cgroup 脱离"
setup
mkdir -p "$ROOT/ps/usb" "$ROOT/oplus/usb"
printf '1\n' >"$ROOT/ps/usb/online"
printf '14\n' >"$ROOT/oplus/battery/charge_technology"
chk "tech=14 判为 vooc（SVOOC）" "$(run_qc 'SD_OPLUS_USB="'"$ROOT/oplus/usb"'"; sd_proto_resolve; printf "%s" "$_sd_proto"')" "vooc"
printf '15\n' >"$ROOT/oplus/battery/charge_technology"
chk "tech=15 判为 ufcs" "$(run_qc 'SD_OPLUS_USB="'"$ROOT/oplus/usb"'"; sd_proto_resolve; printf "%s" "$_sd_proto"')" "ufcs"
printf '16\n' >"$ROOT/oplus/battery/charge_technology"
chk "tech=16 判为 pd" "$(run_qc 'SD_OPLUS_USB="'"$ROOT/oplus/usb"'"; sd_proto_resolve; printf "%s" "$_sd_proto"')" "pd"

# mountinfo /data 剥离前缀与按来源过滤卸载
setup
mkdir -p "$BASE/ovr/vendor/etc" "$BASE/fake_sys/vendor/etc"
printf 'a\n' >"$BASE/ovr/vendor/etc/a.xml"
printf 'b\n' >"$BASE/ovr/vendor/etc/b.xml"
cat >"$BASE/mi" <<'EOF'
38 35 253:5 /adb/modules/quickcharge/files/vendor/etc/a.xml /vendor/etc/a.xml rw,relatime - ext4 /dev/block/dm-6 rw
39 35 253:5 /adb/modules/other/files/vendor/etc/b.xml /vendor/etc/b.xml rw,relatime - ext4 /dev/block/dm-6 rw
EOF
out=$(run_qc '
    MODDIR=/data/adb/modules/quickcharge
    SD_OVERRIDES=/data/adb/modules/quickcharge/files
    SD_BACKUP=/data/adb/qc_bak
    SD_MOUNTINFO="'"$BASE/mi"'"
    _sd_mnt_ours_list | tr "\n" " "
')
chk "_sd_mnt_ours_list 识别 /adb/... 内核前缀且仅含本模块" "$out" "/vendor/etc/a.xml "
out=$(run_qc '
    mkdir -p "'"$BASE"'/data/files"
    MODDIR=/data/adb/modules/quickcharge
    SD_OVERRIDES=/data/adb/modules/quickcharge/files
    SD_MOUNTINFO="'"$BASE/mi"'"
    # 用本机存在的目录绕过 [ -d "$SD_OVERRIDES" ] 仅测试前缀匹配逻辑
    awk_ok=0
    cat >"'"$BASE"'/mi_local" <<MIEOF
38 35 253:5 /adb/modules/quickcharge/files/vendor/etc/a.xml /vendor/etc/a.xml rw - ext4 /dev/dm-6 rw
MIEOF
    _sd_root_pfx | grep -qxF "/adb/modules/quickcharge/files/" && awk_ok=1
    printf "%s" "$awk_ok"
')
chk "_sd_root_pfx 生成去 /data 前缀路径" "$out" "1"

# sd_umount_overrides 先算 ours 再卸，不误卸其它模块挂载
setup
mkdir -p "$BASE/mroot/files/tmp" "$BASE/mroot/other"
printf 'a\n' >"$BASE/mroot/files/tmp/qc_a.xml"
printf 'b\n' >"$BASE/mroot/files/tmp/qc_b.xml"
printf 'a\n' >"$BASE/target_a.xml"
printf 'b\n' >"$BASE/target_b.xml"
printf '%s\n%s\n' "$BASE/target_a.xml" "$BASE/target_b.xml" >"$BASE/data/mounts.list"
cat >"$BASE/mi_um" <<EOF
38 35 253:5 $BASE/mroot/files/tmp/qc_a.xml $BASE/target_a.xml rw - ext4 /dev/dm-6 rw
39 35 253:5 /data/adb/modules/other/qc_b.xml $BASE/target_b.xml rw - ext4 /dev/dm-6 rw
EOF
cat >"$BASE/pm_um" <<EOF
/dev/dm-6 $BASE/target_a.xml ext4 ro 0 0
/dev/dm-6 $BASE/target_b.xml ext4 ro 0 0
EOF
out=$(run_qc '
    MODDIR="'"$BASE/mroot"'"
    SD_OVERRIDES="'"$BASE/mroot/files"'"
    SD_BACKUP="'"$BASE/mroot/bak"'"
    SD_MOUNTINFO="'"$BASE/mi_um"'"
    SD_PROC_MOUNTS="'"$BASE/pm_um"'"
    umount() { [ "$1" = "-l" ] && shift; printf "%s\n" "$1" >>"'"$BASE/um.log"'"; return 0; }
    sd_umount_overrides
    sort -u "'"$BASE/um.log"'" 2>/dev/null | tr "\n" " "
')
chk "sd_umount_overrides 仅卸载本模块挂载不碰其它模块" "$out" "$BASE/target_a.xml "

# now < last 跨开机守卫（ovr.try / mw.state / nm.lock）
setup; mkdir -p "$BASE/data/run"
printf '10000\n' >"$BASE/data/run/ovr.try"
chk "ovr.try 跨开机 now<last 放行" "$(run_qc 'SD_MW_UP=100 sd_ovr_rebuild_guard; printf "%s" "$?"')" "0"
chk "ovr.try 同次开机 20s 内拦截" "$(run_qc 'SD_MW_UP=110 sd_ovr_rebuild_guard; printf "%s" "$?"')" "1"

setup; mkdir -p "$BASE/data/run"
printf '10000 3\n' >"$BASE/data/run/mw.state"
: >"$BASE/data/built.id"
out=$(run_qc '
    SD_MW_UP=100 SD_ADB="'"$BASE/adb"'" SD_PROC_MOUNTS="'"$BASE/none"'" SD_MOUNTINFO="'"$BASE/none"'"
    sd_mount_overrides() { :; }
    sd_mount_watch
    cat "$SD_RUN/mw.state" 2>/dev/null | tr -d "\r\n"
')
chk "mw.state 跨开机 now<last 清零重试计数并重新计时" "$out" "100 1"

setup; mkdir -p "$BASE/data/run/nm.lock" "$BASE/adb/modules/meta-nomount" "$BASE/nmmod/system/tmp"
printf '10000\n' >"$BASE/data/run/nm.lock/at"
printf 'tmp/x.xml\n' >"$BASE/data/nm.list"
printf 'x\n' >"$BASE/nmmod/system/tmp/x.xml"
cat >"$BASE/adb/modules/meta-nomount/nm" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$BASE/adb/modules/meta-nomount/nm"
out=$(run_qc '
    SD_UPTIME=100 SD_ADB="'"$BASE/adb"'" SD_NM_ROOT="'"$BASE/nmmod/system"'"
    sd_nm_reload
    printf "%s:%s" "$?" "$_sd_nm_why"
')
case "$out" in
    *"另一处正在注入"*) bad "nm.lock 跨开机 now<last 仍误拦: $out" ;;
    *) ok "nm.lock 跨开机 now<last 自动破锁不再误拦" ;;
esac

# normal_current_now 沉底（低于 charge_control_limit）
setup
printf '2000\n' >"$ROOT/ps/battery/normal_current_now"
printf '2000\n' >"$ROOT/ps/battery/charge_control_limit"
chk "normal_current_now 优先级低于 charge_control_limit" \
    "$(run_qc 'SD_CURR_NODES="'"$ROOT/ps/battery/normal_current_now $ROOT/ps/battery/charge_control_limit"'"; _sd_curr_nodes=""; sd_scr_fcc_node && printf "%s" "${_sd_sf##*/}"')" \
    "charge_control_limit"

# 守护模式下 3s 持续 Charging 防抖 + 单次调用保持兼容
setup
chk "单次调用保持 Charging 小读数按 mA 认" \
    "$(run_qc 'sd_i_norm "$SD_PS/battery/current_now" 8000; printf "%s" "$_sd_rv"')" "8000000"
out=$(run_qc '
    _sd_in_daemon=1
    SD_UPTIME=10; sd_i_norm "$SD_PS/battery/current_now" 8000; a=$_sd_rv
    SD_UPTIME=11; sd_i_norm "$SD_PS/battery/current_now" 8000; b=$_sd_rv
    SD_UPTIME=14; sd_i_norm "$SD_PS/battery/current_now" 8000; c=$_sd_rv
    printf "%s:%s:%s" "$a" "$b" "$c"
')
chk "守护模式插电 0s/1s 保持 uA、4s 后锁 mA" "$out" "8000:8000:8000000"

# sd_unlock_tick 充电闸 + 回读校验 + 20s 功率观测
setup
printf 'chg_unlock=1\n' >>"$BASE/data/state.conf"
printf '5\n' >"$ROOT/ps/battery/thermal_charging"
printf 'Discharging\n' >"$ROOT/ps/battery/status"
run_qc 'sd_unlock_tick'
chk "sd_unlock_tick 未充电不写 0" "$(tr -d ' \r\n' <"$ROOT/ps/battery/thermal_charging")" "5"

printf 'Charging\n' >"$ROOT/ps/battery/status"
printf '4000000\n' >"$ROOT/ps/battery/voltage_now"
printf -- '-2500000\n' >"$ROOT/ps/battery/current_now"
out=$(run_qc '
    SD_UPTIME=100; sd_unlock_tick
    v1=$(tr -d " \r\n" <"$SD_PS/battery/thermal_charging")
    SD_UPTIME=120; sd_unlock_tick
    w=$(grep -c "写 0 后功率没变化" "$SD_LOG" 2>/dev/null || echo 0)
    printf "%s:%s" "$v1" "$w"
')
chk "sd_unlock_tick 充电写 0 + 20s 功率无变化记 W" "$out" "0:1"

setup
printf 'chg_unlock=1\n' >>"$BASE/data/state.conf"
printf '5\n' >"$ROOT/ps/battery/thermal_charging"
out=$(run_qc '
    sd_read1() {
        case "$1" in
            *thermal_charging) _sd_rv=5; return 0 ;;
        esac
        _sd_rv=""
        IFS= read -r _sd_rv <"$1" 2>/dev/null || return 1
        _sd_rv=${_sd_rv%"$SD_CR"}
        return 0
    }
    SD_UPTIME=100; sd_unlock_tick
    grep -c "写不进 0" "$SD_LOG" 2>/dev/null || echo 0
')
chk "sd_unlock_tick 只读吞写回读校验告警" "$out" "1"

# odd 归因（壳温压住 + |ibat|>2.5A）且 cool_down 只读
setup; mkdir -p "$BASE/data/run"
printf 'ok=1 why=ok fmt=none up=10 max=30\n' >"$BASE/data/run/shell.state"
printf -- '-4000000\n' >"$ROOT/ps/battery/current_now"
setcool 10
chk "cool=10 且 ok=1 且 |ibat|=4A -> odd" "$(run_qc 'sd_pwr_cause 10; printf "%s" "$_sd_pwr_cause"')" "odd"
run_cool 1
chk "odd 态 cool_down 仍严格只读（保持 10）" "$(cool)" "10"
grep -q '电池电流仍 ≥2.5A，按设计不介入' "$BASE/data/log.txt" 2>/dev/null \
    && ok "odd 态日志记录语义提示" || bad "odd 态缺日志提示"

# sd_xf_hightemp 记录翻转属性名 + sd_dump_env 走 sd_zone_real_v
setup
printf '<cfg enable="true" boost="true"/>\n' >"$BASE/in.xml"
run_qc 'sd_xf_hightemp "'"$BASE/in.xml"'" "'"$BASE/out.xml"'"'
grep -q '高温保护翻转:' "$BASE/data/log.txt" 2>/dev/null && grep -q 'enable="false"' "$BASE/out.xml" \
    && ok "sd_xf_hightemp 翻转并记录属性名" || bad "sd_xf_hightemp 异常"
grep -q 'sd_zone_real_v "\$sentinel"' "$MOD/lib/qc.sh" \
    && ok "sd_dump_env 使用 sd_zone_real_v" || bad "sd_dump_env 未用 sd_zone_real_v"

# cgroup 脱离 / oom_score_adj / setsid 绝对路径 / action.sh ufcs t 拒绝 0
grep -q 'oom_score_adj' "$MOD/service.sh" && grep -q 'cgroup.procs' "$MOD/service.sh" \
    && ok "service.sh 含 oom_score_adj 与 cgroup 脱离" || bad "service.sh 缺 cgroup 脱离"
grep -q '/system/bin/setsid' "$MOD/lib/qc.sh" \
    && ok "lib/qc.sh 按绝对路径查找 setsid" || bad "lib/qc.sh 缺 setsid 绝对路径查找"
setup
rc_uf0=0
SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$MOD \
    sh "$MOD/action.sh" ufcs t 0 >/dev/null 2>&1 || rc_uf0=$?
chk "action.sh ufcs t 0 拒绝执行" "$([ "$rc_uf0" -ne 0 ] && echo rejected || echo accepted)" "rejected"

echo "[20] v3.1.30/v3.1.31 回归：sd_xf_fps 统一写 144 / sd_dump_env 统计去 /data 前缀 / cool_tick 实时电池温度"
setup
cat >"$BASE/fps_120.xml" <<'EOF'
<Thermal>
  <Item fps="120"/>
  <Item fps="90.5"/>
  <Item fps="60"/>
</Thermal>
EOF
run_qc 'sd_xf_fps "'"$BASE/fps_120.xml"'" "'"$BASE/fps_120.out"'"'
chk "sd_xf_fps 120/90.5/60 统一写 144" "$(grep -c 'fps="144"' "$BASE/fps_120.out" 2>/dev/null || true)" "3"
chk "sd_xf_fps 不再留 120" "$(grep -c 'fps="120"' "$BASE/fps_120.out" 2>/dev/null || true)" "0"
chk "sd_xf_fps 替换小数 90.5" "$(grep -c 'fps="90.5"' "$BASE/fps_120.out" 2>/dev/null || true)" "0"

cat >"$BASE/fps_165.xml" <<'EOF'
<Thermal>
  <Item fps="165"/>
  <Item fps="120"/>
  <Item fps="60"/>
</Thermal>
EOF
run_qc 'sd_xf_fps "'"$BASE/fps_165.xml"'" "'"$BASE/fps_165.out"'"'
chk "sd_xf_fps 165Hz 表同样统一写 144" "$(grep -c 'fps="144"' "$BASE/fps_165.out" 2>/dev/null || true)" "3"

cat >"$BASE/fps_none.xml" <<'EOF'
<Thermal><Item level="1"/></Thermal>
EOF
rc_nf=0
run_qc 'sd_xf_fps "'"$BASE/fps_none.xml"'" "'"$BASE/fps_none.out"'"' || rc_nf=$?
chk "sd_xf_fps 无 fps 属性返回 0 并原样复制" "$rc_nf:$(cat "$BASE/fps_none.out" 2>/dev/null)" "0:<Thermal><Item level=\"1\"/></Thermal>"

setup; mkdir -p "$BASE/data/run"
printf 'ok=1 why=ok fmt=none up=10 max=30\n' >"$BASE/data/run/shell.state"
run_cool 1
grep -q '壳温已压住但仍被降流（多为电芯 NTC 或系统阶段策略：batt=34℃）' "$BASE/data/log.txt" 2>/dev/null \
    && ok "thermal 分支在 static 下实时读到 batt=34℃" || bad "thermal 分支未实时读取电池温度"

setup
cat >"$BASE/mi_env" <<'EOF'
6928 34 254:45 /adb/modules/quickcharge/files/odm/etc/a.xml /odm/etc/a.xml rw - f2fs /dev/block/dm-45 rw
7108 34 254:45 /adb/modules/quickcharge/files/odm/etc/b.xml /odm/etc/b.xml rw - f2fs /dev/block/dm-45 rw
9001 34 254:45 /adb/modules/other/files/x.xml /odm/etc/x.xml rw - f2fs /dev/block/dm-45 rw
EOF
out=$(run_qc '
    SD_OVERRIDES="/data/adb/modules/quickcharge/files"
    SD_MOUNTINFO="'"$BASE/mi_env"'"
    MODDIR="'"$MOD"'"
    sd_dump_env
    grep -o "mounts=[0-9]*" "$SD_LOG" 2>/dev/null | head -1
')
chk "sd_dump_env 识别去 /data 前缀正确统计 mounts=2" "$out" "mounts=2"

echo "[21] v3.1.32 回归：sd_read1 禁用 tr / post-fs-data 同次开机保日志 / sd_build_overrides 软链去重 / Full 充满标签"
chk "sd_read1 不再使用 tr -d 兜底" \
    "$(awk '/^sd_read1\(\)/,/^}/' "$MOD/lib/qc.sh" | grep -c 'tr -d' || true)" "0"

setup
printf '34000\n' >"$BASE/r_norm"
printf '35000' >"$BASE/r_no_nl"
printf '\n  36000 \r\n' >"$BASE/r_blank"
: >"$BASE/r_empty"
out_r=$(run_qc '
    sd_read1 "'"$BASE/r_norm"'" && printf "%s:" "$_sd_rv" || printf "E:"
    sd_read1 "'"$BASE/r_no_nl"'" && printf "%s:" "$_sd_rv" || printf "E:"
    sd_read1 "'"$BASE/r_blank"'" && printf "%s:" "$_sd_rv" || printf "E:"
    sd_read1 "'"$BASE/r_empty"'" && printf "OK" || printf "EMPTY"
')
chk "sd_read1 纯 shell read 兼容正常/无换行/首行空白/空文件" "$out_r" "34000:35000:36000:EMPTY"

chk "post-fs-data.sh 使用 sd_log_is_current 保护同次开机日志" \
    "$(grep -c 'sd_log_is_current' "$MOD/post-fs-data.sh" 2>/dev/null || true)" "1"
setup; mkdir -p "$BASE/data_pfs"
cat >"$BASE/data_pfs/state.conf" <<'EOF'
overrides_off=1
log_level=2
EOF
printf 'KEEP_SAME_BOOT\n' >"$BASE/data_pfs/log.txt"
run_qc 'printf "up=%s boot=%s\n" "$(qc_up)" "$(qc_boot_id)" >"'"$BASE/data_pfs/log.up"'"'
SD_DATA=$BASE/data_pfs SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_SHELL_TEMP=$ROOT/proc/shell-temp \
SD_ZONE_GLOB="$ROOT/zones/thermal_zone*" SD_MODDIR=$MOD MODDIR=$MOD \
    sh "$MOD/post-fs-data.sh" >/dev/null 2>&1 || true
grep -q 'KEEP_SAME_BOOT' "$BASE/data_pfs/log.txt" 2>/dev/null \
    && ok "post-fs-data 同次开机保留已有 log.txt" || bad "post-fs-data 同次开机误清空 log.txt"
printf 'KEEP_OLD_BOOT\n' >"$BASE/data_pfs/log.txt"
printf 'up=1 boot=00000000-0000-0000-0000-000000000000\n' >"$BASE/data_pfs/log.up"
SD_DATA=$BASE/data_pfs SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_SHELL_TEMP=$ROOT/proc/shell-temp \
SD_ZONE_GLOB="$ROOT/zones/thermal_zone*" SD_MODDIR=$MOD MODDIR=$MOD \
    sh "$MOD/post-fs-data.sh" >/dev/null 2>&1 || true
grep -q 'KEEP_OLD_BOOT' "$BASE/data_pfs/log.txt" 2>/dev/null \
    && bad "post-fs-data 跨开机未清空旧日志" || ok "post-fs-data 跨开机正常清空旧日志"

setup; mkdir -p "$BASE/v_etc/display"
printf '<Thermal><Item fps="120"/></Thermal>\n' >"$BASE/v_etc/display/thermallevel_to_fps.xml"
ln -sfn "$BASE/v_etc" "$BASE/sv_etc"
out_ov=$(run_qc '
    SD_CFG_DIRS="'"$BASE/v_etc"' '"$BASE/sv_etc"'"
    SD_OVERRIDES="'"$BASE/ovr"'"
    SD_BACKUP="'"$BASE/bak"'"
    SD_BUILT="'"$BASE/built"'"
    sd_build_overrides
    sd_ovr_file_count
')
chk "sd_build_overrides 软链目录去重只生成 1 份覆盖文件" "$out_ov" "1"

setup
printf '9000000\n' >"$ROOT/ps/usb/voltage_now" 2>/dev/null || { mkdir -p "$ROOT/ps/usb"; printf '9000000\n' >"$ROOT/ps/usb/voltage_now"; }
run_qc '
    sd_chg_snapshot 1
    printf "Full\n" >"$SD_PS/battery/status"
    sd_chg_snapshot 1
'
grep -q '充满 ' "$BASE/data/log.txt" 2>/dev/null \
    && ! grep -q '插电 .*status=Full' "$BASE/data/log.txt" 2>/dev/null \
    && ok "sd_chg_snapshot Charging->Full 记录「充满」" || bad "sd_chg_snapshot Full 标签异常"

echo "[22] v3.1.33 回归：POWER_SUPPLY_TEMP / state.conf 原子写回 / batt_stop 有界熔断+fail-closed+滞回 / sd_power_median / hz.list 负缓存 / uninstall pkill 守卫"
# 22a) uevent 同时匹配 POWER_SUPPLY_TEMP= 与 TEMP=（含 CRLF / 无换行）
setup
rm -f "$ROOT/ps/battery/temp"
printf 'POWER_SUPPLY_NAME=battery\r\nPOWER_SUPPLY_TEMP=355' >"$ROOT/ps/battery/uevent"
chk "sd_batt_temp_v 识别 uevent POWER_SUPPLY_TEMP=355 -> 35" \
    "$(run_qc 'sd_batt_temp_v && printf "%s" "$_sd_rv"')" "35"
printf 'TEMP=365' >"$ROOT/ps/battery/uevent"
chk "sd_batt_temp_v 识别 uevent TEMP=365 -> 36" \
    "$(run_qc 'sd_batt_temp_v && printf "%s" "$_sd_rv"')" "36"

# 22b) state.conf 原子写回：反斜杠原样保留、无换行末行不拼接、CRLF 剥离、重复键折叠
setup
printf 'temp_mode=static\r\ntick=10\r\ntick=12\r\nshell_temp=27' >"$BASE/data/state.conf"
out_st=$(run_qc '
    a="${_st_temp_mode}:${_st_shell_temp}"
    sd_state_set batt_stop 45 || exit 1
    sd_state_set tick 25 || exit 1
    sd_state_set hz_prev_peak '\''x\ny\\z'\'' || exit 1
    sd_state_load
    tc=$(grep -c "^tick=" "$SD_STATE" 2>/dev/null || echo 0)
    printf "%s|%s:%s:%s:%s" "$a" "$(sd_state_get shell_temp)" "$(sd_state_get batt_stop)" "$(sd_state_get hz_prev_peak)" "$tc"
')
chk "state.conf 原子写回兼容 CRLF/无换行/反斜杠/重复键折叠" "$out_st" 'static:27|27:45:x\ny\\z:1'

# 22c) batt_stop / batt_stop_chg 有界 (36-50) 拒绝 0 及越界，ufcs_t 收紧至 36-55
setup
mkdir -p "$BASE/mod"
ln -sfn "$MOD/lib" "$BASE/mod/lib"
printf 'id=quickcharge\nname=Quick Charge\nversion=3.1.33\nversionCode=3013301\nauthor=test\ndescription=test\n' >"$BASE/mod/module.prop"
rc_bs0=0; SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" batt stop 0 >/dev/null 2>&1 || rc_bs0=$?
rc_bc0=0; SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" batt stop_chg 0 >/dev/null 2>&1 || rc_bc0=$?
rc_bhi=0; SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" batt stop 51 >/dev/null 2>&1 || rc_bhi=$?
rc_uf56=0; SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" ufcs t 56 >/dev/null 2>&1 || rc_uf56=$?
chk "batt stop 0 / stop_chg 0 / stop 51 / ufcs t 56 全部拒绝" \
    "$([ "$rc_bs0" -ne 0 ] && [ "$rc_bc0" -ne 0 ] && [ "$rc_bhi" -ne 0 ] && [ "$rc_uf56" -ne 0 ] && echo all_rejected || echo failed)" \
    "all_rejected"

SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" batt stop 46 >/dev/null 2>&1
SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" batt stop_chg 41 >/dev/null 2>&1
j_out=$(SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" json 2>/dev/null)
echo "$j_out" | grep -q '"batt_stop":46,"batt_stop_chg":41' \
    && ok "action.sh batt stop/stop_chg 落盘并在 json 暴露" || bad "json 缺 batt_stop/batt_stop_chg: $j_out"

# action.sh batt <t> 在温度失读或已超 batt_stop 时拒绝开启
setup
mkdir -p "$BASE/mod"
ln -sfn "$MOD/lib" "$BASE/mod/lib"
printf 'id=quickcharge\nname=Quick Charge\nversion=3.1.33\nversionCode=3013301\nauthor=test\ndescription=test\n' >"$BASE/mod/module.prop"
rm -f "$ROOT/ps/battery/temp"
rc_unr=0; SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" batt 30 >/dev/null 2>&1 || rc_unr=$?
chk "action.sh batt 30 温度不可读拒绝挂载" "$([ "$rc_unr" -ne 0 ] && echo refused || echo allowed)" "refused"
setb temp 44000
rc_hot=0; SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod sh "$MOD/action.sh" batt 30 >/dev/null 2>&1 || rc_hot=$?
chk "action.sh batt 30 实温>=44℃ 拒绝挂载" "$([ "$rc_hot" -ne 0 ] && echo refused || echo allowed)" "refused"

# 22d) sd_charge_batt_spoof：batt_stop_chg=0 回退 40 + 3℃ 滞回 + 温度失读 fail-closed
setup
printf 'temp_mode=charge\nshell_temp=30\nbatt_stop_chg=0\nlog_level=2\n' >"$BASE/data/state.conf"
mkz thermal_zone0 battery 36000 0
setb temp 38000
out_chg=$(run_qc '
    export SD_SPOOF_DIR="$SD_DATA/spoof"
    mount() { [ "$1" = "-o" ] && cp -f "$3" "$4" || cp -f "$2" "$3"; }
    umount() { return 0; }
    sd_charge_batt_spoof; s1="${_sd_batt_sp_on}:${_sd_charge_batt_hot}"
    printf "40000\n" >"$SD_PS/battery/temp"
    sd_charge_batt_spoof; s2="${_sd_batt_sp_on}:${_sd_charge_batt_hot}"
    printf "38000\n" >"$SD_PS/battery/temp"
    sd_charge_batt_spoof; s3="${_sd_batt_sp_on}:${_sd_charge_batt_hot}"
    printf "37000\n" >"$SD_PS/battery/temp"
    sd_charge_batt_spoof; s4="${_sd_batt_sp_on}:${_sd_charge_batt_hot}"
    rm -f "$SD_PS/battery/temp"
    sd_charge_batt_spoof || true; s5="${_sd_batt_sp_on}"
    wc=$(grep -c " W \[thermal\] " "$SD_LOG" 2>/dev/null || echo 0)
    printf "%s|%s|%s|%s|%s|w=%s" "$s1" "$s2" "$s3" "$s4" "$s5" "$wc"
')
chk "sd_charge_batt_spoof 40℃ 熔断 + 38℃ 滞回 + 37℃ 恢复 + 失读 fail-closed" "$out_chg" "1:0|0:1|0:1|1:0|0|w=2"

# 22e) sd_batt_sp_guard：batt_stop=0 回退 44 + 3℃ 滞回 + 温度失读 fail-closed
setup
printf 'temp_mode=static\nshell_temp=30\nbatt_spoof=30\nbatt_stop=0\nlog_level=2\n' >"$BASE/data/state.conf"
mkz thermal_zone0 battery 36000 0
setb temp 43000
out_man=$(run_qc '
    export SD_SPOOF_DIR="$SD_DATA/spoof"
    mount() { [ "$1" = "-o" ] && cp -f "$3" "$4" || cp -f "$2" "$3"; }
    umount() { return 0; }
    sd_batt_sp_guard; s1="${_sd_batt_sp_on}:${_sd_batt_sp_hot}"
    printf "44000\n" >"$SD_PS/battery/temp"
    sd_batt_sp_guard; s2="${_sd_batt_sp_on}:${_sd_batt_sp_hot}"
    printf "42000\n" >"$SD_PS/battery/temp"
    sd_batt_sp_guard; s3="${_sd_batt_sp_on}:${_sd_batt_sp_hot}"
    printf "41000\n" >"$SD_PS/battery/temp"
    sd_batt_sp_guard; s4="${_sd_batt_sp_on}:${_sd_batt_sp_hot}"
    rm -f "$SD_PS/battery/temp"
    sd_batt_sp_guard || true; s5="${_sd_batt_sp_on}"
    wc=$(grep -c " W \[thermal\] " "$SD_LOG" 2>/dev/null || echo 0)
    printf "%s|%s|%s|%s|%s|w=%s" "$s1" "$s2" "$s3" "$s4" "$s5" "$wc"
')
chk "sd_batt_sp_guard 44℃ 熔断 + 42℃ 滞回 + 41℃ 恢复 + 失读 fail-closed" "$out_man" "1:0|0:1|0:1|1:0|0|w=2"

# 22f) sd_spoof_batt_off 解挂失败保留 _sd_batt_sp_on=1 并返回 1，成功解挂后清零
setup
mkz thermal_zone0 battery 36000 0
out_um=$(run_qc '
    export SD_SPOOF_DIR="$SD_DATA/spoof"
    mkdir -p "$SD_SPOOF_DIR"
    printf "30000\n" >"$SD_SPOOF_DIR/thermal_zone0.temp"
    ln -f "$SD_SPOOF_DIR/thermal_zone0.temp" "'"$ROOT"'/zones/thermal_zone0/temp"
    _sd_batt_sp_on=1
    umount() { return 1; }
    sd_spoof_batt_off; r1=$?; on1=$_sd_batt_sp_on
    umount() { [ "$1" = "-l" ] && shift; rm -f "$1" && printf "36000\n" >"$1"; return 0; }
    sd_spoof_batt_off; r2=$?; on2=$_sd_batt_sp_on
    printf "%s:%s|%s:%s" "$r1" "$on1" "$r2" "$on2"
')
chk "sd_spoof_batt_off 解挂失败保状态重试、解挂成功清零" "$out_um" "1:1|0:0"

# 22g) sd_power_median 纯 shell 滑窗排序 + 拒绝 --5 + sd_power_json 整数定点功率与平台缓存
setup
out_pm=$(run_qc '
    sd_power_median "--5" 1 && rbad=ok || rbad=rej
    sd_power_median 5000 1; sd_power_median 1000 1; sd_power_median 3000 1; sd_power_median 4000 1; sd_power_median 2000 1
    m5=$_sd_rv
    sd_power_median -500 0; sd_power_median -100 0; sd_power_median -300 0
    mneg=$_sd_rv
    printf "%s:%s:%s" "$rbad" "$m5" "$mneg"
')
chk "sd_power_median 拒绝 --5 且 5 点/负值中值准确" "$out_pm" "rej:3000:-300"

setup
printf 'Charging\n' >"$ROOT/ps/battery/status"
printf '4000000\n' >"$ROOT/ps/battery/voltage_now"
printf -- '-3000000\n' >"$ROOT/ps/battery/current_now"
pj=$(run_qc 'SD_UPTIME=200 sd_power_json')
echo "$pj" | grep -q '"w":12.00,"wr":12.00' && [ -s "$BASE/data/run/power.plat" ] \
    && ok "sd_power_json 整数定点输出 12.00W 并写 power.plat 缓存" || bad "sd_power_json 异常: $pj"

# 22h) _sd_hz_list 30s 负缓存 (hz.list.retry)
setup
out_hz=$(run_qc '
    sd_hz_supported() {
        local c=0
        [ -f "$SD_RUN/hz.cnt" ] && read -r c <"$SD_RUN/hz.cnt"
        printf "%s\n" "$((c + 1))" >"$SD_RUN/hz.cnt"
        return 0
    }
    SD_UPTIME=100 _sd_hz_list >/dev/null
    c1=$(cat "$SD_RUN/hz.cnt")
    SD_UPTIME=110 _sd_hz_list >/dev/null
    c2=$(cat "$SD_RUN/hz.cnt")
    SD_UPTIME=131 _sd_hz_list >/dev/null
    c3=$(cat "$SD_RUN/hz.cnt")
    printf "%s:%s:%s" "$c1" "$c2" "$c3"
')
chk "_sd_hz_list 失败写 hz.list.retry，30s 内命中负缓存、过期重探" "$out_hz" "1:1:2"

# 22i) uninstall.sh 路径限定 pkill 兜底与 MODDIR=/ 防护
setup
mkdir -p "$BASE/fakebin" "$BASE/fakemod/files" "$BASE/data/run"
cat >"$BASE/fakebin/pkill" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_PKILL_LOG"
exit 0
EOF
chmod +x "$BASE/fakebin/pkill"
FAKE_PKILL_LOG="$BASE/pkill_root.log" SD_DATA="$BASE/data" SD_MODDIR="/" SD_SPOOF_DIR="$BASE/none" \
    PATH="$BASE/fakebin:$PATH" sh "$MOD/uninstall.sh" >/dev/null 2>&1
chk "uninstall.sh MODDIR=/ 拦截 pkill 不误杀" "$(test -s "$BASE/pkill_root.log" && echo called || echo blocked)" "blocked"

mkdir -p "$BASE/data/run"
FAKE_PKILL_LOG="$BASE/pkill_mod.log" SD_DATA="$BASE/data" SD_MODDIR="$BASE/fakemod" SD_SPOOF_DIR="$BASE/none" \
    PATH="$BASE/fakebin:$PATH" sh "$MOD/uninstall.sh" >/dev/null 2>&1
grep -q -- "-TERM -f $BASE/fakemod/service.sh" "$BASE/pkill_mod.log" 2>/dev/null \
    && grep -q -- "-TERM -f $BASE/fakemod/bin/qcmon" "$BASE/pkill_mod.log" 2>/dev/null \
    && ok "uninstall.sh 按 MODDIR 路径兜底 pkill 清理守护" || bad "uninstall.sh pkill 未按路径触发: $(cat "$BASE/pkill_mod.log" 2>/dev/null)"

# 22j) 底线不变量静态检查
for _bad in 'cool_unlock' 'boost_ma' 'sd_set_update_check' 'XiaohaoQvQ/QuickCharge/releases'; do
    if grep -q "$_bad" "$MOD/lib/qc.sh" "$MOD/action.sh" "$MOD/service.sh" "$MOD/uninstall.sh" 2>/dev/null; then
        bad "脚本误合入禁区项: $_bad"
    else
        ok "脚本无禁区项: $_bad"
    fi
done
grep -q '^sd_shell_unbind()' "$MOD/lib/qc.sh" && ok "保留 sd_shell_unbind" || bad "缺失 sd_shell_unbind"
grep -q 'hot_cutoff' "$MOD/lib/qc.sh" && ok "保留 hot_cutoff" || bad "缺失 hot_cutoff"

echo "[23] v3.1.34 回归：action.sh json 新只读字段 / sd_power_json 扩展字段 / ColorOS 17 WebUI 契约"
_json_chk() {
    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$1" | python3 -c "import json,sys; d=json.loads(sys.stdin.read()); assert ($2), d" 2>/dev/null
    elif command -v node >/dev/null 2>&1; then
        printf '%s' "$1" | node -e "const fs=require('fs'); const d=JSON.parse(fs.readFileSync(0,'utf8')); if(!($3)) process.exit(1)" 2>/dev/null
    else
        printf '%s' "$1" | grep -qE "$4"
    fi
}

setup
mkdir -p "$BASE/mod" "$BASE/data/run" "$ROOT/oplus/usb"
ln -sfn "$MOD/lib" "$BASE/mod/lib"
printf 'id=quickcharge\nname=Quick Charge\nversion=3.1.34\nversionCode=3013401\nauthor=Xiaohao（dkgks修改版）\ndescription=test\n' >"$BASE/mod/module.prop"
cat >"$BASE/data/state.conf" <<'EOF'
temp_mode=charge
shell_temp=30
ovp_guard=1
ovp_mv=4550
overrides_off=1
log_level=2
EOF
: >"$BASE/data/run/ovp.hold"
printf 'ok=1 why=ok fmt=idx up=10 max=30\n' >"$BASE/data/run/shell.state"
printf '5\n' >"$ROOT/oplus/battery/cool_down"
printf '1\n' >"$ROOT/oplus/usb/online"
printf '9000000\n' >"$ROOT/oplus/usb/voltage_now"
printf '15\n' >"$ROOT/oplus/battery/charge_technology"
printf '4000000\n' >"$ROOT/ps/battery/voltage_now"
printf -- '-3000000\n' >"$ROOT/ps/battery/current_now"

j34=$(SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_OPLUS_USB=$ROOT/oplus/usb SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod \
    sh "$MOD/action.sh" json 2>/dev/null)
if _json_chk "$j34" \
    'd["ovp"]==1 and d["ovp_mv"]==4550 and d["ovp_hold"]==1 and d["cool_down"]==5 and d["proto"]=="ufcs" and d["proto_why"]=="tech=15" and d["overrides_off"]==1 and d["shell_ok"]==1 and d["shell_max"]==30' \
    'd.ovp===1 && d.ovp_mv===4550 && d.ovp_hold===1 && d.cool_down===5 && d.proto==="ufcs" && d.proto_why==="tech=15" && d.overrides_off===1 && d.shell_ok===1 && d.shell_max===30' \
    '"ovp":1,"ovp_mv":4550,"ovp_hold":1,"cool_down":5,"overrides_off":1,"shell_max":30,"shell_ok":1'; then
    ok "action.sh json 输出合法 JSON 且含 ovp/ovp_mv/ovp_hold/cool_down/proto_why/overrides_off/shell_max/shell_ok"
else
    bad "action.sh json 新字段校验失败: $j34"
fi

p34=$(SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_OPLUS_USB=$ROOT/oplus/usb SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod \
    sh "$MOD/action.sh" power 2>/dev/null)
if _json_chk "$p34" \
    'd["vusb"]==9000 and d["proto"]=="ufcs" and d["proto_why"]=="tech=15" and d["cool"]==5 and d["w"]==12.0' \
    'd.vusb===9000 && d.proto==="ufcs" && d.proto_why==="tech=15" && d.cool===5 && d.w===12' \
    '"vusb":9000,"proto":"ufcs","proto_why":"tech=15","cool":5'; then
    ok "action.sh power 输出合法 JSON 且含 vusb/proto/proto_why/cool"
else
    bad "action.sh power 新字段校验失败: $p34"
fi
chk "action.sh json/power 后 cool_down 严格只读保持 5" "$(cool)" "5"

# 缺失节点/默认回退 + proto_why 引号/反斜杠转义清理
setup
mkdir -p "$BASE/mod" "$ROOT/oplus/usb"
ln -sfn "$MOD/lib" "$BASE/mod/lib"
printf 'id=quickcharge\nname=Quick Charge\nversion=3.1.34\nversionCode=3013401\nauthor=Xiaohao（dkgks修改版）\ndescription=test\n' >"$BASE/mod/module.prop"
rm -f "$ROOT/oplus/battery/cool_down"
printf '1\n' >"$ROOT/oplus/usb/online"
printf 'VOOC"bad\\val\n' >"$ROOT/oplus/usb/real_type"
j34_def=$(SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_OPLUS_USB=$ROOT/oplus/usb SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod \
    sh "$MOD/action.sh" json 2>/dev/null)
if _json_chk "$j34_def" \
    'd["ovp"]==1 and d["ovp_mv"]==4575 and d["ovp_hold"]==0 and d["cool_down"]==-1 and d["overrides_off"]==0 and d["shell_ok"]==-1 and d["shell_max"] is None and ("\"" not in d["proto_why"]) and ("\\" not in d["proto_why"])' \
    'd.ovp===1 && d.ovp_mv===4575 && d.ovp_hold===0 && d.cool_down===-1 && d.overrides_off===0 && d.shell_ok===-1 && d.shell_max===null && !d.proto_why.includes("\"") && !d.proto_why.includes("\\")' \
    '"ovp":1,"ovp_mv":4575,"ovp_hold":0,"cool_down":-1,"overrides_off":0,"shell_max":null,"shell_ok":-1'; then
    ok "action.sh json 缺省回退与 proto_why 引号/反斜杠清理通过"
else
    bad "action.sh json 缺省/转义校验失败: $j34_def"
fi

for _req in 'Xiaohao（dkgks修改版）' 'qc.theme' '当前协议'; do
    if grep -qF "$_req" "$MOD/webroot/index.html" 2>/dev/null; then
        ok "webroot/index.html 含 $_req"
    else
        bad "webroot/index.html 缺 $_req"
    fi
done
for _forbid in '降流解锁' 'coolOn' 'boostOn' 'qun.qq.com' 'coolapk.com'; do
    if grep -qF "$_forbid" "$MOD/webroot/index.html" 2>/dev/null; then
        bad "webroot/index.html 含禁区项: $_forbid"
    else
        ok "webroot/index.html 无禁区项: $_forbid"
    fi
done

echo "[24] v4.0.1 回归：双电芯分别输出 v1/v2 与仅充电态上报 vusb"
setup
mkdir -p "$BASE/mod" "$ROOT/oplus/usb"
ln -sfn "$MOD/lib" "$BASE/mod/lib"
printf 'Discharging\n' >"$ROOT/ps/battery/status"
printf '8430000\n' >"$ROOT/ps/battery/voltage_now"
printf -- '-180000\n' >"$ROOT/ps/battery/current_now"
printf '3000\n' >"$ROOT/oplus/usb/voltage_now"
printf '1,2,3,4,5,6,4220,8,-20,10,11,4210,13,14,15,16,17,18,19\n' >"$ROOT/oplus/battery/bcc_parms"
p401_dis=$(SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_OPLUS_USB=$ROOT/oplus/usb SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod \
    sh "$MOD/action.sh" power 2>/dev/null)
if _json_chk "$p401_dis" \
    'd["vusb"] is None and d["v1"]==4220 and d["v2"]==4210 and d["cells"]==2' \
    'd.vusb===null && d.v1===4220 && d.v2===4210 && d.cells===2' \
    '"vusb":null,.*"v1":4220,"v2":4210'; then
    ok "Discharging 时屏蔽 usb 3000uV 噪声(vusb=null)且低电流仍输出双电芯 v1=4220,v2=4210"
else
    bad "Discharging 双电芯/vusb 校验失败: $p401_dis"
fi

printf 'Charging\n' >"$ROOT/ps/battery/status"
printf '9140000\n' >"$ROOT/oplus/usb/voltage_now"
printf '1,2,3,4,5,6,4320,8,5560,10,11,4310,13,14,15,16,17,18,19\n' >"$ROOT/oplus/battery/bcc_parms"
p401_chg=$(SD_NO_DAEMON=1 SD_DATA=$BASE/data SD_PS=$ROOT/ps SD_OPLUS_CHG=$ROOT/oplus/battery \
    SD_OPLUS_USB=$ROOT/oplus/usb SD_BL=$ROOT/bl SD_FB=$ROOT/none SD_MODDIR=$BASE/mod \
    sh "$MOD/action.sh" power 2>/dev/null)
if _json_chk "$p401_chg" \
    'd["vusb"]==9140 and d["v1"]==4320 and d["v2"]==4310 and d["cells"]==2' \
    'd.vusb===9140 && d.v1===4320 && d.v2===4310 && d.cells===2' \
    '"vusb":9140,.*"v1":4320,"v2":4310'; then
    ok "Charging 时正常返回 vusb=9140 与双电芯 v1=4320,v2=4310"
else
    bad "Charging 双电芯/vusb 校验失败: $p401_chg"
fi

grep -qF 'dual-cell' "$MOD/webroot/index.html" 2>/dev/null \
    && grep -qF 'isChg && vusb !== null && vusb >= 3500' "$MOD/webroot/index.html" 2>/dev/null \
    && ok "webroot/index.html 含双电芯显示与仅充电显示输入电压逻辑" \
    || bad "webroot/index.html 缺双电芯或 vusb 仅充电门控逻辑"

echo "[25] v4.0.4 回归：_sd_hz_matches 浮点舍入 / dumpsys active refreshRate / sd_hz_guard 冷却退避 / 开机早期快照计时"
setup
out_hz_m=$(run_qc '
    _hz_peak="119.99"; _hz_min="120.0"; _sd_hz_matches 120 && a=1 || a=0
    _hz_peak="120.0";  _hz_min="60.0";  _sd_hz_matches 120 && b=1 || b=0
    printf "%s:%s" "$a" "$b"
')
chk "_sd_hz_matches 舍入 119.99->120 并拦截 min=60.0 不匹配" "$out_hz_m" "1:0"

out_hz_d=$(run_qc '
    cmd() { return 1; }
    dumpsys() {
        printf "  mDisplayInfo=DisplayInfo{\"Built-in\", displayId 0, refreshRate=120.00001, supportedModes=[Mode{id=1, fps=60.0}, Mode{id=2, fps=120.0}]}\n"
    }
    sd_hz_now
')
chk "sd_hz_now dumpsys display 跳过 supportedModes 提取活跃 refreshRate=120" "$out_hz_d" "120"

out_hz_cd=$(run_qc '
    printf "hz=120\nhz_hard=1\n" >>"$SD_DATA/state.conf"
    sd_state_load
    settings() {
        case "$1:$2:$3" in
            list:system:*) printf "peak_refresh_rate=60.0\r\nmin_refresh_rate=60.0\r\n" ;;
            get:global:low_power) printf "0\n" ;;
            get:secure:*) printf "1\n" ;;
        esac
        return 0
    }
    SD_UPTIME=100
    sd_hz_guard main; r1=$?; reason1=$_hz_reason
    sd_hz_guard main; r2=$?; reason2=$_hz_reason
    sd_hz_guard main; r3=$?; reason3=$_hz_reason
    sd_hz_guard main; r4=$?; reason4=$_hz_reason
    SD_UPTIME=161
    sd_hz_guard main; r5=$?; reason5=$_hz_reason
    printf "%s:%s:%s:%s/%s:%s/%s" "$r1" "$r2" "$r3" "$r4" "$reason4" "$r5" "$reason5"
')
chk "sd_hz_guard 连败 3 次进入 60s cooldown 并于过期后重试" "$out_hz_cd" "2:2:2:2/cooldown:2/blocked"

setup
printf 'Discharging\n' >"$ROOT/ps/battery/status"
run_qc '
    SD_UPTIME=10
    _sd_chg_scan=0
    _sd_chg_last_chg=0
    sd_chg_snapshot 0
'
grep -q '首帧 ' "$BASE/data/log.txt" 2>/dev/null \
    && ok "sd_chg_snapshot 开机早期 (uptime=10,_sd_chg_scan=0) 不误节流正常记录首帧" \
    || bad "sd_chg_snapshot 开机早期被误节流跳过"

echo "[26] v4.0.5 回归：sd_tmo 超时封装 / WebUI 心跳停滞、FIFO 队列、读数防覆盖与滑块代次保护契约"
setup
mkdir -p "$BASE/fakebin"
cat >"$BASE/fakebin/timeout" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_TMO_LOG"
shift
exec "$@"
EOF
chmod +x "$BASE/fakebin/timeout"
out_tmo_ext=$(FAKE_TMO_LOG="$BASE/tmo.log" PATH="$BASE/fakebin:$PATH" run_qc 'sd_tmo 8 echo ok_ext')
chk "sd_tmo 对外部命令走 timeout 8" "$out_tmo_ext" "ok_ext"
grep -q '^8 echo ok_ext$' "$BASE/tmo.log" 2>/dev/null \
    && ok "sd_tmo 传递正确超时秒数与参数" \
    || bad "sd_tmo 未按预期调用 timeout: $(cat "$BASE/tmo.log" 2>/dev/null)"

rm -f "$BASE/tmo.log"
out_tmo_fn=$(FAKE_TMO_LOG="$BASE/tmo.log" PATH="$BASE/fakebin:$PATH" run_qc '
    my_stub() { printf "stub:%s" "$1"; }
    sd_tmo 8 my_stub hi
')
chk "sd_tmo 对 shell 函数桩直接执行" "$out_tmo_fn" "stub:hi"
chk "sd_tmo 调用函数桩时不触发外部 timeout" "$(test -s "$BASE/tmo.log" && echo called || echo skipped)" "skipped"

for _req in 'hbState' 'cmdLane' '_laneQueue' '上次有效数据 · 当前状态未知' '心跳停滞' 'reqSeq'; do
    if grep -qF "$_req" "$MOD/webroot/index.html" 2>/dev/null; then
        ok "webroot/index.html 含 $_req"
    else
        bad "webroot/index.html 缺 $_req"
    fi
done

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
