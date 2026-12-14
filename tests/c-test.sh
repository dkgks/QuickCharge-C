#!/bin/sh
# C 守护（qcmon）冒烟测试：在假 sysroot 上跑完整热路径，逐项断言。
# 用法：sh c-test.sh /path/to/qcmon
# 依赖：root + 允许 bind mount（模拟设备节点）
set -u

BIN=${1:-/tmp/qcmon_x86}   # 可以是 "qemu-aarch64-static /path/bin"
BASE=/tmp/qct
ROOT=$BASE/root
PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
chk()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi; }
chkn() { if [ "$2" != "$3" ]; then ok "$1"; else bad "$1（不应等于 $3）"; fi; }
has()  { if grep -q "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1（日志缺：$2）"; fi; }
nhas() { if grep -q "$2" "$3" 2>/dev/null; then bad "$1（日志不该有：$2）"; else ok "$1"; fi; }

z() { echo "$ROOT/sys/class/thermal/$1"; }
mkz() { # name type temp
    mkdir -p "$(z "$1")"
    printf '%s\n' "$2" >"$(z "$1")/type"
    printf '%s\n' "$3" >"$(z "$1")/temp"
}

setup() {
    rm -rf "$BASE" 2>/dev/null
    mkdir -p "$BASE/spoof"
    mkdir -p "$ROOT/sys/class/thermal"
    mkdir -p "$ROOT/sys/class/power_supply/battery"
    mkdir -p "$ROOT/sys/class/power_supply/usb"
    mkdir -p "$ROOT/sys/class/backlight/panel0-backlight"
    mkdir -p "$ROOT/sys/class/graphics/fb0"
    mkdir -p "$ROOT/sys/module/oplus_chg/parameters"
    mkdir -p "$ROOT/sys/class/oplus_chg/battery"
    mkdir -p "$ROOT/proc"

    # 温区：电池 / 壳温(可 emul) / 核心 / 板级熔断源 / 热点 / 非温度
    mkz thermal_zone0 battery        34000
    mkz thermal_zone1 shell_back     33000
    mkz thermal_zone2 cpu-0-0        45000
    mkz thermal_zone3 xo-therm       36000
    mkz thermal_zone4 pa            39000
    mkz thermal_zone5 vbat            4000
    mkz thermal_zone6 hw-trip0       60000
    mkz thermal_zone7 bms            34500
    : >"$(z thermal_zone1)/emul_temp"
    chmod 644 "$(z thermal_zone1)/emul_temp"

    printf 'Charging\n' >"$ROOT/sys/class/power_supply/battery/status"
    printf '34000\n'    >"$ROOT/sys/class/power_supply/battery/temp"
    printf '40\n'       >"$ROOT/sys/class/power_supply/battery/capacity"
    printf '3000000\n'  >"$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
    printf '3000000\n'  >"$ROOT/sys/class/power_supply/battery/current_max"
    printf '0\n'        >"$ROOT/sys/class/backlight/panel0-backlight/actual_brightness"
    printf '0\n'        >"$ROOT/sys/class/graphics/fb0/blank"
    printf '0\n'        >"$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state"
    printf '7\n'        >"$ROOT/sys/class/oplus_chg/battery/cool_down"
    chmod 644 "$ROOT/sys/class/oplus_chg/battery/cool_down"
    # 充电快照用到的节点
    printf '8850000\n'  >"$ROOT/sys/class/power_supply/usb/voltage_now"
    printf '2000000\n'  >"$ROOT/sys/class/power_supply/usb/current_max"
    printf 'USB_DCP\n'  >"$ROOT/sys/class/power_supply/usb/type"
    printf '4219000\n'  >"$ROOT/sys/class/power_supply/battery/voltage_now"
    printf -- '-3000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
    printf '0\n'        >"$ROOT/sys/class/oplus_chg/battery/voocchg_ing"
    printf '14\n'       >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
    printf '0\n'        >"$ROOT/proc/shell-temp"
    printf '1234.56 900.0\n' >"$ROOT/proc/uptime"

    mkdir -p "$BASE/data/run" "$BASE/mod"
    MP="$(dirname "$0")/../module.prop"
    [ -f "$MP" ] || MP="$(dirname "$0")/../quickcharge/module.prop"
    cp "$MP" "$BASE/mod/module.prop" 2>/dev/null || \
        printf 'id=quickcharge\nname=Quick Charge\nversion=2.9.44\nversionCode=29440\ndescription=QC\n' >"$BASE/mod/module.prop"
    # qcmon 3.1.14 起校验通道：不是 c 就拒绝启动（防 shell 包里跑 C 守护双写）。
    # 这份用例跑的是 C 守护，通道必须是 c —— 主仓 module.prop 写的是 shell。
    sed -i 's/^channel=.*/channel=c/' "$BASE/mod/module.prop" 2>/dev/null
    grep -q '^channel=' "$BASE/mod/module.prop" 2>/dev/null || printf 'channel=c\n' >>"$BASE/mod/module.prop"
}

# 基础 state.conf
state() {
    cat >"$BASE/data/state.conf" <<EOF
temp_mode=${1:-static}
shell_temp=${2:-25}
core_temp=${3:-off}
noncore_temp=${4:-off}
tick=5
log_level=4
hz=off
hz_hard=0
batt_spoof=off
defrev=4
EOF
}

run() { # 子命令
    SD_DATA=$BASE/data SD_SYSROOT=$ROOT SD_MODDIR=$BASE/mod \
    SD_SPOOF_DIR=$BASE/spoof SD_BL=$ROOT/sys/class/backlight \
    SD_ADB=$BASE/adb \
    $BIN "$@"
}

# 亮屏 / 息屏
screen_on()  { printf '512\n' >"$ROOT/sys/class/backlight/panel0-backlight/actual_brightness"; }
screen_off() { printf '0\n' >"$ROOT/sys/class/backlight/panel0-backlight/actual_brightness"; }

val() { cat "$1" 2>/dev/null | tr -d ' \r\n'; }

daemon_start() {
    SD_DATA=$BASE/data SD_SYSROOT=$ROOT SD_MODDIR=$BASE/mod \
    SD_SPOOF_DIR=$BASE/spoof SD_BL=$ROOT/sys/class/backlight \
    $BIN >"$BASE/daemon.out" 2>&1 &
    DPID=$!
}

daemon_stop() {
    kill -TERM "$DPID" 2>/dev/null
    i=0
    while kill -0 "$DPID" 2>/dev/null && [ "$i" -lt 40 ]; do
        sleep 0.1; i=$((i + 1))
    done
    kill -KILL "$DPID" 2>/dev/null
    wait "$DPID" 2>/dev/null
}

# ============================================================ 1. 分类
echo "[1] 温区分类与作用域"
setup
state static
out=$(run zones)
echo "$out" | grep -q 'battery  *cls=battery'      && ok "battery 归入 battery"      || bad "battery 分类"
echo "$out" | grep -q 'shell_back .*cls=shell'     && ok "shell_back 归入 shell"     || bad "shell 分类"
echo "$out" | grep -q 'cpu-0-0 .*cls=core'         && ok "cpu-0-0 归入 core"         || bad "core 分类"
echo "$out" | grep -q 'xo-therm .*cls=board'       && ok "xo-therm 归入 board"       || bad "board 分类"
echo "$out" | grep -q 'vbat .*cls=other'           && ok "vbat 归入 other（非温度）"   || bad "vbat 分类"
echo "$out" | grep -q 'hw-trip0 .*cls=other'       && ok "hw-trip0 归入 other"       || bad "hw-trip 分类"

# ============================================================ 2. 壳温目标
echo "[2] 壳温目标计算（static）"
setup
state static 30
screen_on
out=$(run once)
echo "$out" | grep -q 'real=34'  && ok "真实温度取到 34℃" || bad "真实温度：$out"
echo "$out" | grep -q 'out=30' && ok "恒定额定：真实 34℃ 也报 30" || bad "上报温度：$out"
echo "$out" | grep -q 'lim=-'  && ok "不再有限值字段" || bad "仍输出限值：$out"

# ============================================================ 3. static 全链
echo "[3] static 模式：壳温模拟 + 核心伪装"
setup
state static 30 42
screen_on
daemon_start
sleep 6
# 壳温模拟写到 emul_temp
ev=$(val "$(z thermal_zone1)/emul_temp")
[ -n "$ev" ] && [ "$ev" != 0 ] && ok "壳温写入 emul_temp=$ev" || bad "壳温未写入（$ev）"
# core 伪装：cpu-0-0 读到 42℃
cv=$(val "$(z thermal_zone2)/temp")
chk "核心伪装 42℃" "$cv" "42000"
# 电池与板级不该被 core 作用域动到
bv=$(val "$(z thermal_zone0)/temp")
chk "电池温区保持真实" "$bv" "34000"
# 哨兵（battery 优先）没被伪装
gv=$(val "$(z thermal_zone3)/temp")
chk "xo-therm 保持真实" "$gv" "36000"
# 遥测文件
if [ -f "$BASE/data/run/sensor" ]; then
    set -- $(cat "$BASE/data/run/sensor")
    [ $# -eq 7 ] && ok "sensor 七字段：$*" || bad "sensor 字段数 $#"
    chk "sensor 记录 real" "$2" "34"
    chk "sensor 记录 mode" "$6" "static"
else bad "sensor 未生成"; fi
# 心跳必须是 uptime + pid
if [ -f "$BASE/data/run/hb" ]; then
    set -- $(cat "$BASE/data/run/hb")
    [ "$1" -lt 100000 ] && chk "心跳 pid 正确" "$2" "$DPID" || bad "心跳格式：$*"
else bad "hb 未写入"; fi
# USR1 不能把守护打死
kill -USR1 "$DPID" 2>/dev/null
sleep 1
kill -0 "$DPID" 2>/dev/null && ok "USR1 后守护存活" || bad "USR1 杀死了守护"
has "重载信号被处理" "收到重载信号" "$BASE/data/log.txt"
daemon_stop
# 退出还原
cv=$(val "$(z thermal_zone2)/temp")
chk "退出后核心温度还原" "$cv" "45000"
ev=$(val "$(z thermal_zone1)/emul_temp")
chk "退出后壳温归零" "$ev" "0"
has "退出日志" "已还原" "$BASE/data/log.txt"

# ============================================================ 4. charge 模式
echo "[4] charge 模式：插电就接管，不看电量"
setup
state charge 30
screen_on
run sensor >/dev/null
chk "电量 40%：接管壳温" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
printf '80\n' >"$ROOT/sys/class/power_supply/battery/capacity"
run sensor >/dev/null
chk "电量 80%：照样接管（不设电量阈值）" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
run sensor >/dev/null
chk "拔电：还原模拟" "$(val "$(z thermal_zone1)/emul_temp")" "0"
printf 'Charging\n' >"$ROOT/sys/class/power_supply/battery/status"

# ============================================================ 4b. 关闭伪装不动 shell-temp
# /proc/shell-temp 没有 emul_temp 那种「写 0 = 关闭」的语义：写 0 被读成 0℃，
# 插电头几秒进低温保护（锁 5V/500mA）。拔电/退出时 node 必须保持原值。
echo "[4b] 关闭壳温模拟不改写 /proc/shell-temp"
setup
printf '0 33000\n' >"$ROOT/proc/shell-temp"
state charge 30
screen_on
run sensor >/dev/null
chk "插电写壳温到 shell-temp" "$(cat "$ROOT/proc/shell-temp")" "9 30000"
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
run sensor >/dev/null
chk "拔电不动 shell-temp" "$(cat "$ROOT/proc/shell-temp")" "9 30000"
chk "拔电仍把 emul_temp 归零" "$(val "$(z thermal_zone1)/emul_temp")" "0"

# ============================================================ 5. 高温继续伪装
echo "[5] 电池 50℃ / 板温 90℃：仍继续伪装"
setup
state static 30
screen_on
daemon_start
sleep 6
chk "动手前已伪装" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
# 电池温区与板温一起推到远超旧熔断线（电池 48 / 哨兵 85）
printf '50000\n' >"$(z thermal_zone0)/temp"
printf '90000\n' >"$(z thermal_zone3)/temp"
sleep 7
chk "电池 50℃ / 板 90℃：伪装不撤" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
nhas "不再熔断" "熔断" "$BASE/data/log.txt"
nhas "不再暂停" "已暂停伪装" "$BASE/data/log.txt"
printf '34000\n' >"$(z thermal_zone0)/temp"
printf '36000\n' >"$(z thermal_zone3)/temp"
daemon_stop

# ============================================================ 6. 亮屏快充（内核参数）
echo "[6] 亮屏快充：内核 ignore_screen_state"
setup
state static 30
screen_off
# 先息屏一轮，学到基准
run sensor >/dev/null
sleep 1
screen_on
run sensor >/dev/null
sv=$(val "$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state")
chk "亮屏后置 1" "$sv" "1"
[ -f "$BASE/data/run/scr.orig" ] && ok "落盘 scr.orig" || bad "scr.orig 未落盘"
chk "scr.way 记 kernel" "$(val "$BASE/data/run/scr.way")" "kernel"
screen_off
run sensor >/dev/null
run sensor >/dev/null
sv=$(val "$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state")
chk "息屏还原 ignore_screen_state" "$sv" "0"

# ============================================================ 6b. FCC 回写路径：息屏不写
# 息屏期间按 scr.orig 还原或继续回写，都会替驱动踩刹车（2.9.73~3.0.4 的老 bug）。
echo "[6b] 亮屏快充：FCC 回写（息屏不写）"
setup
rm -rf "$ROOT/sys/module/oplus_chg"
state static 30
screen_off
run sensor >/dev/null
chk "息屏学到基准 3A" "$(val "$BASE/data/run/fcc.norm")" "3000"
printf '2000000\n' >"$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
screen_on
run sensor >/dev/null
chk "亮屏被压后写回 3A" \
    "$(val "$ROOT/sys/class/power_supply/battery/constant_charge_current_max")" "3000000"
printf '2000000\n' >"$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
screen_off
run sensor >/dev/null
run sensor >/dev/null
# 息屏不写任何电池侧节点：驱动在息屏边界会自己把 FCC 放开，模块回写等于替驱动踩刹车
chk "息屏不写 FCC（保持 2000000）" \
    "$(val "$ROOT/sys/class/power_supply/battery/constant_charge_current_max")" "2000000"

# ============================================================ 6c. 只有输入侧节点
# usb/current_max 是充电器能力上限（PD 协商用），写它会让充电器重新协商：
# 实测 OPPO Find X8 60W→37W、一加 12 停 33W。宁可判「本机不支持」。
echo "[6c] 只有 usb/current_max 时不接管"
setup
rm -rf "$ROOT/sys/module/oplus_chg"
rm -f "$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
rm -f "$ROOT/sys/class/power_supply/battery/current_max"
state static 30
screen_off; run sensor >/dev/null
screen_on;  run sensor >/dev/null
chk "usb/current_max 不被写（保持 2000000）" \
    "$(val "$ROOT/sys/class/power_supply/usb/current_max")" "2000000"
[ -f "$BASE/data/run/scr.orig" ] && bad "不该落 scr.orig（说明接管了）" || ok "不落 scr.orig"
has "日志说明不支持" "本机不支持" "$BASE/data/log.txt"

# ============================================================ 8. 电池伪装
echo "[8] 电池伪装与硬上限"
setup
state static 30 off off 42 10 0
screen_on
# batt_spoof=30
printf 'batt_spoof=30\n' >>"$BASE/data/state.conf"
run sensor >/dev/null
bv=$(val "$(z thermal_zone0)/temp")
chk "电池温区被伪装成 30℃" "$bv" "30000"
# bms 在 sd_zone_class 里不属于 battery 类（只有 batt/battery 关键词），两版行为一致
nb=$(val "$(z thermal_zone7)/temp")
chk "bms 不参与电池伪装" "$nb" "34500"
# 哨兵仍要读真温 34
out=$(run once)
echo "$out" | grep -q 'real=34' && ok "哨兵读真实温度" || bad "哨兵读了伪装值：$out"
# v3.1.33 起手动电池伪装默认 batt_stop=44℃：真实温度到 47℃ 自动撤销并记 W [thermal]
printf '47000\n' >"$ROOT/sys/class/power_supply/battery/temp"
run sensor >/dev/null
chk "电池 47℃ 触发 batt_stop 撤销伪装" "$(val "$(z thermal_zone0)/temp")" "34000"
has "电池 47℃ 撤销记 W [thermal]" "W \[thermal\] .*电池伪装熔断" "$BASE/data/log.txt"
printf '34000\n' >"$ROOT/sys/class/power_supply/battery/temp"

# ============================================================ 9. off 模式
echo "[9] off 模式不接管"
setup
state off 30
screen_on
daemon_start
sleep 6
cv=$(val "$(z thermal_zone2)/temp")
chk "off 模式不改核心温度" "$cv" "45000"
sv=$(val "$ROOT/sys/module/oplus_chg/parameters/ignore_screen_state")
chk "off 模式不接管亮屏快充" "$sv" "0"
daemon_stop

# ============================================================ 10. 描述同步
echo "[10] module.prop 描述同步"
setup
state static 30
screen_on
run sensor >/dev/null
d=$(grep '^description=' "$BASE/mod/module.prop" | cut -d= -f2-)
case "$d" in "✅ 运行中 · 温度伪装"*) ok "描述已写回：$d" ;; *) bad "描述未同步：$d" ;; esac

# 配置项计数：普通挂载走 mounts.list（去重），元模块走 nm.list（不去重）
seq 1 49 | sed 's|^|/vendor/etc/f|' >"$BASE/data/mounts.list"
run sensor >/dev/null
case "$(grep '^description=' "$BASE/mod/module.prop")" in
    *"配置 49 项"*) ok "普通挂载计数 49" ;;
    *) bad "普通挂载计数：$(grep '^description=' "$BASE/mod/module.prop")" ;;
esac

mkdir -p "$BASE/adb/modules/meta-magic_mount"
: >"$BASE/data/mounts.list"
seq 1 37 | sed 's|^|system/vendor/etc/f|' >"$BASE/data/nm.list"
printf 'description=QC\nchannel=c\n' >"$BASE/mod/module.prop"
run sensor >/dev/null
case "$(grep '^description=' "$BASE/mod/module.prop")" in
    *"配置 37 项"*) ok "元模块读 nm.list 计数 37" ;;
    *) bad "元模块计数：$(grep '^description=' "$BASE/mod/module.prop")" ;;
esac

: >"$BASE/adb/modules/meta-magic_mount/disable"
seq 1 12 | sed 's|^|/vendor/etc/g|' >"$BASE/data/mounts.list"
printf 'description=QC\nchannel=c\n' >"$BASE/mod/module.prop"
run sensor >/dev/null
case "$(grep '^description=' "$BASE/mod/module.prop")" in
    *"配置 12 项"*) ok "元模块被 disable 时回退 mounts.list" ;;
    *) bad "disable 回退：$(grep '^description=' "$BASE/mod/module.prop")" ;;
esac

echo "[11] cool_down 只读"
setup
state static 30
screen_on

COOL=$ROOT/sys/class/oplus_chg/battery/cool_down
BT=$ROOT/sys/class/power_supply/battery/temp
CAP=$ROOT/sys/class/power_supply/battery/capacity
CUR=$ROOT/sys/class/power_supply/battery/current_now

# 3.0~3.1.12 这里会写 0（"降流解除"）。三次实测都是净损失，最惨的 PJD110
# 写 3→0 后 33.6W 掉到 2.2W、45 分钟没回来（vusb 8V→5.15V、vooc 1→0）。
# 3.1.13 起一律只读：下面五种「以前会写」的场景，现在都必须原样不动。

printf '1500000\n' >"$CUR"
printf '7\n'     >"$COOL"; printf '34000\n' >"$BT"; printf '40\n' >"$CAP"
run sensor >/dev/null 2>&1
chk "亮屏 34℃/40%/1.5A → 不写" "$(val "$COOL")" "7"

printf '7\n' >"$COOL"; printf '46000\n' >"$BT"
run sensor >/dev/null 2>&1
chk "电池 46℃ → 不写" "$(val "$COOL")" "7"

printf '7\n' >"$COOL"; printf '34000\n' >"$BT"; printf '90\n' >"$CAP"
run sensor >/dev/null 2>&1
chk "电量 90% → 不写" "$(val "$COOL")" "7"

printf '7\n' >"$COOL"; printf '34000\n' >"$BT"; printf '40\n' >"$CAP"
screen_off
run sensor >/dev/null 2>&1
chk "灭屏 → 不写" "$(val "$COOL")" "7"

printf '368000\n' >"$CUR"
printf '7\n' >"$COOL"
screen_on
run sensor >/dev/null 2>&1
chk "368mA（一加 15 那种极端低流）→ 不写" "$(val "$COOL")" "7"

printf '4300000\n' >"$CUR"
printf '7\n' >"$COOL"
run sensor >/dev/null 2>&1
chk "4.3A 满速 → 不写" "$(val "$COOL")" "7"

# 只读也要留痕：档位变了记一条，同档位不重复刷屏。
# 日志是追加的，先记下行数，后面只看新增部分。cool_tick 只在 sensor/守护路径里跑。
printf '3000000\n' >"$CUR"
printf '7\n' >"$COOL"
run sensor >/dev/null 2>&1
n0=$(wc -l <"$BASE/data/log.txt")
printf '3\n' >"$COOL"
run sensor >/dev/null 2>&1
tail -n +$((n0 + 1)) "$BASE/data/log.txt" >"$BASE/seg.txt"
has "档位变 3 记进日志" "cool=3 cause=" "$BASE/seg.txt"
# 同档位重复刷屏只能用守护验：单次命令每次都是新进程，计数无从谈起
printf '3\n' >"$COOL"
printf '3000000\n' >"$CUR"
n1=$(wc -l <"$BASE/data/log.txt")
daemon_start
sleep 12
daemon_stop
tail -n +$((n1 + 1)) "$BASE/data/log.txt" >"$BASE/seg.txt"
cnt=$(grep -ac 'cool=3 cause=' "$BASE/seg.txt")
chk "守护跑两轮只记一次（同档位）" "$cnt" "1"

printf '3000000\n' >"$CUR"

# ============================================================ 12. 双实例保护
echo "[12] 单实例锁"
setup
state static 30
screen_on
daemon_start
sleep 2
out=$(run 2>&1)
case "$out" in *"已有实例"*) ok "第二个实例自动退出" ;; *) bad "未拦住重复启动：$out" ;; esac
daemon_stop

# ============================================================ 13. 电池温区优选
echo "[13] 电池温区优选"
setup
state static 30
# 同时存在 battery(34℃) 与 batt-therm(48℃)：必须选电芯
mkz thermal_zone8 batt-therm 48000
out=$(run once)
echo "$out" | grep -q 'real=34' && ok "优选电芯 battery（34℃）而非 batt-therm（48℃）" || bad "选了连接器温区：$out"
# 只剩连接器侧：比电量计高 14℃，必须回退电量计
printf 'batt-therm\n' >"$(z thermal_zone0)/type"
printf '48000\n'      >"$(z thermal_zone0)/temp"
rm -rf "$(z thermal_zone8)"
out=$(run once)
echo "$out" | grep -q 'real=34' && ok "连接器偏高 14℃ 时改用电量计" || bad "未回退电量计：$out"
echo "$out" | grep -q 'zone=battery(ps)' && ok "温区标注为 battery(ps)" || bad "zone 标注错误：$out"

# ============================================================ 14. 充电快照
echo "[14] 充电快照"
setup
state static 30
out=$(run chg)
echo "$out" | grep -q 'vusb=8.85V'   && ok "vusb 换算 µV→V" || bad "vusb 错：$out"
echo "$out" | grep -q 'imax=2.00A'   && ok "imax 换算 µA→A" || bad "imax 错：$out"
echo "$out" | grep -q 'vbat=4.219V'  && ok "vbat 三位小数"   || bad "vbat 错：$out"
echo "$out" | grep -q 'ibat=-3000mA' && ok "ibat 负号保留且按 mA 口径归一" || bad "ibat 错：$out"
echo "$out" | grep -q 'cool=7'       && ok "读 cool_down"    || bad "cool 错：$out"
echo "$out" | grep -q 'tech=14'      && ok "读 charge_technology" || bad "tech 错：$out"
echo "$out" | grep -q 'type=USB_DCP' && ok "读 usb/type"     || bad "type 错：$out"

# 这个节点的单位各机型不统一：多数 µV，也有报 mV 的（4219 表示 4.219V）
printf '4219\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
out=$(run chg)
echo "$out" | grep -q 'vbat=4.219V' && ok "vbat 报 mV 时归一" || bad "mV 未归一：$out"

echo "[15] 电池电流优先取 bcc"
setup
state static 30
printf '1,2,3,4,5,6,4200,8,-350,10,11,0,12,13,14,15,16,17,18\n' \
    >"$ROOT/sys/class/oplus_chg/battery/bcc_parms"
out=$(run chg)
echo "$out" | grep -q 'ibat=-350mA' && ok "current_now=-3mA 时用 bcc 的 -350mA" || bad "ibat 错：$out"

setup
state static 30
printf '0\n' >"$ROOT/sys/class/power_supply/battery/current_now"
printf '1,2,3,4,5,6,4200,8,-350,10,11,0,12,13,14,15,16,17,18\n' \
    >"$ROOT/sys/class/oplus_chg/battery/bcc_parms"
out=$(run chg)
echo "$out" | grep -q 'ibat=-350mA' && ok "灭屏 current_now=0 时用 bcc" || bad "ibat 错：$out"

echo "[16] 充电行只记原始节点，不下协议结论"
# 2.9.72 起删掉协议判定：tech/type 原样记录，不再输出 proto= 字段。
setup
state static 30
printf '9000000\n' >"$ROOT/sys/class/power_supply/usb/voltage_max"
printf '7\n'       >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
out=$(run chg)
echo "$out" | grep -q 'tech=7' && ok "tech 原样记录" || bad "tech 丢失：$out"
case "$out" in *proto=*) bad "充电行仍有 proto：$out" ;; *) ok "充电行不含 proto" ;; esac

setup
state static 30
printf 'USB_PD\n' >"$ROOT/sys/class/power_supply/usb/type"
printf 'USB_PD\n' >"$ROOT/sys/class/power_supply/usb/real_type"
out=$(run chg)
echo "$out" | grep -q 'type=USB_PD' && ok "type 原样记录" || bad "type 丢失：$out"

echo "[16b] 拔线行不臆造协议"
setup
state static 30
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
rm -f "$ROOT/sys/class/power_supply/usb/voltage_now"
out=$(run chg)
echo "$out" | grep -q 'status=Discharging' && ok "status 如实记录" || bad "status 丢失：$out"
case "$out" in *proto=*) bad "拔线行仍带 proto：$out" ;; *) ok "拔线行不含 proto" ;; esac

echo "[17] 输入侧实测与两侧功率"
setup
state static 30
printf '2030000\n' >"$ROOT/sys/class/power_supply/usb/current_now"
printf '9000000\n' >"$ROOT/sys/class/power_supply/usb/voltage_max"
printf -- '-4000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
out=$(run chg)
echo "$out" | grep -q 'iusb=2.03A' && ok "iusb 取实测输入电流" || bad "iusb 错：$out"
echo "$out" | grep -q 'pin=18.0W'  && ok "pin = iusb×vusb"     || bad "pin 错：$out"
echo "$out" | grep -q 'pb=16.9W'   && ok "pb = |ibat|×vbat"    || bad "pb 错：$out"

echo "[17b] noncore 分类：*_pa 归 board（3.1.8 前 shell 判 board、C 判 other）"
setup
state static 30 off 30
mkz thermal_zone8 wifi_pa 46000
mkz thermal_zone9 cpu_pa  50000
out=$(run zones)
echo "$out" | grep -q 'wifi_pa .*cls=board' && ok "wifi_pa 归 board" \
    || bad "wifi_pa 分类错：$(echo "$out" | grep wifi_pa)"
echo "$out" | grep -q 'cpu_pa .*cls=core'   && ok "cpu_pa 归 core" \
    || bad "cpu_pa 分类错：$(echo "$out" | grep cpu_pa)"
daemon_start
sleep 6
chk "wifi_pa 不被 noncore 伪装" "$(val "$(z thermal_zone8)/temp")" "46000"
chk "pa 不被 noncore 伪装"     "$(val "$(z thermal_zone4)/temp")" "39000"
chk "bms 仍是 other → 被伪装"  "$(val "$(z thermal_zone7)/temp")" "30000"
chk "cpu_pa 归 core → 不被伪装" "$(val "$(z thermal_zone9)/temp")" "50000"
daemon_stop

echo "[18] log_level=0 时守护不写日志"
setup
state static 30
sed -i 's/^log_level=.*/log_level=0/' "$BASE/data/state.conf"
run bench 1 >/dev/null 2>&1
n=$(grep -c '\[chg\]' "$BASE/data/log.txt" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac
chk "级别 0 不落快照" "$n" "0"

setup
state static 30
run bench 1 >/dev/null 2>&1
n=$(grep -c '\[chg\]' "$BASE/data/log.txt" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac
chk "级别 4 落首帧" "$n" "1"

# 1 级是「事件」，插电/停充/每 10 分钟的快照就属于事件。锁在 2 级的话，
# 用户默认配置下日志里完全没有功率 —— 3.1.13 的 PLG110 日志 [chg] 计 0 条。
setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
run bench 1 >/dev/null 2>&1
n=$(grep -c '\[chg\]' "$BASE/data/log.txt" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac
chk "级别 1 也落首帧" "$n" "1"

echo "[19] 通道闸：channel≠c 时 qcmon 拒绝启动"
# 两个守护共用 run/ 下的备份文件，还会各写一份日志；≤3.1.12 的 qcmon 更会写
# cool_down。所以 shell 包里出现 qcmon 一定是残留，必须自己退出。
setup
state static 30
sed -i 's/^channel=.*/channel=shell/' "$BASE/mod/module.prop"
daemon_start
sleep 3
if kill -0 "$DPID" 2>/dev/null; then
    bad "channel=shell 时仍在跑"
    daemon_stop
else
    ok "channel=shell：启动即退出"
fi
has "拒绝启动并写明通道" "channel=shell 不是 c" "$BASE/data/log.txt"
has "拒绝理由写进日志" "拒绝启动" "$BASE/data/log.txt"

echo "[20] 环境行：节点命中 / 候选数 / cool_down"
# 3.1.13 的日志是 charge-nodes=1/0：cn/ce 两行写反，候选数取了还没填的空表。
# 只给数量又让人追不下去，所以命中路径和 cool_down 可读性也一起记。
setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
screen_on
daemon_start
sleep 4
daemon_stop
L="$BASE/data/log.txt"
# 候选表与 shell 同序同数：基础 17（含 oplus_chg 实名路径与 ColorOS bcc 节点）+ MTK 5 = 22
has "存在/候选两个数都在" "charge nodes=3/17" "$L"
_cn=$(sed -n 's/.*charge nodes=\([0-9][0-9]*\)\/\([0-9][0-9]*\).*/\1 \2/p' "$L" | head -1)
case "${_cn#* }" in
    ''|0) bad "候选数恒 0（cn/ce 顺序错）：$_cn" ;;
    *)    ok "候选数不是 0：${_cn}" ;;
esac
has "记下命中的节点名" "charge nodes 命中=" "$L"
has "命中清单带路径（battery/... 与 usb/... 分得开）" \
    "命中=/sys/class/power_supply/battery/constant_charge_current_max" "$L"
has "cool_down 记了值与路径" "cool_down=7（" "$L"
has "env 覆盖层状态带 nm 字段" "nm=bind alive=" "$L"

echo "[20b] 元模块（NoMount）：nm=nomount 且不误报未生效"
setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
mkdir -p "$BASE/adb/modules/meta-nomount" "$BASE/mod/system" "$BASE/mod/files/vendor/etc"
printf 'x\n' >"$BASE/mod/files/vendor/etc/thermal.xml"
printf '/vendor/etc/thermal.xml\n' >"$BASE/data/nm.list"
screen_on
SD_DATA=$BASE/data SD_SYSROOT=$ROOT SD_MODDIR=$BASE/mod SD_SPOOF_DIR=$BASE/spoof \
SD_BL=$ROOT/sys/class/backlight SD_ADB=$BASE/adb \
    $BIN >"$BASE/daemon.out" 2>&1 &
DPID=$!
sleep 4
daemon_stop
L="$BASE/data/log.txt"
has "nomount 激活时 env 打 nm=nomount" "nm=nomount" "$L"
has "nomount 下按 nm.list 判存活（不误报 no）" "nm=nomount alive=yes" "$L"

echo "[21] MTK 候选表：22 个（与 shell 一致，不再被 MAXCURR 截断）"
setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
mkdir -p "$BASE/fakebin"
cat >"$BASE/fakebin/getprop" <<'EOS'
#!/bin/sh
case "$1" in
  ro.soc.manufacturer) echo MediaTek ;;
  ro.board.platform)   echo mt6993 ;;
  *) echo "" ;;
esac
EOS
chmod +x "$BASE/fakebin/getprop"
_save_path=$PATH
PATH="$BASE/fakebin:$PATH"
daemon_start
sleep 4
daemon_stop
PATH=$_save_path
L="$BASE/data/log.txt"
has "MTK：候选数 22" "charge nodes=3/22" "$L"
# 平台判定写在 [env] 里，日志能自己解释这 15 个是怎么来的
has "MTK：平台判定有依据" "soc=?(mtk)" "$L"

echo "[22] 回归：未插电 vusb 噪声 / dual-cell pb / canoe 平台 / fb 路径"
setup
state static 30
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
printf '5000000\n'     >"$ROOT/sys/class/power_supply/usb/voltage_max"
printf '4000\n'        >"$ROOT/sys/class/power_supply/usb/voltage_now"
out=$(run chg)
echo "$out" | grep -q 'vusb=0.00V' && ok "qcmon 未插电 µV 噪声不放大" || bad "vusb 错：$out"
echo "$out" | grep -q 'cells=1'    && ok "qcmon 单芯 cells=1"        || bad "cells 错：$out"

setup
state static 30
printf '3900000\n'     >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf -- '-4000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
printf '1,2,0\n'       >"$ROOT/sys/class/oplus_chg/battery/aging_ffc_data"
out=$(run chg)
echo "$out" | grep -q 'cells=2'  && ok "qcmon dual cells=2" || bad "cells 错：$out"
echo "$out" | grep -q 'pb=31.2W' && ok "qcmon 双电芯 pb 折算" || bad "pb 错：$out"

setup
state static 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
mkdir -p "$BASE/fakebin"
cat >"$BASE/fakebin/getprop" <<'EOS'
#!/bin/sh
case "$1" in
  ro.board.platform) echo canoe ;;
  ro.soc.model)      echo SM8850 ;;
  *) echo "" ;;
esac
EOS
chmod +x "$BASE/fakebin/getprop"
_save_path=$PATH
PATH="$BASE/fakebin:$PATH"
daemon_start
sleep 4
daemon_stop
PATH=$_save_path
L="$BASE/data/log.txt"
has "qcom：识别 canoe/SM8850" "soc=SM8850(qcom)" "$L"
has "fb 路径正确" "fb=$ROOT/sys/class/graphics/fb0/blank" "$L"

echo "[23] /proc/shell-temp 格式自动识别（idx/name/plain）与缓存"
setup
state static 30
printf 'shell_back:38000\n' >"$ROOT/proc/shell-temp"
run sensor >/dev/null
chk "name 格式探测缓存" "$(val "$BASE/data/run/shell.fmt")" "name"
chk "name 格式写入 shell_back:30000" "$(cat "$ROOT/proc/shell-temp")" "shell_back:30000"

setup
state static 30
printf '0 38000\n' >"$ROOT/proc/shell-temp"
run sensor >/dev/null
chk "idx 格式探测缓存" "$(val "$BASE/data/run/shell.fmt")" "idx"
chk "idx 格式写入 9 30000" "$(cat "$ROOT/proc/shell-temp")" "9 30000"

setup
state static 30
printf '38000\n' >"$ROOT/proc/shell-temp"
run sensor >/dev/null
chk "plain 格式探测缓存" "$(val "$BASE/data/run/shell.fmt")" "plain"
chk "plain 格式写入 30000" "$(cat "$ROOT/proc/shell-temp")" "30000"

# 缓存命中验证：不删 run/shell.fmt，仅改 proc 文件内容为 idx，应仍按缓存 plain 写入
printf '0 38000\n' >"$ROOT/proc/shell-temp"
run sensor >/dev/null
chk "shell.fmt 缓存优先于重新嗅探" "$(val "$BASE/data/run/shell.fmt")" "plain"
chk "命中缓存仍按 plain 写入" "$(cat "$ROOT/proc/shell-temp")" "30000"

echo "[24] 三传感器（含连字符）<=2℃ 回读校验与外部重置重抓"
setup
state static 30
printf '30000\n' >"$(z thermal_zone1)/temp"
mkz thermal_zone8 shell_front 31000
mkz thermal_zone9 shell_frame 32000
mkz thermal_zone10 shell-back 30000
run sensor >/dev/null
has "三传感器<=2℃容差通过 ok=1" "ok=1 why=ok " "$BASE/data/run/shell.state"
has "shell.state 记最高热点 max=32" "max=32" "$BASE/data/run/shell.state"

printf '33000\n' >"$(z thermal_zone9)/temp"
run sensor >/dev/null
has "超2℃容差判失败 ok=0" "ok=0 why=no_effect " "$BASE/data/run/shell.state"
has "超容差记 W [thermal]" "壳温写了但没压住" "$BASE/data/log.txt"

# 目标未变但外部重置温度：守护下一拍能重新探测失败并重抓
setup
state static 30
printf '30000\n' >"$(z thermal_zone1)/temp"
mkz thermal_zone8 shell_front 31000
mkz thermal_zone9 shell_frame 32000
daemon_start
sleep 6
has "稳态回读 ok=1" "ok=1 why=ok " "$BASE/data/run/shell.state"
printf '39000\n' >"$(z thermal_zone9)/temp"
sleep 7
has "外部重置后检测到 no_effect" "ok=0 why=no_effect " "$BASE/data/run/shell.state"
has "外部重置后记录告警" "壳温写了但没压住" "$BASE/data/log.txt"
daemon_stop

echo "[25] cool_down 五态归因与 env 扩展字段"
setup
state static 30
printf '30000\n' >"$(z thermal_zone1)/temp"
printf '0\n' >"$ROOT/sys/class/oplus_chg/battery/cool_down"
run sensor >/dev/null
has "cool=0 归因 ok" "cool=0 cause=ok " "$BASE/data/log.txt"

printf '1\n' >"$ROOT/sys/class/oplus_chg/battery/cool_down"
run sensor >/dev/null
has "cool=1 归因 low_power" "cool=1 cause=low_power " "$BASE/data/log.txt"
has "low_power 立即告警" "仅 10W 充电" "$BASE/data/log.txt"

printf -- '-1500000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
printf '3\n' >"$ROOT/sys/class/oplus_chg/battery/cool_down"
run sensor >/dev/null
has "shell 压住时 cool=3 归因 thermal" "cool=3 cause=thermal " "$BASE/data/log.txt"

printf '38000\n' >"$(z thermal_zone1)/temp"
run sensor >/dev/null
has "shell 没压住时 cool=3 归因 spoof_failed" "cool=3 cause=spoof_failed " "$BASE/data/log.txt"
has "spoof_failed 立即告警" "壳温没压住，降流是它触发的" "$BASE/data/log.txt"

setup
state off 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
printf '3\n' >"$ROOT/sys/class/oplus_chg/battery/cool_down"
daemon_start
sleep 4
daemon_stop
L="$BASE/data/log.txt"
has "env 记 shell-zone=1" "shell-zone=1" "$L"
has "env 记 cool_down cause=spoof_off" "cool_down=3（.*） cause=spoof_off " "$L"
has "env 记 why=" "why=" "$L"
has "charge 记 cool=3 cause=spoof_off" "cool=3 cause=spoof_off " "$L"

echo "[26] hot_cutoff 与 dyn->static 向后兼容回归"
setup
state dyn 30
out=$(run once)
echo "$out" | grep -q 'mode=static' && ok "dyn 兼容映射为 static" || bad "dyn 兼容失效：$out"

setup
state static 30
printf 'hot_cutoff=45\n' >>"$BASE/data/state.conf"
screen_on
daemon_start
sleep 6
chk "高温保护未触发时 emul=30000" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
printf '46000\n' >"$ROOT/sys/class/power_supply/battery/temp"
printf '46000\n' >"$(z thermal_zone0)/temp"
sleep 7
chk "超过 hot_cutoff 45℃ 撤回 emul_temp" "$(val "$(z thermal_zone1)/emul_temp")" "0"
has "日志记高温保护触发" "高温保护触发" "$BASE/data/log.txt"
printf '41000\n' >"$ROOT/sys/class/power_supply/battery/temp"
printf '41000\n' >"$(z thermal_zone0)/temp"
sleep 7
chk "降温>=3℃ 恢复 emul_temp" "$(val "$(z thermal_zone1)/emul_temp")" "30000"
has "日志记高温保护解除" "高温保护解除" "$BASE/data/log.txt"
daemon_stop

echo "[27] charge 自动电池温区伪装 + ColorOS bcc_current + cool_down batt="
setup
state charge 30
sed -i 's/^log_level=.*/log_level=1/' "$BASE/data/state.conf"
printf '36000\n' >"$ROOT/sys/class/power_supply/battery/temp"
printf '36000\n' >"$(z thermal_zone0)/temp"
screen_on
daemon_start
sleep 6
chk "charge 模式 36℃ 自动伪装电池温区 30℃" "$(val "$(z thermal_zone0)/temp")" "30000"
has "cool_down 日志带 batt= 字段" "batt=36/30" "$BASE/data/log.txt"
printf '43000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "物理电池 >=42℃ 撤销伪装恢复真实温区" "$(val "$(z thermal_zone0)/temp")" "36000"
printf '36000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "物理电池降温 <=39℃ 重新伪装 30℃" "$(val "$(z thermal_zone0)/temp")" "30000"
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
sleep 7
chk "拔电时撤销电池温区伪装" "$(val "$(z thermal_zone0)/temp")" "36000"
daemon_stop

echo "[28] 原生 ufcs：MMS 优先、µA 节点、2S 折半 2s 步进、Full 交还、软退避、白名单、3 拍防抖与 CC 守卫"
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs" \
         "$ROOT/sys/class/oplus_mms/pps" \
         "$ROOT/sys/class/oplus_mms/vooc" \
         "$ROOT/sys/class/oplus_mms/pd"
for _mp in ufcs pps vooc pd; do
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/item_id"
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/data"
done
printf '1\n' >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '1500000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '7600000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
screen_on
daemon_start
sleep 6
chk "qcmon 自动接管 UFCS force_active=1" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
has "qcmon 记录 UFCS 接管" "UFCS 接管：" "$BASE/data/log.txt"
[ -f "$BASE/data/run/ufcs.lease" ] && ok "qcmon 写租约 ufcs.lease" || bad "qcmon 未写 ufcs.lease"
chk "qcmon 租约含单位三字段" "$(cat "$BASE/data/run/ufcs.lease" 2>/dev/null | tr -d '\r\n')" "ufcs 1500 ua"
chk "2S 7600mV 2s 切片比例加票 >=1650000µA" "$([ "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_val")" -ge 1650000 ] && echo 1 || echo 0)" "1"
printf 'Full\n' >"$ROOT/sys/class/power_supply/battery/status"
sleep 4
chk "qcmon Full 满电态撤销 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
chk "qcmon 撤销恢复 µA 原票值 1500000" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_val")" "1500000"
printf 'Charging\n' >"$ROOT/sys/class/power_supply/battery/status"
printf '1\n' >"$ROOT/sys/class/oplus_mms/pps/data"
sleep 4
chk "双 MMS 同时在线判 unknown 不接管" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
printf '0\n' >"$ROOT/sys/class/oplus_mms/pps/data"
printf 'ufcs_auto=0\n' >>"$BASE/data/state.conf"
sleep 4
chk "ufcs_auto=0 停用时不接管" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
daemon_stop

# 28b. force_val=0 软退避（不猜 1200、不落 ufcs.hold、落 ufcs.soft）
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs"
printf '0\n' >"$ROOT/sys/class/oplus_mms/ufcs/item_id"
printf '1\n' >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '0\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
screen_on
daemon_start
sleep 4
chk "force_val=0 不接管 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
chk "force_val=0 不再猜写 1200" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_val")" "0"
[ -f "$BASE/data/run/ufcs.soft" ] && ok "force_val=0 写入 ufcs.soft 软退避" || bad "未写入 ufcs.soft"
[ ! -f "$BASE/data/run/ufcs.hold" ] && ok "force_val=0 不写死 ufcs.hold" || bad "误写入 ufcs.hold"
daemon_stop

# 28c. 模糊扫描白名单：忽略 UFCS_DISABLE，命中 ufcs_curr_alt
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_DISABLE" \
         "$ROOT/proc/oplus-votable/ufcs_curr_alt" \
         "$ROOT/sys/class/oplus_mms/ufcs"
printf '0\n'    >"$ROOT/sys/class/oplus_mms/ufcs/item_id"
printf '1\n'    >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '1500\n' >"$ROOT/proc/oplus-votable/UFCS_DISABLE/force_val"
printf '0\n'    >"$ROOT/proc/oplus-votable/UFCS_DISABLE/force_active"
printf '1500\n' >"$ROOT/proc/oplus-votable/ufcs_curr_alt/force_val"
printf '0\n'    >"$ROOT/proc/oplus-votable/ufcs_curr_alt/force_active"
screen_on
daemon_start
sleep 4
chk "模糊扫描忽略 UFCS_DISABLE" "$(val "$ROOT/proc/oplus-votable/UFCS_DISABLE/force_active")" "0"
chk "模糊扫描命中 ufcs_curr_alt" "$(val "$ROOT/proc/oplus-votable/ufcs_curr_alt/force_active")" "1"
daemon_stop

# 28d. CC 恒流段防降流（含 µA 读 0 不降级）与 force_active 3 拍防抖 + 冷却
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs"
printf '0\n'       >"$ROOT/sys/class/oplus_mms/ufcs/item_id"
printf '1\n'       >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '6000000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '7600000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
screen_on
daemon_start
sleep 4
chk "6000mA µA 节点已接管" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
printf '0\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
sleep 4
chk "CC 守卫在 force_val 归零后按 µA 重写 6000000" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_val")" "6000000"
printf '0\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
sleep 4
chk "force_active 单拍丢失自动补回 1" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
[ -f "$BASE/data/run/ufcs.lease" ] && ok "单拍丢失保持租约" || bad "单拍丢失误交还"
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    printf '0\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
    sleep 0.5
done
[ ! -f "$BASE/data/run/ufcs.lease" ] && ok "force_active 连丢 3 拍交还租约" || bad "连丢 3 拍未交还租约"
[ -f "$BASE/data/run/ufcs.cool" ] && ok "连丢 3 拍写入 ufcs.cool 冷却" || bad "连丢 3 拍未写 ufcs.cool"
has "连丢 3 拍记系统收回日志" "系统收回 force_active" "$BASE/data/log.txt"
daemon_stop

echo "[29] 缺失 state.conf 安全默认与 log_level 两态归一（0/2）"
# 29a. state.conf 缺失时必须落回 conf_defaults（log_level=2, tick=15, shell_temp=30, mode=off），不能全零空转
setup
rm -f "$BASE/data/state.conf"
out=$(run once)
echo "$out" | grep -q 'mode=off' && ok "缺省 state.conf：mode=off" || bad "缺省 mode 错：$out"
echo "$out" | grep -q 'out=30'   && ok "缺省 state.conf：shell_temp=30" || bad "缺省 shell_temp 错：$out"
bout=$(run bench 1)
echo "$bout" | grep -q 'tick=15s' && ok "缺省 state.conf：tick=15s（不空转）" || bad "缺省 tick 错：$bout"
rm -f "$BASE/data/log.txt"
screen_on
daemon_start
sleep 4
daemon_stop
L="$BASE/data/log.txt"
has "缺省 state.conf：守护输出启动日志（log_level!=0 且 tick=15s mode=off）" \
    "I \[daemon\] qcmon .* 启动：tick=15s mode=off" "$L"
nhas "缺省 state.conf：默认 log_level=2 不输出 D 日志" "D \[" "$L"

# 29b. log_level=4 归一为 2：写 I 日志，不输出 D [scan] / D [thermal]
setup
state static 30
printf '30000\n' >"$(z thermal_zone1)/temp"
screen_on
daemon_start
sleep 4
daemon_stop
L="$BASE/data/log.txt"
has  "log_level=4 归一为 2：正常输出 I 日志" "I \[daemon\]" "$L"
nhas "log_level=4 归一为 2：不输出 D [ 调试日志" "D \[" "$L"

# 29c. log_level=0 仍抑制 I/W/D 日志（配合 [18] 一起校验）
setup
state static 30
sed -i 's/^log_level=.*/log_level=0/' "$BASE/data/state.conf"
printf '38000\n' >"$(z thermal_zone1)/temp"
screen_on
daemon_start
sleep 4
daemon_stop
L="$BASE/data/log.txt"
nhas "log_level=0：抑制 I 日志" "I \[" "$L"
nhas "log_level=0：抑制 W 日志" "W \[" "$L"
nhas "log_level=0：抑制 D 日志" "D \[" "$L"

echo "[30] /proc/shell-temp 无换行回读校验与漂移重抓"
setup
state static 25
printf '25000\n' >"$(z thermal_zone1)/temp"
printf '39329' >"$ROOT/proc/shell-temp"
screen_on
daemon_start
sleep 6
has "初始压住后 shell.state ok=1" "ok=1 why=ok " "$BASE/data/run/shell.state"
chk "初始写入 /proc/shell-temp=25000" "$(cat "$ROOT/proc/shell-temp")" "25000"
# 保持 thermal_zone1=25000 不变，仅让 /proc/shell-temp 漂移回 39329（无换行），验证能跳出快路径重抓
printf '39329' >"$ROOT/proc/shell-temp"
sleep 7
chk "检测到 /proc/shell-temp 漂移后重写回 25000" "$(cat "$ROOT/proc/shell-temp")" "25000"
has "漂移重抓后 shell.state 保持 ok=1" "ok=1 why=ok " "$BASE/data/run/shell.state"
daemon_stop

echo "[31] Scheme B C 侧对等回归：manifest 撤销 / hot_cutoff 不重挂 / noncore 热源 / UFCS / 涓流 / 掉功率"
# 31a. spoof.<scope>.list 撤销 fallback 节点 + hot_cutoff 不重挂（含 core+noncore 同时配置）
setup
rm -rf "$(z thermal_zone2)"
state static 30 42 38
printf 'hot_cutoff=45\n' >>"$BASE/data/state.conf"
screen_on
daemon_start
sleep 4
chk "core+noncore 落盘后 bms=38000" "$(val "$(z thermal_zone7)/temp")" "38000"
[ -s "$BASE/data/run/spoof.core.list" ] && ok "生成 spoof.core.list 清单" || bad "未生成 spoof.core.list"
[ -s "$BASE/data/run/spoof.noncore.list" ] && ok "生成 spoof.noncore.list 清单" || bad "未生成 spoof.noncore.list"
printf '46000\n' >"$ROOT/sys/class/power_supply/battery/temp"
printf '46000\n' >"$(z thermal_zone0)/temp"
sleep 7
chk "hot_cutoff 按清单撤销 fallback/noncore 挂载 bms=34500" "$(val "$(z thermal_zone7)/temp")" "34500"
[ ! -e "$BASE/data/run/spoof.core.list" ] && ok "撤销后清理 spoof.core.list" || bad "未清理 spoof.core.list"
[ ! -e "$BASE/data/run/spoof.noncore.list" ] && ok "撤销后清理 spoof.noncore.list" || bad "未清理 spoof.noncore.list"
sleep 6
chk "hot_cutoff 期间不重挂 bms=34500" "$(val "$(z thermal_zone7)/temp")" "34500"
daemon_stop

# 31b. noncore 排除 pa 及 is_hot_load 热源（含非 board 命名热源）
setup
state static 30 off 30
mkz thermal_zone8 wlan_tz 47000
mkz thermal_zone9 foo-pa  48000
screen_on
daemon_start
sleep 4
chk "pa 不被 noncore 伪装"             "$(val "$(z thermal_zone4)/temp")" "39000"
chk "wlan_tz(热源) 不被 noncore 伪装"  "$(val "$(z thermal_zone8)/temp")" "47000"
chk "foo-pa(热源) 不被 noncore 伪装"   "$(val "$(z thermal_zone9)/temp")" "48000"
chk "bms 仍被 noncore 伪装"            "$(val "$(z thermal_zone7)/temp")" "30000"
daemon_stop

# 31c. vusb < 4V 静默跳过不写 ufcs.soft/日志，升压后立即接管 + uf_release 写回原值
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs" \
         "$ROOT/sys/class/oplus_mms/pps" \
         "$ROOT/sys/class/oplus_mms/vooc" \
         "$ROOT/sys/class/oplus_mms/pd"
for _mp in ufcs pps vooc pd; do
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/item_id"
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/data"
done
printf '1\n'       >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '0\n'       >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '7600000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
screen_on
daemon_start
sleep 4
chk "vusb<4V 不接管 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
[ ! -f "$BASE/data/run/ufcs.soft" ] && ok "vusb<4V 不写 ufcs.soft" || bad "vusb<4V 误写 ufcs.soft"
nhas "vusb<4V 静默跳过不写退避日志" "UFCS 票值" "$BASE/data/log.txt"
printf '8850000\n' >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '1500000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
sleep 4
chk "vusb 恢复 8.85V 后不被退避阻塞立即接管" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
daemon_stop
chk "uf_release 退出归零 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
chk "uf_release 恢复原票值 1500000" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_val")" "1500000"

# 31d. unknown 协议抖动容忍 2 拍，但期间仍必须响应 ufcs_t 超温熔断
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs" \
         "$ROOT/sys/class/oplus_mms/pps" \
         "$ROOT/sys/class/oplus_mms/vooc" \
         "$ROOT/sys/class/oplus_mms/pd"
for _mp in ufcs pps vooc pd; do
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/item_id"
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/data"
done
printf '1\n'       >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '1500000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '8850000\n' >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '7600000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf '34000\n'   >"$ROOT/sys/class/power_supply/battery/temp"
screen_on
daemon_start
sleep 4
chk "unknown 测试前置接管 force_active=1" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
printf '0\n'       >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '0\n'       >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
printf 'Unknown\n' >"$ROOT/sys/class/power_supply/usb/type"
sleep 2
[ -f "$BASE/data/run/ufcs.lease" ] && ok "unknown 短暂抖动保持租约" || bad "unknown 首拍即误交还"
printf '43000\n'   >"$ROOT/sys/class/power_supply/battery/temp"
sleep 4
[ ! -f "$BASE/data/run/ufcs.lease" ] && ok "unknown 抖动期间超温立即交还" || bad "unknown 抖动绕过了 ufcs_t 温控"
[ -f "$BASE/data/run/ufcs.cool" ] && ok "超温交还写入 ufcs.cool" || bad "超温交还未写 ufcs.cool"
has "超温交还记电池温度" "UFCS 交还：电池 43℃" "$BASE/data/log.txt"
daemon_stop

# 31e. 14000µA 涓流在 µA 驱动（raw_imax>=100000）上不误放大为 14A/70W
setup
state static 30
printf 'Charging\n' >"$ROOT/sys/class/power_supply/battery/status"
printf '1\n'        >"$ROOT/sys/class/power_supply/usb/online"
printf '5000000\n'  >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '2000000\n'  >"$ROOT/sys/class/power_supply/usb/current_max"
printf '14000\n'    >"$ROOT/sys/class/power_supply/usb/current_now"
out=$(run chg)
echo "$out" | grep -q 'iusb=0.01A' && ok "14000µA 涓流不误放大（iusb=0.01A）" || bad "14000µA 误放大：$out"
echo "$out" | grep -q 'pin=0.1W'   && ok "14000µA 功率不误放大（pin=0.1W）"  || bad "14000µA 功率误放大：$out"

# 31f. pwr_drop_watch 2 秒切片记录 掉功率 / 输入降档 / 功率恢复
setup
state static 30
sed -i 's/^log_level=.*/log_level=2/' "$BASE/data/state.conf"
printf 'Charging\n'   >"$ROOT/sys/class/power_supply/battery/status"
printf '9000000\n'    >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '4200000\n'    >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf -- '-5000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
screen_on
daemon_start
sleep 3
printf '5100000\n'    >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf -- '-500000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
sleep 4
has "pwr_drop_watch 记录输入降档" "W \[charge\] 输入降档：9V → 5V" "$BASE/data/log.txt"
has "pwr_drop_watch 记录掉功率"   "W \[charge\] 掉功率：" "$BASE/data/log.txt"
printf -- '-4000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
sleep 4
has "pwr_drop_watch 记录功率恢复" "I \[charge\] 功率恢复：" "$BASE/data/log.txt"
daemon_stop

echo "[32] v3.1.27 C 侧回归：emul_ok / cur.unit / ufcs.unit / 立即放 scr / 相对掉功率 / .real"
# 32a. shell-temp 未压住时 sensor[7] emul_ok=0（不报假成功）
setup
rm -f "$(z thermal_zone1)/emul_temp"
state static 25
printf '38000\n' >"$(z thermal_zone1)/temp"
screen_on
run sensor >/dev/null
if [ -f "$BASE/data/run/sensor" ]; then
    set -- $(cat "$BASE/data/run/sensor")
    chk "C: 壳温未压住时 sensor[7] emul_ok=0" "${7:-}" "0"
else
    bad "C: sensor 未生成"
fi

# 32b. Discharging 8000uA 不误放大 + cur.unit=ua 持久化
setup
state static 30
printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
printf '8000\n'        >"$ROOT/sys/class/power_supply/battery/current_now"
out=$(run chg)
echo "$out" | grep -q 'ibat=8mA' && ok "C: Discharging 8000uA 不误放大 (ibat=8mA)" || bad "C: Discharging 8000uA 误放大: $out"

printf 'Charging\n'    >"$ROOT/sys/class/power_supply/battery/status"
printf -- '-6000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
run chg >/dev/null
chk "C: 大电流锁定 cur.unit=ua" "$(tr -d ' \r\n' <"$BASE/data/cur.unit" 2>/dev/null)" "ua"
printf '8000\n'        >"$ROOT/sys/class/power_supply/battery/current_now"
out=$(run chg)
echo "$out" | grep -q 'ibat=8mA' && ok "C: 锁定 cur.unit=ua 后 Charging 8000uA 仍保持 ibat=8mA" || bad "C: 锁定 cur.unit 后误放大: $out"

# 32c. ufcs.unit 持久化 + uf_engage 立即清理 scr.orig
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs" \
         "$ROOT/sys/class/oplus_mms/pps" \
         "$ROOT/sys/class/oplus_mms/vooc" \
         "$ROOT/sys/class/oplus_mms/pd"
for _mp in ufcs pps vooc pd; do
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/item_id"
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/data"
done
printf '1\n'       >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '1500000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '8850000\n' >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '7600000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf '%s/sys/class/power_supply/battery/constant_charge_current_max|2000000\n' "$ROOT" >"$BASE/data/run/scr.orig"
screen_on
daemon_start
sleep 4
chk "C: ufcs.unit 持久化为 ua" "$(tr -d ' \r\n' <"$BASE/data/ufcs.unit" 2>/dev/null)" "ua"
[ ! -f "$BASE/data/run/scr.orig" ] && ok "C: uf_engage 立即清理 scr.orig" || bad "C: uf_engage 未立即清理 scr.orig"
daemon_stop

# 32d. pwr_drop_watch 相对折半（~25W->~10W ≥4W）与 vote/fcc/lease 详情
setup
state static 30
sed -i 's/^log_level=.*/log_level=2/' "$BASE/data/state.conf"
printf 'Charging\n'   >"$ROOT/sys/class/power_supply/battery/status"
printf '9000000\n'    >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '4200000\n'    >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf -- '-6000000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
screen_on
daemon_start
sleep 3
printf '5100000\n'    >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf -- '-2400000\n' >"$ROOT/sys/class/power_supply/battery/current_now"
sleep 4
has "C: 相对折半掉功率 (~25W->~10W) 触发" "W \[charge\] 掉功率：" "$BASE/data/log.txt"
has "C: 掉功率日志含 vote/fcc/lease 详情" "vote=.*fcc=.*lease=" "$BASE/data/log.txt"
daemon_stop

# 32e. spoof_one 落盘 <zone>.real 缓存真值并在退出后清理
setup
state static 30 42
screen_on
daemon_start
sleep 4
[ -f "$BASE/data/run/thermal_zone2.real" ] && ok "C: spoof_one 落盘 thermal_zone2.real" || bad "C: 未落盘 thermal_zone2.real"
chk "C: thermal_zone2.real 缓存挂前真值 45" "$(tr -d ' \r\n' <"$BASE/data/run/thermal_zone2.real" 2>/dev/null)" "45"
daemon_stop
[ ! -e "$BASE/data/run/thermal_zone2.real" ] && ok "C: 停服清理 thermal_zone2.real" || bad "C: 未清理 thermal_zone2.real"

echo "[33] v3.1.28 C 侧回归：电压红线 OVP / SIGHUP 重载不退出 / 删 state.conf 回默认"
# 33a. 单芯硬线 4620mV 触发锁存 + 撤 UFCS 票 + 拔线解锁
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs" \
         "$ROOT/sys/class/oplus_mms/pps" \
         "$ROOT/sys/class/oplus_mms/vooc" \
         "$ROOT/sys/class/oplus_mms/pd"
for _mp in ufcs pps vooc pd; do
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/item_id"
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/data"
done
printf '1\n'       >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '1500000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '1\n'       >"$ROOT/sys/class/power_supply/usb/online"
printf '8850000\n' >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '4620000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
screen_on
daemon_start
sleep 5
[ -f "$BASE/data/run/ovp.hold" ] && ok "C: 单芯 4620mV 触发 ovp.hold" || bad "C: ovp.hold 未触发"
chk "C: ovp.hold 记录 hard" "$(cut -d'|' -f3 "$BASE/data/run/ovp.hold" 2>/dev/null)" "hard"
chk "C: OVP 撤票 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
[ ! -f "$BASE/data/run/ufcs.lease" ] && ok "C: OVP 锁存期间未重夺 ufcs.lease" || bad "C: OVP 锁存期间误重夺票"

printf 'Discharging\n' >"$ROOT/sys/class/power_supply/battery/status"
printf '0\n'           >"$ROOT/sys/class/power_supply/usb/online"
printf '0\n'           >"$ROOT/sys/class/power_supply/usb/voltage_now"
sleep 4
[ ! -f "$BASE/data/run/ovp.hold" ] && ok "C: 拔线后清掉 ovp.hold" || bad "C: 拔线后 ovp.hold 残留"
daemon_stop

# 33b. 2S 折算（8300/6000 不触发，9200 连两拍 soft 触发）与 ovp_guard=0 关闭
setup
state static 30
printf 'cells_mode=2\n' >>"$BASE/data/state.conf"
printf '1\n'        >"$ROOT/sys/class/power_supply/usb/online"
printf '6000000\n'  >"$ROOT/sys/class/power_supply/battery/voltage_now"
daemon_start
sleep 4
[ ! -f "$BASE/data/run/ovp.hold" ] && ok "C: 2S 6000mV 边界不误触发" || bad "C: 2S 6000mV 误触发"
printf '8300000\n'  >"$ROOT/sys/class/power_supply/battery/voltage_now"
sleep 4
[ ! -f "$BASE/data/run/ovp.hold" ] && ok "C: 2S 8300mV 不触发" || bad "C: 2S 8300mV 误触发"
printf '9200000\n'  >"$ROOT/sys/class/power_supply/battery/voltage_now"
sleep 5
[ -f "$BASE/data/run/ovp.hold" ] && ok "C: 2S 9200mV (4600/芯) 触发 ovp.hold" || bad "C: 2S 9200mV 未触发"
chk "C: 2S 触发记 soft" "$(cut -d'|' -f3 "$BASE/data/run/ovp.hold" 2>/dev/null)" "soft"
daemon_stop

setup
state static 30
printf 'ovp_guard=0\n' >>"$BASE/data/state.conf"
printf '1\n'        >"$ROOT/sys/class/power_supply/usb/online"
printf '4620000\n'  >"$ROOT/sys/class/power_supply/battery/voltage_now"
daemon_start
sleep 4
[ ! -f "$BASE/data/run/ovp.hold" ] && ok "C: ovp_guard=0 时不触发" || bad "C: ovp_guard=0 仍触发"
daemon_stop

# 33c. SIGHUP 重载不杀守护 + 删 state.conf 后回默认值
setup
state static 25
screen_on
daemon_start
sleep 3
_pid=$(cat "$BASE/data/run/daemon.pid" 2>/dev/null)
kill -HUP "$_pid" 2>/dev/null
sleep 2
if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
    ok "C: SIGHUP 后守护进程保持存活"
else
    bad "C: SIGHUP 误杀守护 (pid=${_pid:-?})"
fi
has  "C: SIGHUP 记重载日志" "收到重载信号" "$BASE/data/log.txt"
nhas "C: SIGHUP 未触发守护退出" "守护已停止" "$BASE/data/log.txt"

rm -f "$BASE/data/state.conf"
kill -HUP "$_pid" 2>/dev/null
sleep 3
set -- $(cat "$BASE/data/run/sensor" 2>/dev/null)
chk "C: 删 state.conf 后 conf_load 恢复默认 mode=off" "${6:-}" "off"
daemon_stop

echo "[34] v3.1.29 C 侧对等回归：OVP 释放/阻断 FCC / tech 14-15-16 / unlock 回读与 20s 观测 / odd 归因 / normal_current_now 沉底"
# 34a. OVP 触发调用 scr_release 且锁存期间 scr_tick 不再写回 FCC
setup
rm -rf "$ROOT/sys/module/oplus_chg"
state static 30
FCC="$ROOT/sys/class/power_supply/battery/constant_charge_current_max"
printf '1\n'       >"$ROOT/sys/class/power_supply/usb/online"
printf '4200000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
screen_off
run sensor >/dev/null
chk "C: OVP 联动前置息屏学到 3A 基准" "$(val "$BASE/data/run/fcc.norm")" "3000"
printf '2000000\n' >"$FCC"
screen_on
daemon_start
sleep 4
chk "C: OVP 前亮屏快充顶回 3A" "$(val "$FCC")" "3000000"
[ -f "$BASE/data/run/scr.orig" ] && ok "C: OVP 前存在 scr.orig" || bad "C: OVP 前缺少 scr.orig"
printf '4620000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
sleep 4
[ -f "$BASE/data/run/ovp.hold" ] && ok "C: 4620mV 触发 ovp.hold" || bad "C: 4620mV 未触发 ovp.hold"
chk "C: ovp_fire 联动 scr_release 还原 FCC=2A" "$(val "$FCC")" "2000000"
[ ! -f "$BASE/data/run/scr.orig" ] && ok "C: ovp_fire 清理 scr.orig" || bad "C: ovp_fire 未清理 scr.orig"
sleep 6
chk "C: ovp.hold 锁存期间 scr_tick 不再重推 FCC" "$(val "$FCC")" "2000000"
daemon_stop

# 34b. charge_technology 映射：14->vooc(不接管), 15->ufcs(接管), 16->pd(不接管/交还)
setup
state charge 30
rm -rf "$ROOT/sys/class/oplus_mms"
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR"
printf '1500000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '8850000\n' >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '7600000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf 'USB_DCP\n' >"$ROOT/sys/class/power_supply/usb/type"
printf '14\n'      >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
screen_on
daemon_start
sleep 4
chk "C: tech=14(SVOOC) 不接管 UFCS force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
[ ! -f "$BASE/data/run/ufcs.lease" ] && ok "C: tech=14 无 ufcs.lease" || bad "C: tech=14 误写 ufcs.lease"
printf '15\n' >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
sleep 4
chk "C: tech=15(UFCS) 自动接管 force_active=1" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
[ -f "$BASE/data/run/ufcs.lease" ] && ok "C: tech=15 落盘 ufcs.lease" || bad "C: tech=15 未落盘 ufcs.lease"
printf '16\n' >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
sleep 4
chk "C: tech=16(PD) 立即交还 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
[ ! -f "$BASE/data/run/ufcs.lease" ] && ok "C: tech=16 清理 ufcs.lease" || bad "C: tech=16 未清理 ufcs.lease"
has "C: tech=16 交还日志记录 PD(tech=16)" "协议转为 PD(tech=16)" "$BASE/data/log.txt"
printf '15\n' >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
sleep 4
chk "C: 切回 tech=15 重新接管 force_active=1" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
printf '14\n' >"$ROOT/sys/class/oplus_chg/battery/charge_technology"
sleep 4
chk "C: 切回 tech=14(SVOOC) 立即交还 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
has "C: tech=14 交还日志记录 VOOC(tech=14)" "协议转为 VOOC(tech=14)" "$BASE/data/log.txt"
daemon_stop

# 34c. unlock_tick：未充电跳过、充电写 0 + 回读校验 + 20s 单调 uptime 功率观测
setup
state charge 30
printf 'chg_unlock=1\n' >>"$BASE/data/state.conf"
printf 'Discharging\n'  >"$ROOT/sys/class/power_supply/battery/status"
printf '1\n'            >"$ROOT/sys/class/power_supply/battery/thermal_charging"
screen_on
daemon_start
sleep 4
chk "C: Discharging 时 unlock_tick 跳过不写 0" "$(val "$ROOT/sys/class/power_supply/battery/thermal_charging")" "1"
daemon_stop

setup
state charge 30
printf 'chg_unlock=1\n'  >>"$BASE/data/state.conf"
printf 'Charging\n'      >"$ROOT/sys/class/power_supply/battery/status"
printf '1\n'             >"$ROOT/sys/class/power_supply/battery/thermal_charging"
printf '4219000\n'       >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf -- '-2000000\n'   >"$ROOT/sys/class/power_supply/battery/current_now"
printf '1234.56 900.0\n' >"$ROOT/proc/uptime"
screen_on
daemon_start
sleep 4
chk "C: Charging 时 unlock_tick 写 0 并回读生效" "$(val "$ROOT/sys/class/power_supply/battery/thermal_charging")" "0"
[ -s "$BASE/data/run/unlock.orig" ] && ok "C: unlock_tick 备份原值到 unlock.orig" || bad "C: 缺少 unlock.orig"
has "C: unlock_tick 记录写 0 日志" "阶梯解锁：1 个节点写 0" "$BASE/data/log.txt"
printf '1260.00 900.0\n' >"$ROOT/proc/uptime"
sleep 6
has "C: unlock_tick 20s 功率无变化记 W" "写 0 后功率没变化" "$BASE/data/log.txt"
chk "C: unlock_tick 功率无变化不回退节点" "$(val "$ROOT/sys/class/power_supply/battery/thermal_charging")" "0"
daemon_stop

# 34d. cool_down 只读 odd 归因（cool_down > 0 且 |ibat| > 2.5A）
setup
state static 30
printf '30000\n'        >"$(z thermal_zone1)/temp"
printf '10\n'           >"$ROOT/sys/class/oplus_chg/battery/cool_down"
printf -- '-4000000\n'  >"$ROOT/sys/class/power_supply/battery/current_now"
screen_on
run sensor >/dev/null
chk "C: odd 场景 cool_down 严格只读（保持 10）" "$(val "$ROOT/sys/class/oplus_chg/battery/cool_down")" "10"
has "C: |ibat|>2.5A 且壳温压住归因 odd" "cool=10 cause=odd " "$BASE/data/log.txt"
has "C: odd 记录节点语义不符提示" "电池电流仍 ≥2.5A，按设计不介入" "$BASE/data/log.txt"

# 34e. normal_current_now 沉底于 charge_control_limit 之后
setup
rm -rf "$ROOT/sys/module/oplus_chg"
rm -f "$ROOT/sys/class/power_supply/battery/constant_charge_current_max" \
      "$ROOT/sys/class/power_supply/battery/current_max" \
      "$ROOT/sys/class/oplus_chg/battery/bcc_current" \
      "$ROOT/sys/class/oplus_chg/battery/bcc_max"
printf '3000000\n' >"$ROOT/sys/class/power_supply/battery/charge_control_limit"
printf '2800\n'    >"$ROOT/sys/class/oplus_chg/battery/normal_current_now"
state static 30
screen_off
run sensor >/dev/null
case "$(val "$BASE/data/run/fcc.node")" in
    *charge_control_limit) ok "C: normal_current_now 沉底，优先选 charge_control_limit" ;;
    *) bad "C: FCC 节点优先级错：$(val "$BASE/data/run/fcc.node")" ;;
esac

# ============================================================ 35. v3.1.31 C 侧回归
echo "[35] v3.1.31 C 侧回归：>=70% 不接管 / 逼近红线急降 1500 与温和交还"
setup
state charge 30
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs" \
         "$ROOT/sys/class/oplus_mms/pps" \
         "$ROOT/sys/class/oplus_mms/vooc" \
         "$ROOT/sys/class/oplus_mms/pd"
for _mp in ufcs pps vooc pd; do
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/item_id"
    printf '0\n' >"$ROOT/sys/class/oplus_mms/$_mp/data"
done
printf '1\n'       >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '4000000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '4150000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf '70\n'      >"$ROOT/sys/class/power_supply/battery/capacity"
screen_on
daemon_start
sleep 4
chk "C: capacity=70 不接管 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
[ ! -f "$BASE/data/run/ufcs.lease" ] && ok "C: capacity=70 无 ufcs.lease" || bad "C: capacity=70 误写 ufcs.lease"
printf '69\n'      >"$ROOT/sys/class/power_supply/battery/capacity"
sleep 4
chk "C: capacity=69 接管 force_active=1" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "1"
printf '4520000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
sleep 4
has "C: 超目标 120mV 触发急压 1500mA 日志" "UFCS 逼近红线：端电压 4520mV，票值压到 1500mA" "$BASE/data/log.txt"
chk "C: 超目标 120mV 票值压至 <=1500000µA" "$([ "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_val")" -le 1500000 ] && echo 1 || echo 0)" "1"
[ -f "$BASE/data/run/ufcs.lease" ] && ok "C: 急压后仍保留 ufcs.lease" || bad "C: 急压后误释放 ufcs.lease"
printf '4540000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
sleep 4
chk "C: ovp_mv-35 温和交还 force_active=0" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
[ ! -f "$BASE/data/run/ufcs.lease" ] && ok "C: 温和交还清理 ufcs.lease" || bad "C: 温和交还残留 ufcs.lease"
[ ! -f "$BASE/data/run/ovp.hold" ] && ok "C: 温和交还写 ufcs.cool 不写 ovp.hold" || bad "C: 温和交还误写 ovp.hold"
chk "C: 温和交还写入 60s 冷却" "$(awk '{print $2}' "$BASE/data/run/ufcs.cool" 2>/dev/null)" "60"
daemon_stop

# ============================================================ 36. v3.1.32 C 侧回归
echo "[36] v3.1.32 C 侧回归：Charging -> Full 快照标签为 充满"
setup
state charge 30
printf 'Charging\n' >"$ROOT/sys/class/power_supply/battery/status"
daemon_start
sleep 3
printf 'Full\n' >"$ROOT/sys/class/power_supply/battery/status"
sleep 3
has "C: status=Full 日志标签为充满" "\\[chg\\] 充满 " "$BASE/data/log.txt"
nhas "C: status=Full 不再误记为插电" "\\[chg\\] 插电 .*status=Full" "$BASE/data/log.txt"
daemon_stop

# ============================================================ 37. v3.1.33 C 侧回归
echo "[37] v3.1.33 C 侧回归：batt_stop/batt_stop_chg 3℃ 滞回 / fail-closed 失读撤销 / POWER_SUPPLY_TEMP / ufcs_t<=55"
# 37a. charge 自动电池伪装：默认 batt_stop_chg=40℃（0 被拒绝回退 40℃）+ 3℃ 滞回（38℃ 保持撤销，37℃ 恢复）
setup
state charge 30
printf 'batt_stop_chg=0\n' >>"$BASE/data/state.conf"
printf '36000\n' >"$ROOT/sys/class/power_supply/battery/temp"
printf '36000\n' >"$(z thermal_zone0)/temp"
screen_on
daemon_start
sleep 6
chk "C: charge 模式 36℃ 自动伪装电池温区 30℃" "$(val "$(z thermal_zone0)/temp")" "30000"
printf '40000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "C: batt_stop_chg=0 被拒绝(回退40℃)，40℃ 撤销伪装" "$(val "$(z thermal_zone0)/temp")" "36000"
has "C: charge 电池伪装熔断记 W [thermal]" "W \\[thermal\\] .*充电电池伪装熔断：真实 40℃ ≥ 40℃" "$BASE/data/log.txt"
printf '38000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "C: 38℃ 仍在 3℃ 滞回区间，保持撤销" "$(val "$(z thermal_zone0)/temp")" "36000"
printf '37000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "C: 降至 37℃ (40-3) 重新恢复电池伪装 30℃" "$(val "$(z thermal_zone0)/temp")" "30000"
daemon_stop

# 37b. 手动 batt_spoof=30：batt_stop=0 被拒绝回退 44℃，44℃ 熔断 + 3℃ 滞回（42℃ 保持撤销，41℃ 恢复）
setup
state static 30
printf 'batt_spoof=30\n' >>"$BASE/data/state.conf"
printf 'batt_stop=0\n'   >>"$BASE/data/state.conf"
printf '36000\n' >"$ROOT/sys/class/power_supply/battery/temp"
printf '36000\n' >"$(z thermal_zone0)/temp"
screen_on
daemon_start
sleep 6
chk "C: 手动 batt_spoof=30 在 36℃ 生效" "$(val "$(z thermal_zone0)/temp")" "30000"
printf '44000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "C: batt_stop=0 被拒绝(回退44℃)，44℃ 撤销伪装" "$(val "$(z thermal_zone0)/temp")" "36000"
has "C: 手动电池伪装熔断记 W [thermal]" "W \\[thermal\\] .*电池伪装熔断：真实 44℃ ≥ 44℃" "$BASE/data/log.txt"
printf '42000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "C: 42℃ 仍在 3℃ 滞回区间，保持撤销" "$(val "$(z thermal_zone0)/temp")" "36000"
printf '41000\n' >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "C: 降至 41℃ (44-3) 重新恢复手动电池伪装 30℃" "$(val "$(z thermal_zone0)/temp")" "30000"
daemon_stop

# 37c. 电池温度不可读（空文件/缺失）立即撤销在位电池伪装（fail-closed）且仅告警一次
setup
state charge 30
printf '36000\n' >"$ROOT/sys/class/power_supply/battery/temp"
printf '36000\n' >"$(z thermal_zone0)/temp"
screen_on
daemon_start
sleep 6
chk "C: fail-closed 前置 charge 自动电池伪装在位" "$(val "$(z thermal_zone0)/temp")" "30000"
: >"$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "C: charge 电池温度不可读立即撤销伪装" "$(val "$(z thermal_zone0)/temp")" "36000"
has "C: charge 失读撤销记 W [thermal]" "W \\[thermal\\] .*充电电池伪装：电池真实温度不可读" "$BASE/data/log.txt"
sleep 6
_fc_cnt=$(grep -ac "充电电池伪装：电池真实温度不可读" "$BASE/data/log.txt")
chk "C: charge 持续失读仅告警一次不刷屏" "$_fc_cnt" "1"
daemon_stop

setup
state static 30
printf 'batt_spoof=30\n' >>"$BASE/data/state.conf"
printf '36000\n' >"$ROOT/sys/class/power_supply/battery/temp"
printf '36000\n' >"$(z thermal_zone0)/temp"
screen_on
daemon_start
sleep 6
chk "C: fail-closed 前置手动 batt_spoof=30 在位" "$(val "$(z thermal_zone0)/temp")" "30000"
rm -f "$ROOT/sys/class/power_supply/battery/temp"
sleep 7
chk "C: 手动模式电池温度文件缺失立即撤销伪装" "$(val "$(z thermal_zone0)/temp")" "36000"
has "C: 手动模式失读撤销记 W [thermal]" "W \\[thermal\\] .*电池伪装：电池真实温度不可读" "$BASE/data/log.txt"
daemon_stop

# 37d. uevent 解析 POWER_SUPPLY_TEMP=350 与 TEMP=360
setup
state static 30
rm -rf "$(z thermal_zone0)"
rm -f "$ROOT/sys/class/power_supply/battery/temp"
printf 'POWER_SUPPLY_NAME=battery\nPOWER_SUPPLY_TEMP=350\n' >"$ROOT/sys/class/power_supply/battery/uevent"
out=$(run once)
echo "$out" | grep -q 'real=35' && ok "C: uevent POWER_SUPPLY_TEMP=350 读作 35℃" || bad "C: POWER_SUPPLY_TEMP 解析错：$out"
printf 'TEMP=360\n' >"$ROOT/sys/class/power_supply/battery/uevent"
out=$(run once)
echo "$out" | grep -q 'real=36' && ok "C: uevent TEMP=360 读作 36℃" || bad "C: TEMP 解析错：$out"

# 37e. ufcs_t 上界收紧至 55℃（60 超界回退 42℃）
setup
state charge 30
printf 'ufcs_t=60\n' >>"$BASE/data/state.conf"
mkdir -p "$ROOT/proc/oplus-votable/UFCS_CURR" \
         "$ROOT/sys/class/oplus_mms/ufcs"
printf '0\n'       >"$ROOT/sys/class/oplus_mms/ufcs/item_id"
printf '1\n'       >"$ROOT/sys/class/oplus_mms/ufcs/data"
printf '1500000\n' >"$ROOT/proc/oplus-votable/UFCS_CURR/force_val"
printf '0\n'       >"$ROOT/proc/oplus-votable/UFCS_CURR/force_active"
printf '8850000\n' >"$ROOT/sys/class/power_supply/usb/voltage_now"
printf '7600000\n' >"$ROOT/sys/class/power_supply/battery/voltage_now"
printf '43000\n'   >"$ROOT/sys/class/power_supply/battery/temp"
screen_on
daemon_start
sleep 4
chk "C: ufcs_t=60 超界回退 42℃，43℃ 不接管 UFCS" "$(val "$ROOT/proc/oplus-votable/UFCS_CURR/force_active")" "0"
daemon_stop

echo
echo "结果：通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
