#!/system/bin/sh
# Quick Charge (QC) — GPLv3 开源免费

[ -n "$MODDIR" ] || MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd)

SD_DATA="${SD_DATA:-/data/adb/quickcharge}"
case "$SD_DATA" in
    ""|/|/data|/data/adb|/data/adb/) SD_DATA=/data/adb/quickcharge ;;
esac

SD_STATE="$SD_DATA/state.conf"
SD_LOG="$SD_DATA/log.txt"
SD_LOG_UP="$SD_DATA/log.up"

# read 内建读到的是原样字节，节点若带 CR 需要去掉。
# 只在加载时展开一次，避免热路径里再 fork。
SD_CR=$(printf '\r')
SD_OLD="$SD_DATA/log.old.txt"
SD_MOUNTS="$SD_DATA/mounts.list"
SD_BACKUP="$SD_DATA/backup"
SD_RUN="$SD_DATA/run"
SD_SPOOF_DIR="${SD_SPOOF_DIR:-}"
SD_SPOOF_DEF="${SD_SPOOF_DEF:-/dev/qc}"
SD_SPOOF_FLAG="$SD_RUN/spoof.pending"
SD_PWR_HIST="$SD_RUN/power.hist"
SD_BUILT="$SD_DATA/built.id"
SD_PS="${SD_PS:-/sys/class/power_supply}"
SD_SHELL_TEMP="${SD_SHELL_TEMP:-/proc/shell-temp}"
SD_BL="${SD_BL:-/sys/class/backlight}"
SD_FB="${SD_FB:-/sys/class/graphics/fb0/blank}"
SD_OPLUS_CHG="${SD_OPLUS_CHG:-/sys/class/oplus_chg/battery}"
SD_OPLUS_USB="${SD_OPLUS_USB:-${SD_OPLUS_CHG%/*}/usb}"
SD_MTK_CMD="${SD_MTK_CMD:-/proc/mtk_battery_cmd}"
SD_VOTABLE="${SD_VOTABLE:-/proc/oplus-votable}"
SD_MMS="${SD_MMS:-${SD_OPLUS_MMS:-/sys/class/oplus_mms}}"

SD_OVERRIDES="$MODDIR/files"
if mkdir -p "$SD_OVERRIDES/.wtest" 2>/dev/null; then
    rmdir "$SD_OVERRIDES/.wtest" 2>/dev/null
else
    SD_OVERRIDES="$SD_DATA/overrides"
fi

for _d in "$SD_DATA" "$SD_BACKUP" "$SD_RUN" "$SD_OVERRIDES"; do
    [ -d "$_d" ] || mkdir -p "$_d" 2>/dev/null
done

[ -n "${SD_ZONE_GLOB:-}" ] || SD_ZONE_GLOB=/sys/class/thermal/thermal_zone*

_sd_lv=0
_sd_rot=0

# 日志分级（log_level）：
#   0 关闭：只有 E 落盘，其余一律不写
#   2 开启（详细，默认）：记录事件、充电快照与现场（历史 1/3/4 加载时归一为 2）
_sd_emit() {
    local lv="$1" tag="$2" need plv
    shift 2
    plv=$lv
    case "$lv" in
        E) need=0 ;;               # 错误：关闭状态下也留一条
        W) need=1 ;;               # 告警：事件级起
        S) need=2; plv=I ;;        # 现场快照：详细级起，日志里仍显示为 I
        D) need=3 ;;               # 逐轮细节：调试级
        *) need=1 ;;               # I：事件
    esac
    [ "$_sd_lv" -ge "$need" ] || return 0
    printf '%s %s [%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$plv" "$tag" "$*" 2>/dev/null >>"$SD_LOG"
    [ -n "${SD_VERBOSE:-}" ] && printf '%s [%s] %s\n' "$plv" "$tag" "$*"

    _sd_rot=$((_sd_rot + 1))
    if [ $((_sd_rot & 63)) -eq 0 ] && [ "$(wc -c 2>/dev/null <"$SD_LOG" || echo 0)" -gt 524288 ]; then
        mv -f "$SD_LOG" "$SD_OLD" 2>/dev/null
    fi
    return 0
}


# 充电快照在 2 级是 S（现场），1 级降成 I。用户默认就是 1 级，把「插电/停充/
# 每 10 分钟」锁在 2 级，等于每份功率反馈的日志里都没有功率 —— 3.1.13 的 PLG110
# 那份日志 [chg] 计 0 条，连「在不在充」都判不了，就是这么来的。
_sd_chg_emit() {
    if [ "${_sd_lv:-0}" -ge 2 ]; then _sd_emit S chg "$1"; else _sd_emit I chg "$1"; fi
}

sd_dbg()  { _sd_emit D "$@"; }
sd_info() { _sd_emit I "$@"; }
sd_warn() { _sd_emit W "$@"; }
sd_err()  { _sd_emit E "$@"; }

# 代码指纹：md5 前 8 位 @ mtime。3.1.13 那次「包是对的、跑的不是包里那份」
# 只能靠 3 秒节拍反推出来，把指纹写进启动日志，下次一眼可查。
sd_file_sum() {
    local f="$1" h="" m=""
    [ -f "$f" ] || { printf '缺失'; return 0; }
    h=$(md5sum "$f" 2>/dev/null | cut -c1-8)
    [ -n "$h" ] || h=$(cksum "$f" 2>/dev/null | awk '{printf "%08x", $1}')
    m=$(date -r "$f" '+%m-%d %H:%M' 2>/dev/null)
    [ -n "$m" ] || m=$(stat -c %y "$f" 2>/dev/null | cut -c6-16)
    printf '%s@%s' "${h:-?}" "${m:-?}"
}

# 一份可比较的代码身份：守护启动时写进 run/daemon.ver，之后随时拿磁盘上的
# 现算值来比。bin/qcmon 也算进去 —— C 包有只重编二进制的版本，光比脚本会漏。
sd_code_ver() {
    local m s
    m="${MODDIR:-${SD_MODDIR:-}}"
    [ -n "$m" ] && [ -f "$m/service.sh" ] || { printf 'unknown'; return 0; }
    s="service.sh=$(sd_file_sum "$m/service.sh") lib/qc.sh=$(sd_file_sum "$m/lib/qc.sh")"
    [ -f "$m/bin/qcmon" ] && s="$s bin/qcmon=$(sd_file_sum "$m/bin/qcmon")"
    printf '%s' "$s"
}

_sd_uptime() {
    local u="" rest=""
    case "${SD_UPTIME:-}" in
        ''|*[!0-9]*) ;;
        *) _sd_rv=$SD_UPTIME; return 0 ;;
    esac
    read -r u rest 2>/dev/null </proc/uptime || u=""
    case "$u" in
        ''|*[!0-9.]*)
            u=$(cat /proc/uptime 2>/dev/null)
            u=${u%% *}
            ;;
    esac
    u=${u%%.*}
    case "$u" in ''|*[!0-9]*) u=0 ;; esac
    _sd_rv=$u
}

_sd_now() {
    local t=""
    t=$(date +%s 2>/dev/null) || t=0
    case "$t" in ''|*[!0-9]*) t=0 ;; esac
    _sd_rv=$t
}

sd_boot_ts() {
    local up now
    _sd_uptime
    up=$_sd_rv
    _sd_now
    now=$_sd_rv
    [ "${now:-0}" -gt 0 ] || { printf '0'; return 0; }
    [ "$up" -gt 0 ] || { printf '0'; return 0; }
    printf '%s' $((now - up))
}

sd_file_mtime() {
    local t
    t=$(stat -c %Y "$1" 2>/dev/null) || t=""
    case "$t" in
        ''|*[!0-9]*) _sd_now; t=$_sd_rv ;;
    esac
    printf '%s' "$t"
}

# 单调时钟（秒），避免开机后 NTP 对时导致墙钟回跳或前跳误判阶段文件新鲜度。
qc_up() {
    _sd_uptime
    printf '%s' "${_sd_rv:-0}"
}

qc_boot_id() {
    if [ -n "${SD_BOOT_ID:-}" ]; then
        printf '%s' "$SD_BOOT_ID"
        return 0
    fi
    local _b=""
    read -r _b 2>/dev/null </proc/sys/kernel/random/boot_id || _b=""
    _b=${_b%% *}
    [ -n "$_b" ] && printf '%s' "$_b"
}

qc_phase_fresh() {
    local f="${1:-$SD_DATA/phase.pfs}" up now f_boot cur_boot
    [ -f "$f" ] || return 1
    f_boot=$(sed -n 's/.*boot=\([^[:space:]]*\).*/\1/p' "$f" 2>/dev/null | head -1)
    if [ -n "$f_boot" ]; then
        cur_boot=$(qc_boot_id)
        if [ -n "$cur_boot" ]; then
            [ "$f_boot" = "$cur_boot" ]
            return $?
        fi
    fi
    up=$(sed -n 's/^up=\([0-9]\{1,\}\).*/\1/p' "$f" 2>/dev/null | head -1)
    [ -n "$up" ] || up=$(sed -n 's/.*[[:space:]]up=\([0-9]\{1,\}\).*/\1/p' "$f" 2>/dev/null | head -1)
    if [ -z "$up" ]; then
        now=$(sd_boot_ts)
        [ "${now:-0}" -gt 0 ] || return 0
        [ "$(sd_file_mtime "$f")" -ge "$now" ]
        return $?
    fi
    now=$(qc_up)
    [ "$now" -ge "$up" ] || return 1
    [ $((now - up)) -le 86400 ] || return 1
    return 0
}


sd_log_reset() {
    rm -f "$SD_LOG" "$SD_OLD" 2>/dev/null
    printf 'up=%s boot=%s\n' "$(qc_up)" "$(qc_boot_id)" >"$SD_LOG_UP" 2>/dev/null
    return 0
}


sd_log_is_current() {
    [ -f "$SD_LOG" ] || return 0
    if [ -f "$SD_LOG_UP" ]; then
        qc_phase_fresh "$SD_LOG_UP"
        return $?
    fi
    local b
    b=$(sd_boot_ts)
    [ "${b:-0}" -gt 0 ] || return 0
    [ "$(sd_file_mtime "$SD_LOG")" -ge "$b" ]
}

# 切换诊断日志开关：只有「开启（详细=2）」和「关闭（0）」两档，其余数字兼容落到 2。
sd_set_log() {
    local v="$1"
    case "$v" in
        0|off|close|关闭) v=0 ;;
        on|1|2|3|4|开|开启|详细) v=2 ;;
        *) printf '用法: level on|off\n'; return 1 ;;
    esac
    if [ "$v" = 0 ]; then
        sd_info log "日志关闭（级别 0）"
        sd_state_set log_level 0 || return 1
        return 0
    fi
    sd_state_set log_level "$v" || return 1
    sd_session log "日志开启 level=$v"
    sd_dump_env
    # C 守护下一拍就会打首帧，shell 再打一条只会在同一秒里重复一遍
    if [ "$v" -ge 1 ] && ! sd_daemon_is_c; then
        sd_chg_snapshot 1
    fi
    return 0
}


sd_session() {
    [ "${_sd_lv:-0}" -ge 1 ] || return 0
    local tag="$1"
    shift
    printf '\n======== %s | %s | pid=%s ========\n' \
        "$(date '+%m-%d %H:%M:%S')" "$tag" "$$" 2>/dev/null >>"$SD_LOG"
    [ "$#" -gt 0 ] && printf '  %s\n' "$*" 2>/dev/null >>"$SD_LOG"
    return 0
}


sd_dump_env() {
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    [ "${_sd_lv:-0}" -ge 1 ] || return 0
    local dev rom kver zones emul sentinel stype stemp _e _sh _emul_n _emul_head
    dev="$(getprop ro.product.odm.manufacturer 2>/dev/null) $(getprop ro.product.model 2>/dev/null)"
    dev=$(printf '%s' "$dev" | sed 's/^ *//; s/ *$//')
    rom=$(getprop ro.build.display.id 2>/dev/null)
    kver=$(uname -r 2>/dev/null)
    sd_zone_scan

    zones=0
    emul=""
    _emul_n=0
    for _e in $_sd_zones; do
        zones=$((zones + 1))
        [ -e "${_e%%:*}/emul_temp" ] || continue
        _emul_n=$((_emul_n + 1))
        [ "$_emul_n" -le 3 ] && emul="$emul $(basename "${_e%%:*}")"
    done
    # 80 个温区名铺一行会把日志冲成几百字符，只留数量和前三个
    _emul_head=""
    [ "$_emul_n" -gt 3 ] && _emul_head="（${emul# } …）"
    [ -e "$SD_SHELL_TEMP" ] && _sh=yes || _sh=no

    sentinel=""
    if sd_pick_sentinel_v; then
        sentinel=$_sd_rv
        stype=$_sd_sent_type
        # 哨兵若正好是被伪装的那块电池温区，直接读 temp 拿到的是伪装值；
        # 走 sd_zone_real_v：伪装中的电池改读电量计，日志才不会把伪装值当成真实温度。
        sd_zone_real_v "$sentinel" && stemp=$_sd_rv
    fi

    _sd_emit I env "device=${dev:-?} rom=${rom:-?} kernel=${kver:-?}"
    local mv cv
    mv=$(sd_prop_get version)
    cv=""
    sd_use_c && cv=$("$MODDIR/bin/qcmon" -v 2>/dev/null | head -1)
    _sd_emit I env "module=${mv:-?} channel=$(sd_channel) daemon=${cv:-shell}"
    # 代码指纹放在 env 里，因为这里是 boot 段每次必跑的。以前它打在 sd_daemon
    # 的启动日志里，而「守护已在运行，跳过」那条分支根本进不到 sd_daemon ——
    # 3.1.14 的 PLG110 日志（装的 3.1.14、跑的是 3.1.11）就是这么被藏的。
    _sd_emit I env "代码指纹 $(sd_code_ver)"
    sd_plat_resolve
    # 「存在/候选」两个数一起给：只写一个数时，启动早期那个 0 会被读成
    # 「这台机器没有电流节点」，3.1.12 的根因报告就是这么误判的。
    local cn ce
    # 候选表必须在本进程里填：sd_curr_nodes 跑在 $(...) 子 shell 里，
    # 它内部 _sd_curr_prepare 填的 _sd_curr_nodes 出了子 shell 就没了。
    # 只把两行顺序调过来没用 —— 3.1.13 的日志一直是 1/0，根因在这里。
    _sd_curr_prepare
    cn=$(sd_curr_nodes 2>/dev/null | wc -l | tr -d ' ')
    ce=$(printf '%s' "$_sd_curr_nodes" | wc -w | tr -d ' ')
    [ "$ce" -gt 0 ] 2>/dev/null || ce=0
    sd_shell_scan
    _sd_emit I env "soc=${_sd_plat}（${_sd_plat_why}） emul=$_emul_n${_emul_head} shell-temp=$_sh shell-zone=$_sd_sh_n charge-nodes=${cn}/${ce}（存在/候选）"
    _sd_curr_ex=$cn
    # 只给数量，"fcc 节点=none" 就是一句没法追查的结论：到底是哪个节点在、
    # cool_down 能不能读，都在下面两行里。
    if [ "$cn" -gt 0 ] 2>/dev/null; then
        # 打全路径：只打文件名的话 battery/current_max 与 usb/current_max 分不开，
        # 而「输入侧节点」与「电池侧节点」正是接管成败的分界线。
        _sd_emit I env "charge nodes 命中=$(sd_curr_nodes 2>/dev/null | tr '\n' ' ')"
    fi
    if sd_cool_node; then
        if sd_read1 "$SD_COOL_NODE"; then
            sd_pwr_cause "$_sd_rv"
            sd_shell_state_get >/dev/null 2>&1
            _sd_emit I env "cool_down=${_sd_rv}（${SD_COOL_NODE}） cause=${_sd_pwr_cause} shell=$(sd_state_get shell_temp 30)/${_sd_sh_st_max:--} why=${_sd_sh_st_why:--}"
        else
            _sd_emit W env "cool_down 节点存在但读不到（${SD_COOL_NODE}）"
        fi
    else
        _sd_emit I env "cool_down=none（本机没有这个节点，不算失败）"
    fi
    if [ -n "$sentinel" ]; then
        _sd_emit I env "sentinel=$(basename "$sentinel") type=${stype:-?} temp=${stemp:-?}℃"
    else
        _sd_emit I env "sentinel=none（未找到电池/主板温度节点，伪装无法工作）"
    fi
    _sd_emit I env "state=$(sd_state_dump)"

    # 覆盖层状态：产物数 / mountinfo 挂载条数 / 注入方式 / 存活三态
    local _ovn _ovm _ovnm _ovalive _mi="${SD_MOUNTINFO:-/proc/self/mountinfo}" _od _mpfx
    _ovn=$(sd_ovr_file_count)
    _od="${SD_OVERRIDES%/}"
    _mpfx="$_od/"
    case "$_od" in /data/*) _mpfx="$_mpfx|/${_od#/data/}/" ;; esac
    _ovm=$(awk -v P="$_mpfx" '
        BEGIN { np = split(P, pf, "|") }
        { i = 0
          for (k = 1; k <= NF; k++) if ($k == "-") { i = k; break }
          if (i > 0) {
              for (j = 1; j <= np; j++) {
                  if (pf[j] != "" && index($4, pf[j]) == 1) { n++; break }
              }
          } }
        END { print n + 0 }' "$_mi" 2>/dev/null)
    case "$_ovm" in ''|*[!0-9]*) _ovm=0 ;; esac
    _ovnm=$(sd_mount_mode)
    qc_overrides_state_fill
    _ovalive=$_qc_mnt_state
    [ "$_ovn" -eq 0 ] && [ "$_ovnm" = bind ] && _ovalive="-"
    _sd_emit I env "overrides=$_ovn mounts=$_ovm nm=$_ovnm alive=$_ovalive(${_qc_mnt_hit:-0}/${_qc_mnt_all:-0}${_qc_mnt_why:+，$_qc_mnt_why})"
    if [ -f "$SD_DATA/phase.pfs" ]; then
        local _pfs _pstep _pb
        qc_phase_fresh "$SD_DATA/phase.pfs" && _pfs=fresh || _pfs=stale
        _pstep=$(sed -n 's/^.*step=\([A-Za-z-]*\).*/\1/p' "$SD_DATA/phase.pfs" 2>/dev/null | head -1)
        _pb=$(qc_boot_id)
        _sd_emit I env "phase=$_pfs（step=${_pstep:-?} boot=${_pb:-?} 产物=$_ovn）"
    fi

    # 下面三行是「一次定位」的关键：协议、屏幕、FCC 三处判定的原始输入。
    # 没有它们，日志里只能看到结论（公有快充 / scr=0 / 写不进去），看不出为什么。
    local et="" ert="" ev="" ec="" vp
    sd_read1 "$SD_OPLUS_USB/type" && et=$_sd_rv || { sd_read1 "$SD_PS/usb/type" && et=$_sd_rv; }
    sd_read1 "$SD_OPLUS_USB/real_type" && ert=$_sd_rv || { sd_read1 "$SD_PS/usb/real_type" && ert=$_sd_rv; }
    for vp in "$SD_OPLUS_CHG/voocchg_ing" "$SD_OPLUS_USB/voocchg_ing" "$SD_PS/battery/voocchg_ing"; do
        sd_read1 "$vp" && { ev=$_sd_rv; break; }
    done
    sd_read1 "$SD_OPLUS_CHG/charge_technology" && ec=$_sd_rv
    _sd_emit I env "usb type=${et:-?} real_type=${ert:-?} voocchg_ing=${ev:-?} tech=${ec:-?}"

    sd_screen_nodes
    _sd_emit I env "screen bl=${SD_BL} 节点=$(printf '%s' "$_sd_bl_nodes" | wc -w | tr -d ' ') fb=${SD_FB}"
    if sd_scr_fcc_node; then
        _sd_emit I env "fcc 节点=${_sd_sf} 目标=$(cat "$SD_FCC_NORM" 2>/dev/null || printf '未学')"
    else
        _sd_emit I env "fcc 节点=none（候选：$(sd_curr_report)）"
    fi
    return 0
}


sd_check() {
    local n=0 ok=0 emul="" sh="" cfg=0 cur="" cells=1 why="" grade="" note=""
    local temp_ok=0 sname="" e z t pt pr ncur=0

    printf '== Quick Charge 适配检查 ==\n'
    printf '模块: v%s · %s / Android %s\n' \
        "$(sd_prop_get version)" \
        "$(getprop ro.soc.model 2>/dev/null || echo '?')" \
        "$(getprop ro.build.version.release 2>/dev/null || echo '?')"

    _sd_scanned=0
    sd_zone_scan
    for e in $_sd_zones; do
        z=${e%%:*}
        n=$((n + 1))
        if _sd_temp_readable "$z"; then
            ok=$((ok + 1))
            if [ -z "$emul" ] && [ -e "$z/emul_temp" ]; then emul=$z; fi
        fi
    done
    if sd_pick_batt_zone_v; then
        sname=${_sd_rv##*/}
    elif sd_batt_temp_v; then
        sname="battery(ps)"
    else
        sd_pick_sentinel_v && sname=${_sd_rv##*/}
    fi
    [ -e "$SD_SHELL_TEMP" ] && sh=yes

    cfg=$(find "$SD_OVERRIDES" -type f 2>/dev/null | wc -l | tr -d ' ')
    [ -n "$cfg" ] || cfg=0
    cur=$(sd_curr_nodes 2>/dev/null)
    [ -n "$cur" ] && ncur=$(printf '%s\n' "$cur" | grep -c .)

    sd_bcc_parse
    if [ "$_sd_cell_ok" = 1 ]; then
        sd_cells_resolve "$_sd_cell_v0" "$_sd_cell_v1"
    else
        sd_cells_resolve
    fi
    cells=$_sd_rv
    case "$_sd_cell_src" in
        aging)  why="aging 直报" ;;
        bcc)    why="bcc 电压推算" ;;
        volt)   why="整包电压" ;;
        manual) why="手动指定" ;;
        *)      why="无依据，按单芯" ;;
    esac

    [ -n "$emul" ] && temp_ok=1
    [ "$sh" = yes ] && temp_ok=1

    if [ "$ok" -eq 0 ]; then
        printf '[--] 温区     %s 个 · 一个都读不到\n' "$n"
        z=$(printf '%s' "$_sd_zones" | awk '{print $1}')
        z=${z%%:*}
        if [ -n "$z" ]; then
            printf '     首个温区 %s · type=%s\n' "${z##*/}" \
                "$(tr -d '\r\n' <"$z/type" 2>/dev/null)"
            printf '     temp 原始: %s\n' \
                "$(od -An -c "$z/temp" 2>/dev/null | head -1 | tr -s ' ')"
        fi
    else
        printf '[ok] 温区     %s 个 · 可读 %s 个%s\n' "$n" "$ok" \
            "${sname:+ · 哨兵 $sname}"
    fi
    if [ -n "$emul" ]; then
        printf '[ok] 温度改写 emul_temp（%s）\n' "${emul##*/}"
    elif [ "$sh" = yes ]; then
        printf '[ok] 温度改写 %s\n' "$SD_SHELL_TEMP"
    else
        printf '[--] 温度改写 不可用（无 emul_temp，也无 shell-temp）\n'
    fi
    if [ "$cfg" -gt 0 ]; then
        printf '[ok] 配置改写 命中 %s 个\n' "$cfg"
    else
        printf '[--] 配置改写 未命中本机型的配置文件\n'
    fi
    if [ -n "$cur" ]; then
        printf '[ok] 限流     %s\n' "$(printf '%s\n' "$cur" | head -n 1)"
        [ "$ncur" -gt 1 ] && printf '             共 %s 个可写节点\n' "$ncur"
    else
        printf '[--] 限流     没找到可写的电流节点\n'
    fi
    case "$_sd_cell_src" in
        aging|bcc|manual) printf '[ok] 电芯     %s 芯 · %s\n' "$cells" "$why" ;;
        *)                printf '[--] 电芯     %s 芯 · %s\n' "$cells" "$why" ;;
    esac

    sd_plat_resolve
    sd_proto_resolve
    pt=$(sd_plat_text)
    pr=$(sd_proto_text)
    printf '[ok] 平台     %s · %s\n' "$pt" "$_sd_plat_why"
    case "$_sd_proto" in
        unknown|none) printf '[--] 协议     %s（%s）\n' "$pr" "$_sd_proto_why" ;;
        *)            printf '[ok] 协议     %s（%s）\n' "$pr" "$_sd_proto_why" ;;
    esac
    case "$_sd_proto" in
        ufcs|pps) printf '[ok] 提流     %s（检测到公有快充，自动接管）\n' "$(sd_uf_line)" ;;
        *)        printf '[--] 提流     %s（仅 UFCS / PPS 生效）\n' "$(sd_uf_line)" ;;
    esac

    local iv="" ii="" im="" ib=""
    for e in "$SD_OPLUS_USB/voltage_now" "$SD_PS/usb/voltage_now"; do
        [ -e "$e" ] || continue
        sd_read1 "$e" || continue
        sd_uv_norm "$_sd_rv" || continue
        case "$_sd_rv" in ''|*[!0-9]*) continue ;; esac
        [ "$_sd_rv" -ge 1000000 ] && { iv=$_sd_rv; break; }
    done
    for e in "$SD_OPLUS_USB/current_now" "$SD_PS/usb/current_now"; do
        [ -e "$e" ] || continue
        sd_read1 "$e" || continue
        sd_uv_norm "$_sd_rv" || continue
        case "${_sd_rv#-}" in ''|*[!0-9]*) continue ;; esac
        ii=$_sd_rv
        break
    done
    for e in "$SD_OPLUS_USB/current_max" "$SD_PS/usb/current_max"; do
        [ -e "$e" ] || continue
        sd_read1 "$e" || continue
        sd_uv_norm "$_sd_rv" || continue
        case "$_sd_rv" in ''|*[!0-9]*) continue ;; esac
        [ "$_sd_rv" -gt 0 ] && { im=$_sd_rv; break; }
    done
    if [ -n "$iv" ] && [ "$iv" -ge 1000000 ]; then
        if [ "$iv" -ge 10000000 ]; then ib="高压档"
        elif [ "$iv" -ge 7000000 ]; then ib="9V 档"
        elif [ "$iv" -ge 4000000 ]; then ib="5V 档"
        fi
        printf '[ok] 输入     %sV' "$(awk -v v="$iv" 'BEGIN{printf "%.2f", v/1e6}' 2>/dev/null)"
        [ -n "$ii" ] && printf ' · %sA' "$(awk -v i="$ii" 'BEGIN{printf "%.2f", (i<0?-i:i)/1e6}' 2>/dev/null)"
        [ -n "$im" ] && printf ' · 上限 %sA' "$(awk -v i="$im" 'BEGIN{printf "%.2f", i/1e6}' 2>/dev/null)"
        [ -n "$ib" ] && printf '（%s）' "$ib"
        printf '\n'
    else
        printf '[--] 输入     未接充电器或读不到\n'
    fi

    local raw="" nrm="" u="" a=""
    for e in "$SD_PS/battery/current_now" "$SD_PS/bms/current_now" "$SD_OPLUS_CHG/bcc_current"; do
        [ -r "$e" ] || continue
        sd_read1 "$e" || continue
        raw=$_sd_rv
        sd_i_norm "$e" "$raw" && nrm=$_sd_rv || break
        case "$nrm" in ''|*[!0-9-]*) break ;; esac
        a=${nrm#-}; [ "$a" = "${raw#-}" ] && u=µA || u=mA
        printf '[ok] 电流     %s 原始 %s → %smA（按 %s）\n' "${e#*/class/}" "$raw" \
            "$(awk -v i="$nrm" 'BEGIN{printf "%.0f", i/1000}' 2>/dev/null)" "$u"
        break
    done

    if [ "$ok" -eq 0 ]; then
        grade=D; note="温区读不到，伪装没有依据"
    elif [ "$temp_ok" = 1 ] && [ "$cfg" -gt 0 ]; then
        grade=A; note="全功能可用"
    elif [ "$temp_ok" = 1 ]; then
        grade=B; note="仅运行时温度改写，本机型配置格式未适配"
    elif [ "$cfg" -gt 0 ]; then
        grade=C; note="仅配置文件改写，内核未开温度模拟"
    else
        grade=D; note="没有可用的改写路径"
    fi
    printf '结论: %s（%s）\n' "$note" "$grade"
    case "$_sd_plat:$_sd_proto" in
        mtk:vooc)
            printf '建议: MTK + 私有快充由内核 charger-manager 独立限温；模块不设温度墙，热量交给系统与硬件保护\n' ;;
        mtk:*)
            printf '建议: MTK 温度编码与命名都已归一；unlock 不生效时先确认 constant_charge_current_max\n' ;;
    esac
    return 0
}


sd_probe() {
    local z t v n=0 ok=0 p line pid s up r lim zn out md em a why zv pd
    printf '== Quick Charge probe ==\n'
    printf '模块: %s  %s\n' "$MODDIR" "v$(sd_prop_get version)"
    v=""; read -r v 2>/dev/null < /proc/self/attr/current
    printf 'SELinux: %s · %s\n' "${v:-未知}" "$(getenforce 2>/dev/null || echo '?')"
    if pid=$(sd_daemon_pid 2>/dev/null); then
        printf '守护: 运行中 pid=%s\n' "$pid"
    else
        printf '守护: 未运行\n'
    fi

    printf '\n== 温区 ==\n'
    _sd_zones_ready
    for z in $SD_ZONE_GLOB; do
        [ -d "$z" ] || continue
        n=$((n + 1))
        t=""; sd_read1 "$z/type" && t=$_sd_rv
        v=""; sd_read1 "$z/temp" && v=$_sd_rv
        if [ -n "$v" ]; then ok=$((ok + 1)); s=ok; else s=读不到; fi
        sd_zone_class "${t:-}"
        printf '  %-20s %-14s %-10s %-8s %s\n' "${z##*/}" "${t:-?}" "${v:--}" "$_sd_zc" "$s"
    done
    printf '  合计 %s 个，可读 %s 个\n' "$n" "$ok"
    if [ "$n" -eq 0 ]; then
        printf '  -> 没找到 %s，确认机型的温区路径\n' "$SD_ZONE_GLOB"
    elif [ "$ok" -eq 0 ]; then
        printf '  -> 温区存在但一个都读不到，多半是 SELinux 挡住了执行域\n'
    fi

    printf '\n== 电池节点 ==\n'
    for p in battery/temp battery/status battery/capacity mtk-battery/temp mtk-gauge/temp; do
        [ -e "$SD_PS/$p" ] || continue
        v=""; sd_read1 "$SD_PS/$p" && v=$_sd_rv
        printf '  %-18s %s\n' "$p" "${v:-读不到}"
    done
    for p in "$SD_PS/battery/uevent" "$SD_PS/bms/uevent"; do
        [ -f "$p" ] || continue
        while read -r line; do
            case "$line" in
                TEMP=*|STATUS=*|POWER_SUPPLY_TEMP=*)
                    printf '  %s: %s\n' "${p##*/}" "$line" ;;
            esac
        done <"$p"
    done
    if sd_batt_temp_v; then
        pd=$_sd_rv
        printf '  兜底读数: %s℃（温区全挂时用这个）\n' "$pd"
    else
        pd=""
        printf '  兜底读数: 无\n'
    fi
    if [ -n "$pd" ] && sd_pick_sentinel_v; then
        z=$_sd_rv
        if sd_sentinel_temp_v "$z"; then
            zv=$_sd_rv
            if [ "$zv" -lt 8 ] || [ "$zv" -gt 90 ]; then
                printf '  !! 温区 %s 报 %s℃（不在 8-90℃）→ 判定未初始化，改用电量计 %s℃\n' \
                    "${z##*/}" "$zv" "$pd"
            fi
        fi
    fi

    printf '\n== 平台 / 协议 ==\n'
    sd_plat_resolve
    sd_proto_resolve
    printf '  平台: %s（依据 %s）\n' "$(sd_plat_text)" "$_sd_plat_why"
    printf '  协议: %s（依据 %s）\n' "$(sd_proto_text)" "$_sd_proto_why"
    if [ -e "$SD_MTK_CMD/current_cmd" ]; then
        printf '  mtk_battery_cmd: 存在 · 开关接口（"0 0"/"0 1"），不能设电流，本模块不写\n'
    else
        printf '  mtk_battery_cmd: 无\n'
    fi
    if [ -d "$SD_VOTABLE" ]; then
        printf '  oplus-votable: 存在 · 仅 UFCS/PPS 有效，模块会写 force_val 提流\n'
    else
        printf '  oplus-votable: 无\n'
    fi

    printf '\n== oplus_chg ==\n'
    if [ -d "$SD_OPLUS_CHG" ]; then
        for p in chg_enable chg_current_max current_max batt_temp fastcharge_mode; do
            [ -e "$SD_OPLUS_CHG/$p" ] || continue
            v=""; sd_read1 "$SD_OPLUS_CHG/$p" && v=$_sd_rv
            printf '  %-16s %s\n' "$p" "${v:-—}"
        done
    else
        printf '  %s 不存在（非欧加真，或走通用 power_supply 路径）\n' "$SD_OPLUS_CHG"
    fi

    printf '\n== 电芯 ==\n'
    sd_bcc_parse
    printf '  bcc_parms: %s\n' "${_sd_cell_raw:-读不到}"
    [ "$_sd_cell_ok" = 1 ] && printf '  解析: v0=%smV v1=%smV 电流=%smA\n' \
        "$_sd_cell_v0" "$_sd_cell_v1" "$_sd_cell_ma"
    a=""; sd_read1 "$SD_OPLUS_CHG/aging_ffc_data" && a=$_sd_rv
    printf '  aging_ffc_data: %s\n' "${a:-读不到}"
    if [ "$_sd_cell_ok" = 1 ]; then
        sd_cells_resolve "$_sd_cell_v0" "$_sd_cell_v1"
    else
        sd_cells_resolve
    fi
    case "$_sd_cell_src" in
        aging)  why="aging_ffc_data 直报" ;;
        bcc)    why="bcc_parms 电压推算" ;;
        volt)   why="整包电压 >6V" ;;
        manual) why="手动 cells $(sd_state_get cells_mode auto)" ;;
        *)      why="无可用依据，按单芯" ;;
    esac
    printf '  判定: %s 芯（%s）\n' "$_sd_rv" "$why"

    printf '\n== 缓存 ==\n'
    v=""; read -r v 2>/dev/null <"$SD_RUN/sensor"
    printf '  run/sensor: %s\n' "${v:-无}"
    if sd_hb_age; then
        printf '  心跳: %s 秒前\n' "$_sd_rv"
    else
        printf '  心跳: 无\n'
    fi

    printf '\n== 决策 ==\n'
    em=-1
    read -r up r lim zn out md em 2>/dev/null <"$SD_RUN/sensor" && {
        case "$em" in 0|1) _sd_emul_ok=$em ;; esac
    }
    sd_shell_target >/dev/null
    printf '  目标=%s℃ 真实=%s 上限=%s 温区=%s 写入=%s\n' \
        "${_sd_last_out:-0}" "${_sd_last_cur:--}" "${_sd_last_lim:--}" \
        "${_sd_last_zone:--}" "$_sd_emul_ok"
    if [ "${_sd_last_out:-0}" = "0" ]; then
        printf '  -> 目标为 0 表示关闭模拟：要么读到温度失败\n'
    fi

    printf '\n== 状态 ==\n'
    sd_state_dump
}

_sd_st_loaded=0
_st_temp_mode=""
_st_off_manual=""
_st_shell_temp=""
_st_core_temp=""
_st_noncore_temp=""
_st_curve_offset=""
_st_log_level=""
_st_tick=""
_st_defrev=""
_st_hz=""
_st_hz_prev_peak=""
_st_hz_prev_min=""
_st_hz_hard=""
_st_hz_prev_mcfr=""
_st_power_scale=""
_st_cells_mode=""
_st_batt_spoof=""
_st_batt_stop=""
_st_batt_stop_chg=""
_st_hot_cutoff=""
_st_shell_temp_manual=""
_st_chg_unlock=""
_st_overrides_off=""
_st_overrides_manual=""
_st_ufcs_auto=""
_st_ufcs_mv=""
_st_ufcs_t=""
_st_ovp_guard=""
_st_ovp_mv=""

sd_state_load() {
    _sd_st_loaded=1
    _st_temp_mode=""; _st_off_manual=""; _st_shell_temp=""; _st_core_temp=""; _st_noncore_temp=""
    _st_curve_offset=""
    _st_log_level=""; _st_tick=""; _st_defrev=""
    _st_hz=""; _st_hz_prev_peak=""; _st_hz_prev_min=""; _st_hz_hard=""; _st_hz_prev_mcfr=""; _st_power_scale=""
    _st_cells_mode=""; _st_batt_spoof=""; _st_batt_stop=""; _st_batt_stop_chg=""; _st_hot_cutoff=""
    _st_shell_temp_manual=""; _st_chg_unlock=""; _st_overrides_off=""; _st_overrides_manual=""
    _st_ufcs_auto=""; _st_ufcs_mv=""; _st_ufcs_t=""
    _st_ovp_guard=""; _st_ovp_mv=""
    [ -f "$SD_STATE" ] || { _st_log_level=2; _sd_lv=2; return 0; }
    local k v
    while IFS='=' read -r k v || [ -n "$k" ]; do
        v=${v%"$SD_CR"}
        case "$k" in
            ''|*[!a-z_]*) continue ;;
            log_level) _st_log_level=$v ;;
            *) eval "_st_$k=\$v" ;;
        esac
    done 2>/dev/null <"$SD_STATE"
    case "$_st_log_level" in 0|off) _st_log_level=0; _sd_lv=0 ;; *) _st_log_level=2; _sd_lv=2 ;; esac
    return 0
}


sd_state_get() {
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    case "$1" in
        temp_mode)      printf '%s' "${_st_temp_mode:-${2:-off}}" ;;
        off_manual)     printf '%s' "${_st_off_manual:-${2:-0}}" ;;
        shell_temp)     printf '%s' "${_st_shell_temp:-${2:-30}}" ;;
        core_temp)      printf '%s' "${_st_core_temp:-${2:-off}}" ;;
        noncore_temp)   printf '%s' "${_st_noncore_temp:-${2:-off}}" ;;
        curve_offset)   printf '%s' "${_st_curve_offset:-${2:-120}}" ;;
        defrev)         printf '%s' "${_st_defrev:-${2:-2}}" ;;
        log_level)      printf '%s' "${_st_log_level:-${2:-2}}" ;;
        tick)           printf '%s' "${_st_tick:-${2:-15}}" ;;
        hz)             printf '%s' "${_st_hz:-${2:-off}}" ;;
        hz_prev_peak)   printf '%s' "${_st_hz_prev_peak:-${2:-}}" ;;
        hz_prev_min)    printf '%s' "${_st_hz_prev_min:-${2:-}}" ;;
        hz_hard)        printf '%s' "${_st_hz_hard:-${2:-0}}" ;;
        hz_prev_mcfr)   printf '%s' "${_st_hz_prev_mcfr:-${2:-}}" ;;
        power_scale)    printf '%s' "${_st_power_scale:-${2:-100}}" ;;
        cells_mode)     printf '%s' "${_st_cells_mode:-${2:-auto}}" ;;
        batt_spoof)     printf '%s' "${_st_batt_spoof:-${2:-off}}" ;;
        batt_stop)      printf '%s' "${_st_batt_stop:-${2:-44}}" ;;
        batt_stop_chg)  printf '%s' "${_st_batt_stop_chg:-${2:-40}}" ;;
        hot_cutoff)     printf '%s' "${_st_hot_cutoff:-${2:-off}}" ;;
        chg_unlock)     printf '%s' "${_st_chg_unlock:-${2:-0}}" ;;
        shell_temp_manual) printf '%s' "${_st_shell_temp_manual:-${2:-0}}" ;;
        overrides_off)  printf '%s' "${_st_overrides_off:-${2:-0}}" ;;
        overrides_manual) printf '%s' "${_st_overrides_manual:-${2:-0}}" ;;
        ufcs_auto)      printf '%s' "${_st_ufcs_auto:-${2:-1}}" ;;
        ufcs_mv)        printf '%s' "${_st_ufcs_mv:-${2:-4400}}" ;;
        ufcs_t)         printf '%s' "${_st_ufcs_t:-${2:-42}}" ;;
        ovp_guard)      printf '%s' "${_st_ovp_guard:-${2:-1}}" ;;
        ovp_mv)         printf '%s' "${_st_ovp_mv:-${2:-4575}}" ;;
        *)              printf '%s' "${2:-}" ;;
    esac
}

sd_state_set() {
    local k="$1" v="$2" _wrote=0 _src=/dev/null
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    case "$k" in
        ''|*[!a-z_]*) return 1 ;;
        log_level) case "$v" in 0|off) v=0 ;; *) v=2 ;; esac ;;
    esac
    mkdir -p "$SD_DATA" 2>/dev/null

    local _lk="$SD_DATA/.state.lock" _i=0 _tmp _locked=0 _lp="" _op=""
    while [ "$_i" -lt 40 ]; do
        if mkdir "$_lk" 2>/dev/null; then
            if printf '%s\n' "$$" >"$_lk/pid" 2>/dev/null; then
                _locked=1
                break
            fi
            rm -f "$_lk/pid" 2>/dev/null
            rmdir "$_lk" 2>/dev/null
            sd_warn state "写入 state.conf 锁 pid 失败，跳过写入 $k"
            return 1
        fi
        _lp=""
        read -r _lp 2>/dev/null <"$_lk/pid"
        _lp=${_lp%"$SD_CR"}
        case "$_lp" in
            ''|*[!0-9]*)
                if [ "$_i" -ge 30 ]; then
                    rm -f "$_lk/pid" 2>/dev/null
                    rmdir "$_lk" 2>/dev/null
                fi
                ;;
            *)
                if [ "$_lp" -gt 1 ] && ! kill -0 "$_lp" 2>/dev/null; then
                    _op=""
                    read -r _op 2>/dev/null <"$_lk/pid"
                    _op=${_op%"$SD_CR"}
                    if [ "$_op" = "$_lp" ]; then
                        rm -f "$_lk/pid" 2>/dev/null
                        rmdir "$_lk" 2>/dev/null
                    fi
                    _i=$((_i + 1))
                    continue
                fi
                ;;
        esac
        _i=$((_i + 1))
        sleep 0.05 2>/dev/null || sleep 1
    done
    if [ "$_locked" != 1 ]; then
        sd_warn state "等待 state.conf 锁超时，跳过写入 $k"
        return 1
    fi

    _tmp="$SD_STATE.t.$$"
    [ ! -e "$SD_STATE" ] || _src=$SD_STATE
    if [ "$_src" != /dev/null ] && [ ! -f "$_src" ]; then
        _wrote=0
    elif QC_VALUE="$v" awk -F= -v k="$k" '
        { sub(/\r$/, "") }
        $1 == k { if (!seen++) print k "=" ENVIRON["QC_VALUE"]; next }
        { print }
        END { if (!seen) print k "=" ENVIRON["QC_VALUE"] }
    ' "$_src" >"$_tmp" 2>/dev/null && [ -s "$_tmp" ] && mv -f "$_tmp" "$SD_STATE" 2>/dev/null; then
        _wrote=1
    else
        rm -f "$_tmp" 2>/dev/null
    fi
    if [ "$_locked" = 1 ]; then
        _op=""
        read -r _op 2>/dev/null <"$_lk/pid"
        _op=${_op%"$SD_CR"}
        if [ "$_op" = "$$" ] || [ -z "$_op" ]; then
            rm -f "$_lk/pid" 2>/dev/null
            rmdir "$_lk" 2>/dev/null
        fi
    fi
    if [ "$_wrote" != 1 ]; then
        sd_warn state "写入 state.conf 失败: $k=$v"
        return 1
    fi
    case "$k" in
        log_level) _st_log_level=$v; _sd_lv=$v ;;
        *)         eval "_st_$k=\$v" ;;
    esac
    return 0
}


sd_state_int() {
    local v
    v=$(sd_state_get "$1" "$2")
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    [ -n "$3" ] && [ "$v" -lt "$3" ] && v="$2"
    [ -n "$4" ] && [ "$v" -gt "$4" ] && v="$2"
    printf '%s' "$v"
}

sd_state_dump() {
    [ -f "$SD_STATE" ] || { printf 'empty'; return 0; }
    awk 'BEGIN{FS="=";s=""} {sub(/\r$/, "")} $1!=""&&$1!~/^#/{
            if ($1=="log_level" && $2!="0" && $2!="off") $0="log_level=2"
            s=s (s==""?"":" ") $0 } END{print (s==""?"empty":s)}' \
        "$SD_STATE" 2>/dev/null
}

sd_pid_alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }

sd_now_up() {
    _sd_uptime
}

sd_hb_write() {
    sd_now_up
    printf '%s %s\n' "$_sd_rv" "$$" >"$SD_RUN/hb" 2>/dev/null
}

sd_hb_age() {
    local t p
    _sd_hb_pid=""
    read -r t p 2>/dev/null <"$SD_RUN/hb" || return 1
    _sd_hb_pid=$p
    case "$t" in ''|*[!0-9]*) return 1 ;; esac
    sd_now_up
    _sd_rv=$((_sd_rv - t))
    [ "$_sd_rv" -ge 0 ] || return 1
    return 0
}


sd_pid_is_daemon() {
    local pid="$1"
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$pid" -gt 1 ] || return 1
    sd_pid_alive "$pid" || return 1
    if [ -r "/proc/$pid/cmdline" ]; then
        grep -q "service\.sh" "/proc/$pid/cmdline" 2>/dev/null && return 0
        # C 版守护的 cmdline 是 bin/qcmon，否则会被当成"没起来"反复拉起
        grep -q "qcmon" "/proc/$pid/cmdline" 2>/dev/null && return 0
        return 1
    fi
    sd_hb_age && [ "$_sd_rv" -le 90 ] && [ "${_sd_hb_pid:-}" = "$pid" ]
}

# 守护是不是 C 版。用来避免 shell 与 qcmon 同时写同一现场。
sd_daemon_is_c() {
    local pid
    pid=$(sd_daemon_pid 2>/dev/null) || return 1
    [ -r "/proc/$pid/cmdline" ] || return 1
    tr '\000' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -q qcmon
}

sd_daemon_pid() {
    local pid
    read -r pid 2>/dev/null <"$SD_RUN/daemon.pid"
    if ! sd_pid_is_daemon "$pid"; then
        read -r pid 2>/dev/null <"$SD_RUN/daemon.lock/pid"
        sd_pid_is_daemon "$pid" || return 1
        printf '%s\n' "$pid" >"$SD_RUN/daemon.pid" 2>/dev/null
    fi
    printf '%s' "$pid"
}

sd_stale_clean() {
    local h="" l=""
    _sd_stale_pid=""
    [ -f "$SD_RUN/daemon.pid" ] && read -r h 2>/dev/null <"$SD_RUN/daemon.pid"
    [ -f "$SD_RUN/daemon.lock/pid" ] && read -r l 2>/dev/null <"$SD_RUN/daemon.lock/pid"
    sd_pid_is_daemon "$h" && return 1
    sd_pid_is_daemon "$l" && return 1
    _sd_stale_pid="${l:-$h}"
    rm -rf "$SD_RUN/daemon.lock" 2>/dev/null
    rm -f "$SD_RUN/daemon.pid" "$SD_RUN/daemon.ver" "$SD_RUN/hb" "$SD_RUN/sensor" "$SD_PWR_HIST" 2>/dev/null
    return 0
}


# 守护跑的是不是磁盘上这份代码。
# 3.1.14 的 PLG110 现场：装的 3.1.14、跑的是 3.1.11 —— 覆盖文件不会动已经起来的
# 进程，boot 段看到「cmdline 里有 service.sh」就跳过，于是 3.1.13/3.1.14 的修复
# 一条都没生效，用户对着旧行为报了半个月的「功率上不去」。
# sd_pid_is_daemon 只认「是不是守护」，认不出「是不是这一份」，所以这里比指纹：
# 守护启动时写 run/daemon.ver，不一致就 TERM 旧的、清锁，让调用方重新拉起。
# 没有 daemon.ver 说明那份守护是 3.1.14 或更早起的，按旧代码处理。
sd_daemon_ver_chk() {
    local pid old now i=0
    [ "${_sd_st_loaded:-0}" = 1 ] || sd_state_load
    pid=$(sd_daemon_pid 2>/dev/null) || return 1
    now=$(sd_code_ver)
    case "$now" in unknown*) return 1 ;; esac
    old=""
    [ -f "$SD_RUN/daemon.ver" ] && old=$(cat "$SD_RUN/daemon.ver" 2>/dev/null)
    _sd_ver_old="${old:-无指纹（≤3.1.14 启动）}"
    [ "$old" = "$now" ] && return 1
    sd_warn daemon "守护(pid=$pid)跑的不是磁盘上这份代码：$_sd_ver_old → $now，收掉重起"
    kill -TERM "$pid" 2>/dev/null
    while sd_pid_alive "$pid" && [ "$i" -lt 20 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    sd_pid_alive "$pid" && kill -KILL "$pid" 2>/dev/null
    rm -rf "$SD_RUN/daemon.lock" 2>/dev/null
    rm -f "$SD_RUN/daemon.pid" "$SD_RUN/daemon.ver" "$SD_RUN/hb" 2>/dev/null
    return 0
}


sd_launch_alive() {
    local p
    read -r p 2>/dev/null <"$SD_RUN/launch.pid"
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    sd_pid_alive "$p" || return 1
    [ -r "/proc/$p/cmdline" ] && grep -q "service\.sh" "/proc/$p/cmdline" 2>/dev/null && return 0
    return 1
}

sd_daemon_launch() {
    local i=0 round=0 h="" m="${MODDIR:-${SD_MODDIR:-}}" _ss="" _c=""
    [ -n "$m" ] && [ -f "$m/service.sh" ] || return 1
    # 版本换了就地换人：action.sh 的 start/restart 与 boot 段都走这里
    sd_daemon_ver_chk >/dev/null 2>&1
    sd_daemon_pid >/dev/null && return 0
    mkdir -p "$SD_RUN" 2>/dev/null
    sd_stale_clean && sd_info daemon "清理残留锁(旧 pid=${_sd_stale_pid:-?})，重新拉起"
    while [ "$round" -lt 2 ]; do
        rm -f "$SD_RUN/launch.pid" 2>/dev/null
        # WebUI 的 shell PATH 很窄，command -v setsid 可能找不到；退到 nohup 不换进程组，
        # KSU 退出时容易整组被收。先按绝对路径找 setsid，再回退 command -v。
        _ss=""
        for _c in /system/bin/setsid /system/xbin/setsid /usr/bin/setsid /usr/local/bin/setsid; do
            [ -x "$_c" ] && { _ss=$_c; break; }
        done
        [ -n "$_ss" ] || _ss=$(command -v setsid 2>/dev/null)
        if [ -n "$_ss" ]; then
            "$_ss" sh "$m/service.sh" --daemon </dev/null >/dev/null 2>&1 &
        else
            nohup sh "$m/service.sh" --daemon </dev/null >/dev/null 2>&1 &
        fi
        i=0
        while [ "$i" -lt 120 ]; do
            sd_daemon_pid >/dev/null && return 0
            sleep 0.25
            i=$((i + 1))
        done
        if sd_launch_alive; then
            sd_info daemon "守护进程已在启动中(pid=$(cat "$SD_RUN/launch.pid" 2>/dev/null))，不再重复拉起"
            return 0
        fi
        round=$((round + 1))
    done
    if [ -d "$SD_RUN/daemon.lock" ]; then
        read -r h 2>/dev/null <"$SD_RUN/daemon.lock/pid"
        sd_warn daemon "拉起失败：锁仍被 pid=${h:-空} 占用"
    fi
    return 1
}

sd_daemon_stop() {
    local pid i=0
    if pid=$(sd_daemon_pid); then
        kill -TERM "$pid" 2>/dev/null
        while sd_pid_alive "$pid" && [ "$i" -lt 20 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        sd_pid_alive "$pid" && kill -KILL "$pid" 2>/dev/null
    fi
    rm -rf "$SD_RUN/daemon.lock" "$SD_RUN/daemon.pid" "$SD_RUN/daemon.ver" "$SD_RUN/hb" "$SD_RUN/sensor" "$SD_RUN/launch.pid"
}

sd_telemetry_write() {
    sd_now_up
    printf '%s %s %s %s %s %s %s\n' \
        "$_sd_rv" "${_sd_last_cur:--}" "${_sd_last_lim:--}" \
        "${_sd_last_zone:--}" "${_sd_last_out:--}" "${_st_temp_mode:-off}" \
        "${_sd_emul_ok:--1}" \
        >"$SD_RUN/sensor" 2>/dev/null
}

# 真实温度只用于面板显示（用户要看"现在到底多热"），不参与任何判断。
# 极速模式下 sd_shell_target 完全不读真实值，缓存里的真实温度就空了，
# 面板会一直显示"—"；这里单独补一次采样。
sd_telemetry_sample() {
    _sd_last_cur=""
    _sd_last_zone=""
    _sd_last_lim=""
    sd_pick_sentinel_v || return 0
    _sd_last_zone=${_sd_rv##*/}
    sd_zone_real_v "$_sd_rv" && _sd_last_cur=$_sd_rv
    return 0
}


sd_telemetry_read() {
    local up real lim zone out mode emul
    read -r up real lim zone out mode emul 2>/dev/null <"$SD_RUN/sensor" || return 1
    case "$up" in ''|*[!0-9]*) return 1 ;; esac
    sd_now_up
    _sd_rv=$((_sd_rv - up))
    [ "$_sd_rv" -ge 0 ] || return 1
    [ "$_sd_rv" -le 330 ] || return 1
    _sd_tl_age=$_sd_rv
    _sd_tl_real=$real
    _sd_tl_lim=$lim
    _sd_tl_zone=$zone
    _sd_tl_out=$out
    _sd_tl_mode=$mode
    case "$emul" in 0|1) _sd_tl_emul=$emul ;; *) _sd_tl_emul=-1 ;; esac
    return 0
}


sd_daemon_kick() {
    local pid
    pid=$(sd_daemon_pid 2>/dev/null) || return 0
    kill -USR1 "$pid" 2>/dev/null
    return 0
}


# ---------------------------------------------------------------
# 模块状态：WebUI 顶部那块牌子。三态
#   ok      守护在跑，心跳新鲜
#   reboot  模块刚装上 / 刚更新，这次开机还没加载过
#   dead    该跑没跑起来（或守护卡死）—— 让用户把日志发过来
# ---------------------------------------------------------------
sd_boot_mark() {
    mkdir -p "$SD_DATA" 2>/dev/null
    printf 'up=%s boot=%s ts=%s\n' "$(qc_up)" "$(qc_boot_id)" "$(sd_boot_ts)" >"$SD_DATA/.boot_id" 2>/dev/null
    return 0
}


# 本次开机的 post-fs-data 跑过没有：优先比内核 boot_id，缺失时再按 phase up/开机时刻比。
sd_boot_seen() {
    local f="$SD_DATA/.boot_id" raw old cur d f_boot cur_boot
    [ -f "$f" ] || return 1
    f_boot=$(sed -n 's/.*boot=\([^[:space:]]*\).*/\1/p' "$f" 2>/dev/null | head -1)
    if [ -n "$f_boot" ]; then
        cur_boot=$(qc_boot_id)
        if [ -n "$cur_boot" ]; then
            [ "$f_boot" = "$cur_boot" ]
            return $?
        fi
    fi
    if grep -q '^up=' "$f" 2>/dev/null; then
        qc_phase_fresh "$f"
        return $?
    fi
    cur=$(sd_boot_ts)
    case "$cur" in ''|*[!0-9]*) return 0 ;; esac
    [ "$cur" -gt 0 ] || return 0
    # 用 cat 而不是 <file：文件不在时重定向本身就会往 stderr 甩一行
    # "cannot open"，2>/dev/null 压不住（它在重定向之后才生效）
    old=$(cat "$f" 2>/dev/null | tr -d '\r\n')
    case "$old" in ''|*[!0-9]*) return 1 ;; esac
    d=$((cur - old))
    [ "$d" -lt 0 ] && d=$((-d))
    [ "$d" -le 15 ]
}

sd_module_state() {
    local pid age mu
    _sd_ms=dead
    _sd_ms_why="守护没有启动"
    if pid=$(sd_daemon_pid 2>/dev/null); then
        if sd_hb_age; then
            age=$_sd_rv
            if [ "$age" -gt 180 ]; then
                _sd_ms=dead
                _sd_ms_why="守护 pid=$pid 已 ${age} 秒没有心跳"
            elif [ "$age" -le 5 ]; then
                _sd_ms=ok
                _sd_ms_why="守护 pid=$pid 心跳正常"
            else
                _sd_ms=ok
                _sd_ms_why="守护 pid=$pid，${age} 秒前心跳"
            fi
        else
            _sd_ms=ok
            _sd_ms_why="守护 pid=$pid 刚启动"
        fi
        return 0
    fi
    # 更新包已解包但还没重启：管理器把它放在 modules_update，重启才搬进 modules
    mu="/data/adb/modules_update/quickcharge"
    if [ -f "$mu/module.prop" ]; then
        _sd_ms=reboot
        _sd_ms_why="新版本已解包，重启后生效"
        return 0
    fi
    if [ -f "$SD_DATA/need_reboot" ]; then
        _sd_ms=reboot
        _sd_ms_why="刚安装，重启后生效"
        return 0
    fi
    if ! sd_boot_seen; then
        _sd_ms=reboot
        _sd_ms_why="这次开机还没加载过模块"
        return 0
    fi
    _sd_ms=dead
    _sd_ms_why="启动脚本跑过了，守护没起来"
    return 0
}


sd_valid_temp() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 20 ] && [ "$1" -le 100 ]
}

sd_wait_boot() {
    local max="${1:-60}" i=0
    while [ "$(getprop sys.boot_completed)" != "1" ]; do
        sleep 2
        i=$((i + 2))
        if [ "$i" -ge "$max" ]; then
            sd_warn boot "等待 boot_completed 超时(${max}s)"
            return 1
        fi
    done
    return 0
}


_sd_ps_nodes="battery mtk-battery mtk-gauge bms"
_sd_ps_hit=""

sd_ps_attr_v() {
    local a="$1" p v
    _sd_ps_hit=""
    for p in $_sd_ps_nodes; do
        sd_read1 "$SD_PS/$p/$a" || continue
        v=$_sd_rv
        _sd_ps_hit="$SD_PS/$p/$a"
        _sd_rv=$v
        return 0
    done
    return 1
}

sd_batt_status_v() {
    sd_ps_attr_v status || _sd_rv=Unknown
    return 0
}


sd_batt_status() { sd_batt_status_v; printf '%s' "$_sd_rv"; }

sd_read1() {
    local v="" _n=0
    [ -e "$1" ] || return 1
    # 热路径：纯 shell read，绝不用 tr 直接重定向读 sysfs/proc 节点——
    # sysfs stat 大小恒为 4096（[ -s ] 永真），节点 read() 报错时部分 Android toybox tr 会死循环吃满单核 CPU。
    while IFS= read -r v || [ -n "$v" ]; do
        v=${v%"$SD_CR"}
        while :; do case "$v" in " "*|"	"*) v=${v#?} ;; *) break ;; esac; done
        while :; do case "$v" in *" "|*"	") v=${v%?} ;; *) break ;; esac; done
        [ -n "$v" ] && break
        _n=$((_n + 1))
        [ "$_n" -ge 4 ] && break
    done <"$1" 2>/dev/null
    [ -n "$v" ] || return 1
    _sd_rv=$v
    return 0
}


sd_temp_norm() {
    local v="$1"
    case "$v" in *.*) v=${v%%.*} ;; esac
    case "$v" in ''|*[!0-9-]*) return 1 ;; esac
    case "$v" in -*) return 1 ;; esac
    if [ "$v" -ge 2000 ]; then v=$((v / 1000))
    elif [ "$v" -ge 150 ]; then v=$((v / 10))
    fi
    [ "$v" -le 150 ] || return 1
    _sd_rv=$v
    return 0
}


_sd_batt_temp_norm() {
    sd_temp_norm "$1" || return 1
    [ "$_sd_rv" -ge 10 ] && [ "$_sd_rv" -le 120 ] || return 1
    return 0
}


SD_BATT_TEMP_NODES="${SD_PS}/battery/temp ${SD_PS}/mtk-battery/temp ${SD_PS}/mtk-gauge/temp ${SD_PS}/bms/temp"
SD_BATT_UEVENT_NODES="${SD_PS}/battery/uevent ${SD_PS}/mtk-gauge/uevent ${SD_PS}/bms/uevent"

sd_batt_temp_v() {
    local p line v
    for p in $SD_BATT_TEMP_NODES; do
        [ -f "$p" ] || continue
        sd_read1 "$p" || continue
        _sd_batt_temp_norm "$_sd_rv" && return 0
    done
    for p in $SD_BATT_UEVENT_NODES; do
        [ -f "$p" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            line=${line%"$SD_CR"}
            case "$line" in
                TEMP=*|POWER_SUPPLY_TEMP=*) _sd_batt_temp_norm "${line#*=}" && return 0 ;;
            esac
        done <"$p"
    done
    return 1
}

sd_batt_real_v() {
    sd_batt_temp_v || return 1
    sd_temp_norm "$_sd_rv"
}

_sd_plat=""
_sd_plat_why=""

sd_plat_resolve() {
    _sd_plat_probe
    # 平台从 other 认对之后，候选表要重算。_sd_curr_prepare 只填一次，第一次
    # 填的时候 plat 若还是 other，MTK 那 5 个候选（input_current_limit、
    # charger/current_max、mtk-master/slave-charger、mtk-battery）就永久缺失，
    # 之后认对也不补 —— 8 次重试看起来在、实际被缓存让成了空转。
    # 只在「建表时 plat 是 other/未知」时重算，SD_CURR_NODES 覆盖的表不动。
    [ -n "$_sd_curr_nodes" ] || return 0
    [ "$_sd_plat" = other ] && return 0
    case "$_sd_curr_plat" in
        other|"")
            _sd_curr_nodes=""; _sd_curr_plat=""
            sd_info charge "平台已认对（$_sd_plat ${_sd_plat_why:-}），候选表按新平台重算" ;;
    esac
    return 0
}


_sd_plat_probe() {
    # 认出 mtk/qcom 就定死；other 多半是启动早期 getprop 还没就绪，不缓存，
    # 按 300s 时间窗（及 400 次保护上限）重试，避免 1 个 tick 内被耗尽。
    case "$_sd_plat" in mtk|qcom) return 0 ;; esac
    local _now
    _now=$(date +%s 2>/dev/null)
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    [ -n "${_sd_plat_t0:-}" ] || _sd_plat_t0=$_now
    [ "$_now" -gt 0 ] && [ $((_now - ${_sd_plat_t0:-0})) -ge 300 ] && return 0
    [ "${_sd_plat_try:-0}" -ge 400 ] && return 0
    _sd_plat_try=$(( ${_sd_plat_try:-0} + 1 ))
    local bp sm hw hwline
    bp=$(getprop ro.board.platform 2>/dev/null)
    sm=$(getprop ro.soc.manufacturer 2>/dev/null)
    hw=$(getprop ro.hardware 2>/dev/null)
    case "$sm" in
        *[Mm]edia[Tt]ek*|*MTK*) _sd_plat=mtk; _sd_plat_why="${bp:-$sm}"; return 0 ;;
        *[Qq]ualcomm*)          _sd_plat=qcom; _sd_plat_why="${bp:-$sm}"; return 0 ;;
    esac
    case "$bp$hw" in
        *mt[0-9][0-9][0-9][0-9]*|*MT[0-9][0-9][0-9][0-9]*|*MTK*)
            _sd_plat=mtk
            _sd_plat_why="${bp:-$hw}" ;;
        *qcom*|*sm[0-9][0-9][0-9][0-9]*|*SM[0-9][0-9][0-9][0-9]*|*msm[0-9]*|*MSM[0-9]*|*kona*|*taro*|*kalama*|*crow*|*pineapple*|*canoe*|*alor*|sun*)
            _sd_plat=qcom
            _sd_plat_why="${bp:-$hw}" ;;
        *)
            hwline=""
            hwline=$(grep -m1 -i '^Hardware' /proc/cpuinfo 2>/dev/null)
            case "$hwline" in
                *MT[0-9]*|*[Mm]edia[Tt]ek*)
                    _sd_plat=mtk; _sd_plat_why="cpuinfo:${hwline#*: }" ;;
                *[Qq]ualcomm*)
                    _sd_plat=qcom; _sd_plat_why="cpuinfo:${hwline#*: }" ;;
                *)
                    _sd_plat=other
                    _sd_plat_why="${bp:-${sm:-未知}}" ;;
            esac ;;
    esac
    [ -n "$_sd_plat_why" ] || _sd_plat_why="未知"
    return 0
}


sd_plat_text() {
    sd_plat_resolve
    case "$_sd_plat" in
        mtk)   printf 'MediaTek（MTK）' ;;
        qcom)  printf 'Qualcomm（高通）' ;;
        *)     printf '其他' ;;
    esac
}

_sd_proto=""
_sd_proto_why=""

# 适配器在不在位。usb/voltage_max、current_max 报的是「端口能力上限」，
# 拔线后仍常驻 5V/500mA（标准 SDP 的值），拿它判协议会把没插电显示成 PD。
# 有 online/present 就照它；没有就看实测输入，再退到电池状态。
sd_usb_present() {
    local o="" p v=0 vt i="" st=""
    for p in "$SD_OPLUS_USB/online" "$SD_OPLUS_USB/present" "$SD_PS/usb/online" "$SD_PS/usb/present"; do
        sd_read1 "$p" || continue
        case "$_sd_rv" in
            1|Y|y|yes|true)  return 0 ;;
            0|N|n|no|false)  o=$_sd_rv ;;
        esac
    done
    [ -n "$o" ] && return 1
    for p in "$SD_OPLUS_USB/voltage_now" "$SD_PS/usb/voltage_now"; do
        sd_read1 "$p" || continue
        sd_uv_norm "$_sd_rv" || continue
        vt=$_sd_rv
        case "$vt" in ''|*[!0-9]*) continue ;; esac
        if [ "$vt" -ge 4000000 ]; then
            v=$vt
            break
        fi
    done
    i=""; sd_chg_input_v && i=$_sd_rv
    case "$i" in -*) i=${i#-} ;; esac
    case "$i" in ''|*[!0-9]*) i=0 ;; esac
    [ "$v" -ge 4000000 ] && [ "$i" -ge 100000 ] && return 0
    st=""; sd_batt_status_v && st=$_sd_rv
    case "$st" in *Charging*|*Full*) return 0 ;; esac
    return 1
}

_sd_mms_n=0
_sd_mms_seen=0
_sd_mms_l=""
_sd_mms_p=""

sd_proto_forget() {
    _sd_proto=""
    _sd_proto_why=""
    _sd_mms_n=0
    _sd_mms_seen=0
    _sd_mms_l=""
    _sd_mms_p=""
}

# 单条 MMS 在线位：item_id=0 且 data=1 才算在线。
sd_mms_bit() {
    local p="$1"
    [ -e "$SD_MMS/$p/item_id" ] || return 2
    sd_read1 "$SD_MMS/$p/item_id" || return 2
    [ "$_sd_rv" = 0 ] || return 1
    sd_read1 "$SD_MMS/$p/data" || return 2
    [ "$_sd_rv" = 1 ] || return 1
    return 0
}

sd_mms_scan() {
    local p st
    _sd_mms_n=0; _sd_mms_seen=0; _sd_mms_l=""; _sd_mms_p=""
    for p in ufcs pps vooc pd; do
        [ -e "$SD_MMS/$p/item_id" ] || continue
        _sd_mms_seen=$((_sd_mms_seen + 1))
        sd_mms_bit "$p"; st=$?
        [ "$st" = 0 ] || continue
        _sd_mms_n=$((_sd_mms_n + 1))
        _sd_mms_l="${_sd_mms_l:+$_sd_mms_l,}$p"
        [ -n "$_sd_mms_p" ] || _sd_mms_p=$p
    done
    return 0
}

sd_proto_resolve() {
    [ -n "$_sd_proto" ] && return 0
    local t="" v="" c="" p tech="" vooc="" why=""

    # 0) 没插适配器就没有协议可言
    if ! sd_usb_present; then
        _sd_proto=none; _sd_proto_why="未接适配器"; return 0
    fi

    # 1) MMS 在线位优先：PMS110 上 type 恒 Unknown、tech 拔线后仍是旧值，
    #    仅一条在线时采信，多条同时在线判 unknown，全离线回退老判据。
    sd_mms_scan
    if [ "$_sd_mms_seen" -gt 0 ]; then
        case "$_sd_mms_n" in
            1) _sd_proto=$_sd_mms_p; _sd_proto_why="mms:$_sd_mms_p"; return 0 ;;
            0) ;;
            *) _sd_proto=unknown; _sd_proto_why="mms 同时在线 $_sd_mms_l"; return 0 ;;
        esac
    fi

    # 2) 欧加的 charge_technology 是驱动自己维护的档位：1~13 私有 VOOC 各代；
    #    14/15 在 ColorOS 16 / 真我 UI 7 上分别是 SVOOC / UFCS，16+ 才是公有档。
    #    usb/type 在私有协议在线时也可能写 USB_PD（充电器先 PD 握手再切 VOOC），
    #    以前先看 type 串，一个 USB_PD 就把 30W VOOC 判成 PD，永远回不来。
    sd_read1 "$SD_OPLUS_CHG/charge_technology" && tech=$_sd_rv
    for p in "$SD_OPLUS_CHG/voocchg_ing" "$SD_OPLUS_USB/voocchg_ing" "$SD_PS/battery/voocchg_ing"; do
        sd_read1 "$p" && [ "$_sd_rv" = 1 ] && { vooc=1; break; }
    done
    case "$tech" in
        ''|*[!0-9]*) ;;
        *)
            if [ -e "$SD_OPLUS_CHG/charge_technology" ] &&
               [ "$tech" -ge 1 ] && [ "$tech" -le 13 ]; then
                _sd_proto=vooc
                _sd_proto_why="tech=$tech"
                return 0
            fi ;;
    esac

    # 3) 类型串里的私有协议字样同样是硬证据，能压过 tech=14（降档时 type 还留着旧值）。
    #    全部节点读出来一起匹配：real_type 常是 Unknown，只取第一个会把 type 丢掉。
    for p in "$SD_OPLUS_USB/real_type" "$SD_OPLUS_USB/type" "$SD_PS/usb/real_type" "$SD_PS/usb/type" "$SD_PS/battery/charge_type"; do
        [ -e "$p" ] || continue
        sd_read1 "$p" || continue
        [ -n "$_sd_rv" ] || continue
        t="$t $_sd_rv"
        why="$why ${p##*/}=$_sd_rv"
    done
    why=${why# }
    case "$t" in
        *[Vv][Oo][Oo][Cc]*|*[Dd][Aa][Rr][Tt]*|*[Ff][Ll][Aa][Ss][Hh]*)
            _sd_proto=vooc; _sd_proto_why=${why:-type}; return 0 ;;
    esac

    # 4) 驱动自己置的「正在 VOOC 充电」
    case "$vooc" in
        1) _sd_proto=vooc; _sd_proto_why="voocchg_ing=1"; return 0 ;;
    esac

    # 5) 显式公有协议字样
    case "$t" in
        *[Pp][Pp][Ss]*)
            _sd_proto=pps; _sd_proto_why=${why:-type}; return 0 ;;
        *[Uu][Ff][Cc][Ss]*)
            _sd_proto=ufcs; _sd_proto_why=${why:-type}; return 0 ;;
    esac

    # 6) votable 消歧：仅在 MMS/VOOC/显式类型串未命中时，用于区分 tech>=14 下的 UFCS/PPS 与普通 PD
    sd_proto_votable && return 0

    # 7) 到这一步 tech 只剩 14+：14=SVOOC、15=UFCS、16+ 才是公有档
    case "$tech" in
        ''|*[!0-9]*) ;;
        14) _sd_proto=vooc
            _sd_proto_why="tech=14"
            return 0 ;;
        15) _sd_proto=ufcs
            _sd_proto_why="tech=15"
            return 0 ;;
        *)
            if [ -e "$SD_OPLUS_CHG/charge_technology" ] && [ "$tech" -ge 16 ]; then
                _sd_proto=pd
                _sd_proto_why="tech=$tech"
                return 0
            fi ;;
    esac

    # 6) 最后才信类型串里的 PD
    case "$t" in
        *PD*|*pd*)
            _sd_proto=pd; _sd_proto_why=${why:-type}; return 0 ;;
    esac

    v=""; sd_read1 "$SD_PS/usb/voltage_max" && v=$_sd_rv
    c=""; sd_read1 "$SD_PS/usb/current_max" && c=$_sd_rv
    case "$v" in ''|*[!0-9]*) v=0 ;; esac
    case "$c" in ''|*[!0-9]*) c=0 ;; esac
    if [ "$v" -ge 8000000 ] && [ "$c" -ge 5000000 ]; then
        _sd_proto=vooc
        _sd_proto_why="协商 $((v / 1000000))V/$((c / 1000))mA"
    elif [ "$v" -gt 5000000 ]; then
        # 升压了说明确实在协商，但没有 VOOC/PPS/UFCS/PD 字样、也没有 tech 证据。
        # 9V/2A 既可能是 PD 固定档，也可能是 VOOC 掉档——不能断言是 PD。
        _sd_proto=unknown
        _sd_proto_why="协商 $((v / 1000000))V/$((c / 1000))mA，无协议字样"
    else
        _sd_proto=unknown
        _sd_proto_why="普通 USB 口（$((v / 1000000))V/$((c / 1000))mA）"
    fi
    return 0
}


sd_proto_text() {
    sd_proto_resolve
    case "$_sd_proto" in
        none)    printf '未接适配器' ;;
        vooc)    printf 'VOOC / SuperVOOC 私有快充' ;;
        ufcs)    printf 'UFCS 公有快充' ;;
        pps)     printf 'PPS 公有快充' ;;
        pd)      printf 'PD / 普通快充' ;;
        *)       printf '未识别' ;;
    esac
}

_sd_zones=""
_sd_scanned=0
_sd_temp_fail=0
_sd_last_cur=""
_sd_last_out=""

sd_zone_scan() {
    local z t s=""
    for z in $SD_ZONE_GLOB; do
        [ -d "$z" ] || continue
        sd_read1 "$z/type" || continue
        s="$s $z:$_sd_rv"
    done
    _sd_zones="$s"
    _sd_scanned=1
    _sd_emul_last=""
    _sd_sh_scanned=0
}

_sd_zones_ready() { [ "$_sd_scanned" = 1 ] || sd_zone_scan; }

_sd_zc=""

sd_zone_class() {
    case "$1" in
        '') _sd_zc=other ;;
        *hw-trip*|*hw_trip*|*bcl-lvl*|*bcl_lvl*|*ibat-lvl*|*ibat_lvl*|vbat|vbatt|vbat*|vbatt*)
            _sd_zc=other ;;
        battery*|Battery*|batt*|*batt*|*battery*)
            _sd_zc=battery ;;
        shell*|Shell*|back*|case*|skin*|cover*|frame*)
            _sd_zc=shell ;;
        cpu*|CPU*|cpullc*|cpuss*|gpu*|GPU*|ddr*|*cpu*|*gpu*|mtktsap*|mtktsAP*|mtktsabb*|tzts*|tsen_max|ap[0-9]*|soc*|*soc*)
            _sd_zc=core ;;
        xo-therm*|xtherm*|*pmic*|*charger*|mtktspa|mtktswmt|mtktsbtsmdpa|pa|*_pa|board*|sys-therm*|pm[hr][0-9]*_tz|pm[0-9]*_tz)
            _sd_zc=board ;;
        *) _sd_zc=other ;;
    esac
    return 0
}


sd_zone_is_core() { sd_zone_class "$1"; [ "$_sd_zc" = core ]; }

sd_zone_is_shell() { sd_zone_class "$1"; [ "$_sd_zc" = shell ]; }

sd_zone_is_guarded() {
    sd_zone_class "$1"
    [ "$_sd_zc" = battery ] || [ "$_sd_zc" = board ]
}

sd_zone_is_hot_load() {
    case "$1" in
        *pa|*_pa|*wifi*|*wlan*|*mtktswmt*|*mtktsbtsmdpa*) return 0 ;;
    esac
    return 1
}

sd_zone_is_not_temp() {
    case "$1" in
        *hw-trip*|*hw_trip*|*bcl-lvl*|*bcl_lvl*|*ibat-lvl*|*ibat_lvl*|vbat|vbatt|vbat*|vbatt*)
            return 0 ;;
    esac
    return 1
}

sd_zone_in_scope() {
    sd_zone_is_not_temp "$1" && return 1
    case "$2" in
        core)    sd_zone_is_core "$1" ;;
        batt)    sd_zone_class "$1"
                 [ "$_sd_zc" = battery ] && ! sd_zone_is_hot_load "$1" ;;
        noncore) sd_zone_is_core "$1" && return 1
                 sd_zone_is_shell "$1" && return 1
                 sd_zone_is_guarded "$1" && return 1
                 sd_zone_is_hot_load "$1" && return 1
                 return 0 ;;
        *)       return 0 ;;
    esac
}

_sd_spoof_fallback_ok() {
    sd_zone_is_not_temp "$1" && return 1
    sd_zone_class "$1"
    case "$_sd_zc" in
        battery|board|shell) return 1 ;;
    esac
    sd_zone_is_hot_load "$1" && return 1
    return 0
}


sd_zones_report() {
    local e z t c=0 n=0 cls mark sname
    _sd_zones_ready
    if [ -z "$_sd_zones" ]; then
        echo "温区表为空：当前执行域读不到 $SD_ZONE_GLOB"
        echo "（WebUI 通道与终端 su 的 SELinux 域不同，属正常；守护在自己的域里不受影响）"
        return 1
    fi
    for e in $_sd_zones; do
        z=${e%%:*}
        t=${e#*:}
        n=$((n + 1))
        if sd_zone_is_not_temp "$t"; then
            printf '%-26s %-8s %-5s %s\n' "${t:-?}" "非温度" "-" "${z##*/}"
            continue
        fi
        sd_zone_class "$t"
        cls=$_sd_zc
        if sd_zone_in_scope "$t" core; then
            mark=core
            c=$((c + 1))
        else
            mark=-
        fi
        printf '%-26s %-8s %-5s %s\n' "${t:-?}" "$cls" "$mark" "${z##*/}"
    done
    sname=none
    if sd_pick_batt_zone_v; then
        sname=${_sd_rv##*/}
    elif sd_batt_temp_v; then
        sname="battery(ps)"
    elif sd_pick_sentinel_v; then
        sname=${_sd_rv##*/}
    fi
    echo "共 $n 个温区，core 候选 $c 个，哨兵 $sname"
    [ "$c" -gt 0 ]
}

_sd_temp_readable() {
    sd_read1 "$1/temp" || return 1
    sd_temp_norm "$_sd_rv"
}

sd_temp_any() {
    local e z
    _sd_zones_ready
    for e in $_sd_zones; do
        z=${e%%:*}
        if sd_sentinel_temp_v "$z"; then
            _sd_rv_name=${z##*/}
            return 0
        fi
    done
    return 1
}

sd_read_real() {
    local z v
    _sd_rr_real=""
    _sd_rr_zone=""
    _sd_rr_src=""
    _sd_rr_why=""
    _sd_rr_emul=-1
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    if sd_telemetry_read; then
        case "$_sd_tl_real" in
            ''|-) ;;
            *)
                _sd_rr_real=$_sd_tl_real
                _sd_rr_zone=$_sd_tl_zone
                _sd_rr_src="cache"
                _sd_rr_emul=${_sd_tl_emul:--1}
                return 0 ;;
        esac
    fi
    if sd_pick_batt_zone_v; then
        z=$_sd_rv
        _sd_rr_zone=${z##*/}
        sd_zone_real_v "$z" && v=$_sd_rv
    elif sd_batt_temp_v; then
        _sd_rr_zone="battery(ps)"
        _sd_rr_real=$_sd_rv
        _sd_rr_src="live"
        return 0
    elif sd_pick_sentinel_v; then
        z=$_sd_rv
        _sd_rr_zone=${z##*/}
        sd_zone_real_v "$z" && v=$_sd_rv
    fi
    _sd_rr_src="live"
    if [ -n "$v" ]; then
        _sd_rr_real=$v
        return 0
    fi
    if sd_temp_any; then
        _sd_rr_real=$_sd_rv
        _sd_rr_zone=${_sd_rv_name:-$_sd_rr_zone}
        _sd_rr_src="live/备用"
        return 0
    fi
    if sd_batt_temp_v; then
        _sd_rr_real=$_sd_rv
        _sd_rr_zone="battery(ps)"
        _sd_rr_src="live/电池节点"
        return 0
    fi
    if [ -z "$_sd_zones" ]; then
        _sd_rr_why="没有温区节点"
    else
        _sd_rr_why="被 SELinux 挡住"
    fi
    return 0
}


_sd_rv=""
_sd_sent_type=""

_sd_clamp() {
    local v="$1"
    case "$v" in ''|*[!0-9]*) _sd_rv="$4"; return 0 ;; esac
    if [ "$v" -lt "$2" ] || [ "$v" -gt "$3" ]; then
        _sd_rv="$4"
        return 0
    fi
    _sd_rv="$v"
}

sd_sentinel_temp_v() {
    [ -n "$1" ] || return 1
    sd_read1 "$1/temp" || return 1
    sd_temp_norm "$_sd_rv"
}

sd_zone_real_v() {
    local z="$1" b e t
    if sd_spoof_file "$z"; then
        _sd_zones_ready
        for e in $_sd_zones; do
            [ "${e%%:*}" = "$z" ] || continue
            t=${e#*:}
            sd_zone_class "$t"
            [ "$_sd_zc" = battery ] && sd_batt_temp_v && return 0
            break
        done
    fi
    b="$SD_RUN/${z##*/}.real"
    if [ -f "$b" ] && sd_spoof_file "$z"; then
        _sd_rv=""
        IFS= read -r _sd_rv <"$b" 2>/dev/null || :
        _sd_rv=${_sd_rv%"$SD_CR"}
        case "$_sd_rv" in
            ''|*[!0-9]*) _sd_rv="" ;;
            *) return 0 ;;
        esac
    fi
    sd_sentinel_temp_v "$z"
}

# 电池类温区优先级：0 = 电芯本体，1 = 其它 batt*，2 = 连接器/充电侧。
# 一加/OPPO 上 batt-therm 挂在电池连接器旁，比电芯 NTC 高 8~12℃，
# 直接当电池用会让 real 虚高、壳温目标算高，还容易顶到系统温度墙。
sd_batt_rank() {
    case "$1" in
        battery|batt|BATTERY|BATT) printf '0' ;;
        *therm*|*Therm*|*conn*|*Conn*|*chg*|*Chg*) printf '2' ;;
        *) printf '1' ;;
    esac
}

sd_pick_batt_zone_v() {
    local e z t r best="" bestr=9
    _sd_zones_ready
    for e in $_sd_zones; do
        z=${e%%:*}
        t=${e#*:}
        sd_zone_class "$t"
        [ "$_sd_zc" = battery ] || continue
        sd_zone_is_hot_load "$t" && continue
        _sd_temp_readable "$z" || continue
        r=$(sd_batt_rank "$t")
        if [ "$r" -lt "$bestr" ]; then
            bestr=$r; best=$z; _sd_sent_type=$t
            [ "$r" = 0 ] && break
        fi
    done
    [ -n "$best" ] || return 1
    _sd_rv=$best
    return 0
}


sd_pick_sentinel_v() {
    local e z t pass
    _sd_zones_ready
    for pass in battery board other hot; do
        for e in $_sd_zones; do
            z=${e%%:*}
            t=${e#*:}
            if [ "$pass" = hot ]; then
                sd_zone_is_hot_load "$t" || continue
            else
                sd_zone_class "$t"
                [ "$_sd_zc" = "$pass" ] || continue
                sd_zone_is_hot_load "$t" && continue
            fi
            _sd_temp_readable "$z" && { _sd_rv=$z; _sd_sent_type=$t; return 0; }
        done
    done
    return 1
}

sd_shell_target() {
    local v
    _sd_last_cur=""
    _sd_last_out=0
    _sd_last_base=""
    _sd_last_lim=""
    _sd_last_zone=""
    [ "$_sd_st_loaded" = 1 ] || sd_state_load

    # 极速模式：恒定写同一个伪装温度。不看真实读数、不设温度墙、
    # 不按电量退出——插着电就一直让系统以为电池很凉。
    # 下限 20℃：再低不少平台会把 NTC 判成开路，反而锁 5V/500mA。
    v=${_st_shell_temp:-30}
    case "$v" in ''|*[!0-9]*) v=30 ;; esac
    [ "$v" -lt 20 ] && v=20
    [ "$v" -gt 33 ] && v=33
    _sd_last_out=$v
    _sd_last_base=$v
    printf '%s' "$v"
}

sd_zone_temp_unit() {
    local z="$1" v=""
    _sd_tu=mc
    sd_read1 "$z/temp" || return 1
    v=$_sd_rv
    case "$v" in *.*) v=${v%%.*} ;; esac
    case "$v" in ''|*[!0-9-]*) return 1 ;; esac
    if [ "$v" -ge 2000 ]; then _sd_tu=mc
    elif [ "$v" -ge 150 ]; then _sd_tu=d1
    else _sd_tu=c; fi
    return 0
}


sd_spoof_dir() {
    local d
    if [ -n "$SD_SPOOF_DIR" ]; then
        [ -d "$SD_SPOOF_DIR" ] || mkdir -p "$SD_SPOOF_DIR" 2>/dev/null
        if [ -d "$SD_SPOOF_DIR" ]; then
            chmod 700 "$SD_SPOOF_DIR" 2>/dev/null
            _sd_sd=$SD_SPOOF_DIR; return 0
        fi
    fi
    d=$SD_SPOOF_DEF
    if [ ! -d "$d" ]; then
        mkdir -p "$d" 2>/dev/null && chmod 700 "$d" 2>/dev/null
    fi
    if [ -d "$d" ]; then _sd_sd=$d; return 0; fi
    _sd_sd=$SD_RUN
    return 1
}

sd_spoof_file() {
    local b
    b=$(basename "$1")
    _sd_sf="$SD_RUN/$b.temp"
    [ -f "$_sd_sf" ] && return 0
    [ -n "$SD_SPOOF_DIR" ] && [ -f "$SD_SPOOF_DIR/$b.temp" ] && { _sd_sf="$SD_SPOOF_DIR/$b.temp"; return 0; }
    [ -f "$SD_SPOOF_DEF/$b.temp" ] && { _sd_sf="$SD_SPOOF_DEF/$b.temp"; return 0; }
    return 1
}

sd_spoof_unlink() {
    local b
    b=$(basename "$1")
    rm -f "$SD_RUN/$b.temp" "$SD_RUN/$b.real" "$SD_SPOOF_DEF/$b.temp" 2>/dev/null
    [ -n "$SD_SPOOF_DIR" ] && rm -f "$SD_SPOOF_DIR/$b.temp" 2>/dev/null
    rmdir "$SD_SPOOF_DEF" 2>/dev/null
    [ -n "$SD_SPOOF_DIR" ] && rmdir "$SD_SPOOF_DIR" 2>/dev/null
    return 0
}


sd_spoof_apply() {
    local scope="$1" celsius="$2" sentinel ms e z t n=0 fail=0 spd tf lf
    case "$celsius" in
        ''|*[!0-9]*) sd_err thermal "伪温度参数非法: $celsius"; return 1 ;;
    esac
    if [ "$celsius" -lt 20 ] || [ "$celsius" -gt 100 ]; then
        sd_err thermal "伪温度超出合理范围(20-100℃): $celsius"
        return 1
    fi
    if [ "$scope" = batt ] && [ "$celsius" -gt 45 ]; then
        sd_err thermal "电池伪装只能设 20-45℃（超出范围拒绝写入）: $celsius"
        return 1
    fi

    _sd_zones_ready
    [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
    if sd_spoof_dir; then
        spd=$_sd_sd
    else
        spd=$_sd_sd
        [ "${_sd_spd_warned:-0}" = 0 ] && {
            _sd_spd_warned=1
            sd_warn thermal "临时文件落点不可用，回退到 $SD_RUN"
        }
    fi
    _sd_spoof_total=0
    _sd_spoof_fail=0
    _sd_spoof_need=0
    _sd_spoof_sample=""
    sentinel=""
    sd_pick_sentinel_v && sentinel=$_sd_rv
    ms=$((celsius * 1000))

    _sd_spoof_fallback=0
    if [ "$scope" = core ]; then
        _sd_cand=0
        for e in $_sd_zones; do
            z=${e%%:*}
            t=${e#*:}
            if [ -n "$sentinel" ] && [ "$z" = "$sentinel" ]; then
                continue
            fi
            sd_zone_in_scope "$t" core && { _sd_cand=1; break; }
        done
        [ "$_sd_cand" = 1 ] || _sd_spoof_fallback=1
    fi

    lf="$SD_RUN/spoof.$scope.list"
    : >"$lf" 2>/dev/null

    for e in $_sd_zones; do
        z=${e%%:*}
        t=${e#*:}
        if [ "$scope" != batt ] && [ -n "$sentinel" ] && [ "$z" = "$sentinel" ]; then
            continue
        fi
        if ! sd_zone_in_scope "$t" "$scope"; then
            if [ "$_sd_spoof_fallback" = 1 ] && _sd_spoof_fallback_ok "$t"; then
                :
            else
                if [ "${#_sd_spoof_sample}" -lt 120 ]; then
                    if sd_zone_is_not_temp "$t"; then
                        _sd_spoof_sample="$_sd_spoof_sample ${t:-空}→非温度"
                    elif sd_zone_is_hot_load "$t"; then
                        _sd_spoof_sample="$_sd_spoof_sample ${t:-空}→热源跳过"
                    else
                        sd_zone_class "$t"
                        _sd_spoof_sample="$_sd_spoof_sample ${t:-空}→$_sd_zc"
                    fi
                fi
                continue
            fi
        fi
        if ! sd_read1 "$z/temp"; then
            _sd_spoof_need=$((_sd_spoof_need + 1))
            [ "${#_sd_spoof_sample}" -lt 120 ] &&
                _sd_spoof_sample="$_sd_spoof_sample ${t:-空}→温度读不到"
            continue
        fi
        _sd_spoof_total=$((_sd_spoof_total + 1))

        if [ ! -f "$SD_RUN/$(basename "$z").real" ] || ! sd_spoof_file "$z"; then
            _sd_diag_temp "$z" >"$SD_RUN/$(basename "$z").real" 2>/dev/null
        fi
        sd_zone_temp_unit "$z"
        case "$_sd_tu" in
            d1) ms=$((celsius * 10)) ;;
            c)  ms=$celsius ;;
            *)  ms=$((celsius * 1000)) ;;
        esac

        umount -l "$z/temp" 2>/dev/null
        tf="$spd/$(basename "$z").temp"
        if ! printf '%s\n' "$ms" >"$tf" 2>/dev/null; then
            tf="$SD_RUN/$(basename "$z").temp"
            if ! printf '%s\n' "$ms" >"$tf" 2>/dev/null; then
                sd_err thermal "写临时文件失败: $(basename "$z")"
                fail=$((fail + 1))
                continue
            fi
        fi
        chmod 644 "$tf" 2>/dev/null
        umount -l "$z/temp" 2>/dev/null
        if mount -o bind "$tf" "$z/temp" 2>/dev/null \
           || mount --bind "$tf" "$z/temp" 2>/dev/null; then
            n=$((n + 1))
            printf '%s\n' "$z" >>"$lf" 2>/dev/null
            sd_dbg thermal "  ok $(basename "$z") ($t) → ${celsius}℃（编码 $_sd_tu）"
        else
            fail=$((fail + 1))
            sd_warn thermal "  挂载失败: $(basename "$z") ($t)"
        fi
    done

    [ "$n" -gt 0 ] || rm -f "$lf" 2>/dev/null
    _sd_spoof_fail=$fail
    sd_info thermal "伪装 $scope → ${celsius}℃，命中 $n，失败 $fail，哨兵=$(basename "${sentinel:-none}")"
    [ "$n" -gt 0 ]
}

sd_spoof_clear_scope() {
    local e z t n=0 lf="$SD_RUN/spoof.$1.list" done=" "
    if [ -s "$lf" ]; then
        while IFS= read -r z; do
            [ -n "$z" ] || continue
            case " $done " in *" $z "*) continue ;; esac
            done="$done$z "
            { umount "$z/temp" 2>/dev/null || umount -l "$z/temp" 2>/dev/null; } && n=$((n + 1))
            sd_spoof_unlink "$z"
        done <"$lf"
    fi
    _sd_zones_ready
    for e in $_sd_zones; do
        z=${e%%:*}
        t=${e#*:}
        sd_zone_in_scope "$t" "$1" || continue
        case " $done " in *" $z "*) continue ;; esac
        done="$done$z "
        { umount "$z/temp" 2>/dev/null || umount -l "$z/temp" 2>/dev/null; } && n=$((n + 1))
        sd_spoof_unlink "$z"
    done
    rm -f "$lf" 2>/dev/null
    sd_info thermal "撤销 $1 伪装，解除 $n 个节点"
}

sd_spoof_clear() {
    local e n=0
    _sd_zones_ready
    for e in $_sd_zones; do
        { umount "${e%%:*}/temp" 2>/dev/null || umount -l "${e%%:*}/temp" 2>/dev/null; } \
            && n=$((n + 1))
    done
    rm -f "$SD_RUN"/*.temp "$SD_RUN"/*.real "$SD_RUN"/spoof.*.list 2>/dev/null
    rm -f "$SD_SPOOF_DEF"/*.temp 2>/dev/null
    [ -n "$SD_SPOOF_DIR" ] && rm -f "$SD_SPOOF_DIR"/*.temp 2>/dev/null
    rmdir "$SD_SPOOF_DEF" 2>/dev/null
    [ -n "$SD_SPOOF_DIR" ] && rmdir "$SD_SPOOF_DIR" 2>/dev/null
    sd_info thermal "撤销全部伪装，解除 $n 个节点"
}

_sd_emul_last=""
_sd_emul_ok=-1

_sd_sh_scanned=0
_sd_sh_zones=""
_sd_sh_n=0
_sd_sh_fmt=""
_sd_sh_ok=""
_sd_sh_why=""
_sd_sh_miss=0
_sd_sh_last_ok=""
_sd_sh_front=""; _sd_sh_frame=""; _sd_sh_back=""
_sd_sh_max=""; _sd_sh_avg=""; _sd_sh_samples=""

sd_shell_is_shell_type() {
    sd_zone_is_not_temp "$1" && return 1
    case "$1" in
        *[Ss][Hh][Ee][Ll][Ll]*) return 0 ;;
    esac
    return 1
}

sd_shell_scan() {
    local e z t hit=0
    [ "$_sd_sh_scanned" = 1 ] && return 0
    _sd_zones_ready
    _sd_sh_zones=""; _sd_sh_n=0
    for e in $_sd_zones; do
        z=${e%%:*}; t=${e#*:}
        sd_shell_is_shell_type "$t" || continue
        _sd_sh_zones="$_sd_sh_zones $z:$t"
        hit=$((hit + 1))
    done
    _sd_sh_n=$hit
    _sd_sh_scanned=1
    return 0
}


sd_shell_reads() {
    local e z t v n=0 sum=0 mx="" raw=""
    sd_shell_scan
    _sd_sh_front=""; _sd_sh_frame=""; _sd_sh_back=""
    _sd_sh_max=""; _sd_sh_avg=""; _sd_sh_samples=""
    for e in $_sd_sh_zones; do
        z=${e%%:*}; t=${e#*:}
        [ -e "$z/temp" ] || continue
        sd_read1 "$z/temp" || continue
        sd_temp_norm "$_sd_rv" || continue
        v=$_sd_rv
        raw="$raw $v"
        n=$((n + 1)); sum=$((sum + v))
        [ -z "$mx" ] && mx=$v
        [ "$v" -gt "$mx" ] && mx=$v
        case "$t" in
            *[Ff]ront*|*[Ff][Rr][Oo][Nn][Tt]*) _sd_sh_front=$v ;;
            *[Bb]ack*|*[Bb][Aa][Cc][Kk]*)     _sd_sh_back=$v ;;
            *[Ff]rame*|*[Ff][Rr][Aa][Mm][Ee]*) _sd_sh_frame=$v ;;
        esac
    done
    _sd_sh_max=$mx
    _sd_sh_samples=$raw
    [ "$n" -gt 0 ] && _sd_sh_avg=$((sum / n))
    [ "$n" -gt 0 ]
}

sd_shell_fmt_detect() {
    local first="" f="$SD_RUN/shell.fmt"
    if [ -f "$f" ]; then
        read -r _sd_sh_fmt <"$f" 2>/dev/null || _sd_sh_fmt=""
        _sd_sh_fmt=${_sd_sh_fmt%"$SD_CR"}
        case "$_sd_sh_fmt" in
            idx|name|plain|none) return 0 ;;
        esac
    fi
    _sd_sh_fmt=none
    [ -e "$SD_SHELL_TEMP" ] || return 1
    first=$(sed -n '1p' "$SD_SHELL_TEMP" 2>/dev/null)
    first=${first%"$SD_CR"}
    case "$first" in
        '') _sd_sh_fmt=none ;;
        *:*) _sd_sh_fmt=name ;;
        *[0-9]*' '*[0-9]*|*[0-9]*'	'*[0-9]*) _sd_sh_fmt=idx ;;
        *[0-9]*) _sd_sh_fmt=plain ;;
        *) _sd_sh_fmt=none ;;
    esac
    [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
    printf '%s\n' "$_sd_sh_fmt" >"$f" 2>/dev/null
    return 0
}


sd_shell_proc_temp() {
    local line="" val="" mx="" v=""
    _sd_rv=""
    [ -r "$SD_SHELL_TEMP" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%"$SD_CR"}
        while :; do case "$line" in " "*|"	"*) line=${line#?} ;; *) break ;; esac; done
        while :; do case "$line" in *" "|*"	") line=${line%?} ;; *) break ;; esac; done
        [ -n "$line" ] || continue
        case "$line" in
            *:*)
                val=${line##*:}
                while :; do case "$val" in " "*|"	"*) val=${val#?} ;; *) break ;; esac; done
                ;;
            *' '*|*'	'*)
                val=${line##*[ 	]} ;;
            *)
                val=$line ;;
        esac
        sd_temp_norm "$val" || continue
        v=$_sd_rv
        [ "$v" -ge 1 ] && [ "$v" -le 150 ] || continue
        if [ -z "$mx" ] || [ "$v" -gt "$mx" ]; then mx=$v; fi
    done <"$SD_SHELL_TEMP" 2>/dev/null
    [ -n "$mx" ] || return 1
    _sd_rv=$mx
    return 0
}

sd_shell_proc_write_fmt() {
    local fmt="$1" ms="$2" i=0 wrote=0
    case "$fmt" in
        idx|none)
            while [ "$i" -lt 10 ]; do
                printf '%s %s\n' "$i" "$ms" >"$SD_SHELL_TEMP" 2>/dev/null && wrote=1
                i=$((i + 1))
            done
            [ "$wrote" = 1 ] ;;
        name)
            for i in shell_front shell_frame shell_back; do
                printf '%s:%s\n' "$i" "$ms" >"$SD_SHELL_TEMP" 2>/dev/null && wrote=1
            done
            [ "$wrote" = 1 ] ;;
        *)
            printf '%s\n' "$ms" >"$SD_SHELL_TEMP" 2>/dev/null ;;
    esac
}

sd_shell_proc_write() {
    local ms="$1" fmt="${_sd_sh_fmt:-none}" want=$((ms / 1000))
    local ps=0 have_pt=0 pt="" prev_pt="" d=0 alts="" alt="" aps=0 apt="" ahave=0 ad=0
    [ -e "$SD_SHELL_TEMP" ] || return 1
    sd_shell_proc_write_fmt "$fmt" "$ms" && ps=1
    if sd_shell_proc_temp; then
        have_pt=1
        pt=$_sd_rv
        prev_pt=$pt
        d=$((pt - want)); [ "$d" -lt 0 ] && d=$((-d))
    fi
    if [ "$ps" = 1 ] && { [ "$have_pt" = 0 ] || [ "$d" -le 2 ]; }; then
        return 0
    fi
    case "$fmt" in
        plain) alts="idx name" ;;
        name)  alts="idx plain" ;;
        *)     alts="name plain" ;;
    esac
    for alt in $alts; do
        aps=0; ahave=0; apt=""
        sd_shell_proc_write_fmt "$alt" "$ms" && aps=1
        [ "$aps" = 1 ] || continue
        ps=1
        if sd_shell_proc_temp; then
            ahave=1
            apt=$_sd_rv
            ad=$((apt - want)); [ "$ad" -lt 0 ] && ad=$((-ad))
        fi
        if [ "$ahave" = 0 ] || [ "$ad" -le 2 ]; then
            _sd_sh_fmt=$alt
            [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
            printf '%s\n' "$_sd_sh_fmt" >"$SD_RUN/shell.fmt" 2>/dev/null
            if [ -n "$prev_pt" ]; then
                sd_info thermal "/proc/shell-temp 格式 $fmt 写入未生效(回读 ${prev_pt}℃)，自动切换为 $_sd_sh_fmt"
            else
                sd_info thermal "/proc/shell-temp 格式 $fmt 写入被拒，自动切换为 $_sd_sh_fmt"
            fi
            return 0
        fi
    done
    [ "$ps" = 1 ]
}

sd_shell_verify() {
    local want="$1" has_z=0 has_p=0 zm="" pt="" mx="" d=0 ok=1
    if sd_shell_reads && [ -n "${_sd_sh_max:-}" ]; then
        has_z=1
        zm=$_sd_sh_max
        mx=$zm
    fi
    if sd_shell_proc_temp; then
        has_p=1
        pt=$_sd_rv
        if [ -z "$mx" ] || [ "$pt" -gt "$mx" ]; then mx=$pt; fi
    fi
    _sd_sh_max=$mx
    [ "$has_z" = 1 ] || [ "$has_p" = 1 ] || return 1
    if [ "$has_z" = 1 ]; then
        d=$((zm - want)); [ "$d" -lt 0 ] && d=$((-d))
        [ "$d" -le 2 ] || ok=0
    fi
    if [ "$has_p" = 1 ]; then
        d=$((pt - want)); [ "$d" -lt 0 ] && d=$((-d))
        [ "$d" -le 2 ] || ok=0
    fi
    [ "$ok" = 1 ]
}

sd_shell_state_put() {
    local f="$SD_RUN/shell.state"
    [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
    printf 'ok=%s why=%s fmt=%s up=%s max=%s\n' \
        "${_sd_sh_ok:-0}" "${_sd_sh_why:-?}" "${_sd_sh_fmt:-none}" \
        "$(qc_up)" "${_sd_sh_max:--}" >"$f" 2>/dev/null
    return 0
}


sd_shell_state_get() {
    local f="$SD_RUN/shell.state" k v
    _sd_sh_st_ok=""; _sd_sh_st_why=""; _sd_sh_st_fmt=""; _sd_sh_st_max=""
    [ -f "$f" ] || return 1
    for k in ok why fmt max; do
        v=$(sed -n "s/.*$k=\([^ ]*\).*/\1/p" "$f" 2>/dev/null | head -1)
        case "$k" in
            ok)  _sd_sh_st_ok=$v ;;
            why) _sd_sh_st_why=$v ;;
            fmt) _sd_sh_st_fmt=$v ;;
            max) _sd_sh_st_max=$v ;;
        esac
    done
    return 0
}


sd_shell_bind() {
    local celsius="$1" ms e z tf spd n=0
    sd_spoof_dir || return 1
    spd=$_sd_sd
    ms=$((celsius * 1000))
    for e in $_sd_sh_zones; do
        z=${e%%:*}
        [ -e "$z/temp" ] || continue
        tf="$spd/$(basename "$z").temp"
        printf '%s\n' "$ms" >"$tf" 2>/dev/null || continue
        chmod 644 "$tf" 2>/dev/null
        umount -l "$z/temp" 2>/dev/null
        if mount -o bind "$tf" "$z/temp" 2>/dev/null \
           || mount --bind "$tf" "$z/temp" 2>/dev/null; then
            n=$((n + 1))
        fi
    done
    [ "$n" -gt 0 ]
}

sd_shell_unbind() {
    local e z n=0
    sd_shell_scan
    for e in $_sd_sh_zones; do
        z=${e%%:*}
        { umount "$z/temp" 2>/dev/null || umount -l "$z/temp" 2>/dev/null; } && n=$((n + 1))
    done
    return 0
}


sd_shell_apply() {
    local celsius="$1" ms e z n=0 ps=0 wz=0 ok=0
    case "$celsius" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$celsius" -ne 0 ] && { [ "$celsius" -lt 20 ] || [ "$celsius" -gt 100 ]; }; then
        sd_err thermal "壳温超出合理范围(20-100℃): $celsius，忽略"
        return 1
    fi
    if [ "$celsius" -eq 0 ] && [ "$_sd_emul_last" = 0 ] && [ "$_sd_sh_last_ok" = 1 ]; then
        return 0
    fi
    if [ "$celsius" -ne 0 ] && [ "$celsius" = "$_sd_emul_last" ] && [ "$_sd_sh_last_ok" = 1 ]; then
        if sd_shell_verify "$celsius"; then
            _sd_sh_ok=1
            return 0
        fi
    fi
    _sd_emul_last=$celsius
    sd_shell_scan
    sd_shell_fmt_detect
    ms=$((celsius * 1000))

    if [ "$celsius" -eq 0 ]; then
        for e in $_sd_sh_zones; do
            z=${e%%:*}
            [ -e "$z/emul_temp" ] || continue
            printf '0\n' >"$z/emul_temp" 2>/dev/null && n=$((n + 1))
        done
        sd_shell_unbind
        _sd_sh_ok=1; _sd_sh_why=off
        _sd_sh_last_ok=1
        _sd_sh_max=""
        sd_shell_state_put
        sd_dbg thermal "关闭壳温模拟（$n 个节点归零，shell-temp 交还驱动）"
        return 0
    fi

    for e in $_sd_sh_zones; do
        z=${e%%:*}
        [ -e "$z/emul_temp" ] || continue
        printf '%s\n' "$ms" >"$z/emul_temp" 2>/dev/null && n=$((n + 1))
    done

    # /proc/shell-temp 关闭时不写 0，避免进低温保护；仅非 0 时按探测格式写入
    if [ -e "$SD_SHELL_TEMP" ]; then
        sd_shell_proc_write "$ms" && ps=1
    fi

    if [ "$n" -gt 0 ] || [ "$ps" = 1 ]; then
        ok=1
    fi

    if [ "$ok" = 0 ]; then
        [ "${SD_SHELL_BIND:-0}" = 1 ] && sd_shell_bind "$celsius" && wz=1
        _sd_sh_ok=0
        if [ "$wz" = 1 ] && sd_shell_verify "$celsius"; then
            _sd_sh_ok=1
        fi
        if [ "$_sd_sh_n" = 0 ] && [ ! -e "$SD_SHELL_TEMP" ]; then
            _sd_sh_why=no_node
        elif [ "$wz" = 1 ]; then
            _sd_sh_why=bind_only
        else
            _sd_sh_why=write_fail
        fi
        _sd_sh_last_ok=$_sd_sh_ok
        sd_shell_state_put
        sd_warn thermal "壳温主路径写不进（zone=$_sd_sh_n shell-temp=$([ -e "$SD_SHELL_TEMP" ] && echo yes || echo no)）：$_sd_sh_why"
        return 1
    fi

    if sd_shell_verify "$celsius"; then
        _sd_sh_ok=1; _sd_sh_why=$([ "$wz" = 1 ] && echo bind || echo ok)
        _sd_sh_miss=0
    else
        _sd_sh_miss=$((_sd_sh_miss + 1))
        _sd_sh_ok=0
        _sd_sh_why=no_effect
        [ "$wz" = 1 ] && _sd_sh_why=bind_only
    fi
    _sd_sh_last_ok=$_sd_sh_ok
    sd_shell_state_put

    if [ "$_sd_sh_ok" = 1 ]; then
        sd_dbg thermal "壳温 ${celsius}℃ 生效（emul=$n proc=$ps 回读=${_sd_sh_max:-?}）"
    elif [ "$_sd_sh_miss" -le 1 ] || [ $((_sd_sh_miss % 20)) = 0 ]; then
        sd_warn thermal "壳温写了但没压住：目标 ${celsius}℃，回读 ${_sd_sh_max:-?}℃（emul=$n proc=$ps，第 $_sd_sh_miss 次）"
    fi
    return 0
}


sd_shell_emul() {
    local rc
    sd_shell_apply "$1"; rc=$?
    if [ "$rc" = 0 ] && [ "${_sd_sh_ok:-1}" = 1 ]; then _sd_emul_ok=1; else _sd_emul_ok=0; fi
    return $rc
}

_sd_batt_sp_last=""
_sd_batt_sp_on=0
_sd_charge_batt_sp=0
_sd_charge_batt_hot=0
_sd_batt_sp_hot=0
_sd_batt_sp_real=""

_sd_batt_temp_mounted() {
    local zt="$1" sf="$2" pm="${SD_PROC_MOUNTS:-/proc/mounts}"
    [ -n "$sf" ] && [ "$sf" -ef "$zt" ] 2>/dev/null && return 0
    [ -r "$pm" ] && awk -v m="$zt" '$2 == m { f = 1; exit } END { exit(f ? 0 : 1) }' "$pm" 2>/dev/null && return 0
    return 1
}

sd_spoof_batt_off() {
    local e z t n=0 pending=0
    _sd_zones_ready
    for e in $_sd_zones; do
        z=${e%%:*}
        t=${e#*:}
        sd_zone_in_scope "$t" batt || continue
        sd_spoof_file "$z" || continue
        if [ ! -e "$z/temp" ]; then
            pending=1
            continue
        fi
        if _sd_batt_temp_mounted "$z/temp" "$_sd_sf"; then
            if ! umount "$z/temp" 2>/dev/null && ! umount -l "$z/temp" 2>/dev/null; then
                pending=1
                continue
            fi
            if _sd_batt_temp_mounted "$z/temp" "$_sd_sf"; then
                pending=1
                continue
            fi
            n=$((n + 1))
        fi
        sd_spoof_unlink "$z"
    done
    if [ "$pending" = 1 ]; then
        _sd_batt_sp_on=1
        _sd_batt_sp_last=""
        sd_warn thermal "电池温区尚未完全恢复，保留记录等待重试"
        return 1
    fi
    _sd_batt_sp_last=""
    _sd_batt_sp_on=0
    _sd_charge_batt_sp=0
    [ "$n" -gt 0 ] && sd_dbg thermal "撤销电池温区伪装 $n 个"
    return 0
}


sd_charge_batt_spoof() {
    local want real tgt lim
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    [ "${_st_temp_mode:-}" = charge ] || return 0
    want=${_st_batt_spoof:-off}
    case "$want" in ''|off|0) ;; *) return 0 ;; esac

    if ! sd_batt_real_v; then
        _sd_batt_sp_real=""
        if [ "${_sd_charge_batt_sp:-0}" = 1 ] || [ "${_sd_batt_sp_on:-0}" = 1 ]; then
            sd_spoof_batt_off || return 1
            sd_warn thermal "电池真实温度读不到，撤销充电电池温区伪装（交还原厂）"
        else
            sd_spoof_batt_off >/dev/null 2>&1
        fi
        return 1
    fi
    real=$_sd_rv
    _sd_batt_sp_real=$real

    _sd_clamp "${_st_batt_stop_chg:-40}" 36 50 40
    lim=$_sd_rv

    if [ "$_sd_charge_batt_hot" = 1 ]; then
        if [ "$real" -le $((lim - 3)) ]; then
            _sd_charge_batt_hot=0
        else
            if [ "${_sd_charge_batt_sp:-0}" = 1 ] || [ "${_sd_batt_sp_on:-0}" = 1 ]; then
                sd_spoof_batt_off || return 1
                sd_warn thermal "电池真实 ${real}℃ 仍在 ${lim}℃ 滞回区，撤销充电电池温区伪装（降至 $((lim - 3))℃ 恢复）"
            fi
            return 0
        fi
    fi

    if [ "$real" -ge "$lim" ]; then
        _sd_charge_batt_hot=1
        if [ "${_sd_charge_batt_sp:-0}" = 1 ] || [ "${_sd_batt_sp_on:-0}" = 1 ]; then
            sd_spoof_batt_off || return 1
            sd_warn thermal "电池真实 ${real}℃ ≥ ${lim}℃，撤销充电电池温区伪装（降至 $((lim - 3))℃ 恢复）"
        fi
        return 0
    fi

    _sd_clamp "${_st_shell_temp:-30}" 20 33 30
    tgt=$_sd_rv
    [ "$tgt" -gt 34 ] && tgt=34

    if [ "$real" -le "$tgt" ]; then
        [ "${_sd_charge_batt_sp:-0}" = 1 ] && [ "$real" -lt "$tgt" ] && sd_spoof_batt_off
        return 0
    fi

    [ "$tgt" = "$_sd_batt_sp_last" ] && [ "${_sd_batt_sp_on:-0}" = 1 ] && { _sd_charge_batt_sp=1; return 0; }
    if sd_spoof_apply batt "$tgt" >/dev/null 2>&1; then
        _sd_batt_sp_last=$tgt
        _sd_batt_sp_on=1
        _sd_charge_batt_sp=1
    fi
    return 0
}


sd_batt_sp_guard() {
    local want real lim
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    want=${_st_batt_spoof:-off}
    case "$want" in
        ''|off|0)
            [ "${_st_temp_mode:-}" = charge ] && [ "${_sd_charge_batt_sp:-0}" = 1 ] && return 0
            _sd_batt_sp_hot=0
            [ "${_sd_batt_sp_on:-0}" = 1 ] && sd_spoof_batt_off
            return 0 ;;
        *[!0-9]*) sd_spoof_batt_off; return 1 ;;
    esac
    [ "$want" -ge 20 ] && [ "$want" -le 45 ] || { sd_spoof_batt_off; return 1; }
    [ "${_st_temp_mode:-off}" = off ] && { _sd_batt_sp_hot=0; sd_spoof_batt_off; return 0; }
    if [ "${_st_temp_mode:-}" = charge ]; then
        sd_batt_status_v
        case "$_sd_rv" in
            Charging|Full) ;;
            *) [ "${_sd_batt_sp_on:-0}" = 1 ] && sd_spoof_batt_off; return 0 ;;
        esac
    fi

    if ! sd_batt_real_v; then
        _sd_batt_sp_real=""
        if [ "${_sd_batt_sp_on:-0}" = 1 ]; then
            sd_spoof_batt_off || return 1
            sd_warn thermal "电池真实温度读不到，撤销电池温区伪装（交还原厂）"
        else
            sd_spoof_batt_off >/dev/null 2>&1
        fi
        return 1
    fi
    real=$_sd_rv
    _sd_batt_sp_real=$real

    _sd_clamp "${_st_batt_stop:-44}" 36 50 44
    lim=$_sd_rv

    if [ "$_sd_batt_sp_hot" = 1 ]; then
        if [ "$real" -le $((lim - 3)) ]; then
            _sd_batt_sp_hot=0
        else
            if [ "${_sd_batt_sp_on:-0}" = 1 ]; then
                sd_spoof_batt_off || return 1
                sd_warn thermal "电池真实 ${real}℃ 仍在 ${lim}℃ 滞回区，撤销电池温区伪装（降至 $((lim - 3))℃ 恢复）"
            fi
            return 0
        fi
    fi

    if [ "$real" -ge "$lim" ]; then
        _sd_batt_sp_hot=1
        if [ "${_sd_batt_sp_on:-0}" = 1 ]; then
            sd_spoof_batt_off || return 1
            sd_warn thermal "电池真实 ${real}℃ ≥ ${lim}℃，撤销电池温区伪装（降至 $((lim - 3))℃ 恢复）"
        fi
        return 0
    fi

    [ "$want" = "$_sd_batt_sp_last" ] && [ "${_sd_batt_sp_on:-0}" = 1 ] && return 0
    if sd_spoof_apply batt "$want" >/dev/null 2>&1; then
        _sd_batt_sp_last=$want
        _sd_batt_sp_on=1
    fi
    return 0
}


_sd_hot_cut=0

sd_hot_cutoff_chk() {
    local lim real=""
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    [ "${_st_temp_mode:-off}" = off ] && { _sd_hot_cut=0; return 1; }
    lim=${_st_hot_cutoff:-off}
    case "$lim" in ''|off|*[!0-9]*) _sd_hot_cut=0; return 1 ;; esac
    [ "$lim" -ge 42 ] && [ "$lim" -le 55 ] || { _sd_hot_cut=0; return 1; }

    sd_batt_real_v && real=$_sd_rv
    if [ -z "$real" ] && sd_pick_sentinel_v; then
        sd_sentinel_temp_v "$_sd_rv" && real=$_sd_rv
    fi

    if [ "$_sd_hot_cut" != 1 ]; then
        if [ -n "$real" ] && [ "$real" -ge "$lim" ]; then
            _sd_hot_cut=1
            sd_shell_emul 0
            sd_scr_release
            sd_uf_release "高温保护"
            sd_unlock_restore
            sd_spoof_batt_off
            [ -n "${_st_core_temp:-}" ] && [ "$_st_core_temp" != off ] && sd_spoof_clear_scope core
            [ -n "${_st_noncore_temp:-}" ] && [ "$_st_noncore_temp" != off ] && sd_spoof_clear_scope noncore
            _sd_last_out=0
            sd_warn thermal "高温保护触发：真实 ${real}℃ ≥ ${lim}℃，已临时撤回伪装与接管（降至 $((lim - 3))℃ 恢复）"
            return 0
        fi
        return 1
    fi

    if [ -n "$real" ] && [ "$real" -le $((lim - 3)) ]; then
        _sd_hot_cut=0
        sd_info thermal "高温保护解除：真实 ${real}℃ ≤ $((lim - 3))℃，恢复策略"
        return 1
    fi
    _sd_last_out=0
    return 0
}


sd_spoof_request() {
    [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
    : >"$SD_SPOOF_FLAG" 2>/dev/null
}

sd_spoof_pending() {
    [ -f "$SD_SPOOF_FLAG" ] || return 0
    local c nc ok=1 n=0
    read -r n 2>/dev/null <"$SD_SPOOF_FLAG"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac

    c=${_st_core_temp:-off}
    case "$c" in ''|off) ;; *)
        sd_valid_temp "$c" && sd_spoof_apply core "$c" || ok=0 ;;
    esac
    nc=${_st_noncore_temp:-off}
    case "$nc" in ''|off) ;; *)
        sd_valid_temp "$nc" && sd_spoof_apply noncore "$nc" || ok=0 ;;
    esac

    if [ "$ok" = 1 ]; then
        rm -f "$SD_SPOOF_FLAG" 2>/dev/null
        sd_info thermal "守护补齐伪装请求（core=${c:-off} noncore=${nc:-off}）"
    elif [ "$n" -ge 8 ]; then
        rm -f "$SD_SPOOF_FLAG" 2>/dev/null
        sd_warn thermal "伪装请求连续 8 次无法落地，已放弃；用 diag 看温区是否可读"
    else
        printf '%s\n' "$((n + 1))" >"$SD_SPOOF_FLAG" 2>/dev/null
    fi
    return 0
}


# /my_stock 与 /my_product 是 ColorOS 14+ 新起的配置分区，OPPO 把一半温控表
# 挪到了这里。以前只扫 vendor/odm，这些表从未被改写，高温保护照旧生效。
SD_CFG_DIRS="/vendor/etc /odm/etc /my_stock/etc /my_product/etc /system/vendor/etc /system/system_ext/etc /vendor/qti/etc"

sd_count_tags() { grep -o '<[/]*[A-Za-z_]' "$1" 2>/dev/null | wc -l | tr -d ' '; }

sd_xml_balanced() {
    local o c
    o=$(grep -o '<[A-Za-z_][^<>]*>' "$1" 2>/dev/null | grep -vcE '/[[:space:]]*>$')
    c=$(grep -o '</[A-Za-z_][^<>]*>' "$1" 2>/dev/null | wc -l | tr -d ' ')
    case "$o" in ''|*[!0-9]*) o=0 ;; esac
    case "$c" in ''|*[!0-9]*) c=0 ;; esac
    [ "$o" = "$c" ]
}

# 不少 ROM 的温控 XML 带 UTF-8 BOM（EF BB BF），head -c 1 取到的是 0xEF。
# 旧实现据此判定"非 XML"并整份丢弃，日志里表现为"校验失败(非 XML)"，
# 结果 sys_thermal_control_config.xml 从未被覆盖。这里跳过 BOM 再看首字节。
sd_xml_lead_ok() {
    local c
    c=$(head -c 1 "$1" 2>/dev/null)
    [ "$c" = "<" ] && return 0
    if command -v od >/dev/null 2>&1; then
        [ "$(head -c 3 "$1" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n')" = "efbbbf" ] || return 1
    fi
    [ "$(tail -c +4 "$1" 2>/dev/null | head -c 1)" = "<" ]
}

# 取参考文件的 SELinux 上下文。先取文件本身，再退到所在目录。
# ls -Z 的列序在 GNU / toybox 下不一致，所以直接按 u:object_r:xxx:sN 提串。
# SD_CTX_OVERRIDE 用于强制指定（老 ROM 的 ls 不带 -Z，或仿真测试）。
sd_file_ctx() {
    local c
    [ -n "$SD_CTX_OVERRIDE" ] && { printf '%s' "$SD_CTX_OVERRIDE"; return 0; }
    c=$(ls -Zd "$1" 2>/dev/null | grep -o 'u:object_r:[A-Za-z0-9_]*:s[0-9]*' | head -n 1)
    [ -n "$c" ] && { printf '%s' "$c"; return 0; }
    c=$(ls -Zd "${1%/*}" 2>/dev/null | grep -o 'u:object_r:[A-Za-z0-9_]*:s[0-9]*' | head -n 1)
    [ -n "$c" ] && { printf '%s' "$c"; return 0; }
    return 1
}

# toybox 的 chcon 不认 GNU 的 --reference，直接调用必然失败
# （日志里"3/3 chcon 失败"就是这条）。改成先试 --reference，不行就显式设。
sd_chcon_ref() {
    local ctx
    chcon --reference="$1" "$2" 2>/dev/null && return 0
    ctx=$(sd_file_ctx "$1") || return 1
    chcon "$ctx" "$2" 2>/dev/null
}

# chmod / chown 的 --reference 同样是 GNU 扩展，toybox 不认时退回显式值。
sd_chmod_ref() {
    local m
    chmod --reference="$1" "$2" 2>/dev/null && return 0
    m=$(stat -c %a "$1" 2>/dev/null) || return 1
    [ -n "$m" ] && chmod "$m" "$2" 2>/dev/null
}

sd_chown_ref() {
    local ug
    chown --reference="$1" "$2" 2>/dev/null && return 0
    ug=$(stat -c '%u:%g' "$1" 2>/dev/null) || return 1
    [ -n "$ug" ] && chown "$ug" "$2" 2>/dev/null
}

sd_verify_xml() {
    local a b
    [ -s "$2" ] || { sd_warn override "校验失败(空文件): $2"; return 1; }
    sd_xml_lead_ok "$2" || { sd_warn override "校验失败(非 XML): $2"; return 1; }
    sd_xml_balanced "$1" || { sd_warn override "校验失败(原件不配平，拒绝): $1"; return 1; }
    sd_xml_balanced "$2" || { sd_warn override "校验失败(产物不配平): $2"; return 1; }
    a=$(sd_count_tags "$1")
    b=$(sd_count_tags "$2")
    [ "$a" = "$b" ] || { sd_warn override "校验失败(标签数 $a → $b): $2"; return 1; }
    return 0
}


sd_verify_json() {
    local a b
    [ -s "$2" ] || return 1
    a=$(grep -o '[{}]' "$1" 2>/dev/null | wc -l | tr -d ' ')
    b=$(grep -o '[{}]' "$2" 2>/dev/null | wc -l | tr -d ' ')
    [ "$a" = "$b" ] || { sd_warn override "校验失败(括号数 $a → $b): $2"; return 1; }
    return 0
}


sd_xf_hightemp() {
    local names
    names=$(grep -o '[A-Za-z_]\{1,\}="true"' "$1" 2>/dev/null | sort -u | sed 's/="true"//' | tr '\n' ' ')
    [ -n "$names" ] && sd_info override "高温保护翻转: ${names}"
    sed -e 's/\([A-Za-z_]\{1,\}="\)true\("\)/\1false\2/g' -e 's/>true</>false</g' "$1" 2>/dev/null >"$2"
}

sd_xf_control() {
    sed 's/\([A-Za-z_]\{1,\}="\)true\("\)/\1false\2/g' "$1" 2>/dev/null >"$2"
}

# 温度等级 → 帧率表：统一写 144（ColorOS 中越界值等效「不限制」，系统保持最高档；
# 改成文件内最大值 120 在部分 120Hz ROM 上反而触发切档失败回落 60 帧）。
sd_xf_fps() {
    sed 's/fps="[0-9.]\{1,\}"/fps="144"/g' "$1" 2>/dev/null >"$2"
}

sd_xf_legacy() {
    sed '/[Ee]nable/ s/>1</>0</g' "$1" 2>/dev/null >"$2"
}

sd_xf_chargejson() {
    sed 's/150,450\]/150,550]/g' "$1" 2>/dev/null >"$2"
}

sd_xf_qega() {
    # 取样点只在电池伪装打开时才指向 battery。battery 与 xo-therm 默认都不在
    # 伪装范围（sd_zone_class 里 battery/board 两类被隔离），把取样点从前者
    # 换成后者等于「伪装白做」——3.1.0~3.1.3 的自相矛盾。batt_spoof 关闭时
    # 保持原厂链路，改写成自己等于不动。
    local sn=xo-therm
    [ "$(sd_state_get batt_spoof off)" != off ] && sn=battery
    sed \
        -e "s/\(SkinTemperatureNode:[[:space:]]*\)xo-therm/\1$sn/" \
        -e '/^100001/s/^100001\([[:space:]]\{1,\}\)hok[[:space:]]\{1,\}48000[[:space:]]\{1,\}1200/180001\1hok         55000          2000/' \
        -e '/^0[[:space:]]\{1,\}adaptive/s/50000/55000/' \
        "$1" 2>/dev/null >"$2"
}

# 返回值：0 改写完成；2 主动跳过（格式不像温度曲线，保持原厂）；1 真失败
sd_xf_curve() {
    local n
    # 先数「三列整数」的行：一条都没有说明不是这个格式，原样保留，别乱动。
    n=$(awk -F, '/^[0-9]+,[0-9]+,[0-9]+$/ {n++} END{print n+0}' "$2" 2>/dev/null)
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" -gt 0 ] || return 2
    # 列语义探测：首列是 0.1℃ 量级的温度轴。判据放三关：
    #   1) 所有值 ≤600（0.1℃ 的 60℃ 上限）；
    #   2) 去掉 0 之后单调（升或降都行，有些机型从高温往低温排）；
    #   3) 非零部分最大值 ≥100 —— 这是区分「0.1℃」和「℃ 整数」的关键：
    #      25,30,35℃ 那种整数表最大值只有 35，+120 会变成 145，必须跳过。
    # 0 允许出现在任意位置：低温保护段常写成 0,50,250，整份跳过会白丢一台机型。
    # 拿不准就跳过：宁可保持原厂，也不要把温度轴整体错位。
    awk -F, 'BEGIN{ok=1;n=0;nz=0;mx=0;prev=-1;dir=0}
        /^[0-9]+,[0-9]+,[0-9]+$/ {
            v=$1+0; n++
            if (v>600) { ok=0; next }
            if (v==0) next
            if (nz>0) {
                if (v>prev) { if (dir<0) ok=0; dir=1 }
                else if (v<prev) { if (dir>0) ok=0; dir=-1 }
            }
            prev=v; nz++
            if (v>mx) mx=v
        }
        END{ if (n==0 || nz<2 || mx<100) ok=0; exit ok?0:1 }' "$2" 2>/dev/null || return 2
    awk -F, -v off="$1" 'BEGIN{OFS=","}
        /^[0-9]+,[0-9]+,[0-9]+$/ { $1=$1+off; if ($1>600) $1=600; print; next }
        { print }' "$2" 2>/dev/null >"$3"
}

sd_transform() {
    local src="$1" dst="$2" tmp rc=1 kind=xml bk
    tmp="$dst.sdtmp"

    # 源读不到（分区缺项、inode 已失效）属于环境问题，不是模块故障：静默跳过。
    # 以前这里会一路走到 sd_xf_* 返回非 0，然后记一条 E "改写失败"——那类机器
    # 每次开机都刷一批假错误，看起来像模块坏了，实际只是 ROM 里没有这份配置。
    [ -r "$src" ] || return 2

    bk="$SD_BACKUP$src"
    if [ ! -f "$bk" ]; then
        mkdir -p "$(dirname "$bk")" 2>/dev/null
        # 备份是给用户手取的存档（$SD_DATA/backup$src），模块不会自动回滚它。
        # 失败要留痕：以前 2>/dev/null 把错误吞了，目录建了文件没有，事后想取原件才发现是空的。
        cp -p "$src" "$bk" 2>/dev/null || sd_warn override "备份失败: $src"
    fi
    mkdir -p "$(dirname "$dst")" 2>/dev/null

    case "${src##*/}" in
        sys_high_temp_protect_*.xml)   sd_xf_hightemp "$src" "$tmp"; rc=$? ;;
        sys_thermal_control_config*.xml) sd_xf_control "$src" "$tmp"; rc=$? ;;
        thermallevel_to_fps.xml)       sd_xf_fps "$src" "$tmp"; rc=$? ;;
        sys_thermal_config.xml)        sd_xf_legacy "$src" "$tmp"; rc=$? ;;
        devices_config.json)           kind=json; sd_xf_chargejson "$src" "$tmp"; rc=$? ;;
        QEGA_Config.txt)               kind=text; sd_xf_qega "$src" "$tmp"; rc=$? ;;
        charging_*.txt)                kind=text; sd_xf_curve "$(sd_state_int curve_offset 120 0 300)" "$src" "$tmp"; rc=$? ;;
        *) return 1 ;;
    esac

    if [ "$rc" -ne 0 ]; then
        rm -f "$tmp"
        # 2 = 主动跳过：格式不是温度曲线，保持原厂，不算故障。
        [ "$rc" = 2 ] && { sd_warn override "跳过改写(格式不符): $src"; return 2; }
        sd_err override "改写失败: $src"
        return 1
    fi

    case "$kind" in
        xml)   sd_verify_xml "$src" "$tmp" || { rm -f "$tmp"; return 1; } ;;
        json)  sd_verify_json "$src" "$tmp" || { rm -f "$tmp"; return 1; } ;;
        text)  [ -s "$tmp" ] || { rm -f "$tmp"; return 1; } ;;
        empty) [ -f "$tmp" ] || { rm -f "$tmp"; return 1; } ;;
    esac

    if cmp -s "$tmp" "$src"; then
        rm -f "$tmp"
        sd_warn override "改写无差异: $src（目标值已是期望值，或格式不匹配）"
        return 3
    fi

    mv -f "$tmp" "$dst" 2>/dev/null || { rm -f "$tmp"; return 1; }
    return 0
}


sd_fingerprint() {
    local vc off bs
    # 规范键名是 versionCode（Magisk/KernelSU 都按这个读），旧版曾写成全小写，
    # 这里两个都试一次，升级过程中不会因为读到空值把指纹打成 0。
    vc=$(sd_prop_get versionCode)
    [ -n "$vc" ] || vc=$(sd_prop_get versioncode)
    off=$(sd_state_int curve_offset 120 0 300)
    bs=$(sd_state_get batt_spoof off)
    printf '%s-%s-%s-%s-%s' \
        "$(getprop ro.build.display.id)" \
        "$(getprop ro.build.version.security_patch)" \
        "${vc:-0}" "$off" "$bs"
}

# 产物自检：改写只是文本替换，语义可能被改坏。只查两条能确定的：
#   - 高温保护 XML 里不应再有 ="true"（否则等于没关）
#   - charging_*.txt 行数应与原件一致（改写只动第一列）
# 只记 W，不改行为：自检失败说明这份配置可能不适用，用户可从日志定位。
sd_override_selftest() {
    local f s n m
    find "$SD_OVERRIDES" -type f -name 'sys_high_temp_protect_*.xml' 2>/dev/null |
        while IFS= read -r f; do
            s=$(grep -c '="true"' "$f" 2>/dev/null)
            [ "${s:-0}" = 0 ] || sd_warn override "自检: ${f#"$SD_OVERRIDES"/} 仍有 $s 处 true"
        done
    find "$SD_OVERRIDES" -type f -name 'charging_*.txt' 2>/dev/null |
        while IFS= read -r f; do
            s="$SD_BACKUP/${f#"$SD_OVERRIDES"/}"
            [ -f "$s" ] || continue
            n=$(wc -l <"$s" 2>/dev/null | tr -d ' ')
            m=$(wc -l <"$f" 2>/dev/null | tr -d ' ')
            [ "$n" = "$m" ] || sd_warn override "自检: ${f#"$SD_OVERRIDES"/} 行数 $n → $m"
        done
    return 0
}


sd_ovr_file_count() {
    local n
    n=$(find "$SD_OVERRIDES" -type f 2>/dev/null | wc -l | tr -d ' ')
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    printf '%s' "$n"
}

sd_build_overrides() {
    local fp base f rel lf ok skip fail same _fc _seen_real _real
    fp=$(sd_fingerprint)

    # 用户用 `action.sh overrides off` 关掉配置改写时，一个文件也不生成。
    # 温度伪装走 emul_temp，与配置层无关，不受影响——这是把「配置的锅」
    # 和「伪装的锅」分开的必要开关。
    if [ "$(sd_state_get overrides_off 0)" = 1 ]; then
        sd_info override "配置改写已关闭(overrides off)，跳过生成"
        return 0
    fi

    case "$SD_OVERRIDES" in
        ""|/|/files) sd_err override "覆盖层路径异常($SD_OVERRIDES)，中止"; return 1 ;;
    esac

    _fc=$(sd_ovr_file_count)
    if [ -f "$SD_BUILT" ] && [ "$(cat "$SD_BUILT" 2>/dev/null)" = "$fp" ]; then
        if [ "$_fc" -gt 0 ]; then
            sd_info override "配置已是最新($fp)，沿用 $_fc 个文件"
            return 0
        fi
        sd_warn override "指纹一致但覆盖层是空的（只有目录残骸），重建"
    fi

    sd_info override "开始生成，指纹=$fp"
    rm -rf "$SD_OVERRIDES"
    mkdir -p "$SD_OVERRIDES" "$SD_RUN" 2>/dev/null

    lf="$SD_RUN/ovr.list"
    _seen_real=""
    for base in $SD_CFG_DIRS; do
        [ -d "$base" ] || continue
        _real=$(cd "$base" 2>/dev/null && pwd -P 2>/dev/null) || _real=$base
        case " $_seen_real " in
            *" $_real "*) continue ;;
        esac
        _seen_real="$_seen_real $_real"
        # 用文件重定向而不是管道：管道会让 while 落进子 shell，计数全丢。
        find "$base" -maxdepth 2 -type f \( \
            -name 'sys_high_temp_protect_*.xml' -o \
            -name 'sys_thermal_control_config*.xml' -o \
            -name 'thermallevel_to_fps.xml' -o \
            -name 'sys_thermal_config.xml' -o \
            -name 'devices_config.json' -o \
            -name 'QEGA_Config.txt' -o \
            -name 'charging_*.txt' \
            \) 2>/dev/null >"$lf"
        ok=0; skip=0; fail=0; same=0
        while IFS= read -r f; do
            rel="${f#/}"
            sd_transform "$f" "$SD_OVERRIDES/$rel"
            case $? in
                0) ok=$((ok + 1)) ;;
                2) skip=$((skip + 1)) ;;
                3) same=$((same + 1)) ;;
                *) fail=$((fail + 1)) ;;
            esac
        done <"$lf"
        [ $((ok + skip + same + fail)) -gt 0 ] &&
            sd_info override "${base#/}: 改写 $ok · 无差异 $same · 跳过 $skip · 失败 $fail"
    done
    rm -f "$lf" 2>/dev/null

    sd_override_selftest

    printf '%s' "$fp" 2>/dev/null >"$SD_BUILT"
    sd_info override "扫描: $(for _d in $SD_CFG_DIRS; do [ -d "$_d" ] && printf '%s ' "${_d#/}"; done)"
    _fc=$(sd_ovr_file_count)
    if [ "$_fc" -eq 0 ]; then
        sd_warn override "生成结果为空：本机没有可改写的配置，或本轮源文件不可读"
    else
        sd_info override "生成完成，文件数=$_fc"
    fi
}

SD_NM_ROOT="$MODDIR/system"
SD_NM_LIST="$SD_DATA/nm.list"

sd_nm_active() {
    local adb="${SD_ADB:-/data/adb}" d
    for d in "$adb/modules/meta-nomount" "$adb/modules/nomount"; do
        [ -d "$d" ] || continue
        [ -f "$d/disable" ] && continue
        [ -f "$d/remove" ] && continue
        return 0
    done
    return 1
}

SD_MM_DIRS="/modules/meta-hybrid_mount
/modules/hybrid_mount
/modules/meta-magic_mount
/modules/meta-magic_mount-rs
/modules/meta-mm
/modules/magic_mount
/modules/mountify"

sd_mm_active() {
    local adb="${SD_ADB:-/data/adb}" d
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        d="$adb$d"
        [ -d "$d" ] || continue
        [ -f "$d/disable" ] && continue
        [ -f "$d/remove" ] && continue
        _sd_mm=$d
        return 0
    done <<EOF
$SD_MM_DIRS
EOF
    return 1
}

sd_mm_name() {
    sd_mm_active || return 1
    case "${_sd_mm##*/}" in
        *hybrid*)  printf 'Hybrid Mount' ;;
        mountify*) printf 'Mountify' ;;
        *)         printf 'Magic Mount' ;;
    esac
}

SD_NM_META="$SD_RUN/nm.meta"

sd_nm_bin() {
    local adb="${SD_ADB:-/data/adb}" b m
    for b in \
        "$adb/modules/meta-nomount/bin/arm64-v8a/nomount" \
        "$adb/modules/meta-nomount/bin/arm64/nomount" \
        "$adb/modules/nomount/bin/arm64-v8a/nomount" \
        "$adb/modules/nomount/bin/arm64/nomount" \
        "$adb/modules/meta-nomount/nm" \
        "$adb/modules/nomount/nm" \
        "$adb/modules/meta-nomount"/nm* "$adb/modules/nomount"/nm* \
        "$adb/modules/meta-nomount"/bin/*/nm* "$adb/modules/nomount"/bin/*/nm* \
        "$adb/modules/meta-nomount"/bin/*/nomount "$adb/modules/nomount"/bin/*/nomount \
        "$(command -v nm 2>/dev/null)" "$(command -v nomount 2>/dev/null)"
    do
        [ -n "$b" ] && [ -x "$b" ] || continue
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 "$b" ver >/dev/null 2>&1 && { _sd_rv=$b; return 0; }
        else
            "$b" ver >/dev/null 2>&1 && { _sd_rv=$b; return 0; }
        fi
    done
    return 1
}

sd_nm_health() {
    local b
    sd_nm_bin || { _sd_nm_why="找不到 nm 命令（NoMount 未安装或路径不同）"; return 1; }
    b=$_sd_rv
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 "$b" ver >/dev/null 2>&1 || { _sd_nm_why="NoMount 无响应（nm ver 超时）"; return 1; }
    else
        "$b" ver >/dev/null 2>&1 || { _sd_nm_why="NoMount 无响应（nm ver 失败）"; return 1; }
    fi
    return 0
}


sd_nm_meta_rescan() {
    local cur="$SD_RUN/nm.meta.new" rel
    : >"$cur" 2>/dev/null || return 1
    [ -s "$SD_NM_LIST" ] || return 0
    while IFS= read -r rel; do
        case "$rel" in ''|*..*) continue ;; esac
        [ -e "/$rel" ] || continue
        if [ -f "$SD_NM_ROOT/$rel" ]; then
            printf '%s\n' "$rel" >>"$cur"
        fi
    done <"$SD_NM_LIST"
    if [ -s "$SD_NM_META" ] && command -v cmp >/dev/null 2>&1; then
        cmp -s "$SD_NM_META" "$cur" 2>/dev/null && { rm -f "$cur" 2>/dev/null; return 1; }
    fi
    return 0
}


sd_nm_needs_inject() {
    sd_nm_active || return 1
    [ -s "$SD_NM_LIST" ] || return 1
    [ -s "$SD_NM_META" ] || return 0
    sd_nm_meta_rescan
    case $? in
        0) rm -f "$SD_RUN/nm.meta.new" 2>/dev/null; return 0 ;;
        *) rm -f "$SD_RUN/nm.meta.new" 2>/dev/null; return 1 ;;
    esac
}

sd_nm_mirror() {
    local rel src dst cur="$SD_RUN/nm.cur" miss=0 found x
    [ -d "$SD_OVERRIDES" ] || return 2
    mkdir -p "$SD_RUN" 2>/dev/null
    : >"$cur" 2>/dev/null || return 2

    ( cd "$SD_OVERRIDES" 2>/dev/null || exit 1
      find . -type f 2>/dev/null | while IFS= read -r rel; do
          rel="${rel#./}"
          src="$SD_OVERRIDES/$rel"
          dst="$SD_NM_ROOT/$rel"
          mkdir -p "${dst%/*}" 2>/dev/null || continue
          if [ -f "$dst" ]; then
              cat "$src" >"$dst" 2>/dev/null || cp -f "$src" "$dst" 2>/dev/null
          else
              cp -f "$src" "$dst" 2>/dev/null
          fi
          [ -f "$dst" ] || continue
          if [ -e "/$rel" ]; then
              sd_chmod_ref "/$rel" "$dst"
              sd_chown_ref "/$rel" "$dst"
              sd_chcon_ref "/$rel" "$dst"
          fi
          printf '%s\n' "$rel"
      done ) >"$cur"

    if [ ! -s "$cur" ]; then
        # 一个覆盖文件都没产出：把上一轮的镜像目录和 nm.list 一起清掉。
        if [ -n "$(ls -A "$SD_NM_ROOT" 2>/dev/null)" ] || [ -s "$SD_NM_LIST" ]; then
            rm -rf "$SD_NM_ROOT" 2>/dev/null
            rm -f "$SD_NM_LIST" 2>/dev/null
            sd_info mount "无覆盖文件，已清空 NoMount 镜像与清单"
        fi
        return 2
    fi

    if [ -s "$SD_NM_LIST" ]; then
        while IFS= read -r rel; do
            case "$rel" in ''|*..*) continue ;; esac
            found=0
            while IFS= read -r x; do
                [ "$x" = "$rel" ] && { found=1; break; }
            done <"$cur"
            [ "$found" = 1 ] || { rm -f "$SD_NM_ROOT/$rel" 2>/dev/null; miss=1; }
        done <"$SD_NM_LIST"
    fi

    [ "$miss" = 1 ] && { cp -f "$cur" "$SD_NM_LIST" 2>/dev/null; return 0; }
    if command -v cmp >/dev/null 2>&1; then
        cmp -s "$SD_NM_LIST" "$cur" 2>/dev/null && return 1
    fi
    cp -f "$cur" "$SD_NM_LIST" 2>/dev/null
    return 0
}


sd_nm_reload() {
    local lock="$SD_RUN/nm.lock" lt=0 rc now
    _sd_nm_ok=0; _sd_nm_bad=0; _sd_nm_why=""

    # 先问一句再动手。NoMount 不应答时连 del 都不发 —— 规则活在内核里，
    # 删掉却加不回来，比不注入更糟。
    sd_nm_health || return 1
    [ -s "$SD_NM_LIST" ] || { _sd_nm_why="nm.list 为空"; return 1; }

    mkdir -p "$SD_RUN" 2>/dev/null
    if ! mkdir "$lock" 2>/dev/null; then
        [ -f "$lock/at" ] && read -r lt 2>/dev/null <"$lock/at"
        case "$lt" in ''|*[!0-9]*) lt=0 ;; esac
        now=$(qc_up)
        case "$now" in ''|*[!0-9]*) now=0 ;; esac
        # now < lt 是上一次开机留下的锁（uptime 归零），直接作废
        [ "$now" -lt "$lt" ] && lt=0
        if [ $((now - lt)) -lt 60 ]; then
            _sd_nm_why="另一处正在注入，本轮跳过"; return 1
        fi
        rm -rf "$lock" 2>/dev/null
        mkdir "$lock" 2>/dev/null || { _sd_nm_why="另一处正在注入，本轮跳过"; return 1; }
    fi
    printf '%s\n' "$(qc_up)" >"$lock/at" 2>/dev/null

    _sd_nm_reload_locked
    rc=$?
    rm -rf "$lock" 2>/dev/null
    return $rc
}

_sd_nm_reload_locked() {
    local b rel ok=0 bad=0 firstbad="" tmo=""
    b=$_sd_rv
    command -v timeout >/dev/null 2>&1 && tmo="timeout 10"
    if [ -s "$SD_NM_META" ]; then
        while IFS= read -r rel; do
            case "$rel" in ''|*..*) continue ;; esac
            $tmo "$b" del "/$rel" >/dev/null 2>&1
        done <"$SD_NM_META"
    fi
    : >"$SD_NM_META.tmp" 2>/dev/null
    while IFS= read -r rel; do
        case "$rel" in ''|*..*) continue ;; esac
        [ -f "$SD_NM_ROOT/$rel" ] || { bad=$((bad + 1)); [ -n "$firstbad" ] || firstbad="/$rel"; continue; }
        [ -e "/$rel" ] || continue
        $tmo "$b" del "/$rel" >/dev/null 2>&1
        if $tmo "$b" add "$SD_NM_ROOT/$rel" "/$rel" >/dev/null 2>&1; then
            printf '%s\n' "$rel" >>"$SD_NM_META.tmp"
            ok=$((ok + 1))
        else
            bad=$((bad + 1))
            [ -n "$firstbad" ] || firstbad="/$rel"
        fi
    done <"$SD_NM_LIST"
    mv -f "$SD_NM_META.tmp" "$SD_NM_META" 2>/dev/null
    _sd_nm_ok=$ok; _sd_nm_bad=$bad
    [ "$ok" -gt 0 ] && [ "$bad" -eq 0 ] && return 0
    if [ "$bad" -gt 0 ]; then
        _sd_nm_why="nm add 成功 $ok 失败 $bad（首个失败 ${firstbad:-?}）"
    else
        _sd_nm_why="nm.list 无有效目标（目标路径在系统上都不存在）"
    fi
    return 1
}

sd_nm_purge() {
    local rel b="" tmo=""
    sd_nm_health && b=$_sd_rv
    command -v timeout >/dev/null 2>&1 && tmo="timeout 10"
    if [ -s "$SD_NM_LIST" ]; then
        while IFS= read -r rel; do
            case "$rel" in ''|*..*) continue ;; esac
            [ -n "$b" ] && $tmo "$b" del "/$rel" >/dev/null 2>&1
            rm -f "$SD_NM_ROOT/$rel" 2>/dev/null
        done <"$SD_NM_LIST"
    fi
    : >"$SD_NM_LIST" 2>/dev/null
    : >"$SD_NM_META" 2>/dev/null
    find "$SD_NM_ROOT" -type d -empty -delete 2>/dev/null
    sd_info mount "已从 NoMount 撤下覆盖层"
    return 0
}


sd_nm_adopt() {
    local f rel n=0
    [ -d "$SD_NM_ROOT" ] || return 1
    [ -s "$SD_NM_LIST" ] && return 1
    mkdir -p "$SD_RUN" 2>/dev/null
    f="$SD_RUN/nm.cur"
    ( cd "$SD_NM_ROOT" 2>/dev/null || exit 1
      find . -type f 2>/dev/null | while IFS= read -r rel; do
          rel="${rel#./}"
          case "$rel" in ''|*..*) continue ;; esac
          printf '%s\n' "$rel"
      done ) >"$f" 2>/dev/null
    [ -s "$f" ] || return 1
    cp -f "$f" "$SD_NM_LIST" 2>/dev/null || return 1
    n=$(wc -l <"$f" 2>/dev/null | tr -d ' ')
    _sd_nm_ok=$n
    sd_warn mount "nm.list 丢失，已按镜像目录复原 ${n:-0} 条"
    return 0
}


sd_ovr_rebuild_guard() {
    local now last=0
    now=${SD_MW_UP:-$(qc_up)}
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    [ -f "$SD_RUN/ovr.try" ] && read -r last 2>/dev/null <"$SD_RUN/ovr.try"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    # 上一次开机的 uptime 时间戳不能挡住这次开机
    [ "$now" -lt "$last" ] && last=0
    [ $((now - last)) -lt 20 ] && return 1
    printf '%s\n' "$now" >"$SD_RUN/ovr.try" 2>/dev/null
    return 0
}


sd_mount_mode() {
    if sd_nm_active; then
        [ -s "$SD_NM_LIST" ] && { printf 'nomount'; return 0; }
        printf 'nomount-idle'; return 0
    fi
    if sd_mm_active; then
        [ -s "$SD_NM_LIST" ] && { printf 'meta'; return 0; }
        printf 'meta-idle'; return 0
    fi
    if sd_mounts_alive; then printf 'bind'; return 0; fi
    printf 'none'
}

sd_mount_overrides() {
    local src rel dst n=0 nchg=0 chgfail="$SD_RUN/chcon.fail" total mmn
    if [ "$(sd_state_get overrides_off 0)" = 1 ]; then
        sd_umount_overrides
        sd_info mount "配置改写已关闭(overrides off)，不挂载"
        return 0
    fi
    [ -d "$SD_OVERRIDES" ] || return 1

    total=$(sd_ovr_file_count)
    if [ "$total" -eq 0 ]; then
        : >"$SD_MOUNTS" 2>/dev/null
        if [ -f "$SD_BUILT" ] || [ -s "$SD_NM_LIST" ] || [ -d "$SD_NM_ROOT" ]; then
            if sd_ovr_rebuild_guard; then
                sd_warn mount "覆盖层产物为 0（$SD_OVERRIDES 为空），重建覆盖层"
                sd_build_overrides
                total=$(sd_ovr_file_count)
            fi
        fi
        if [ "$total" -eq 0 ]; then
            if sd_nm_adopt; then
                if sd_nm_reload >/dev/null 2>&1; then
                    sd_info mount "覆盖层为空，沿用 NoMount 现有镜像 ${_sd_nm_ok:-0} 个文件"
                else
                    sd_warn mount "沿用 NoMount 镜像失败（${_sd_nm_why:-未知}）"
                fi
                return 0
            fi
            sd_warn mount "没有可覆盖的配置（源文件缺失或本机无对应配置），温度伪装不受影响"
            return 0
        fi
        sd_info mount "覆盖层已重建，产物 $total 个"
    fi

    if sd_nm_active; then
        sd_nm_mirror
        case $? in
            1)
                : >"$SD_MOUNTS" 2>/dev/null
                if sd_nm_needs_inject; then
                    if sd_nm_reload; then
                        sd_info mount "NoMount 规则缺失，已补注入 ${_sd_nm_ok:-0} 个文件，无挂载"
                    else
                        sd_warn mount "NoMount 规则缺失且注入失败（${_sd_nm_why:-未知}）：面板能开就点一次「热加载」，面板卡住就重启手机"
                    fi
                else
                    sd_info mount "已交给 NoMount（内容原地更新，无挂载）"
                fi
                return 0 ;;
            0)
                : >"$SD_MOUNTS" 2>/dev/null
                if sd_nm_reload; then
                    sd_info mount "已交给 NoMount 注入，${_sd_nm_ok:-0} 个文件，无挂载"
                else
                    sd_warn mount "NoMount 注入失败（${_sd_nm_why:-未知}）：面板能开就点一次「热加载」，面板卡住就重启手机"
                fi
                return 0 ;;
            *)
                [ "$total" -gt 0 ] && sd_warn mount "NoMount 镜像写入失败，退回 bind mount" ;;
        esac
    fi

    if sd_mm_active; then
        mmn=$(sd_mm_name)
        sd_nm_mirror
        case $? in
            2) [ "$total" -gt 0 ] && sd_warn mount "$mmn 镜像写入失败，退回 bind mount" ;;
            *)
                : >"$SD_MOUNTS" 2>/dev/null
                sd_info mount "已交给 $mmn，system/ 下 $(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ') 个文件，开机挂载"
                return 0 ;;
        esac
    fi

    sd_umount_overrides
    : >"$chgfail"

    ( cd "$SD_OVERRIDES" 2>/dev/null || exit 1
      find . -type f 2>/dev/null | while IFS= read -r rel; do
          rel="${rel#./}"
          src="$SD_OVERRIDES/$rel"
          dst="/$rel"
          [ -e "$dst" ] || continue
          sd_chmod_ref "$dst" "$src"
          sd_chown_ref "$dst" "$src"
          sd_chcon_ref "$dst" "$src" || { echo "$dst" >>"$chgfail"; }
          umount -l "$dst" 2>/dev/null
          if mount -o bind "$src" "$dst" 2>/dev/null; then
              echo "$dst" >>"$SD_MOUNTS"
          else
              sd_err mount "挂载失败: $dst"
          fi
      done )

    n=$(sort -u "$SD_MOUNTS" 2>/dev/null | wc -l | tr -d ' ')
    nchg=$(wc -l 2>/dev/null <"$chgfail" | tr -d ' ')
    case "$nchg" in ''|*[!0-9]*) nchg=0 ;; esac
    [ "$nchg" -gt 0 ] && sd_warn mount "$nchg/$total 个文件 chcon 失败（清单: $chgfail）"
    sd_info mount "配置覆盖已挂载，累计 $n/$total 条"
}

# mountinfo 的 root（第 4 列）是源文件在所在文件系统内的路径，不含挂载点。
# /data 是独立分区时，/data/adb/modules/quickcharge/x 的 root 是 /adb/modules/quickcharge/x；
# 完整路径与去掉 /data 的内核形态都要认。
_sd_root_pfx() {
    local d
    for d in "${MODDIR:-}" "${SD_BACKUP:-}" "${SD_OVERRIDES:-}"; do
        d="${d%/}"
        [ -n "$d" ] || continue
        printf '%s/\n' "$d"
        case "$d" in
            /data/*) printf '/%s/\n' "${d#/data/}" ;;
        esac
    done
}

# 挂载源（mountinfo 的 root 字段）落在覆盖层目录下，才算「覆盖层真的挂上了」。
# 不再靠比较文件内容判断存活，避免无差异覆盖层把未挂载藏成「一切正常」。
sd_mounts_root_ok() {
    local mi="${SD_MOUNTINFO:-/proc/self/mountinfo}" d pfx
    [ -d "$SD_OVERRIDES" ] || return 1
    [ -r "$mi" ] || return 1
    d="${SD_OVERRIDES%/}"
    pfx="$d/"
    case "$d" in /data/*) pfx="$pfx|/${d#/data/}/" ;; esac
    awk -v P="$pfx" '
        BEGIN { n = split(P, a, "|") }
        {
            i = 0
            for (k = 1; k <= NF; k++) if ($k == "-") { i = k; break }
            if (i == 0 || $4 == "") next
            for (j = 1; j <= n; j++)
                if (a[j] != "" && index($4, a[j]) == 1) { f = 1; exit }
        }
        END { exit (f ? 0 : 1) }
    ' "$mi" 2>/dev/null
}

# 覆盖层三态判定：yes / partial / no。结果写入 _qc_mnt_state/_qc_mnt_hit/_qc_mnt_all/_qc_mnt_why。
qc_overrides_state_fill() {
    local pm="${SD_PROC_MOUNTS:-/proc/mounts}"
    _qc_mnt_state=no; _qc_mnt_hit=0; _qc_mnt_all=0; _qc_mnt_why=""
    if [ "$(sd_state_get overrides_off 0)" = 1 ]; then
        _qc_mnt_why="配置改写已关闭"
        return 1
    fi
    if sd_nm_active || sd_mm_active; then
        if [ -s "$SD_NM_LIST" ] && [ -d "$SD_NM_ROOT" ]; then
            _qc_mnt_all=$(grep -c . "$SD_NM_LIST" 2>/dev/null)
            case "$_qc_mnt_all" in ''|*[!0-9]*) _qc_mnt_all=0 ;; esac
            _qc_mnt_hit=$_qc_mnt_all
            _qc_mnt_why="元模块接管"
            _qc_mnt_state=yes
            return 0
        fi
        _qc_mnt_all=$(find "$SD_NM_ROOT" -type f 2>/dev/null | wc -l | tr -d ' ')
        case "$_qc_mnt_all" in ''|*[!0-9]*) _qc_mnt_all=0 ;; esac
        if [ ! -d "$SD_NM_ROOT" ]; then
            _qc_mnt_why="NoMount 已启用，但镜像目录 $SD_NM_ROOT 不存在（覆盖层没生成）"
        elif [ "$_qc_mnt_all" -eq 0 ]; then
            _qc_mnt_why="NoMount 已启用，镜像目录为空且 nm.list 为空（覆盖层没生成）"
        else
            _qc_mnt_why="NoMount 已启用，镜像有 $_qc_mnt_all 个文件但 nm.list 为空（清单丢了）"
        fi
        return 1
    fi
    [ -s "$SD_MOUNTS" ] || { _qc_mnt_why="mounts.list 为空"; return 1; }
    _qc_mnt_all=$(grep -c . "$SD_MOUNTS" 2>/dev/null)
    case "$_qc_mnt_all" in ''|*[!0-9]*) _qc_mnt_all=0 ;; esac
    _qc_mnt_hit=$(awk 'NR==FNR { if ($0!="") want[$0]=1; next }
                       ($2 in want) { hit[$2]=1 }
                       END { c=0; for (k in hit) c++; print c }' \
                  "$SD_MOUNTS" "$pm" 2>/dev/null)
    case "$_qc_mnt_hit" in ''|*[!0-9]*) _qc_mnt_hit=0 ;; esac
    if [ "$_qc_mnt_all" -gt 0 ] && [ "$_qc_mnt_hit" -ge "$_qc_mnt_all" ]; then
        _qc_mnt_why="全部挂上"
        _qc_mnt_state=yes
        return 0
    fi
    if [ "$_qc_mnt_hit" -gt 0 ]; then
        _qc_mnt_why="部分挂载"
        _qc_mnt_state=partial
        return 0
    fi
    if sd_mounts_root_ok; then
        _qc_mnt_why="mounts.list 对不上，但 mountinfo 里有本模块的挂载源"
        _qc_mnt_hit=1
        _qc_mnt_state=partial
        return 0
    fi
    _qc_mnt_why="没有本模块的挂载"
    return 1
}

qc_overrides_state() {
    qc_overrides_state_fill
    local rc=$?
    printf '%s' "$_qc_mnt_state"
    return "$rc"
}

sd_mounts_alive() {
    qc_overrides_state_fill >/dev/null
    [ "$_qc_mnt_state" != no ]
}

sd_mount_watch() {
    local st n=0 last=0 step gap now
    [ "$(sd_state_get overrides_off 0)" = 1 ] && return 0
    step=$(sed -n 's/^.*step=\([A-Za-z-]*\).*$/\1/p' "$SD_DATA/phase.pfs" 2>/dev/null | head -1)
    [ "$step" = safe-mode ] && return 0
    [ -f "$SD_RUN/mw.hold" ] && return 0
    qc_overrides_state_fill >/dev/null
    st=$_qc_mnt_state
    [ "$st" = yes ] && { rm -f "$SD_RUN/mw.state" "$SD_RUN/mw.hold" 2>/dev/null; return 0; }
    [ -f "$SD_BUILT" ] || [ -s "$SD_NM_LIST" ] || [ -d "$SD_NM_ROOT" ] || \
        [ -s "$SD_MOUNTS" ] || return 0
    [ -f "$SD_RUN/mw.state" ] && read -r last n 2>/dev/null <"$SD_RUN/mw.state"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    case "$n" in ''|*[!0-9]*) n=0 ;; esac

    now=${SD_MW_UP:-$(qc_up)}
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    # now < last 说明是上一次开机记的（uptime 归零），计数作废重来
    if [ "$now" -lt "$last" ]; then
        rm -f "$SD_RUN/mw.state" 2>/dev/null
        last=0; n=0
    fi
    case "$n" in
        0) gap=60 ;;
        1) gap=180 ;;
        2) gap=600 ;;
        *) return 0 ;;
    esac
    [ $(( now - last )) -ge "$gap" ] || return 0

    if sd_nm_active && ! sd_nm_health; then
        if [ "$now" -lt "${SD_NM_BOOT_GRACE:-180}" ]; then
            sd_info mount "NoMount 尚未就绪（${_sd_nm_why:-nm ver 超时}），稍后重试"
            return 0
        fi
        mkdir -p "$SD_RUN" 2>/dev/null
        : >"$SD_RUN/mw.hold" 2>/dev/null
        sd_warn mount "NoMount 无响应（${_sd_nm_why:-nm ver 超时}），已暂停自动补挂（本次开机不再重试）"
        return 0
    fi

    n=$((n + 1))
    mkdir -p "$SD_RUN" 2>/dev/null
    printf '%s %s\n' "$now" "$n" >"$SD_RUN/mw.state" 2>/dev/null
    sd_mount_overrides
    qc_overrides_state_fill >/dev/null
    st=$_qc_mnt_state
    if [ "$st" = yes ]; then
        rm -f "$SD_RUN/mw.state" "$SD_RUN/mw.hold" 2>/dev/null
        sd_info mount "覆盖层已自动补挂（第 $n 次尝试）"
        sd_sync_desc
    else
        sd_warn mount "覆盖层仍未生效（${_qc_mnt_why:-未知}），第 $n 次尝试"
    fi
    return 0
}


# 扫 /proc/self/mountinfo，把挂载源（root 字段）落在本模块目录下的挂载点全卸掉。
# 只靠 mounts.list 与 files/ 会漏：files/ 被清空之后两边都对不上，上一版留下的
# bind mount 就一直挂着；源被删后它变成 stat 不到的断链挂载点，umount 按路径
# 也认不出来，只能按 root 字段匹配。
sd_umount_module_mounts() {
    local mi="${SD_MOUNTINFO:-/proc/self/mountinfo}" pfx
    [ -r "$mi" ] || return 0
    pfx=$(_sd_root_pfx | tr '\n' '|')
    [ -n "$pfx" ] || return 0
    awk -v P="$pfx" '
        BEGIN { n = split(P, a, "|") }
        {
            i = 0
            for (k = 1; k <= NF; k++) if ($k == "-") { i = k; break }
            if (i == 0 || $5 == "" || $4 == "") next
            for (j = 1; j <= n; j++)
                if (a[j] != "" && index($4, a[j]) == 1) { print $5; break }
        }
    ' "$mi" 2>/dev/null |
    while IFS= read -r _mp; do
        umount "$_mp" 2>/dev/null || umount -l "$_mp" 2>/dev/null
    done
    return 0
}

# 本模块自己建立的挂载点（mountinfo 第 4 列命中本模块路径或其去 /data 前缀形态）。
_sd_mnt_ours_list() {
    local mi="${SD_MOUNTINFO:-/proc/self/mountinfo}" pfx
    [ -r "$mi" ] || return 0
    pfx=$(_sd_root_pfx | tr '\n' '|')
    [ -n "$pfx" ] || return 0
    awk -v P="$pfx" '
        BEGIN { n = split(P, a, "|") }
        {
            i = 0
            for (k = 1; k <= NF; k++) if ($k == "-") { i = k; break }
            if (i == 0 || $4 == "" || $5 == "") next
            for (j = 1; j <= n; j++)
                if (a[j] != "" && index($4, a[j]) == 1) { print $5; break }
        }
    ' "$mi" 2>/dev/null
}


sd_umount_overrides() {
    local p left n mp purge="${1:-}" ours pm="${SD_PROC_MOUNTS:-/proc/mounts}"
    # 先记下属于本模块的挂载点，再执行按源卸载——否则 sd_umount_module_mounts 跑完后列表必空
    ours=$(_sd_mnt_ours_list)
    sd_umount_module_mounts
    mp=$(awk '{print $2}' "$pm" 2>/dev/null)
    {
        [ -f "$SD_MOUNTS" ] && sort -u "$SD_MOUNTS" 2>/dev/null
        if [ -d "$SD_OVERRIDES" ]; then
            ( cd "$SD_OVERRIDES" 2>/dev/null || exit 0
              find . -type f 2>/dev/null | while IFS= read -r rel; do
                  dst="/${rel#./}"
                  printf '%s\n' "$mp" | grep -qxF "$dst" && printf '%s\n' "$dst"
              done )
        fi
    } | sort -u | while IFS= read -r p; do
        [ -n "$p" ] || continue
        [ -f "$p" ] || continue
        # 来源不是本模块就跳过，避免误卸其它模块对同一配置的 bind mount
        if [ -n "$ours" ] && printf '%s\n' "$ours" | grep -qxF "$p"; then
            umount "$p" 2>/dev/null || umount -l "$p" 2>/dev/null
        else
            sd_dbg mount "按路径跳过非本模块挂载: $p"
        fi
    done

    left=""
    if [ -d "$SD_OVERRIDES" ]; then
        mp=$(awk '{print $2}' "$pm" 2>/dev/null)
        left=$( cd "$SD_OVERRIDES" 2>/dev/null || exit 0
                find . -type f 2>/dev/null | while IFS= read -r rel; do
                    dst="/${rel#./}"
                    if [ -n "$ours" ] && printf '%s\n' "$ours" | grep -qxF "$dst"; then
                        printf '%s\n' "$mp" | grep -qxF "$dst" && printf '%s\n' "$dst"
                    fi
                done )
    fi
    if [ -n "$left" ]; then
        printf '%s\n' "$left" >"$SD_MOUNTS"
        n=$(printf '%s\n' "$left" | wc -l | tr -d ' ')
        # 带路径：只说"N 条"，看日志的人既不知道该重试哪，也看不出是不是双层挂载
        sd_warn mount "$n 条未卸净（$(printf '%s' "$left" | tr '\n' ' ' | sed 's/ *$//')），清单已保留待下次重试"
    else
        : >"$SD_MOUNTS"
        sd_nm_active || sd_info mount "配置覆盖已全部卸载"
    fi

    [ "$purge" = "purge" ] && sd_nm_purge
    return 0
}


# 启动瞬间 sysfs 常常还没就绪，这时探测结果是 0，几秒后就变成 8。
# 只在启动时打一次的话，日志里只剩那个 0，看日志的人会当成「永久没节点」
# —— 3.1.12 的根因报告据此写了一条并不存在的 P2。数量变了就补一条。
_sd_curr_ex=-1
sd_curr_watch() {
    local n ce
    _sd_curr_prepare
    n=$(sd_curr_nodes 2>/dev/null | wc -l | tr -d ' ')
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" = "$_sd_curr_ex" ] && return 0
    _sd_curr_ex=$n
    ce=$(printf '%s' "$_sd_curr_nodes" | wc -w | tr -d ' ')
    [ "$ce" -gt 0 ] 2>/dev/null || ce=0
    sd_info env "charge-nodes=${n}/${ce}（存在/候选，启动后重新探测）"
}

sd_curr_nodes() {
    local n
    _sd_curr_prepare
    for n in $_sd_curr_nodes; do
        [ -e "$n" ] && printf '%s\n' "$n"
    done
    return 0
}



_sd_bl_nodes=""
_sd_screen_on=1
_sd_screen_n=0
_sd_screen_ticks=0
_sd_scr_log=0
_sd_screen_node=""
_sd_screen_val=""

# 把候选亮度节点收成一份列表，只扫一次目录。
# 不能"取第一个存在的节点就完事"：PJD110 的 panel0-backlight/actual_brightness
# 恒为 0，排在前面的节点一旦是这种，屏幕就永远判成灭屏。全部读到 0 才算灭屏。
sd_screen_nodes() {
    local p
    [ -n "$_sd_bl_nodes" ] && return 0
    for p in "$SD_BL"/*/actual_brightness "$SD_BL"/*/brightness \
             /sys/class/leds/lcd-backlight/brightness; do
        [ -e "$p" ] && _sd_bl_nodes="$_sd_bl_nodes $p"
    done
    [ -n "$_sd_bl_nodes" ]
}

sd_screen_sample_v() {
    local p v max=0 any=0 hit=""
    if sd_screen_nodes; then
        for p in $_sd_bl_nodes; do
            sd_read1 "$p" || continue
            v=$_sd_rv
            case "$v" in ''|*[!0-9]*) continue ;; esac
            any=1
            [ "$v" -gt "$max" ] && { max=$v; hit=$p; }
        done
        [ "$any" = 1 ] || return 1
        [ "$max" -gt 0 ] && _sd_screen_raw=1 || _sd_screen_raw=0
        _sd_screen_node=${hit:-${_sd_bl_nodes%% *}}
        _sd_screen_val=$max
        return 0
    fi
    if [ -e "$SD_FB" ]; then
        sd_read1 "$SD_FB" || return 1
        v=$_sd_rv
        case "$v" in ''|*[!0-9]*) return 1 ;; esac
        [ "$v" -eq 0 ] && _sd_screen_raw=1 || _sd_screen_raw=0
        _sd_screen_node=$SD_FB
        _sd_screen_val=$v
        return 0
    fi
    return 1
}

sd_screen_tick() {
    local prev="$_sd_screen_on"
    _sd_screen_ticks=1
    if ! sd_screen_sample_v; then
        _sd_screen_on=1
        _sd_screen_n=0
    elif [ "$_sd_screen_raw" = 1 ]; then
        _sd_screen_on=1
        _sd_screen_n=0
    else
        _sd_screen_n=$((_sd_screen_n + 1))
        [ "$_sd_screen_n" -ge 2 ] && _sd_screen_on=0
    fi
    # 状态翻转记一条：熄屏/亮屏相关的判断（延迟释放、轮询间隔）都挂在这上面
    if [ "$prev" != "$_sd_screen_on" ]; then
        sd_info screen "$( [ "$_sd_screen_on" = 1 ] && printf '亮屏' || printf '熄屏' )（节点 ${_sd_screen_node:-?}=${_sd_screen_val:-?}）"
    fi
    return 0
}



# ---------------------------------------------------------------- 亮屏快充
# 亮屏掉功率的落点在内核充电驱动的 fb_notifier：
#   亮屏 → reset_max_fcc_ma(chip, SCREEN_ON_MAX_FCC_MA, true)
# 屏幕一亮就把 FCC 压到 1500~2000mA（≈7~9W），与温度无关。
# 按优先级做两件事：
#   1) 有 ignore_screen_state → 置 1，让驱动忽略屏幕状态
#   2) 没有 → 记住息屏充电时的 FCC，亮屏被压低后写回
# 只在「充电中 + 开关开 + 温度模式不是关闭」时接管，退出即还原。

SD_SCR_NODE=""
SD_SCR_ORIG="$SD_RUN/scr.orig"
SD_SCR_WAY="$SD_RUN/scr.way"
SD_SCR_FAIL="$SD_RUN/scr.fail"
SD_SCR_BAD="$SD_RUN/scr.bad"
SD_FCC_NORM="$SD_RUN/fcc.norm"
SD_FCC_NORM_NODE="$SD_RUN/fcc.node"
_sd_scr_on=0
_sd_scr_way=""
_sd_scr_log=""
_sd_scr_cur=0
_sd_scr_node=""

sd_scr_node_bad() {
    [ -s "$SD_SCR_BAD" ] || return 1
    grep -Fxq "$1" "$SD_SCR_BAD" 2>/dev/null
}

sd_scr_mark_bad() {
    local p="$1"
    [ -n "$p" ] || return 0
    sd_scr_node_bad "$p" && return 0
    mkdir -p "$SD_RUN" 2>/dev/null
    printf '%s\n' "$p" >>"$SD_SCR_BAD" 2>/dev/null
}

_sd_scr_none_at=0

sd_scr_node() {
    local now p
    if [ -n "$SD_SCR_NODE" ]; then
        if [ "$SD_SCR_NODE" = none ]; then
            _sd_uptime
            now=${_sd_rv:-0}
            case "$now" in ''|*[!0-9]*) now=0 ;; esac
            if [ "$now" -ge "${_sd_scr_none_at:-0}" ] && [ $((now - ${_sd_scr_none_at:-0})) -lt 300 ]; then
                return 1
            fi
            SD_SCR_NODE=""
        else
            [ -e "$SD_SCR_NODE" ] && return 0
            SD_SCR_NODE=""
        fi
    fi
    for p in /sys/module/oplus_chg/parameters/ignore_screen_state \
             /sys/module/oplus_chg_v2/parameters/ignore_screen_state \
             /sys/module/oplus_charge/parameters/ignore_screen_state \
             /sys/module/oplus_chg/parameters/chg_ignore_screen_state ; do
        [ -e "$p" ] && { SD_SCR_NODE=$p; _sd_scr_none_at=0; return 0; }
    done
    SD_SCR_NODE=none
    _sd_uptime
    _sd_scr_none_at=${_sd_rv:-0}
    return 1
}

# 输入侧节点：USB 端口能力、充电器能力、MTK 输入限流。写这些会重新协商 PD/VOOC，
# 不是改电池充电电流，绝不能拿来当屏幕快充的回写目标。
sd_scr_is_input() {
    case "$1" in
        */usb/*|*/charger/*|*/pc_port/*|*/wireless/*|*input_current_limit*) return 0 ;;
    esac
    return 1
}

sd_scr_fcc_node() {
    _sd_curr_prepare
    local n pref
    for pref in constant_charge_current_max battery/current_max chg_current_max \
                bcc_current bcc_max charge_control_limit normal_current_now; do
        for n in $_sd_curr_nodes; do
            case "$n" in
                *"$pref"*)
                    sd_scr_is_input "$n" && continue
                    sd_scr_node_bad "$n" && continue
                    [ -e "$n" ] && { _sd_sf=$n; return 0; }
                    ;;
            esac
        done
    done
    for n in $_sd_curr_nodes; do
        sd_scr_is_input "$n" && continue
        sd_scr_node_bad "$n" && continue
        case "$n" in
            */current_max|*/constant_charge_current) [ -e "$n" ] && { _sd_sf=$n; return 0; } ;;
        esac
    done
    return 1
}

sd_scr_read_ma() {
    local v
    sd_read1 "$1" || return 1
    v=$_sd_rv
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    sd_i_norm "$1" "$v" || return 1
    _sd_rv=$((_sd_rv / 1000))
    return 0
}


sd_scr_learn() {
    local min_ma="${1:-500}" v old=0 nprev=""
    sd_scr_fcc_node || return 1
    sd_scr_read_ma "$_sd_sf" || return 1
    v=$_sd_rv
    [ "$v" -ge "$min_ma" ] || return 1
    [ "$v" -gt 12000 ] && v=12000
    # 基线必须绑在节点上：换了节点（例如从 usb/current_max 换到电池侧 FCC）
    # 就把旧基线作废重学，否则会拿旧节点的历史最大值去压新节点。
    [ -f "$SD_FCC_NORM_NODE" ] && nprev=$(cat "$SD_FCC_NORM_NODE" 2>/dev/null)
    if [ "$nprev" != "$_sd_sf" ]; then
        rm -f "$SD_FCC_NORM" 2>/dev/null
        printf '%s\n' "$_sd_sf" >"$SD_FCC_NORM_NODE" 2>/dev/null
    fi
    if [ -f "$SD_FCC_NORM" ]; then
        old=$(cat "$SD_FCC_NORM" 2>/dev/null)
        case "$old" in ''|*[!0-9]*) old=0 ;; esac
    fi
    [ "$v" -gt "$old" ] && printf '%s\n' "$v" >"$SD_FCC_NORM" 2>/dev/null
    return 0
}


# 目标电流：正常值，按真实电池温度打折；≥42℃ 直接不接管
sd_scr_target() {
    local n
    _sd_rv=0
    [ -f "$SD_FCC_NORM" ] || return 1
    n=$(cat "$SD_FCC_NORM" 2>/dev/null)
    case "$n" in ''|*[!0-9]*) return 1 ;; esac
    [ "$n" -gt 12000 ] && n=12000
    # 不看电池温度：亮屏就按息屏学到的峰值顶回去。
    _sd_rv=$n
    [ "$_sd_rv" -ge 500 ]
}

# 返回值：0 成功；2 还没学到正常值；1 本机不支持
sd_scr_apply() {
    local tgt cur raw back_raw back
    if sd_scr_node; then
        if [ ! -f "$SD_SCR_ORIG" ]; then
            sd_read1 "$SD_SCR_NODE" && printf '%s|%s\n' "$SD_SCR_NODE" "$_sd_rv" >"$SD_SCR_ORIG" 2>/dev/null
        fi
        printf '1\n' >"$SD_SCR_NODE" 2>/dev/null || return 1
        sd_read1 "$SD_SCR_NODE" || return 1
        [ "$_sd_rv" = 1 ] || return 1
        _sd_scr_on=1; _sd_scr_way=kernel
        printf 'kernel\n' >"$SD_SCR_WAY" 2>/dev/null
        rm -f "$SD_SCR_FAIL" 2>/dev/null
        return 0
    fi

    sd_scr_fcc_node || return 1
    # 只在亮屏时调用（息屏由 sd_scr_tick 直接返回，把 FCC 交还驱动）。
    # 亮屏后驱动会把 FCC 压到 SCREEN_ON_MAX_FCC_MA，这里按息屏学到的峰值顶回去。
    sd_scr_target
    case $? in
        0) ;;
        *) return 2 ;;      # 还没有基准
    esac
    tgt=$_sd_rv
    sd_scr_read_ma "$_sd_sf" || return 1
    cur=$_sd_rv
    _sd_scr_cur=$cur
    _sd_scr_node=${_sd_sf##*/}
    if [ "$cur" -ge "$tgt" ]; then
        _sd_scr_on=1; _sd_scr_way=fcc
        printf 'fcc\n' >"$SD_SCR_WAY" 2>/dev/null
        rm -f "$SD_SCR_FAIL" 2>/dev/null
        return 0
    fi
    # 死区：离目标不到 25% 不写。驱动自己也在按温度和电压动态算 FCC，
    # 贴着目标值来回覆盖，电流就在两档之间反复跳，曲线成锯齿。
    if [ "$cur" -ge $((tgt * 3 / 4)) ]; then
        _sd_scr_on=1; _sd_scr_way=fcc
        printf 'fcc\n' >"$SD_SCR_WAY" 2>/dev/null
        rm -f "$SD_SCR_FAIL" 2>/dev/null
        return 0
    fi
    raw=""
    sd_read1 "$_sd_sf" && raw=$_sd_rv
    case "$raw" in ''|*[!0-9]*) raw=$cur ;; esac
    if [ ! -f "$SD_SCR_ORIG" ]; then
        printf '%s|%s\n' "$_sd_sf" "$raw" >"$SD_SCR_ORIG" 2>/dev/null
    fi
    _sd_curr_unit "$_sd_sf" "$raw"
    if [ "$_sd_unit" = ua ]; then
        printf '%s\n' "$((tgt * 1000))" >"$_sd_sf" 2>/dev/null || { sd_scr_mark_bad "$_sd_sf"; return 1; }
    else
        printf '%s\n' "$tgt" >"$_sd_sf" 2>/dev/null || { sd_scr_mark_bad "$_sd_sf"; return 1; }
    fi
    sd_read1 "$_sd_sf" || { sd_scr_mark_bad "$_sd_sf"; return 1; }
    back_raw=$_sd_rv
    case "$back_raw" in ''|*[!0-9]*) sd_scr_mark_bad "$_sd_sf"; return 1 ;; esac
    if [ "$back_raw" -gt 100000 ]; then back=$((back_raw / 1000)); else back=$back_raw; fi
    if [ "$back" -lt $((tgt * 8 / 10)) ] || [ "$back" -gt $((tgt * 3)) ] || \
       { [ "$_sd_unit" = ua ] && [ "$raw" -ge 100 ] && [ "$raw" -lt 20000 ] && [ "$back_raw" -gt 100000 ] && [ "$back_raw" -ge $((raw * 10)) ]; }; then
        printf '%s\n' "$raw" >"$_sd_sf" 2>/dev/null
        sd_scr_mark_bad "$_sd_sf"
        return 1
    fi
    _sd_scr_on=1; _sd_scr_way=fcc
    printf 'fcc\n' >"$SD_SCR_WAY" 2>/dev/null
    rm -f "$SD_SCR_FAIL" 2>/dev/null
    return 0
}


# 接管状态要跨进程可判：守护、action.sh、卸载脚本各自起进程，
# 只靠 _sd_scr_on 会让"关开关"这一下落在新进程里判成没接管过。
sd_scr_active() { [ "$_sd_scr_on" = 1 ] || [ -f "$SD_SCR_ORIG" ]; }

# 退出（拔线/关模式）时按原值还原。息屏时 FCC 路径根本不写，
# 内核参数路径才在这里还原，避免把「永远忽略屏幕」留到下次。
sd_scr_release() {
    local force="${1:-}" p v now
    if [ -f "$SD_SCR_ORIG" ]; then
        while IFS='|' read -r p v; do
            [ -n "$p" ] && [ -e "$p" ] || continue
            # 电流类节点：普通退出时驱动若已放宽（息屏边界/温控回收）就别用旧值压回去；
            # 电压红线等紧急释放（force）必须无条件还原原值，避免高 FCC 残留。
            if [ "$force" != force ]; then
                now=""
                case "$v" in
                    ''|*[!0-9]*) ;;
                    *) if [ "$v" -ge 100 ]; then
                           sd_read1 "$p" && now=$_sd_rv
                           case "$now" in
                               ''|*[!0-9]*) ;;
                               *) [ "$now" -gt "$v" ] && continue ;;
                           esac
                       fi ;;
                esac
            fi
            printf '%s\n' "$v" >"$p" 2>/dev/null
        done <"$SD_SCR_ORIG"
        rm -f "$SD_SCR_ORIG" 2>/dev/null
    fi
    _sd_scr_on=0; _sd_scr_way=""
    rm -f "$SD_SCR_WAY" 2>/dev/null
    return 0
}


sd_scr_state() {
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    [ "${_st_temp_mode:-off}" = off ] && { printf 'disabled'; return 0; }
    if [ -f "$SD_SCR_FAIL" ]; then
        if sd_scr_node || sd_scr_fcc_node; then
            rm -f "$SD_SCR_FAIL" 2>/dev/null
        else
            printf 'none'; return 0
        fi
    fi
    if [ -f "$SD_SCR_WAY" ]; then
        local w=""
        read -r w 2>/dev/null <"$SD_SCR_WAY"
        [ -n "$w" ] && { printf '%s' "$w"; return 0; }
    fi
    printf 'idle'
}

sd_scr_tick() {
    local mode bt rc key hot_lim now
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    mode=${_st_temp_mode:-off}

    if [ "$mode" = off ]; then
        if sd_scr_active; then
            sd_scr_release
            _sd_scr_log=""
            sd_info charge "亮屏快充：已退出，屏幕状态恢复"
        fi
        return 0
    fi

    # 电压红线锁存期间不碰 FCC：红线触发后交还原厂，直到拔线解锁。
    if [ -f "$SD_RUN/ovp.hold" ]; then
        if sd_scr_active; then sd_scr_release force; fi
        _sd_scr_log=""
        return 0
    fi

    # UFCS/PPS 接管的是协议侧票；电池侧 FCC 再压一道会把票架空，交给 ufcs
    if [ -f "$SD_UF_LEASE" ]; then
        if sd_scr_active; then sd_scr_release; _sd_scr_log=""; fi
        return 0
    fi

    sd_batt_status_v
    case "$_sd_rv" in
        Charging) ;;
        Full)
            # 满电时系统自己就在收电流，「亮屏快充」接管或解除都没有意义。
            # 也不能算「本机不支持」：插着线满电放一夜，日志会被这条 W 淹掉
            # （3.1.13 的 PLG110 那 78 条里就混着满电态的）。
            if sd_scr_active; then sd_scr_release; _sd_scr_log=""; fi
            return 0 ;;
        *) if sd_scr_active; then sd_scr_release; _sd_scr_log=""; fi
           if [ -f "$SD_SCR_FAIL" ]; then
               rm -f "$SD_SCR_FAIL" 2>/dev/null
               _sd_scr_fail_at=0
               [ "$_sd_scr_log" = fail ] && _sd_scr_log=""
           fi
           rm -f "$SD_SCR_BAD" 2>/dev/null
           return 0 ;;
    esac

    if [ "$_sd_screen_on" = 0 ]; then
        sd_scr_learn 500
        if sd_scr_node && sd_scr_active; then
            sd_scr_release; _sd_scr_log=""
        fi
        return 0
    fi

    sd_scr_learn 2500
    # 不设温度闸：亮屏就接管，直到没在充电为止。

    sd_scr_apply
    rc=$?
    key=$_sd_scr_way
    case "$rc" in
        0)
            _sd_scr_fail_at=0          # 这次成功了，下次失败要立刻记，不用等兜底
            if [ "$key" != "$_sd_scr_log" ]; then
                case "$_sd_scr_way" in
                    kernel) sd_info charge "亮屏快充：已接管（内核 ignore_screen_state）" ;;
                    fcc)    sd_info charge "亮屏快充：已接管（回写 FCC，目标 $(cat "$SD_FCC_NORM" 2>/dev/null)mA，节点 ${_sd_scr_node:-?} 实读 ${_sd_scr_cur:-?}mA）" ;;
                esac
                _sd_scr_log=$key
            fi ;;
        2)
            if [ "$_sd_screen_on" = 1 ] && [ "$_sd_scr_log" != "wait" ]; then
                sd_info charge "亮屏快充：还没有基准值，先息屏充一次再亮屏"
                _sd_scr_log=wait
            fi ;;
        *)
            # 息屏时 apply 失败不落「本机不支持」：息屏边缘节点偶尔读不到，
            # 落盘后要等重启才恢复，亮屏那次才是可信的判定。
            sd_scr_active && sd_scr_release
            if [ "$_sd_screen_on" = 1 ]; then
                # 状态变了记一条；一直不支持就每 30 分钟兜底一条。
                _sd_now; now=$_sd_rv
                if [ "$_sd_scr_log" != "fail" ] || \
                   [ $((now - ${_sd_scr_fail_at:-0})) -ge 1800 ]; then
                    sd_warn charge "亮屏快充：本机不支持（无屏幕状态参数，也没有支持的 FCC 节点；候选：$(sd_curr_report)）"
                    _sd_scr_log=fail
                    _sd_scr_fail_at=$now
                fi
                printf '1\n' >"$SD_SCR_FAIL" 2>/dev/null
            fi ;;
    esac
    return 0
}



_sd_curr_nodes=""
_sd_curr_plat=""      # 建表时的平台判定；other/空 说明这张表可能是早产的

_sd_curr_unit() {
    local p="$1" cur="${2:-}"
    case "$cur" in
        ''|*[!0-9]*) ;;
        *)
            [ "$cur" -gt 100000 ] && { _sd_unit=ua; return 0; }
            [ "$cur" -ge 100 ] && { _sd_unit=ma; return 0; }
            ;;
    esac
    case "$p" in
        */oplus_chg/*|*/input_current_limit|*/charger/current_max|*/bcc_current|*/bcc_max|*/normal_current_now|*/step_charging_current) _sd_unit=ma ;;
        *) _sd_unit=ua ;;
    esac
}

_sd_curr_prepare() {
    if [ -z "${SD_CURR_NODES:-}" ]; then
        case "$_sd_plat" in
            mtk|qcom) ;;
            *) sd_plat_resolve ;;
        esac
    fi
    [ -n "$_sd_curr_nodes" ] && return 0
    if [ -n "${SD_CURR_NODES:-}" ]; then
        _sd_curr_nodes=$(printf '%s' "$SD_CURR_NODES" | tr ',' ' ')
        _sd_curr_plat=override
    else
        # 先定平台再建表：sd_plat_resolve 会在平台从 other 认对时把旧表清掉，
        # 建完再调它等于刚填好就被清空（_sd_curr_plat 那时还是空）。
        sd_plat_resolve
        _sd_curr_nodes="$SD_PS/battery/constant_charge_current_max \
$SD_PS/battery/constant_charge_current \
$SD_PS/battery/current_max \
$SD_PS/battery/bcc_current \
$SD_PS/battery/bcc_max \
$SD_PS/battery/charge_control_limit \
$SD_PS/main/constant_charge_current_max \
$SD_PS/bms/current_max \
$SD_PS/usb/current_max \
$SD_OPLUS_CHG/chg_current_max \
$SD_OPLUS_CHG/current_max \
$SD_OPLUS_CHG/bcc_current \
$SD_OPLUS_CHG/bcc_max \
$SD_OPLUS_CHG/normal_current_now \
/sys/devices/virtual/oplus_chg/battery/chg_current_max \
/sys/devices/virtual/oplus_chg/battery/current_max \
/sys/devices/virtual/oplus_chg/battery/bcc_current"
        if [ "$_sd_plat" = mtk ]; then
            _sd_curr_nodes="$SD_PS/battery/input_current_limit \
$SD_PS/charger/current_max \
$SD_PS/mtk-master-charger/current_max \
$SD_PS/mtk-slave-charger/current_max \
$SD_PS/mtk-battery/current_max \
$_sd_curr_nodes"
        fi
        _sd_curr_plat=$_sd_plat
    fi
    return 0
}


sd_curr_report() {
    _sd_curr_prepare
    local n out="" v
    for n in $_sd_curr_nodes; do
        [ -e "$n" ] || continue
        v="?"
        sd_read1 "$n" && v=$_sd_rv
        out="${out:+$out }${n}=${v:-?}"
    done
    printf '%s' "${out:-无命中}"
}

sd_charge_tick() {
    sd_batt_status_v
    case "$_sd_rv" in
        Charging|Full) ;;
        *)
            sd_shell_emul 0
            [ "${_sd_charge_batt_sp:-0}" = 1 ] && sd_spoof_batt_off
            _sd_charge_batt_hot=0
            _sd_last_cur=""
            _sd_last_out=0
            _sd_last_lim=""
            _sd_last_zone=""
            return 0 ;;
    esac

    # 不设电量阈值：插着电就一直伪装，充到 100% 也不再交还。
    sd_shell_target >/dev/null
    sd_shell_emul "$_sd_last_out"
    sd_charge_batt_spoof
}

# -------------------------------------------------------------- cool_down 只读
# ColorOS 16/17 用 oplus_chg/battery/cool_down 做亮屏降流：灭屏 0，亮屏 3~13，
# 与温度无关（实测电池 33.8℃ 照样跳到 7）。它是「结果」，不是开关。
#
# 3.0~3.1.12 这里往它写过 0（"降流解除"），三次实测全是净损失：
#   PKB110 写 2→0：18W → 9.7W，一路抖到 6W
#   PKX110 写 0→1：32W → 9W，tech 7→14
#   PJD110 写 3→0：33.6W → 2.2W，随后 45 分钟没回到 10W 以上
#     （同一秒 vusb 8V→5.15V、imax 2.00A→0.50A、vooc 1→0、type→Unknown，
#      也就是写入这个动作让驱动重选档、重走协议协商，只能拔插线恢复）。
# 对照组在同一分钟里：驱动自己把 cool_down 清到 0 时功率 31.5W 正常 ——
# 同一个值、同一台机器，差别只在"谁写的"。所以这里只读不写。
SD_COOL_NODE=""
_sd_cool_none=0
_sd_cool_none_at=0
_sd_cool_log=""        # 上一次记下的档位；""=还没记过，none=本机没节点
_sd_pwr_log=""
_sd_pwr_cause=""

sd_cool_node() {
    local p now
    if [ "$_sd_cool_none" = 1 ]; then
        _sd_uptime
        now=${_sd_rv:-0}
        case "$now" in ''|*[!0-9]*) now=0 ;; esac
        if [ "$now" -ge "${_sd_cool_none_at:-0}" ] && [ $((now - ${_sd_cool_none_at:-0})) -lt 300 ]; then
            return 1
        fi
        _sd_cool_none=0
    fi
    if [ -n "$SD_COOL_NODE" ] && [ -e "$SD_COOL_NODE" ]; then return 0; fi
    for p in "$SD_OPLUS_CHG/cool_down" "$SD_OPLUS_CHG/oplus_cool_down" \
             /sys/class/oplus_chg/charger/cool_down; do
        [ -e "$p" ] && { SD_COOL_NODE=$p; _sd_cool_none=0; _sd_cool_none_at=0; return 0; }
    done
    _sd_cool_none=1
    _sd_uptime
    _sd_cool_none_at=${_sd_rv:-0}
    return 1
}

sd_pwr_cause() {
    local cool="${1:-}" mode ma
    _sd_pwr_cause=""
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    mode=${_st_temp_mode:-off}
    case "$mode" in off|'') _sd_pwr_cause=spoof_off; return 0 ;; esac
    case "$cool" in
        ''|*[!0-9]*) _sd_pwr_cause=unknown; return 0 ;;
    esac
    if [ "$cool" = 0 ]; then
        _sd_pwr_cause=ok
        return 0
    fi
    if [ "$cool" = 1 ]; then
        _sd_pwr_cause=low_power
        return 0
    fi
    sd_shell_state_get >/dev/null 2>&1
    if [ "${_sd_sh_st_ok:-0}" != 1 ]; then
        _sd_pwr_cause=spoof_failed
        return 0
    fi
    # 壳温已压住但电池电流仍 >2.5A：本机 cool_down 语义非限流档（如 OPD2413 负相关），标 odd 不介入
    if sd_chg_current_v; then
        ma=${_sd_rv#-}
        case "$ma" in ''|*[!0-9]*) ma=0 ;; esac
        if [ "$ma" -gt 2500000 ]; then
            _sd_pwr_cause=odd
            return 0
        fi
    fi
    _sd_pwr_cause=thermal
    return 0
}


sd_pwr_brief() {
    local cool="${1:-?}" br="${_sd_batt_sp_real:-}" bs="off"
    if [ -z "$br" ] && sd_batt_real_v; then br=$_sd_rv; fi
    [ "${_sd_batt_sp_on:-0}" = 1 ] && [ -n "${_sd_batt_sp_last:-}" ] && bs=$_sd_batt_sp_last
    printf 'cool=%s cause=%s shell=%s/%s batt=%s/%s' \
        "$cool" "${_sd_pwr_cause:-?}" \
        "${_st_shell_temp:-30}" "${_sd_sh_st_max:-${_sd_sh_max:-?}}" \
        "${br:-?}" "$bs"
}

sd_cool_tick() {
    local cur prev_cause _bt

    if ! sd_cool_node; then
        if [ "$_sd_cool_log" != none ]; then
            sd_warn charge "cool_down：本机没有这个节点，跳过"
            _sd_cool_log=none
        fi
        return 0
    fi

    sd_batt_status_v
    case "$_sd_rv" in Charging|Full) ;; *) return 0 ;; esac

    if ! sd_read1 "$SD_COOL_NODE"; then
        if [ "$_sd_cool_log" != readfail ]; then
            sd_warn charge "cool_down 节点存在但读不到（$SD_COOL_NODE），本机降流状态未知"
            _sd_cool_log=readfail
        fi
        return 0
    fi
    cur=$_sd_rv
    case "$cur" in ''|*[!0-9]*) return 0 ;; esac

    prev_cause=$_sd_pwr_log
    sd_pwr_cause "$cur"
    [ "$cur" = "$_sd_cool_log" ] && [ "$_sd_pwr_cause" = "$_sd_pwr_log" ] && return 0
    _sd_cool_log=$cur
    _sd_pwr_log=$_sd_pwr_cause

    if [ "$cur" = 0 ]; then
        sd_info charge "$(sd_pwr_brief "$cur")（当前没被降流）"
    else
        sd_info charge "$(sd_pwr_brief "$cur")（亮屏降流档位，只记录不写入）"
    fi
    if [ "$_sd_pwr_cause" != "$prev_cause" ]; then
        case "$_sd_pwr_cause" in
            spoof_failed)
                sd_warn charge "壳温没压住，降流是它触发的：target=${_st_shell_temp:-30}℃ 实测=${_sd_sh_st_max:-?}℃ reason=${_sd_sh_st_why:-?}" ;;
            low_power)
                sd_warn charge "cool_down=1 = ColorOS 的「仅 10W 充电」开关被打开，与温度无关；关掉它才会恢复" ;;
            odd)
                sd_info charge "cool_down=${cur} 但电池电流仍 ≥2.5A，按设计不介入（避免把正常充电误判成降流）" ;;
            thermal)
                _bt="?"
                sd_batt_real_v && _bt=$_sd_rv
                sd_info charge "壳温已压住但仍被降流（多为电芯 NTC 或系统阶段策略：batt=${_bt}℃）" ;;
        esac
    fi
    return 0
}

# ---------------------------------------------------------------- UFCS / PPS 自动提流
# 只用 /proc/oplus-votable 的通用节点语义；控制律为独立比例闭环（误差 / 2，死区 ±80mV），
# 与第三方查表无关；兼容 µA/mA 节点、双电芯折半与写回校验。
SD_UF_LEASE="$SD_RUN/ufcs.lease"
SD_UF_HOLD="$SD_RUN/ufcs.hold"
SD_UF_COOL="$SD_RUN/ufcs.cool"
SD_UF_SOFT="$SD_RUN/ufcs.soft"
SD_UF_STATE="$SD_RUN/ufcs.state"

_sd_uf_on=0
_sd_uf_ma=0
_sd_uf_mv=0
_sd_uf_val=0
_sd_uf_miss=0
_sd_uf_pmiss=0
_sd_uf_clamp=0
_sd_uf_soft_log_at=0
_sd_uf_d=""
_sd_uf_u=""
_sd_uf_next=0

sd_uf_auto() { [ "$_sd_st_loaded" = 1 ] || sd_state_load; [ "${_st_ufcs_auto:-1}" = 0 ] && return 1; return 0; }
sd_uf_mv()   { [ "$_sd_st_loaded" = 1 ] || sd_state_load; _sd_clamp "${_st_ufcs_mv:-4400}" 4000 4600 4400; printf '%s' "$_sd_rv"; }
sd_uf_tmax() { [ "$_sd_st_loaded" = 1 ] || sd_state_load; _sd_clamp "${_st_ufcs_t:-42}" 36 55 42; printf '%s' "$_sd_rv"; }

# 节点目录：先试常见名，再按协议+电流关键词白名单模糊扫描，严格排除 DISABLE/VOL/VBUS/EXIT/TEMP。
sd_uf_locate() {
    local d n up
    case "$1" in
        ufcs) up=UFCS ;;
        pps)  up=PPS ;;
        *) return 1 ;;
    esac
    for d in "$SD_VOTABLE/${up}_CURR" "$SD_VOTABLE/$up" "$SD_VOTABLE/${up}_curr"; do
        [ -e "$d/force_val" ] && { _sd_uf_d=$d; return 0; }
    done
    for d in "$SD_VOTABLE"/*; do
        [ -e "$d/force_val" ] || continue
        n=${d##*/}
        case "$1:$n" in
            ufcs:*[Uu][Ff][Cc][Ss]*|pps:*[Pp][Pp][Ss]*) ;;
            *) continue ;;
        esac
        case "$n" in
            *[Dd][Ii][Ss][Aa][Bb][Ll][Ee]*|*[Vv][Oo][Ll]*|*[Vv][Bb][Uu][Ss]*|*[Ee][Xx][Ii][Tt]*|*[Tt][Ee][Mm][Pp]*)
                continue ;;
        esac
        case "$n" in
            *[Cc][Uu][Rr][Rr]*|*[Ii][Bb][Aa][Tt]*|*[Ii][Cc][Ll]*|*[Ff][Cc][Cc]*) ;;
            *) continue ;;
        esac
        _sd_uf_d=$d
        return 0
    done
    return 1
}

# votable 公有协议消歧：只认实时有效票 val>0，或非自持租约时的 force_active=1 且 force_val>0；
# 绝不把 force_active=0 残留的 force_val 误认成 UFCS/PPS。
sd_proto_votable() {
    local p v a
    [ -d "$SD_VOTABLE" ] || return 1
    for p in ufcs pps; do
        sd_uf_locate "$p" || continue
        if [ -e "$_sd_uf_d/val" ] && sd_read1 "$_sd_uf_d/val"; then
            v=$_sd_rv
            case "$v" in ''|*[!0-9]*) v=0 ;; esac
            if [ "$v" -gt 0 ]; then
                _sd_proto=$p
                _sd_proto_why="votable:${_sd_uf_d##*/}:val"
                return 0
            fi
        fi
        if [ ! -f "$SD_UF_LEASE" ] && [ -e "$_sd_uf_d/force_active" ]; then
            a=0
            sd_read1 "$_sd_uf_d/force_active" && a=$_sd_rv
            if [ "$a" = 1 ] && sd_read1 "$_sd_uf_d/force_val"; then
                v=$_sd_rv
                case "$v" in ''|*[!0-9]*) v=0 ;; esac
                if [ "$v" -gt 0 ]; then
                    _sd_proto=$p
                    _sd_proto_why="votable:${_sd_uf_d##*/}:active"
                    return 0
                fi
            fi
        fi
    done
    return 1
}

_sd_uf_ua=0

# 票值统一成 mA（_sd_uf_val），记住原单位（>12000 判为 µA），写回时按同一单位写并持久化到 ufcs.unit。
# 已锁定 µA 时读到 0/小值绝不降级回 mA，防止把 mA 当 µA 写进 µA 节点。
sd_uf_read() {
    local v
    sd_read1 "$1/force_val" || return 1
    v=$_sd_rv
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    if [ "${_sd_uf_ua:-0}" != 1 ] && [ -n "${SD_DATA:-}" ] && [ -f "$SD_DATA/ufcs.unit" ]; then
        local _ufv=""
        IFS= read -r _ufv <"$SD_DATA/ufcs.unit" 2>/dev/null || :
        _ufv=${_ufv%"$SD_CR"}
        [ "$_ufv" = ua ] && _sd_uf_ua=1
    fi
    if [ "$v" -gt 12000 ]; then
        _sd_uf_ua=1
        [ -n "${SD_DATA:-}" ] && { [ -d "$SD_DATA" ] || mkdir -p "$SD_DATA" 2>/dev/null; printf 'ua\n' >"$SD_DATA/ufcs.unit" 2>/dev/null; }
    fi
    if [ "${_sd_uf_ua:-0}" = 1 ] || [ "$_sd_uf_u" = ua ]; then
        _sd_uf_u=ua
        v=$((v / 1000))
    else
        _sd_uf_u=ma
    fi
    _sd_uf_val=$v
    return 0
}

sd_uf_put() {
    local v="$2"
    [ -n "$_sd_uf_u" ] || sd_uf_read "$1"
    [ "$_sd_uf_u" = ua ] && v=$((v * 1000))
    printf '%s\n' "$v" >"$1/force_val" 2>/dev/null
}

sd_uf_active_bit() {
    sd_read1 "$1/force_active" || return 1
    [ "$_sd_rv" = 1 ]
}

# 电池单芯等效电压 mV（兼容串联 2S 整包 5200~10000mV 自动折半）。
sd_uf_batt_mv() {
    local p v
    for p in "$SD_PS/battery/voltage_now" "$SD_PS/bms/voltage_now"; do
        [ -e "$p" ] || continue
        sd_read1 "$p" || continue
        sd_uv_norm "$_sd_rv" || continue
        v=$((_sd_rv / 1000))
        [ "$v" -ge 5200 ] && [ "$v" -le 10000 ] && v=$((v / 2))
        [ "$v" -ge 2500 ] && [ "$v" -le 5000 ] && { _sd_uf_mv=$v; return 0; }
    done
    return 1
}

# 比例步进：端电压 = OCV + I×R（6A 下 IR 抬升可达 ~300mV）。
# 死区 ±50mV，超目标快降（-10 mA/mV，单拍下限 -3000），低于目标温和升流（+0.25 mA/mV，单拍上限 +200），输出限幅 [800, 6000]。
sd_uf_next() {
    local ma="$1" mv="$2" tgt err raw
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    _sd_clamp "${_st_ufcs_mv:-4400}" 4000 4600 4400; tgt=$_sd_rv
    err=$((tgt - mv))
    if [ "$err" -le 50 ] && [ "$err" -ge -50 ]; then _sd_uf_next=$ma; return 0; fi
    if [ "$err" -lt 0 ]; then
        raw=$((err * 10))
        [ "$raw" -lt -3000 ] && raw=-3000
    else
        raw=$((err / 4))
        [ "$raw" -gt 200 ] && raw=200
    fi
    raw=$((ma + raw))
    [ "$raw" -lt 800 ] && raw=800
    [ "$raw" -gt 6000 ] && raw=6000
    _sd_uf_next=$raw
    return 0
}

sd_uf_cool() {
    local s="${1:-300}"
    case "$s" in ''|*[!0-9]*) s=300 ;; esac
    [ "$s" -lt 10 ] && s=10
    [ "$s" -gt 1800 ] && s=1800
    printf '%s %s\n' "$(qc_up)" "$s" >"$SD_UF_COOL" 2>/dev/null
}

sd_uf_cool_ok() {
    local t="" w="" now
    [ -f "$SD_UF_COOL" ] || return 0
    read -r t w 2>/dev/null <"$SD_UF_COOL"
    t=${t%"$SD_CR"}; w=${w%"$SD_CR"}
    case "$t" in ''|*[!0-9]*) rm -f "$SD_UF_COOL" 2>/dev/null; return 0 ;; esac
    case "$w" in ''|*[!0-9]*) w=300 ;; esac
    [ "$w" -lt 10 ] && w=10
    [ "$w" -gt 1800 ] && w=1800
    _sd_uptime
    now=${_sd_rv:-0}
    case "$now" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$now" -lt "$t" ] || [ $((now - t)) -ge "$w" ]; then
        rm -f "$SD_UF_COOL" 2>/dev/null
        return 0
    fi
    return 1
}

# 握手慢的机型票值会先给 0 或几百 mA：按场景退避（20s/120s）再试，不写死 hold。
sd_uf_soft() {
    local s="${1:-120}"
    case "$s" in ''|*[!0-9]*) s=120 ;; esac
    [ "$s" -lt 10 ] && s=10
    [ "$s" -gt 600 ] && s=600
    printf '%s %s\n' "$(qc_up)" "$s" >"$SD_UF_SOFT" 2>/dev/null
}

sd_uf_soft_ok() {
    local t="" w="" now
    [ -f "$SD_UF_SOFT" ] || return 0
    read -r t w 2>/dev/null <"$SD_UF_SOFT"
    t=${t%"$SD_CR"}; w=${w%"$SD_CR"}
    case "$t" in ''|*[!0-9]*) rm -f "$SD_UF_SOFT" 2>/dev/null; return 0 ;; esac
    case "$w" in ''|*[!0-9]*) w=120 ;; esac
    [ "$w" -lt 10 ] && w=10
    [ "$w" -gt 600 ] && w=600
    _sd_uptime
    now=${_sd_rv:-0}
    case "$now" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$now" -lt "$t" ] || [ $((now - t)) -ge "$w" ]; then
        rm -f "$SD_UF_SOFT" 2>/dev/null
        return 0
    fi
    return 1
}

_sd_uf_soft_log() {
    local now
    _sd_uptime
    now=${_sd_rv:-0}
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    if [ "${_sd_uf_soft_log_at:-0}" = 0 ] || [ "$now" -lt "${_sd_uf_soft_log_at:-0}" ] || \
       [ $((now - ${_sd_uf_soft_log_at:-0})) -ge 600 ]; then
        _sd_uf_soft_log_at=$now
        sd_info charge "$1"
    fi
}

sd_uf_vusb_ok() {
    local p v seen=0
    for p in "$SD_OPLUS_USB/voltage_now" "$SD_PS/usb/voltage_now"; do
        [ -e "$p" ] || continue
        sd_read1 "$p" || continue
        case "${_sd_rv#-}" in ''|*[!0-9]*) continue ;; esac
        sd_uv_norm "$_sd_rv" || continue
        v=$_sd_rv
        case "${v#-}" in ''|*[!0-9]*) continue ;; esac
        seen=1
        [ "$v" -ge 4000000 ] && return 0
    done
    [ "$seen" = 1 ] && return 1
    return 0
}

sd_uf_release() {
    local p="" orig="" u="" v cur_ok=0 cur=0
    [ -f "$SD_UF_LEASE" ] || { _sd_uf_on=0; _sd_uf_ma=0; _sd_uf_miss=0; _sd_uf_pmiss=0; _sd_uf_clamp=0; return 0; }
    read -r p orig u <"$SD_UF_LEASE" 2>/dev/null
    case "$u" in ua|ma) _sd_uf_u=$u ;; *) _sd_uf_u="" ;; esac
    if sd_uf_locate "${p:-ufcs}"; then
        # 先读当前票值再关 active，避免驱动在 deactivate 时把 force_val 清 0 导致跳过还原
        case "$orig" in
            ''|0|*[!0-9]*) ;;
            *)
                if sd_uf_read "$_sd_uf_d"; then
                    cur_ok=1
                    cur=$_sd_uf_val
                fi
                ;;
        esac
        [ -e "$_sd_uf_d/force_active" ] && printf '0\n' >"$_sd_uf_d/force_active" 2>/dev/null
        if [ "$cur_ok" = 1 ] && [ "$cur" -gt "$orig" ]; then
            v=$orig
            [ "$_sd_uf_u" = ua ] && v=$((orig * 1000))
            printf '%s\n' "$v" >"$_sd_uf_d/force_val" 2>/dev/null
        fi
    fi
    rm -f "$SD_UF_LEASE" "$SD_UF_STATE" 2>/dev/null
    _sd_uf_on=0; _sd_uf_ma=0; _sd_uf_miss=0; _sd_uf_pmiss=0; _sd_uf_clamp=0; _sd_uf_u=""
    [ -n "${1:-}" ] && sd_info charge "UFCS 交还：$1"
    return 0
}

sd_uf_engage() {
    local p="$1" orig=0 rv tmax tgt
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    _sd_uf_u=""
    sd_uf_vusb_ok || return 1
    # 高电量区间由原厂按阶段收流，强行接管只会顶压或压低实际电流
    if sd_ps_attr_v capacity; then
        case "$_sd_rv" in
            ''|*[!0-9]*) ;;
            *) [ "$_sd_rv" -ge 70 ] && return 0 ;;
        esac
    fi
    sd_uf_batt_mv || return 1
    sd_batt_real_v || return 1
    rv=$_sd_rv
    _sd_clamp "${_st_ufcs_t:-42}" 36 55 42; tmax=$_sd_rv
    [ "$rv" -lt "$tmax" ] || return 1
    sd_uf_locate "$p" || return 1
    [ -w "$_sd_uf_d/force_val" ] || return 1
    if ! sd_uf_read "$_sd_uf_d"; then
        sd_uf_soft 120
        _sd_uf_soft_log "UFCS 票值读不到，先不接管（2 分钟后重试）"
        return 1
    fi
    orig=$_sd_uf_val
    if [ "$orig" -lt 800 ] || [ "$orig" -gt 12000 ]; then
        sd_uf_soft 20
        _sd_uf_soft_log "UFCS 票值 ${orig}mA 越界，先不接管（20 秒后重试）"
        return 1
    fi
    _sd_uf_ma=$orig
    [ "$_sd_uf_ma" -gt 6000 ] && _sd_uf_ma=6000
    if ! sd_uf_put "$_sd_uf_d" "$_sd_uf_ma"; then
        printf '1\n' >"$SD_UF_HOLD" 2>/dev/null
        sd_uf_cool 300
        sd_warn charge "UFCS 节点写不进，本次开机不再尝试"
        return 1
    fi
    _sd_uf_val=-1
    if ! sd_uf_read "$_sd_uf_d" ||
       [ "$_sd_uf_val" -lt $(( _sd_uf_ma * 9 / 10 )) ] ||
       [ "$_sd_uf_val" -gt $(( _sd_uf_ma * 11 / 10 )) ]; then
        sd_uf_put "$_sd_uf_d" "$orig"
        printf '1\n' >"$SD_UF_HOLD" 2>/dev/null
        sd_uf_cool 300
        sd_warn charge "UFCS force_val 回读不一致（写 ${_sd_uf_ma}mA 读 ${_sd_uf_val}mA），本次开机不再尝试"
        return 1
    fi
    if [ -e "$_sd_uf_d/force_active" ]; then
        if ! printf '1\n' >"$_sd_uf_d/force_active" 2>/dev/null || ! sd_uf_active_bit "$_sd_uf_d"; then
            printf '0\n' >"$_sd_uf_d/force_active" 2>/dev/null
            sd_uf_put "$_sd_uf_d" "$orig"
            printf '1\n' >"$SD_UF_HOLD" 2>/dev/null
            sd_uf_cool 300
            sd_warn charge "UFCS force_active 不可写或未生效，本次开机不再尝试"
            return 1
        fi
    fi
    printf '%s %s %s\n' "$p" "$orig" "${_sd_uf_u:-ma}" >"$SD_UF_LEASE" 2>/dev/null
    _sd_uf_on=1
    if [ -f "$SD_SCR_ORIG" ]; then
        sd_scr_release
        sd_dbg charge "UFCS 接管后释放亮屏 FCC"
    fi
    _sd_uf_miss=0
    _sd_uf_pmiss=0
    _sd_uf_clamp=0
    _sd_uf_soft_log_at=0
    rm -f "$SD_UF_SOFT" 2>/dev/null
    _sd_clamp "${_st_ufcs_mv:-4400}" 4000 4600 4400; tgt=$_sd_rv
    printf '%s %s %s\n' "$p" "$_sd_uf_ma" "$tgt" >"$SD_UF_STATE" 2>/dev/null
    sd_info charge "UFCS 接管：协议=$p 起点=${_sd_uf_ma}mA 目标=${tgt}mV"
    return 0
}

sd_uf_tick() {
    local p rv="" lp="" _lu_orig="" _lu_u="" _sp="" _sma="" _smv="" tgt _sd_uf_warn tmax
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    [ -f "$SD_RUN/ovp.hold" ] && return 0
    sd_proto_forget
    sd_proto_resolve
    p=$_sd_proto
    _sd_clamp "${_st_ufcs_t:-42}" 36 55 42; tmax=$_sd_rv

    if [ -f "$SD_UF_LEASE" ]; then
        read -r lp _lu_orig _lu_u <"$SD_UF_LEASE" 2>/dev/null
        case "$_lu_u" in ua|ma) _sd_uf_u=$_lu_u ;; esac
        sd_uf_auto || { sd_uf_release "已停用"; return 0; }
        if [ "${_sd_screen_on:-1}" != 1 ]; then
            sd_uf_release "息屏交还"
            return 0
        fi
        _sd_uf_on=1
        sd_batt_status_v
        case "$_sd_rv" in
            Charging) ;;
            *) sd_uf_release "不在充电"; rm -f "$SD_UF_SOFT" 2>/dev/null; _sd_uf_soft_log_at=0; return 0 ;;
        esac
        if ! sd_batt_real_v; then
            sd_uf_release "读不到电池温度"
            return 0
        fi
        rv=$_sd_rv
        if [ "$rv" -ge "$tmax" ]; then
            sd_uf_release "电池 ${rv}℃"
            sd_uf_cool 300
            return 0
        fi
        case "$p" in
            ufcs|pps)
                _sd_uf_pmiss=0
                if [ "$p" != "$lp" ]; then
                    sd_uf_release "协议转为 $p"
                    return 0
                fi ;;
            unknown)
                _sd_uf_pmiss=$(( ${_sd_uf_pmiss:-0} + 1 ))
                if [ "$_sd_uf_pmiss" -lt 3 ]; then
                    return 0
                fi
                sd_uf_release "协议转为 $p"
                return 0 ;;
            *)
                sd_uf_release "协议转为 $p"
                return 0 ;;
        esac
        sd_uf_locate "$p" || { sd_uf_release "节点消失"; return 0; }
        if [ -e "$_sd_uf_d/force_active" ]; then
            if sd_uf_active_bit "$_sd_uf_d"; then
                _sd_uf_miss=0
            else
                _sd_uf_miss=$(( ${_sd_uf_miss:-0} + 1 ))
                if [ "$_sd_uf_miss" -ge 3 ]; then
                    sd_uf_release "系统收回 force_active"
                    sd_uf_cool 60
                    return 0
                fi
                if ! printf '1\n' >"$_sd_uf_d/force_active" 2>/dev/null; then
                    sd_uf_release "force_active 写不进"
                    sd_uf_cool 300
                    return 0
                fi
                return 0
            fi
        fi
        if [ "${_sd_uf_ma:-0}" -lt 800 ]; then
            [ -s "$SD_UF_STATE" ] && read -r _sp _sma _smv <"$SD_UF_STATE" 2>/dev/null
            case "${_sma:-}" in ''|*[!0-9]*) _sma=0 ;; esac
            if [ "$_sma" -ge 800 ]; then
                _sd_uf_ma=$_sma
            elif sd_uf_read "$_sd_uf_d" && [ "$_sd_uf_val" -ge 800 ]; then
                _sd_uf_ma=$_sd_uf_val
            else
                sd_uf_release "票值无效"
                return 0
            fi
        fi
        sd_uf_batt_mv || return 0
        # 逼近 OVP 软线时不再依赖 P 控制慢降：先压到 1500mA 消除 IR 抬升；
        # 到 ovp_mv-35 附近主动交还 + 60 秒冷却（不写 ovp.hold，避免一次触发锁死到拔线）。
        _sd_clamp "${_st_ovp_mv:-4575}" 4300 4650 4575; _sd_uf_warn=$_sd_rv
        if [ "$_sd_uf_mv" -ge $((_sd_uf_warn - 35)) ]; then
            sd_uf_release "端电压 ${_sd_uf_mv}mV 逼近红线"
            sd_uf_cool 60
            return 0
        fi
        _sd_clamp "${_st_ufcs_mv:-4400}" 4000 4600 4400; tgt=$_sd_rv
        if [ "$_sd_uf_mv" -ge $((tgt + 120)) ] && [ "$_sd_uf_ma" -gt 1500 ]; then
            _sd_uf_ma=1500
            if sd_uf_put "$_sd_uf_d" "$_sd_uf_ma"; then
                _sd_uf_clamp=0
                printf '%s %s %s\n' "$p" "$_sd_uf_ma" "$_sd_uf_mv" >"$SD_UF_STATE" 2>/dev/null
                sd_info charge "UFCS 逼近红线：端电压 ${_sd_uf_mv}mV，票值压到 1500mA"
                return 0
            fi
            sd_uf_release "票值写不进"
            return 1
        fi
        sd_uf_next "$_sd_uf_ma" "$_sd_uf_mv"
        if [ "$_sd_uf_next" != "$_sd_uf_ma" ]; then
            sd_uf_put "$_sd_uf_d" "$_sd_uf_next" || { sd_uf_release "票值写不进"; return 1; }
            _sd_uf_ma=$_sd_uf_next
            _sd_uf_clamp=0
            printf '%s %s %s\n' "$p" "$_sd_uf_ma" "$_sd_uf_mv" >"$SD_UF_STATE" 2>/dev/null
            return 0
        fi
        if [ "$_sd_uf_mv" -lt $((tgt - 80)) ]; then
            if sd_uf_read "$_sd_uf_d"; then
                if [ "$_sd_uf_val" -lt "$_sd_uf_ma" ]; then
                    if [ "${_sd_uf_clamp:-0}" -lt 3 ]; then
                        sd_uf_put "$_sd_uf_d" "$_sd_uf_ma" || { sd_uf_release "票值写不进"; return 1; }
                        _sd_uf_clamp=$(( ${_sd_uf_clamp:-0} + 1 ))
                    elif [ "$_sd_uf_val" -ge 800 ]; then
                        _sd_uf_ma=$_sd_uf_val
                        _sd_uf_clamp=0
                        printf '%s %s %s\n' "$p" "$_sd_uf_ma" "$_sd_uf_mv" >"$SD_UF_STATE" 2>/dev/null
                    fi
                else
                    _sd_uf_clamp=0
                fi
            fi
        fi
        return 0
    fi

    sd_uf_auto || return 0
    sd_batt_status_v
    case "$_sd_rv" in
        Charging) ;;
        *) rm -f "$SD_UF_SOFT" 2>/dev/null; _sd_uf_soft_log_at=0; return 0 ;;
    esac
    [ -f "$SD_UF_HOLD" ] && return 0
    case "$p" in ufcs|pps) ;; *) return 0 ;; esac
    [ "${_sd_screen_on:-1}" = 1 ] || return 0
    sd_batt_real_v || return 0
    rv=$_sd_rv
    [ "$rv" -ge "$tmax" ] && return 0
    sd_uf_batt_mv || return 0
    sd_uf_cool_ok || return 0
    sd_uf_soft_ok || return 0
    sd_uf_engage "$p"
}

sd_uf_recover() {
    rm -f "$SD_UF_HOLD" "$SD_UF_COOL" "$SD_UF_SOFT" 2>/dev/null
    _sd_uf_miss=0
    _sd_uf_pmiss=0
    _sd_uf_clamp=0
    _sd_uf_soft_log_at=0
    [ -f "$SD_UF_LEASE" ] && sd_uf_release "启动自检"
    return 0
}

sd_uf_state() { [ -f "$SD_UF_LEASE" ] && printf on || printf off; }

sd_uf_line() {
    local p="" _sp="" _sma="" _smv=""
    if [ -f "$SD_UF_LEASE" ]; then
        read -r p _ <"$SD_UF_LEASE" 2>/dev/null
        [ -s "$SD_UF_STATE" ] && read -r _sp _sma _smv <"$SD_UF_STATE" 2>/dev/null
        case "$_sma" in ''|*[!0-9]*) _sma="" ;; esac
        printf '%s 接管中 %smA' "${p:-?}" "${_sma:-${_sd_uf_ma:-0}}"
        return 0
    fi
    [ "$(sd_state_get ufcs_auto 1)" = 0 ] && { printf '已停用（action.sh ufcs on 可恢复）'; return 0; }
    [ -f "$SD_UF_HOLD" ] && { printf '本机节点不可写'; return 0; }
    sd_uf_cool_ok || { printf '高温冷却中'; return 0; }
    sd_uf_soft_ok || { printf '握手退避中'; return 0; }
    printf '待协议'
}


# ---------------------------------------------------------------- 充电阶梯解锁
# 「阶梯」的两个来源：系统 thermal HAL 按温度写 charge_control_limit /
# thermal_charging，以及驱动按电池温度自己分档。unlock 只动 HAL 侧——
# 写 0 表示不限流——并在写之前把原值备份到 run/unlock.orig，关闭、卸载时
# 还原。
#
# 刻意不碰两处：
#   - usb/current_max：输入侧能力上限，写它会打断 PD/VOOC 协商（3.0.4 的教训）；
#   - cool_down：写它会让 OPlus 重选档。PKB110 实测 ibat 4.3A 时写 2→0，
#     三秒后 18W 掉到 9.7W；3.1.13 起 sd_cool_tick 只读，一个字节都不写。
SD_UNLOCK_ORIG="$SD_RUN/unlock.orig"
_sd_unlock_log=""
_sd_unlock_at=-1
_sd_unlock_p_at=-1
_sd_unlock_p_w=0

# 电池侧整包功率（整数 W，32 位 mksh 安全，兼容 2S 折算）
_sd_batt_pwr_w_v() {
    local vbat="" ibat="" ibat_ma=0 vpack_mv=0 cells=1
    sd_ps_attr_v voltage_now && vbat=$_sd_rv
    sd_chg_current_v && ibat=$_sd_rv
    [ -n "$vbat" ] && [ -n "$ibat" ] || return 1
    sd_uv_norm "$vbat" && vbat=$_sd_rv
    case "$vbat" in ''|*[!0-9]*) return 1 ;; esac
    case "${ibat#-}" in ''|*[!0-9]*) return 1 ;; esac
    [ "$ibat" -lt 0 ] && ibat=$((-ibat))
    ibat_ma=$((ibat / 1000))
    vpack_mv=$((vbat / 1000))
    sd_cells_resolve && cells=$_sd_rv
    sd_volt_pack "$vpack_mv" "$cells"
    vpack_mv=$_sd_rv
    case "$vpack_mv" in ''|*[!0-9]*) return 1 ;; esac
    _sd_rv=$(( (ibat_ma * vpack_mv) / 1000000 ))
    return 0
}

sd_unlock_list() {
    printf '%s\n' \
        "$SD_PS/battery/charge_control_limit" \
        "$SD_PS/battery/thermal_charging" \
        "$SD_PS/battery/step_charging" \
        "$SD_OPLUS_CHG/thermal_charging" \
        "$SD_OPLUS_CHG/step_charging"
}

sd_unlock_restore() {
    local p v n=0
    _sd_unlock_p_at=-1
    _sd_unlock_p_w=0
    [ -f "$SD_UNLOCK_ORIG" ] || return 0
    while IFS='|' read -r p v; do
        [ -n "$p" ] && [ -e "$p" ] || continue
        printf '%s\n' "$v" >"$p" 2>/dev/null && n=$((n + 1))
    done <"$SD_UNLOCK_ORIG"
    rm -f "$SD_UNLOCK_ORIG"
    _sd_unlock_log=""
    [ "$n" -gt 0 ] && sd_dbg charge "阶梯解锁：还原 $n 个节点"
    return 0
}


sd_unlock_tick() {
    local on p cur pwr n=0 now
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    on=${_st_chg_unlock:-0}
    if [ "$on" != 1 ]; then
        sd_unlock_restore
        return 0
    fi

    # 只在充电时动这些节点：未插电时写 0 无意义，还可能影响下次插电握手
    sd_batt_status_v
    case "$_sd_rv" in
        Charging|Full) ;;
        *) _sd_unlock_p_at=-1; _sd_unlock_p_w=0; return 0 ;;
    esac

    # 不看温度：开着就一直压 0，HAL 写回来也再压。
    mkdir -p "$SD_RUN" 2>/dev/null
    for p in $(sd_unlock_list); do
        [ -e "$p" ] && [ -w "$p" ] || continue
        sd_read1 "$p" || continue
        cur=$_sd_rv
        [ "$cur" = 0 ] && continue
        grep -qxF "$p|$cur" "$SD_UNLOCK_ORIG" 2>/dev/null ||
            printf '%s|%s\n' "$p" "$cur" >>"$SD_UNLOCK_ORIG"
        if printf '0\n' >"$p" 2>/dev/null; then
            # 回读校验：只读节点会静默吞掉写入，不回读会把「没写进去」算成成功
            if sd_read1 "$p" && [ "$_sd_rv" = 0 ]; then
                n=$((n + 1))
            elif [ "$_sd_unlock_log" != nowrite ]; then
                sd_warn charge "阶梯解锁：${p#$SD_PS/} 写不进 0（节点只读或值被拒）"
                _sd_unlock_log=nowrite
            fi
        elif [ "$_sd_unlock_log" != fail ]; then
            sd_warn charge "阶梯解锁失败：${p#$SD_PS/} 写不进去"
            _sd_unlock_log=fail
        fi
    done

    # HAL 可能过一轮又写回去，这里会再压 0；日志按分钟节流，免得刷屏。
    now=$(qc_up)
    case "$now" in ''|*[!0-9]*) now=0 ;; esac
    if [ "$n" -gt 0 ] && { [ "$_sd_unlock_at" -lt 0 ] || [ "$now" -lt "$_sd_unlock_at" ] || [ $((now - _sd_unlock_at)) -ge 60 ]; }; then
        sd_info charge "阶梯解锁：$n 个节点写 0（原值备份在 run/unlock.orig）"
        _sd_unlock_at=$now
    fi

    # 写入后 20 秒观测一次电池侧功率：只记日志、不回退开关
    if [ "$n" -gt 0 ] && [ "${_sd_unlock_p_at:--1}" -lt 0 ]; then
        _sd_unlock_p_at=$now
        _sd_unlock_p_w=0
        _sd_batt_pwr_w_v && _sd_unlock_p_w=$_sd_rv
    elif [ "${_sd_unlock_p_at:--1}" -ge 0 ]; then
        if [ "$now" -lt "$_sd_unlock_p_at" ]; then
            _sd_unlock_p_at=-1
            _sd_unlock_p_w=0
        elif [ $((now - _sd_unlock_p_at)) -ge 20 ]; then
            pwr=0; _sd_batt_pwr_w_v && pwr=$_sd_rv
            if [ "${_sd_unlock_p_w:-0}" -ge 5 ]; then
                if [ "$pwr" -lt $((_sd_unlock_p_w + 1)) ]; then
                    sd_warn charge "阶梯解锁：写 0 后功率没变化（${_sd_unlock_p_w}W→${pwr}W），本机限流可能不在这些节点上"
                else
                    sd_info charge "阶梯解锁生效：${_sd_unlock_p_w}W→${pwr}W"
                fi
            fi
            _sd_unlock_p_at=-1
            _sd_unlock_p_w=0
        fi
    fi
    return 0
}


# ---------------------------------------------------------------- 充电快照

# 以前查一次充电问题要 cat 七八个节点：usb 电压、电流上限、电池电流、
# cool_down、voocchg_ing、charge_technology…… 这里压成一行，状态一变就落
# 日志，充电中每 10 分钟补一条，日志自己就是时间线。
# 判重一律用"状态签名"：
#   电量 5%、温度 2℃、电池电压 20mV、电池电流 200mA 归并，其余状态字段原样。
#   整行比较会把 vbat 几十 mV、ibat 几十 mA 的抖动当成变化，充电时每 3 秒落
#   一条，日志全被这种噪声占满；档位切换（几百 mA 以上）仍然照记。
_sd_chg_last=""
_sd_chg_last_st=""
_sd_chg_at=0
_sd_chg_scan=0
_sd_chg_key=""
_sd_chg_line_v=""
_sd_chg_sig_v=""

# 有的机型 power_supply 的 voltage_now / current_max 报 mV/mA（4000 表示 4.0V），
# 多数报 µV/µA，两者差 1000 倍。按量级归一：小于 20000 的先乘 1000，再看结果
# 是否落在合理区间，避免把 0.03V（30000µV）这种空载值也乘上去。
sd_uv_norm() {
    local v="$1" a=${1#-}
    case "$a" in ''|*[!0-9]*) _sd_rv=$v; return 1 ;; esac
    if [ "$v" -gt 0 ] && [ "$v" -lt 20000 ]; then
        local t=$((v * 1000))
        if [ "$t" -ge 100000 ] && [ "$t" -le 30000000 ]; then _sd_rv=$t; return 0; fi
    fi
    _sd_rv=$v
    return 0
}

_sd_cur_lock=""

_sd_cur_ua_locked() {
    local f="${SD_DATA:-}/cur.unit" _u=""
    [ "${_sd_cur_lock:-}" = ua ] && return 0
    if [ -n "${SD_DATA:-}" ] && [ -f "$f" ]; then
        IFS= read -r _u <"$f" 2>/dev/null || :
        _u=${_u%"$SD_CR"}
        [ "$_u" = ua ] && { _sd_cur_lock=ua; return 0; }
    fi
    return 1
}

_sd_cur_ua_lock() {
    _sd_cur_ua_locked && return 0
    _sd_cur_lock=ua
    if [ -n "${SD_DATA:-}" ]; then
        [ -d "$SD_DATA" ] || mkdir -p "$SD_DATA" 2>/dev/null
        printf 'ua\n' >"${SD_DATA}/cur.unit" 2>/dev/null
    fi
    return 0
}

_sd_cur_chg_t0=""

# 小/中等读数（≤50000）按 mA 认需旁证（bcc_current 同量级或 电量<85% 充电中），防满电涓流 µA 误放大。
# 守护进程内（_sd_in_daemon=1）要求充电状态持续 3 秒才采信电量旁证，避免刚插电窗口 µA 小读数误锁 mA。
_sd_cur_small_charging_ma() {
    local a="$1" bcc cap now
    [ "${_sd_cur_lock:-}" = ma ] && return 0
    if sd_read1 "$SD_OPLUS_CHG/bcc_current" 2>/dev/null; then
        bcc=${_sd_rv#-}
        case "$bcc" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$bcc" -ge 50 ] && [ "$a" -ge $((bcc / 3)) ] && [ "$a" -le $((bcc * 3)) ]; then
                    _sd_cur_lock=ma
                    return 0
                fi ;;
        esac
    fi
    if sd_ps_attr_v capacity; then
        cap=$_sd_rv
        case "$cap" in ''|*[!0-9]*) return 1 ;; esac
        [ "$cap" -lt 85 ] || return 1
        if [ "${_sd_in_daemon:-0}" = 1 ]; then
            now=$(qc_up)
            case "$now" in ''|*[!0-9]*) now=0 ;; esac
            if [ -z "${_sd_cur_chg_t0:-}" ] || [ "$now" -lt "${_sd_cur_chg_t0:-0}" ] || [ $((now - ${_sd_cur_chg_t0:-0})) -gt 30 ]; then
                _sd_cur_chg_t0=$now
                return 1
            fi
            [ $((now - ${_sd_cur_chg_t0:-0})) -ge 3 ] && { _sd_cur_lock=ma; return 0; }
            return 1
        fi
        _sd_cur_lock=ma
        return 0
    fi
    return 1
}

sd_i_norm() {
    local p="$1" v="${2:-}" a
    case "$v" in ''|-|*[!0-9-]*) _sd_rv=$v; return 1 ;; esac
    a=${v#-}
    case "$a" in ''|*[!0-9]*) _sd_rv=$v; return 1 ;; esac
    if [ "$a" -gt 50000 ]; then
        case "$p" in
            */battery/current_now|*/bms/current_now|*/battery/current_avg|*/battery/input_current_now) _sd_cur_ua_lock ;;
        esac
        _sd_rv=$v
        return 0
    fi
    case "$p" in
        */bcc_current|*/bcc_max|*/normal_current_now|*/step_charging_current|\
        */chg_current_max|*/input_current_limit|*/charger/current_max)
            _sd_rv=$((v * 1000)) ;;
        */battery/current_now|*/bms/current_now|*/battery/current_avg|*/battery/input_current_now)
            if _sd_cur_ua_locked; then
                _sd_rv=$v
            elif [ "${_sd_cur_lock:-}" = ma ]; then
                _sd_rv=$((v * 1000))
            else
                sd_batt_status_v
                case "$_sd_rv" in
                    Charging) _sd_cur_small_charging_ma "$a" && _sd_rv=$((v * 1000)) || _sd_rv=$v ;;
                    # 拔线/停充：清掉持续充电起点，下次插电重新计时
                    *) _sd_cur_chg_t0=""; _sd_rv=$v ;;
                esac
            fi ;;
        *) _sd_rv=$v ;;
    esac
    return 0
}


_sd_chg_fmt() {
    awk -v a="$1" -v b="$2" -v c="$3" -v d="$4" 'BEGIN {
        printf "%s %s %s %s",
            (a ~ /^-?[0-9]+$/ ? sprintf("%.2f", a / 1000000) : "?"),
            (b ~ /^-?[0-9]+$/ ? sprintf("%.2f", b / 1000000) : "?"),
            (c ~ /^-?[0-9]+$/ ? sprintf("%.3f", c / 1000000) : "?"),
            (d ~ /^-?[0-9]+$/ ? sprintf("%d", d / 1000) : "?")
    }'
}

# 输入侧实测电流（µA）。usb/current_max 是充电器能力上限，不是实际输入，
# 日志里只写 imax 会让人以为一直卡在 2A。这里优先读实测值。
sd_chg_input_v() {
    local chg="${1:-1}" online="${2:--1}" raw_imax="${3:-0}"
    local p v abs best=0 babs=0 norm_ok=0
    case "${raw_imax#-}" in ''|*[!0-9]*) raw_imax=0 ;; esac
    if [ "$online" != 0 ]; then
        if [ "$raw_imax" -gt 0 ]; then
            [ "$raw_imax" -lt 100000 ] && norm_ok=1
        elif [ "$chg" = 1 ]; then
            norm_ok=1
        fi
    fi
    for p in "$SD_OPLUS_USB/current_now" "$SD_PS/usb/current_now" "$SD_PS/usb/input_current_now" \
             "$SD_PS/usb/current_avg" "$SD_PS/usb_input/current_now" \
             "$SD_OPLUS_CHG/charger/current_now" "$SD_OPLUS_CHG/current_now" \
             "$SD_PS/charger/current_now" "$SD_PS/battery/input_current_now"; do
        [ -e "$p" ] || continue
        sd_read1 "$p" || continue
        v=$_sd_rv
        abs=${v#-}
        case "$abs" in ''|*[!0-9]*) continue ;; esac
        [ "$abs" -eq 0 ] && continue
        [ "$norm_ok" = 1 ] && sd_uv_norm "$abs" && abs=$_sd_rv
        if [ "$abs" -gt "$babs" ]; then best=$abs; babs=$abs; fi
    done
    [ "$babs" -gt 0 ] && { _sd_rv=$best; return 0; }
    return 1
}

# 电池电流，统一换算成 µA。灭屏后 power_supply 的 current_now 常停在 0 不刷新，
# 而 bcc_parms 仍在更新，所以先问 bcc，再回退 current_now / bms / current_avg。
sd_chg_current_v() {
    local v abs babs=0 best=0 have=0 _cp=""
    [ "${1:-}" = sampled ] || sd_bcc_parse
    if [ "$_sd_cell_ok" = 1 ] && [ -n "$_sd_cell_ma" ]; then
        best=$((_sd_cell_ma * 1000))
        case "$best" in ''|*[!0-9-]*) best=0 ;; esac
        have=1
        babs=$best; [ "$babs" -lt 0 ] && babs=$((-babs))
        # 绝对值 ≥50mA 才认 bcc 的第 9 段；有的机型这一段不是总电流，
        # 读出来就是 -1~-5mA 这种噪声，会盖掉真实值。
        [ "$babs" -ge 50000 ] && { _sd_rv=$best; return 0; }
    fi
    for v in current_now bms/current_now battery/current_avg; do
        _cp=""
        case "$v" in
            current_now)
                if sd_ps_attr_v current_now; then
                    _cp=${_sd_ps_hit:-$SD_PS/battery/current_now}
                elif sd_read1 "$SD_PS/battery/current_now"; then
                    _cp="$SD_PS/battery/current_now"
                else
                    continue
                fi
                ;;
            *)
                sd_read1 "$SD_PS/$v" || continue
                _cp="$SD_PS/$v"
                ;;
        esac
        v=$_sd_rv
        case "${v#-}" in ''|*[!0-9]*) continue ;; esac
        sd_i_norm "$_cp" "$v" || continue
        v=$_sd_rv
        abs=${v#-}
        case "$abs" in ''|*[!0-9]*) continue ;; esac
        [ "$abs" -eq 0 ] && continue
        have=1
        if [ "$best" -eq 0 ] || [ "$abs" -gt "$babs" ]; then
            best=$v
            babs=$abs
        fi
    done
    [ "$have" = 1 ] && { _sd_rv=$best; return 0; }
    return 1
}

# 填 _sd_chg_line_v（日志行）与 _sd_chg_sig_v（判重签名）。
# 用全局变量而不是命令替换，两个结果才都留得住。
sd_chg_line_fill() {
    local cap vbat ibat vusb iusb imax type rtype cool vooc tech bt st f capk btk pwk pwc ibm usbk
    local pin pb cells ibs online raw_vmax raw_imax chg vpack vp _iabs
    st=""; sd_batt_status_v && st=$_sd_rv
    chg=0; case "$st" in Charging|Full) chg=1 ;; esac
    cap=""; sd_ps_attr_v capacity && cap=$_sd_rv
    vbat=""; sd_ps_attr_v voltage_now && vbat=$_sd_rv
    ibat=""; sd_chg_current_v && ibat=$_sd_rv
    vusb=""; sd_read1 "$SD_OPLUS_USB/voltage_now" && vusb=$_sd_rv || { sd_read1 "$SD_PS/usb/voltage_now" && vusb=$_sd_rv; }
    imax=""; sd_read1 "$SD_OPLUS_USB/current_max" && imax=$_sd_rv || { sd_read1 "$SD_PS/usb/current_max" && imax=$_sd_rv; }
    raw_vmax=0; sd_read1 "$SD_OPLUS_USB/voltage_max" && raw_vmax=$_sd_rv || { sd_read1 "$SD_PS/usb/voltage_max" && raw_vmax=$_sd_rv; }
    case "${raw_vmax#-}" in ''|*[!0-9]*) raw_vmax=0 ;; esac
    raw_imax=${imax:-0}; case "${raw_imax#-}" in ''|*[!0-9]*) raw_imax=0 ;; esac
    online=-1
    for vp in "$SD_OPLUS_USB/online" "$SD_OPLUS_USB/present" "$SD_PS/usb/online" "$SD_PS/usb/present"; do
        sd_read1 "$vp" && { online=$_sd_rv; break; }
    done
    case "${online#-}" in ''|*[!0-9]*) online=-1 ;; esac
    iusb=""; sd_chg_input_v "$chg" "$online" "$raw_imax" && iusb=$_sd_rv
    type=""; sd_read1 "$SD_OPLUS_USB/type" && type=$_sd_rv || { sd_read1 "$SD_PS/usb/type" && type=$_sd_rv; }
    rtype=""; sd_read1 "$SD_OPLUS_USB/real_type" && rtype=$_sd_rv || { sd_read1 "$SD_PS/usb/real_type" && rtype=$_sd_rv; }
    cool=""; sd_read1 "$SD_OPLUS_CHG/cool_down" && cool=$_sd_rv
    vooc=""
    for vp in "$SD_OPLUS_CHG/voocchg_ing" "$SD_OPLUS_USB/voocchg_ing" "$SD_PS/battery/voocchg_ing"; do
        sd_read1 "$vp" && { vooc=$_sd_rv; break; }
    done
    if [ "$vooc" = 0 ] && [ -n "$ibat" ]; then
        _iabs=$ibat; [ "$_iabs" -lt 0 ] && _iabs=$((-_iabs))
        [ "$_iabs" -ge 8000000 ] && vooc="?"
    fi
    tech=""; sd_read1 "$SD_OPLUS_CHG/charge_technology" && tech=$_sd_rv
    bt=""; sd_batt_temp_v && bt=$_sd_rv
    # 归一单位，未插电且 vmax 本就处于 µV 量级时不放大 vusb 悬空噪声
    [ -n "$vbat" ] && sd_uv_norm "$vbat" && vbat=$_sd_rv
    if [ -n "$vusb" ] && [ "$online" != 0 ] && { [ "$chg" = 1 ] || { [ "$raw_vmax" -lt 100000 ] && [ "$raw_imax" -lt 100000 ]; }; }; then
        sd_uv_norm "$vusb" && vusb=$_sd_rv
    fi
    [ -n "$imax" ] && sd_uv_norm "$imax" && imax=$_sd_rv

    cells=1
    sd_cells_resolve && cells=$_sd_rv
    vpack=$vbat
    if [ "$cells" = 2 ] && [ -n "$vbat" ]; then
        case "$vbat" in ''|*[!0-9]*) ;; *)
            [ "$vbat" -ge 2500000 ] && [ "$vbat" -le 5000000 ] && vpack=$((vbat * 2))
        ;; esac
    fi

    # 输入侧与电池侧功率都算出来：输入掉、电池不掉是充电器/线的问题；
    # 两边一起掉才是负载或降档。日志里没有这两个数就只能猜。
    pin=-1; pb=-1
    if [ -n "$iusb" ] && [ -n "$vusb" ]; then
        pin=$(awk -v i="$iusb" -v v="$vusb" 'BEGIN{ printf "%.1f", (i<0?-i:i)*v/1e12 }' 2>/dev/null)
    fi
    if [ -n "$ibat" ] && [ -n "$vpack" ]; then
        pb=$(awk -v i="$ibat" -v v="$vpack" \
            'BEGIN{ printf "%.1f", (i<0?-i:i)*v/1e12 }' 2>/dev/null)
    fi
    case "$pin" in ''|*[!0-9.]*|-1) pin="?" ;; esac
    case "$pb"  in ''|*[!0-9.]*|-1) pb="?"  ;; esac

    f=$(_sd_chg_fmt "$vusb" "$imax" "$vbat" "$ibat")
    # shellcheck disable=SC2086
    set -- $f
    if [ -n "$iusb" ]; then
        ibs=$(awk -v x="$iusb" 'BEGIN{ printf "%.2f", (x<0?-x:x)/1e6 }' 2>/dev/null)
    else
        ibs="?"
    fi
    case "$ibs" in ''|*[!0-9.]*) ibs="?" ;; esac
    [ "$pb" != -0.0 ] || pb=0.0
    _sd_chg_line_v=$(printf 'vusb=%sV iusb=%sA imax=%sA vbat=%sV ibat=%smA pin=%sW pb=%sW %s%% %s℃ cool=%s vooc=%s tech=%s type=%s rtype=%s scr=%s cells=%s status=%s' \
        "$1" "$ibs" "$2" "$3" "$4" "$pin" "$pb" "${cap:-?}" "${bt:-?}" "${cool:-?}" "${vooc:-?}" \
        "${tech:-?}" "${type:-?}" "${rtype:-?}" "${_sd_screen_on:-?}" "$cells" "${st:-?}")

    capk=${cap:-0}; btk=${bt:-0}
    case "$capk" in ''|*[!0-9]*) capk=0 ;; esac
    case "$btk" in ''|*[!0-9]*) btk=0 ;; esac

    # 判重不再看 vbat/ibat 的瞬时值；改用中值功率分档（1W）。
    # 未充电时只比状态/电量(5%)/温度(2℃)/类型/亮屏，防止空载电流与噪声刷屏。
    if [ "$chg" = 1 ]; then
        pwk=0
        if [ -n "$ibat" ] && [ -n "$vpack" ]; then
            pwc=1
            ibm=$ibat
            [ "$ibm" -lt 0 ] && ibm=$((-ibm))
            ibm=$((ibm / 1000))
            sd_power_median "$ibm" "$pwc" && ibm=$_sd_rv
            case "$ibm" in ''|*[!0-9]*) ibm=0 ;; esac
            case "$vpack" in ''|*[!0-9]*) vpack=0 ;; esac
            pwk=$(( ibm * (vpack / 1000) / 1000000 ))
        fi

        usbk=-1
        case "${vusb:-}" in ''|*[!0-9]*) ;; *) usbk=$(( (${vusb} + 500000) / 1000000 )) ;; esac
        _sd_chg_sig_v="st=${st:-?} pw=${pwk}W cap=$((capk / 5 * 5)) bt=$((btk / 2 * 2)) usb=$usbk imax=${imax:-?} type=${type:-?} cool=${cool:-?} vooc=${vooc:-?} tech=${tech:-?} scr=${_sd_screen_on:-?}"
    else
        _sd_chg_sig_v="st=${st:-?} cap=$((capk / 5 * 5)) bt=$((btk / 2 * 2)) type=${type:-?} scr=${_sd_screen_on:-?}"
    fi
}

sd_chg_line() {
    sd_chg_line_fill
    printf '%s' "$_sd_chg_line_v"
}

# 校验非负整数并剥离前导 0，避免 dash/mksh 的 $((...)) 把 0800 当八进制报错。
_sd_tier_uint() {
    local v="$1"
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    while :; do
        case "$v" in
            0[0-9]*) v=${v#0} ;;
            *) break ;;
        esac
    done
    _sd_rv="$v"
    return 0
}

# 把电流节点原值归一成 mA 整数写入 _sd_rv：>=50000 按 µA 除以 1000（覆盖 100mA USB 挂起
# 档 100000µA），<50000 按 mA 原样输出（避免把 oplus_chg/bcc_current/input_current_limit 的
# 4400mA 误除以 1000 变成 4mA）。
_sd_tier_to_ma() {
    local v=""
    _sd_tier_uint "$2" || return 1
    v=$_sd_rv
    if [ "$v" -ge 50000 ]; then
        _sd_rv=$((v / 1000))
    else
        _sd_rv=$v
    fi
    return 0
}

# 节点展示格式化：区分电流节点（mA/µA 归一）与 charge_control_limit（<=100 为温控档位，不是 µA）。
_sd_tier_fmt() {
    local p="$1" raw="$2" v=""
    case "$p" in
        */charge_control_limit|*/charge_control_limit_max)
            _sd_tier_uint "$raw" || { printf '%s' "$raw"; return 0; }
            v=$_sd_rv
            if [ "$v" -ge 50000 ]; then
                printf '%smA' "$((v / 1000))"
            elif [ "$v" -gt 100 ]; then
                printf '%smA' "$v"
            else
                printf '%s' "$v"
            fi
            return 0 ;;
        */constant_charge_current|*/constant_charge_current_max|*/current_max|\
        */input_current_limit|*/bcc_current|*/chg_current_max)
            _sd_tier_to_ma "$p" "$raw" || { printf '%s' "$raw"; return 0; }
            printf '%smA' "$_sd_rv"
            return 0 ;;
    esac
    printf '%s' "$raw"
}

_sd_tier_name() {
    local p="$1"
    case "$p" in
        "$SD_PS/battery/"*) printf '%s' "${p##*/}" ;;
        "$SD_PS/"*)         printf '%s' "${p#$SD_PS/}" ;;
        "$SD_OPLUS_USB/"*)  printf 'usb/%s' "${p##*/}" ;;
        *)                  printf '%s' "${p##*/}" ;;
    esac
}

_sd_tier_row() {
    local p="$1" hint="$2" v="" w="" tag=""
    [ -e "$p" ] || return 1
    sd_read1 "$p" || return 1
    v=$(_sd_tier_fmt "$p" "$_sd_rv")
    [ -w "$p" ] && w=yes || w=no
    case "$p" in
        "$SD_OPLUS_CHG/"*|"$SD_OPLUS_USB/"*|"${SD_OPLUS_CHG%/*}/charger/"*|*/oplus_chg/*) tag="[oplus] " ;;
    esac
    printf '  %-28s %-9s %s\n' "$(_sd_tier_name "$p")" "$v" "$w"
    printf '      %s%s\n' "$tag" "$hint"
    _sd_tier_hit=$((_sd_tier_hit + 1))
    return 0
}

# 同名节点两处都查且不互相遮蔽：ColorOS 上 power_supply 常有占位 0，真实限流在 oplus_chg。
_sd_tier_pair() {
    local n="$1" hint="$2" hit=0
    _sd_tier_row "$SD_PS/battery/$n" "$hint" && hit=1
    [ "$SD_OPLUS_CHG/$n" != "$SD_PS/battery/$n" ] && \
        _sd_tier_row "$SD_OPLUS_CHG/$n" "$hint" && hit=1
    [ "$hit" = 1 ]
}

# 从候选路径挑出最有效电流（mA，上限 50000mA 防 INT_MAX 哨兵），优先非零值避免被占位 0 遮蔽。
_sd_tier_pick_ma() {
    local p="" best="" v=""
    _sd_rv=""
    for p in "$@"; do
        [ -e "$p" ] && sd_read1 "$p" || continue
        _sd_tier_to_ma "$p" "$_sd_rv" || continue
        v=$_sd_rv
        if [ "$v" -gt 0 ] && [ "$v" -le 50000 ]; then
            _sd_rv=$v
            return 0
        fi
        [ -z "$best" ] && [ "$v" -le 50000 ] && best=$v
    done
    [ -n "$best" ] && { _sd_rv=$best; return 0; }
    return 1
}

# 用节点值直接指出限流点，不用人再算。
_sd_tier_verdict() {
    local p="" v="" th="" lim="" cool="" fcc_ma="" cmax_ma="" hit=""

    for p in "$SD_PS/battery/thermal_charging" "$SD_OPLUS_CHG/thermal_charging"; do
        [ -e "$p" ] && sd_read1 "$p" && _sd_tier_uint "$_sd_rv" || continue
        v=$_sd_rv
        if [ "$v" -gt 0 ]; then th=$v; break; fi
    done
    [ -n "$th" ] && { printf '限流点：系统温控正在限充（thermal_charging=%s）\n' "$th"; hit=1; }

    for p in "$SD_PS/battery/charge_control_limit" "$SD_OPLUS_CHG/charge_control_limit"; do
        [ -e "$p" ] && sd_read1 "$p" && _sd_tier_uint "$_sd_rv" || continue
        v=$_sd_rv
        if [ "$v" -gt 0 ]; then lim=$v; break; fi
    done
    if [ -n "$lim" ]; then
        if [ "$lim" -ge 50000 ]; then
            printf '限流点：thermal HAL 写入了 %smA\n' "$((lim / 1000))"
        elif [ "$lim" -gt 100 ]; then
            printf '限流点：thermal HAL 写入了 %smA\n' "$lim"
        else
            printf '限流点：thermal HAL 限流档位 %s（charge_control_limit=%s）\n' "$lim" "$lim"
        fi
        hit=1
    fi

    for p in "$SD_PS/battery/cool_down" "$SD_OPLUS_CHG/cool_down" \
             "$SD_OPLUS_CHG/oplus_cool_down" "${SD_OPLUS_CHG%/*}/charger/cool_down"; do
        [ -e "$p" ] && sd_read1 "$p" && _sd_tier_uint "$_sd_rv" || continue
        v=$_sd_rv
        if [ "$v" -gt 0 ]; then cool=$v; break; fi
    done
    if [ -n "$cool" ]; then
        if [ "$cool" = 1 ]; then
            printf '限流点：系统仅 10W 限制（cool_down=1，请检查电池设置/温控开关）\n'
        else
            printf '限流点：驱动降流档 cool_down=%s\n' "$cool"
        fi
        hit=1
    fi

    _sd_tier_pick_ma "$SD_PS/battery/constant_charge_current_max" \
                     "$SD_OPLUS_CHG/constant_charge_current_max" && fcc_ma=$_sd_rv
    _sd_tier_pick_ma "$SD_PS/battery/current_max" \
                     "$SD_OPLUS_CHG/current_max" \
                     "$SD_PS/battery/chg_current_max" \
                     "$SD_OPLUS_CHG/chg_current_max" && cmax_ma=$_sd_rv
    if [ -n "$fcc_ma" ] && [ -n "$cmax_ma" ] && [ "$fcc_ma" -gt 0 ] && [ "$cmax_ma" -gt 0 ]; then
        if [ $((fcc_ma * 10)) -lt $((cmax_ma * 9)) ]; then
            printf '限流点：FCC %smA，低于上限 %smA\n' "$fcc_ma" "$cmax_ma"
            hit=1
        fi
    fi

    [ -n "$hit" ] || printf '限流点：没有节点在压，功率由充电器档位与电池电压决定\n'
}

# 把真正能改充电电流的节点全列出来，谁在限一眼可见。
# 3.0.8 删掉了 horae 开关：它只管 CPU/GPU 降频与亮度，跟充电无关。
sd_tier_report() {
    local bt="" proto="" st="" offline=""
    _sd_tier_hit=0

    sd_batt_temp_v && bt=$_sd_rv
    sd_proto_forget
    sd_proto_resolve && proto=$_sd_proto
    sd_batt_status_v && st=$_sd_rv
    case "$st" in Charging|Full) ;; *) offline=1 ;; esac
    case "$proto" in ''|unknown|none) proto="?" ;; esac

    printf '充电阶梯诊断（能左右充电电流的节点）\n\n'
    printf '  %-28s %-9s %s\n' "node" "value" "wr"

    _sd_tier_pair "charge_control_limit"    "thermal HAL 额外限流，0=未限"
    _sd_tier_pair "charge_control_limit_max" "thermal HAL 可写到这个上限"
    _sd_tier_pair "thermal_charging"        "1=系统温控正在限充"
    _sd_tier_pair "step_charging"           "阶梯充电开关（部分机型有）"
    _sd_tier_pair "constant_charge_current_max" "电池侧 FCC，驱动当前允许值"
    _sd_tier_pair "constant_charge_current" "同上（瞬时目标）"
    _sd_tier_pair "current_max"             "电池侧上限"
    _sd_tier_row  "$SD_PS/battery/input_current_limit" "MTK 输入限流"
    _sd_tier_row  "$SD_PS/usb/current_max"  "输入侧上限，写它会打断 PD/VOOC"
    [ "$SD_OPLUS_USB/current_max" != "$SD_PS/usb/current_max" ] && \
        _sd_tier_row "$SD_OPLUS_USB/current_max" "输入侧上限，写它会打断 PD/VOOC"
    _sd_tier_pair "bcc_current"             "分电流档（双电芯）"
    _sd_tier_pair "chg_current_max"         "驱动侧充电电流上限"
    _sd_tier_pair "cool_down"               "亮屏降流档，0=不降"
    _sd_tier_row  "$SD_OPLUS_CHG/oplus_cool_down" "亮屏降流档，0=不降"
    _sd_tier_row  "${SD_OPLUS_CHG%/*}/charger/cool_down" "亮屏降流档，0=不降"

    if [ "$_sd_tier_hit" -eq 0 ]; then
        printf '  （一个都没找到：这台机的限流在驱动内部，没有对外节点）\n'
    fi

    printf '\n电池 %s℃  协议 %s  状态 %s\n' "${bt:-?}" "${proto:-?}" "${st:-?}"
    if [ -n "$offline" ]; then
        printf '当前没在充电，上面输入侧的数值是待机默认值，不代表协商结果。\n'
        printf '限流点：当前未充电，插电后再判定\n'
    else
        _sd_tier_verdict
    fi

    printf '\n判读：\n'
    printf '  阶梯来自两处：系统 thermal HAL 写 charge_control_limit / thermal_charging，\n'
    printf '  以及充电驱动按电池温度自己分档（oplus 的 cool_down）。\n'
    printf '  取消这些限制：unlock on（写入前备份原值；不看电池温度，要还原得手动 unlock off）\n'
    printf '  只想看当前谁在限：保持现状，用 diag 采样对比 unlock 前后。\n'
}

sd_chg_snapshot() {
    local charging="${1:-0}" line st now why key
    [ "${_sd_lv:-0}" -ge 1 ] || return 0
    _sd_uptime; now=$_sd_rv
    # 插拔的瞬间必须记下来，只有"状态没变"时才按 30s 节流（兼容开机早期 _sd_chg_scan=0）
    if [ "$charging" = "${_sd_chg_last_chg:-x}" ] && [ "$charging" != 1 ] && \
       [ "${_sd_chg_scan:-0}" -gt 0 ] && [ "$now" -ge "$_sd_chg_scan" ] && \
       [ $((now - _sd_chg_scan)) -lt 30 ]; then
        return 0
    fi
    _sd_chg_scan=$now
    _sd_chg_last_chg=$charging

    st=""; sd_batt_status_v && st=$_sd_rv
    sd_chg_line_fill
    line=$_sd_chg_line_v
    key=$_sd_chg_sig_v

    why=变化
    if [ -z "$_sd_chg_key" ]; then
        why=首帧                      # 开启日志后第一帧必须是完整现场，否则要看历史得等下一次变化
    elif [ "$st" != "$_sd_chg_last_st" ]; then
        _sd_chg_last_st=$st
        if [ "$st" = Full ]; then why=充满
        elif [ "$charging" = 1 ]; then why=插电
        else why=停充; fi
    fi
    _sd_chg_last_st=$st

    if [ "$key" = "$_sd_chg_key" ]; then
        if { [ "$charging" = 1 ] && [ $((now - _sd_chg_at)) -ge 600 ]; } || [ $((now - _sd_chg_at)) -ge 1800 ]; then
            _sd_chg_emit "定时 $line"
            _sd_chg_at=$now
        fi
        return 0
    fi
    _sd_chg_emit "$why $line"
    _sd_chg_key=$key
    _sd_chg_last=$line
    _sd_chg_at=$now
}

_sd_pd_miss=0
_sd_pd_prev=-1
_sd_pd_low=0
_sd_pd_vband=0
_sd_pd_vprev=0
_sd_pd_drop_at=0
_sd_pd_vdrop_at=0

_sd_pd_det=""
# 电压红线：过压为电芯不可逆损伤，仅做撤票收手并锁存到拔线，不写 CHG_DISABLE
SD_OVP_WARN_DEF=4575
SD_OVP_HARD=4610
SD_OVP_RELEASE=4200
SD_OVP_HOLD="$SD_RUN/ovp.hold"
_sd_ovp_n=0

# 单芯电压 mV（2S 整包按芯数折算）
sd_ovp_mv() {
    local v n=1
    sd_ps_attr_v voltage_now || return 1
    sd_uv_norm "$_sd_rv" || return 1
    v=$(( _sd_rv / 1000 ))
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    [ "$v" -ge 3000 ] || return 1
    if [ "$v" -ge 6000 ]; then
        n=1
        sd_cells_resolve "" "" >/dev/null 2>&1 && [ "$_sd_rv" -ge 2 ] && n=$_sd_rv
        v=$((v / n))
    fi
    _sd_rv=$v
    return 0
}

_sd_ovp_fire() {
    local mv="$1" kind="$2" warn="$3" why
    [ "$kind" = hard ] && why="硬线 ${SD_OVP_HARD}mV 单拍" || why="连两拍超 ${warn}mV"
    mkdir -p "$SD_RUN" 2>/dev/null
    printf '%s|%s|%s\n' "$(qc_up)" "$mv" "$kind" >"$SD_OVP_HOLD" 2>/dev/null
    _sd_ovp_n=0
    sd_uf_release "电压红线 ${mv}mV"
    sd_scr_release force
    sd_warn charge "电压红线：${mv}mV 触发（$why），已撤票并还原 FCC，锁存到拔线"
    return 0
}

sd_ovp_tick() {
    local on mv warn
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    on=${_st_ovp_guard:-1}
    if [ "$on" != 1 ]; then
        [ -f "$SD_OVP_HOLD" ] && rm -f "$SD_OVP_HOLD" 2>/dev/null
        _sd_ovp_n=0
        return 0
    fi
    _sd_clamp "${_st_ovp_mv:-$SD_OVP_WARN_DEF}" 4300 4650 "$SD_OVP_WARN_DEF"; warn=$_sd_rv

    if ! sd_usb_present; then
        if [ -f "$SD_OVP_HOLD" ]; then
            rm -f "$SD_OVP_HOLD" 2>/dev/null
            _sd_ovp_n=0
            sd_info charge "电压红线：已拔线，锁存解除"
        fi
        return 0
    fi
    [ -f "$SD_OVP_HOLD" ] && return 0

    sd_ovp_mv || return 0
    mv=$_sd_rv

    [ "$mv" -le "$SD_OVP_RELEASE" ] && { _sd_ovp_n=0; return 0; }

    if [ "$mv" -ge "$SD_OVP_HARD" ]; then
        _sd_ovp_fire "$mv" hard "$warn"
        return 0
    fi
    if [ "$mv" -ge "$warn" ]; then
        _sd_ovp_n=$((_sd_ovp_n + 1))
        [ "$_sd_ovp_n" -ge 2 ] && _sd_ovp_fire "$mv" soft "$warn"
        return 0
    fi
    _sd_ovp_n=0
    return 0
}

_sd_pwr_detail() {
    local fv="" fa="" fcc="" lease="-"
    [ -f "$SD_UF_LEASE" ] && lease=on
    if [ -n "${_sd_uf_d:-}" ] && [ -e "$_sd_uf_d/force_val" ]; then
        sd_read1 "$_sd_uf_d/force_val" && fv=$_sd_rv
        sd_read1 "$_sd_uf_d/force_active" && fa=$_sd_rv
    fi
    if [ -n "${_sd_sf:-}" ] && [ -e "$_sd_sf" ]; then
        sd_read1 "$_sd_sf" && fcc=$_sd_rv
    fi
    _sd_pd_det="vote=${fv:-?}/${fa:-?} fcc=${fcc:-?} lease=$lease"
}

sd_pwr_drop_watch() {
    local st="" vbat="" ibat="" vpack_mv=0 ibat_ma=0 pb=0 prev="${_sd_pd_prev:--1}"
    local vusb="" vusb_mv=0 band=0 pband="${_sd_pd_vband:-0}" pv="${_sd_pd_vprev:-0}"
    local now=0 bt="" cool="" imax="" ufs="" p="" cells=1 vp_d=0 vn_d=0

    [ "${_sd_lv:-0}" -ge 1 ] || return 0
    sd_batt_status_v && st=$_sd_rv
    case "$st" in
        *Charging*) _sd_pd_miss=0 ;;
        *)
            _sd_pd_miss=$(( ${_sd_pd_miss:-0} + 1 ))
            if [ "$_sd_pd_miss" -ge 2 ]; then
                _sd_pd_prev=-1; _sd_pd_low=0; _sd_pd_vband=0; _sd_pd_vprev=0
            fi
            return 0 ;;
    esac

    for p in "$SD_OPLUS_USB/voltage_now" "$SD_PS/usb/voltage_now"; do
        sd_read1 "$p" || continue
        sd_uv_norm "$_sd_rv" || continue
        case "$_sd_rv" in ''|*[!0-9]*) continue ;; esac
        [ "$_sd_rv" -gt 0 ] && { vusb=$_sd_rv; break; }
    done
    if [ -n "$vusb" ]; then
        vusb_mv=$((vusb / 1000))
        if [ "$vusb_mv" -ge 10000 ]; then band=3
        elif [ "$vusb_mv" -ge 7000 ]; then band=2
        elif [ "$vusb_mv" -ge 4000 ]; then band=1
        fi
    fi
    if [ "$band" -ge 1 ] && [ "$pband" -ge 2 ] && [ "$band" -lt "$pband" ]; then
        _sd_now; now=$_sd_rv
        if [ "${_sd_pd_vdrop_at:-0}" -eq 0 ] || [ "$now" -lt "${_sd_pd_vdrop_at:-0}" ] || [ $((now - _sd_pd_vdrop_at)) -ge 30 ]; then
            _sd_pd_vdrop_at=$now
            sd_read1 "$SD_OPLUS_CHG/cool_down" && cool=$_sd_rv
            sd_batt_temp_v && bt=$_sd_rv
            for p in "$SD_OPLUS_USB/current_max" "$SD_PS/usb/current_max"; do
                sd_read1 "$p" || continue
                sd_uv_norm "$_sd_rv" || continue
                case "$_sd_rv" in ''|*[!0-9]*) continue ;; esac
                [ "$_sd_rv" -gt 0 ] && { imax=$((_sd_rv / 1000)); break; }
            done
            vp_d=$(( (pv + 50000) / 100000 ))
            vn_d=$(( (vusb + 50000) / 100000 ))
            [ -f "$SD_UF_LEASE" ] && ufs=on || ufs=off
            _sd_pwr_detail
            sd_warn charge "输入降档 $((vp_d / 10)).$((vp_d % 10))V→$((vn_d / 10)).$((vn_d % 10))V imax=${imax:-?}mA batt=${bt:-?}℃ cool=${cool:-?} uf=$ufs $_sd_pd_det"
        fi
    fi
    if [ "$band" -ge 1 ]; then
        _sd_pd_vband=$band
        _sd_pd_vprev=$vusb
    fi

    sd_ps_attr_v voltage_now && vbat=$_sd_rv
    sd_chg_current_v && ibat=$_sd_rv
    [ -n "$vbat" ] && [ -n "$ibat" ] || return 0
    sd_uv_norm "$vbat" && vbat=$_sd_rv
    case "$vbat" in ''|*[!0-9]*) return 0 ;; esac
    case "${ibat#-}" in ''|*[!0-9]*) return 0 ;; esac
    [ "$ibat" -lt 0 ] && ibat=$((-ibat))
    ibat_ma=$((ibat / 1000))
    vpack_mv=$((vbat / 1000))
    sd_cells_resolve && cells=$_sd_rv
    sd_volt_pack "$vpack_mv" "$cells"
    vpack_mv=$_sd_rv
    case "$vpack_mv" in ''|*[!0-9]*) return 0 ;; esac
    pb=$(( (ibat_ma * vpack_mv) / 1000000 ))
    _sd_pd_prev=$pb

    if [ "$prev" -ge 12 ] && [ "$pb" -le $((prev / 2)) ]; then
        _sd_now; now=$_sd_rv
        if [ "${_sd_pd_drop_at:-0}" -eq 0 ] || [ "$now" -lt "${_sd_pd_drop_at:-0}" ] || [ $((now - _sd_pd_drop_at)) -ge 30 ]; then
            _sd_pd_drop_at=$now
            sd_read1 "$SD_OPLUS_CHG/cool_down" && cool=$_sd_rv
            sd_batt_temp_v && bt=$_sd_rv
            for p in "$SD_OPLUS_USB/current_max" "$SD_PS/usb/current_max"; do
                sd_read1 "$p" || continue
                sd_uv_norm "$_sd_rv" || continue
                case "$_sd_rv" in ''|*[!0-9]*) continue ;; esac
                [ "$_sd_rv" -gt 0 ] && { imax=$((_sd_rv / 1000)); break; }
            done
            if [ -n "$vusb" ]; then
                vn_d=$(( (vusb + 50000) / 100000 ))
                vusb="$((vn_d / 10)).$((vn_d % 10))V"
            else
                vusb="?V"
            fi
            [ -f "$SD_UF_LEASE" ] && ufs=on || ufs=off
            _sd_pwr_detail
            sd_warn charge "掉功率 ${prev}W→${pb}W vusb=$vusb imax=${imax:-?}mA batt=${bt:-?}℃ cool=${cool:-?} uf=$ufs $_sd_pd_det"
        fi
        _sd_pd_low=1
    elif [ "$pb" -ge 12 ] && [ "${_sd_pd_low:-0}" = 1 ]; then
        _sd_pd_low=0
        sd_info charge "功率恢复 ${pb}W"
    fi
    return 0
}

sd_tmo() {
    local sec="$1"; shift
    local cmd="$1"
    case "$(type "$cmd" 2>/dev/null)" in
        *function*) "$@" ;;
        *)
            if command -v timeout >/dev/null 2>&1; then
                timeout "$sec" "$@"
            elif [ -x /system/bin/timeout ]; then
                /system/bin/timeout "$sec" "$@"
            else
                "$@"
            fi ;;
    esac
}

SD_MCFR_KEY=match_content_frame_rate

sd_hz_supported() {
    local out=""
    if command -v cmd >/dev/null 2>&1; then
        out=$(sd_tmo 8 cmd display get-supported-modes 0 2>/dev/null \
              | sed -n 's/.*Refresh Rate: \([0-9][0-9.]*\) Hz.*/\1/p')
    fi
    [ -n "$out" ] || out=$(sd_tmo 8 dumpsys display 2>/dev/null \
        | grep -oE 'fps=[0-9]+(\.[0-9]+)?' | cut -d= -f2)
    printf '%s\n' "$out" | awk 'NF { printf "%d\n", $1 + 0.5 }' | sort -n | uniq
}

_sd_hz_list() {
    local f="$SD_RUN/hz.list" v="" now stamp=0
    if [ -s "$f" ]; then
        IFS= read -r v <"$f" 2>/dev/null || :
        v=${v%"$SD_CR"}
        printf '%s' "$v"
        return 0
    fi
    _sd_uptime; now=$_sd_rv
    if [ -f "$f.retry" ]; then
        read -r stamp <"$f.retry" 2>/dev/null || :
        stamp=${stamp%"$SD_CR"}
        case "$stamp" in ''|*[!0-9]*) stamp=0 ;; esac
        if [ "$now" -gt 0 ] && [ "$now" -ge "$stamp" ] && [ $((now - stamp)) -lt 30 ]; then
            return 0
        fi
    fi
    v=$(sd_hz_supported 2>/dev/null | tr '\n' ' ')
    v=${v% }
    [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
    if [ -n "$v" ]; then
        printf '%s' "$v" >"$f" 2>/dev/null
        rm -f "$f.retry" 2>/dev/null
    else
        printf '%s\n' "$now" >"$f.retry" 2>/dev/null
    fi
    printf '%s' "$v"
}

sd_hz_now() {
    local v=""
    if command -v cmd >/dev/null 2>&1; then
        v=$(sd_tmo 8 cmd display get-active-mode 0 2>/dev/null \
            | sed -n 's/.*Refresh Rate: \([0-9][0-9.]*\) Hz.*/\1/p')
    fi
    # 支持模式列表中的第一个 fps 不是正在显示的模式，必须先裁掉 supportedModes 之后只匹配当前活跃刷新率。
    if [ -z "$v" ]; then
        v=$(sd_tmo 8 dumpsys display 2>/dev/null | awk '
          /mDisplayInfo=DisplayInfo/ && /displayId[= ]+0[, ]/ {
            sub(/supportedModes.*/, "")
            if (match($0, /refreshRate[= ]+[0-9.]+/)) {
              v=substr($0,RSTART,RLENGTH);sub(/^[^0-9]+/,"",v);print v;exit
            }
          }')
    fi
    case "$v" in ''|*[!0-9.]*) return 1 ;; esac
    awk -v v="$v" 'BEGIN { printf "%d", v + 0.5 }'
}

sd_hz_want() {
    local v
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    v=${_st_hz:-off}
    case "$v" in ''|off|*[!0-9]*) return 1 ;; esac
    printf '%s' "$v"
}

sd_hz_hard() { [ "$_sd_st_loaded" = 1 ] || sd_state_load; [ "${_st_hz_hard:-0}" = "1" ]; }

_hz_peak=""
_hz_min=""
sd_hz_readpair() {
    local v out nl='
'
    _hz_peak=""
    _hz_min=""
    command -v settings >/dev/null 2>&1 || return 1
    out=$(sd_tmo 8 settings list system 2>/dev/null) || out=""
    if [ -n "$out" ]; then
        out="$nl$out$nl"
        case "$out" in *"${nl}peak_refresh_rate="*) v=${out#*"${nl}peak_refresh_rate="}; _hz_peak=${v%%"$nl"*} ;; esac
        case "$out" in *"${nl}min_refresh_rate="*)  v=${out#*"${nl}min_refresh_rate="};  _hz_min=${v%%"$nl"*}  ;; esac
    else
        _hz_peak=$(sd_tmo 8 settings get system peak_refresh_rate 2>/dev/null) || return 1
        _hz_min=$(sd_tmo 8 settings get system min_refresh_rate 2>/dev/null) || return 1
    fi
    _hz_peak=${_hz_peak%"$SD_CR"}; _hz_min=${_hz_min%"$SD_CR"}
    return 0
}

_sd_hz_matches() {
    local val whole frac
    for val in "$_hz_peak" "$_hz_min"; do
        case "$val" in ''|*[!0-9.]*|*.*.*|.*) return 1 ;; esac
        whole=${val%%.*}
        case "$val" in *.*) frac=${val#*.}; case "$frac" in [5-9]*) whole=$((whole + 1)) ;; esac ;; esac
        [ "$whole" = "$1" ] || return 1
    done
}

sd_hz_write() {
    sd_tmo 8 settings put system peak_refresh_rate "$1" 2>/dev/null || return 1
    sd_tmo 8 settings put system min_refresh_rate "$1" 2>/dev/null
}


sd_hz_lowpower() {
    local v
    v=$(sd_tmo 8 settings get global low_power 2>/dev/null) || { echo 1; return; }
    case "${v%"$SD_CR"}" in 0|null) echo 0 ;; *) echo 1 ;; esac
}

sd_hz_mcfr_on() {
    if [ -z "$(sd_state_get hz_prev_mcfr "")" ]; then
        local pv
        pv=$(sd_tmo 8 settings get secure "$SD_MCFR_KEY" 2>/dev/null | tr -d '\r')
        case "$pv" in ''|null) pv=none ;; esac
        sd_state_set hz_prev_mcfr "$pv"
    fi
    sd_tmo 8 settings put secure "$SD_MCFR_KEY" 1 2>/dev/null
    command -v cmd >/dev/null 2>&1 && \
        sd_tmo 8 cmd display set-match-content-frame-rate-policy 1 >/dev/null 2>&1
    return 0
}


sd_hz_mcfr_off() {
    local prev
    prev=$(sd_state_get hz_prev_mcfr "")
    case "$prev" in
        none|'')
                  sd_tmo 8 settings delete secure "$SD_MCFR_KEY" 2>/dev/null
                  command -v cmd >/dev/null 2>&1 && \
                      sd_tmo 8 cmd display set-match-content-frame-rate-policy 2 >/dev/null 2>&1 ;;
        1|2|3)    sd_tmo 8 settings put secure "$SD_MCFR_KEY" "$prev" 2>/dev/null
                  command -v cmd >/dev/null 2>&1 && \
                      sd_tmo 8 cmd display set-match-content-frame-rate-policy "$prev" >/dev/null 2>&1 ;;
        *)        sd_tmo 8 settings put secure "$SD_MCFR_KEY" 2 2>/dev/null
                  command -v cmd >/dev/null 2>&1 && \
                      sd_tmo 8 cmd display set-match-content-frame-rate-policy 2 >/dev/null 2>&1 ;;
    esac
    sd_state_set hz_prev_mcfr ""
    return 0
}


sd_hz_mcfr_relax() {
    [ -n "$(sd_state_get hz_prev_mcfr "")" ] && sd_hz_mcfr_off
    return 0
}


sd_hz_restore() {
    local p m
    p=$(sd_state_get hz_prev_peak "")
    m=$(sd_state_get hz_prev_min "")
    case "$p" in
        ''|null|*[!0-9.]*) sd_tmo 8 settings delete system peak_refresh_rate 2>/dev/null ;;
        *) sd_tmo 8 settings put system peak_refresh_rate "$p" 2>/dev/null ;;
    esac
    case "$m" in
        ''|null|*[!0-9.]*) sd_tmo 8 settings delete system min_refresh_rate 2>/dev/null ;;
        *) sd_tmo 8 settings put system min_refresh_rate "$m" 2>/dev/null ;;
    esac
    sd_hz_mcfr_relax
    sd_state_set hz off
    sd_state_set hz_hard 0
    sd_state_set hz_prev_peak ""
    sd_state_set hz_prev_min ""
    return 0
}


sd_hz_set() {
    local v="$1" force="${2:-}" sup now cur prev_p prev_m prev_hard
    if [ "$v" = "off" ]; then
        sd_hz_restore
        now=$(sd_hz_now 2>/dev/null)
        sd_info cmd "刷新率 → 系统默认${now:+（当前 ${now}Hz）}"
        echo "刷新率 -> 系统默认${now:+（当前显示 ${now}Hz）}"
        return 0
    fi
    case "$v" in ''|*[!0-9]*) echo "刷新率需为 60~185 的整数或 off"; return 1 ;; esac
    [ "$v" -ge 60 ] && [ "$v" -le 185 ] || { echo "刷新率需为 60~185 的整数或 off"; return 1; }
    command -v settings >/dev/null 2>&1 || { echo "没有 settings 命令，当前环境无法改刷新率"; return 1; }

    sup=$(sd_hz_supported)
    if [ -n "$sup" ] && ! printf '%s\n' "$sup" | grep -qx "$v"; then
        echo "本机未报告 ${v}Hz 模式（支持: $(printf '%s' "$sup" | tr '\n' ' ')Hz）"
        return 1
    fi

    if [ "$(sd_state_get hz off)" = "off" ]; then
        sd_state_set hz_prev_peak "$(sd_tmo 8 settings get system peak_refresh_rate 2>/dev/null | tr -d '\r')"
        sd_state_set hz_prev_min  "$(sd_tmo 8 settings get system min_refresh_rate 2>/dev/null | tr -d '\r')"
        sd_state_set hz_prev_mcfr ""
    fi

    prev_hard=$(sd_state_get hz_hard 0)
    case "$force" in soft) sd_state_set hz_hard 0 ;; hard) sd_state_set hz_hard 1 ;; esac

    sd_hz_write "$v"
    if sd_hz_hard; then
        sd_hz_mcfr_on
    else
        sd_hz_mcfr_relax
    fi

    if ! sd_hz_readpair || ! _sd_hz_matches "$v"; then
        prev_p=$(sd_state_get hz_prev_peak "")
        prev_m=$(sd_state_get hz_prev_min "")
        case "$prev_p" in
            ''|null|*[!0-9.]*) sd_tmo 8 settings delete system peak_refresh_rate 2>/dev/null ;;
            *) sd_tmo 8 settings put system peak_refresh_rate "$prev_p" 2>/dev/null ;;
        esac
        case "$prev_m" in
            ''|null|*[!0-9.]*) sd_tmo 8 settings delete system min_refresh_rate 2>/dev/null ;;
            *) sd_tmo 8 settings put system min_refresh_rate "$prev_m" 2>/dev/null ;;
        esac
        sd_hz_mcfr_relax
        sd_state_set hz_hard "$prev_hard"
        echo "写入失败：系统拒绝修改刷新率（厂商可能锁定了显示策略）"
        return 1
    fi

    sd_state_set hz "$v" || { echo "未能保存刷新率设置"; return 1; }
    now=$(sd_hz_now 2>/dev/null)
    sd_info cmd "刷新率 → ${v}Hz$(sd_hz_hard && echo '（强制）')"
    echo "刷新率 -> ${v}Hz${now:+（当前显示 ${now}Hz）}$(sd_hz_hard && echo ' 强制模式')"
}

_hz_bad=0
_hz_reason=""
_hz_retry=0
_hz_target=""
_hz_before=""
sd_hz_guard() {
    local v now policy
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    if ! sd_hz_hard; then _hz_target=""; _hz_bad=0; _hz_retry=0; return 0; fi
    v=${_st_hz:-off}
    case "$v" in ''|off|*[!0-9]*) _hz_target=""; return 0 ;; esac
    [ "$v" -ge 60 ] && [ "$v" -le 185 ] || return 0
    if [ "$_hz_target" != "$v" ]; then _hz_target=$v; _hz_bad=0; _hz_retry=0; fi
    _sd_uptime; now=$_sd_rv
    if [ "$now" -lt "$_hz_retry" ]; then _hz_reason=cooldown; return 2; fi
    if ! sd_hz_readpair; then _hz_reason=read_error; return 2; fi
    if _sd_hz_matches "$v"; then
        if [ "${1:-}" = fast ]; then return 0; fi
        policy=$(sd_tmo 8 settings get secure "$SD_MCFR_KEY" 2>/dev/null) || policy=""
        case "${policy%"$SD_CR"}" in 1|'') _hz_bad=0; _hz_reason=""; return 0 ;; esac
    fi
    if [ "$(sd_hz_lowpower)" = 1 ]; then _hz_reason=low_power; return 3; fi
    _hz_before="${_hz_peak:-null}/${_hz_min:-null}"
    if ! _sd_hz_matches "$v"; then sd_hz_write "$v"; fi
    sd_hz_mcfr_on
    if sd_hz_readpair && _sd_hz_matches "$v"; then
        policy=$(sd_tmo 8 settings get secure "$SD_MCFR_KEY" 2>/dev/null) || policy=""
        if [ "${policy%"$SD_CR"}" = 1 ] || [ -z "${policy%"$SD_CR"}" ]; then
            _hz_bad=0; _hz_reason=""
            return 1
        fi
    fi
    _hz_bad=$((_hz_bad + 1)); _hz_reason=blocked
    if [ "$_hz_bad" -ge 3 ]; then _hz_retry=$((now + 60)); _hz_bad=0; fi
    return 2
}

sd_hz_state_text() {
    local v
    v=$(sd_hz_want) || { echo off; return 0; }
    sd_hz_readpair || { echo unknown; return 0; }
    [ "$(sd_hz_lowpower)" = 1 ] && { echo low_power; return 0; }
    _sd_hz_matches "$v" || { echo drift; return 0; }
    echo ok
}

sd_hz_boot() {
    local v
    v=$(sd_hz_want) || return 0
    [ "$(sd_hz_lowpower)" = 0 ] || return 0
    sd_hz_readpair || return 1
    if ! _sd_hz_matches "$v"; then
        sd_hz_write "$v"
        if ! sd_hz_readpair || ! _sd_hz_matches "$v"; then
            sd_warn boot "刷新率校验失败：目标 $v，最高/最低 ${_hz_peak:-?}/${_hz_min:-?}"
            return 1
        fi
        sd_info boot "刷新率上下限已恢复 ${v}Hz"
    fi
    if sd_hz_hard; then sd_hz_mcfr_on; fi
    return 0
}

sd_bcc_parse() {
    local raw oifs
    _sd_cell_ok=0
    _sd_cell_v0=0
    _sd_cell_v1=0
    _sd_cell_ma=""
    _sd_cell_raw=""
    raw=""
    sd_read1 "$SD_OPLUS_CHG/bcc_parms" && raw=$_sd_rv
    _sd_cell_raw=$raw
    [ -n "$raw" ] || return 0
    oifs=$IFS
    IFS=,
    set -f
    set -- $raw
    set +f
    IFS=$oifs
    [ "$#" -eq 19 ] || return 0
    _sd_cell_v0=$7
    _sd_cell_ma=$9
    _sd_cell_v1=${12}
    case "$_sd_cell_v0" in ''|*[!0-9]*) _sd_cell_v0=0 ;; esac
    case "$_sd_cell_v1" in ''|*[!0-9]*) _sd_cell_v1=0 ;; esac
    case "$_sd_cell_ma" in ''|*[!0-9-]*) _sd_cell_ma="" ;; esac
    [ "$_sd_cell_v0" -gt 0 ] && [ -n "$_sd_cell_ma" ] && _sd_cell_ok=1
    return 0
}


sd_cells_count_v() {
    local v0="$1" v1="$2" d sum
    _sd_rv=1
    [ "$v0" -ge 2500 ] && [ "$v0" -le 5000 ] || return 0
    [ "$v1" -ge 2500 ] && [ "$v1" -le 5000 ] || return 0
    d=$((v0 - v1)); [ "$d" -lt 0 ] && d=$((-d))
    [ "$d" -le 500 ] || return 0
    sum=$((v0 + v1))
    [ "$sum" -ge 7000 ] && [ "$sum" -le 9600 ] || return 0
    _sd_rv=2
    return 0
}


sd_cells_resolve() {
    local v0="${1:-}" v1="${2:-}" raw rest n mode pv=""
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    _sd_cell_src=default
    _sd_rv=1
    mode=${_st_cells_mode:-auto}
    case "$mode" in
        1) _sd_rv=1; _sd_cell_src=manual; return 0 ;;
        2) _sd_rv=2; _sd_cell_src=manual; return 0 ;;
    esac
    raw=""
    sd_read1 "$SD_OPLUS_CHG/aging_ffc_data" && raw=$_sd_rv
    if [ -n "$raw" ]; then
        rest=${raw#*,}
        n=${rest%%,*}
        case "$n" in
            1) _sd_rv=1; _sd_cell_src=aging; return 0 ;;
            2) _sd_rv=2; _sd_cell_src=aging; return 0 ;;
        esac
    fi
    if [ -n "$v0" ]; then
        sd_cells_count_v "$v0" "$v1"
        _sd_cell_src=bcc
        return 0
    fi
    pv=""
    if [ "$#" -ge 3 ]; then pv=$3; else sd_ps_attr_v voltage_now && pv=$_sd_rv; fi
    case "$pv" in ''|*[!0-9]*) pv="" ;; esac
    if [ -n "$pv" ]; then
        [ "$pv" -ge 100000 ] && pv=$((pv / 1000))
        if [ "$pv" -ge 6000 ] && [ "$pv" -le 9600 ]; then
            _sd_rv=2; _sd_cell_src=volt; return 0
        fi
    fi
    _sd_rv=1
    return 0
}


sd_volt_pack() {
    local mv="${1:-}" n="${2:-2}" b=""
    _sd_vsrc=""
    case "$mv" in ''|*[!0-9]*) _sd_rv=""; return 0 ;; esac
    [ "$n" = 2 ] || { _sd_rv=$mv; _sd_vsrc=raw; return 0; }
    [ "$mv" -ge 6000 ] && { _sd_rv=$mv; _sd_vsrc=raw; return 0; }
    [ "$mv" -ge 2500 ] || { _sd_rv=$mv; _sd_vsrc=raw; return 0; }

    local p
    for p in "$SD_PS/bms/voltage_now" "$SD_PS/mtk-gauge/voltage_now"; do
        sd_read1 "$p" || continue
        b=$_sd_rv
        case "$b" in ''|*[!0-9]*) continue ;; esac
        [ "$b" -ge 100000 ] && b=$((b / 1000))
        if [ "$b" -ge 6000 ] && [ "$b" -le 9600 ]; then
            _sd_rv=$b; _sd_vsrc=bms; return 0
        fi
    done
    _sd_rv=$((mv * n)); _sd_vsrc=scale
    return 0
}


# 电池电流的 5 点中值。
# 欧加机器的 bcc 电流是瞬时值，充电时会在两档之间来回脉动：4.4V 电芯内阻约 60mΩ，
# 电流 ±600mA 恰好对应 ±40mV 的 vbat 摆动，读数看着像"乱跳"，其实是真实脉动。
# 面板要的是平均功率，取最近 5 次的中值既能压住脉动，又不会掩盖真实降档（2 个采样就跟上）。
# 充电/放电切换时旧样本全部作废，避免插拔瞬间的中值被两组数据掺在一起。
sd_power_median() {
    local raw="$1" code="$2" now t c v tmp a='' b='' d='' e='' sorted='' out n=0 i inserted
    _sd_rv=""
    case "${raw#-}" in ''|*[!0-9]*) return 1 ;; esac
    _sd_now; now=$_sd_rv
    if [ -f "$SD_PWR_HIST" ]; then
        while read -r t c v; do
            [ "$c" = "$code" ] || continue
            case "$t" in ''|*[!0-9]*) continue ;; esac
            case "${v#-}" in ''|*[!0-9]*) continue ;; esac
            # 时间戳必须落在最近 60 秒内。开机后 RTC 才校准的机器时钟会往回跳，
            # 只做 now-t<=60 会把"未来"的旧样本一直留在窗口里。
            [ "$t" -le "$now" ] && [ "$t" -ge $((now - 60)) ] || continue
            a=$b; b=$d; d=$e; e="$t $code $v"
        done <"$SD_PWR_HIST"
    fi
    [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
    tmp="$SD_RUN/power.tmp.$$"
    if ! {
        for i in "$a" "$b" "$d" "$e" "$now $code $raw"; do
            [ -n "$i" ] || continue
            printf '%s\n' "$i" || exit 1
        done
    } >"$tmp" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null
        return 1
    fi
    mv -f "$tmp" "$SD_PWR_HIST" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    for i in "$a" "$b" "$d" "$e" "$now $code $raw"; do
        [ -n "$i" ] || continue
        v=${i##* }; out=''; inserted=0
        for t in $sorted; do
            if [ "$inserted" = 0 ] && [ "$v" -lt "$t" ]; then out="$out $v"; inserted=1; fi
            out="$out $t"
        done
        [ "$inserted" = 1 ] || out="$out $v"
        sorted=$out; n=$((n + 1))
    done
    set -- $sorted
    case "$n" in
        5)   _sd_rv=$3 ;;
        3|4) _sd_rv=$2 ;;
        *)   _sd_rv=$raw ;;
    esac
    return 0
}


sd_power_json() {
    local c="" mv="" w="" st cap t ma="" src=ps cells=1 babs scale
    local v0 v1 bv pv vv ma_raw="" w_raw="" pw_code=0 c1="" c2=""
    [ "$_sd_st_loaded" = 1 ] || sd_state_load

    st=""
    sd_ps_attr_v status && st=$_sd_rv
    cap=""
    sd_ps_attr_v capacity && cap=$_sd_rv
    t=""
    sd_batt_temp_v && t=$_sd_rv

    sd_bcc_parse
    if [ "$_sd_cell_ok" = 1 ]; then
        case "$_sd_cell_v0" in ''|*[!0-9]*) ;; *)
            [ "$_sd_cell_v0" -ge 2500 ] && [ "$_sd_cell_v0" -le 5000 ] && c1=$_sd_cell_v0 ;; esac
        case "$_sd_cell_v1" in ''|*[!0-9]*) ;; *)
            [ "$_sd_cell_v1" -ge 2500 ] && [ "$_sd_cell_v1" -le 5000 ] && c2=$_sd_cell_v1 ;; esac
    fi
    src=ps
    # BCC 第 9 段可能是噪声（-1~-5mA），与日志同一口径：≥50mA 才认。
    if [ "$_sd_cell_ok" = 1 ] && [ -n "$_sd_cell_ma" ]; then
        babs=$_sd_cell_ma; [ "$babs" -lt 0 ] && babs=$((-babs))
        [ "$babs" -ge 50 ] && src=bcc
    fi
    if [ "$src" = bcc ]; then
        v0=$_sd_cell_v0
        v1=$_sd_cell_v1
        c=$_sd_cell_ma
        sd_cells_resolve "$v0" "$v1"
        cells=$_sd_rv
        if [ "$cells" = 2 ]; then
            if [ "$v1" -ge 2500 ] && [ "$v1" -le 5000 ]; then
                mv=$((v0 + v1))
            else
                mv=$((v0 * 2))
            fi
        else
            mv=$v0
        fi
    else
        c=""
        vv=""
        sd_ps_attr_v voltage_now && vv=$_sd_rv
        case "$vv" in ''|*[!0-9]*) vv="" ;; esac
        if [ -n "$vv" ]; then
            [ "$vv" -ge 100000 ] && vv=$((vv / 1000))
            mv=$vv
        fi
    fi

    if [ "$src" = ps ]; then
        sd_cells_resolve "" "" "$mv"
        cells=$_sd_rv
        if [ -n "$mv" ]; then
            sd_volt_pack "$mv" "$cells"
            mv=$_sd_rv
        else
            for pv in "$SD_PS/bms/voltage_now" "$SD_PS/mtk-gauge/voltage_now"; do
                sd_read1 "$pv" || continue
                bv=$_sd_rv
                case "$bv" in ''|*[!0-9]*) continue ;; esac
                [ "$bv" -ge 100000 ] && bv=$((bv / 1000))
                [ "$bv" -ge 3000 ] && [ "$bv" -le 9600 ] && { mv=$bv; break; }
            done
        fi
    fi

    if [ "$src" = ps ] && sd_chg_current_v sampled; then
        c=$((_sd_rv / 1000))
    fi

    if [ -n "$c" ]; then
        case "$st" in
            Not\ charging|*Discharging*) [ "$c" -gt 0 ] && c=$((-c)) ;;
            *Charging*|Full)             [ "$c" -lt 0 ] && c=$((-c)) ;;
        esac
        _sd_clamp "${_st_power_scale:-100}" 50 200 100; scale=$_sd_rv
        [ "$scale" -ne 100 ] && c=$((c * scale / 100))
        ma=$c
        ma_raw=$c
        # 充电记 1、其余记 0：插拔那一刻两组样本不能混着算中值
        case "$st" in *Charging*|Full) pw_code=1 ;; *) pw_code=0 ;; esac
        sd_power_median "$ma" "$pw_code" && ma=$_sd_rv
    fi

    w=""
    w_raw=""
    if [ -n "$ma" ] && [ -n "$mv" ]; then
        local aa=${ma#-} cc=${ma_raw#-} ab="" cb=""
        if [ "$aa" -le 40000 ] && [ "$cc" -le 40000 ] && [ "$mv" -le 20000 ]; then
            ab=$((aa * mv)); cb=$((cc * mv))
        fi
        if [ -n "$ab" ] && [ $((ab % 10000)) -ne 5000 ] && [ $((cb % 10000)) -ne 5000 ]; then
            ab=$(((ab + 5000) / 10000)); cb=$(((cb + 5000) / 10000))
            w="$((ab / 100)).$((ab / 10 % 10))$((ab % 10))"
            w_raw="$((cb / 100)).$((cb / 10 % 10))$((cb % 10))"
        else
            w=$(awk -v a="$ma" -v b="$mv" -v c="$ma_raw" 'BEGIN {printf "%.2f:%.2f",(a<0?-a:a)*b/1000000,(c<0?-c:c)*b/1000000}')
            w_raw=${w#*:}; w=${w%:*}
        fi
    fi

    case "$t" in ''|*[!0-9]*) t="" ;; esac
    [ -n "$t" ] && { [ "$t" -ge 1 ] && [ "$t" -le 120 ] || t=""; }

    case "$cap" in ''|*[!0-9]*) cap="" ;; esac
    case "$st" in *\"*|*\\*) st="" ;; esac

    local cached_plat="" stamp=0 up
    _sd_uptime; up=$_sd_rv
    if [ -z "$_sd_plat" ] && [ -f "$SD_RUN/power.plat" ]; then
        read -r cached_plat stamp <"$SD_RUN/power.plat" 2>/dev/null || :
        cached_plat=${cached_plat%"$SD_CR"}
        stamp=${stamp%"$SD_CR"}
        case "$stamp" in ''|*[!0-9]*) stamp=0 ;; esac
        case "$cached_plat" in
            mtk|qcom) _sd_plat=$cached_plat ;;
            other)
                if [ "$up" -gt 0 ] && [ "$up" -ge "$stamp" ] && [ $((up - stamp)) -lt 60 ]; then
                    _sd_plat=other
                fi ;;
        esac
    fi
    if [ -z "$_sd_plat" ]; then
        sd_plat_resolve
        [ -d "$SD_RUN" ] || mkdir -p "$SD_RUN" 2>/dev/null
        printf '%s %s\n' "$_sd_plat" "$up" >"$SD_RUN/power.plat" 2>/dev/null
    fi

    local vusb="" _p_cool=-1 _p_why="" _vp=""
    case "$st" in
        *Charging*|Full)
            for _vp in "$SD_OPLUS_USB/voltage_now" "$SD_PS/usb/voltage_now"; do
                [ -e "$_vp" ] || continue
                sd_read1 "$_vp" || continue
                sd_uv_norm "$_sd_rv" || continue
                case "$_sd_rv" in ''|*[!0-9]*) continue ;; esac
                if [ "$_sd_rv" -ge 3500000 ]; then
                    vusb=$((_sd_rv / 1000))
                    break
                fi
            done ;;
    esac

    if sd_cool_node && sd_read1 "$SD_COOL_NODE"; then
        case "$_sd_rv" in ''|*[!0-9]*) _p_cool=-1 ;; *) _p_cool=$_sd_rv ;; esac
    fi

    sd_proto_forget
    sd_proto_resolve
    _p_why=${_sd_proto_why:-}
    case "$_p_why" in *\"*|*\\*|*"$SD_CR"*|*"
"*) _p_why=$(printf '%s' "$_p_why" | tr -d '"\\\r\n') ;; esac

    printf '{"ma":%s,"mv":%s,"w":%s,"wr":%s,"status":"%s","cap":%s,"temp":%s,"cells":%s,"cells_src":"%s","src":"%s","plat":"%s","vusb":%s,"proto":"%s","proto_why":"%s","cool":%s,"v1":%s,"v2":%s}\n' \
        "${ma:-null}" "${mv:-null}" "${w:-null}" "${w_raw:-null}" "${st:-Unknown}" "${cap:-null}" "${t:-null}" \
        "$cells" "${_sd_cell_src:-default}" "$src" "$_sd_plat" \
        "${vusb:-null}" "${_sd_proto:-unknown}" "$_p_why" "$_p_cool" "${c1:-null}" "${c2:-null}"
}

SD_DESC_LAST="$SD_RUN/desc.last"

sd_desc_text() {
    local mode t hz n
    [ "$_sd_st_loaded" = 1 ] || sd_state_load
    mode=${_st_temp_mode:-off}
    [ "$mode" = dyn ] && mode=static
    _sd_clamp "${_st_shell_temp:-30}" 20 33 30

    case "$mode" in
        static|charge) t="温度伪装 $_sd_rv℃" ;;
        *)             t="温度伪装关闭" ;;
    esac
    [ "$mode" = charge ] && t="$t（仅充电）"

    hz=${_st_hz:-off}
    case "$hz" in
        # 没开高刷就什么都不写：描述是给面板/管理器看的摘要，
        # 只有「开了」才值得占一段位置
        off|'') ;;
        *)      if [ "${_st_hz_hard:-0}" = "1" ]; then
                    t="$t · 高刷 ${hz}Hz 锁定"
                else
                    t="$t · 高刷 ${hz}Hz"
                fi ;;
    esac

    n=0
    if { sd_nm_active || sd_mm_active; } && [ -s "$SD_NM_LIST" ]; then
        n=$(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ')
    elif [ -s "$SD_MOUNTS" ]; then
        n=$(awk '!s[$0]++{n++} END{print n+0}' "$SD_MOUNTS" 2>/dev/null)
    fi
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    if [ "$n" -gt 0 ]; then
        t="$t · 配置 $n 项"
    elif [ "${_st_overrides_off:-0}" = 1 ]; then
        t="$t · 配置关闭"
    elif [ -f "$SD_BUILT" ]; then
        t="$t · 无对应配置"
    else
        t="$t · 配置待生成"
    fi

    # 状态段放在最前面：管理器模块页第一眼看到的就是跑没跑。
    # 管理器把 description 当纯文本渲染（KernelSU 的 ModuleMaterial 直接 Text()），
    # 所以颜色只能靠 emoji 自带的那一层，字体设不了色。
    sd_module_state
    case "$_sd_ms" in
        ok)     t="✅ 运行中 · $t" ;;
        reboot) t="❌ 请重启 · 重启后开始工作" ;;
        *)      t="❌ 未运行 · 把 /data/adb/quickcharge/ 的日志发给作者" ;;
    esac

    printf '%s' "$t"
}

# module.prop 被编辑器按 UTF-16 存过时，每个字符后面跟一个 NUL，整份文件在
# grep 眼里就是二进制，输出 "Binary file ... matches" 而不是内容——面板版本号
# 于是显示成 "vBinary file /data/adb/modules/quickcharge/module.prop matches"。
sd_prop_has_nul() {
    local f="$1"
    [ -s "$f" ] || return 1
    command -v od >/dev/null 2>&1 || return 1
    # 用 od 逐字节检测真正的 0x00：Android Toybox tr 不支持 3 位八进制 '\000'，
    # 会把后面两个 '0' 当字面字符删掉，误把正常 ASCII 数字 '0' 判成 NUL。
    od -tx1 "$f" 2>/dev/null | awk '{
        for (i = 2; i <= NF; i++) if ($i == "00") { f = 1; exit }
    } END { exit (f ? 0 : 1) }'
}

# 有 NUL 就转回 UTF-8。BOM 有无、大小端都可能，逐个试；iconv 缺失或全失败时
# 退化成删 NUL（用 '\0' 而非 '\000'）。仅当产出含 id=/^name=/^version= 时才替换，原件留一份 .utf16.bak。
sd_prop_fix() {
    local f="${1:-$MODDIR/module.prop}" t="" enc="" ok=0 dir=""
    sd_prop_has_nul "$f" || return 0
    dir=${f%/*}
    if [ -n "$dir" ] && [ -d "$dir" ] && [ -w "$dir" ]; then
        t="${f}.tmp.$$"
    else
        mkdir -p "$SD_DATA" 2>/dev/null
        t="$SD_DATA/.prop.$$.tmp"
    fi
    if command -v iconv >/dev/null 2>&1; then
        for enc in UTF-16 UTF-16LE UTF-16BE; do
            iconv -f "$enc" -t UTF-8 "$f" >"$t" 2>/dev/null || continue
            [ -s "$t" ] || continue
            sd_prop_has_nul "$t" && continue
            # U+FFFD 说明编码猜错了，中文会变问号，宁可换下一种
            grep -q "$(printf '\357\277\275')" "$t" 2>/dev/null && continue
            grep -q 'id=' "$t" 2>/dev/null && grep -q '^name=' "$t" 2>/dev/null && grep -q '^version=' "$t" 2>/dev/null || continue
            ok=1; break
        done
    fi
    if [ "$ok" != 1 ]; then
        enc=""
        tr -d '\0' <"$f" >"$t" 2>/dev/null
        if [ -s "$t" ] && ! sd_prop_has_nul "$t" \
            && grep -q 'id=' "$t" 2>/dev/null && grep -q '^name=' "$t" 2>/dev/null && grep -q '^version=' "$t" 2>/dev/null; then
            ok=1
        fi
    fi
    if [ "$ok" = 1 ]; then
        chmod 644 "$t" 2>/dev/null
        cp -f "$f" "$f.utf16.bak" 2>/dev/null
        mv -f "$t" "$f" 2>/dev/null
        _sd_emit W prop "module.prop 不是 UTF-8（${enc:-删 NUL}），已转回，原件存为 module.prop.utf16.bak"
    fi
    rm -f "$t" 2>/dev/null
    return 0
}


# 统一走 -a：即使修复失败也不让 "Binary file ... matches" 混进版本号
sd_prop_get() {
    local k="$1" f="${2:-$MODDIR/module.prop}"
    [ -f "$f" ] || return 1
    sd_prop_fix "$f"
    grep -a "^$k=" "$f" 2>/dev/null | head -1 | cut -d= -f2-
}

# 通道判定：两个包共用同一份脚本，靠 module.prop 的 channel 决定谁来跑。
# 3.1.2~3.1.3 的 shell 包误带了 bin/qcmon，service.sh 见到就 exec，
# 结果 shell 版实际跑的是 C 守护，shell 侧的修复对这批用户完全没生效。
# 现在只认显式 channel=c，残留的二进制一律不碰。
sd_channel() {
    local c=""
    [ -n "${SD_CHANNEL:-}" ] || SD_CHANNEL=$(sd_prop_get channel)
    c=$SD_CHANNEL
    case "$c" in c|C) printf 'c' ;; *) printf 'shell' ;; esac
}

sd_use_c() {
    [ "$(sd_channel)" = c ] || return 1
    [ -x "$MODDIR/bin/qcmon" ] || return 1
    "$MODDIR/bin/qcmon" -v >/dev/null 2>&1
}

sd_sync_desc() {
    [ -n "${MODDIR:-}" ] && [ -f "$MODDIR/module.prop" ] || return 0
    sd_prop_fix
    local d cur="" line tmp
    d=$(sd_desc_text)

    while IFS= read -r line; do
        case "$line" in
            description=*) cur=${line#description=}; break ;;
        esac
    done <"$MODDIR/module.prop" 2>/dev/null

    if [ "$cur" = "$d" ]; then
        printf '%s' "$d" >"$SD_DESC_LAST" 2>/dev/null
        return 0
    fi

    tmp="$MODDIR/.module.prop.tmp.$$"
    [ -w "$MODDIR" ] || { mkdir -p "$SD_DATA" 2>/dev/null; tmp="$SD_DATA/.module.prop.tmp.$$"; }
    awk -v d="$d" '
        /^description=/ { print "description=" d; seen = 1; next }
        { print }
        END { if (!seen) print "description=" d }
    ' "$MODDIR/module.prop" >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
    [ -s "$tmp" ] && grep -q '^id=' "$tmp" 2>/dev/null && grep -q '^name=' "$tmp" 2>/dev/null \
        || { rm -f "$tmp"; return 0; }
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$MODDIR/module.prop" 2>/dev/null || { rm -f "$tmp"; return 0; }

    printf '%s' "$d" >"$SD_DESC_LAST" 2>/dev/null
}

_sd_diag_temp() {
    local z="$1"
    sd_read1 "$z/temp" || return 1
    sd_temp_norm "$_sd_rv" || return 1
    printf '%s' "$_sd_rv"
}

_sd_diag_zone_line() {
    local cls="$1" e z t v r out=""
    for e in $_sd_zones; do
        z=${e%%:*}; t=${e#*:}
        sd_zone_class "$t"
        [ "$_sd_zc" = "$cls" ] || continue
        v=$(_sd_diag_temp "$z") || continue
        if sd_spoof_file "$z"; then
            r=""
            read -r r 2>/dev/null <"$SD_RUN/$(basename "$z").real"
            case "$r" in ''|*[!0-9]*) out="$out ${t##*/}=${v}*" ;;
                         *) out="$out ${t##*/}=${v}(真实${r})*" ;; esac
        else
            out="$out ${t##*/}=${v}"
        fi
    done
    printf '%s' "${out# }"
}

sd_diag() {
    local dur="${1:-120}" iv="${2:-2}" i=0 t0 line f st bt ci cv cim cvm lim tgt pct
    case "$dur" in ''|*[!0-9]*) dur=120 ;; esac
    case "$iv"  in ''|*[!0-9]*) iv=2 ;; esac
    [ "$iv" -lt 1 ] && iv=1
    [ "$dur" -gt 1800 ] && dur=1800

    _sd_st_loaded=0
    sd_state_load
    sd_zone_scan

    if [ -d /sdcard/Download ] && [ -w /sdcard/Download ]; then
        f="/sdcard/Download/qc-diag-$(date '+%Y%m%d-%H%M%S').txt"
    else
        f="$SD_DATA/qc-diag-$(date '+%Y%m%d-%H%M%S').txt"
    fi

    {
        printf '# Quick Charge 诊断采样\n'
        printf '# 开始: %s  时长: %ss  间隔: %ss\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$dur" "$iv"
        printf '# 设备: %s\n' "$(getprop ro.product.model 2>/dev/null) $(getprop ro.build.display.id 2>/dev/null)"
        sd_plat_resolve
        printf '# 平台: %s  温度模式: %s  伪装: %s℃  core: %s  noncore: %s\n' \
            "$_sd_plat" "$(sd_state_get temp_mode off)" \
            "$(sd_state_int shell_temp 30 20 33)" \
            "$(sd_state_get core_temp off)" "$(sd_state_get noncore_temp off)"
        printf '# 带 * 的温区表示 temp 已被 bind mount 顶成固定值（系统读到的不是真实温度）\n'
    } | tee "$f" 2>/dev/null

    _sd_now; t0=$_sd_rv
    while :; do
        _sd_now; i=$((_sd_rv - t0))
        [ "$i" -ge "$dur" ] && break

        sd_batt_status_v; st=$_sd_rv
        bt=""; ci=""; cv=""
        sd_batt_temp_v && bt=$_sd_rv
        sd_ps_attr_v current_now && ci=$_sd_rv
        sd_ps_attr_v voltage_now && cv=$_sd_rv
        case "$ci" in ''|*[!0-9-]*) ci=0 ;; esac
        case "$cv" in ''|*[!0-9-]*) cv=0 ;; esac
        [ "${ci#-}" -gt 100000 ] 2>/dev/null && cim=$((ci / 1000)) || cim=$ci
        [ "$cv" -gt 100000 ] 2>/dev/null && cvm=$((cv / 1000)) || cvm=$cv
        lim=$(( (cim < 0 ? -cim : cim) * cvm / 1000000 ))

        line=$(printf '[%4ss] %-9s 电池 %3s℃  %5smA  %5smV  %4sW' \
            "$i" "${st:-?}" "${bt:--}" "$cim" "$cvm" "$lim")

        {
            printf '%s\n' "$line"
            printf '        core : %s\n' "$(_sd_diag_zone_line core)"
            printf '        board: %s\n' "$(_sd_diag_zone_line board)"
            printf '        shell: %s\n' "$(_sd_diag_zone_line shell)"
            printf '        其它 : %s\n' "$(_sd_diag_zone_line other)"
        } | tee -a "$f" 2>/dev/null

        sleep "$iv"
    done

    printf '\n采样结束，文件: %s\n' "$f"
    printf '判读要点:\n'
    printf '  1. 电池远低于墙、电流却比同电量的平时低 → 跑 tiers，看是 thermal HAL 还是 cool_down 在压\n'
    printf '  2. 电流隔几秒掉一截再爬回 → 对照 board 里的 charger-therm，多半是充电 IC 自己收的\n'
    printf '  3. core 全是固定值且充电时电流持续偏低 → 核心伪装让系统放开 CPU，真实功耗抢了充电功率\n'
    printf '  4. board 里 charger-therm 接近 80-85℃ 而电池才 35℃ → 降档来自充电 IC 自身保护，不是温度墙\n'
}
