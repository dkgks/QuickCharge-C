/*
 * qcmon — Quick Charge 守护进程（C 版）
 *
 * GPLv3 开源免费
 *
 * 与 lib/qc.sh 的 sd_daemon 一一对应，覆盖同样的热路径：
 *   温区扫描 → 屏幕状态 → 电流墙 → 亮屏快充 → 伪装补齐 → 电池伪装
 *   → 温度模式（壳温动态上报 / 仅充电 / 关闭）
 *   → 遥测 → 高刷补写 → 描述同步
 *
 * 状态文件名、日志格式、节点单位判定与 shell 版完全一致，两版可以互换，
 * WebUI 与 action.sh 不需要区分当前跑的是哪一个。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>
#include <errno.h>
#include <signal.h>
#include <time.h>
#include <ctype.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/types.h>
#include <sys/wait.h>

/* 版本号由 build-qcmon.sh 从 module.prop 注入，手改源码不会再和包版本脱节 */
#ifndef QC_VER
#define QC_VER "dev"
#endif
#define VER QC_VER

#define MAXZ 192
#define MAXLINE 512
#define MAXPATH 256

/* 侵入作用域。shell 版没有单独的 shell 作用域：壳温走 emul_temp，不走 bind mount */
enum { SC_CORE = 1, SC_NONCORE, SC_BATT };

/* 温区分类，与 sd_zone_class 一一对应 */
enum { C_OTHER = 0, C_BATTERY, C_SHELL, C_CORE, C_BOARD };

static const char *CLS_NAME[] = { "other", "battery", "shell", "core", "board" };

/* 电压红线阈值：单芯 mV */
#define OVP_WARN_DEF 4575
#define OVP_HARD     4610
#define OVP_RELEASE  4200

typedef struct {
    char path[MAXPATH];
    char type[64];
    int cls;
} zone_t;

static zone_t g_z[MAXZ];
static int g_zn = 0;
static int g_scanned = 0;
static int g_temp_fail = 0;

#define MAXSH 32
static int g_sh_idx[MAXSH];
static int g_sh_n = 0;
static int g_sh_scanned = 0;

/* 配置，键名与 state.conf 相同 */
/* 电压红线阈值：单芯 mV */
#define OVP_WARN_DEF 4575
#define OVP_HARD     4610
#define OVP_RELEASE  4200

typedef struct {
    char temp_mode[16];
    int shell_temp;      /* 0=off */
    int core_temp;
    int noncore_temp;
    int batt_spoof;      /* 0=off */
    int batt_stop;       /* 36-50，默认 44（手动电池伪装真温熔断线，禁 0） */
    int batt_stop_chg;   /* 36-50，默认 40（充电自动电池伪装真温熔断线，禁 0） */
    int tick;
    int chg_unlock;       /* 1=压 0 解除 HAL 阶梯限流 */
    int log_level;
    char hz[8];          /* "off" 或数值 */
    int hz_hard;
    char hz_prev_mcfr[16];
    char cells_mode[8];
    int hot_cutoff;      /* 0=off, 42-55 */
    int ufcs_auto;       /* 1=auto(default), 0=off */
    int ufcs_mv;         /* 4000-4600 */
    int ufcs_t;          /* 36-55 */
    int ovp_guard;       /* 1=电压红线开启 */
    int ovp_mv;          /* 软线阈值，单芯 mV (4300-4650) */
} conf_t;

static conf_t g_c;

static char g_data[MAXPATH] = "/data/adb/quickcharge";
static char g_adb[128] = "/data/adb";   /* 元模块目录的父路径，测试可用 SD_ADB 覆盖 */
static char g_state[300];
static char g_log[320];
static char g_log_old[320];
static char g_run[300];
static char g_moddir[MAXPATH] = "";
static char g_service_sh[MAXPATH + 16] = "";
static int g_had_service_sh = 0;
static char g_sys[128] = "";       /* 测试用：把 / 换成别的根，真机留空 */

static char g_ps[MAXPATH];
static char g_therm[MAXPATH];
static char g_zone_pref[64] = "thermal_zone";
static char g_bl[MAXPATH];
static char g_fb[MAXPATH];
static char g_oplus[MAXPATH];
static char g_oplus_usb[MAXPATH];
static char g_votable[MAXPATH];
static char g_oplus_mms[MAXPATH];
static char g_shellproc[MAXPATH];

/* 运行时状态文件，命名与 shell 版一致 */
static char g_scr_orig[320], g_scr_way[320], g_scr_fail[320], g_scr_bad[320], g_fcc_norm[320], g_fcc_node[320];
static char g_unlock_orig[320];
static char g_uf_lease[320], g_uf_hold[320], g_uf_cool[320], g_uf_soft[320], g_uf_state[320];
static char g_uf_unit[320], g_cur_unit[320], g_ovp_hold[320];
static char g_spoof_flag[320];
static char g_sensor[320];
static char g_hb[320];
static char g_shell_fmt_path[320];
static char g_shell_state_path[320];

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_reload = 0;

static int g_screen_on = 1;
static int g_screen_n = 0;
static char g_bl_list[16][MAXPATH];
static int g_bl_cnt = -1;
static int g_bl_tries = 0;
static char g_fb_path[MAXPATH] = "";
static int g_fb_tries = 0;

static char g_plat[8] = "";
static int g_tick_n = 0;

/* 遥测字段（对应 shell 的 _sd_last_cur 等） */
static char g_tl_real[24] = "";
static char g_tl_lim[16] = "";
static char g_tl_zone[64] = "";
static char g_tl_out[16] = "";
static int g_emul_ok = -1;

/* 上次成功应用的 core / noncore 目标，-1 表示未应用 */
static int g_core_last = -1, g_nc_last = -1;

/* 域不残留：上次伪装目标值，用来判断"这一轮要不要重做" */
static int g_spoof_val[5] = { 0, 0, 0, 0, 0 };
static int g_spoof_ok[5] = { 0, 0, 0, 0, 0 };
static int g_spoof_force = 0;

/* 电池伪装 */
static int g_batt_sp_on = 0;
static int g_batt_sp_last = 0;
static int g_charge_batt_sp = 0;
static int g_charge_batt_hot = 0;
static int g_batt_sp_hot = 0;
static int g_charge_batt_unreadable = 0;
static int g_batt_sp_unreadable = 0;

/* 亮屏快充 */
static int g_scr_on = 0;
static char g_scr_way_s[16] = "";
static int g_scr_cur = 0;          /* 接管时 FCC 节点实读值，只用于日志 */
static char g_scr_node[64] = "";

/* 高刷 */
static int g_hz_bad = 0;

/* 日志轮转计数 */
static int g_log_rot = 0;

/* ------------------------------------------------------------------ 基础 */

static void on_term(int s) { (void)s; g_stop = 1; }
static void on_usr1(int s) { (void)s; g_reload = 1; }

/* 清理/退出恢复会回写 module.prop 描述，先声明 */
static void sync_desc(void);
/* 壳温写入带缓存，模式切换时要能重置 */
static void shell_emul_reset(void);
/* cool_down 记日志要读电池电流，定义在快照段 */
static long chg_current(void);
static long uf_now_s(void);
static long batt_pwr_w(void);
static void uf_release(const char *reason);
static void uf_tick(void);

/* 静态二进制拿不到 Android 的时区库（没有 /usr/share/zoneinfo），
 * localtime_r 会直接落到 UTC，日志比本地时间早 8 小时，和脚本打的行对不上。
 * 启动时问一次 busybox 的日期偏移，拼成 POSIX TZ 串（+0800 → "XXX-8"），
 * 这种写法不依赖 tzdata。 */
static void tz_init(void)
{
    /* service.sh 一定跑在正常环境里，date 拿得到偏移；先认它导出的 SD_TZ，
     * 免得静态二进制里 popen 找不到 sh / date 时整份日志退回 UTC。 */
    const char *env = getenv("SD_TZ");
    char b[16] = {0};
    FILE *f = NULL;
    if (env && (env[0] == '+' || env[0] == '-')) {
        snprintf(b, sizeof b, "%s", env);
    } else {
        f = popen("/system/bin/date +%z 2>/dev/null", "r");
        if (!f) f = popen("date +%z 2>/dev/null", "r");
        if (!f) return;
        if (!fgets(b, sizeof b, f) || !(b[0] == '+' || b[0] == '-')) {
            pclose(f);
            return;
        }
    }
    if (isdigit((unsigned char)b[1]) && isdigit((unsigned char)b[2]) &&
        isdigit((unsigned char)b[3]) && isdigit((unsigned char)b[4])) {
        int hh = (b[1] - '0') * 10 + (b[2] - '0');
        int mm = (b[3] - '0') * 10 + (b[4] - '0');
        if (hh <= 14 && mm < 60) {
            char tz[32];
            /* POSIX 的符号与直觉相反：TZ="XXX-8" 表示 UTC+8 */
            snprintf(tz, sizeof tz, "XXX%c%d:%02d", b[0] == '-' ? '+' : '-', hh, mm);
            setenv("TZ", tz, 1);
            tzset();
        }
    }
    if (f) pclose(f);
}

static void ts_str(char *out, size_t n)
{
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    strftime(out, n, "%m-%d %H:%M:%S", &tm);
}

/* 拼一个以 g_sys 为根的绝对路径 */
static const char *rp(const char *rel, char *out, size_t n)
{
    snprintf(out, n, "%s%s", g_sys, rel);
    return out;
}

/* 读一行，去掉首尾空白与 CR。成功返回 0。 */
static int read_line(const char *path, char *buf, size_t n)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t r = read(fd, buf, n - 1);
    close(fd);
    if (r <= 0) return -1;
    buf[r] = 0;
    char *p = buf;
    while (*p == ' ' || *p == '\t') p++;
    char *e = p + strlen(p);
    while (e > p && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) e--;
    *e = 0;
    if (p != buf) memmove(buf, p, strlen(p) + 1);
    return buf[0] ? 0 : -1;
}

static int read_int(const char *path, int *out)
{
    char b[64];
    if (read_line(path, b, sizeof b) < 0) return -1;
    char *end = NULL;
    long v = strtol(b, &end, 10);
    if (end == b) return -1;
    *out = (int)v;
    return 0;
}

static int write_str(const char *path, const char *s)
{
    int fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_TRUNC, 0644);
    if (fd < 0) return -1;
    size_t len = strlen(s);
    ssize_t w = write(fd, s, len);
    close(fd);
    return (w == (ssize_t)len) ? 0 : -1;
}

static void log_msg(const char *lvl, const char *tag, const char *fmt, ...)
{
    char t[32], msg[400], line[512];
    va_list ap;
    const char *l = "I";
    int need = 1;

    /* 与 shell 版一致：0 关（只留 E）/ 1 事件 / 2 现场 / 3 逐轮 / 4 调试。
     * 以前 I 级不看级别，log_level=0 也照样写，用户关了日志还在长。 */
    if (lvl && lvl[0] == 'W') { l = "W"; need = 1; }
    else if (lvl && lvl[0] == 'E') { l = "E"; need = 0; }
    else if (lvl && lvl[0] == 'D') { l = "D"; need = 3; }
    else { l = "I"; need = 1; }
    if (g_c.log_level < need) return;

    ts_str(t, sizeof t);
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    snprintf(line, sizeof line, "%s %s [%s] %s\n", t, l, tag, msg);

    int fd = open(g_log, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) return;
    if (write(fd, line, strlen(line)) < 0) { /* 日志写失败不影响守护 */ }
    close(fd);

    /* 与 shell 版一致：每 64 条看一次体积，超过 512KB 轮转一次 */
    g_log_rot++;
    if ((g_log_rot & 63) == 0) {
        struct stat st;
        if (stat(g_log, &st) == 0 && st.st_size > 524288) rename(g_log, g_log_old);
    }
}

static void mkdir_p(const char *p)
{
    char tmp[300];
    snprintf(tmp, sizeof tmp, "%s", p);
    for (char *s = tmp + 1; *s; s++) {
        if (*s == '/') { *s = 0; mkdir(tmp, 0755); *s = '/'; }
    }
    mkdir(tmp, 0755);
}

static int up_ticks(void)
{
    char p[MAXPATH], b[64];
    if (read_line(rp("/proc/uptime", p, sizeof p), b, sizeof b) >= 0) return atoi(b);
    if (read_line("/proc/uptime", b, sizeof b) >= 0) return atoi(b);
    return (int)time(NULL);
}

/* ------------------------------------------------------------------ 配置 */

static void conf_defaults(void)
{
    memset(&g_c, 0, sizeof g_c);
    snprintf(g_c.temp_mode, sizeof g_c.temp_mode, "off");
    snprintf(g_c.hz, sizeof g_c.hz, "off");
    snprintf(g_c.cells_mode, sizeof g_c.cells_mode, "auto");
    g_c.shell_temp = 30;   /* 与 shell 侧 sd_shell_target 的缺省一致 */
    g_c.batt_stop = 44;
    g_c.batt_stop_chg = 40;
    g_c.tick = 15;
    g_c.chg_unlock = 0;
    /* 默认详细级（与两态开关对齐）：0 仅留 E，2 开启详细日志 */
    g_c.log_level = 2;
    g_c.ufcs_auto = 1;
    g_c.ufcs_mv = 4400;
    g_c.ufcs_t = 42;
    g_c.ovp_guard = 1;
    g_c.ovp_mv = OVP_WARN_DEF;
}

static int parse_i(const char *v, int def)
{
    if (!v || !*v) return def;
    if (!strcmp(v, "off")) return 0;
    char *e = NULL;
    long n = strtol(v, &e, 10);
    if (e == v) return def;
    return (int)n;
}

/* 只读 state.conf 里仍在用的键，删掉的键（wall/aggr/curr_max 等）出现也不认 */
static void conf_load(void)
{
    /* 先回到默认值，再按文件覆盖：state.conf 被删时不能沿用内存里的旧配置。 */
    conf_defaults();
    FILE *f = fopen(g_state, "r");
    if (!f) return;
    char line[MAXLINE];
    while (fgets(line, sizeof line, f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == '\n' || !*p) continue;
        char *eq = strchr(p, '=');
        if (!eq) continue;
        *eq = 0;
        char *k = p, *v = eq + 1;
        char *e = v + strlen(v);
        while (e > v && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;

        if (!strcmp(k, "temp_mode")) snprintf(g_c.temp_mode, sizeof g_c.temp_mode, "%s", v);
        else if (!strcmp(k, "shell_temp")) g_c.shell_temp = parse_i(v, 30);
        else if (!strcmp(k, "core_temp")) g_c.core_temp = parse_i(v, 0);
        else if (!strcmp(k, "noncore_temp")) g_c.noncore_temp = parse_i(v, 0);
        else if (!strcmp(k, "batt_spoof")) g_c.batt_spoof = parse_i(v, 0);
        else if (!strcmp(k, "batt_stop")) g_c.batt_stop = parse_i(v, 44);
        else if (!strcmp(k, "batt_stop_chg")) g_c.batt_stop_chg = parse_i(v, 40);
        else if (!strcmp(k, "tick")) g_c.tick = parse_i(v, 15);
        else if (!strcmp(k, "chg_unlock")) g_c.chg_unlock = parse_i(v, 0);
        else if (!strcmp(k, "log_level")) g_c.log_level = parse_i(v, 2);
        else if (!strcmp(k, "hz")) snprintf(g_c.hz, sizeof g_c.hz, "%s", v);
        else if (!strcmp(k, "hz_hard")) g_c.hz_hard = parse_i(v, 0);
        else if (!strcmp(k, "hz_prev_mcfr")) snprintf(g_c.hz_prev_mcfr, sizeof g_c.hz_prev_mcfr, "%s", v);
        else if (!strcmp(k, "cells_mode")) snprintf(g_c.cells_mode, sizeof g_c.cells_mode, "%s", v);
        else if (!strcmp(k, "hot_cutoff")) g_c.hot_cutoff = parse_i(v, 0);
        else if (!strcmp(k, "ufcs_auto")) g_c.ufcs_auto = parse_i(v, 1);
        else if (!strcmp(k, "ufcs_mv")) g_c.ufcs_mv = parse_i(v, 4400);
        else if (!strcmp(k, "ufcs_t")) g_c.ufcs_t = parse_i(v, 42);
        else if (!strcmp(k, "ovp_guard")) g_c.ovp_guard = parse_i(v, 1);
        else if (!strcmp(k, "ovp_mv")) g_c.ovp_mv = parse_i(v, OVP_WARN_DEF);
    }
    fclose(f);

    /* 与 shell 版 _sd_clamp 的兜底值保持一致 */
    if (g_c.tick < 5 || g_c.tick > 300) g_c.tick = 15;
    if (g_c.shell_temp < 20 || g_c.shell_temp > 33) g_c.shell_temp = 30;
    if (g_c.batt_stop < 36 || g_c.batt_stop > 50) g_c.batt_stop = 44;
    if (g_c.batt_stop_chg < 36 || g_c.batt_stop_chg > 50) g_c.batt_stop_chg = 40;
    g_c.log_level = (g_c.log_level == 0) ? 0 : 2;
    if (g_c.hot_cutoff && (g_c.hot_cutoff < 42 || g_c.hot_cutoff > 55)) g_c.hot_cutoff = 0;
    g_c.ufcs_auto = (g_c.ufcs_auto == 0) ? 0 : 1;
    if (g_c.ufcs_mv < 4000 || g_c.ufcs_mv > 4600) g_c.ufcs_mv = 4400;
    if (g_c.ufcs_t < 36 || g_c.ufcs_t > 55) g_c.ufcs_t = 42;
    g_c.ovp_guard = (g_c.ovp_guard == 0) ? 0 : 1;
    if (g_c.ovp_mv < 4300 || g_c.ovp_mv > 4650) g_c.ovp_mv = OVP_WARN_DEF;
    if (g_c.temp_mode[0] == 0) snprintf(g_c.temp_mode, sizeof g_c.temp_mode, "off");
    /* dyn 是旧键值，等价 static */
    if (!strcmp(g_c.temp_mode, "dyn")) snprintf(g_c.temp_mode, sizeof g_c.temp_mode, "static");
}

/* 只改一行，其余保留。用于 batt_spoof 自行关闭等场景 */
static int state_set(const char *k, const char *v)
{
    char tmp[340], lk[320], pidf[340];
    struct stat sb;
    size_t cap = 8192;
    int locked = 0, rc = -1;
    char *buf = NULL, *out = NULL;

    /* 按现有文件大小动态分配，避免 state.conf 超 8KB 静默截断 */
    if (stat(g_state, &sb) == 0 && sb.st_size > 0) cap = (size_t)sb.st_size + 4096;
    if (cap < 8192) cap = 8192;
    if (cap > 262144) cap = 262144;
    buf = malloc(cap);
    out = malloc(cap);
    if (!buf || !out) { free(buf); free(out); return -1; }

    snprintf(lk, sizeof lk, "%s/.state.lock", g_data);
    snprintf(pidf, sizeof pidf, "%s/pid", lk);
    for (int i = 0; i <= 40; i++) {
        if (mkdir(lk, 0755) == 0) {
            char pb[32];
            snprintf(pb, sizeof pb, "%d\n", (int)getpid());
            write_str(pidf, pb);
            locked = 1;
            break;
        }
        if (errno != EEXIST) break;

        char pb[32] = "";
        int pid = 0;
        if (read_line(pidf, pb, sizeof pb) == 0) {
            char *end = NULL;
            long pv = strtol(pb, &end, 10);
            if (end != pb && *end == 0 && pv > 1) pid = (int)pv;
        }
        if (pid > 1) {
            if (kill((pid_t)pid, 0) != 0 && errno == ESRCH) {
                unlink(pidf);
                rmdir(lk);
                continue;
            }
        } else if (i >= 30) {
            /* TOCTOU grace: .state.lock/pid 为空或缺失超过 30 轮才判死锁回收 */
            unlink(pidf);
            rmdir(lk);
            continue;
        }
        if (i < 40) {
            struct timespec ts = { 0, 50000000L }; /* 50ms */
            nanosleep(&ts, NULL);
        }
    }
    if (!locked) {
        log_msg("W", "state", "状态锁获取失败，本次写入丢弃: %s=%s", k, v);
        free(buf);
        free(out);
        return -1;
    }

    int fd = open(g_state, O_RDONLY | O_CLOEXEC);
    ssize_t r = 0;
    if (fd >= 0) {
        r = read(fd, buf, cap - 1);
        close(fd);
        if (r < 0) r = 0;
    }
    buf[r] = 0;

    size_t o = 0;
    int found = 0;
    char *p = buf;
    while (*p) {
        char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) + 1 : strlen(p);
        char tmpk[64];
        size_t kl = 0;
        while (kl < len && kl < sizeof tmpk - 1 && p[kl] != '=') kl++;
        memcpy(tmpk, p, kl);
        tmpk[kl] = 0;
        int w = (kl < len && !strcmp(tmpk, k));
        if (w) {
            int n = snprintf(out + o, cap - o, "%s=%s\n", k, v);
            if (n < 0 || (size_t)n >= cap - o) goto done;
            o += (size_t)n;
            found = 1;
        } else {
            if (len >= cap - o) goto done;
            memcpy(out + o, p, len);
            o += len;
        }
        if (!nl) break;
        p = nl + 1;
    }
    if (!found) {
        int n = snprintf(out + o, cap - o, "%s=%s\n", k, v);
        if (n < 0 || (size_t)n >= cap - o) goto done;
        o += (size_t)n;
    }
    out[o] = 0;

    snprintf(tmp, sizeof tmp, "%s.t.%d", g_state, (int)getpid());
    if (write_str(tmp, out) < 0) goto done;
    if (rename(tmp, g_state) < 0) { unlink(tmp); goto done; }
    rc = 0;
done:
    free(buf);
    free(out);
    if (locked) {
        char pb[32] = "";
        int own = 0;
        if (read_line(pidf, pb, sizeof pb) < 0 || !pb[0]) own = 1;
        else if (atoi(pb) == (int)getpid()) own = 1;
        if (own) {
            unlink(pidf);
            rmdir(lk);
        }
    }
    return rc;
}

/* ------------------------------------------------------------------ 温区 */

/* 与 sd_zone_is_not_temp 一致：这些不是温度节点 */
static int is_not_temp(const char *t)
{
    if (!t || !*t) return 0;
    if (strstr(t, "hw-trip") || strstr(t, "hw_trip")) return 1;
    if (strstr(t, "bcl-lvl") || strstr(t, "bcl_lvl")) return 1;
    if (strstr(t, "ibat-lvl") || strstr(t, "ibat_lvl")) return 1;
    if (!strncmp(t, "vbat", 4) || !strncmp(t, "vbatt", 5)) return 1;
    return 0;
}

/* 与 sd_zone_is_hot_load 一致：充电器/无线/功放这类热点，不参与伪装 */
static int is_hot_load(const char *t)
{
    if (!t || !*t) return 0;
    size_t n = strlen(t);
    if (n >= 2 && !strcmp(t + n - 2, "pa")) return 1;
    if (n >= 3 && !strcmp(t + n - 3, "_pa")) return 1;
    if (strstr(t, "wifi") || strstr(t, "wlan")) return 1;
    if (strstr(t, "mtktswmt") || strstr(t, "mtktsbtsmdpa")) return 1;
    return 0;
}

static int cls_of(const char *t)
{
    if (!t || !*t) return C_OTHER;
    if (is_not_temp(t)) return C_OTHER;
    if (strstr(t, "batt") || strstr(t, "Batt")) return C_BATTERY;
    if (strstr(t, "shell") || strstr(t, "Shell") || strstr(t, "back") ||
        strstr(t, "case") || strstr(t, "skin") || strstr(t, "cover") ||
        strstr(t, "frame")) return C_SHELL;
    if (strstr(t, "cpu") || strstr(t, "CPU") || strstr(t, "cpullc") ||
        strstr(t, "cpuss") || strstr(t, "gpu") || strstr(t, "GPU") ||
        strstr(t, "ddr") || strstr(t, "mtktsap") || strstr(t, "mtktsabb") ||
        strstr(t, "tzts") || strstr(t, "tsen_max") || strstr(t, "soc") ||
        strstr(t, "Soc") || !strncmp(t, "ap", 2) || strstr(t, "ap0")) return C_CORE;
    /* wifi_pa / pa_therm 这类：shell 侧 sd_zone_class 有 `*_pa` 规则判 board，
     * 这里一直漏着，落到 C_OTHER，于是 noncore 伪装会把 PA 温度也钉死。
     * 放在 core 之后 —— cpu_pa 先被上面命中，仍按 core 处理（与 shell 一致）。 */
    {
        size_t n = strlen(t);
        if (n >= 3 && !strcmp(t + n - 3, "_pa")) return C_BOARD;
    }
    if (strstr(t, "xo-therm") || strstr(t, "xtherm") || strstr(t, "pmic") ||
        strstr(t, "charger") || strstr(t, "board") || strstr(t, "sys-therm") ||
        strstr(t, "mtktspa") || strstr(t, "mtktswmt") || strstr(t, "mtktsbtsmdpa") ||
        !strcmp(t, "pa") || strstr(t, "pm") ) {
        /* pm 开头的 *_tz 也要算 board，但不能把 "pmic" 之外的杂项吞掉 */
        if (!strcmp(t, "pa") || strstr(t, "therm") || strstr(t, "pmic") ||
            strstr(t, "charger") || strstr(t, "board") || strstr(t, "mtkts") ||
            strstr(t, "pm8") || strstr(t, "pmr") || strstr(t, "pm5") ||
            strstr(t, "pm6") || strstr(t, "pm7")) return C_BOARD;
    }
    return C_OTHER;
}

/* 伪装作用域，与 sd_zone_in_scope 一致 */
static int in_scope(const char *t, int scope)
{
    if (is_not_temp(t)) return 0;
    int c = cls_of(t);
    switch (scope) {
        case SC_CORE:
            return c == C_CORE;
        case SC_BATT:
            return c == C_BATTERY && !is_hot_load(t);
        case SC_NONCORE:
            if (c == C_CORE || c == C_SHELL) return 0;
            if (c == C_BATTERY || c == C_BOARD) return 0;
            if (is_hot_load(t)) return 0;
            return 1;
        default:
            return 0;
    }
}

/* core 无候选时的兜底：与 _sd_spoof_fallback_ok 一致 */
static int fallback_ok(const char *t)
{
    if (is_not_temp(t)) return 0;
    int c = cls_of(t);
    if (c == C_BATTERY || c == C_BOARD || c == C_SHELL) return 0;
    if (is_hot_load(t)) return 0;
    return 1;
}

/* 温度归一：>=2000 毫度、>=150 十分之一度、其余摄氏度；负数与 >150 视为无效 */
static int temp_norm(const char *s)
{
    char t[32];
    size_t i = 0;
    if (!s || !*s) return -1000;
    while (s[i] && i < sizeof t - 1) { t[i] = s[i]; i++; }
    t[i] = 0;
    char *dot = strchr(t, '.');
    if (dot) *dot = 0;
    if (!t[0]) return -1000;
    for (char *p = t; *p; p++)
        if (*p < '0' || *p > '9') return -1000;
    long v = atol(t);
    if (v >= 2000) v /= 1000;
    else if (v >= 150) v /= 10;
    if (v > 150) return -1000;
    return (int)v;
}

static int zone_temp(const zone_t *z)
{
    char b[MAXPATH + 8], v[64];
    snprintf(b, sizeof b, "%s/temp", z->path);
    if (read_line(b, v, sizeof v) < 0) return -1000;
    return temp_norm(v);
}

/* 写伪装时按当前读数推断单位，与 sd_zone_temp_unit 一致 */
static int zone_unit(const char *zp)
{
    char b[MAXPATH + 8], v[64];
    snprintf(b, sizeof b, "%s/temp", zp);
    if (read_line(b, v, sizeof v) < 0) return 0;   /* 毫度 */
    char *dot = strchr(v, '.');
    if (dot) *dot = 0;
    long n = atol(v);
    if (n >= 2000) return 0;
    if (n >= 150) return 1;
    return 2;
}

static void zones_scan(void)
{
    g_zn = 0;
    g_temp_fail = 0;
    g_sh_scanned = 0;
    DIR *d = opendir(g_therm);
    if (!d) { g_scanned = 1; return; }
    struct dirent *de;
    while ((de = readdir(d)) && g_zn < MAXZ) {
        if (strncmp(de->d_name, g_zone_pref, strlen(g_zone_pref))) continue;
        zone_t *z = &g_z[g_zn];
        snprintf(z->path, sizeof z->path, "%s/%s", g_therm, de->d_name);
        char tp[MAXPATH + 8];
        snprintf(tp, sizeof tp, "%s/type", z->path);
        if (read_line(tp, z->type, sizeof z->type) < 0) continue;
        z->cls = cls_of(z->type);
        g_zn++;
    }
    closedir(d);
    g_scanned = 1;
    g_spoof_force = 1;   /* 重扫后节点可能变了，伪装必须重做一遍 */
    log_msg("D", "scan", "温区 %d 个", g_zn);
}

/* ------------------------------------------------------------------ 电池 */

static const char *PS_NODES[] = { "battery", "mtk-battery", "mtk-gauge", "bms", NULL };

static int ps_attr(const char *attr, char *out, size_t n)
{
    for (int i = 0; PS_NODES[i]; i++) {
        char p[MAXPATH + 96];
        snprintf(p, sizeof p, "%s/%s/%s", g_ps, PS_NODES[i], attr);
        if (read_line(p, out, n) == 0) return 0;
    }
    return -1;
}

static int batt_status(char *out, size_t n)
{
    if (ps_attr("status", out, n) == 0) return 0;
    snprintf(out, n, "Unknown");
    return -1;
}

/* 与 sd_batt_temp_v 一致：四个 temp 节点，再退到 uevent 的 POWER_SUPPLY_TEMP= / TEMP= */
static int batt_temp_ps(void)
{
    char b[128], p[MAXPATH + 96];
    for (int i = 0; PS_NODES[i]; i++) {
        snprintf(p, sizeof p, "%s/%s/temp", g_ps, PS_NODES[i]);
        if (read_line(p, b, sizeof b) < 0) continue;
        int v = temp_norm(b);
        if (v >= 10 && v <= 120) return v;
    }
    for (int i = 0; PS_NODES[i]; i++) {
        snprintf(p, sizeof p, "%s/%s/uevent", g_ps, PS_NODES[i]);
        FILE *f = fopen(p, "r");
        if (!f) continue;
        while (fgets(b, sizeof b, f)) {
            char *e = b + strlen(b);
            while (e > b && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;
            const char *val = NULL;
            if (!strncmp(b, "POWER_SUPPLY_TEMP=", 18)) val = b + 18;
            else if (!strncmp(b, "TEMP=", 5)) val = b + 5;
            if (val) {
                int v = temp_norm(val);
                if (v >= 10 && v <= 120) { fclose(f); return v; }
            }
        }
        fclose(f);
    }
    return -1000;
}/* ------------------------------------------------------------------ 哨兵 */

/* 电池类温区分三档：0 = 电芯本体，1 = 其它 batt*，2 = 连接器/充电侧。
 * 一加/OPPO 上 batt-therm 挂在电池连接器旁，比电芯 NTC 高 8~12℃，
 * 直接当电池用会让 real 虚高、壳温目标算高，还容易顶到系统温度墙。 */
static int batt_rank(const char *t)
{
    if (!t || !*t) return 9;
    if (strstr(t, "therm") || strstr(t, "conn") || strstr(t, "chg")) return 2;
    if (!strcasecmp(t, "battery") || !strcasecmp(t, "batt")) return 0;
    return 1;
}

static int pick_batt_zone(int *zi)
{
    int best = -1, bestr = 9;
    for (int i = 0; i < g_zn; i++) {
        if (g_z[i].cls != C_BATTERY) continue;
        if (is_hot_load(g_z[i].type)) continue;
        if (zone_temp(&g_z[i]) < -100) continue;
        int r = batt_rank(g_z[i].type);
        if (r < bestr) { bestr = r; best = i; if (r == 0) break; }
    }
    if (best < 0) return -1;
    *zi = best;
    return 0;
}

/* 1 = 本次 real 取自电量计（温区判为连接器侧或温区不可用），遥测里的 zone 要跟着改 */
static int g_batt_ps;

/* 与 sd_batt_best_v 一致：温区值与电量计值都在合理区间时优先温区，
 * 但温区明显高于电量计（连接器侧）时改用电量计。 */
static int batt_best(int zi, int *out)
{
    int zv = -1000, pv = -1000;
    g_batt_ps = 0;
    if (zi >= 0) {
        zv = zone_temp(&g_z[zi]);
        if (zv < 8 || zv > 90) zv = -1000;
    }
    pv = batt_temp_ps();
    if (pv >= 5 && pv <= 80) { /* keep */ } else pv = -1000;

    if (zv > -100 && pv > -100) {
        if (batt_rank(g_z[zi].type) > 0 && zv - pv > 8) { g_batt_ps = 1; *out = pv; return 0; }
        *out = zv;
        return 0;
    }
    if (zv > -100) { *out = zv; return 0; }
    if (pv > -100) { g_batt_ps = 1; *out = pv; return 0; }
    return -1;
}

static int pick_sentinel(int *zi, int *cls_out)
{
    static const int PASSES[] = { C_BATTERY, C_BOARD, C_OTHER, -1 };
    for (int p = 0; PASSES[p] >= 0; p++) {
        for (int i = 0; i < g_zn; i++) {
            if (g_z[i].cls != PASSES[p]) continue;
            if (is_hot_load(g_z[i].type)) continue;
            if (zone_temp(&g_z[i]) < -100) continue;
            *zi = i;
            if (cls_out) *cls_out = g_z[i].cls;
            return 0;
        }
    }
    /* 最后一轮：热点也认，总比没有哨兵强 */
    for (int i = 0; i < g_zn; i++) {
        if (!is_hot_load(g_z[i].type)) continue;
        if (g_z[i].cls == C_CORE || g_z[i].cls == C_SHELL) continue;
        if (zone_temp(&g_z[i]) < -100) continue;
        *zi = i;
        if (cls_out) *cls_out = g_z[i].cls;
        return 0;
    }
    return -1;
}

static int batt_spoof_on(void)
{
    return g_batt_sp_on || (g_c.batt_spoof >= 20 && g_c.batt_spoof <= 45);
}

static char g_spoof_dir[MAXPATH] = "/dev/qc";

static int zone_is_spoofed(const char *base)
{
    if (!base || !base[0]) return 0;
    char p[MAXPATH + 64];
    const char *env = getenv("SD_SPOOF_DIR");
    if (env && *env) {
        snprintf(p, sizeof p, "%s/%s.temp", env, base);
        if (access(p, F_OK) == 0) return 1;
    }
    snprintf(p, sizeof p, "%s/%s.temp", g_spoof_dir, base);
    if (access(p, F_OK) == 0) return 1;
    snprintf(p, sizeof p, "%s/%s.temp", g_run, base);
    return access(p, F_OK) == 0;
}

static int zone_real_saved(const char *base, int *out)
{
    if (!base || !base[0] || !zone_is_spoofed(base)) return -1;
    char rf[MAXPATH + 64];
    snprintf(rf, sizeof rf, "%s/%s.real", g_run, base);
    int v = 0;
    if (read_int(rf, &v) == 0 && v >= -40 && v <= 150) {
        *out = v;
        return 0;
    }
    return -1;
}

/* 哨兵温度：电池伪装开着时必须读电量计；其他温区被 bind 挂载后优先读挂前缓存的真实温度 */
static int sentinel_temp(int zi, int *out)
{
    if (zi < 0) return -1;
    const char *base = strrchr(g_z[zi].path, '/');
    base = base ? base + 1 : g_z[zi].path;
    if (g_z[zi].cls == C_BATTERY) {
        if (batt_spoof_on() || zone_is_spoofed(base)) {
            int v = batt_temp_ps();
            if (v > -100) { *out = v; return 0; }
            if (zone_real_saved(base, &v) == 0) { *out = v; return 0; }
        }
        return batt_best(zi, out);
    }
    int rv = 0;
    if (zone_real_saved(base, &rv) == 0) { *out = rv; return 0; }
    int v = zone_temp(&g_z[zi]);
    if (v < -100) return -1;
    *out = v;
    return 0;
}

/* ------------------------------------------------------------------ 伪装 */

/* 确保伪装落点可用；返回实际目录 */
static const char *spoof_dir(void)
{
    const char *env = getenv("SD_SPOOF_DIR");
    if (env && *env) {
        mkdir_p(env);
        chmod(env, 0700);
        if (access(env, W_OK) == 0) return env;
    }
    mkdir_p(g_spoof_dir);
    chmod(g_spoof_dir, 0700);
    if (access(g_spoof_dir, W_OK) == 0) return g_spoof_dir;
    return g_run;
}

static int spoof_one(zone_t *z, int celsius)
{
    int unit = zone_unit(z->path);
    int ms = unit == 1 ? celsius * 10 : (unit == 2 ? celsius : celsius * 1000);

    const char *base = strrchr(z->path, '/');
    base = base ? base + 1 : z->path;
    if (!zone_is_spoofed(base)) {
        int rv = zone_temp(z);
        if (rv >= -40 && rv <= 150) {
            char rf[MAXPATH + 64], rbody[24];
            snprintf(rf, sizeof rf, "%s/%s.real", g_run, base);
            snprintf(rbody, sizeof rbody, "%d\n", rv);
            write_str(rf, rbody);
        }
    }

    char target[MAXPATH + 8];
    snprintf(target, sizeof target, "%s/temp", z->path);
    umount2(target, MNT_DETACH);

    const char *sd = spoof_dir();

    char tf[MAXPATH + 64], body[24];
    snprintf(body, sizeof body, "%d\n", ms);
    snprintf(tf, sizeof tf, "%s/%s.temp", sd, base);
    if (write_str(tf, body) < 0) {
        snprintf(tf, sizeof tf, "%s/%s.temp", g_run, base);
        if (write_str(tf, body) < 0) return -1;
    }
    chmod(tf, 0644);
    if (mount(tf, target, NULL, MS_BIND, NULL) < 0) return -1;
    return 0;
}

/* core 分类完全没命中时（部分机型的 type 名不规范），放宽到"非电池/非板级/非壳温" */
static int scope_fallback(int scope, int sent)
{
    if (scope != SC_CORE) return 0;
    for (int i = 0; i < g_zn; i++) {
        if (i == sent) continue;
        if (in_scope(g_z[i].type, SC_CORE)) return 0;
    }
    return 1;
}

/* 作用域内是否全已达到目标值（稳态下就不用反复 umount/mount） */
static int spoof_satisfied(int scope, int celsius, int *total)
{
    int ok = 0, need = 0, sent = -1;
    pick_sentinel(&sent, NULL);
    int fallback = scope_fallback(scope, sent);
    for (int i = 0; i < g_zn; i++) {
        zone_t *z = &g_z[i];
        if (scope != SC_BATT && i == sent) continue;
        int in = in_scope(z->type, scope);
        if (!in && fallback && fallback_ok(z->type)) in = 1;
        if (!in) continue;
        int t = zone_temp(z);
        if (t < -100) continue;
        need++;
        if (t == celsius) ok++;
    }
    if (total) *total = need;
    return need > 0 && ok == need;
}

static void spoof_unlink_zone(const char *zpath)
{
    const char *base = strrchr(zpath, '/');
    base = base ? base + 1 : zpath;
    if (!base[0]) return;
    char f[MAXPATH + 64];
    snprintf(f, sizeof f, "%s/%s.temp", g_run, base);
    unlink(f);
    snprintf(f, sizeof f, "%s/%s.real", g_run, base);
    unlink(f);
    snprintf(f, sizeof f, "%s/%s.temp", g_spoof_dir, base);
    unlink(f);
    const char *env = getenv("SD_SPOOF_DIR");
    if (env && *env) {
        snprintf(f, sizeof f, "%s/%s.temp", env, base);
        unlink(f);
    }
}

static int spoof_in_list(const char list[][MAXPATH], int ln, const char *path)
{
    for (int i = 0; i < ln; i++) {
        if (!strcmp(list[i], path)) return 1;
    }
    return 0;
}

static int spoof_apply(int scope, int celsius, int quiet)
{
    if (celsius < 20 || celsius > 100) {
        log_msg("E", "thermal", "伪温度超出合理范围(20-100℃): %d", celsius);
        return -1;
    }
    if (scope == SC_BATT && celsius > 45) {
        log_msg("E", "thermal", "电池伪装上限 45℃: %d", celsius);
        return -1;
    }
    if (g_zn == 0) zones_scan();

    int total = 0;
    if (!g_spoof_force && g_spoof_ok[scope] && g_spoof_val[scope] == celsius &&
        spoof_satisfied(scope, celsius, &total)) {
        return 0;
    }

    const char *sn = scope == SC_CORE ? "core" : (scope == SC_NONCORE ? "noncore" : "batt");
    char lf[320];
    snprintf(lf, sizeof lf, "%s/spoof.%s.list", g_run, sn);

    char prev_list[MAXZ][MAXPATH];
    int prev_ln = 0;
    {
        FILE *pf = fopen(lf, "r");
        if (pf) {
            char line[MAXPATH + 16];
            while (fgets(line, sizeof line, pf) && prev_ln < MAXZ) {
                char *p = line;
                while (*p == ' ' || *p == '\t') p++;
                char *e = p + strlen(p);
                while (e > p && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;
                if (*p) snprintf(prev_list[prev_ln++], MAXPATH, "%s", p);
            }
            fclose(pf);
        }
    }

    int prev = g_spoof_val[scope] ? g_spoof_val[scope] : -1;
    int sent = -1;
    pick_sentinel(&sent, NULL);
    int fallback = scope_fallback(scope, sent);

    char bound[MAXZ][MAXPATH];
    int bn = 0;
    int hit = 0, fail = 0;
    for (int i = 0; i < g_zn; i++) {
        zone_t *z = &g_z[i];
        if (scope != SC_BATT && i == sent) continue;
        int in = in_scope(z->type, scope);
        if (!in && fallback && fallback_ok(z->type)) in = 1;
        if (!in) continue;
        int t = zone_temp(z);
        if (t < -100) continue;
        if (t == celsius) {
            hit++;
            if (spoof_in_list(prev_list, prev_ln, z->path) && bn < MAXZ)
                snprintf(bound[bn++], MAXPATH, "%s", z->path);
            continue;
        }
        if (spoof_one(z, celsius) == 0) {
            hit++;
            if (bn < MAXZ) snprintf(bound[bn++], MAXPATH, "%s", z->path);
        } else {
            fail++;
        }
    }

    if (bn > 0) {
        FILE *wf = fopen(lf, "w");
        if (wf) {
            for (int i = 0; i < bn; i++) fprintf(wf, "%s\n", bound[i]);
            fclose(wf);
        }
    } else {
        unlink(lf);
    }

    if (hit > 0) {
        g_spoof_val[scope] = celsius;
        g_spoof_ok[scope] = 1;
        /* 只有目标值变了才打日志，否则每轮刷屏 */
        if (!quiet || prev != celsius)
            log_msg("I", "thermal", "伪装 %s → %d℃，命中 %d，失败 %d", sn, celsius, hit, fail);
    } else {
        g_spoof_ok[scope] = 0;
        g_spoof_val[scope] = celsius;   /* 记住这次尝试，下一轮同值不再重复告警 */
        if (prev != celsius)
            log_msg("W", "thermal", "伪装 %s → %d℃ 未命中任何节点（失败 %d）", sn, celsius, fail);
    }
    g_spoof_force = 0;
    return hit > 0 ? 0 : -1;
}

static void spoof_clear(void)
{
    static const char *scopes[] = { "core", "noncore", "batt", NULL };
    for (int i = 0; i < g_zn; i++) {
        char p[MAXPATH + 8];
        snprintf(p, sizeof p, "%s/temp", g_z[i].path);
        umount2(p, MNT_DETACH);
        spoof_unlink_zone(g_z[i].path);
    }
    for (int i = 0; scopes[i]; i++) {
        char lf[320];
        snprintf(lf, sizeof lf, "%s/spoof.%s.list", g_run, scopes[i]);
        FILE *f = fopen(lf, "r");
        if (f) {
            char line[MAXPATH + 16];
            while (fgets(line, sizeof line, f)) {
                char *p = line;
                while (*p == ' ' || *p == '\t') p++;
                char *e = p + strlen(p);
                while (e > p && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;
                if (!*p) continue;
                char mp[MAXPATH + 8];
                snprintf(mp, sizeof mp, "%s/temp", p);
                umount2(mp, MNT_DETACH);
                spoof_unlink_zone(p);
            }
            fclose(f);
        }
        unlink(lf);
    }
    for (int s = 0; s < 5; s++) { g_spoof_ok[s] = 0; g_spoof_val[s] = 0; }
}

static void spoof_clear_scope(int scope)
{
    const char *sn = scope == SC_CORE ? "core" : (scope == SC_NONCORE ? "noncore" : "batt");
    char lf[320];
    snprintf(lf, sizeof lf, "%s/spoof.%s.list", g_run, sn);

    char done[MAXZ][MAXPATH];
    int dn = 0, n = 0;

    FILE *f = fopen(lf, "r");
    if (f) {
        char line[MAXPATH + 16];
        while (fgets(line, sizeof line, f)) {
            char *p = line;
            while (*p == ' ' || *p == '\t') p++;
            char *e = p + strlen(p);
            while (e > p && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;
            if (!*p) continue;
            if (spoof_in_list(done, dn, p)) continue;
            if (dn < MAXZ) snprintf(done[dn++], MAXPATH, "%s", p);
            char mp[MAXPATH + 8];
            snprintf(mp, sizeof mp, "%s/temp", p);
            if (umount2(mp, MNT_DETACH) == 0) n++;
            spoof_unlink_zone(p);
        }
        fclose(f);
    }

    for (int i = 0; i < g_zn; i++) {
        if (!in_scope(g_z[i].type, scope)) continue;
        if (spoof_in_list(done, dn, g_z[i].path)) continue;
        if (dn < MAXZ) snprintf(done[dn++], MAXPATH, "%s", g_z[i].path);
        char mp[MAXPATH + 8];
        snprintf(mp, sizeof mp, "%s/temp", g_z[i].path);
        if (umount2(mp, MNT_DETACH) == 0) n++;
        spoof_unlink_zone(g_z[i].path);
    }
    unlink(lf);
    g_spoof_ok[scope] = 0;
    g_spoof_val[scope] = 0;
    if (n > 0) log_msg("I", "thermal", "撤销 %s 伪装，解除 %d 个节点", sn, n);
}

/* ------------------------------------------------------------------ 壳温模拟 */

static int g_emul_last = -1;
static int g_sh_last_ok = -1;
static int g_sh_ok = 0;
static int g_sh_miss = 0;
static int g_sh_max = -1000;
static int g_sh_bound = 0;
static char g_sh_why[24] = "off";
static char g_shell_fmt[16] = "none";

static int is_shell_type(const char *t)
{
    if (!t || !*t) return 0;
    if (is_not_temp(t)) return 0;
    return strcasestr(t, "shell") != NULL;
}

static void shell_scan(void)
{
    if (g_sh_scanned) return;
    if (!g_scanned) zones_scan();
    g_sh_n = 0;
    for (int i = 0; i < g_zn && g_sh_n < MAXSH; i++) {
        if (is_shell_type(g_z[i].type))
            g_sh_idx[g_sh_n++] = i;
    }
    g_sh_scanned = 1;
}

/* 电压红线阈值：单芯 mV */
#define OVP_WARN_DEF 4575
#define OVP_HARD     4610
#define OVP_RELEASE  4200

typedef struct {
    int n;
    int max;
    int avg;
    int front;
    int back;
    int frame;
} shell_reads_t;

static int shell_reads(shell_reads_t *r)
{
    memset(r, 0, sizeof *r);
    r->max = -1000;
    r->front = -1000;
    r->back = -1000;
    r->frame = -1000;
    shell_scan();
    long sum = 0;
    for (int i = 0; i < g_sh_n; i++) {
        zone_t *z = &g_z[g_sh_idx[i]];
        int v = zone_temp(z);
        if (v < -100) continue;
        r->n++;
        sum += v;
        if (v > r->max) r->max = v;
        if (strcasestr(z->type, "front")) r->front = v;
        if (strcasestr(z->type, "back"))  r->back = v;
        if (strcasestr(z->type, "frame")) r->frame = v;
    }
    if (r->n == 0) return -1;
    r->avg = (int)(sum / r->n);
    return 0;
}

static int shell_proc_temp(int *out_c)
{
    FILE *f = fopen(g_shellproc, "r");
    if (!f) return -1;
    char line[256];
    int found = 0, mx = -1000;
    while (fgets(line, sizeof line, f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        char *e = p + strlen(p);
        while (e > p && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;
        if (!*p) continue;

        const char *val = p;
        char *col = strrchr(p, ':');
        if (col) {
            val = col + 1;
            while (*val == ' ' || *val == '\t') val++;
        } else {
            char *sp = NULL;
            for (char *q = p; *q; q++) {
                if (*q == ' ' || *q == '\t') sp = q;
            }
            if (sp) val = sp + 1;
        }
        int v = temp_norm(val);
        if (v < 1 || v > 150) continue;
        if (!found || v > mx) mx = v;
        found = 1;
    }
    fclose(f);
    if (!found) return -1;
    if (out_c) *out_c = mx;
    return 0;
}

static int shell_verify(int want, int *max_out)
{
    shell_reads_t r;
    int has_z = (shell_reads(&r) == 0);
    int pt = -1000;
    int has_p = (shell_proc_temp(&pt) == 0);
    if (!has_z && !has_p) {
        if (max_out) *max_out = -1000;
        return -1;
    }
    int mx = has_z ? r.max : pt;
    if (has_p && pt > mx) mx = pt;
    if (max_out) *max_out = mx;
    if (has_z) {
        int diff = r.max - want;
        if (diff < 0) diff = -diff;
        if (diff > 2) return -1;
    }
    if (has_p) {
        int diff = pt - want;
        if (diff < 0) diff = -diff;
        if (diff > 2) return -1;
    }
    return 0;
}

static const char *shell_fmt_canon(const char *s)
{
    if (!strcmp(s, "idx")) return "idx";
    if (!strcmp(s, "name")) return "name";
    if (!strcmp(s, "plain")) return "plain";
    if (!strcmp(s, "none")) return "none";
    return NULL;
}

static int shell_fmt_detect(char *out, size_t n)
{
    char b[128];
    if (read_line(g_shell_fmt_path, b, sizeof b) == 0) {
        char *sp = b;
        while (*sp && !isspace((unsigned char)*sp)) sp++;
        *sp = 0;
        const char *cf = shell_fmt_canon(b);
        if (cf) {
            snprintf(g_shell_fmt, sizeof g_shell_fmt, "%s", cf);
            if (out && n) snprintf(out, n, "%s", g_shell_fmt);
            return 0;
        }
    }

    if (access(g_shellproc, F_OK) != 0) {
        snprintf(g_shell_fmt, sizeof g_shell_fmt, "none");
        if (out && n) snprintf(out, n, "%s", g_shell_fmt);
        return -1;
    }

    const char *fmt = "none";
    FILE *f = fopen(g_shellproc, "r");
    if (f) {
        char line[256] = "";
        if (fgets(line, sizeof line, f)) {
            char *e = line + strlen(line);
            while (e > line && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
            if (line[0]) {
                if (strchr(line, ':')) {
                    fmt = "name";
                } else {
                    int has_d1 = 0, has_sp = 0, has_d2 = 0;
                    for (const char *p = line; *p; p++) {
                        unsigned char c = (unsigned char)*p;
                        if (isdigit(c)) {
                            if (!has_d1) has_d1 = 1;
                            else if (has_sp) { has_d2 = 1; break; }
                        } else if (has_d1 && isspace(c)) {
                            has_sp = 1;
                        }
                    }
                    if (has_d2) fmt = "idx";
                    else if (has_d1) fmt = "plain";
                    else fmt = "none";
                }
            }
        }
        fclose(f);
    }

    snprintf(g_shell_fmt, sizeof g_shell_fmt, "%s", fmt);
    {
        char fb[24];
        snprintf(fb, sizeof fb, "%s\n", g_shell_fmt);
        write_str(g_shell_fmt_path, fb);
    }
    if (out && n) snprintf(out, n, "%s", g_shell_fmt);
    return 0;
}

static int shell_proc_write_fmt(const char *fmt, int ms)
{
    int ps = 0;
    if (!strcmp(fmt, "name")) {
        static const char *names[] = { "shell_front", "shell_frame", "shell_back", NULL };
        for (int i = 0; names[i]; i++) {
            char b[48];
            snprintf(b, sizeof b, "%s:%d\n", names[i], ms);
            if (write_str(g_shellproc, b) == 0) ps = 1;
        }
    } else if (!strcmp(fmt, "plain")) {
        char b[32];
        snprintf(b, sizeof b, "%d\n", ms);
        if (write_str(g_shellproc, b) == 0) ps = 1;
    } else {
        for (int t = 0; t <= 9; t++) {
            char b[32];
            snprintf(b, sizeof b, "%d %d\n", t, ms);
            if (write_str(g_shellproc, b) == 0) ps = 1;
        }
    }
    return ps;
}

static int shell_proc_write(int ms)
{
    if (ms <= 0) return 0;
    if (access(g_shellproc, F_OK) != 0) return 0;
    char fmt[16];
    shell_fmt_detect(fmt, sizeof fmt);
    if (access(g_shellproc, W_OK) != 0) return 0;

    int want = ms / 1000;
    int ps = shell_proc_write_fmt(fmt, ms);
    int pt = -1000, prev_pt = -1000;
    int have_pt = (shell_proc_temp(&pt) == 0);
    if (have_pt) prev_pt = pt;
    int diff = have_pt ? (pt - want) : 0;
    if (diff < 0) diff = -diff;
    if (ps && (!have_pt || diff <= 2)) return 1;

    const char *alts[2];
    if (!strcmp(fmt, "plain")) { alts[0] = "idx";  alts[1] = "name"; }
    else if (!strcmp(fmt, "name")) { alts[0] = "idx";  alts[1] = "plain"; }
    else { alts[0] = "name"; alts[1] = "plain"; }

    for (int i = 0; i < 2; i++) {
        const char *alt = alts[i];
        int aps = shell_proc_write_fmt(alt, ms);
        if (!aps) continue;
        ps = 1;
        int apt = -1000;
        int ahave = (shell_proc_temp(&apt) == 0);
        int ad = ahave ? (apt - want) : 0;
        if (ad < 0) ad = -ad;
        if (!ahave || ad <= 2) {
            snprintf(g_shell_fmt, sizeof g_shell_fmt, "%s", alt);
            {
                char fb[24];
                snprintf(fb, sizeof fb, "%s\n", g_shell_fmt);
                write_str(g_shell_fmt_path, fb);
            }
            if (have_pt) {
                log_msg("I", "thermal", "/proc/shell-temp 格式 %s 写入未生效(回读 %d℃)，自动切换为 %s",
                        fmt, prev_pt, g_shell_fmt);
            } else {
                log_msg("I", "thermal", "/proc/shell-temp 格式 %s 写入被拒，自动切换为 %s",
                        fmt, g_shell_fmt);
            }
            return 1;
        }
    }
    return ps;
}

static void shell_state_write(int ok, const char *why, int max_t)
{
    char line[160], max_s[16];
    if (max_t > -100) snprintf(max_s, sizeof max_s, "%d", max_t);
    else snprintf(max_s, sizeof max_s, "-");
    snprintf(line, sizeof line, "ok=%d why=%s fmt=%s up=%d max=%s\n",
             ok ? 1 : 0, why && *why ? why : "-",
             g_shell_fmt[0] ? g_shell_fmt : "none",
             up_ticks(), max_s);
    write_str(g_shell_state_path, line);
}

static int shell_state_read(int *ok_out, char *why_out, size_t wn, int *max_out)
{
    if (ok_out) *ok_out = 0;
    if (why_out && wn) snprintf(why_out, wn, "-");
    if (max_out) *max_out = -1000;

    char line[256];
    if (read_line(g_shell_state_path, line, sizeof line) < 0) return -1;

    int ok = 0, st_up = -1, max_t = -1000;
    char why[32] = "-";
    char *save = NULL;
    for (char *tok = strtok_r(line, " \t", &save); tok; tok = strtok_r(NULL, " \t", &save)) {
        if (!strncmp(tok, "ok=", 3)) ok = atoi(tok + 3);
        else if (!strncmp(tok, "why=", 4)) snprintf(why, sizeof why, "%.31s", tok + 4);
        else if (!strncmp(tok, "up=", 3)) st_up = atoi(tok + 3);
        else if (!strncmp(tok, "max=", 4)) {
            if (strcmp(tok + 4, "-") != 0) max_t = atoi(tok + 4);
        }
    }
    int now_up = up_ticks();
    if (now_up > 0 && st_up >= 0 && st_up > now_up)
        return -1;
    if (ok_out) *ok_out = ok;
    if (why_out && wn) snprintf(why_out, wn, "%s", why);
    if (max_out) *max_out = max_t;
    return 0;
}

static void shell_unbind(void)
{
    if (!g_sh_bound) return;
    shell_scan();
    for (int i = 0; i < g_sh_n; i++) {
        char target[MAXPATH + 32];
        snprintf(target, sizeof target, "%s/temp", g_z[g_sh_idx[i]].path);
        umount2(target, MNT_DETACH);
    }
    g_sh_bound = 0;
}

static int shell_bind(int celsius)
{
    const char *sb = getenv("SD_SHELL_BIND");
    if (!sb || strcmp(sb, "1") != 0) return 0;
    shell_scan();
    int ok = 0;
    for (int i = 0; i < g_sh_n; i++) {
        if (spoof_one(&g_z[g_sh_idx[i]], celsius) == 0) ok++;
    }
    if (ok > 0) g_sh_bound = 1;
    return ok;
}

static void shell_emul_reset(void)
{
    g_emul_last = -1;
    g_sh_last_ok = -1;
}

static int shell_apply(int celsius)
{
    if (celsius != 0 && (celsius < 20 || celsius > 100)) {
        log_msg("E", "thermal", "壳温超出合理范围(20-100℃): %d，忽略", celsius);
        return -1;
    }

    if (celsius == 0 && g_emul_last == 0 && g_sh_last_ok == 1) return 0;
    if (celsius != 0 && celsius == g_emul_last && g_sh_last_ok == 1) {
        int max_t = -1000;
        if (shell_verify(celsius, &max_t) == 0) {
            g_sh_ok = 1;
            g_sh_max = max_t;
            snprintf(g_sh_why, sizeof g_sh_why, "ok");
            shell_state_write(1, "ok", max_t);
            return 0;
        }
    }

    g_emul_last = celsius;
    shell_scan();
    shell_fmt_detect(NULL, 0);

    if (celsius == 0) {
        int n = 0;
        for (int i = 0; i < g_sh_n; i++) {
            char p[MAXPATH + 32];
            snprintf(p, sizeof p, "%s/emul_temp", g_z[g_sh_idx[i]].path);
            if (access(p, W_OK) != 0) continue;
            if (write_str(p, "0\n") == 0) n++;
        }
        shell_unbind();
        g_sh_ok = 1;
        g_sh_last_ok = 1;
        g_sh_miss = 0;
        snprintf(g_sh_why, sizeof g_sh_why, "off");
        {
            shell_reads_t sr;
            g_sh_max = (shell_reads(&sr) == 0) ? sr.max : -1000;
        }
        shell_state_write(1, "off", g_sh_max);
        log_msg("D", "thermal", "关闭壳温模拟：emul_temp 归零(%d)，shell-temp 交还驱动", n);
        return 0;
    }

    int ms = celsius * 1000, n = 0, ps = 0;
    for (int i = 0; i < g_sh_n; i++) {
        char p[MAXPATH + 32];
        snprintf(p, sizeof p, "%s/emul_temp", g_z[g_sh_idx[i]].path);
        if (access(p, W_OK) != 0) continue;
        char b[24];
        snprintf(b, sizeof b, "%d\n", ms);
        if (write_str(p, b) == 0) n++;
    }
    /* /proc/shell-temp 没有「写 0 = 关闭模拟」的语义：写 0 会被读成 0℃，
     * 插电头几秒进低温保护（锁 5V/500mA）。仅 celsius != 0 时按探测格式写入。 */
    if (access(g_shellproc, F_OK) == 0) {
        ps = shell_proc_write(ms);
    }

    if (n == 0 && ps == 0) {
        int has_proc = (access(g_shellproc, F_OK) == 0);
        int wz = shell_bind(celsius);
        int max_t = -1000;
        int vok = (wz > 0 && shell_verify(celsius, &max_t) == 0);
        if (g_sh_n == 0 && !has_proc) snprintf(g_sh_why, sizeof g_sh_why, "no_node");
        else if (wz > 0) snprintf(g_sh_why, sizeof g_sh_why, "bind_only");
        else snprintf(g_sh_why, sizeof g_sh_why, "write_fail");
        if (max_t <= -100) {
            shell_reads_t sr;
            if (shell_reads(&sr) == 0) max_t = sr.max;
        }
        g_sh_max = max_t;
        g_sh_ok = vok ? 1 : 0;
        g_sh_last_ok = g_sh_ok;
        shell_state_write(g_sh_ok, g_sh_why, g_sh_max);
        log_msg("W", "thermal", "壳温主路径写不进（zone=%d shell-temp=%s）：%s",
                g_sh_n, has_proc ? "yes" : "no", g_sh_why);
        return -1;
    }

    int max_t = -1000;
    if (shell_verify(celsius, &max_t) == 0) {
        g_sh_ok = 1;
        g_sh_miss = 0;
        g_sh_max = max_t;
        snprintf(g_sh_why, sizeof g_sh_why, "ok");
        g_sh_last_ok = 1;
        shell_state_write(1, "ok", max_t);
        log_msg("D", "thermal", "壳温 %d℃ 生效（emul=%d proc=%d 回读=%d）",
                celsius, n, ps, max_t);
    } else {
        g_sh_miss++;
        g_sh_ok = 0;
        g_sh_max = max_t;
        snprintf(g_sh_why, sizeof g_sh_why, "no_effect");
        g_sh_last_ok = 0;
        shell_state_write(0, "no_effect", max_t);
        if (g_sh_miss <= 1 || g_sh_miss % 20 == 0) {
            if (max_t > -100)
                log_msg("W", "thermal", "壳温写了但没压住：目标 %d℃，回读 %d℃（emul=%d proc=%d，第 %d 次）",
                        celsius, max_t, n, ps, g_sh_miss);
            else
                log_msg("W", "thermal", "壳温写了但没压住：目标 %d℃，回读 -（emul=%d proc=%d，第 %d 次）",
                        celsius, n, ps, g_sh_miss);
        }
    }
    return 0;
}

static void shell_emul(int celsius)
{
    g_emul_ok = (shell_apply(celsius) == 0 && g_sh_ok == 1) ? 1 : 0;
}

/* ------------------------------------------------------------------ 电流墙 */

/* 候选表：基础 17 个（含 ColorOS bcc/normal_current_now）+ MTK 5 个 = 22。 */
#define MAXCURR 32
static char g_curr_nodes[MAXCURR][MAXPATH];
static int g_curr_n = 0;
static int g_curr_ex = -1;      /* 上一次数到的存在个数，-1 = 还没数过 */
static char g_curr_plat[16];    /* 建表时的平台判定；other/空 = 这张表可能是早产的 */

static void plat_resolve(void)
{
    /* mtk/qcom 认出来就定死；other 多半是启动早期 getprop 还没就绪，不缓存，
     * 与 shell 侧统一给 300 秒时间窗（400 次保护上限）。 */
    static int tries = 0;
    static time_t t0 = 0;
    if (g_plat[0] && strcmp(g_plat, "other")) return;
    if (!t0) t0 = time(NULL);
    if (time(NULL) - t0 >= 300) return;
    if (tries >= 400) return;
    tries++;
    char b[128] = "";
    FILE *p = popen("getprop ro.soc.manufacturer 2>/dev/null", "r");
    if (p) { if (fgets(b, sizeof b, p)) {} pclose(p); }
    if (strcasestr(b, "MediaTek") || strcasestr(b, "MTK")) { snprintf(g_plat, sizeof g_plat, "mtk"); return; }
    if (strcasestr(b, "Qualcomm") || strcasestr(b, "QTI") || strcasestr(b, "QCOM")) { snprintf(g_plat, sizeof g_plat, "qcom"); return; }

    char bp[64] = "", hw[64] = "", sm[64] = "", all[196] = "";
    p = popen("getprop ro.board.platform 2>/dev/null", "r");
    if (p) { if (fgets(bp, sizeof bp, p)) bp[strcspn(bp, "\r\n")] = 0; pclose(p); }
    p = popen("getprop ro.hardware 2>/dev/null", "r");
    if (p) { if (fgets(hw, sizeof hw, p)) hw[strcspn(hw, "\r\n")] = 0; pclose(p); }
    p = popen("getprop ro.soc.model 2>/dev/null", "r");
    if (p) { if (fgets(sm, sizeof sm, p)) sm[strcspn(sm, "\r\n")] = 0; pclose(p); }
    snprintf(all, sizeof all, "%s %s %s", bp, hw, sm);

    if (strcasestr(all, "mtk") || strstr(all, "mt2") || strstr(all, "mt6") ||
        strstr(all, "mt8") || strstr(all, "mt9") || strstr(all, "MT6") || strstr(all, "MT8"))
        snprintf(g_plat, sizeof g_plat, "mtk");
    else if (strcasestr(all, "qcom") || strcasestr(all, "sm") || strcasestr(all, "msm") ||
             strcasestr(all, "kona") || strcasestr(all, "taro") || strcasestr(all, "kalama") ||
             strcasestr(all, "crow") || strcasestr(all, "pineapple") || strcasestr(all, "sun") ||
             strcasestr(all, "canoe") || strcasestr(all, "cliffs") || strcasestr(all, "volcano") ||
             strcasestr(all, "lanai") || strcasestr(all, "alor"))
        snprintf(g_plat, sizeof g_plat, "qcom");
    else snprintf(g_plat, sizeof g_plat, "other");
}

/* 节点顺序与 _sd_curr_prepare 一致 */
static void curr_prepare(void)
{
    plat_resolve();
    /* 平台从 other 认对之后要重算：表只填一次，第一次填在启动早期会漏掉 MTK
     * 那 5 个节点，之后认对也不补 —— 与 shell 侧一致。 */
    if (g_curr_n && strcmp(g_curr_plat, g_plat) && strcmp(g_plat, "other")) {
        if (!g_curr_plat[0] || !strcmp(g_curr_plat, "other")) {
            g_curr_n = 0;
            log_msg("I", "charge", "平台已认对（%s），候选表按新平台重算", g_plat);
        }
    }
    if (g_curr_n) return;
    const char *base[] = {
        "battery/constant_charge_current_max",
        "battery/constant_charge_current",
        "battery/current_max",
        "battery/bcc_current",
        "battery/bcc_max",
        "battery/charge_control_limit",
        "main/constant_charge_current_max",
        "bms/current_max",
        "usb/current_max",
        NULL
    };
    for (int i = 0; base[i] && g_curr_n < MAXCURR - 12; i++)
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s/%s", g_ps, base[i]);
    {
        char p[MAXPATH];
        snprintf(p, sizeof p, "%s/chg_current_max", g_oplus);
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s", p);
        snprintf(p, sizeof p, "%s/current_max", g_oplus);
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s", p);
        snprintf(p, sizeof p, "%s/bcc_current", g_oplus);
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s", p);
        snprintf(p, sizeof p, "%s/bcc_max", g_oplus);
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s", p);
        snprintf(p, sizeof p, "%s/normal_current_now", g_oplus);
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s", p);
        /* 与 shell 的候选表同序：oplus_chg 走 class 链接与 virtual 实名两条路径 */
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH,
                 "/sys/devices/virtual/oplus_chg/battery/chg_current_max");
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH,
                 "/sys/devices/virtual/oplus_chg/battery/current_max");
        snprintf(g_curr_nodes[g_curr_n++], MAXPATH,
                 "/sys/devices/virtual/oplus_chg/battery/bcc_current");
    }
    snprintf(g_curr_plat, sizeof g_curr_plat, "%s", g_plat);
    if (!strcmp(g_plat, "mtk")) {
        const char *mtk[] = {
            "battery/input_current_limit",
            "charger/current_max",
            "mtk-master-charger/current_max",
            "mtk-slave-charger/current_max",
            "mtk-battery/current_max",
            NULL
        };
        for (int i = 0; mtk[i] && g_curr_n < MAXCURR; i++)
            snprintf(g_curr_nodes[g_curr_n++], MAXPATH, "%s/%s", g_ps, mtk[i]);
    }
}

/* 候选里真正存在的有几个。启动早期 sysfs 没就绪时是 0，但下一次调用会重新数
 * —— 不存在「缓存空结果」这回事，缓存的是候选路径本身。 */
static int curr_existing(void)
{
    int n = 0;
    for (int i = 0; i < g_curr_n; i++)
        if (access(g_curr_nodes[i], F_OK) == 0) n++;
    return n;
}

static void curr_report(char *out, size_t n)
{
    size_t o = 0, sl = strlen(g_sys);
    out[0] = 0;
    for (int i = 0; i < g_curr_n && o + 64 < n; i++) {
        if (access(g_curr_nodes[i], F_OK) != 0) continue;
        const char *pp = g_curr_nodes[i];
        if (sl && !strncmp(pp, g_sys, sl)) pp += sl;
        char val[24] = "?";
        read_line(g_curr_nodes[i], val, sizeof val);
        val[strcspn(val, "\r\n")] = 0;
        int w = snprintf(out + o, n - o, "%s%s=%s", o ? " " : "", pp, val[0] ? val : "?");
        if (w < 0 || (size_t)w >= n - o) break;
        o += (size_t)w;
    }
    if (!o) snprintf(out, n, "无命中");
}

/* ------------------------------------------------------------------ 亮屏快充 */

static int scr_node_bad(const char *path)
{
    FILE *f = fopen(g_scr_bad, "r");
    if (!f) return 0;
    char line[MAXPATH + 16];
    int found = 0;
    while (fgets(line, sizeof line, f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (line[0] && !strcmp(line, path)) { found = 1; break; }
    }
    fclose(f);
    return found;
}

static void scr_mark_bad(const char *path)
{
    if (scr_node_bad(path)) return;
    FILE *f = fopen(g_scr_bad, "a");
    if (f) { fprintf(f, "%s\n", path); fclose(f); }
}

static int scr_node(char *out, size_t n)
{
    const char *rel[] = {
        "/sys/module/oplus_chg/parameters/ignore_screen_state",
        "/sys/module/oplus_chg_v2/parameters/ignore_screen_state",
        "/sys/module/oplus_charge/parameters/ignore_screen_state",
        "/sys/module/oplus_chg/parameters/chg_ignore_screen_state",
        NULL
    };
    for (int i = 0; rel[i]; i++) {
        char p[MAXPATH];
        if (access(rp(rel[i], p, sizeof p), F_OK) == 0) { snprintf(out, n, "%s", p); return 0; }
    }
    return -1;
}

/* 输入侧节点：写它等于改 USB 端口/协议能力，会打断 PD/VOOC 协商。
 * 与 shell 的 sd_scr_is_input 对齐；宁可判「本机不支持」也不碰。 */
static int scr_is_input(const char *p)
{
    return strstr(p, "/usb/") || strstr(p, "/charger/") ||
           strstr(p, "/pc_port/") || strstr(p, "/wireless/") ||
           strstr(p, "input_current_limit");
}

/* 优先级：电池侧 FCC → 电池侧 current_max → 欧加 chg_current_max →
 * ColorOS bcc_current / bcc_max → charge_control_limit → normal_current_now（偏读数，沉底兜底）。 */
static int scr_fcc_node(char *out, size_t n)
{
    curr_prepare();
    const char *pref[] = { "constant_charge_current_max", "battery/current_max",
                           "chg_current_max", "bcc_current", "bcc_max",
                           "charge_control_limit", "normal_current_now", NULL };
    for (int p = 0; pref[p]; p++) {
        for (int i = 0; i < g_curr_n; i++) {
            if (!strstr(g_curr_nodes[i], pref[p])) continue;
            if (scr_is_input(g_curr_nodes[i])) continue;
            if (scr_node_bad(g_curr_nodes[i])) continue;
            if (access(g_curr_nodes[i], F_OK) == 0) { snprintf(out, n, "%s", g_curr_nodes[i]); return 0; }
        }
    }
    for (int i = 0; i < g_curr_n; i++) {
        const char *q = g_curr_nodes[i];
        if (scr_is_input(q) || scr_node_bad(q)) continue;
        size_t l = strlen(q);
        /* 长度要按整段后缀算："/current_max" 是 12 字节，"/constant_charge_current" 是 24 */
        if ((l > 12 && !strcmp(q + l - 12, "/current_max")) ||
            (l > 24 && !strcmp(q + l - 24, "/constant_charge_current"))) {
            if (access(q, F_OK) == 0) { snprintf(out, n, "%s", q); return 0; }
        }
    }
    return -1;
}

static int scr_is_ma_node(const char *p)
{
    return strstr(p, "bcc_current") || strstr(p, "bcc_max") ||
           strstr(p, "normal_current_now") || strstr(p, "step_charging_current") ||
           strstr(p, "chg_current_max") || strstr(p, "input_current_limit") ||
           strstr(p, "/charger/current_max") || strstr(p, "/oplus_chg/");
}

static int scr_read_ma(const char *path, int *ma)
{
    int v;
    if (read_int(path, &v) < 0) return -1;
    if (v < 0) return -1;
    if (v > 50000 || (!scr_is_ma_node(path) && strstr(path, "/power_supply/"))) {
        *ma = v / 1000;
    } else {
        *ma = v;
    }
    return 0;
}

/* 记下息屏（或亮屏 ≥2.5A 实快充）时的正常 FCC，作为亮屏接管的目标 */
static void scr_learn(int min_ma)
{
    char fcc[MAXPATH];
    int v = 0;
    if (scr_fcc_node(fcc, sizeof fcc) < 0) return;
    if (scr_read_ma(fcc, &v) < 0) return;
    if (v < min_ma) return;
    if (v > 12000) v = 12000;

    char nprev[MAXPATH] = "";
    if (read_line(g_fcc_node, nprev, sizeof nprev) < 0 || strcmp(nprev, fcc) != 0) {
        unlink(g_fcc_norm);
        char nb[MAXPATH + 2];
        snprintf(nb, sizeof nb, "%s\n", fcc);
        write_str(g_fcc_node, nb);
    }

    int old = 0;
    char b[32];
    if (read_line(g_fcc_norm, b, sizeof b) == 0) old = atoi(b);
    if (v > old) {
        snprintf(b, sizeof b, "%d\n", v);
        write_str(g_fcc_norm, b);
    }
}

/* 0=有目标 2=还没基准 */
static int scr_target(int *tgt)
{
    char b[32];
    if (read_line(g_fcc_norm, b, sizeof b) < 0) return 2;
    int n = atoi(b);
    if (n <= 0) return 2;
    if (n > 12000) n = 12000;
    /* 不看电池温度：亮屏就按息屏学到的峰值顶回去 */
    *tgt = n;
    return *tgt >= 500 ? 0 : 2;
}

static void scr_release_ex(int force)
{
    /* 退出（拔线/关模式）时按原值还原。
     * 电流类节点先看现状：驱动已经放宽（息屏边界/温控回收）就别拿旧值压回去，
     * 与 shell 的 sd_scr_release 一致；开关型参数（ignore_screen_state 的 0/1）照常还原。
     * 电压红线等安全撤手（force != 0）必须强制写回原值，不能跳过自己抬高的 FCC。 */
    FILE *f = fopen(g_scr_orig, "r");
    if (f) {
        char line[400];
        while (fgets(line, sizeof line, f)) {
            char *bar = strchr(line, '|');
            if (!bar) continue;
            *bar = 0;
            char *val = bar + 1;
            char *e = val + strlen(val);
            while (e > val && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
            if (!line[0] || !val[0]) continue;
            if (access(line, F_OK) != 0) continue;
            int orig = atoi(val);
            if (!force && orig >= 100) {    /* 非强制撤手时，电流量级做放宽判断 */
                int now = 0;
                if (read_int(line, &now) == 0 && now > orig) continue;
            }
            char wb[64];
            snprintf(wb, sizeof wb, "%s\n", val);
            write_str(line, wb);
        }
        fclose(f);
        unlink(g_scr_orig);
    }
    g_scr_on = 0;
    g_scr_way_s[0] = 0;
    unlink(g_scr_way);
}

static void scr_release(void) { scr_release_ex(0); }

static int scr_active(void) { return g_scr_on || access(g_scr_orig, F_OK) == 0; }

static void scr_save_orig(const char *path, const char *raw)
{
    if (access(g_scr_orig, F_OK) == 0) return;
    char line[400];
    int n = snprintf(line, sizeof line, "%s|%s\n", path, raw);
    write_str(g_scr_orig, line);
    (void)n;
}

/* 0 成功；2 没基准；3 偏热；1 不支持 */
static int scr_apply(void)
{
    char node[MAXPATH];
    if (scr_node(node, sizeof node) == 0) {
        if (access(g_scr_orig, F_OK) != 0) {
            char raw[32] = "";
            read_line(node, raw, sizeof raw);
            if (raw[0]) scr_save_orig(node, raw);
        }
        if (write_str(node, "1\n") < 0) return 1;
        int v = 0;
        if (read_int(node, &v) < 0) return 1;
        if (v != 1) return 1;
        g_scr_on = 1;
        snprintf(g_scr_way_s, sizeof g_scr_way_s, "kernel");
        write_str(g_scr_way, "kernel\n");
        unlink(g_scr_fail);
        return 0;
    }

    char fcc[MAXPATH];
    if (scr_fcc_node(fcc, sizeof fcc) < 0) return 1;

    int tgt = 0;
    int rc = scr_target(&tgt);
    if (rc == 3) return 3;
    if (rc != 0) return 2;

    int cur = 0;
    if (scr_read_ma(fcc, &cur) < 0) return 1;
    char raw[32] = "";
    read_line(fcc, raw, sizeof raw);
    int raw_v = atoi(raw);
    int ua;
    if (raw_v > 100000) ua = 1;
    else if (raw_v >= 100) ua = 0;
    else ua = !(strstr(fcc, "/oplus_chg/") || strstr(fcc, "input_current_limit") ||
                strstr(fcc, "/charger/current_max") || strstr(fcc, "/bcc_current") ||
                strstr(fcc, "/bcc_max") || strstr(fcc, "/normal_current_now") ||
                strstr(fcc, "/step_charging_current"));
    g_scr_cur = cur;
    {
        const char *base = strrchr(fcc, '/');
        snprintf(g_scr_node, sizeof g_scr_node, "%s", base ? base + 1 : fcc);
    }
    if (cur >= tgt) {
        g_scr_on = 1;
        snprintf(g_scr_way_s, sizeof g_scr_way_s, "fcc");
        write_str(g_scr_way, "fcc\n");
        unlink(g_scr_fail);
        return 0;
    }
    if (cur >= tgt * 3 / 4) {
        g_scr_on = 1;
        snprintf(g_scr_way_s, sizeof g_scr_way_s, "fcc");
        write_str(g_scr_way, "fcc\n");
        unlink(g_scr_fail);
        return 0;
    }

    if (access(g_scr_orig, F_OK) != 0) {
        if (!raw[0]) snprintf(raw, sizeof raw, "%d", cur);
        scr_save_orig(fcc, raw);
    }
    char b[32];
    snprintf(b, sizeof b, "%d\n", ua ? tgt * 1000 : tgt);
    if (write_str(fcc, b) < 0) { scr_mark_bad(fcc); return 1; }

    int back = 0;
    long back_raw = -1;
    char back_s[32] = "";
    if (read_line(fcc, back_s, sizeof back_s) == 0) {
        char *end = NULL;
        long bv = strtol(back_s, &end, 10);
        if (end != back_s) back_raw = bv;
    }
    if (scr_read_ma(fcc, &back) < 0 || back < tgt * 8 / 10 || back > tgt * 3 ||
        (ua && raw_v >= 100 && raw_v < 20000 && back_raw > 100000 && back_raw >= (long)raw_v * 10)) {
        if (raw[0]) {
            char rb[40];
            snprintf(rb, sizeof rb, "%s\n", raw);
            write_str(fcc, rb);
        }
        scr_mark_bad(fcc);
        return 1;
    }
    g_scr_on = 1;
    snprintf(g_scr_way_s, sizeof g_scr_way_s, "fcc");
    write_str(g_scr_way, "fcc\n");
    unlink(g_scr_fail);
    return 0;
}

static long g_scr_fail_at = 0;      /* 上一次记「本机不支持」的时刻 */

static void scr_tick(void)
{
    static char logged[16] = "";

    if (!strcmp(g_c.temp_mode, "off")) {
        if (scr_active()) {
            scr_release();
            logged[0] = 0;
            log_msg("I", "charge", "亮屏快充：已退出，屏幕状态恢复");
        }
        return;
    }

    /* 电压红线锁存期间不碰 FCC：这时候要的是「撤掉全部干预」，
     * 否则亮屏快充每一拍都会把刚还原的节点重新顶回去。 */
    if (access(g_ovp_hold, F_OK) == 0) {
        if (scr_active()) scr_release_ex(1);
        logged[0] = 0;
        return;
    }

    /* UFCS/PPS 接管的是协议侧票；电池侧 FCC 再压一道会把票架空，交给 ufcs */
    if (access(g_uf_lease, F_OK) == 0) {
        if (scr_active()) { scr_release(); logged[0] = 0; }
        return;
    }

    char st[32];
    batt_status(st, sizeof st);
    if (!strcmp(st, "Full")) {
        /* 满电时系统自己就在收电流，接管/解除都没意义；也不能算「本机不支持」，
         * 否则插着线满电放一夜，日志被这条 W 淹掉。 */
        if (scr_active()) { scr_release(); logged[0] = 0; }
        return;
    }
    if (strcmp(st, "Charging")) {
        if (scr_active()) { scr_release(); logged[0] = 0; }
        if (access(g_scr_fail, F_OK) == 0) {
            unlink(g_scr_fail);
            g_scr_fail_at = 0;
            if (!strcmp(logged, "fail")) logged[0] = 0;
        }
        unlink(g_scr_bad);
        return;
    }

    if (!g_screen_on) {
        scr_learn(500);
        char node[MAXPATH];
        if (scr_node(node, sizeof node) == 0 && scr_active()) { scr_release(); logged[0] = 0; }
        return;
    }

    scr_learn(2500);
    /* 不设温度闸：亮屏就接管，直到没在充电为止 */

    switch (scr_apply()) {
        case 0: {
            g_scr_fail_at = 0;      /* 这次成功，下次失败要立刻记 */
            if (strcmp(g_scr_way_s, logged)) {
                if (!strcmp(g_scr_way_s, "kernel"))
                    log_msg("I", "charge", "亮屏快充：已接管（内核 ignore_screen_state）");
                else {
                    char b[32] = "";
                    read_line(g_fcc_norm, b, sizeof b);
                    log_msg("I", "charge",
                            "亮屏快充：已接管（回写 FCC，目标 %smA，节点 %s 实读 %dmA）",
                            b[0] ? b : "?", g_scr_node[0] ? g_scr_node : "?", g_scr_cur);
                }
                snprintf(logged, sizeof logged, "%s", g_scr_way_s);
            }
            break;
        }
        case 2:
            if (g_screen_on && strcmp(logged, "wait")) {
                log_msg("I", "charge", "亮屏快充：还没有基准值，先息屏充一次再亮屏");
                snprintf(logged, sizeof logged, "wait");
            }
            break;
        default:
            /* 息屏时失败不落「本机不支持」：节点偶尔读不到，落盘后要等重启才恢复 */
            if (scr_active()) scr_release();
            if (g_screen_on) {
                long now = (long)time(NULL);
                if (strcmp(logged, "fail") || now - g_scr_fail_at >= 1800) {
                    char cand[384] = "";
                    curr_report(cand, sizeof cand);
                    log_msg("W", "charge", "亮屏快充：本机不支持（无屏幕状态参数，也没有支持的 FCC 节点；候选：%s）", cand);
                    snprintf(logged, sizeof logged, "fail");
                    g_scr_fail_at = now;
                }
                write_str(g_scr_fail, "1\n");
            }
            break;
    }
}

/* -------------------------------------------------------------- cool_down */
/*
 * cool_down 是 OPlus 的亮屏降流标记：灭屏 0，亮屏 3~13，与温度无关
 * （实测电池 33.8℃ 照样跳到 7）。它是「结果」，不是开关。
 *
 * 3.0~3.1.12 这里往它写过 0（"降流解除"），三次实测全是净损失：
 *   PKB110 写 2→0：18W → 9.7W，一路抖到 6W
 *   PKX110 写 0→1：32W → 9W，tech 7→14
 *   PJD110 写 3→0：33.6W → 2.2W，随后 45 分钟没回到 10W 以上
 *     （同一秒 vusb 8V→5.15V、imax 2.00A→0.50A、vooc 1→0、type→Unknown，
 *      也就是写入这个动作让驱动重选档、重走协议协商，只能拔插线恢复）。
 * 对照组在同一分钟里：驱动自己把 cool_down 清到 0 时功率 31.5W 正常 ——
 * 同一个值、同一台机器，差别只在"谁写的"。所以这里只读不写。
 */

static char g_cool_path[MAXPATH];
static int g_cool_none_at = -1;
static int g_cool_logged = -99;      /* 上一次记下的档位，-99 = 还没记过 */
static char g_cool_cause_logged[24] = "";

static const char *pwr_cause(int cool)
{
    if (!g_c.temp_mode[0] || !strcmp(g_c.temp_mode, "off")) return "spoof_off";
    if (cool < 0) return "unknown";
    if (cool == 0) return "ok";
    if (cool == 1) return "low_power";
    int sh_ok = 0;
    if (shell_state_read(&sh_ok, NULL, 0, NULL) != 0 || sh_ok != 1) return "spoof_failed";
    /* 壳温已压住但电池电流仍 >2.5A：本机 cool_down 不是「限流档位」
     * （如一加 13T OPD2413 实测 cool=10 对应 43W、cool=0 对应 18W），只读记录不介入。 */
    if (labs(chg_current()) > 2500000L) return "odd";
    return "thermal";
}

static int cool_node(char *out, size_t n)
{
    if (g_cool_none_at >= 0) {
        int now = up_ticks();
        if (now >= g_cool_none_at && now - g_cool_none_at < 300)
            return -1;
        g_cool_none_at = -1;
    }
    if (g_cool_path[0] && access(g_cool_path, F_OK) == 0) {
        snprintf(out, n, "%s", g_cool_path);
        return 0;
    }
    static const char *cand[] = {
        "/sys/class/oplus_chg/battery/cool_down",
        "/sys/class/oplus_chg/battery/oplus_cool_down",
        "/sys/class/oplus_chg/charger/cool_down",
        NULL
    };
    for (int i = 0; cand[i]; i++) {
        char p[MAXPATH + 96];
        snprintf(p, sizeof p, "%s%s", g_sys, cand[i]);
        if (access(p, F_OK) == 0) {
            snprintf(g_cool_path, sizeof g_cool_path, "%s", p);
            snprintf(out, n, "%s", p);
            return 0;
        }
    }
    g_cool_none_at = up_ticks();
    if (g_cool_none_at < 0) g_cool_none_at = 0;
    return -1;
}

static void cool_tick(void)
{
    char node[MAXPATH];

    if (cool_node(node, sizeof node) < 0) {
        if (g_cool_logged != -1) {
            log_msg("W", "charge", "cool_down：本机没有这个节点，跳过");
            g_cool_logged = -1;
            g_cool_cause_logged[0] = 0;
        }
        return;
    }

    char st[32];
    batt_status(st, sizeof st);
    if (strcmp(st, "Charging") && strcmp(st, "Full")) return;

    int cur = 0;
    if (read_int(node, &cur) < 0) {
        /* 节点在、读不到：以前是静默 return，日志里看不出「根本没在管」 */
        if (g_cool_logged != -2) {
            log_msg("W", "charge", "cool_down 节点存在但读不到（%s），降流状态未知", node);
            g_cool_logged = -2;
            g_cool_cause_logged[0] = 0;
        }
        return;
    }

    const char *cause = pwr_cause(cur);
    if (cur == g_cool_logged && !strcmp(cause, g_cool_cause_logged)) return;

    char why[32] = "-";
    int sh_ok = 0, max_t = -1000;
    if (shell_state_read(&sh_ok, why, sizeof why, &max_t) < 0)
        snprintf(why, sizeof why, "-");
    if (max_t <= -100) {
        shell_reads_t sr;
        if (shell_reads(&sr) == 0) max_t = sr.max;
    }

    char tgt_s[16], max_s[16], br_s[16], bs_s[16];
    if (!g_c.temp_mode[0] || !strcmp(g_c.temp_mode, "off"))
        snprintf(tgt_s, sizeof tgt_s, "off");
    else
        snprintf(tgt_s, sizeof tgt_s, "%d", g_c.shell_temp);
    if (max_t > -100) snprintf(max_s, sizeof max_s, "%d", max_t);
    else snprintf(max_s, sizeof max_s, "?");

    int br = batt_temp_ps();
    if (br >= 10) snprintf(br_s, sizeof br_s, "%d", br);
    else snprintf(br_s, sizeof br_s, "?");
    if (g_batt_sp_on && g_batt_sp_last > 0) snprintf(bs_s, sizeof bs_s, "%d", g_batt_sp_last);
    else snprintf(bs_s, sizeof bs_s, "off");

    if (cur == 0)
        log_msg("I", "charge", "cool=0 cause=%s shell=%s/%s batt=%s/%s（当前没被降流）",
                cause, tgt_s, max_s, br_s, bs_s);
    else if (!strcmp(cause, "odd"))
        log_msg("I", "charge", "cool=%d cause=%s shell=%s/%s batt=%s/%s（未见限流，本机该节点语义与预期不同，只记录不写入）",
                cur, cause, tgt_s, max_s, br_s, bs_s);
    else
        log_msg("I", "charge", "cool=%d cause=%s shell=%s/%s batt=%s/%s（亮屏降流档位，只记录不写入）",
                cur, cause, tgt_s, max_s, br_s, bs_s);

    if (strcmp(cause, g_cool_cause_logged) != 0) {
        if (!strcmp(cause, "spoof_failed")) {
            log_msg("W", "charge", "壳温没压住，降流是它触发的：target=%s℃ 实测=%s℃ reason=%s",
                    tgt_s, max_s, why[0] ? why : "-");
        } else if (!strcmp(cause, "low_power")) {
            log_msg("W", "charge", "cool_down=1 = ColorOS 的「仅 10W 充电」开关被打开，与温度无关；关掉它才会恢复");
        } else if (!strcmp(cause, "odd")) {
            log_msg("I", "charge", "cool_down=%d 但电池电流仍 ≥2.5A，按设计不介入（避免把正常充电误判成降流）",
                    cur);
        } else if (!strcmp(cause, "thermal")) {
            log_msg("I", "charge", "壳温已压住但仍被降流（多为电芯 NTC 或系统阶段策略：batt=%s℃ spoof=%s）",
                    br_s, bs_s);
        }
    }

    g_cool_logged = cur;
    snprintf(g_cool_cause_logged, sizeof g_cool_cause_logged, "%s", cause);
}

/* ---------------------------------------------------------------- 阶梯解锁 */
/* 系统 thermal HAL 会按温度写 charge_control_limit / thermal_charging /
 * step_charging。这里压 0 表示不限流；原值备份到 run/unlock.orig，关闭时还原。
 * 刻意不碰 usb/current_max（写它会打断 PD/VOOC 协商）与 cool_down（见 cool_tick）。 */
static void unlock_restore(void)
{
    FILE *f = fopen(g_unlock_orig, "r");
    int n = 0;
    if (f) {
        char line[400];
        while (fgets(line, sizeof line, f)) {
            char *bar = strchr(line, '|');
            if (!bar) continue;
            *bar = 0;
            char *val = bar + 1;
            char *e = val + strlen(val);
            while (e > val && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
            if (!line[0] || !val[0]) continue;
            if (access(line, F_OK) == 0 && write_str(line, val) == 0) n++;
        }
        fclose(f);
        unlink(g_unlock_orig);
    }
    if (n) log_msg("D", "charge", "阶梯解锁：还原 %d 个节点", n);
}

static void unlock_note(const char *path, int cur)
{
    FILE *f = fopen(g_unlock_orig, "r");
    if (f) {
        char line[400];
        int dup = 0;
        while (fgets(line, sizeof line, f)) {
            char *bar = strchr(line, '|');
            if (bar) *bar = 0;
            if (!strcmp(line, path)) { dup = 1; break; }
        }
        fclose(f);
        if (dup) return;
    }
    int fd = open(g_unlock_orig, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) return;
    char line[400];
    int m = snprintf(line, sizeof line, "%s|%d\n", path, cur);
    if (write(fd, line, m) < 0) { /* 记录失败不影响限流 */ }
    close(fd);
}

static void unlock_tick(void)
{
    static const char *rel[] = {
        "battery/charge_control_limit",
        "battery/thermal_charging",
        "battery/step_charging",
        NULL
    };
    static const char *oplus[] = {
        "battery/thermal_charging",
        "battery/step_charging",
        NULL
    };
    static int nowrite_logged = 0;
    static long last = 0;
    static long p_at = 0, p_w = 0;

    if (g_c.chg_unlock != 1) {
        p_at = 0;
        p_w = 0;
        nowrite_logged = 0;
        unlock_restore();
        return;
    }

    /* 只在充电时动这些节点：没插电时写 0 没有意义，还可能影响下次插电的握手 */
    char st[32] = "";
    batt_status(st, sizeof st);
    if (strcmp(st, "Charging") && strcmp(st, "Full")) {
        p_at = 0;
        p_w = 0;
        return;
    }

    int n = 0;
    char p[MAXPATH + 64];
    for (int i = 0; rel[i]; i++) {
        snprintf(p, sizeof p, "%s/%s", g_ps, rel[i]);
        if (access(p, F_OK) != 0 || access(p, W_OK) != 0) continue;
        int cur = 0;
        if (read_int(p, &cur) < 0) continue;
        if (cur == 0) continue;
        unlock_note(p, cur);
        if (write_str(p, "0\n") != 0) continue;
        /* 回读：只读节点会静默吞掉写入，不回读就会把「没写进去」算成成功 */
        int rb = -1;
        if (read_int(p, &rb) == 0 && rb == 0) n++;
        else if (!nowrite_logged) {
            nowrite_logged = 1;
            log_msg("W", "charge", "阶梯解锁：%s 写不进 0（节点只读或值被拒）", p);
        }
    }
    for (int i = 0; oplus[i]; i++) {
        snprintf(p, sizeof p, "%s/%s", g_oplus, oplus[i]);
        if (access(p, F_OK) != 0 || access(p, W_OK) != 0) continue;
        int cur = 0;
        if (read_int(p, &cur) < 0) continue;
        if (cur == 0) continue;
        unlock_note(p, cur);
        if (write_str(p, "0\n") != 0) continue;
        int rb = -1;
        if (read_int(p, &rb) == 0 && rb == 0) n++;
        else if (!nowrite_logged) {
            nowrite_logged = 1;
            log_msg("W", "charge", "阶梯解锁：%s 写不进 0（节点只读或值被拒）", p);
        }
    }

    /* HAL 可能过一轮又写回去，这里会再压 0；日志按分钟节流 */
    long up = (long)up_ticks();
    if (n > 0 && (last == 0 || up < last || up - last >= 60)) {
        log_msg("I", "charge", "阶梯解锁：%d 个节点写 0（原值备份在 run/unlock.orig）", n);
        last = up;
    }

    /* 写入后 20 秒看一次功率（单调 uptime + 64 位 2S 折算）：只记日志、不回退 */
    if (n > 0 && p_at == 0) {
        long w = batt_pwr_w();
        p_at = up > 0 ? up : 1;
        p_w = w > 0 ? w : 0;
    } else if (p_at > 0) {
        if (up < p_at) {
            p_at = 0;
            p_w = 0;
        } else if (up - p_at >= 20) {
            long w = batt_pwr_w();
            if (w < 0) w = 0;
            if (p_w >= 5) {
                if (w < p_w + 1)
                    log_msg("W", "charge", "阶梯解锁：写 0 后功率没变化（%ldW→%ldW），本机限流可能不在这些节点上", p_w, w);
                else
                    log_msg("I", "charge", "阶梯解锁生效：%ldW→%ldW", p_w, w);
            }
            p_at = 0;
            p_w = 0;
        }
    }
}

/* ---------------------------------------------------------------- 充电快照 */

/* 以前查一次充电问题，要在终端里 cat 七八个节点：usb 电压、电流上限、
 * 电池电流、cool_down、voocchg_ing、charge_technology……
 * 这里一次读齐压成一行，状态一变就落日志，充电中每 10 分钟补一条，
 * 日志自己就是时间线，排查只要一份 log。
 */
static char g_chg_last[384];
static char g_chg_key[384];
static char g_chg_last_st[24];
static long g_chg_at;
static long g_chg_scan;
static int g_chg_last_chg = -1;

static int path_num(const char *path, long *out)
{
    char b[48];
    if (read_line(path, b, sizeof b) < 0) return -1;
    char *p = b, *end = NULL;
    while (*p == ' ' || *p == '\t') p++;
    long v = strtol(p, &end, 10);
    if (end == p) return -1;
    *out = v;
    return 0;
}

static int ps_num(const char *attr, long *out)
{
    char b[48];
    if (ps_attr(attr, b, sizeof b) < 0) return -1;
    char *p = b, *end = NULL;
    while (*p == ' ' || *p == '\t') p++;
    long v = strtol(p, &end, 10);
    if (end == p) return -1;
    *out = v;
    return 0;
}

static int oplus_num(const char *attr, long *out)
{
    char p[MAXPATH + 96];
    snprintf(p, sizeof p, "%s/%s", g_oplus, attr);
    return path_num(p, out);
}

/* bcc_parms 的第 9 段是 mA、第 7 段是 mV，单位固定；但 power_supply 的
 * voltage_now / current_max 各机型不一样：多数报 µV/µA，也有的报 mV/mA
 * （PJD110 之外的机型见过 4000 表示 4.0V）。量级差 1000 倍，靠数值大小判：
 * 小于 20 的千位（即 <20V 或 <20A）先乘 1000，再看结果是否落在合理区间，
 * 这样 0.03V（30000µV）这类空载值不会被误乘。 */
static long uv_norm(long v)
{
    if (v <= 0 || v >= 20000) return v;
    long t = v * 1000;
    if (t >= 100000 && t <= 30000000) return t;
    return v;
}

static void fmt_uv(long uv, int dec, char *out, size_t n)
{
    if (uv < 0) { snprintf(out, n, "?"); return; }
    if (dec >= 3) snprintf(out, n, "%ld.%03ld", uv / 1000000, (uv % 1000000) / 1000);
    else          snprintf(out, n, "%ld.%02ld", uv / 1000000, (uv % 1000000) / 10000);
}

/* bcc_parms：19 段逗号分隔，第 7 段电芯电压 mV、第 9 段电流 mA。
 * 灭屏后 power_supply 的 current_now 常常停在 0 不刷新，而这里仍在更新。 */
static long bcc_current(void)
{
    char b[256];
    char p[MAXPATH + 64];
    snprintf(p, sizeof p, "%s/bcc_parms", g_oplus);
    if (read_line(p, b, sizeof b) < 0) return 0;
    int idx = 0;
    char *s = b;
    long ma = 0;
    for (;;) {
        idx++;
        char *c = strchr(s, ',');
        if (c) *c = 0;
        if (idx == 9) {
            char *e = NULL;
            long v = strtol(s, &e, 10);
            if (e != s) ma = v;
            break;
        }
        if (!c) break;
        s = c + 1;
    }
    return ma;
}

static int bcc_cells(long *v0, long *v1)
{
    char b[256], p[MAXPATH + 64];
    snprintf(p, sizeof p, "%s/bcc_parms", g_oplus);
    if (read_line(p, b, sizeof b) < 0) return -1;
    int idx = 0, got0 = 0, got1 = 0;
    char *s = b;
    for (;;) {
        idx++;
        char *c = strchr(s, ',');
        if (c) *c = 0;
        if (idx == 7) {
            char *e = NULL;
            long v = strtol(s, &e, 10);
            if (e != s) { *v0 = v; got0 = 1; }
        } else if (idx == 8) {
            char *e = NULL;
            long v = strtol(s, &e, 10);
            if (e != s) { *v1 = v; got1 = 1; }
            break;
        }
        if (!c) break;
        s = c + 1;
    }
    return (got0 && got1) ? 0 : -1;
}

static int cells_resolve(long vbat_uv)
{
    if (!strcmp(g_c.cells_mode, "1")) return 1;
    if (!strcmp(g_c.cells_mode, "2")) return 2;

    char b[128], p[MAXPATH + 64];
    snprintf(p, sizeof p, "%s/aging_ffc_data", g_oplus);
    if (read_line(p, b, sizeof b) == 0) {
        char *c = strchr(b, ',');
        if (c) {
            int n = atoi(c + 1);
            if (n == 1 || n == 2) return n;
        }
    }

    long v0 = 0, v1 = 0;
    if (bcc_cells(&v0, &v1) == 0) {
        if (v0 >= 2500 && v0 <= 5000 && v1 >= 2500 && v1 <= 5000) {
            long d = v0 > v1 ? v0 - v1 : v1 - v0;
            long sum = v0 + v1;
            if (d <= 500 && sum >= 7000 && sum <= 9600) return 2;
        }
    }

    if (vbat_uv >= 6000000 && vbat_uv <= 9600000) return 2;
    return 1;
}

/* 电池电流，统一 µA：bcc 优先，再回退 current_now / bms / current_avg。
 * bcc 绝对值小于 50mA 视为噪声（有的机型第 9 段不是总电流），继续往下找更大的值。 */
/* 单位判别与 cur.unit 持久化：
 * >50000 必为 µA 并锁 cur.unit=ua；≤50000 且未锁 ua 时需充电旁证（bcc_current 同量级或 cap<85%）才按 mA 放大。
 * 守护长跑模式下，cap<85% 旁证要求 Charging 持续 >=3 秒才锁 mA，避免插电头几秒 µA 小读数误放大 1000 倍。 */
static int g_daemon_mode = 0;
static long g_cur_chg_t0 = -1;
static int g_cur_ma_lock = 0;

static int cur_ua_locked(void)
{
    char b[16] = "";
    return g_cur_unit[0] && read_line(g_cur_unit, b, sizeof b) == 0 && !strncmp(b, "ua", 2);
}

static void cur_ua_lock(void)
{
    g_cur_ma_lock = 0;
    if (!cur_ua_locked() && g_cur_unit[0]) write_str(g_cur_unit, "ua\n");
}

static int cur_small_charging_ma(long abs_v)
{
    if (abs_v <= 0 || abs_v > 50000) return 0;
    char st[32] = "";
    batt_status(st, sizeof st);
    if (strcmp(st, "Charging") != 0) {
        g_cur_chg_t0 = -1;
        if (strcmp(st, "Full") != 0) return 0;
    }
    long bcc = bcc_current();
    if (bcc < 0) bcc = -bcc;
    if (bcc >= 50) return (abs_v * 3 >= bcc && abs_v <= bcc * 3) ? 1 : 0;
    long cap = -1;
    if (ps_num("capacity", &cap) == 0 && cap >= 0 && cap < 85) {
        if (!g_daemon_mode) return 1;
        if (strcmp(st, "Charging") != 0) return 0;
        long now = uf_now_s();
        long max_gap = g_c.tick > 25 ? (long)g_c.tick + 5 : 30;
        if (g_cur_chg_t0 < 0 || now < g_cur_chg_t0 || now - g_cur_chg_t0 > max_gap) {
            g_cur_chg_t0 = now;
            return 0;
        }
        if (now - g_cur_chg_t0 >= 3) {
            g_cur_ma_lock = 1;
            return 1;
        }
        return 0;
    }
    return 0;
}

static long cur_norm_batt(long v)
{
    long a = v < 0 ? -v : v;
    if (a == 0) return 0;
    if (a > 50000) {
        cur_ua_lock();
        return v;
    }
    if (cur_ua_locked()) return v;
    if (g_cur_ma_lock || cur_small_charging_ma(a)) {
        long t = a * 1000;
        if (t >= 100000 && t <= 30000000) return v < 0 ? -t : t;
    }
    return v;
}

static long chg_current(void)
{
    long best = 0, babs = 0;
    long ma = bcc_current();
    if (ma != 0) {
        best = ma * 1000;
        babs = best < 0 ? -best : best;
        if (babs >= 50000) return best;
    }
    long c;
    if (ps_num("current_now", &c) == 0 && c != 0) {
        c = cur_norm_batt(c);
        long a = c < 0 ? -c : c;
        if (a > babs) { best = c; babs = a; }
    }
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/bms/current_now", g_ps);
    if (path_num(p, &c) == 0 && c != 0) {
        c = cur_norm_batt(c);
        long a = c < 0 ? -c : c;
        if (a > babs) { best = c; babs = a; }
    }
    snprintf(p, sizeof p, "%s/battery/current_avg", g_ps);
    if (path_num(p, &c) == 0 && c != 0) {
        c = cur_norm_batt(c);
        long a = c < 0 ? -c : c;
        if (a > babs) { best = c; babs = a; }
    }
    return best;
}

/* 电流 5 点中值，只为判重和快照分档服务。
 * 欧加机器报的 bcc 电流是瞬时值，充电时在两档之间脉动，直接分档会每轮都"变化"。
 * 充电/放电切换时整组作废，避免插拔瞬间把两种工况掺在一起算。 */
static long g_pw_ring[5];
static int  g_pw_n = 0;
static int  g_pw_st = -1;

static long pw_median(long ma, int chg)
{
    int i, j, k;
    long x, v[5];

    if (chg != g_pw_st) { g_pw_n = 0; g_pw_st = chg; }
    if (g_pw_n < 5) {
        g_pw_ring[g_pw_n++] = ma;
    } else {
        for (i = 1; i < 5; i++) g_pw_ring[i - 1] = g_pw_ring[i];
        g_pw_ring[4] = ma;
    }
    k = g_pw_n;
    for (i = 0; i < k; i++) v[i] = g_pw_ring[i];
    /* 排序副本，环形数组本身必须保持插入顺序 */
    for (i = 1; i < k; i++) {
        x = v[i];
        for (j = i - 1; j >= 0 && v[j] > x; j--) v[j + 1] = v[j];
        v[j + 1] = x;
    }
    return v[k / 2];
}

/* 输入侧实测电流（µA）。usb/current_max 是充电器能力上限，不是实际输入；
 * 日志里只写 imax 会让人以为一直卡在 2A 没上去。 */
static long chg_input(int charging, long online, long raw_imax)
{
    static const char *ps_cand[] = {
        "usb/current_now", "usb/input_current_now",
        "usb/current_avg", "usb_input/current_now",
        "charger/current_now", "battery/input_current_now", NULL
    };
    static const char *op_cand[] = {
        "charger/current_now", "current_now", NULL
    };
    char p[MAXPATH + 64];
    long best = 0;
    int norm_ok = (online != 0) && (raw_imax > 0 ? raw_imax < 100000 : charging);
    if (g_oplus_usb[0]) {
        long v;
        snprintf(p, sizeof p, "%s/current_now", g_oplus_usb);
        if (path_num(p, &v) == 0 && v != 0) {
            long a = v < 0 ? -v : v;
            if (norm_ok) a = uv_norm(a);
            if (a > best) best = a;
        }
    }
    for (int i = 0; ps_cand[i]; i++) {
        long v;
        snprintf(p, sizeof p, "%s/%s", g_ps, ps_cand[i]);
        if (path_num(p, &v) < 0 || v == 0) continue;
        long a = v < 0 ? -v : v;
        if (norm_ok) a = uv_norm(a);
        if (a > best) best = a;
    }
    for (int i = 0; op_cand[i]; i++) {
        long v;
        snprintf(p, sizeof p, "%s/%s", g_oplus, op_cand[i]);
        if (path_num(p, &v) < 0 || v == 0) continue;
        long a = v < 0 ? -v : v;
        if (norm_ok) a = uv_norm(a);
        if (a > best) best = a;
    }
    return best > 0 ? best : -1;
}

/* 组装一行充电现场。sig 非空时同时输出判重签名：
 * 电量按 5%、温度按 2℃ 归并，未充电时只比它，避免电压抖几十 mV 就落一条。 */
static void chg_line(char *out, size_t n, char *sig, size_t sn)
{
    long vusb = -1, imax = -1, vbat = -1, ibat = -1;
    long cool = -1, vooc = -1, tech = -1, cap = -1;
    long vmax = -1, iusb = -1, online = -1;
    char type[32] = "", rtype[32] = "", st[32] = "?";
    char p[MAXPATH + 96];
    char a[24], b2[24], b3[24];

    batt_status(st, sizeof st);
    int chg = (!strcmp(st, "Charging") || !strcmp(st, "Full")) ? 1 : 0;
    ps_num("capacity", &cap);
    ps_num("voltage_now", &vbat);
    ibat = chg_current();
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/voltage_now", g_oplus_usb), path_num(p, &vusb) < 0)) {
        snprintf(p, sizeof p, "%s/usb/voltage_now", g_ps);
        path_num(p, &vusb);
    }
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/current_max", g_oplus_usb), path_num(p, &imax) < 0)) {
        snprintf(p, sizeof p, "%s/usb/current_max", g_ps);
        path_num(p, &imax);
    }
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/voltage_max", g_oplus_usb), path_num(p, &vmax) < 0)) {
        snprintf(p, sizeof p, "%s/usb/voltage_max", g_ps);
        path_num(p, &vmax);
    }
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/type", g_oplus_usb), read_line(p, type, sizeof type) < 0)) {
        snprintf(p, sizeof p, "%s/usb/type", g_ps);
        if (read_line(p, type, sizeof type) < 0) type[0] = 0;
    }
    for (char *q = type; *q; q++) if (*q == '\n' || *q == '\r') *q = 0;
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/real_type", g_oplus_usb), read_line(p, rtype, sizeof rtype) < 0)) {
        snprintf(p, sizeof p, "%s/usb/real_type", g_ps);
        if (read_line(p, rtype, sizeof rtype) < 0) rtype[0] = 0;
    }
    for (char *q = rtype; *q; q++) if (*q == '\n' || *q == '\r') *q = 0;
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/online", g_oplus_usb), path_num(p, &online) < 0)) {
        if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/present", g_oplus_usb), path_num(p, &online) < 0)) {
            snprintf(p, sizeof p, "%s/usb/online", g_ps);
            if (path_num(p, &online) < 0) {
                snprintf(p, sizeof p, "%s/usb/present", g_ps);
                path_num(p, &online);
            }
        }
    }
    oplus_num("cool_down", &cool);
    if (oplus_num("voocchg_ing", &vooc) < 0) {
        if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/voocchg_ing", g_oplus_usb), path_num(p, &vooc) < 0)) {
            snprintf(p, sizeof p, "%s/battery/voocchg_ing", g_ps);
            path_num(p, &vooc);
        }
    }
    oplus_num("charge_technology", &tech);

    /* 有的机型 voltage_now / current_max 报 mV/mA，不归一会让 vbat 显示成
     * 0.004V、判重功率恒 0。未插电且 vmax 本就处于 µV 量级时不放大 vusb 噪声。 */
    long raw_vmax = vmax, raw_imax = imax;
    vbat = uv_norm(vbat);
    imax = uv_norm(imax);
    vmax = uv_norm(vmax);
    if (online != 0 && (chg || (raw_vmax < 100000 && raw_imax < 100000))) vusb = uv_norm(vusb);
    iusb = chg_input(chg, online, raw_imax);

    int cells = cells_resolve(vbat);
    long vpack = (cells == 2 && vbat >= 2500000 && vbat <= 5000000) ? vbat * 2 : vbat;
    int bt = batt_temp_ps();

    fmt_uv(vusb, 2, a, sizeof a);
    fmt_uv(imax, 2, b2, sizeof b2);
    fmt_uv(vbat, 3, b3, sizeof b3);
    char tb[16], ib[24], ibs[24], pins[16] = "?", pbs[16] = "?", vs[16];
    if (bt >= 0) snprintf(tb, sizeof tb, "%d℃", bt);
    else snprintf(tb, sizeof tb, "?");
    if (ibat != -1) snprintf(ib, sizeof ib, "%ldmA", ibat / 1000);
    else snprintf(ib, sizeof ib, "?");
    if (iusb > 0) snprintf(ibs, sizeof ibs, "%.2f", (double)iusb / 1e6);
    else snprintf(ibs, sizeof ibs, "?");
    if (iusb > 0 && vusb > 0) snprintf(pins, sizeof pins, "%.1f", (double)iusb * (double)vusb / 1e12);
    if (ibat != -1 && vpack > 0) {
        long iabs = ibat < 0 ? -ibat : ibat;
        snprintf(pbs, sizeof pbs, "%.1f", (double)iabs * (double)vpack / 1e12);
    }
    if (vooc == 0 && ibat != -1 && (ibat < 0 ? -ibat : ibat) >= 8000000L)
        snprintf(vs, sizeof vs, "?");
    else
        snprintf(vs, sizeof vs, "%ld", vooc);
    snprintf(out, n,
             "vusb=%sV iusb=%sA imax=%sA vbat=%sV ibat=%s pin=%sW pb=%sW %ld%% %s cool=%ld vooc=%s tech=%ld type=%s rtype=%s scr=%d cells=%d status=%s",
             a, ibs, b2, b3, ib, pins, pbs,
             cap, tb,
             cool, vs, tech, type[0] ? type : "?", rtype[0] ? rtype : "?", g_screen_on, cells, st);
    if (sig && sn) {
        if (chg) {
            long pwk = 0;
            if (ibat != -1 && vpack > 0) {
                long ibm = ibat < 0 ? -ibat / 1000 : ibat / 1000;
                ibm = pw_median(ibm, chg);
                pwk = ibm * vpack / 1000000000L;
            }
            snprintf(sig, sn,
                     "st=%s pw=%ldW cap=%ld bt=%d usb=%ld imax=%s type=%s cool=%ld vooc=%s tech=%ld scr=%d",
                     st, pwk, cap < 0 ? 0 : cap / 5 * 5, bt < 0 ? 0 : bt / 2 * 2,
                     vusb > 0 ? (vusb + 500000) / 1000000 : -1, b2, type[0] ? type : "?", cool, vs, tech,
                     g_screen_on);
        } else {
            snprintf(sig, sn,
                     "st=%s cap=%ld bt=%d type=%s scr=%d",
                     st, cap < 0 ? 0 : cap / 5 * 5, bt < 0 ? 0 : bt / 2 * 2,
                     type[0] ? type : "?", g_screen_on);
        }
    }
}


/* ---------------------------------------------------------------- UFCS / PPS 自动提流 */
static int g_uf_on = 0;
static char g_uf_proto[16] = "";
static int g_uf_ma = 0;
static int g_uf_ua = 0;
static int g_uf_miss = 0;
static int g_uf_pmiss = 0;
static int g_uf_clamp = 0;
static long g_uf_soft_log_at = 0;
static char g_uf_why[128] = "";

static int is_uint_str(const char *s)
{
    if (!s || !*s) return 0;
    for (int i = 0; s[i]; i++)
        if (s[i] < '0' || s[i] > '9') return 0;
    return 1;
}

static long uf_now_s(void)
{
    struct timespec ts;
#ifdef CLOCK_BOOTTIME
    if (clock_gettime(CLOCK_BOOTTIME, &ts) == 0) return (long)ts.tv_sec;
#endif
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) return (long)ts.tv_sec;
    return (long)time(NULL);
}

/* 节点定位：先试常见名，再按协议+电流关键词模糊扫描 votable 目录（排除 disable/vol/vbus/exit/temp） */
static int uf_locate(const char *proto, char *out, size_t n)
{
    const char *up = NULL;
    if (!strcmp(proto, "ufcs")) up = "UFCS";
    else if (!strcmp(proto, "pps")) up = "PPS";
    else return -1;

    char d[MAXPATH + 300], fv[MAXPATH + 320];
    const char *suf[] = { "_CURR", "", "_curr", NULL };
    for (int i = 0; suf[i]; i++) {
        snprintf(d, sizeof d, "%s/%s%s", g_votable, up, suf[i]);
        snprintf(fv, sizeof fv, "%s/force_val", d);
        if (access(fv, F_OK) == 0) {
            snprintf(out, n, "%s", d);
            return 0;
        }
    }

    DIR *dp = opendir(g_votable);
    if (!dp) return -1;
    struct dirent *de;
    while ((de = readdir(dp))) {
        if (de->d_name[0] == '.') continue;
        if (!strcasestr(de->d_name, proto)) continue;
        if (strcasestr(de->d_name, "disable") || strcasestr(de->d_name, "vol") ||
            strcasestr(de->d_name, "vbus") || strcasestr(de->d_name, "exit") ||
            strcasestr(de->d_name, "temp"))
            continue;
        if (!strcasestr(de->d_name, "curr") && !strcasestr(de->d_name, "ibat") &&
            !strcasestr(de->d_name, "icl") && !strcasestr(de->d_name, "fcc"))
            continue;
        snprintf(d, sizeof d, "%s/%s", g_votable, de->d_name);
        snprintf(fv, sizeof fv, "%s/force_val", d);
        if (access(fv, F_OK) == 0) {
            snprintf(out, n, "%s", d);
            closedir(dp);
            return 0;
        }
    }
    closedir(dp);
    return -1;
}

static int uf_unit_locked(void)
{
    char b[16] = "";
    return g_uf_unit[0] && read_line(g_uf_unit, b, sizeof b) == 0 && !strncmp(b, "ua", 2);
}

static int uf_read_pinned(const char *dir, int *ma, int *is_ua, int pinned)
{
    char fv[MAXPATH + 320];
    snprintf(fv, sizeof fv, "%s/force_val", dir);
    int v = -1;
    if (read_int(fv, &v) < 0 || v < 0) return -1;
    if (v > 12000) {
        *is_ua = 1;
        *ma = v / 1000;
        if (!uf_unit_locked() && g_uf_unit[0]) write_str(g_uf_unit, "ua\n");
    } else if (uf_unit_locked() || (pinned && *is_ua)) {
        *is_ua = 1;
        *ma = v / 1000;
    } else {
        *is_ua = 0;
        *ma = v;
    }
    return 0;
}

static int uf_put(const char *dir, int ma, int is_ua)
{
    char fv[MAXPATH + 320], b[32];
    snprintf(fv, sizeof fv, "%s/force_val", dir);
    long wv = is_ua ? (long)ma * 1000L : (long)ma;
    snprintf(b, sizeof b, "%ld\n", wv);
    return write_str(fv, b);
}

static int uf_active_bit(const char *dir)
{
    char fa[MAXPATH + 320];
    snprintf(fa, sizeof fa, "%s/force_active", dir);
    int v = -1;
    return (read_int(fa, &v) == 0 && v == 1) ? 1 : 0;
}

/* MMS 在线位扫描：item_id=0 且 data=1 才算在线 */
static void uf_mms_scan(int *seen, int *online, char *proto, size_t pn, char *list, size_t ln)
{
    static const char *protos[] = { "ufcs", "pps", "vooc", "pd", NULL };
    *seen = 0;
    *online = 0;
    proto[0] = 0;
    if (list && ln) list[0] = 0;
    size_t lo = 0;
    for (int i = 0; protos[i]; i++) {
        char p1[MAXPATH + 64], p2[MAXPATH + 64];
        snprintf(p1, sizeof p1, "%s/%s/item_id", g_oplus_mms, protos[i]);
        if (access(p1, F_OK) != 0) continue;
        (*seen)++;
        snprintf(p2, sizeof p2, "%s/%s/data", g_oplus_mms, protos[i]);
        int v1 = -1, v2 = -1;
        if (read_int(p1, &v1) < 0 || v1 != 0) continue;
        if (read_int(p2, &v2) < 0 || v2 != 1) continue;
        (*online)++;
        if (list && ln && lo + strlen(protos[i]) + 2 < ln)
            lo += (size_t)snprintf(list + lo, ln - lo, "%s%s", lo ? "," : "", protos[i]);
        if (!proto[0]) snprintf(proto, pn, "%s", protos[i]);
    }
}

static int uf_proto(char *out, size_t n)
{
    g_uf_why[0] = 0;
    int seen = 0, online = 0;
    char mp[16] = "", ml[64] = "";
    uf_mms_scan(&seen, &online, mp, sizeof mp, ml, sizeof ml);
    if (seen > 0) {
        if (online == 1) {
            if (!strcmp(mp, "ufcs") || !strcmp(mp, "pps")) {
                snprintf(out, n, "%s", mp);
                return 0;
            }
            snprintf(g_uf_why, sizeof g_uf_why, "mms:%s", mp);
            return -1;
        }
        if (online > 1) {
            snprintf(g_uf_why, sizeof g_uf_why, "mms 同时在线 %s", ml);
            return -1;
        }
    }

    long tech = -1, vooc = -1;
    char p[MAXPATH + 64];
    if (oplus_num("charge_technology", &tech) == 0 && tech >= 1 && tech <= 13) {
        snprintf(g_uf_why, sizeof g_uf_why, "VOOC(tech=%ld)", tech);
        return -1;
    }

    const char *cands[6];
    int ci = 0;
    char p0[MAXPATH + 32], p1[MAXPATH + 32], p2[MAXPATH + 32], p3[MAXPATH + 32], p4[MAXPATH + 32];
    if (g_oplus_usb[0]) {
        snprintf(p0, sizeof p0, "%s/real_type", g_oplus_usb); cands[ci++] = p0;
        snprintf(p1, sizeof p1, "%s/type", g_oplus_usb);      cands[ci++] = p1;
    }
    snprintf(p2, sizeof p2, "%s/usb/real_type", g_ps);        cands[ci++] = p2;
    snprintf(p3, sizeof p3, "%s/usb/type", g_ps);             cands[ci++] = p3;
    snprintf(p4, sizeof p4, "%s/battery/charge_type", g_ps);  cands[ci++] = p4;

    char all[256] = "";
    size_t ao = 0;
    for (int i = 0; i < ci; i++) {
        char b[64] = "";
        if (read_line(cands[i], b, sizeof b) < 0 || !b[0]) continue;
        b[strcspn(b, "\r\n")] = 0;
        if (ao + strlen(b) + 2 < sizeof all)
            ao += (size_t)snprintf(all + ao, sizeof all - ao, "%s%s", ao ? " " : "", b);
    }
    if (strcasestr(all, "vooc") || strcasestr(all, "dart") || strcasestr(all, "flash")) {
        snprintf(g_uf_why, sizeof g_uf_why, "私有快充");
        return -1;
    }
    if (oplus_num("voocchg_ing", &vooc) == 0 && vooc == 1) {
        snprintf(g_uf_why, sizeof g_uf_why, "voocchg_ing=1");
        return -1;
    }
    if (g_oplus_usb[0]) {
        snprintf(p, sizeof p, "%s/voocchg_ing", g_oplus_usb);
        if (path_num(p, &vooc) == 0 && vooc == 1) {
            snprintf(g_uf_why, sizeof g_uf_why, "voocchg_ing=1");
            return -1;
        }
    }
    snprintf(p, sizeof p, "%s/battery/voocchg_ing", g_ps);
    if (path_num(p, &vooc) == 0 && vooc == 1) {
        snprintf(g_uf_why, sizeof g_uf_why, "voocchg_ing=1");
        return -1;
    }
    if (strcasestr(all, "pps"))  { snprintf(out, n, "pps");  return 0; }
    if (strcasestr(all, "ufcs")) { snprintf(out, n, "ufcs"); return 0; }

    /* 安全 votable 兜底：仅在排除 VOOC 与显式类型串后用于区分 UFCS/PPS 与 PD，
     * 绝不把 force_active=0 的残留 force_val 当在线协议，也不拿自身租约做自证。 */
    {
        static const char *vp[] = { "ufcs", "pps", NULL };
        int leased = (access(g_uf_lease, F_OK) == 0);
        for (int i = 0; vp[i]; i++) {
            char vd[MAXPATH + 300], vv[MAXPATH + 320], vf[MAXPATH + 320];
            if (uf_locate(vp[i], vd, sizeof vd) < 0) continue;
            snprintf(vv, sizeof vv, "%s/val", vd);
            int vval = -1;
            if (read_int(vv, &vval) == 0 && vval > 0) {
                snprintf(out, n, "%s", vp[i]);
                return 0;
            }
            if (!leased && uf_active_bit(vd)) {
                snprintf(vf, sizeof vf, "%s/force_val", vd);
                int fv = -1;
                if (read_int(vf, &fv) == 0 && fv > 0) {
                    snprintf(out, n, "%s", vp[i]);
                    return 0;
                }
            }
        }
    }

    /* ColorOS 16 / 真我 UI 7 实测：14=SVOOC、15=UFCS、>=16=PD；
     * 放在显式类型串与安全 votable 票之后，仅在没有更硬证据时按 tech 落判。 */
    if (tech == 14) {
        snprintf(g_uf_why, sizeof g_uf_why, "VOOC(tech=14)");
        return -1;
    }
    if (tech == 15) {
        snprintf(out, n, "ufcs");
        return 0;
    }
    if (tech >= 16) {
        snprintf(g_uf_why, sizeof g_uf_why, "PD(tech=%ld)", tech);
        return -1;
    }

    snprintf(g_uf_why, sizeof g_uf_why, "%s", all[0] ? all : "unknown");
    return -1;
}

static int uf_batt_mv(int *mv)
{
    const char *rels[] = { "battery/voltage_now", "bms/voltage_now", NULL };
    for (int i = 0; rels[i]; i++) {
        char p[MAXPATH + 64];
        long v = -1;
        snprintf(p, sizeof p, "%s/%s", g_ps, rels[i]);
        if (path_num(p, &v) < 0 || v <= 0) continue;
        v = uv_norm(v) / 1000;
        if (v >= 5200 && v <= 10000) v /= 2;
        if (v >= 2500 && v <= 5000) { *mv = (int)v; return 0; }
    }
    return -1;
}

/* 比例步进：端电压 = OCV + I×R（6A 下 IR 抬升可达 ~300mV）。
 * 死区 ±50mV，超目标快降（-10 mA/mV，单拍下限 -3000），低于目标温和升流（+0.25 mA/mV，单拍上限 +200），输出限幅 [800, 6000]。 */
static int uf_next(int ma, int mv)
{
    int err = g_c.ufcs_mv - mv;
    if (err >= -50 && err <= 50) return ma;
    int raw;
    if (err < 0) {
        raw = err * 10;
        if (raw < -3000) raw = -3000;
    } else {
        raw = err / 4;
        if (raw > 200) raw = 200;
    }
    int res = ma + raw;
    if (res < 800) res = 800;
    if (res > 6000) res = 6000;
    return res;
}

static void uf_cool(int sec)
{
    if (sec <= 0) sec = 300;
    if (sec < 10) sec = 10;
    if (sec > 1800) sec = 1800;
    char b[48];
    snprintf(b, sizeof b, "%ld %d\n", uf_now_s(), sec);
    write_str(g_uf_cool, b);
}

static int uf_cool_ok(void)
{
    if (access(g_uf_cool, F_OK) != 0) return 1;
    char b[64] = "", ts[32] = "", ws[32] = "";
    if (read_line(g_uf_cool, b, sizeof b) < 0 || !b[0]) { unlink(g_uf_cool); return 1; }
    int n = sscanf(b, "%31s %31s", ts, ws);
    if (n < 1 || !is_uint_str(ts)) { unlink(g_uf_cool); return 1; }
    long t = atol(ts);
    int w = 300;
    if (n >= 2) {
        if (!is_uint_str(ws)) { unlink(g_uf_cool); return 1; }
        w = atoi(ws);
        if (w < 10) w = 10;
        if (w > 1800) w = 1800;
    }
    long now = uf_now_s();
    if (now < t || now - t >= w) {
        unlink(g_uf_cool);
        return 1;
    }
    return 0;
}

static void uf_soft(int sec)
{
    if (sec <= 0) sec = 120;
    if (sec < 10) sec = 10;
    if (sec > 600) sec = 600;
    char b[48];
    snprintf(b, sizeof b, "%ld %d\n", uf_now_s(), sec);
    write_str(g_uf_soft, b);
}

static int uf_soft_ok(void)
{
    if (access(g_uf_soft, F_OK) != 0) return 1;
    char b[64] = "", ts[32] = "", ws[32] = "";
    if (read_line(g_uf_soft, b, sizeof b) < 0 || !b[0]) { unlink(g_uf_soft); return 1; }
    int n = sscanf(b, "%31s %31s", ts, ws);
    if (n < 1 || !is_uint_str(ts)) { unlink(g_uf_soft); return 1; }
    long t = atol(ts);
    int w = 120;
    if (n >= 2) {
        if (!is_uint_str(ws)) { unlink(g_uf_soft); return 1; }
        w = atoi(ws);
        if (w < 10) w = 10;
        if (w > 600) w = 600;
    }
    long now = uf_now_s();
    if (now < t || now - t >= w) {
        unlink(g_uf_soft);
        return 1;
    }
    return 0;
}

/* 输入侧电压门禁：任一节点读到合法整数且归一后 >= 4V 返回 1；均 < 4V 返回 0；均不可读返回 1 */
static int uf_vusb_ok(void)
{
    const char *cands[2];
    int ci = 0;
    char p0[MAXPATH + 64], p1[MAXPATH + 64];
    if (g_oplus_usb[0]) {
        snprintf(p0, sizeof p0, "%s/voltage_now", g_oplus_usb);
        cands[ci++] = p0;
    }
    snprintf(p1, sizeof p1, "%s/usb/voltage_now", g_ps);
    cands[ci++] = p1;

    int got = 0;
    for (int i = 0; i < ci; i++) {
        long v = -1;
        if (path_num(cands[i], &v) == 0 && v >= 0) {
            got = 1;
            if (uv_norm(v) >= 4000000L) return 1;
        }
    }
    return got ? 0 : 1;
}

static void uf_lease_write(const char *proto, int orig, int is_ua)
{
    char lb[64];
    snprintf(lb, sizeof lb, "%s %d %s\n", proto, orig, is_ua ? "ua" : "ma");
    write_str(g_uf_lease, lb);
}

static int uf_lease_read(char *proto, size_t pn, int *orig, int *is_ua)
{
    char line[128] = "", p[32] = "", o[32] = "", u[16] = "";
    if (read_line(g_uf_lease, line, sizeof line) < 0 || !line[0]) return -1;
    int n = sscanf(line, "%31s %31s %15s", p, o, u);
    if (n < 2) return -1;
    if (strcmp(p, "ufcs") && strcmp(p, "pps")) return -1;
    for (int i = 0; o[i]; i++) if (o[i] < '0' || o[i] > '9') return -1;
    snprintf(proto, pn, "%s", p);
    *orig = atoi(o);
    if (is_ua) *is_ua = (n >= 3 && !strcmp(u, "ua")) ? 1 : 0;
    return 0;
}

static void uf_release(const char *reason)
{
    char proto[16] = "", node[MAXPATH + 300], fa[MAXPATH + 320];
    int orig = 0, is_ua = g_uf_ua;
    if (access(g_uf_lease, F_OK) != 0) {
        g_uf_on = 0;
        g_uf_ma = 0;
        g_uf_miss = 0;
        g_uf_pmiss = 0;
        g_uf_clamp = 0;
        return;
    }
    if (uf_lease_read(proto, sizeof proto, &orig, &is_ua) < 0)
        snprintf(proto, sizeof proto, "ufcs");
    if (uf_locate(proto, node, sizeof node) == 0) {
        int cur = 0, ua = is_ua;
        /* 先读当前票值再关 force_active，避免驱动清零后跳过原值恢复 */
        int have_cur = (orig > 0 && uf_read_pinned(node, &cur, &ua, 1) == 0);
        snprintf(fa, sizeof fa, "%s/force_active", node);
        if (access(fa, F_OK) == 0) write_str(fa, "0\n");
        if (have_cur && cur > orig)
            uf_put(node, orig, ua);
    }
    unlink(g_uf_lease);
    unlink(g_uf_state);
    g_uf_on = 0;
    g_uf_proto[0] = 0;
    g_uf_ma = 0;
    g_uf_ua = 0;
    g_uf_miss = 0;
    g_uf_pmiss = 0;
    g_uf_clamp = 0;
    if (reason && *reason) log_msg("I", "charge", "UFCS 交还：%s", reason);
}

static int uf_engage(const char *proto)
{
    if (!uf_vusb_ok()) return -1;
    /* 高电量区间由原厂按阶段收流，强行接管只会顶压或压低实际电流 */
    {
        long cap = -1;
        if (ps_num("capacity", &cap) == 0 && cap >= 70) return 0;
    }

    char node[MAXPATH + 300], fv[MAXPATH + 320], fa[MAXPATH + 320];
    if (uf_locate(proto, node, sizeof node) < 0) return -1;
    snprintf(fv, sizeof fv, "%s/force_val", node);
    snprintf(fa, sizeof fa, "%s/force_active", node);
    if (access(fv, W_OK) != 0) return -1;

    int mv = 0;
    if (uf_batt_mv(&mv) < 0) return -1;
    int bt = batt_temp_ps();
    if (bt <= -100 || bt >= g_c.ufcs_t) return -1;

    int orig = 0, is_ua = 0;
    if (uf_read_pinned(node, &orig, &is_ua, 0) < 0) {
        long now = uf_now_s();
        uf_soft(120);
        if (g_uf_soft_log_at == 0 || now < g_uf_soft_log_at || now - g_uf_soft_log_at >= 600) {
            g_uf_soft_log_at = now ? now : 1;
            log_msg("I", "charge", "UFCS 票值读不到，先不接管（2 分钟后重试）");
        }
        return -1;
    }
    if (orig < 800 || orig > 12000) {
        long now = uf_now_s();
        uf_soft(20);
        if (g_uf_soft_log_at == 0 || now < g_uf_soft_log_at || now - g_uf_soft_log_at >= 600) {
            g_uf_soft_log_at = now ? now : 1;
            log_msg("I", "charge", "UFCS 票值 %dmA 超出范围，先不接管（20 秒后重试）", orig);
        }
        return -1;
    }
    int ma = orig > 6000 ? 6000 : orig;

    if (uf_put(node, ma, is_ua) < 0) {
        write_str(g_uf_hold, "1\n");
        uf_cool(300);
        log_msg("W", "charge", "UFCS 节点写不进，本次开机不再尝试");
        return -1;
    }
    int rma = -1, rua = is_ua;
    if (uf_read_pinned(node, &rma, &rua, 1) < 0 ||
        rma < ma * 9 / 10 || rma > ma * 11 / 10) {
        uf_put(node, orig, is_ua);
        write_str(g_uf_hold, "1\n");
        uf_cool(300);
        log_msg("W", "charge", "UFCS force_val 回读不一致（写 %dmA 读 %dmA），本次开机不再尝试", ma, rma);
        return -1;
    }
    if (access(fa, F_OK) == 0) {
        if (write_str(fa, "1\n") < 0 || !uf_active_bit(node)) {
            write_str(fa, "0\n");
            uf_put(node, orig, is_ua);
            write_str(g_uf_hold, "1\n");
            uf_cool(300);
            log_msg("W", "charge", "UFCS force_active 不可写或未生效，本次开机不再尝试");
            return -1;
        }
    }

    uf_lease_write(proto, orig, is_ua);
    unlink(g_uf_soft);
    g_uf_soft_log_at = 0;
    g_uf_on = 1;
    if (scr_active()) {
        scr_release();
        log_msg("D", "charge", "UFCS 接管后释放亮屏 FCC");
    }
    snprintf(g_uf_proto, sizeof g_uf_proto, "%s", proto);
    g_uf_ma = ma;
    g_uf_ua = is_ua;
    g_uf_miss = 0;
    g_uf_pmiss = 0;
    g_uf_clamp = 0;
    char sb[64];
    snprintf(sb, sizeof sb, "%s %d %d\n", proto, g_uf_ma, mv);
    write_str(g_uf_state, sb);
    log_msg("I", "charge", "UFCS 接管：协议=%s 起点=%dmA 目标=%dmV", proto, g_uf_ma, g_c.ufcs_mv);
    return 0;
}

static void uf_recover(void)
{
    unlink(g_uf_hold);
    unlink(g_uf_soft);
    unlink(g_uf_cool);
    g_uf_miss = 0;
    g_uf_pmiss = 0;
    g_uf_clamp = 0;
    g_uf_soft_log_at = 0;
    if (access(g_uf_lease, F_OK) == 0) uf_release("启动自检");
}

static void uf_tick(void)
{
    if (access(g_ovp_hold, F_OK) == 0) return;

    char proto[16] = "";
    int prc = uf_proto(proto, sizeof proto);

    if (access(g_uf_lease, F_OK) == 0) {
        char lp[16] = "", node[MAXPATH + 300], fa[MAXPATH + 320];
        int orig = 0, lua = g_uf_ua;
        if (uf_lease_read(lp, sizeof lp, &orig, &lua) < 0) snprintf(lp, sizeof lp, "ufcs");
        else g_uf_ua = lua;

        /* 安全校验优先：即使协议处于抖动容忍期，停用/息屏/拔电/超温也必须立即交还 */
        if (!g_c.ufcs_auto) { uf_release("已停用"); return; }
        if (!g_screen_on) { uf_release("息屏交还"); return; }

        char st[32];
        batt_status(st, sizeof st);
        if (strcmp(st, "Charging") != 0) {
            uf_release("不在充电");
            unlink(g_uf_soft);
            g_uf_soft_log_at = 0;
            return;
        }

        int bt = batt_temp_ps();
        if (bt <= -100) {
            uf_release("读不到电池温度");
            return;
        }
        if (bt >= g_c.ufcs_t) {
            char msg[48];
            snprintf(msg, sizeof msg, "电池 %d℃", bt);
            uf_release(msg);
            uf_cool(300);
            return;
        }

        if (!uf_vusb_ok()) {
            uf_release("协议转为 none");
            return;
        }

        if (prc < 0) {
            int mms_ambig = !strncmp(g_uf_why, "mms 同时在线", strlen("mms 同时在线"));
            int known_other = !mms_ambig &&
                              (!strncmp(g_uf_why, "VOOC(", 5) ||
                               !strcmp(g_uf_why, "私有快充") ||
                               !strcmp(g_uf_why, "voocchg_ing=1") ||
                               !strncmp(g_uf_why, "mms:", 4) ||
                               strcasestr(g_uf_why, "pd") != NULL);
            if (known_other || ++g_uf_pmiss >= 3) {
                char msg[160];
                snprintf(msg, sizeof msg, "协议转为 %s", g_uf_why[0] ? g_uf_why : "unknown");
                uf_release(msg);
            }
            return;
        }
        if (strcmp(lp, proto) != 0) { uf_release("协议切换"); return; }
        g_uf_pmiss = 0;
        g_uf_on = 1;
        snprintf(g_uf_proto, sizeof g_uf_proto, "%s", proto);

        if (uf_locate(proto, node, sizeof node) < 0) { uf_release("节点消失"); return; }
        snprintf(fa, sizeof fa, "%s/force_active", node);
        if (access(fa, F_OK) == 0) {
            if (uf_active_bit(node)) {
                g_uf_miss = 0;
            } else {
                if (++g_uf_miss >= 3) {
                    uf_release("系统收回 force_active");
                    uf_cool(60);
                    return;
                }
                if (write_str(fa, "1\n") < 0) {
                    uf_release("force_active 写不进");
                    uf_cool(300);
                }
                return;
            }
        }
        if (g_uf_ma < 800) {
            int cur = 0, ua = g_uf_ua;
            int rrc = uf_read_pinned(node, &cur, &ua, 1);
            if (rrc == 0 && cur >= 800 && cur <= 12000) {
                g_uf_ma = cur > 6000 ? 6000 : cur;
                g_uf_ua = ua;
            } else {
                uf_release("票值异常");
                uf_soft(rrc < 0 ? 120 : 20);
                return;
            }
        }
        int mv = 0;
        if (uf_batt_mv(&mv) < 0) return;
        /* 逼近 OVP 软线时先压到 1500mA 消除 IR 抬升；到 ovp_mv-35 主动交还 + 60s 冷却（不写 ovp.hold）。 */
        {
            int warn = g_c.ovp_mv;
            if (warn < 4300 || warn > 4650) warn = OVP_WARN_DEF;
            if (mv >= warn - 35) {
                char msg[64];
                snprintf(msg, sizeof msg, "端电压 %dmV 逼近红线", mv);
                uf_release(msg);
                uf_cool(60);
                return;
            }
            if (mv >= g_c.ufcs_mv + 120 && g_uf_ma > 1500) {
                g_uf_ma = 1500;
                if (uf_put(node, g_uf_ma, g_uf_ua) == 0) {
                    g_uf_clamp = 0;
                    char sb[64];
                    snprintf(sb, sizeof sb, "%s %d %d\n", proto, g_uf_ma, mv);
                    write_str(g_uf_state, sb);
                    log_msg("I", "charge", "UFCS 逼近红线：端电压 %dmV，票值压到 1500mA", mv);
                    return;
                }
                uf_release("票值写不进");
                return;
            }
        }
        int nxt = uf_next(g_uf_ma, mv);
        if (nxt != g_uf_ma) {
            if (uf_put(node, nxt, g_uf_ua) < 0) { uf_release("票值写不进"); return; }
            g_uf_ma = nxt;
            g_uf_clamp = 0;
            char sb[64];
            snprintf(sb, sizeof sb, "%s %d %d\n", proto, g_uf_ma, mv);
            write_str(g_uf_state, sb);
            return;
        }
        if (mv < g_c.ufcs_mv - 80) {
            int cur = 0, ua = g_uf_ua;
            if (uf_read_pinned(node, &cur, &ua, 1) == 0 && cur < g_uf_ma) {
                if (g_uf_clamp < 3) {
                    if (uf_put(node, g_uf_ma, g_uf_ua) < 0) { uf_release("票值写不进"); return; }
                    g_uf_clamp++;
                } else if (cur >= 800) {
                    g_uf_ma = cur;
                    g_uf_clamp = 0;
                    char sb[64];
                    snprintf(sb, sizeof sb, "%s %d %d\n", proto, g_uf_ma, mv);
                    write_str(g_uf_state, sb);
                }
            } else {
                g_uf_clamp = 0;
            }
        } else {
            g_uf_clamp = 0;
        }
        return;
    }

    if (!g_c.ufcs_auto) return;
    if (access(g_uf_hold, F_OK) == 0) return;
    char st[32];
    batt_status(st, sizeof st);
    if (strcmp(st, "Charging") != 0) {
        unlink(g_uf_soft);
        g_uf_soft_log_at = 0;
        return;
    }
    if (prc < 0) return;
    if (!g_screen_on) return;
    int bt = batt_temp_ps();
    if (bt <= -100 || bt >= g_c.ufcs_t) return;
    if (!uf_cool_ok()) return;
    if (!uf_soft_ok()) return;
    int mv = 0;
    if (uf_batt_mv(&mv) < 0) return;
    uf_engage(proto);
}

static void chg_snapshot(int charging)
{
    char line[384], sig[384], st[32] = "?";
    long now = (long)time(NULL);

    /* 1 级是「事件」：插电/停充/每 10 分钟的快照本来就属于事件，锁在 2 级
     * 等于用户默认配置下日志里完全没有功率（3.1.13 的 PLG110 那份 [chg] 为 0）。 */
    if (g_c.log_level < 1) return;
    /* 没充电时降频，但插拔状态变化（如刚拔线）必须立即记录 */
    if (charging == g_chg_last_chg && !charging && now - g_chg_scan < 30) return;
    g_chg_last_chg = charging;
    g_chg_scan = now;

    batt_status(st, sizeof st);
    chg_line(line, sizeof line, sig, sizeof sig);
    const char *key = sig;

    const char *why = g_chg_key[0] ? "变化" : "首帧";
    if (strcmp(g_chg_last_st, st)) {
        snprintf(g_chg_last_st, sizeof g_chg_last_st, "%s", st);
        if (g_chg_key[0]) {
            if (!strcmp(st, "Full")) why = "充满";
            else why = charging ? "插电" : "停充";
        } else {
            why = "首帧";
        }
    }

    if (!strcmp(key, g_chg_key)) {
        /* 值没变就只在充电中每 10 分钟补一条，避免刷屏 */
        if (charging && now - g_chg_at >= 600) {
            log_msg("I", "chg", "定时 %s", line);
            g_chg_at = now;
        }
        return;
    }
    log_msg("I", "chg", "%s %s", why, line);
    snprintf(g_chg_key, sizeof g_chg_key, "%s", key);
    snprintf(g_chg_last, sizeof g_chg_last, "%s", line);
    g_chg_at = now;
}

static long volt_pack(long vbat_mv, int cells)
{
    if (cells == 2 && vbat_mv >= 2500 && vbat_mv <= 5000) return vbat_mv * 2;
    return vbat_mv;
}

static long batt_pwr_w(void)
{
    long vbat_raw = -1;
    if (ps_num("voltage_now", &vbat_raw) < 0 || vbat_raw <= 0) return -1;
    long vbat_uv = uv_norm(vbat_raw);
    if (vbat_uv <= 0) return -1;
    int cells = cells_resolve(vbat_uv);
    long vpack_mv = volt_pack(vbat_uv / 1000, cells);
    long ibat_ma = labs(chg_current()) / 1000;
    return (long)(((long long)ibat_ma * (long long)vpack_mv) / 1000000LL);
}

static const char *pd_band_str(int b)
{
    if (b >= 3) return "10V+";
    if (b == 2) return "9V";
    if (b == 1) return "5V";
    return "?";
}

/* 掉功率/输入降档事件监视（2 秒切片调用，只记不改） */
static void pwr_drop_detail(char *out, size_t n)
{
    char udir[MAXPATH] = "", fcc[MAXPATH] = "", vbuf[32] = "?/?", fbuf[24] = "?";
    const char *vp[2] = {
        g_uf_proto[0] ? g_uf_proto : "ufcs",
        (!strcmp(g_uf_proto, "pps")) ? "ufcs" : "pps"
    };
    for (int i = 0; i < 2; i++) {
        if (uf_locate(vp[i], udir, sizeof udir) == 0) {
            char fv_p[MAXPATH + 64], fa_p[MAXPATH + 64];
            int fv = -1, fa = -1;
            snprintf(fv_p, sizeof fv_p, "%s/force_val", udir);
            snprintf(fa_p, sizeof fa_p, "%s/force_active", udir);
            if (read_int(fv_p, &fv) == 0 && read_int(fa_p, &fa) == 0)
                snprintf(vbuf, sizeof vbuf, "%d/%d", fv, fa);
            else if (read_int(fv_p, &fv) == 0)
                snprintf(vbuf, sizeof vbuf, "%d/?", fv);
            else if (read_int(fa_p, &fa) == 0)
                snprintf(vbuf, sizeof vbuf, "?/%d", fa);
            break;
        }
    }
    if (scr_fcc_node(fcc, sizeof fcc) == 0) {
        int raw = -1;
        if (read_int(fcc, &raw) == 0) snprintf(fbuf, sizeof fbuf, "%d", raw);
    }
    snprintf(out, n, "vote=%s fcc=%s lease=%s",
             vbuf, fbuf, access(g_uf_lease, F_OK) == 0 ? "on" : "-");
}

static void pwr_drop_watch(void)
{
    static int g_pd_miss = 0;
    static int g_pd_prev_w = -1;
    static int g_pd_low = 0;
    static int g_pd_vband = 0;
    static long g_pd_drop_at = 0;
    static long g_pd_vdrop_at = 0;

    if (g_c.log_level < 1) return;

    char st[32];
    batt_status(st, sizeof st);
    if (strcmp(st, "Charging") != 0) {
        if (++g_pd_miss >= 2) {
            g_pd_prev_w = -1;
            g_pd_low = 0;
            g_pd_vband = 0;
        }
        return;
    }
    g_pd_miss = 0;

    long vusb = -1;
    char p[MAXPATH + 64];
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/voltage_now", g_oplus_usb), path_num(p, &vusb) < 0)) {
        snprintf(p, sizeof p, "%s/usb/voltage_now", g_ps);
        path_num(p, &vusb);
    }
    if (vusb > 0) vusb = uv_norm(vusb);
    int band = 0;
    if (vusb >= 10000000L) band = 3;
    else if (vusb >= 7000000L) band = 2;
    else if (vusb >= 4000000L) band = 1;

    long now = uf_now_s();
    int prev_band = g_pd_vband;
    if (band >= 1) g_pd_vband = band;
    if (prev_band >= 2 && band >= 1 && band < prev_band) {
        if (g_pd_vdrop_at == 0 || now < g_pd_vdrop_at || now - g_pd_vdrop_at >= 30) {
            char det[128];
            g_pd_vdrop_at = now ? now : 1;
            pwr_drop_detail(det, sizeof det);
            log_msg("W", "charge", "输入降档：%s → %s (%s)", pd_band_str(prev_band), pd_band_str(band), det);
        }
    }

    long vbat_raw = -1;
    if (ps_num("voltage_now", &vbat_raw) < 0 || vbat_raw <= 0) return;
    long vbat_uv = uv_norm(vbat_raw);
    if (vbat_uv <= 0) return;
    int cells = cells_resolve(vbat_uv);
    long vpack_mv = volt_pack(vbat_uv / 1000, cells);
    long ibat_ma = labs(chg_current()) / 1000;
    int pb = (int)(((long long)ibat_ma * vpack_mv) / 1000000LL);

    int prev = g_pd_prev_w;
    g_pd_prev_w = pb;
    if (prev >= 12 && pb <= prev / 2) {
        if (g_pd_drop_at == 0 || now < g_pd_drop_at || now - g_pd_drop_at >= 30) {
            char det[128];
            g_pd_drop_at = now ? now : 1;
            pwr_drop_detail(det, sizeof det);
            log_msg("W", "charge", "掉功率：%dW → %dW (%s)", prev, pb, det);
        }
        g_pd_low = 1;
    } else if (g_pd_low && pb >= 12) {
        g_pd_low = 0;
        log_msg("I", "charge", "功率恢复：%dW", pb);
    }
}

/* ------------------------------------------------------------------ 电压红线 */

static int g_ovp_n = 0;

static int usb_present(void)
{
    char p[MAXPATH + 64], b[32];
    const char *names[] = { "online", "present", NULL };
    int saw_zero = 0;
    for (int t = 0; t < 2; t++) {
        const char *base = (t == 0) ? g_oplus_usb : g_ps;
        if (!base[0]) continue;
        for (int i = 0; names[i]; i++) {
            if (t == 0) snprintf(p, sizeof p, "%s/%s", base, names[i]);
            else        snprintf(p, sizeof p, "%s/usb/%s", base, names[i]);
            if (read_line(p, b, sizeof b) == 0 && b[0]) {
                char *e = b + strlen(b);
                while (e > b && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
                if (!strcmp(b, "1") || !strcmp(b, "Y") || !strcmp(b, "y") ||
                    !strcmp(b, "yes") || !strcmp(b, "true")) return 1;
                if (!strcmp(b, "0") || !strcmp(b, "N") || !strcmp(b, "n") ||
                    !strcmp(b, "no") || !strcmp(b, "false")) saw_zero = 1;
            }
        }
    }
    if (saw_zero) return 0;

    long vusb = -1;
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/voltage_now", g_oplus_usb), path_num(p, &vusb) < 0)) {
        snprintf(p, sizeof p, "%s/usb/voltage_now", g_ps);
        path_num(p, &vusb);
    }
    if (vusb > 0) vusb = uv_norm(vusb);
    if (vusb >= 4000000L && chg_input(1, -1, 0) >= 100000L) return 1;

    char st[32] = "";
    batt_status(st, sizeof st);
    return (!strcmp(st, "Charging") || !strcmp(st, "Full")) ? 1 : 0;
}

static int ovp_mv(void)
{
    long v = 0;
    if (ps_num("voltage_now", &v) < 0 || v <= 0) return -1;
    long v_uv = uv_norm(v);
    long mv = v_uv / 1000;
    if (mv < 3000) return -1;
    if (mv >= 6000) {
        int n = cells_resolve(v_uv);
        if (n >= 2) mv /= n;
    }
    return (int)mv;
}

static void ovp_fire(int mv, int hard, int warn)
{
    char b[96];
    snprintf(b, sizeof b, "%ld|%d|%s\n", (long)uf_now_s(), mv, hard ? "hard" : "soft");
    write_str(g_ovp_hold, b);
    g_ovp_n = 0;
    uf_release("电压红线");
    if (scr_active()) scr_release_ex(1);
    if (hard)
        log_msg("W", "charge", "电压红线：%dmV 触发（硬线 %dmV 单拍），已撤票与 FCC 交还原厂，锁存到拔线",
                mv, OVP_HARD);
    else
        log_msg("W", "charge", "电压红线：%dmV 触发（连两拍超 %dmV），已撤票与 FCC 交还原厂，锁存到拔线",
                mv, warn);
}

static void ovp_tick(void)
{
    if (!g_c.ovp_guard) {
        if (access(g_ovp_hold, F_OK) == 0) unlink(g_ovp_hold);
        g_ovp_n = 0;
        return;
    }
    if (!usb_present()) {
        if (access(g_ovp_hold, F_OK) == 0) {
            unlink(g_ovp_hold);
            g_ovp_n = 0;
            log_msg("I", "charge", "电压红线：已拔线，锁存解除");
        }
        return;
    }
    if (access(g_ovp_hold, F_OK) == 0) return;

    int mv = ovp_mv();
    if (mv < 0) return;
    if (mv <= OVP_RELEASE) { g_ovp_n = 0; return; }

    int warn = g_c.ovp_mv;
    if (warn < 4300 || warn > 4650) warn = OVP_WARN_DEF;
    if (mv >= OVP_HARD) { ovp_fire(mv, 1, warn); return; }
    if (mv >= warn) {
        if (++g_ovp_n >= 2) ovp_fire(mv, 0, warn);
        return;
    }
    g_ovp_n = 0;
}

/* ------------------------------------------------------------------ 屏幕 */

/* 收集所有亮度节点，只扫一次。
 * 不能"取第一个存在的就完事"：PJD110 的 panel0-backlight/actual_brightness
 * 恒为 0，排在前面的节点一旦是这种，屏幕就永远判成灭屏。全部读到 0 才算灭屏。 */
static void screen_scan(void)
{
    struct dirent *de;
    DIR *d;
    int n = 0;
    char p[MAXPATH];

    if (g_bl_cnt > 0) return;
    if (g_bl_cnt == 0 && g_bl_tries >= 8) return;
    g_bl_tries++;
    if ((d = opendir(g_bl))) {
        while ((de = readdir(d)) && n < 16) {
            if (de->d_name[0] == '.') continue;
            snprintf(p, sizeof p, "%s/%s/actual_brightness", g_bl, de->d_name);
            if (access(p, F_OK) == 0) { snprintf(g_bl_list[n], MAXPATH, "%s", p); n++; }
        }
        rewinddir(d);
        while ((de = readdir(d)) && n < 16) {
            if (de->d_name[0] == '.') continue;
            snprintf(p, sizeof p, "%s/%s/brightness", g_bl, de->d_name);
            if (access(p, F_OK) == 0) { snprintf(g_bl_list[n], MAXPATH, "%s", p); n++; }
        }
        closedir(d);
    }
    /* /sys/class/backlight 是空的机型（亮度走 leds 或 panel 子节点），
     * 再试几个常见落点，否则整台机器判不出屏幕状态。 */
    if (n == 0) {
        static const char *rel[] = {
            "/sys/class/leds/lcd-backlight/actual_brightness",
            "/sys/class/leds/lcd-backlight/brightness",
            "/sys/class/leds/lcd/brightness",
            "/sys/class/backlight/panel0-backlight/brightness",
            NULL
        };
        char q[MAXPATH];
        for (int i = 0; rel[i] && n < 16; i++) {
            snprintf(q, sizeof q, "%s%s", g_sys, rel[i]);
            if (access(q, F_OK) == 0) { snprintf(g_bl_list[n], MAXPATH, "%s", q); n++; }
        }
    }
    g_bl_cnt = n;
}

static int screen_sample(void)
{
    int i, v, max = -1;

    screen_scan();
    for (i = 0; i < g_bl_cnt; i++) {
        int x;
        if (read_int(g_bl_list[i], &x) != 0) continue;
        if (x > max) max = x;
    }
    if (max >= 0) return max > 0 ? 1 : 0;
    if (g_fb_path[0]) {
        if (read_int(g_fb_path, &v) == 0) return v == 0 ? 1 : 0;
    } else if (g_fb_tries < 8) {
        static const char *fb_rel[] = {
            "/sys/class/graphics/fb0/blank",
            "/sys/devices/virtual/graphics/fb0/blank",
            "/sys/graphics/fb0/blank",
            NULL
        };
        char q[MAXPATH];
        g_fb_tries++;
        for (int k = 0; fb_rel[k]; k++) {
            if (k == 0 && g_fb[0]) snprintf(q, sizeof q, "%s", g_fb);
            else snprintf(q, sizeof q, "%s%s", g_sys, fb_rel[k]);
            if (read_int(q, &v) == 0) {
                snprintf(g_fb_path, sizeof g_fb_path, "%s", q);
                return v == 0 ? 1 : 0;
            }
        }
    }
    return -1;
}

/* 与 sd_screen_tick 一致：连续两次读到暗才算息屏，避免息屏瞬间的抖动 */
static void screen_tick(void)
{
    int prev = g_screen_on;
    int on = screen_sample();
    if (on < 0) { g_screen_on = 1; g_screen_n = 0; }
    else if (on) { g_screen_on = 1; g_screen_n = 0; }
    else {
        g_screen_n++;
        if (g_screen_n >= 2) g_screen_on = 0;
    }
    /* 翻转记一条：延迟释放与轮询间隔都挂在屏幕状态上，出问题先看这一行 */
    if (prev != g_screen_on)
        log_msg("I", "screen", "%s（节点数=%d）", g_screen_on ? "亮屏" : "熄屏", g_bl_cnt);
}

/* ------------------------------------------------------------------ 电池伪装 */

static int batt_sp_mounted(void)
{
    if (g_batt_sp_on || g_charge_batt_sp || g_spoof_ok[SC_BATT]) return 1;
    char bl[320];
    snprintf(bl, sizeof bl, "%s/spoof.batt.list", g_run);
    return access(bl, F_OK) == 0;
}

static void batt_sp_off(void)
{
    spoof_clear_scope(SC_BATT);
    g_batt_sp_on = 0;
    g_batt_sp_last = 0;
    g_charge_batt_sp = 0;
}

static void charge_batt_spoof(void)
{
    if (strcmp(g_c.temp_mode, "charge") || g_c.batt_spoof > 0) {
        g_charge_batt_hot = 0;
        g_charge_batt_unreadable = 0;
        return;
    }

    int stop = g_c.batt_stop_chg;
    if (stop < 36 || stop > 50) stop = 40;

    int real = batt_temp_ps();
    if (real < 10) {
        int was_on = batt_sp_mounted();
        if (was_on) batt_sp_off();
        if (!g_charge_batt_unreadable) {
            g_charge_batt_unreadable = 1;
            if (was_on)
                log_msg("W", "thermal",
                        "充电电池伪装：电池真实温度不可读，已撤销电池伪装");
        }
        return;
    }
    g_charge_batt_unreadable = 0;

    if (g_charge_batt_hot) {
        if (real <= stop - 3) {
            g_charge_batt_hot = 0;
            log_msg("I", "thermal",
                    "充电电池伪装恢复：真实 %d℃ ≤ %d℃", real, stop - 3);
        } else {
            if (batt_sp_mounted()) batt_sp_off();
            return;
        }
    }

    if (real >= stop) {
        g_charge_batt_hot = 1;
        if (batt_sp_mounted()) {
            batt_sp_off();
            log_msg("W", "thermal",
                    "充电电池伪装熔断：真实 %d℃ ≥ %d℃，已撤销电池伪装（降至 %d℃ 恢复）",
                    real, stop, stop - 3);
        } else {
            log_msg("W", "thermal",
                    "充电电池伪装暂停：真实 %d℃ ≥ %d℃（降至 %d℃ 恢复）",
                    real, stop, stop - 3);
        }
        return;
    }

    int tgt = g_c.shell_temp;
    if (tgt < 20) tgt = 20;
    if (tgt > 33) tgt = 33;

    if (real <= tgt) {
        if (g_charge_batt_sp && real < tgt) batt_sp_off();
        return;
    }

    if (tgt == g_batt_sp_last && g_batt_sp_on) { g_charge_batt_sp = 1; return; }
    if (spoof_apply(SC_BATT, tgt, 1) == 0) {
        g_batt_sp_last = tgt;
        g_batt_sp_on = 1;
        g_charge_batt_sp = 1;
    }
}

static void batt_sp_guard(void)
{
    int want = g_c.batt_spoof;
    if (want <= 0) {
        g_batt_sp_hot = 0;
        g_batt_sp_unreadable = 0;
        if (!strcmp(g_c.temp_mode, "charge") && g_charge_batt_sp) return;
        if (g_batt_sp_on) batt_sp_off();
        g_charge_batt_sp = 0;
        return;
    }
    if (want < 20 || want > 45) {
        g_batt_sp_hot = 0;
        g_batt_sp_unreadable = 0;
        batt_sp_off();
        return;
    }
    if (!strcmp(g_c.temp_mode, "off")) {
        g_batt_sp_hot = 0;
        g_batt_sp_unreadable = 0;
        batt_sp_off();
        return;
    }
    if (!strcmp(g_c.temp_mode, "charge")) {
        char st[32];
        batt_status(st, sizeof st);
        if (strcmp(st, "Charging") && strcmp(st, "Full")) {
            g_batt_sp_hot = 0;
            g_batt_sp_unreadable = 0;
            if (batt_sp_mounted()) batt_sp_off();
            return;
        }
    }

    int stop = g_c.batt_stop;
    if (stop < 36 || stop > 50) stop = 44;

    int real = batt_temp_ps();
    if (real < 10) {
        int was_on = batt_sp_mounted();
        if (was_on) batt_sp_off();
        if (!g_batt_sp_unreadable) {
            g_batt_sp_unreadable = 1;
            if (was_on)
                log_msg("W", "thermal",
                        "电池伪装：电池真实温度不可读，已撤销电池伪装");
        }
        return;
    }
    g_batt_sp_unreadable = 0;

    if (g_batt_sp_hot) {
        if (real <= stop - 3) {
            g_batt_sp_hot = 0;
            log_msg("I", "thermal",
                    "电池伪装恢复：真实 %d℃ ≤ %d℃", real, stop - 3);
        } else {
            if (batt_sp_mounted()) batt_sp_off();
            return;
        }
    }

    if (real >= stop) {
        g_batt_sp_hot = 1;
        if (batt_sp_mounted()) {
            batt_sp_off();
            log_msg("W", "thermal",
                    "电池伪装熔断：真实 %d℃ ≥ %d℃，已撤销电池伪装（降至 %d℃ 恢复）",
                    real, stop, stop - 3);
        } else {
            log_msg("W", "thermal",
                    "电池伪装暂停：真实 %d℃ ≥ %d℃（降至 %d℃ 恢复）",
                    real, stop, stop - 3);
        }
        return;
    }

    if (want == g_batt_sp_last && g_batt_sp_on) return;
    if (spoof_apply(SC_BATT, want, 1) == 0) {
        g_batt_sp_last = want;
        g_batt_sp_on = 1;
    }
}

/* ------------------------------------------------------------------ 遥测 */

/* 面板靠这个文件判断"守护在跑 + 真实温度"，缺了就只能实时读，会读到伪装值 */
static void telemetry(void)
{
    char line[320];
    snprintf(line, sizeof line, "%d %s %s %s %s %s %d\n",
             up_ticks(),
             g_tl_real[0] ? g_tl_real : "-",
             g_tl_lim[0] ? g_tl_lim : "-",
             g_tl_zone[0] ? g_tl_zone : "-",
             g_tl_out[0] ? g_tl_out : "-",
             g_c.temp_mode[0] ? g_c.temp_mode : "off",
             g_emul_ok);
    write_str(g_sensor, line);
}

static void hb_write(void)
{
    char b[64];
    snprintf(b, sizeof b, "%d %d\n", up_ticks(), (int)getpid());
    write_str(g_hb, b);
}

/* ------------------------------------------------------------------ 壳温目标 */

/* 与 sd_shell_target 一致：把壳温上报压到屏障下方，留 gap 并随余量爬升 */
static int shell_target(void)
{
    int base = g_c.shell_temp;

    g_tl_out[0] = 0;
    g_tl_real[0] = 0;
    g_tl_lim[0] = 0;
    g_tl_zone[0] = 0;

    /* 真实读数只用于遥测与日志，不再参与决策 */
    int cur = -1000;
    int bz = -1;
    if (pick_batt_zone(&bz) == 0) {
        const char *nm = strrchr(g_z[bz].path, '/');
        snprintf(g_tl_zone, sizeof g_tl_zone, "%s", nm ? nm + 1 : g_z[bz].path);
        /* 电池伪装开着时要读电量计，否则拿到的是自己写的假值 */
        if (sentinel_temp(bz, &cur) < 0) cur = -1000;
        if (g_batt_ps || batt_spoof_on()) snprintf(g_tl_zone, sizeof g_tl_zone, "battery(ps)");
    } else {
        int v = batt_temp_ps();
        if (v > -100) {
            cur = v;
            snprintf(g_tl_zone, sizeof g_tl_zone, "battery(ps)");
        } else {
            int si = -1, sc = 0;
            if (pick_sentinel(&si, &sc) == 0) {
                const char *nm = strrchr(g_z[si].path, '/');
                snprintf(g_tl_zone, sizeof g_tl_zone, "%s", nm ? nm + 1 : g_z[si].path);
                if (sentinel_temp(si, &cur) < 0) cur = -1000;
            }
        }
    }
    if (cur > -100) {
        g_temp_fail = 0;
        snprintf(g_tl_real, sizeof g_tl_real, "%d", cur);
    } else {
        g_temp_fail++;
    }

    /* 极速模式：恒定伪装，不看真实温度、不设温度墙。
     * 下限 20℃：再低不少平台判 NTC 开路，反而锁 5V/500mA，比不伪装更慢。 */
    if (base < 20) base = 20;
    if (base > 33) base = 33;
    snprintf(g_tl_out, sizeof g_tl_out, "%d", base);
    return base;
}

/* 与 sd_charge_tick 一致：只有电芯没到 fast_cap 才接管壳温 */
static void charge_tick(void)
{
    char st[32];
    batt_status(st, sizeof st);
    if (strcmp(st, "Charging") && strcmp(st, "Full")) {
        shell_emul(0);
        if (g_charge_batt_sp || (g_c.batt_spoof <= 0 && batt_sp_mounted())) batt_sp_off();
        g_charge_batt_hot = 0;
        g_charge_batt_unreadable = 0;
        g_tl_real[0] = g_tl_out[0] = g_tl_lim[0] = g_tl_zone[0] = 0;
        return;
    }
    /* 不设电量阈值：插着电就一直伪装，充到 100% 也不再交还 */
    shell_emul(shell_target());
    charge_batt_spoof();
}

/* ------------------------------------------------------------------ 高刷 */

static const char *tmo_bin(void)
{
    if (access("/system/bin/timeout", X_OK) == 0) return "/system/bin/timeout";
    if (access("/usr/bin/timeout", X_OK) == 0) return "/usr/bin/timeout";
    return NULL;
}

static int cmd_run_tmo(const char *cmd, int sec)
{
    const char *tb = tmo_bin();
    char buf[512];
    if (tb && sec > 0 && snprintf(buf, sizeof buf, "%s %d %s", tb, sec, cmd) < (int)sizeof buf)
        return system(buf);
    return system(cmd);
}

static int cmd_capture(const char *cmd, char *out, size_t n)
{
    const char *tb = tmo_bin();
    char buf[512];
    const char *run = cmd;
    out[0] = 0;
    if (tb && snprintf(buf, sizeof buf, "%s 8 %s", tb, cmd) < (int)sizeof buf)
        run = buf;
    FILE *p = popen(run, "r");
    if (!p) return -1;
    size_t o = 0;
    int ch;
    while ((ch = fgetc(p)) != EOF && o < n - 1) out[o++] = (char)ch;
    out[o] = 0;
    int rc = pclose(p);
    if (rc != 0) { out[0] = 0; return -1; }
    return out[0] ? 0 : -1;
}

static int hz_want(void)
{
    if (!strcmp(g_c.hz, "off") || !g_c.hz[0]) return 0;
    for (const char *p = g_c.hz; *p; p++)
        if (*p < '0' || *p > '9') return 0;
    int v = atoi(g_c.hz);
    return v > 0 ? v : 0;
}

static int hz_read_pair(int *peak, int *mn)
{
    char out[8192];
    *peak = -1;
    *mn = -1;
    if (cmd_capture("settings list system 2>/dev/null", out, sizeof out) < 0) return -1;
    char *p = out;
    while (*p) {
        char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if (len > 18 && !strncmp(p, "peak_refresh_rate=", 18)) *peak = (int)(strtod(p + 18, NULL) + 0.5);
        else if (len > 17 && !strncmp(p, "min_refresh_rate=", 17)) *mn = (int)(strtod(p + 17, NULL) + 0.5);
        if (!nl) break;
        p = nl + 1;
    }
    return 0;
}

static int hz_lowpower(void)
{
    char out[64];
    if (cmd_capture("settings get global low_power 2>/dev/null", out, sizeof out) < 0) return 1;
    char *s = out;
    while (*s == ' ' || *s == '\t') s++;
    char *e = s + strlen(s);
    while (e > s && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;
    return (!strcmp(s, "0") || !strcmp(s, "null")) ? 0 : 1;
}

static void hz_mcfr_on(void)
{
    if (!g_c.hz_prev_mcfr[0]) {
        char out[64] = "";
        cmd_capture("settings get secure match_content_frame_rate 2>/dev/null", out, sizeof out);
        char *e = out + strlen(out);
        while (e > out && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
        if (!out[0]) snprintf(out, sizeof out, "none");
        snprintf(g_c.hz_prev_mcfr, sizeof g_c.hz_prev_mcfr, "%s", out);
        state_set("hz_prev_mcfr", g_c.hz_prev_mcfr);
    }
    if (cmd_run_tmo("settings put secure match_content_frame_rate 1 2>/dev/null", 8) < 0) { /* 无 settings 命令 */ }
    if (cmd_run_tmo("cmd display set-match-content-frame-rate-policy 1 >/dev/null 2>&1", 8) < 0) { /* 无 cmd 命令 */ }
}

/* 返回：0 无需处理 / 1 已补写 / 2 被拒绝 / 3 省电模式接管 */
static int hz_guard(void)
{
    static int g_hz_target = 0;
    static long g_hz_retry = 0;
    if (!g_c.hz_hard) { g_hz_target = 0; g_hz_bad = 0; g_hz_retry = 0; return 0; }
    int v = hz_want();
    if (!v) { g_hz_target = 0; return 0; }
    if (g_hz_target != v) { g_hz_target = v; g_hz_bad = 0; g_hz_retry = 0; }

    long now = uf_now_s();
    if (now < g_hz_retry) return 2;

    int peak = -1, mn = -1;
    if (hz_read_pair(&peak, &mn) < 0) return 2;
    if (peak == v && mn == v) { g_hz_bad = 0; return 0; }
    if (hz_lowpower()) return 3;

    char c[256];
    snprintf(c, sizeof c, "settings put system peak_refresh_rate %d 2>/dev/null", v);
    if (cmd_run_tmo(c, 8) < 0) { /* settings 不存在时忽略 */ }
    snprintf(c, sizeof c, "settings put system min_refresh_rate %d 2>/dev/null", v);
    if (cmd_run_tmo(c, 8) < 0) { /* settings 不存在时忽略 */ }
    hz_mcfr_on();

    if (hz_read_pair(&peak, &mn) == 0 && peak == v && mn == v) { g_hz_bad = 0; return 1; }
    g_hz_bad++;
    if (g_hz_bad >= 3) { g_hz_retry = now + 60; g_hz_bad = 0; }
    return 2;
}

static void hz_boot(void)
{
    if (g_sys[0]) return;
    int want = hz_want();
    if (!want) return;
    if (hz_lowpower()) return;

    int peak = -1, mn = -1;
    if (hz_read_pair(&peak, &mn) < 0) return;
    if (peak == want && mn == want) {
        if (g_c.hz_hard) hz_mcfr_on();
        return;
    }
    char c[256];
    snprintf(c, sizeof c, "settings put system peak_refresh_rate %d 2>/dev/null", want);
    if (cmd_run_tmo(c, 8) < 0) { /* settings 不存在时忽略 */ }
    snprintf(c, sizeof c, "settings put system min_refresh_rate %d 2>/dev/null", want);
    if (cmd_run_tmo(c, 8) < 0) { /* settings 不存在时忽略 */ }
    if (g_c.hz_hard) hz_mcfr_on();
    log_msg("I", "boot", "刷新率被系统重置，已补写 %dHz", want);
}

/* ------------------------------------------------------------------ 描述同步 */

/* 元模块（NoMount / Magic Mount / Mountify / Hybrid Mount）激活时，
 * 配置文件的清单记在 nm.list 而不是 mounts.list，shell 版也是这么分的。
 * 目录名与 lib/qc.sh 里的 SD_MM_DIRS / sd_nm_active 保持一致。 */
static const char *g_nm_dirs[] = { "/modules/meta-nomount", "/modules/nomount", NULL };

static const char *g_mm_dirs[] = {
    "/modules/meta-hybrid_mount", "/modules/hybrid_mount",
    "/modules/meta-magic_mount", "/modules/meta-magic_mount-rs",
    "/modules/meta-mm", "/modules/magic_mount", "/modules/mountify",
    NULL
};

/* 目录存在、且没有 disable / remove 标记才算激活 */
static int dir_active(const char *rel)
{
    char p[MAXPATH];
    struct stat st;

    snprintf(p, sizeof p, "%s%s", g_adb, rel);
    if (stat(p, &st) < 0 || !S_ISDIR(st.st_mode)) return 0;

    snprintf(p, sizeof p, "%s%s/disable", g_adb, rel);
    if (stat(p, &st) == 0) return 0;

    snprintf(p, sizeof p, "%s%s/remove", g_adb, rel);
    if (stat(p, &st) == 0) return 0;

    return 1;
}

static int nm_or_mm_active(void)
{
    for (int i = 0; g_nm_dirs[i]; i++)
        if (dir_active(g_nm_dirs[i])) return 1;
    for (int i = 0; g_mm_dirs[i]; i++)
        if (dir_active(g_mm_dirs[i])) return 1;
    return 0;
}

/* 非空行计数（nm.list 用，shell 版是 wc -l，不去重） */
static int count_lines(const char *path)
{
    char b[512];
    FILE *f = fopen(path, "r");
    if (!f) return 0;

    int n = 0;
    while (fgets(b, sizeof b, f)) {
        char *e = b;
        while (*e && *e != '\n' && *e != '\r') e++;
        *e = 0;
        if (*b) n++;
    }
    fclose(f);
    return n;
}

/* 与 shell 版的 sort -u | wc -l 对齐：同一路径重复挂载只算一项 */
static int count_uniq(const char *path)
{
    char b[256];
    static char seen[64][MAXPATH];
    int n = 0, nseen = 0;

    FILE *f = fopen(path, "r");
    if (!f) return 0;
    while (fgets(b, sizeof b, f)) {
        char *e = b;
        while (*e && *e != '\n' && *e != '\r') e++;
        *e = 0;
        if (!b[0]) continue;

        int dup = 0;
        for (int i = 0; i < nseen; i++)
            if (!strcmp(seen[i], b)) { dup = 1; break; }
        if (dup) continue;

        if (nseen < 64) {
            snprintf(seen[nseen], MAXPATH, "%s", b);
            nseen++;
        }
        n++;
    }
    fclose(f);
    return n;
}

static int mounts_count(void)
{
    char p[MAXPATH];

    /* 与 sd_desc_text 同一套分支：元模块激活且 nm.list 非空时用它 */
    if (nm_or_mm_active()) {
        snprintf(p, sizeof p, "%s/nm.list", g_data);
        int n = count_lines(p);
        if (n > 0) return n;
    }

    snprintf(p, sizeof p, "%s/mounts.list", g_data);
    return count_uniq(p);
}

static void desc_build(char *out, size_t n)
{
    char gear[64], shape[96];
    int mode_static = !strcmp(g_c.temp_mode, "static");
    int mode_charge = !strcmp(g_c.temp_mode, "charge");

    if (mode_charge) snprintf(gear, sizeof gear, "温度伪装 %d℃（仅充电）", g_c.shell_temp);
    else if (mode_static) snprintf(gear, sizeof gear, "温度伪装 %d℃", g_c.shell_temp);
    else snprintf(gear, sizeof gear, "温度伪装关闭");

    int hv = hz_want();
    /* 没开高刷就什么都不写：描述是摘要，「高刷关闭」没有信息量 */
    if (!hv) shape[0] = 0;
    else if (g_c.hz_hard) snprintf(shape, sizeof shape, " · 高刷 %dHz 锁定", hv);
    else snprintf(shape, sizeof shape, " · 高刷 %dHz", hv);

    int mt = mounts_count();
    /* 状态段：这里只可能是「运行中」——描述是守护自己写的。刚装完/没跑起来
     * 那两种由 customize.sh 和 action.sh 走 shell 版 sd_desc_text 落下去。 */
    if (mt > 0) snprintf(out, n, "✅ 运行中 · %s%s · 配置 %d 项", gear, shape, mt);
    else snprintf(out, n, "✅ 运行中 · %s%s · 配置未挂载", gear, shape);
}

/* module.prop 里某个键的值。只在启动时读一次，目前用于通道闸。 */
static int prop_key(const char *key, char *out, size_t n)
{
    if (!g_moddir[0]) return -1;
    char p[MAXPATH + 32];
    snprintf(p, sizeof p, "%s/module.prop", g_moddir);
    FILE *f = fopen(p, "r");
    if (!f) return -1;

    size_t kl = strlen(key);
    char line[MAXLINE];
    int rc = -1;
    while (fgets(line, sizeof line, f)) {
        if (strncmp(line, key, kl) || line[kl] != '=') continue;
        char *v = line + kl + 1;
        char *e = v + strlen(v);
        while (e > v && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
        snprintf(out, n, "%s", v);
        rc = 0;
        break;
    }
    fclose(f);
    return rc;
}

static void sync_desc(void)
{
    if (!g_moddir[0]) return;
    char prop[MAXPATH + 32];
    snprintf(prop, sizeof prop, "%s/module.prop", g_moddir);
    if (access(prop, F_OK) != 0) return;

    char want[256], cur[256] = "";
    desc_build(want, sizeof want);

    FILE *f = fopen(prop, "r");
    if (!f) return;
    char line[MAXLINE], buf[8192];
    size_t o = 0;
    int seen_desc = 0, ends_nl = 1;
    while (fgets(line, sizeof line, f)) {
        size_t ll = strlen(line);
        int n;
        ends_nl = (ll > 0 && line[ll - 1] == '\n');
        if (!strncmp(line, "description=", 12)) {
            char *e = line + ll;
            while (e > line && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
            snprintf(cur, sizeof cur, "%s", line + 12);
            n = snprintf(buf + o, sizeof buf - o, "description=%s\n", want);
            seen_desc = 1;
            ends_nl = 1;
        } else {
            n = snprintf(buf + o, sizeof buf - o, "%s", line);
        }
        if (n < 0 || (size_t)n >= sizeof buf - o) { fclose(f); return; }
        o += (size_t)n;
    }
    fclose(f);
    if (o == 0) return;
    if (!seen_desc) {
        int n = snprintf(buf + o, sizeof buf - o, "%sdescription=%s\n", ends_nl ? "" : "\n", want);
        if (n < 0 || (size_t)n >= sizeof buf - o) return;
        o += (size_t)n;
    }
    if (seen_desc && !strcmp(cur, want)) return;

    char tmp[MAXPATH + 48];
    snprintf(tmp, sizeof tmp, "%s.t.%d", prop, (int)getpid());
    if (write_str(tmp, buf) < 0) return;
    chmod(tmp, 0644);
    if (rename(tmp, prop) < 0) unlink(tmp);
}

/* ------------------------------------------------------------------ 伪装补齐 */

/* action.sh 在自己域里读不到温区时会把请求写进 spoof.pending，等守护补齐 */
static void spoof_pending(void)
{
    if (access(g_spoof_flag, F_OK) != 0) return;
    int n = 0;
    char b[32];
    if (read_line(g_spoof_flag, b, sizeof b) == 0) n = atoi(b);

    int ok = 1;
    if (g_c.core_temp >= 20) { if (spoof_apply(SC_CORE, g_c.core_temp, 1) < 0) ok = 0; }
    if (g_c.noncore_temp >= 20) { if (spoof_apply(SC_NONCORE, g_c.noncore_temp, 1) < 0) ok = 0; }

    if (ok) {
        unlink(g_spoof_flag);
        log_msg("I", "thermal", "守护补齐伪装请求（core=%d noncore=%d）",
                g_c.core_temp >= 20 ? g_c.core_temp : 0,
                g_c.noncore_temp >= 20 ? g_c.noncore_temp : 0);
    } else if (n >= 8) {
        unlink(g_spoof_flag);
        log_msg("W", "thermal", "伪装请求连续 8 次无法落地，已放弃");
    } else {
        snprintf(b, sizeof b, "%d\n", n + 1);
        write_str(g_spoof_flag, b);
    }
}

/* ------------------------------------------------------------------ 锁 */

static char g_lock[340];

/* 校验持锁 PID 是否仍为本守护（防异常重启后 PID 被无关进程复用） */
static int pid_is_daemon(int pid)
{
    if (pid <= 1 || pid == (int)getpid() || kill(pid, 0) != 0) return 0;

    char cp[64], cmd[256];
    snprintf(cp, sizeof cp, "/proc/%d/cmdline", pid);
    int fd = open(cp, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return (errno == ENOENT || errno == ESRCH) ? 0 : 1;

    ssize_t r = read(fd, cmd, sizeof cmd - 1);
    close(fd);
    if (r <= 0) return 0;
    for (ssize_t i = 0; i < r; i++) {
        if (cmd[i] == '\0') cmd[i] = ' ';
    }
    cmd[r] = 0;
    return strstr(cmd, "qcmon") != NULL || strstr(cmd, "service.sh") != NULL;
}

static void lock_acquire(void)
{
    snprintf(g_lock, sizeof g_lock, "%s/daemon.lock", g_run);
    if (mkdir(g_lock, 0755) < 0) {
        if (errno != EEXIST) return;
        char p[400], b[32] = "";
        snprintf(p, sizeof p, "%s/pid", g_lock);
        if (read_line(p, b, sizeof b) == 0) {
            int pid = atoi(b);
            if (pid_is_daemon(pid)) {
                fprintf(stderr, "qcmon: 已有实例 pid=%d\n", pid);
                exit(0);
            }
        }
        char q[400];
        snprintf(q, sizeof q, "%s/pid", g_lock);
        unlink(q);
        rmdir(g_lock);
        if (mkdir(g_lock, 0755) < 0) {
            fprintf(stderr, "qcmon: 获取锁失败（errno=%d）\n", errno);
            exit(0);
        }
    }
    char p[400], b[32];
    snprintf(p, sizeof p, "%s/pid", g_lock);
    snprintf(b, sizeof b, "%d\n", (int)getpid());
    write_str(p, b);
    snprintf(p, sizeof p, "%s/daemon.pid", g_run);
    write_str(p, b);
}

static void lock_release(void)
{
    if (!g_lock[0]) return;
    char p[400];
    snprintf(p, sizeof p, "%s/pid", g_lock);
    unlink(p);
    if (rmdir(g_lock) < 0) { /* 目录里有别的东西就留着 */ }
    snprintf(p, sizeof p, "%s/daemon.pid", g_run);
    unlink(p);
    snprintf(p, sizeof p, "%s/daemon.ver", g_run);
    unlink(p);
}

/* ------------------------------------------------------------------ 恢复 */

static void restore_all(void)
{
    spoof_clear();
    shell_emul(0);
    scr_release();
    uf_release("守护退出");
    unlock_restore();
    g_batt_sp_on = 0;
    log_msg("I", "daemon", "收到退出信号，伪装/屏幕/阶梯状态已还原");
}

/* ------------------------------------------------------------------ 主循环 */

static void paths_init(void)
{
    rp("/sys/class/power_supply", g_ps, sizeof g_ps);
    rp("/sys/class/thermal", g_therm, sizeof g_therm);

    /* 允许像 shell 版那样用 SD_ZONE_GLOB 指定温区，路径仍按 g_sys 加前缀 */
    const char *zg = getenv("SD_ZONE_GLOB");
    if (zg && *zg) {
        char tmp[MAXPATH];
        snprintf(tmp, sizeof tmp, "%s", zg);
        char *slash = strrchr(tmp, '/');
        if (slash) {
            *slash = 0;
            snprintf(g_therm, sizeof g_therm, "%s%s", g_sys, tmp);
            snprintf(g_zone_pref, sizeof g_zone_pref, "%s", slash + 1);
            char *star = strchr(g_zone_pref, '*');
            if (star) *star = 0;
        }
    }
    rp("/sys/class/graphics/fb0/blank", g_fb, sizeof g_fb);
    rp("/sys/class/oplus_chg/battery", g_oplus, sizeof g_oplus);
    {
        const char *ou = getenv("SD_OPLUS_USB");
        if (ou && *ou) snprintf(g_oplus_usb, sizeof g_oplus_usb, "%s", ou);
        else rp("/sys/class/oplus_chg/usb", g_oplus_usb, sizeof g_oplus_usb);
    }
    {
        const char *vt = getenv("SD_VOTABLE");
        if (vt && *vt) snprintf(g_votable, sizeof g_votable, "%s", vt);
        else rp("/proc/oplus-votable", g_votable, sizeof g_votable);
        const char *mm = getenv("SD_MMS");
        if (!mm || !*mm) mm = getenv("SD_OPLUS_MMS");
        if (mm && *mm) snprintf(g_oplus_mms, sizeof g_oplus_mms, "%s", mm);
        else rp("/sys/class/oplus_mms", g_oplus_mms, sizeof g_oplus_mms);
    }
    rp("/proc/shell-temp", g_shellproc, sizeof g_shellproc);

    const char *bl = getenv("SD_BL");
    if (bl && *bl) snprintf(g_bl, sizeof g_bl, "%s", bl);
    else rp("/sys/class/backlight", g_bl, sizeof g_bl);

    const char *fb = getenv("SD_FB");
    if (fb && *fb) snprintf(g_fb, sizeof g_fb, "%s", fb);

    const char *sp = getenv("SD_SPOOF_DIR");
    if (sp && *sp) snprintf(g_spoof_dir, sizeof g_spoof_dir, "%s", sp);

    snprintf(g_state, sizeof g_state, "%s/state.conf", g_data);
    snprintf(g_log, sizeof g_log, "%s/log.txt", g_data);
    snprintf(g_log_old, sizeof g_log_old, "%s/log.old.txt", g_data);
    snprintf(g_run, sizeof g_run, "%s/run", g_data);
    snprintf(g_scr_orig, sizeof g_scr_orig, "%s/scr.orig", g_run);
    snprintf(g_scr_way, sizeof g_scr_way, "%s/scr.way", g_run);
    snprintf(g_scr_fail, sizeof g_scr_fail, "%s/scr.fail", g_run);
    snprintf(g_scr_bad, sizeof g_scr_bad, "%s/scr.bad", g_run);
    snprintf(g_fcc_norm, sizeof g_fcc_norm, "%s/fcc.norm", g_run);
    snprintf(g_fcc_node, sizeof g_fcc_node, "%s/fcc.node", g_run);
    snprintf(g_unlock_orig, sizeof g_unlock_orig, "%s/unlock.orig", g_run);
    snprintf(g_uf_lease, sizeof g_uf_lease, "%s/ufcs.lease", g_run);
    snprintf(g_uf_hold, sizeof g_uf_hold, "%s/ufcs.hold", g_run);
    snprintf(g_uf_cool, sizeof g_uf_cool, "%s/ufcs.cool", g_run);
    snprintf(g_uf_soft, sizeof g_uf_soft, "%s/ufcs.soft", g_run);
    snprintf(g_uf_state, sizeof g_uf_state, "%s/ufcs.state", g_run);
    snprintf(g_uf_unit, sizeof g_uf_unit, "%s/ufcs.unit", g_data);
    snprintf(g_cur_unit, sizeof g_cur_unit, "%s/cur.unit", g_data);
    snprintf(g_ovp_hold, sizeof g_ovp_hold, "%s/ovp.hold", g_run);
    snprintf(g_spoof_flag, sizeof g_spoof_flag, "%s/spoof.pending", g_run);
    snprintf(g_sensor, sizeof g_sensor, "%s/sensor", g_run);
    snprintf(g_hb, sizeof g_hb, "%s/hb", g_run);
    snprintf(g_shell_fmt_path, sizeof g_shell_fmt_path, "%s/shell.fmt", g_run);
    snprintf(g_shell_state_path, sizeof g_shell_state_path, "%s/shell.state", g_run);
}

static void spoof_clear_core_nc_if_needed(int check_cfg)
{
    char cl[320], nl[320];
    snprintf(cl, sizeof cl, "%s/spoof.core.list", g_run);
    snprintf(nl, sizeof nl, "%s/spoof.noncore.list", g_run);
    int need = g_spoof_ok[SC_CORE] || g_spoof_ok[SC_NONCORE] ||
               access(cl, F_OK) == 0 || access(nl, F_OK) == 0;
    if (check_cfg && (g_c.core_temp >= 20 || g_c.noncore_temp >= 20)) need = 1;
    if (need) {
        spoof_clear_scope(SC_CORE);
        spoof_clear_scope(SC_NONCORE);
        g_core_last = g_nc_last = -1;
    }
}

/* core / noncore 伪装：shell 版也只在启动与配置变化时应用，不做每轮重贴。
 * 这里按"值变了才贴"，另加每 40 轮一次兜底重试（mount 被系统清掉时能自愈）。 */
static void apply_core_nc(int force)
{
    int c = g_c.core_temp >= 20 ? g_c.core_temp : 0;
    int n = g_c.noncore_temp >= 20 ? g_c.noncore_temp : 0;

    if (c) {
        if (force || c != g_core_last) {
            spoof_apply(SC_CORE, c, 0);
            g_core_last = c;
        }
    } else {
        g_core_last = -1;
        if (g_spoof_ok[SC_CORE]) {
            spoof_clear_scope(SC_CORE);
            if (n > 0) { g_nc_last = -1; g_spoof_force = 1; }
        }
    }

    if (n) {
        if (force || n != g_nc_last) {
            spoof_apply(SC_NONCORE, n, 0);
            g_nc_last = n;
        }
    } else {
        g_nc_last = -1;
        if (g_spoof_ok[SC_NONCORE]) {
            spoof_clear_scope(SC_NONCORE);
            if (c > 0) { g_spoof_force = 1; spoof_apply(SC_CORE, c, 0); }
        }
    }
}

/* 轮询间隔基本只看配置。3.1.12 及以前充电时一律压到 3s，为的是尽快把
 * cool_down 清零；现在 cool_down 只读，3 秒一次只剩耗电（每轮要把几十个
 * 温区读一遍），所以改回按配置走。
 * 例外：有伪装/接管在位时最多睡 10s —— 拔电、关开关要尽快还原，不能因为
 * 用户把 tick 设成 60 就干等一分钟。 */
static int next_tick(void)
{
    int t = g_c.tick;
    if (t > 10 && ((g_emul_last > 0 && g_emul_ok == 1) || g_spoof_ok[SC_BATT] ||
                   g_spoof_ok[SC_CORE] || g_spoof_ok[SC_NONCORE] || scr_active() ||
                   access(g_unlock_orig, F_OK) == 0 || access(g_uf_lease, F_OK) == 0))
        t = 10;
    return t;
}

static int g_hot_cut = 0;

/* 可选高温软件保护（默认 off）：真实温度 ≥ 阈值时临时撤回全部伪装与接管，降 3℃ 恢复 */
static int hot_cutoff_check(void)
{
    if (g_c.hot_cutoff < 42 || g_c.hot_cutoff > 55 || !strcmp(g_c.temp_mode, "off")) {
        g_hot_cut = 0;
        return 0;
    }

    int cur = batt_temp_ps();
    if (cur < -100) {
        int si = -1;
        if (pick_sentinel(&si, NULL) == 0) {
            int sv = 0;
            if (sentinel_temp(si, &sv) == 0) cur = sv;
        }
    }

    if (!g_hot_cut) {
        if (cur >= g_c.hot_cutoff) {
            g_hot_cut = 1;
            shell_emul(0);
            g_tl_out[0] = 0;
            g_tl_lim[0] = 0;
            if (scr_active()) scr_release();
            uf_release("高温保护");
            unlock_restore();
            char bl[320];
            snprintf(bl, sizeof bl, "%s/spoof.batt.list", g_run);
            if (g_batt_sp_on || access(bl, F_OK) == 0) batt_sp_off();
            spoof_clear_core_nc_if_needed(1);
            if (cur > -100) snprintf(g_tl_real, sizeof g_tl_real, "%d", cur);
            log_msg("W", "thermal",
                    "高温保护触发：真实 %d℃ ≥ %d℃，已临时撤回伪装与接管（降至 %d℃ 恢复）",
                    cur, g_c.hot_cutoff, g_c.hot_cutoff - 3);
        }
        return g_hot_cut;
    }

    if (cur > -100 && cur <= g_c.hot_cutoff - 3) {
        g_hot_cut = 0;
        log_msg("I", "thermal", "高温保护解除：真实 %d℃ ≤ %d℃，恢复策略",
                cur, g_c.hot_cutoff - 3);
        return 0;
    }
    if (cur > -100) snprintf(g_tl_real, sizeof g_tl_real, "%d", cur);
    g_tl_out[0] = 0;
    g_tl_lim[0] = 0;
    return 1;
}

/* 覆盖层兜底（仅真机非 sysroot 测试模式）：复用 lib/qc.sh 的 sd_mount_watch（含 NoMount 健康检查与 mw.hold 熔断） */
static void mount_watch_hook(void)
{
    if (g_sys[0] || !g_moddir[0]) return;
    char hold[MAXPATH + 16], lib[MAXPATH + 16];
    snprintf(hold, sizeof hold, "%s/mw.hold", g_run);
    if (access(hold, F_OK) == 0) return;
    snprintf(lib, sizeof lib, "%s/lib/qc.sh", g_moddir);
    if (access(lib, F_OK) != 0) return;
    pid_t pid = fork();
    if (pid == 0) {
        int fd = open("/dev/null", O_RDWR);
        if (fd >= 0) {
            dup2(fd, 0);
            dup2(fd, 1);
            dup2(fd, 2);
            if (fd > 2) close(fd);
        }
        execl("/system/bin/sh", "sh", "-c",
              "SD_DATA=\"$1\" SD_MODDIR=\"$2\" MODDIR=\"$2\" . \"$2/lib/qc.sh\"; sd_state_load; sd_mount_watch",
              "qc-mw", g_data, g_moddir, (char *)NULL);
        execl("/bin/sh", "sh", "-c",
              "SD_DATA=\"$1\" SD_MODDIR=\"$2\" MODDIR=\"$2\" . \"$2/lib/qc.sh\"; sd_state_load; sd_mount_watch",
              "qc-mw", g_data, g_moddir, (char *)NULL);
        _exit(127);
    } else if (pid > 0) {
        int st = 0;
        waitpid(pid, &st, 0);
    }
}

/* 一轮热路径。返回本轮该睡多久。 */
static int loop_once(int *mode_changed)
{
    static char last_mode[16] = "";

    conf_load();
    g_tick_n++;

    if (!g_scanned || g_temp_fail >= 2 || g_tick_n % 40 == 0) zones_scan();
    screen_tick();
    /* 屏幕判定只影响日志与轮询间隔，不再决定是否解除降流；每轮守护启动记一次 */
    {
        static int scr_logged = 0;
        if (!scr_logged) {
            scr_logged = 1;
            if (g_bl_cnt > 0)
                log_msg("I", "daemon", "屏幕 判定=%s 节点数=%d",
                        g_screen_on ? "亮" : "灭", g_bl_cnt);
            else
                log_msg("I", "daemon", "屏幕 无亮度节点，按亮屏处理");
        }
    }

    /* 启动瞬间 sysfs 常常还没就绪，那一次 charge nodes=0 会被读成「永久没节点」。
     * 这里隔一阵重新数一次，数量变了才记一条 —— 缓存的是候选路径，不是空结果。
     * 周期与 shell 的 service.sh（cnt % 4）对齐：两边不同步时，排查同一个问题
     * 会看到 1 分钟和 5 分钟两种延迟，很容易误判成"版本不同"。 */
    if (g_tick_n % 4 == 1) {
        curr_prepare();
        int ex = curr_existing();
        if (g_curr_ex >= 0 && ex != g_curr_ex)
            log_msg("I", "env", "charge nodes=%d/%d（存在/候选，重新探测）", ex, g_curr_n);
        g_curr_ex = ex;
    }

    if (g_tick_n == 1 || g_tick_n % 8 == 4) mount_watch_hook();

    char st[32];
    batt_status(st, sizeof st);
    int charging = !strcmp(st, "Charging") || !strcmp(st, "Full");
    if (strcmp(st, "Charging") != 0) g_cur_chg_t0 = -1;

    int hot_cut = hot_cutoff_check();
    chg_snapshot(charging);
    pwr_drop_watch();
    ovp_tick();

    if (!hot_cut) {
        uf_tick();
        scr_tick();
        unlock_tick();
        spoof_pending();
        batt_sp_guard();

        if (strcmp(g_c.temp_mode, last_mode)) {
            log_msg("I", "daemon", "温度模式: %s → %s",
                    last_mode[0] ? last_mode : "<无>", g_c.temp_mode);
            snprintf(last_mode, sizeof last_mode, "%s", g_c.temp_mode);
            /* 换模式后壳温缓存必须作废，否则新值恰好等于旧值时不写 */
            shell_emul_reset();
            if (mode_changed) *mode_changed = 1;
        }

        if (!strcmp(g_c.temp_mode, "static")) {
            int out = shell_target();
            shell_emul(out);
            apply_core_nc(g_tick_n % 40 == 0);
        } else if (!strcmp(g_c.temp_mode, "charge")) {
            if (charging) {
                charge_tick();
                apply_core_nc(g_tick_n % 40 == 0);
            } else {
                shell_emul(0);
                if (g_charge_batt_sp) batt_sp_off();
                g_charge_batt_hot = 0;
                g_charge_batt_unreadable = 0;
                g_tl_out[0] = 0;
                g_tl_lim[0] = 0;
                spoof_clear_core_nc_if_needed(0);
                int si = -1, sc = 0;
                if (pick_sentinel(&si, &sc) == 0) {
                    const char *nm = strrchr(g_z[si].path, '/');
                    snprintf(g_tl_zone, sizeof g_tl_zone, "%s", nm ? nm + 1 : g_z[si].path);
                    int cur = 0;
                    if (sentinel_temp(si, &cur) == 0) snprintf(g_tl_real, sizeof g_tl_real, "%d", cur);
                }
            }
        } else {
            /* off：什么都不接管，但遥测要有真实温度 */
            spoof_clear_core_nc_if_needed(0);
            shell_emul(0);
            g_tl_out[0] = 0;
            g_tl_lim[0] = 0;
            int si = -1, sc = 0;
            if (pick_sentinel(&si, &sc) == 0) {
                const char *nm = strrchr(g_z[si].path, '/');
                snprintf(g_tl_zone, sizeof g_tl_zone, "%s", nm ? nm + 1 : g_z[si].path);
                int cur = 0;
                if (sentinel_temp(si, &cur) == 0) snprintf(g_tl_real, sizeof g_tl_real, "%d", cur);
            }
        }
    }

    cool_tick();
    hb_write();
    telemetry();

    switch (hz_guard()) {
        case 1:
            if (g_tick_n % 4 == 1) log_msg("I", "daemon", "刷新率被系统改回，已补写");
            break;
        case 2:
            if (g_tick_n % 40 == 0) log_msg("I", "daemon", "刷新率写入被拒绝，已暂停补写（厂商锁定显示策略）");
            break;
        case 3:
            if (g_tick_n % 40 == 0) log_msg("I", "daemon", "省电模式开启，刷新率交回系统管理");
            break;
        default:
            break;
    }

    return next_tick();
}

/* ---------------------------------------------------------------- 环境头 */

static void getprop_v(const char *k, char *out, size_t n)
{
    char cmd[128], b[192];
    out[0] = 0;
    snprintf(cmd, sizeof cmd, "getprop %s 2>/dev/null", k);
    FILE *p = popen(cmd, "r");
    if (!p) return;
    if (fgets(b, sizeof b, p)) {
        b[strcspn(b, "\r\n")] = 0;
        snprintf(out, n, "%s", b);
    }
    pclose(p);
}

/* 目录下递归统计普通文件数；打不开返回 -1。 */
static int count_tree(const char *dir)
{
    DIR *d = opendir(dir);
    if (!d) return -1;
    int n = 0;
    struct dirent *de;
    char q[MAXPATH + 260];
    while ((de = readdir(d))) {
        struct stat st;
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        snprintf(q, sizeof q, "%s/%s", dir, de->d_name);
        if (lstat(q, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            int r = count_tree(q);
            if (r > 0) n += r;
        } else if (S_ISREG(st.st_mode)) {
            n++;
        }
    }
    closedir(d);
    return n;
}

/* mountinfo 的 root（第 4 列）是源文件在它所在文件系统内的路径，不含挂载点。
 * /data 是独立分区时，/data/adb/... 的 root 是 /adb/...，两种形态都认。 */
static int root_has_prefix(const char *root, const char *prefix)
{
    if (!root || !prefix || !prefix[0]) return 0;
    size_t pl = strlen(prefix);
    while (pl > 1 && prefix[pl - 1] == '/') pl--;
    if (!strncmp(root, prefix, pl) && (root[pl] == '/' || root[pl] == 0)) return 1;
    if (!strncmp(prefix, "/data/", 6)) {
        const char *alt = prefix + 5;
        size_t al = strlen(alt);
        while (al > 1 && alt[al - 1] == '/') al--;
        if (al > 1 && !strncmp(root, alt, al) && (root[al] == '/' || root[al] == 0)) return 1;
    }
    return 0;
}

/* mountinfo 中 root 字段（第 4 列）以 prefix 开头的挂载条数。 */
static int count_mounts_under(const char *prefix)
{
    const char *mi = getenv("SD_MOUNTINFO");
    FILE *f = fopen((mi && *mi) ? mi : "/proc/self/mountinfo", "r");
    if (!f) return -1;
    char line[1200];
    int n = 0;
    while (fgets(line, sizeof line, f)) {
        int col = 0;
        char *save = NULL;
        for (char *t = strtok_r(line, " ", &save); t; t = strtok_r(NULL, " ", &save)) {
            if (++col == 4) {
                if (root_has_prefix(t, prefix)) n++;
                break;
            }
        }
    }
    fclose(f);
    return n;
}

/* 开启日志时一次性把「判断依据」写清：机型/内核/协议/屏幕/FCC。 */
static void log_env(void)
{
    char model[64], rom[64], soc[64], kver[64] = "";
    char type[32] = "", rt[32] = "", p[MAXPATH];
    long vooc = -1, tech = -1, vmax = -1, cmax = -1;
    FILE *f;

    getprop_v("ro.product.model", model, sizeof model);
    getprop_v("ro.build.display.id", rom, sizeof rom);
    getprop_v("ro.soc.model", soc, sizeof soc);
    plat_resolve();
    f = popen("uname -r 2>/dev/null", "r");
    if (f) { if (fgets(kver, sizeof kver, f)) kver[strcspn(kver, "\r\n")] = 0; pclose(f); }

    log_msg("I", "env", "device=%s rom=%s kernel=%s soc=%s(%s) tick=%ds mode=%s",
            model[0] ? model : "?", rom[0] ? rom : "?", kver[0] ? kver : "?",
            soc[0] ? soc : "?", g_plat, g_c.tick, g_c.temp_mode);

    shell_scan();
    shell_fmt_detect(NULL, 0);
    {
        int emul_n = 0;
        for (int i = 0; i < g_zn; i++) {
            char ep[MAXPATH + 32];
            snprintf(ep, sizeof ep, "%s/emul_temp", g_z[i].path);
            if (access(ep, F_OK) == 0) emul_n++;
        }
        int has_proc = (access(g_shellproc, F_OK) == 0);
        log_msg("I", "env", "emul=%d shell-temp=%s(%s) shell-zone=%d",
                emul_n, has_proc ? "yes" : "no", g_shell_fmt, g_sh_n);
    }

    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/type", g_oplus_usb), read_line(p, type, sizeof type) < 0)) {
        snprintf(p, sizeof p, "%s/usb/type", g_ps);
        if (read_line(p, type, sizeof type) < 0) type[0] = 0;
    }
    type[strcspn(type, "\r\n")] = 0;
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/real_type", g_oplus_usb), read_line(p, rt, sizeof rt) < 0)) {
        snprintf(p, sizeof p, "%s/usb/real_type", g_ps);
        if (read_line(p, rt, sizeof rt) < 0) rt[0] = 0;
    }
    rt[strcspn(rt, "\r\n")] = 0;
    if (oplus_num("voocchg_ing", &vooc) < 0) {
        if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/voocchg_ing", g_oplus_usb), path_num(p, &vooc) < 0)) {
            snprintf(p, sizeof p, "%s/battery/voocchg_ing", g_ps);
            path_num(p, &vooc);
        }
    }
    oplus_num("charge_technology", &tech);
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/voltage_max", g_oplus_usb), path_num(p, &vmax) < 0)) {
        snprintf(p, sizeof p, "%s/usb/voltage_max", g_ps);
        path_num(p, &vmax);
    }
    if (!g_oplus_usb[0] || (snprintf(p, sizeof p, "%s/current_max", g_oplus_usb), path_num(p, &cmax) < 0)) {
        snprintf(p, sizeof p, "%s/usb/current_max", g_ps);
        path_num(p, &cmax);
    }
    vmax = uv_norm(vmax);
    cmax = uv_norm(cmax);
    log_msg("I", "env", "usb type=%s real_type=%s vooc=%ld tech=%ld vmax=%ld cmax=%ld",
            type[0] ? type : "?", rt[0] ? rt : "?", vooc, tech, vmax, cmax);

    screen_scan();
    log_msg("I", "env", "screen bl=%s nodes=%d fb=%s 判定=%s",
            g_bl, g_bl_cnt, g_fb, g_screen_on ? "亮" : "灭");

    curr_prepare();
    {
        /* 两个数一起给：只写一个「候选数」会让人以为节点都存在，
         * 只写「存在数」又会把启动早期那个 0 读成永久状态。 */
        int ex = curr_existing();
        if (ex > 0)
            log_msg("I", "env", "charge nodes=%d/%d（存在/候选）", ex, g_curr_n);
        else
            log_msg("W", "env", "charge nodes=0/%d（候选都在、文件还没出现，每轮重新探测）", g_curr_n);
        g_curr_ex = ex;

        /* 到底是哪几个节点在：只给数量时「fcc 节点=none」是一句没法追查的结论。
         * 打全路径（去掉测试用 sysroot 前缀），重名的 battery/current_max 与
         * usb/current_max 才分得开。 */
        if (ex > 0) {
            char hits[400];
            size_t o = 0, sl = strlen(g_sys);
            hits[0] = 0;
            for (int i = 0; i < g_curr_n && o < sizeof hits - 90; i++) {
                if (access(g_curr_nodes[i], F_OK) != 0) continue;
                const char *pp = g_curr_nodes[i];
                if (sl && !strncmp(pp, g_sys, sl)) pp += sl;
                int n = snprintf(hits + o, sizeof hits - o, "%s%s", o ? " " : "", pp);
                if (n < 0 || (size_t)n >= sizeof hits - o) break;
                o += (size_t)n;
            }
            if (o) log_msg("I", "env", "charge nodes 命中=%s", hits);
        }
    }

    /* cool_down 在不在、读不读得到：只读它，但状态得先记清楚 */
    {
        char cn[MAXPATH];
        if (cool_node(cn, sizeof cn) == 0) {
            int v = 0;
            if (read_int(cn, &v) == 0) {
                const char *cause = pwr_cause(v);
                char why[32] = "-";
                int sh_ok = 0, max_t = -1000;
                if (shell_state_read(&sh_ok, why, sizeof why, &max_t) < 0)
                    snprintf(why, sizeof why, "-");
                if (max_t <= -100) {
                    shell_reads_t sr;
                    if (shell_reads(&sr) == 0) max_t = sr.max;
                }
                char tgt_s[16], max_s[16];
                if (!g_c.temp_mode[0] || !strcmp(g_c.temp_mode, "off"))
                    snprintf(tgt_s, sizeof tgt_s, "off");
                else
                    snprintf(tgt_s, sizeof tgt_s, "%d", g_c.shell_temp);
                if (max_t > -100) snprintf(max_s, sizeof max_s, "%d", max_t);
                else snprintf(max_s, sizeof max_s, "-");
                log_msg("I", "env", "cool_down=%d（%s） cause=%s shell=%s/%s why=%s",
                        v, cn, cause, tgt_s, max_s, why[0] ? why : "-");
            } else {
                log_msg("W", "env", "cool_down 节点存在但读不到（%s）", cn);
            }
        } else {
            log_msg("I", "env", "cool_down=none（本机没有这个节点，不算失败）");
        }
    }

    /* 覆盖层状态：文件数 / 挂载条数 / 注入方式 / 存活三态 */
    {
        char ov[MAXPATH + 16], pre[MAXPATH + 16];
        int ovn = 0, ovm = 0, nm = nm_or_mm_active();
        const char *alive_s;
        if (g_moddir[0]) {
            snprintf(ov, sizeof ov, "%s/files", g_moddir);
            ovn = count_tree(ov); if (ovn < 0) ovn = 0;
            snprintf(pre, sizeof pre, "%s/files/", g_moddir);
            ovm = count_mounts_under(pre); if (ovm < 0) ovm = 0;
        }
        if (nm) {
            char nl[MAXPATH + 16], nr[MAXPATH + 16];
            struct stat st;
            snprintf(nl, sizeof nl, "%s/nm.list", g_data);
            snprintf(nr, sizeof nr, "%s/system", g_moddir[0] ? g_moddir : "/nonexistent");
            alive_s = (count_lines(nl) > 0 && stat(nr, &st) == 0 && S_ISDIR(st.st_mode)) ? "yes" : "no";
        } else if (ovn == 0) {
            alive_s = "-";
        } else if (ovm >= ovn) {
            alive_s = "yes";
        } else if (ovm > 0) {
            alive_s = "partial";
        } else {
            alive_s = "no";
        }
        log_msg("I", "env", "overrides=%d mounts=%d nm=%s alive=%s",
                ovn, ovm, nm ? "nomount" : "bind", alive_s);
    }
}

/* 从 WebUI 拉起的守护还挂在 KSU 给的 cgroup 下：划掉应用时整组被收。
 * setsid() 只换 session、不换 cgroup；提高 oom 优先级并尽量退到上一层 pid 组。
 * 两步都允许失败，且仅在真机（!g_sys[0]）执行，不影响测试。 */
static void daemon_detach_env(char *cg_out, size_t cn)
{
    if (cg_out && cn) snprintf(cg_out, cn, "?");
    if (g_sys[0]) return;

    int fd = open("/proc/self/oom_score_adj", O_WRONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t w = write(fd, "-1000\n", 6);
        (void)w;
        close(fd);
    }

    FILE *f = fopen("/proc/self/cgroup", "r");
    if (!f) return;
    char line[256], cg[200] = "";
    while (fgets(line, sizeof line, f)) {
        if (strncmp(line, "0::", 3)) continue;
        char *p = line + 3;
        char *e = p + strlen(p);
        while (e > p && (e[-1] == '\n' || e[-1] == '\r')) *--e = 0;
        snprintf(cg, sizeof cg, "%s", p);
        break;
    }
    fclose(f);
    if (!cg[0]) return;
    if (cg_out && cn) snprintf(cg_out, cn, "%s", cg);
    if (!strcmp(cg, "/")) return;

    char *slash = strrchr(cg, '/');
    if (!slash || slash == cg) return;
    *slash = 0;
    if (!cg[0] || !strcmp(cg, "/sys") || !strcmp(cg, "/system")) return;

    char path[MAXPATH];
    snprintf(path, sizeof path, "/sys/fs/cgroup%s/cgroup.procs", cg);
    fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd >= 0) {
        char b[32];
        int n = snprintf(b, sizeof b, "%d\n", (int)getpid());
        if (n > 0) {
            ssize_t w = write(fd, b, (size_t)n);
            if (w == (ssize_t)n && cg_out && cn) snprintf(cg_out, cn, "%s", cg);
        }
        close(fd);
    }
}

int main(int argc, char **argv)
{
    const char *d = getenv("SD_DATA");
    if (d && *d) snprintf(g_data, sizeof g_data, "%s", d);
    /* 元模块目录的父路径，测试时指到临时根，真机默认 /data/adb */
    const char *ab = getenv("SD_ADB");
    if (ab && *ab) snprintf(g_adb, sizeof g_adb, "%s", ab);
    const char *sr = getenv("SD_SYSROOT");
    if (sr && *sr) snprintf(g_sys, sizeof g_sys, "%s", sr);
    /* SD_MODDIR 是正式名；MODDIR 兼容 2.9.43 的 service.sh 只导出了 MODDIR */
    const char *md = getenv("SD_MODDIR");
    if (!md || !*md) md = getenv("MODDIR");
    if (md && *md) snprintf(g_moddir, sizeof g_moddir, "%s", md);

    paths_init();
    tz_init();
    mkdir_p(g_data);
    mkdir_p(g_run);

    if (argc > 1) {
        if (!strcmp(argv[1], "-v") || !strcmp(argv[1], "--version")) {
            printf("qcmon %s\n", VER);
            return 0;
        }
        conf_load();
        if (!strcmp(argv[1], "zones")) {
            zones_scan();
            for (int i = 0; i < g_zn; i++)
                printf("%-28s cls=%-8s temp=%d\n", g_z[i].type, CLS_NAME[g_z[i].cls], zone_temp(&g_z[i]));
            return 0;
        }
        if (!strcmp(argv[1], "bench")) {
            int n = argc > 2 ? atoi(argv[2]) : 50;
            if (n < 1) n = 1;
            zones_scan();
            struct timespec t0, t1;
            clock_gettime(CLOCK_MONOTONIC, &t0);
            for (int i = 0; i < n; i++) { int ch = 0; loop_once(&ch); }
            clock_gettime(CLOCK_MONOTONIC, &t1);
            double ms = ((t1.tv_sec - t0.tv_sec) * 1000.0 + (t1.tv_nsec - t0.tv_nsec) / 1e6) / n;
            printf("%d 轮，平均 %.3f ms/轮（%d 温区，tick=%ds）\n", n, ms, g_zn, g_c.tick);
            return 0;
        }
        if (!strcmp(argv[1], "once")) {
            zones_scan();
            int out = shell_target();
            printf("zones=%d mode=%s real=%s lim=%s zone=%s out=%s\n",
                   g_zn, g_c.temp_mode,
                   g_tl_real[0] ? g_tl_real : "-",
                   g_tl_lim[0] ? g_tl_lim : "-",
                   g_tl_zone[0] ? g_tl_zone : "-", g_tl_out);
            (void)out;
            return 0;
        }
        if (!strcmp(argv[1], "chg")) {
            /* 现场读一次充电快照，不写日志，供 action.sh / 面板用 */
            zones_scan();
            screen_tick();
            screen_tick();
            char line[384];
            chg_line(line, sizeof line, NULL, 0);
            printf("%s\n", line);
            return 0;
        }
        if (!strcmp(argv[1], "sensor")) {
            zones_scan();
            /* 守护里靠"连续两次读到暗"确认息屏；单次命令没有历史，直接采两次 */
            screen_tick();
            screen_tick();
            char st[32];
            batt_status(st, sizeof st);
            int charging = !strcmp(st, "Charging") || !strcmp(st, "Full");
            scr_tick();
            batt_sp_guard();
            if (!strcmp(g_c.temp_mode, "static")) shell_emul(shell_target());
            else if (!strcmp(g_c.temp_mode, "charge")) charge_tick();
            else shell_emul(0);
            cool_tick();
            hb_write();
            telemetry();
            sync_desc();
            char b[320];
            read_line(g_sensor, b, sizeof b);
            printf("sensor: %s\nscreen=%d charging=%d emul=%d\n", b, g_screen_on, charging, g_emul_ok);
            return 0;
        }
    }

    /* 通道闸：qcmon 只属于 channel=c 的包。shell 包里出现 qcmon 一定是残留
     * （旧包没删干净、C 包刷回 shell 包、手动执行过）。两个守护共用 run/ 下的
     * scr.orig / fcc.norm / unlock.orig，会互相覆盖备份；≤3.1.12 的 qcmon 还会
     * 写 cool_down，能把 VOOC 直接打到 2W 档 —— 3.1.13 的 PLG110 日志里那两套
     * 「熄屏/亮屏」就是双守护的证据。 */
    {
        char ch[16] = "";
        if (prop_key("channel", ch, sizeof ch) != 0 || strcmp(ch, "c")) {
            log_msg("E", "daemon",
                    "channel=%s 不是 c，qcmon 拒绝启动（避免与 shell 守护双写日志与备份）",
                    ch[0] ? ch : "缺失");
            return 0;
        }
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_term;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sa.sa_handler = on_usr1;
    sigaction(SIGHUP, &sa, NULL);    /* daemon_kick 发 SIGHUP 重载，不能当成终止 */
    sigaction(SIGUSR1, &sa, NULL);   /* action.sh 每改一次配置都会发，不能让它退出 */

    conf_load();
    lock_acquire();
    g_daemon_mode = 1;
    char cg[200] = "";
    if (!g_sys[0]) daemon_detach_env(cg, sizeof cg);
    uf_recover();
    curr_prepare();
    zones_scan();
    sync_desc();
    if (!g_sys[0] && cg[0])
        log_msg("I", "daemon", "qcmon %s 启动：tick=%ds mode=%s cgroup=%s", VER, g_c.tick, g_c.temp_mode, cg);
    else
        log_msg("I", "daemon", "qcmon %s 启动：tick=%ds mode=%s", VER, g_c.tick, g_c.temp_mode);
    if (g_c.log_level >= 1) log_env();
    hz_boot();

    if (g_moddir[0]) {
        snprintf(g_service_sh, sizeof g_service_sh, "%s/service.sh", g_moddir);
        g_had_service_sh = (access(g_service_sh, F_OK) == 0);
    }

    while (!g_stop) {
        if (g_had_service_sh && access(g_service_sh, F_OK) != 0) {
            log_msg("I", "daemon", "模块目录已移除，守护退出");
            break;
        }
        int changed = 0;
        int sec = loop_once(&changed);
        if (changed) sync_desc();
        if (g_tick_n % 12 == 3) sync_desc();

        int left = sec;
        while (left > 0 && !g_stop && !g_reload) {
            int step = left > 2 ? 2 : left;
            struct timespec ts = { step, 0 };
            while (!g_stop && !g_reload) {
                if (nanosleep(&ts, &ts) == 0) break;
                if (errno != EINTR) break;
            }
            left -= step;
            if (left > 0 && !g_stop && !g_reload) {
                conf_load();
                ovp_tick();
                if (!g_hot_cut) {
                    uf_tick();
                    pwr_drop_watch();
                }
            }
        }
        if (g_reload) {
            g_reload = 0;
            log_msg("I", "daemon", "收到重载信号，立即刷新参数");
            zones_scan();
        }
    }

    restore_all();
    lock_release();
    log_msg("I", "daemon", "守护已停止");
    return 0;
}
