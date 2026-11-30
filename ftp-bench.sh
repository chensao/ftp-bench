#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C

# ======================== 全局变量与清理 ========================
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
WORK_DIR="./ftp_bench_tmp_${TIMESTAMP}_$$"
REPORT_FILE="./ftp_perf_report_${TIMESTAMP}.txt"
PING_LOG="${WORK_DIR}/ping.log"
CURL_CFG="${WORK_DIR}/curl.cfg"
PING_PID=""

FTP_HOST=""
FTP_PORT="21"
FTP_USER=""
FTP_PASS=""
FTP_DIR="/"
USE_FTPS="n"
REMOTE_PREFIX=""
REMOTE_FILES=()

# 结果数组
declare -A RES_STATUS RES_TIME RES_MBS RES_MBPS RES_PING RES_JITTER

escape_curl() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

cleanup() {
    # 停止后台 ping
    if [[ -n "$PING_PID" ]] && kill -0 "$PING_PID" 2>/dev/null; then
        kill -INT "$PING_PID" 2>/dev/null || true
        wait "$PING_PID" 2>/dev/null || true
    fi

    # 清理远端残留测试文件
    if [[ -f "$CURL_CFG" && ${#REMOTE_FILES[@]} -gt 0 ]]; then
        for rfile in "${REMOTE_FILES[@]}"; do
            curl -sS --config "$CURL_CFG" ${FTPS_OPTS:-} \
                "ftp://${FTP_HOST}:${FTP_PORT}/" \
                -Q "DELE ${REMOTE_PREFIX}${rfile}" -o /dev/null 2>/dev/null || true
        done
    fi

    # 删除本地临时目录与测试文件
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

# ======================== 交互式输入 ========================
echo "======================================================"
echo "           Linux/Debian FTP 性能测试工具              "
echo "======================================================"

while [[ -z "$FTP_HOST" ]]; do
    read -r -p "FTP 服务器地址 (IP/域名): " FTP_HOST
done

read -r -p "FTP 端口 [默认 21]: " input_port
FTP_PORT="${input_port:-21}"

read -r -p "FTP 用户名 [默认 anonymous]: " input_user
FTP_USER="${input_user:-anonymous}"

read -r -s -p "FTP 密码 (输入时不回显): " FTP_PASS
echo ""

read -r -p "远端测试目录 [默认 /]: " input_dir
FTP_DIR="${input_dir:-/}"

read -r -p "是否启用 FTPS (Explicit TLS)? [y/N]: " USE_FTPS
FTPS_OPTS=""
if [[ "${USE_FTPS,,}" == "y" ]]; then
    FTPS_OPTS="--ssl-reqd -k"
fi

# 规范化远端路径前缀
CLEAN_DIR="${FTP_DIR#/}"
CLEAN_DIR="${CLEAN_DIR%/}"
if [[ -n "$CLEAN_DIR" ]]; then
    REMOTE_PREFIX="${CLEAN_DIR}/"
else
    REMOTE_PREFIX=""
fi

# ======================== 环境与连通性预检 ========================
mkdir -p "$WORK_DIR"
chmod 700 "$WORK_DIR"

# 将账号密码写入仅当前用户可读的配置，避免 ps 泄露密码
umask 077
printf 'user = "%s:%s"\n' "$(escape_curl "$FTP_USER")" "$(escape_curl "$FTP_PASS")" > "$CURL_CFG"
umask 022

# 检查本地磁盘可用空间（10G 测试至少需要 11G 空闲空间）
AVAIL_GB=$(df -BG --output=avail "$WORK_DIR" | tail -n 1 | tr -dc '0-9')
if [[ -n "$AVAIL_GB" && "$AVAIL_GB" -lt 11 ]]; then
    echo "[警告] 当前目录所在分区仅剩 ${AVAIL_GB}GB，10G 测试至少需要 11GB 本地空间。"
    read -r -p "是否仍继续运行? [y/N]: " cont
    if [[ "${cont,,}" != "y" ]]; then
        exit 1
    fi
fi

echo ""
echo "[1/5] 正在验证 FTP 登录与读写权限..."
PROBE_FILE="${WORK_DIR}/probe.bin"
PROBE_REMOTE="ftp_bench_probe_${TIMESTAMP}.bin"
dd if=/dev/zero of="$PROBE_FILE" bs=1K count=4 status=none

if ! curl -sS --config "$CURL_CFG" $FTPS_OPTS --ftp-create-dirs --connect-timeout 15 \
    -T "$PROBE_FILE" "ftp://${FTP_HOST}:${FTP_PORT}/${REMOTE_PREFIX}${PROBE_REMOTE}" -o /dev/null; then
    echo "[错误] FTP 连接或写入失败，请检查地址、端口、凭据及目录写权限。"
    exit 1
fi
curl -sS --config "$CURL_CFG" $FTPS_OPTS "ftp://${FTP_HOST}:${FTP_PORT}/" \
    -Q "DELE ${REMOTE_PREFIX}${PROBE_REMOTE}" -o /dev/null 2>/dev/null || true
rm -f "$PROBE_FILE"
echo "      连通性与写权限验证通过。"

# ======================== 后台全程 Ping 监控 ========================
echo "[2/5] 启动后台全程 Ping 与抖动监控 (间隔 1s)..."
ping -D -i 1 "$FTP_HOST" > "$PING_LOG" 2>&1 &
PING_PID=$!
sleep 2

# 解析指定时间窗口内的 Ping 与抖动（兼容 Debian 默认 mawk）
analyze_ping_window() {
    local start_ts="$1"
    local end_ts="$2"
    awk -v s="$start_ts" -v e="$end_ts" '
    /time=/ {
        ts = $1
        gsub(/[\[\]]/, "", ts)
        if ((s == 0 || ts + 0 >= s + 0) && (e == 0 || ts + 0 <= e + 0)) {
            if (match($0, /time=[0-9.]+/)) {
                val = substr($0, RSTART + 5, RLENGTH - 5) + 0
                count++
                sum += val
                if (count == 1 || val < min) min = val
                if (count == 1 || val > max) max = val
                if (count > 1) {
                    diff = val - prev
                    if (diff < 0) diff = -diff
                    jsum += diff
                    if (diff > jmax) jmax = diff
                }
                prev = val
            }
        }
    }
    END {
        if (count == 0) {
            print "N/A|N/A|N/A|N/A|N/A|0"
        } else {
            avg = sum / count
            javg = (count > 1) ? (jsum / (count - 1)) : 0
            printf "%.2f|%.2f|%.2f|%.2f|%.2f|%d\n", min, avg, max, javg, jmax, count
        }
    }' "$PING_LOG"
}

# 生成测试文件（优先 fallocate 秒级分配，不支持时回退 dd）
create_test_file() {
    local size_gb="$1"
    local filepath="$2"
    echo "      正在准备 ${size_gb}G 本地测试文件..."
    if ! fallocate -l "${size_gb}G" "$filepath" 2>/dev/null; then
        dd if=/dev/zero of="$filepath" bs=1M count="$((size_gb * 1024))" status=progress
    fi
}

# 执行单个规格的上传 + 下载测试
run_size_suite() {
    local size_gb="$1"
    local step_label="$2"
    local local_file="${WORK_DIR}/test_${size_gb}G.bin"
    local remote_name="ftp_bench_${size_gb}G_${TIMESTAMP}.bin"
    local target_url="ftp://${FTP_HOST}:${FTP_PORT}/${REMOTE_PREFIX}${remote_name}"
    local up_key="${size_gb}G_UP"
    local down_key="${size_gb}G_DOWN"

    echo ""
    echo "${step_label} 开始 ${size_gb}G 上传/下载测试..."
    create_test_file "$size_gb" "$local_file"
    REMOTE_FILES+=("$remote_name")

    # ---- 上传测试 ----
    echo "      -> 正在上传 ${size_gb}G 文件..."
    local t_start t_end metric p_stats
    t_start=$(date +%s.%N)
    if metric=$(curl -# --config "$CURL_CFG" $FTPS_OPTS --ftp-create-dirs --connect-timeout 20 \
        -T "$local_file" -w "%{time_total}|%{speed_upload}" -o /dev/null "$target_url"); then
        t_end=$(date +%s.%N)
        IFS='|' read -r elapsed speed_bps <<< "$metric"
        p_stats=$(analyze_ping_window "$t_start" "$t_end")
        IFS='|' read -r _ p_avg _ p_javg _ _ <<< "$p_stats"

        RES_STATUS[$up_key]="PASS"
        RES_TIME[$up_key]=$(awk -v t="$elapsed" 'BEGIN {printf "%.2f", t}')
        RES_MBS[$up_key]=$(awk -v b="$speed_bps" 'BEGIN {printf "%.2f", b / 1048576}')
        RES_MBPS[$up_key]=$(awk -v b="$speed_bps" 'BEGIN {printf "%.2f", b * 8 / 1000000}')
        RES_PING[$up_key]="$p_avg"
        RES_JITTER[$up_key]="$p_javg"
    else
        t_end=$(date +%s.%N)
        RES_STATUS[$up_key]="FAIL"
        RES_TIME[$up_key]="-"
        RES_MBS[$up_key]="-"
        RES_MBPS[$up_key]="-"
        RES_PING[$up_key]="-"
        RES_JITTER[$up_key]="-"
    fi

    # 释放本地上传文件以节省磁盘空间
    rm -f "$local_file"

    # ---- 下载测试 (写入 /dev/null 避免本地磁盘成为瓶颈) ----
    if [[ "${RES_STATUS[$up_key]}" == "PASS" ]]; then
        echo "      -> 正在下载 ${size_gb}G 文件..."
        t_start=$(date +%s.%N)
        if metric=$(curl -# --config "$CURL_CFG" $FTPS_OPTS --connect-timeout 20 \
            -o /dev/null -w "%{time_total}|%{speed_download}" "$target_url"); then
            t_end=$(date +%s.%N)
            IFS='|' read -r elapsed speed_bps <<< "$metric"
            p_stats=$(analyze_ping_window "$t_start" "$t_end")
            IFS='|' read -r _ p_avg _ p_javg _ _ <<< "$p_stats"

            RES_STATUS[$down_key]="PASS"
            RES_TIME[$down_key]=$(awk -v t="$elapsed" 'BEGIN {printf "%.2f", t}')
            RES_MBS[$down_key]=$(awk -v b="$speed_bps" 'BEGIN {printf "%.2f", b / 1048576}')
            RES_MBPS[$down_key]=$(awk -v b="$speed_bps" 'BEGIN {printf "%.2f", b * 8 / 1000000}')
            RES_PING[$down_key]="$p_avg"
            RES_JITTER[$down_key]="$p_javg"
        else
            RES_STATUS[$down_key]="FAIL"
            RES_TIME[$down_key]="-"
            RES_MBS[$down_key]="-"
            RES_MBPS[$down_key]="-"
            RES_PING[$down_key]="-"
            RES_JITTER[$down_key]="-"
        fi
    else
        RES_STATUS[$down_key]="SKIP"
        RES_TIME[$down_key]="-"
        RES_MBS[$down_key]="-"
        RES_MBPS[$down_key]="-"
        RES_PING[$down_key]="-"
        RES_JITTER[$down_key]="-"
    fi

    # 立即删除远端该规格文件，减少服务器空间占用
    curl -sS --config "$CURL_CFG" $FTPS_OPTS "ftp://${FTP_HOST}:${FTP_PORT}/" \
        -Q "DELE ${REMOTE_PREFIX}${remote_name}" -o /dev/null 2>/dev/null || true
}

# ======================== 执行 1G & 10G 测试 ========================
TEST_START_STR=$(date "+%Y-%m-%d %H:%M:%S")

run_size_suite 1 "[3/5]"
run_size_suite 10 "[4/5]"

TEST_END_STR=$(date "+%Y-%m-%d %H:%M:%S")

# ======================== 汇总 Ping 与生成报告 ========================
echo ""
echo "[5/5] 停止 Ping 监控并生成测试报告..."
if [[ -n "$PING_PID" ]] && kill -0 "$PING_PID" 2>/dev/null; then
    kill -INT "$PING_PID" 2>/dev/null || true
    wait "$PING_PID" 2>/dev/null || true
    PING_PID=""
fi

TOTAL_PING_STATS=$(analyze_ping_window 0 0)
IFS='|' read -r P_MIN P_AVG P_MAX P_JAVG P_JMAX P_SAMPLES <<< "$TOTAL_PING_STATS"

PKT_TX=$(grep -oE '[0-9]+ packets transmitted' "$PING_LOG" | awk '{print $1}' | tail -n 1 || true)
PKT_RX=$(grep -oE '[0-9]+ received' "$PING_LOG" | awk '{print $1}' | tail -n 1 || true)
PKT_LOSS=$(grep -oE '[0-9.]+% packet loss' "$PING_LOG" | awk '{print $1}' | tail -n 1 || true)
PKT_TX="${PKT_TX:-0}"
PKT_RX="${PKT_RX:-0}"
PKT_LOSS="${PKT_LOSS:-N/A}"

{
    echo "================================================================================"
    echo "                        FTP 性能与网络质量测试报告                              "
    echo "================================================================================"
    echo "测试主机   : $(hostname) ($(uname -sr))"
    echo "目标服务器 : ${FTP_HOST}:${FTP_PORT} (目录: /${CLEAN_DIR} | FTPS: ${USE_FTPS})"
    echo "开始时间   : ${TEST_START_STR}"
    echo "结束时间   : ${TEST_END_STR}"
    echo "--------------------------------------------------------------------------------"
    echo "[传输性能明细]"
    printf "%-14s %-8s %-10s %-12s %-12s %-12s %-12s\n" \
        "Test_Case" "Status" "Time(s)" "Speed(MB/s)" "Rate(Mbps)" "PingAvg(ms)" "Jitter(ms)"
    echo "--------------------------------------------------------------------------------"
    for item in "1G_UP:1G Upload" "1G_DOWN:1G Download" "10G_UP:10G Upload" "10G_DOWN:10G Download"; do
        key="${item%%:*}"
        label="${item##*:}"
        printf "%-14s %-8s %-10s %-12s %-12s %-12s %-12s\n" \
            "$label" \
            "${RES_STATUS[$key]}" \
            "${RES_TIME[$key]}" \
            "${RES_MBS[$key]}" \
            "${RES_MBPS[$key]}" \
            "${RES_PING[$key]}" \
            "${RES_JITTER[$key]}"
    done
    echo "--------------------------------------------------------------------------------"
    echo "[全程网络延迟与抖动汇总 (ICMP)]"
    echo "发包 / 收包 / 丢包率 : ${PKT_TX} / ${PKT_RX} / ${PKT_LOSS}"
    echo "有效 RTT 样本数      : ${P_SAMPLES}"
    if [[ "$P_SAMPLES" -gt 0 ]]; then
        echo "最小 / 平均 / 最大延迟: ${P_MIN} ms / ${P_AVG} ms / ${P_MAX} ms"
        echo "平均抖动 / 最大抖动   : ${P_JAVG} ms / ${P_JMAX} ms"
    else
        echo "延迟与抖动数据       : N/A (目标服务器可能禁用了 ICMP Ping)"
    fi
    echo "================================================================================"
    echo "报告已保存至: ${REPORT_FILE}"
} | tee "$REPORT_FILE"
