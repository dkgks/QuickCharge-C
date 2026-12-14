#!/system/bin/sh
# Quick Charge (QC) — GPLv3 开源免费

sd_usage() {
    cat <<'EOF'
Quick Charge (QC) 控制入口。

  无参数     打印状态（不进入菜单：管理器里执行时没有终端）
  带子命令   供元模块 / 脚本 / WebUI 调用

子命令：
  help                         显示这段帮助
  status                       当前状态
  json                         机器可读状态（JSON，供 WebUI 使用）
  probe                        温度读取自检（温区/电池节点/缓存/决策现场）
  zones                        温区判定全表：type / 语义类 / 是否 core 候选
  check                        适配检查：一次采样，直接给出能用哪些功能
  diag [秒] [间隔]             现场诊断采样（默认 120s/2s），排查掉功率用
  temp <off|static|charge> [℃] 温度模式（默认 charge 30℃）
  shell <℃|off>                等同 temp static
  core <off|20-100>            CPU/GPU/DDR 固定伪装
  noncore <off|20-100>         其它温区固定伪装（电池 NTC 要单独用 batt 开）
  batt <off|20-45>             电池 NTC 伪装（默认关；超真实熔断线自动撤销）
  batt stop <36-50>            日常电池伪装真温熔断线 ℃（默认 44，禁止设为 0）
  batt stop_chg <36-50>        充电电池伪装真温熔断线 ℃（默认 40，禁止设为 0）
  base <20-33>                 伪装温度（只改数值，不切换模式，供 WebUI 用）
  restart                      重启守护进程（改完参数后强制立即生效）
  hz <60-185|off> [soft|hard]  设置刷新率；hard 额外锁定内容帧率匹配
  hzguard <on|off>             开关强制锁定（档位不变，只切换力度）
  power                        电流 / 电压 / 功率读数（JSON，供面板采样）
  pscale <50-200>              电流校准百分比，读数偏低/偏高时微调（默认 100）
  cells <auto|1|2>             电芯数：自动判断 / 强制单芯 / 强制双芯
  unlock <on|off>              取消充电阶梯限流（写 thermal HAL 的限流节点，不按温度撤销）
  ufcs <on|off>                UFCS / PPS 自动提流（默认开；检测到公有快充就接管）
  ufcs mv <4000-4600>          目标电池电压 mV
  ufcs t <36-55>               提流熔断温度 ℃（禁止设为 0）
  ovp <on|off|4300-4650>       电压红线：单芯超阈值撤票交还原厂（默认 4575，0 关）
  tiers                        充电阶梯诊断：列出所有能限流的节点与当前值
  level <on|off>               诊断日志开关（默认开，开启即详细级；off 仅留错误）
  logs [e|w|i|d|boot|daemon|N] 查看日志
  mount | umount               手动挂载 / 卸载配置覆盖层
  overrides <on|off>           配置改写总开关（off 只卸覆盖层，温度伪装照常）
  rebuild                      重新生成并挂载（OTA 后一般不用，开机自会处理）
  reboot-safe                  退出安全模式并立即重挂
  reset                        恢复初始状态（清空全部参数）
  menu                         交互菜单（仅限有终端的终端模拟器里使用）
EOF
}
PATH="/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:/system/bin:/system/xbin:${PATH:-/system/bin}"
export PATH

MODDIR="${SD_MODDIR:-}"
if [ -z "$MODDIR" ] || [ ! -f "$MODDIR/lib/qc.sh" ]; then
    case "$0" in /*) _d=${0%/*} ;; *) _d=$(cd "${0%/*}" 2>/dev/null && pwd) ;; esac
    [ -n "$_d" ] && [ -f "$_d/lib/qc.sh" ] || _d=$(pwd)
    [ -f "$_d/lib/qc.sh" ] || _d=/data/adb/modules/quickcharge
    MODDIR=$_d
fi
[ -f "$MODDIR/lib/qc.sh" ] || {
    echo "QC: 找不到 lib/qc.sh" >&2
    exit 1
}
. "$MODDIR/lib/qc.sh"

sd_state_load
case "${1:-}" in
    power|help|logs) ;;
    *) sd_zone_scan ;;
esac

sd_ensure_daemon() {
    [ -n "${SD_NO_DAEMON:-}" ] && return 0
    sd_daemon_launch
}

sd_do_status() {
    local mode c nc sz real bc mt src dpid nmn bs hc _bs _bc _sh _ov _ll
    mode=${_st_temp_mode:-off}
    [ "$mode" = "dyn" ] && mode=static
    c=${_st_core_temp:-off}
    nc=${_st_noncore_temp:-off}
    sd_read_real
    sz=${_sd_rr_zone:-none}
    real=$_sd_rr_real
    src=$_sd_rr_src
    [ -n "$sz" ] || sz=none
    mt=0
    [ ! -s "$SD_MOUNTS" ] || mt=$(awk '!s[$0]++{n++} END{print n+0}' "$SD_MOUNTS" 2>/dev/null)
    case "$mt" in ''|*[!0-9]*) mt=0 ;; esac

    _sd_clamp "${_st_shell_temp:-30}" 20 33 30; _sh=$_sd_rv
    printf '模式      %s' "$mode"
    case "$mode" in
        static) printf ' · 恒定 %s℃' "$_sh" ;;
        charge) printf ' · 恒定 %s℃（插电即写，不设电量阈值）' "$_sh" ;;
        off)    printf ' · 未启用（仅配置改写生效）' ;;
    esac
    printf '\n'
    printf '固定伪装  核心 %s   非核心 %s\n' "$c" "$nc"
    bs=${_st_batt_spoof:-off}
    _sd_clamp "${_st_batt_stop:-44}" 36 50 44; _bs=$_sd_rv
    _sd_clamp "${_st_batt_stop_chg:-40}" 36 50 40; _bc=$_sd_rv
    if [ "$bs" != off ]; then
        if sd_batt_real_v; then
            printf '电池伪装  %s℃ · 真实 %s℃（熔断 %s℃ / 充电 %s℃）\n' "$bs" "$_sd_rv" "$_bs" "$_bc"
        else
            printf '电池伪装  %s℃ · 真实温度读不到（熔断 %s℃ / 充电 %s℃）\n' "$bs" "$_bs" "$_bc"
        fi
    else
        printf '电池伪装  关闭（电池 NTC 真实；熔断 %s℃ / 充电 %s℃）\n' "$_bs" "$_bc"
    fi
    if [ "${_st_chg_unlock:-0}" = 1 ]; then
        printf '阶梯解锁  已开启（写 0 解除 HAL 限流，不按温度撤销）\n'
    else
        printf '阶梯解锁  关闭（系统按温度分档；unlock on 可解除）\n'
    fi
    hc=${_st_hot_cutoff:-off}
    if [ "$hc" != off ]; then
        printf '高温保护  %s℃（真实 ≥%s℃ 撤回伪装，降 3℃ 恢复）\n' "$hc" "$hc"
    else
        printf '高温保护  关闭（纯极速，不按温度撤回）\n'
    fi
    if [ "${_st_ovp_guard:-1}" = 1 ]; then
        _sd_clamp "${_st_ovp_mv:-4575}" 4300 4650 4575; _ov=$_sd_rv
        if [ -f "$SD_RUN/ovp.hold" ]; then
            printf '电压红线  %smV · 已触发，锁存到拔线（已撤票交还原厂）\n' "$_ov"
        else
            printf '电压红线  %smV 连两拍 / 4610mV 单拍（撤票交还原厂，锁存到拔线）\n' "$_ov"
        fi
    else
        printf '电压红线  关闭\n'
    fi
    printf '温度哨兵  %s %s℃  [%s]\n' "$sz" "${real:--}" "${src:-未读到}"
    [ "$_sd_screen_ticks" -gt 0 ] || { sd_screen_tick; sd_screen_tick; }
    case "$(sd_scr_state)" in
        kernel) printf '亮屏快充  已接管（内核 ignore_screen_state）\n' ;;
        fcc)    if [ "$_sd_screen_on" = 0 ]; then
                    printf '亮屏快充  息屏交还驱动（下次亮屏再接管）\n'
                else
                    printf '亮屏快充  已接管（回写 FCC）\n'
                fi ;;
        none)   printf '亮屏快充  本机不支持（无屏幕状态参数，也没有支持的 FCC 节点）\n' ;;
        disabled) printf '亮屏快充  当前「关闭」模式，不接管\n' ;;
        *)      if [ "$_sd_screen_on" = 0 ]; then
                    if [ -f "$SD_FCC_NORM" ]; then
                        printf '亮屏快充  已记基准（息屏交还，待亮屏）\n'
                    else
                        printf '亮屏快充  息屏中（等充电电流 ≥2.5A 自动记基准）\n'
                    fi
                else
                    if [ -f "$SD_FCC_NORM" ]; then
                        printf '亮屏快充  待机（插线亮屏时接管）\n'
                    else
                        printf '亮屏快充  等待充电（需先息屏快充一次记基准）\n'
                    fi
                fi ;;
    esac
    printf '公有提流  %s\n' "$(sd_uf_line)"
    dpid=$(sd_daemon_pid 2>/dev/null)
    case "$(sd_mount_mode)" in
        nomount)      nmn=$(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ')
                      printf '配置      %s（NoMount 注入，无挂载）\n' "注入 ${nmn:-0} 个文件" ;;
        nomount-idle) printf '配置      NoMount 在位，但未注入文件\n' ;;
        meta)         nmn=$(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ')
                      printf '配置      %s（%s 托管，开机挂载）\n' "${nmn:-0} 个文件" "$(sd_mm_name)" ;;
        meta-idle)    printf '配置      %s 在位，但没有交付文件\n' "$(sd_mm_name)" ;;
        bind)         printf '配置      挂载 %s 个文件\n' "$mt" ;;
        *)            if [ "${mt:-0}" -gt 0 ]; then
                          printf '配置      %s 条记录，一条也没挂上\n' "$mt"
                      else
                          printf '配置      无需覆盖系统文件\n'
                      fi ;;
    esac
    if [ -n "$dpid" ]; then
        if sd_hb_age; then
            printf '守护      运行中 pid=%s（%s 秒前心跳）\n' "$dpid" "$_sd_rv"
        else
            printf '守护      运行中 pid=%s（尚未写心跳）\n' "$dpid"
        fi
    else
        printf '守护      未运行\n'
    fi

    bc=0
    read -r bc 2>/dev/null <"$SD_DATA/boot.count"
    case "$bc" in ''|*[!0-9]*) bc=0 ;; esac
    [ "$bc" -gt 3 ] && printf '⚠ 安全模式：连续 %s 次开机未完成，本次未挂载配置\n' "$bc"
    _sd_clamp "${_st_log_level:-2}" 0 2 2; _ll=$_sd_rv
    printf '诊断日志  %s\n' "$( [ "$_ll" = 0 ] && printf '关闭' || printf '开启（详细）' )"
}

sd_do_json() {
    local mode c nc sz sname real bc mt dm hz hzn zc _e src rage dage shv shset _cacheout mmn
    local chg=false ms mw rj tgt _ver="" _line=""
    local _j_shell_temp _j_log_level _j_batt_stop _j_batt_stop_chg _j_ufcs_auto _j_ufcs_t _j_ufcs_mv _j_tick
    local _j_ovp _j_ovp_mv _ovp_hold=0 _cool_down=-1 _pwhy="" _ovr_off=0 _sh_ok=-1 _sh_max=null _sh_line="" _sh_tok=""
    mode=${_st_temp_mode:-off}
    [ "$mode" = "dyn" ] && mode=static
    c=${_st_core_temp:-off}
    nc=${_st_noncore_temp:-off}
    _sd_clamp "${_st_shell_temp:-30}" 20 33 30; _j_shell_temp=$_sd_rv
    _sd_clamp "${_st_log_level:-2}" 0 2 2; _j_log_level=$_sd_rv
    _sd_clamp "${_st_batt_stop:-44}" 36 50 44; _j_batt_stop=$_sd_rv
    _sd_clamp "${_st_batt_stop_chg:-40}" 36 50 40; _j_batt_stop_chg=$_sd_rv
    _sd_clamp "${_st_ufcs_auto:-1}" 0 1 1; _j_ufcs_auto=$_sd_rv
    _sd_clamp "${_st_ufcs_t:-42}" 36 55 42; _j_ufcs_t=$_sd_rv
    _sd_clamp "${_st_ufcs_mv:-4400}" 4000 4600 4400; _j_ufcs_mv=$_sd_rv
    _sd_clamp "${_st_tick:-15}" 5 300 15; _j_tick=$_sd_rv
    _sd_clamp "${_st_ovp_guard:-1}" 0 1 1; _j_ovp=$_sd_rv
    _sd_clamp "${_st_ovp_mv:-4575}" 4300 4650 4575; _j_ovp_mv=$_sd_rv
    [ -f "$SD_RUN/ovp.hold" ] && _ovp_hold=1
    if sd_cool_node && sd_read1 "$SD_COOL_NODE"; then
        case "$_sd_rv" in ''|*[!0-9]*) _cool_down=-1 ;; *) _cool_down=$_sd_rv ;; esac
    fi
    [ "${_st_overrides_off:-0}" = 1 ] && _ovr_off=1
    if [ -f "$SD_RUN/shell.state" ]; then
        IFS= read -r _sh_line <"$SD_RUN/shell.state" 2>/dev/null || _sh_line=""
        _sh_line=${_sh_line%"$SD_CR"}
        for _sh_tok in $_sh_line; do
            case "$_sh_tok" in
                ok=0|ok=1) _sh_ok=${_sh_tok#ok=} ;;
                max=*)
                    case "${_sh_tok#max=}" in
                        ''|*[!0-9]*) ;;
                        *) _sh_max=${_sh_tok#max=} ;;
                    esac ;;
            esac
        done
    fi
    _sd_lv=0
    sd_read_real
    sname=${_sd_rr_zone:-none}
    [ -n "$sname" ] || sname=none
    real=$_sd_rr_real
    src=$_sd_rr_src
    rage=-1
    [ "$src" = "cache" ] && rage=$_sd_tl_age
    mt=0
    [ ! -s "$SD_MOUNTS" ] || mt=$(awk '!s[$0]++{n++} END{print n+0}' "$SD_MOUNTS" 2>/dev/null)
    case "$mt" in ''|*[!0-9]*) mt=0 ;; esac
    dm=false; sd_daemon_pid >/dev/null && dm=true
    dage=-1
    sd_hb_age && dage=$_sd_rv
    bc=0; read -r bc 2>/dev/null <"$SD_DATA/boot.count"
    case "$bc" in ''|*[!0-9]*) bc=0 ;; esac

    sd_batt_status_v
    case "$_sd_rv" in Charging|Full) chg=true ;; esac

    tgt=0
    _cacheout=""
    if [ "$src" = "cache" ] && [ -n "$_sd_tl_out" ] && [ "$_sd_tl_out" != "-" ]; then
        _cacheout=$_sd_tl_out
    fi
    if [ "$mode" = static ] || { [ "$mode" = charge ] && [ "$chg" = true ]; }; then
        sd_shell_target >/dev/null
        if [ -n "$_cacheout" ]; then tgt=$_cacheout; else tgt=$_sd_last_out; fi
    fi
    shv=$_j_shell_temp
    shset=$shv
    [ -n "$_sd_last_base" ] && shv=$_sd_last_base
    hz=${_st_hz:-off}
    hzn=0; hzh=0; hzs=off
    case "$hz" in
        off|'') hz=off ;;
        *) hzn=$(sd_hz_now 2>/dev/null || echo 0)
           hzh=${_st_hz_hard:-0}
           hzs=$(sd_hz_state_text) ;;
    esac
    case "$real" in ''|*[!0-9]*) rj=null ;; *) rj=$real ;; esac

    sd_prop_fix "$MODDIR/module.prop"
    if [ -f "$MODDIR/module.prop" ]; then
        while IFS= read -r _line || [ -n "$_line" ]; do
            _line=${_line%"$SD_CR"}
            case "$_line" in version=*) _ver=${_line#*=}; break ;; esac
        done <"$MODDIR/module.prop" 2>/dev/null
    fi
    printf '{"version":"%s","mode":"%s","shell_temp":%s,"shell_set":%s,"target":%s,' \
        "$_ver" "$mode" "$shv" "$shset" "$tgt"
    printf '"core":"%s","noncore":"%s","level":"%s",' \
        "$c" "$nc" "$_j_log_level"
    printf '"sentinel":"%s","real":%s,"real_src":"%s","real_age":%s,"real_why":"%s","emul_ok":%s,' \
        "$sname" "$rj" "$src" "$rage" "${_sd_rr_why:-}" "${_sd_rr_emul:--1}"
    [ "$_sd_screen_ticks" -gt 0 ] || { sd_screen_tick; sd_screen_tick; }
    _sbase=0
    if sd_read1 "$SD_FCC_NORM"; then _sbase=$_sd_rv; fi
    case "$_sbase" in ''|*[!0-9]*) _sbase=0 ;; esac
    printf '"screen":%s,"screen_mode":"%s","screen_base":%s,' \
        "$([ "$_sd_screen_on" = 0 ] && echo 0 || echo 1)" \
        "$(sd_scr_state)" "$_sbase"
    printf '"batt_spoof":"%s","hot_cutoff":"%s","batt_real":%s,"batt_stop":%s,"batt_stop_chg":%s,"unlock":%s,' \
        "${_st_batt_spoof:-off}" \
        "${_st_hot_cutoff:-off}" \
        "$(sd_batt_real_v && printf '%s' "$_sd_rv" || printf 'null')" \
        "$_j_batt_stop" \
        "$_j_batt_stop_chg" \
        "$([ "${_st_chg_unlock:-0}" = 1 ] && echo true || echo false)"
    sd_proto_forget
    sd_proto_resolve
    _pwhy=${_sd_proto_why:-}
    case "$_pwhy" in *\"*|*\\*|*"$SD_CR"*|*"
"*) _pwhy=$(printf '%s' "$_pwhy" | tr -d '"\\\r\n') ;; esac
    local _ufp="" _ufma=0 _ufmv=0 _ufhold=0 _ufsoft=0 _ufcool=0
    [ -s "$SD_UF_STATE" ] && read -r _ufp _ufma _ufmv <"$SD_UF_STATE" 2>/dev/null
    case "$_ufma" in ''|*[!0-9]*) _ufma=0 ;; esac
    case "$_ufmv" in ''|*[!0-9]*) _ufmv=0 ;; esac
    [ -f "$SD_UF_HOLD" ] && _ufhold=1
    sd_uf_soft_ok || _ufsoft=1
    sd_uf_cool_ok || _ufcool=1
    printf '"proto":"%s","proto_why":"%s","uf":"%s","uf_auto":%s,"uf_ma":%s,"uf_mv":%s,"uf_t":%s,"uf_tgt":%s,"uf_hold":%s,"uf_soft":%s,"uf_cool":%s,' \
        "${_sd_proto:-unknown}" "$_pwhy" "$(sd_uf_state)" "$_j_ufcs_auto" \
        "$_ufma" "$_ufmv" "$_j_ufcs_t" \
        "$_j_ufcs_mv" "$_ufhold" "$_ufsoft" "$_ufcool"
    printf '"ovp":%s,"ovp_mv":%s,"ovp_hold":%s,"cool_down":%s,"overrides_off":%s,"shell_max":%s,"shell_ok":%s,' \
        "$_j_ovp" "$_j_ovp_mv" "$_ovp_hold" "$_cool_down" "$_ovr_off" "$_sh_max" "$_sh_ok"
    printf '"log_level":%s,"tick":%s,"mounted":%s,"daemon":%s,"daemon_age":%s,"boot_count":%s,"safety":%s,' \
        "$_j_log_level" "$_j_tick" \
        "$mt" "$dm" "$dage" "$bc" "$([ "$bc" -gt 3 ] && echo true || echo false)"
    zc=0; for _e in $_sd_zones; do zc=$((zc + 1)); done
    nmn=0
    [ -s "$SD_NM_LIST" ] && nmn=$(wc -l <"$SD_NM_LIST" 2>/dev/null | tr -d ' ')
    case "$nmn" in ''|*[!0-9]*) nmn=0 ;; esac
    printf '"hz":"%s","hz_now":%s,"hz_hard":%s,"hz_state":"%s","hz_list":"%s","charging":%s,"zones":%s,' \
        "$hz" "$hzn" "$hzh" "$hzs" "$(_sd_hz_list)" "$chg" "$zc"
    mmn=""
    sd_mm_active && mmn=$(sd_mm_name)
    sd_module_state
    ms=$_sd_ms
    mw=$_sd_ms_why
    case "$mw" in *\"*|*\\*) mw=$(printf '%s' "$mw" | tr -d '"\\') ;; esac
    printf '"mount_mode":"%s","mm_name":"%s","nm_files":%s,' \
        "$(sd_mount_mode)" "$mmn" "$nmn"
    printf '"module_state":"%s","module_why":"%s"}\n' "$ms" "$mw"
}

sd_set_temp() {
    local mode="$1" t="${2:-}"
    [ -n "$t" ] || t=$(sd_state_int shell_temp 30 20 33)
    case "$t" in ''|*[!0-9]*) t=30 ;; esac
    if [ "$t" -lt 20 ] || [ "$t" -gt 33 ]; then
        echo "壳温需在 20~33℃ 之间，已改用 30℃"
        t=30
    fi
    case "$mode" in
        off)
            sd_state_set temp_mode off || { echo "写入 state.conf 失败" >&2; return 1; }
            sd_state_set off_manual 1 || { echo "写入 state.conf 失败" >&2; return 1; }
            sd_shell_emul 0
            sd_info cmd "温度模式 → off"
            echo "温度模式 -> off" ;;
        static)
            sd_state_set shell_temp "$t" || { echo "写入 state.conf 失败" >&2; return 1; }
            [ -n "${2:-}" ] && { sd_state_set shell_temp_manual 1 || { echo "写入 state.conf 失败" >&2; return 1; }; }
            sd_state_set temp_mode static || { echo "写入 state.conf 失败" >&2; return 1; }
            sd_state_set off_manual 0 || { echo "写入 state.conf 失败" >&2; return 1; }
            _sd_emul_last=""
            sd_shell_emul "$t"
            sd_info cmd "温度模式 → static ${t}℃"
            echo "温度模式 -> static ${t}℃" ;;
        charge)
            sd_state_set temp_mode charge || { echo "写入 state.conf 失败" >&2; return 1; }
            sd_state_set off_manual 0 || { echo "写入 state.conf 失败" >&2; return 1; }
            sd_batt_status_v
            case "$_sd_rv" in
                Charging|Full) sd_shell_emul "$t" ;;
                *)             sd_shell_emul 0 ;;
            esac
            sd_info cmd "温度模式 → charge"
            echo "温度模式 -> charge（插电即写，不设电量阈值）" ;;
        *) echo "未知模式: $mode（可选 off|static|charge）"; return 1 ;;
    esac
    sd_ensure_daemon
}

sd_set_scope() {
    local scope="$1" v="$2" label e zn other ov bv
    [ "$scope" = core ] && label=核心 || label=非核心
    if [ "$v" = "off" ]; then
        sd_state_set "${scope}_temp" off || { echo "写入 state.conf 失败" >&2; return 1; }
        sd_spoof_clear_scope "$scope"
        [ "$scope" = core ] && other=noncore || other=core
        ov=$(sd_state_get "${other}_temp" off)
        case "$ov" in
            ''|off|*[!0-9]*) ;;
            *) sd_spoof_apply "$other" "$ov" >/dev/null 2>&1 ;;
        esac
        bv=$(sd_state_get batt_spoof off)
        case "$bv" in
            ''|off|*[!0-9]*) ;;
            *) sd_spoof_apply batt "$bv" >/dev/null 2>&1 ;;
        esac
        rm -f "$SD_SPOOF_FLAG" 2>/dev/null
        sd_info cmd "$label 伪装 → off"
        echo "$label 伪装 -> 关闭"
        return 0
    fi
    sd_valid_temp "$v" || { echo "温度需为 20~100 的整数，收到: $v"; return 1; }
    if sd_spoof_apply "$scope" "$v"; then
        sd_state_set "${scope}_temp" "$v" || { echo "写入 state.conf 失败" >&2; return 1; }
        rm -f "$SD_SPOOF_FLAG" 2>/dev/null
        if [ "${_sd_spoof_fallback:-0}" = 1 ]; then
            echo "$label 伪装 -> ${v}℃（分类未命中，按节点兜底 ${_sd_spoof_total} 个）"
        else
            echo "$label 伪装 -> ${v}℃"
        fi
        # 报这个值不等于"整机就这个温度"：温区是策略的输入，写得越高，
        # 整机越早进入降频/降流，充电功率也会被一起压。一加 15 那份日志里
        # 把 33 个核心温区写成 45℃，随后 9 分钟充电一直上不去。
        [ "$scope" = core ] &&             echo "  提醒：核心温区写得越高，整机越早降频；充电功率可能被一起压。"
        return 0
    fi
    if [ -z "$_sd_zones" ] || { [ "${_sd_spoof_total:-0}" -eq 0 ] && [ "${_sd_spoof_need:-0}" -gt 0 ]; }; then
        sd_state_set "${scope}_temp" "$v"
        sd_spoof_request
        sd_info cmd "$label 伪装 → ${v}℃（待守护应用，本通道读不到温度节点）"
        echo "$label 伪装 -> ${v}℃（当前通道读不到温度节点，已交给守护应用）"
        return 0
    fi
    if [ "${_sd_spoof_total:-0}" -eq 0 ]; then
        zn=0
        for e in $_sd_zones; do zn=$((zn + 1)); done
        echo "全表判定: sh $MODDIR/action.sh zones"
        if [ -n "${_sd_spoof_sample:-}" ]; then
            echo "$label 伪装失败：本机 $zn 个温区里没有 $scope 类型（样例${_sd_spoof_sample}）"
        else
            echo "$label 伪装失败：本机 $zn 个温区里没有 $scope 类型"
        fi
    else
        echo "$label 伪装失败：${_sd_spoof_total} 个候选温区全部被拒（内核禁止 bind mount）"
    fi
    return 1
}

sd_set_pscale() {
    local v="$1"
    case "$v" in ''|*[!0-9]*) echo "校准值需为 50~200 的整数"; return 1 ;; esac
    if [ "$v" -lt 50 ] || [ "$v" -gt 200 ]; then
        echo "校准值需为 50~200 的整数"; return 1
    fi
    sd_state_set power_scale "$v" || { echo "写入 state.conf 失败" >&2; return 1; }
    sd_info cmd "电流校准 → $v%"
    echo "电流校准 -> $v%（100 为原始读数）"
}


_sd_batt_rebuild_overrides() {
    [ "${_st_overrides_off:-0}" = 0 ] || return 0
    sd_umount_overrides
    rm -f "$SD_BUILT" 2>/dev/null
    sd_build_overrides
    sd_mount_overrides
    sd_dbg cmd "batt_spoof 变化，已重建配置覆盖层"
    return 0
}

sd_set_batt() {
    local v="$1" real _bs _bc
    case "$v" in
        off|0)
            sd_state_set batt_spoof off || { echo "写入 state.conf 失败" >&2; return 1; }
            sd_spoof_batt_off || { echo "部分电池温区未恢复，请检查日志"; return 1; }
            _sd_batt_rebuild_overrides
            sd_info cmd "电池 NTC 伪装 → 关闭"
            echo "电池 NTC 伪装 -> 关闭（电池温度恢复真实）"
            return 0 ;;
    esac
    case "$v" in
        ''|*[!0-9]*) echo "用法: batt off|20-45|stop <36-50>|stop_chg <36-50>"; return 1 ;;
    esac
    if [ "$v" -lt 20 ] || [ "$v" -gt 45 ]; then
        echo "电池伪装只能设 20-45℃（超出范围拒绝写入）"
        return 1
    fi
    if ! sd_batt_real_v; then
        sd_spoof_batt_off
        echo "无法获取真实电池温度，拒绝开启电池伪装"
        return 1
    fi
    real=$_sd_rv
    _sd_clamp "${_st_batt_stop:-44}" 36 50 44; _bs=$_sd_rv
    if [ "$real" -ge "$_bs" ]; then
        sd_spoof_batt_off
        echo "真实电池温度 ${real}℃ 已达到熔断线 ${_bs}℃，拒绝开启电池伪装"
        return 1
    fi
    sd_state_set batt_spoof "$v" || { echo "写入 state.conf 失败" >&2; return 1; }
    if sd_spoof_apply batt "$v" >/dev/null 2>&1; then
        _sd_clamp "${_st_batt_stop_chg:-40}" 36 50 40; _bc=$_sd_rv
        sd_info cmd "电池 NTC 伪装 → ${v}℃（真实 ${real}℃；熔断 ${_bs}℃ / 充电 ${_bc}℃）"
        echo "电池 NTC 伪装 -> ${v}℃（真实 ${real}℃；真温 ≥${_bs}℃ 自动撤销）"
        echo "  注意：系统读到的电池温度被钉在 ${v}℃，与真实 ${real}℃ 不一致；"
        echo "        按温区判档的策略会据此重新算电流，功率可能跟着抖。"
        _sd_batt_rebuild_overrides
    else
        echo "电池伪装写入失败：本机电池温区没有可挂载的 temp 节点"
        sd_state_set batt_spoof off
        return 1
    fi
    return 0
}

sd_set_cutoff() {
    local v="$1"
    case "$v" in
        off|0)
            sd_state_set hot_cutoff off || { echo "写入 state.conf 失败" >&2; return 1; }
            sd_info cmd "高温保护 → 关闭"
            echo "高温保护 -> 关闭（保持纯极速，不按温度撤回）"
            return 0 ;;
    esac
    case "$v" in ''|*[!0-9]*) echo "用法: cutoff off|42-55"; return 1 ;; esac
    if [ "$v" -lt 42 ] || [ "$v" -gt 55 ]; then
        echo "高温保护阈值需为 42~55℃ 的整数或 off"
        return 1
    fi
    sd_state_set hot_cutoff "$v" || { echo "写入 state.conf 失败" >&2; return 1; }
    sd_info cmd "高温保护 → ${v}℃"
    echo "高温保护 -> ${v}℃（真实 ≥${v}℃ 撤回伪装，降至 $((v - 3))℃ 恢复）"
}

sd_do_logs() {
    local arg="$1" n="${2:-60}"
    case "$arg" in
        e|E) grep ' E \[' "$SD_LOG" 2>/dev/null | tail -n "$n" ;;
        w|W) grep -E ' [EW] \[' "$SD_LOG" 2>/dev/null | tail -n "$n" ;;
        boot) awk '/======== .*\| boot \|/{f=1} f' "$SD_LOG" 2>/dev/null | tail -n 120 ;;
        daemon) awk '/======== .*\| daemon \|/{f=1} f' "$SD_LOG" 2>/dev/null | tail -n 120 ;;
        d|D) tail -n "$n" "$SD_LOG" 2>/dev/null ;;
        ''|i|I) grep -E ' [EWI] \[' "$SD_LOG" 2>/dev/null | tail -n "$n" ;;
        *[!0-9]*) tail -n 60 "$SD_LOG" 2>/dev/null ;;
        *) tail -n "$arg" "$SD_LOG" 2>/dev/null ;;
    esac
}

sd_menu_sub() {
    local t
    case "$1" in
        temp)
            printf '\n温度模式: 1) 关闭  2) 静态 22℃  3) 静态 25℃  4) 静态 28℃  5) 仅充电 30℃  0) 返回\n选择: '
            read -r t || return 0
            case "$t" in
                1) sd_set_temp off ;; 2) sd_set_temp static 22 ;; 3) sd_set_temp static 25 ;;
                4) sd_set_temp static 28 ;; 5) sd_set_temp charge ;;
            esac ;;
        core)
            printf '\n核心伪装: 1) 关闭  2) 40℃  3) 45℃  4) 50℃  5) 55℃  6) 60℃  0) 返回\n选择: '
            read -r t || return 0
            case "$t" in
                1) sd_set_scope core off ;; 2) sd_set_scope core 40 ;; 3) sd_set_scope core 45 ;;
                4) sd_set_scope core 50 ;; 5) sd_set_scope core 55 ;; 6) sd_set_scope core 60 ;;
            esac ;;
        misc)
            printf '\n1) 诊断日志：开启  2) 诊断日志：关闭  3) 看错误日志  4) 看开机日志  0) 返回\n选择: '
            read -r t || return 0
            case "$t" in
                1) sd_set_log 2; echo "诊断日志 -> 开启（详细）" ;;
                2) sd_set_log 0; echo "诊断日志 -> 关闭" ;;
                3) printf '\033[H\033[J'; sd_do_logs e 40 ;;
                4) printf '\033[H\033[J'; sd_do_logs boot 80 ;;
            esac ;;
    esac
}

sd_menu() {
    local c
    while :; do
        printf '\033[H\033[J'
        printf 'Quick Charge (QC)\n'
        printf '────────────────────────\n'
        sd_do_status
        printf '\n1) 温度模式  2) 核心伪装  3) 其它  0) 退出\n选择: '
        read -r c || { echo; return 0; }
        case "$c" in
            1) sd_menu_sub temp ;;
            2) sd_menu_sub core ;;
            3) sd_menu_sub misc ;;
            0) printf '\033[H\033[J'; return 0 ;;
        esac
        [ -n "$c" ] && [ "$c" != 0 ] && { echo; printf '按回车继续…'; read -r _c; }
    done
}

_CMD="${1:-}"

case "$1" in
    status)  sd_do_status ;;
    json)    sd_do_json
             # 面板每次拉状态顺手校正一次描述：守护被外部杀掉后，模块页那边
             # 没人再写 module.prop，只能靠这次刷新把「未运行」落下去
             sd_sync_desc ;;
    env)     sd_dump_env; grep '\[env\]' "$SD_LOG" 2>/dev/null | tail -n 4 ;;
    probe)   sd_probe ;;
    zones)   sd_zones_report ;;
    check)   sd_check ;;
    diag)    shift; sd_diag "${1:-120}" "${2:-2}" ;;
    temp)    shift; sd_set_temp "$@" ;;
    shell)   shift; sd_set_temp static "${1:-}" ;;
    core)    shift; sd_set_scope core "${1:-off}" ;;
    noncore) shift; sd_set_scope noncore "${1:-off}" ;;
    base)    shift
             v="${1:-}"
             case "$v" in ''|*[!0-9]*) echo "伪装温度需为 20~33 的整数"; exit 1 ;; esac
             { [ "$v" -ge 20 ] && [ "$v" -le 33 ]; } || { echo "伪装温度需为 20~33 的整数"; exit 1; }
             sd_state_set shell_temp "$v" || { echo "写入 state.conf 失败" >&2; exit 1; }
             # 手改标记：升级迁移只改「从没被用户动过」的值，
             # 否则把人家专门调好的 25 静默改成 30，升级即变慢。
             sd_state_set shell_temp_manual 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
             echo "伪装温度 -> ${v}℃" ;;
    restart) sd_daemon_stop
             if sd_ensure_daemon; then
                 echo "守护已重启"
             else
                 sd_sync_desc
                 echo "守护启动失败（残留锁已清）。再执行一次 restart；仍失败用 sh action.sh logs e 20 查看原因"
                 exit 1
             fi ;;
    hz)      shift; sd_hz_set "${1:-}" "${2:-}" ;;
    hzguard) shift
             case "${1:-}" in
                 on|hard|1)  v=$(sd_hz_want) || { echo "先选一个刷新率档位"; exit 1; }
                             sd_state_set hz_hard 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
                             sd_hz_write "$v"; sd_hz_mcfr_on
                             sd_hz_readpair
                             cur=${_hz_peak%%.*}
                             if [ "$cur" != "$v" ]; then
                                 sd_state_set hz_hard 0; sd_hz_mcfr_relax
                                 echo "写入失败：系统拒绝修改刷新率"
                                 exit 1
                             fi
                             echo "强制锁定已开启（${v}Hz）" ;;
                 off|soft|0) sd_state_set hz_hard 0 || { echo "写入 state.conf 失败" >&2; exit 1; }
                             sd_hz_mcfr_relax
                             echo "强制锁定已关闭，交回系统策略" ;;
                 *)          echo "用法: hzguard on|off"; exit 1 ;;
             esac ;;
    ufcs)    shift
             case "${1:-on}" in
                 on)  sd_state_set ufcs_auto 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
                      rm -f "$SD_UF_HOLD" "$SD_UF_COOL" "$SD_UF_SOFT" 2>/dev/null
                      sd_info cmd "UFCS/PPS 自动提流 → 开"
                      echo "UFCS/PPS 自动提流：开" ;;
                 off) sd_state_set ufcs_auto 0 || { echo "写入 state.conf 失败" >&2; exit 1; }
                      sd_uf_release "手动停用"
                      sd_info cmd "UFCS/PPS 自动提流 → 关"
                      echo "UFCS/PPS 自动提流：关" ;;
                 mv)  v="${2:-}"
                      case "$v" in ''|*[!0-9]*) echo "目标电压需为 4000~4600 的整数"; exit 1 ;; esac
                      { [ "$v" -ge 4000 ] && [ "$v" -le 4600 ]; } || { echo "目标电压需为 4000~4600 的整数"; exit 1; }
                      sd_state_set ufcs_mv "$v" || { echo "写入 state.conf 失败" >&2; exit 1; }
                      sd_info cmd "UFCS 目标电压 → ${v}mV"
                      echo "目标电压 -> ${v}mV" ;;
                 t)   v="${2:-}"
                      case "$v" in ''|*[!0-9]*) echo "熔断温度需为 36~55 的整数（禁止设为 0）"; exit 1 ;; esac
                      { [ "$v" -ge 36 ] && [ "$v" -le 55 ]; } || { echo "熔断温度需为 36~55 的整数（禁止设为 0）"; exit 1; }
                      sd_state_set ufcs_t "$v" || { echo "写入 state.conf 失败" >&2; exit 1; }
                      sd_info cmd "UFCS 熔断温度 → ${v}℃"
                      echo "熔断温度 -> ${v}℃" ;;
                 *)   echo "用法：ufcs on|off|mv <4000-4600>|t <36-55>"; exit 1 ;;
             esac ;;
    ovp)     shift
             _ov=${1:-}
             case "$_ov" in
                 ''|on|1)
                     sd_state_set ovp_guard 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     rm -f "$SD_RUN/ovp.hold" 2>/dev/null
                     sd_info cmd "电压红线 → 开启"
                     echo "电压红线 -> 开启（$(sd_state_int ovp_mv 4575 4300 4650)mV 连两拍 / 4610mV 单拍）" ;;
                 off|0)
                     sd_state_set ovp_guard 0 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     rm -f "$SD_RUN/ovp.hold" 2>/dev/null
                     sd_info cmd "电压红线 → 关闭"
                     echo "电压红线 -> 关闭" ;;
                 *)
                     case "$_ov" in *[!0-9]*) echo "用法: ovp on|off|4300-4650"; exit 1 ;; esac
                     { [ "$_ov" -ge 4300 ] && [ "$_ov" -le 4650 ]; } || { echo "阈值需为 4300~4650 的整数"; exit 1; }
                     sd_state_set ovp_guard 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     sd_state_set ovp_mv "$_ov" || { echo "写入 state.conf 失败" >&2; exit 1; }
                     rm -f "$SD_RUN/ovp.hold" 2>/dev/null
                     sd_info cmd "电压红线 → ${_ov}mV"
                     echo "电压红线 -> ${_ov}mV 连两拍（硬线固定 4610mV）" ;;
             esac ;;
    power)   sd_power_json ;;
    chg)     if sd_use_c; then
                 "$MODDIR/bin/qcmon" chg 2>/dev/null || sd_chg_line
             else
                 sd_chg_line
             fi
             echo ;;
    snap)    sd_chg_snapshot 1; echo "已写入日志：$(sd_chg_line)" ;;
    pscale)  shift; sd_set_pscale "${1:-100}" ;;
    batt)     shift
              case "${1:-}" in
                  stop)
                      shift
                      if [ "${1:-}" = chg ]; then
                          shift
                          v="${1:-}"
                          case "$v" in ''|*[!0-9]*) echo "充电熔断温度需为 36~50 的整数（禁止设为 0）"; exit 1 ;; esac
                          { [ "$v" -ge 36 ] && [ "$v" -le 50 ]; } || { echo "充电熔断温度需为 36~50 的整数（禁止设为 0）"; exit 1; }
                          sd_state_set batt_stop_chg "$v" || { echo "写入 state.conf 失败" >&2; exit 1; }
                          sd_info cmd "电池伪装充电熔断 → ${v}℃"
                          echo "电池伪装充电熔断 -> ${v}℃（真实 ≥${v}℃ 撤销，降至 $((v - 3))℃ 恢复）"
                      else
                          v="${1:-}"
                          case "$v" in ''|*[!0-9]*) echo "电池伪装熔断温度需为 36~50 的整数（禁止设为 0）"; exit 1 ;; esac
                          { [ "$v" -ge 36 ] && [ "$v" -le 50 ]; } || { echo "电池伪装熔断温度需为 36~50 的整数（禁止设为 0）"; exit 1; }
                          sd_state_set batt_stop "$v" || { echo "写入 state.conf 失败" >&2; exit 1; }
                          sd_info cmd "电池伪装熔断 → ${v}℃"
                          echo "电池伪装熔断 -> ${v}℃（真实 ≥${v}℃ 撤销，降至 $((v - 3))℃ 恢复）"
                      fi ;;
                  stop_chg)
                      shift
                      v="${1:-}"
                      case "$v" in ''|*[!0-9]*) echo "充电熔断温度需为 36~50 的整数（禁止设为 0）"; exit 1 ;; esac
                      { [ "$v" -ge 36 ] && [ "$v" -le 50 ]; } || { echo "充电熔断温度需为 36~50 的整数（禁止设为 0）"; exit 1; }
                      sd_state_set batt_stop_chg "$v" || { echo "写入 state.conf 失败" >&2; exit 1; }
                      sd_info cmd "电池伪装充电熔断 → ${v}℃"
                      echo "电池伪装充电熔断 -> ${v}℃（真实 ≥${v}℃ 撤销，降至 $((v - 3))℃ 恢复）" ;;
                  *) sd_set_batt "${1:-off}" ;;
              esac ;;
    cutoff)  shift; sd_set_cutoff "${1:-off}" ;;
    unlock)  shift
             case "${1:-}" in
                 on|1)
                     sd_state_set chg_unlock 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     sd_unlock_tick
                     echo "阶梯解锁 -> 开启（写 0 解除 HAL 限流；不按温度撤销）"
                     echo "原值备份在 $SD_UNLOCK_ORIG；unlock off 还原" ;;
                 off|0)
                     sd_state_set chg_unlock 0 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     sd_unlock_restore
                     echo "阶梯解锁 -> 关闭（已还原原值）" ;;
                 *)  echo "用法: unlock on|off"; exit 1 ;;
             esac ;;
    tiers)   sd_tier_report ;;
    cells)    shift
              case "${1:-auto}" in
                  auto|1|2) sd_state_set cells_mode "${1:-auto}" || { echo "写入 state.conf 失败" >&2; exit 1; }
                            echo "电芯数: ${1:-auto}（auto=按 bcc_parms 自动判断）" ;;
                  *)        echo "用法: cells auto|1|2"; exit 1 ;;
              esac ;;
    level)   shift
             if sd_set_log "${1:-on}"; then
                 echo "诊断日志 -> $( [ "$(sd_state_int log_level 2 0 2)" = 0 ] && printf '关闭' || printf '开启（详细）' )"
             else
                 exit 1
             fi ;;
    logs)    shift; sd_do_logs "${1:-i}" "${2:-60}" ;;
    mount)   sd_mount_overrides ;;
    umount)  sd_umount_overrides purge ;;
    overrides)
             shift
             case "${1:-}" in
                 on|1)
                     sd_state_set overrides_off 0 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     # 用户明确表达过意图，升级时按标记判断，不再靠 defrev 猜
                     sd_state_set overrides_manual 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     rm -f "$SD_BUILT" 2>/dev/null
                     sd_build_overrides
                     sd_mount_overrides
                     echo "配置改写 -> 开启（温度伪装不受影响）" ;;
                 off|0)
                     sd_state_set overrides_off 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     sd_state_set overrides_manual 1 || { echo "写入 state.conf 失败" >&2; exit 1; }
                     sd_umount_overrides
                     # 镜像与清单一起清掉：留着会让 NoMount 下次开机继续挂旧产物。
                     rm -rf "$SD_OVERRIDES" "$SD_NM_ROOT" 2>/dev/null
                     rm -f "$SD_BUILT" "$SD_NM_LIST" 2>/dev/null
                     echo "配置改写 -> 关闭（已卸覆盖层；温度伪装照常工作）" ;;
                 *)  echo "用法: overrides on|off"; exit 1 ;;
             esac ;;
    reboot-safe)
        printf '0\n' >"$SD_DATA/boot.count"
        rm -f "$SD_RUN/mw.hold" "$SD_RUN/mw.state" 2>/dev/null
        if [ -f "$SD_DATA/phase.pfs" ]; then
            _pfs_tmp="$SD_DATA/phase.pfs.t.$$"
            if sed 's/step=safe-mode/step=reset/' "$SD_DATA/phase.pfs" >"$_pfs_tmp" 2>/dev/null && [ -s "$_pfs_tmp" ]; then
                mv -f "$_pfs_tmp" "$SD_DATA/phase.pfs" 2>/dev/null
            fi
            rm -f "$_pfs_tmp" 2>/dev/null
        fi
        sd_umount_overrides
        sd_build_overrides
        sd_mount_overrides
        sd_info cmd "已退出安全模式并重新挂载"
        echo "已退出安全模式并重新挂载" ;;
    rebuild)
        sd_umount_overrides
        rm -f "$SD_BUILT"
        sd_build_overrides
        sd_mount_overrides ;;
    reset)
        sd_daemon_stop
        sd_spoof_clear
        sd_shell_emul 0
        sd_scr_release
        sd_unlock_restore
        sd_uf_release "恢复初始状态"
        sd_hz_restore
        sd_umount_overrides purge
        printf '0\n' 2>/dev/null >"$SD_DATA/boot.count"
        rm -f "$SD_STATE" "$SD_DATA/ufcs.unit" "$SD_DATA/cur.unit" "$SD_RUN/ovp.hold" 2>/dev/null
        sd_info cmd "已恢复初始状态"
        echo "已恢复初始状态，建议重启" ;;
    "")
        sd_do_status
        echo
        echo "配置请打开模块的 WebUI（管理器里点模块 → 打开）。"
        echo "命令行：sh action.sh <命令>，全部命令见 sh action.sh help"
        ;;
    menu)    [ -t 0 ] && sd_menu || {
        echo "当前环境没有终端，交互菜单不可用。"
        echo "请用 WebUI，或 sh action.sh <命令> 直接设置。"
        exit 1
    } ;;
    help)
        sd_usage
        ;;
    *)
        echo "未知命令: $1"
        echo
        sd_usage
        exit 1 ;;
esac

_rc=$?
case "$_CMD" in
    temp|shell|core|noncore|base|batt|cutoff|unlock|ufcs|level|hz|hzguard)
        sd_ensure_daemon >/dev/null 2>&1
        sd_daemon_kick ;;
esac
case "$_CMD" in
    temp|shell|core|noncore|base|batt|cutoff|unlock|level|hz|hzguard|overrides|\
    mount|umount|rebuild|reboot-safe|reset)
        [ "$_rc" = "0" ] && sd_sync_desc ;;
esac
exit "$_rc"
