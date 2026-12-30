#!/usr/bin/env bash
# =============================================================================
# mysql-xbk-replica.sh - MySQL 全量备份与从库搭建脚本（Percona XtraBackup）V1.3
# =============================================================================
# 适用范围：
#   - MySQL 5.7 + Percona XtraBackup 2.4.x
#   - MySQL 8.0 + Percona XtraBackup 8.0.x（推荐最终版 8.0.35-36）
#
# 核心用途：
#   - 单脚本完成全量流式备份（backup）与全量恢复（restore），用于快速搭建从库
#   - 所有路径与参数集中在脚本顶部配置，命令行不接收路径参数，便于单实例复制维护
#
# 脚本结构目录：
#   1. 用户配置区       —— backup 用、restore 用、其他（工具/性能/校验）
#   2. 帮助信息         —— 简明用法（brief_help）与完整帮助（usage）
#   3. 内部常量与退出码 —— 统一退出码定义、文件名常量与运行模式标记
#   4. 基础工具函数     —— 日志 / 锁 / 后台运行 / 版本与 PXB 探测 / manifest / 容量 / 预检
#   5. 备份核心流程     —— 复制环境探测、压缩/校验和与全量备份执行（cmd_backup）
#   6. 恢复核心流程     —— 预检、解流解压、prepare、copyback/moveback 与接管指引
#   7. 主入口           —— 参数解析、日志重定向、命令分发与收尾
# =============================================================================

# 本脚本依赖 bash 数组、进程替换、大小写转换等扩展语法，禁止通过 sh/dash 执行
if [ -z "${BASH_VERSION:-}" ]; then
    echo "请使用 bash 执行本脚本: bash $0 $*" >&2
    exit 10
fi

set -o pipefail
set -u

# =============================================================================
# 1. 用户配置区（使用前请按实际环境修改）
# =============================================================================
# 配置说明：
#   - 执行命令时不接收路径类参数，所有路径和运行参数均固定在此处。
#   - 多实例场景建议按实例复制一份脚本并分别修改配置。
#   - 执行 backup 时：需要配置 1.1、1.3。
#   - 执行 restore 时：需要配置 1.2、1.3。
# =============================================================================

# -----------------------------------------------------------------------------
# 1.1 backup 使用（源库连接与备份输出）
# -----------------------------------------------------------------------------
# mysql 客户端可执行文件路径
MYSQL_CLIENT=/usr/local/mysql/bin/mysql

# 源库 my.cnf 路径
MYSQL_CONFIG=/data/mysql/mysql3306/my.cnf

# 本地 socket 路径：当非空且该 socket 文件存在时优先走 socket 连接
MYSQL_SOCKET=/data/mysql/mysql3306/mysql.sock
MYSQL_HOST=127.0.0.1
MYSQL_PORT=3306

# 源库备份账号与密码
MYSQL_USER=root
MYSQL_PASS='change_me'

# 全量备份根目录：每次备份自动在其下创建时间戳子目录 YYYYMMDD_HHMMSS/
BACKUP_ROOT=/backup/mysql3306

# -----------------------------------------------------------------------------
# 1.2 restore 使用（恢复路径）
# -----------------------------------------------------------------------------
# 待恢复的单次备份目录（指向具体时间戳目录，内含 manifest 与 stream.xbstream）
RESTORE_SOURCE_DIR=/tmp/mysql3306/20261209_111336

# 恢复临时工作目录：解流/解压及 prepare 均在 $RESTORE_WORK_DIR/data 中完成，
# 同时存放 extract.log / decompress.log / prepare.log / copyback.log / moveback.log 与 manifest 快照
RESTORE_WORK_DIR=/tmp/mysql3306/xtrabackup_recovery

# 目标从库 my.cnf 路径（只读；脚本自动解析其中的 datadir、socket、log_bin 与 server_id）
TARGET_CONFIG=/data/mysql/mysql3306/my.cnf

# -----------------------------------------------------------------------------
# 1.3 其他（工具路径、性能与校验）
# -----------------------------------------------------------------------------
# 脚本日志与锁目录（必须可写）：
#   - 前台/后台运行日志：<backup|restore_<action>>_<ts>.log
#   - 后台模式 PID 与退出码：*.pid / *.exit
#   - 跨操作互斥锁：.xbk.lock
LOG_ROOT=/tmp/mysql3306

# Percona XtraBackup 工具路径（未安装的版本可留空或注释，脚本仅校验本次选中的一套）：
#   - backup  阶段按源库 MySQL 主版本自动选择（5.7 -> PXB24_*，8.0 -> PXB80_*）
#   - restore 阶段按 manifest.PXB_VERSION 自动选择（2.4 -> PXB24_*，8.0 -> PXB80_*）
PXB24_XTRABACKUP=/bin/xtrabackup
PXB24_XBSTREAM=/bin/xbstream
PXB80_XTRABACKUP=/opt/percona-xtrabackup-8.0/bin/xtrabackup
PXB80_XBSTREAM=/opt/percona-xtrabackup-8.0/bin/xbstream

# 并发、压缩与内存参数：
PARALLEL=4                    # 并行线程数：backup 流式读取、restore 解流与解压共用
COMPRESS="on"                 # 备份压缩开关：
                              #   on  - 启用当前 PXB 默认压缩（2.4 为 quicklz，8.0.34+ 为 zstd）
                              #   off - 仅流式打包不压缩（恢复端自动纯解流，无需 qpress/ZSTD，适合高速存储或降 CPU/写盘开销）
COMPRESS_THREADS=4            # backup 压缩线程数（仅 COMPRESS=on 时生效）
USE_MEMORY=1024MB             # restore prepare 阶段 InnoDB 可用内存（大库适当调大可加速 apply log）

# 备份完整性校验（backup 阶段生成 md5sum.base，restore check 阶段校验）：
CHECKSUM_TYPE=md5             # 校验方式：md5（计算并校验 MD5）| none（不校验）
CHECKSUM_MAX_GB=50            # 体积阈值（GB）：stream.xbstream 超过该值自动跳过 MD5 计算与校验

# =============================================================================
# 2. 帮助信息
# =============================================================================

# 输出简明命令用法（无参数或 restore 缺少子命令时调用）
brief_help() {
    cat <<EOF
用法:
  $0 backup [--background | --dry-run]
  $0 restore check|recover|extract|prepare|copyback|moveback [--background | --dry-run]
  $0 --help|-h

命令说明:
  backup                  执行全量备份
  restore check           检查备份目录、manifest、依赖、目标 datadir 状态，打印备份/恢复目录大小与磁盘空间（可选预检）
  restore recover         解流+解压+prepare 一步完成（恢复第 1 步，推荐）
  restore extract         仅解流+解压到 RESTORE_WORK_DIR/data（分步，供重试）
  restore prepare         仅对 work/data 执行 --prepare，要求达到 full-prepared（分步，供重试）
  restore copyback        将 prepared 数据复制到目标 datadir（恢复第 2 步，保留 work）
  restore moveback        将 prepared 数据移动到目标 datadir（恢复第 2 步，节省空间）

两步恢复: restore recover -> restore copyback|moveback（check 为可选预检；extract/prepare 为分步重试）

选项:
  --background            后台运行，日志/PID/退出码写入 LOG_ROOT（与 --dry-run 互斥）
  --dry-run               演练模式：仅执行只读预检并打印即将执行的命令，不修改任何文件/目录，不写持久化日志文件
  --help, -h              显示完整帮助
EOF
}

# 输出完整帮助（包含退出码、连接优先级与运维注意事项）
usage() {
    brief_help
    cat <<EOF

退出码:
  0   成功
  10  参数/用法错误
  11  配置或工具路径错误
  12  锁冲突
  13  preflight/目录检查失败
  14  备份失败
  15  恢复/校验失败

连接优先级:
  若 MYSQL_SOCKET 非空且存在，优先使用 socket 连接；否则使用 MYSQL_HOST:MYSQL_PORT。

注意事项:
  - 备份只做全量，不做增量；恢复只恢复全量。
  - 两步恢复: recover(解流+解压+prepare) -> copyback|moveback；extract/prepare 保留为分步重试。
  - 压缩由顶部 COMPRESS=on|off 控制（默认 on）；COMPRESS=off 时不压缩且恢复仅做纯 xbstream 解流（无需 qpress/ZSTD）。
  - 压缩备份：8.0 若 xbstream 支持 --decompress 则解流+解压一步完成（原生 quicklz/zstd，无需 qpress）；2.4 走两步。
  - --dry-run 仅输出到终端，不持久化日志文件，不加锁，不创建/修改任何目录或数据；restore check --dry-run 会跳过 MD5 内容计算。
  - 不做空间阈值拦截：日志仅打印备份大小、恢复目录大小及磁盘空间，请自行确保磁盘空间充足。
  - 不提供 prune/list/verify，不自动删除备份。
  - 目标 datadir 必须为空且目标 MySQL 已停止。
  - copyback/moveback 不会自动启动 MySQL，执行后会打印后续步骤提示。
EOF
}

# =============================================================================
# 3. 内部常量与退出码
# =============================================================================

readonly EXIT_OK=0             # 执行成功（--background 父进程返回 0 仅表示后台已启动）
readonly EXIT_USAGE=10         # 命令行参数/用法错误，或未通过 bash 调用
readonly EXIT_CONFIG=11        # 配置非法、工具不可执行、版本号解析失败或不支持的主版本
readonly EXIT_LOCK=12          # 操作锁冲突（同一 LOG_ROOT 下已有任务运行）
readonly EXIT_PREFLIGHT=13     # 前置预检失败（restore check 未通过、目录非空、MySQL 运行中等）
readonly EXIT_BACKUP_FAIL=14   # xtrabackup --backup 执行失败
readonly EXIT_RESTORE_FAIL=15  # 恢复执行失败、manifest 不合法或 prepare 状态不达标

readonly MANIFEST_FILE=manifest
readonly LOCK_NAME=.xbk.lock

# 后台子进程内部标识：0=前台或父启动器，1=由 run_background 拉起的后台子进程
XBK_BG_CHILD=${XBK_BG_CHILD:-0}

# 演练模式标识：0=正式执行，1=仅执行只读预检并打印计划命令（--dry-run）
DRY_RUN=0

# CLI 解析结果与 restore check 内部状态
CLI_BACKGROUND=0
CLI_COMMAND=""
CLI_ACTION=""
CLI_CLEAN_ARGS=()
_CHECK_ERRORS=0

# =============================================================================
# 4. 基础工具函数
# =============================================================================

# -----------------------------------------------------------------------------
# 4.1 日志输出、提示块与错误处理
# -----------------------------------------------------------------------------

# 统一带时间戳和级别的日志输出
log() {
    local level="$1"
    shift
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [${level}] $*"
}

log_info()    { log "INFO" "$@"; }
log_warn()    { log "WARN" "$@"; }
log_error()   { log "ERROR" "$@"; }
log_dry_run() { log "DRY-RUN" "$@"; }

# 打印参数错误与简明帮助，并以 EXIT_USAGE 退出
usage_error() {
    echo "错误: $*" >&2
    echo "" >&2
    brief_help >&2
    exit "$EXIT_USAGE"
}

# 打印错误原因、主日志路径（如有）并按指定退出码立即终止脚本
die() {
    local code="$1"
    shift
    log_error "$@"
    log_error "操作失败，退出码: $code"
    if [[ -n "${XBK_LOG_FILE:-}" ]]; then
        log_error "主日志文件: $XBK_LOG_FILE"
    fi
    exit "$code"
}

# 统一格式打印失败排查指引
print_failure_hint() {
    echo ""
    echo "===== 失败排查与下一步 ====="
    local line
    for line in "$@"; do
        echo "$line"
    done
    echo "=========================="
}

# 统一格式打印下一阶段操作指引
print_next_stage() {
    local title="$1"
    shift
    echo ""
    echo "===== ${title} ====="
    local line
    for line in "$@"; do
        echo "  $line"
    done
    echo "=============================="
}

# 将命令数组格式化为日志预览串，自动脱敏 --password=... 参数
format_cmd_masked() {
    local out=() arg
    for arg in "$@"; do
        if [[ "$arg" == --password=* ]]; then
            out+=("--password='******'")
        else
            out+=("$arg")
        fi
    done
    printf '%s' "${out[*]}"
}

# -----------------------------------------------------------------------------
# 4.2 操作互斥锁（基于 flock）
# -----------------------------------------------------------------------------
# 锁文件固定放在 LOG_ROOT 下而非备份目录中，原因：
#   1) 锁属于操作级互斥而非备份产物，可防止跨时间戳备份或恢复并发冲突；
#   2) 不会随 rsync 被同步到目标从库（目标端备份目录可能是只读挂载）。

acquire_lock() {
    mkdir -p "$LOG_ROOT" || die "$EXIT_CONFIG" "无法创建 LOG_ROOT: $LOG_ROOT"
    LOCK_FILE="$LOG_ROOT/$LOCK_NAME"

    exec 200>"$LOCK_FILE"
    if ! flock -n 200; then
        die "$EXIT_LOCK" "无法获取操作锁，可能另一个 xbk 进程正在运行: $LOCK_FILE"
    fi
    log_info "已获取操作锁: $LOCK_FILE"
}

release_lock() {
    if [[ -n "${LOCK_FILE:-}" ]]; then
        flock -u 200 2>/dev/null || true
        exec 200>&- 2>/dev/null || true
    fi
}

# dry-run 模式下的只读锁探测：不创建锁文件、不持锁，仅在锁已被其他进程持有时告警
check_lock_dry_run() {
    local lock_file="$LOG_ROOT/$LOCK_NAME"
    if [[ -e "$lock_file" && -r "$lock_file" ]]; then
        if ! flock -n "$lock_file" true 2>/dev/null; then
            log_warn "[DRY-RUN] 检测到操作锁当前正被其他进程持有: $lock_file（正式执行将返回退出码 $EXIT_LOCK）"
        fi
    fi
}

# -----------------------------------------------------------------------------
# 4.3 后台运行与退出码落盘（--background）
# -----------------------------------------------------------------------------

# 将当前命令剥离 --background 后以 nohup/setsid 放入后台执行，
# 输出日志、PID 和状态/退出码文件路径供外部跟踪
run_background() {
    local log_prefix="$1"
    shift
    local bg_args=("$@")
    local ts
    ts=$(date '+%Y%m%d_%H%M%S')

    local prefix="${log_prefix}_${ts}"
    local log_file="$LOG_ROOT/${prefix}.log"
    local pid_file="$LOG_ROOT/${prefix}.pid"
    local exit_file="$LOG_ROOT/${prefix}.exit"

    mkdir -p "$LOG_ROOT" || die "$EXIT_CONFIG" "无法创建 LOG_ROOT: $LOG_ROOT"

    local runner
    if command -v nohup >/dev/null 2>&1; then
        runner="nohup"
    elif command -v setsid >/dev/null 2>&1; then
        runner="setsid"
    else
        die "$EXIT_CONFIG" "找不到 nohup 或 setsid，无法后台运行"
    fi

    # 启动前先将 .exit 标记为 running，避免未完成时被误判
    echo "STATUS=running" > "$exit_file"

    (
        XBK_BG_CHILD=1
        XBK_LOG_FILE="$log_file"
        XBK_PID_FILE="$pid_file"
        XBK_EXIT_FILE="$exit_file"
        export XBK_BG_CHILD XBK_LOG_FILE XBK_PID_FILE XBK_EXIT_FILE

        "$runner" bash "$0" "${bg_args[@]}" >> "$log_file" 2>&1 &
        local child_pid=$!
        # 仅在子进程仍存活时写入 .pid，避免极快退出场景下覆写已删除的 .pid
        if kill -0 "$child_pid" 2>/dev/null; then
            echo "$child_pid" > "$pid_file"
        fi
    )

    log_info "已在后台启动，日志: $log_file, PID: $pid_file, 状态/退出码: $exit_file"
    echo "  跟踪日志: tail -f $log_file"
    echo "  查看结果: cat $exit_file    # STATUS=running 表示运行中；结束后写入 STATUS=success|failed 与 EXIT_CODE（.pid 自动删除）"
    exit "$EXIT_OK"
}

# 后台子进程退出收尾：原子写入最终状态与退出码到 .exit，并删除 .pid 文件
bg_on_exit() {
    local rc="$1"
    if [[ -n "${XBK_EXIT_FILE:-}" ]]; then
        local status="failed"
        [[ "$rc" -eq 0 ]] && status="success"
        local tmp="${XBK_EXIT_FILE}.tmp.$$"
        {
            echo "STATUS=$status"
            echo "EXIT_CODE=$rc"
        } > "$tmp" && mv "$tmp" "$XBK_EXIT_FILE"
    fi
    if [[ -n "${XBK_PID_FILE:-}" ]]; then
        rm -f "$XBK_PID_FILE"
    fi
}

# -----------------------------------------------------------------------------
# 4.4 MySQL 与 PXB 工具/版本能力探测
# -----------------------------------------------------------------------------

# 在源库执行只读 SQL 查询（socket 文件存在时优先走 socket，否则走 TCP）
mysql_query() {
    local sql="$1"
    local conn_args=()
    if [[ -n "${MYSQL_SOCKET:-}" && -S "$MYSQL_SOCKET" ]]; then
        conn_args=(-S "$MYSQL_SOCKET")
    else
        conn_args=(-h "$MYSQL_HOST" -P "$MYSQL_PORT")
    fi
    "$MYSQL_CLIENT" \
        "${conn_args[@]}" \
        -u "$MYSQL_USER" -p"$MYSQL_PASS" \
        --batch --skip-column-names \
        -e "$sql" 2>/dev/null
}

# 获取源库 MySQL 完整版本号字符串（如 8.0.35 / 5.7.44-log）
mysql_version() {
    mysql_query "SELECT VERSION();" | head -1
}

# 提取主版本号（前两段，如 5.7.44 -> 5.7、8.0.35 -> 8.0）
parse_major_version() {
    local a b _
    IFS='.' read -r a b _ <<< "${1:-}"
    [[ -n "$a" && -n "$b" ]] && echo "${a}.${b}" || echo "${1:-}"
}

# 比较三段式版本号：若 v1 >= v2 返回 0，否则返回 1（自动忽略 -log 等后缀）
version_ge() {
    local a1 a2 a3 b1 b2 b3
    [[ "${1:-}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]] || return 1
    a1=$((10#${BASH_REMATCH[1]})); a2=$((10#${BASH_REMATCH[2]})); a3=$((10#${BASH_REMATCH[3]}))
    [[ "${2:-}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]] || return 1
    b1=$((10#${BASH_REMATCH[1]})); b2=$((10#${BASH_REMATCH[2]})); b3=$((10#${BASH_REMATCH[3]}))
    if (( a1 != b1 )); then (( a1 > b1 )); return; fi
    if (( a2 != b2 )); then (( a2 > b2 )); return; fi
    (( a3 >= b3 ))
}

# 按 MySQL 版本适配新旧复制术语（8.0.22+ 改用 REPLICA，8.0.23+ 改用 SOURCE_AUTO_POSITION，8.0.26+ 改用 skip_replica_start）
resolve_repl_terms() {
    local ver="${1:-}"
    REPL_SHOW_SQL="SHOW SLAVE STATUS;"
    REPL_RESET_CMD="RESET SLAVE ALL;"
    REPL_AUTO_POS_OPT="MASTER_AUTO_POSITION=1"
    REPL_SKIP_OPT="skip_slave_start=ON"
    if version_ge "$ver" "8.0.22"; then
        REPL_SHOW_SQL="SHOW REPLICA STATUS;"
        REPL_RESET_CMD="RESET REPLICA ALL;"
    fi
    if version_ge "$ver" "8.0.23"; then
        REPL_AUTO_POS_OPT="SOURCE_AUTO_POSITION=1"
    fi
    if version_ge "$ver" "8.0.26"; then
        REPL_SKIP_OPT="skip_replica_start=ON"
    fi
}

# 提取 xtrabackup --version 中的版本行（过滤 PXB 2.4 首行 recognized server arguments 干扰）
pxb_version_string() {
    "$1" --version 2>&1 | grep -i 'xtrabackup version' | head -1
}

# 根据主版本系列（5.7 / 2.4 -> PXB24_*，8.0 -> PXB80_*）解析并校验 PXB 工具路径；
# 失败时将错误原因写入 PXB_ERR（多条以换行分隔）并返回 1，由调用方决定 die 或累计报错
resolve_pxb_bins() {
    local series="$1"
    local label="${2:-$series}"
    PXB_XTRABACKUP=""
    PXB_XBSTREAM=""
    PXB_ERR=""

    case "$series" in
        5.7|2.4)
            PXB_XTRABACKUP="${PXB24_XTRABACKUP:-}"
            PXB_XBSTREAM="${PXB24_XBSTREAM:-}"
            ;;
        8.0)
            PXB_XTRABACKUP="${PXB80_XTRABACKUP:-}"
            PXB_XBSTREAM="${PXB80_XBSTREAM:-}"
            ;;
        *)
            PXB_ERR="不支持的版本: $label"
            return 1
            ;;
    esac

    local errs=()
    [[ -n "$PXB_XTRABACKUP" && -x "$PXB_XTRABACKUP" ]] || errs+=("PXB xtrabackup 不可执行: ${PXB_XTRABACKUP:-未配置}")
    [[ -n "$PXB_XBSTREAM" && -x "$PXB_XBSTREAM" ]]     || errs+=("PXB xbstream 不可执行: ${PXB_XBSTREAM:-未配置}")
    if [[ ${#errs[@]} -gt 0 ]]; then
        PXB_ERR=$(printf '%s\n' "${errs[@]}")
        return 1
    fi
    return 0
}

# 备份端：根据源库 MySQL 主版本选择并校验对应的 PXB 工具（5.7 -> 2.4，8.0 -> 8.0）
select_pxb_by_mysql_version() {
    local ver="$1"
    local major
    major=$(parse_major_version "$ver")
    [[ "$major" == "5.7" || "$major" == "8.0" ]] || die "$EXIT_CONFIG" "不支持的 MySQL 版本: $ver"
    resolve_pxb_bins "$major" "MySQL $ver" || die "$EXIT_CONFIG" "${PXB_ERR//$'\n'/; }"
    log_info "MySQL 版本: $ver, 选择 PXB: $PXB_XTRABACKUP"
}

# 恢复端：根据 manifest 中记录的 PXB_VERSION 主版本选择并校验对应 PXB 工具
select_pxb_by_manifest() {
    local pxb_ver="$1"
    local pxb_major
    pxb_major=$(parse_major_version "$pxb_ver")
    [[ "$pxb_major" == "2.4" || "$pxb_major" == "8.0" ]] || die "$EXIT_CONFIG" "manifest 中 PXB_VERSION 不识别: $pxb_ver"
    resolve_pxb_bins "$pxb_major" "PXB $pxb_ver" || die "$EXIT_CONFIG" "恢复所需 ${PXB_ERR//$'\n'/; }"
    log_info "恢复选择 PXB: $PXB_XTRABACKUP (manifest PXB_VERSION=$pxb_ver)"
}

# 检测 xtrabackup 是否支持 ZSTD 压缩/解压（PXB 8.0.34+ 引入）
pxb_supports_zstd() {
    grep -q -- '--compress-zstd-level' < <("$1" --help 2>/dev/null)
}

# 检测 xbstream 是否支持 --decompress（PXB 8.0 支持一步解流+解压，原生 quicklz/zstd 无需 qpress）
xbstream_supports_decompress() {
    local help_out
    help_out=$("$1" --help 2>&1)
    [[ "$help_out" == *"--decompress"* ]]
}

# 校验解压依赖（供 restore check 与 extract_preflight 共用）：
# 返回值：0=通过，1=环境缺少依赖（EXIT_PREFLIGHT），2=manifest COMPRESSION 非法（EXIT_RESTORE_FAIL）
check_decompress_deps() {
    local comp="${1:-}"
    local pxb_ok="${2:-1}"
    DECOMPRESS_MSG=""

    case "$comp" in
        none)
            DECOMPRESS_MSG="备份未压缩 (COMPRESSION=none)，无需解压依赖"
            return 0
            ;;
        quicklz)
            if [[ "$pxb_ok" -eq 1 ]] && xbstream_supports_decompress "$PXB_XBSTREAM"; then
                DECOMPRESS_MSG="xbstream 支持 --decompress（原生 quicklz 解压），无需 qpress"
                return 0
            elif command -v qpress >/dev/null 2>&1; then
                DECOMPRESS_MSG="qpress 已找到"
                return 0
            else
                DECOMPRESS_MSG="COMPRESSION=quicklz，且 xbstream 不支持 --decompress（走两步解压），需要 qpress 但未找到"
                return 1
            fi
            ;;
        zstd)
            if [[ "$pxb_ok" -ne 1 ]]; then
                DECOMPRESS_MSG="COMPRESSION=zstd，但无法验证 PXB 是否支持 ZSTD（PXB 工具选择失败）"
                return 1
            elif pxb_supports_zstd "$PXB_XTRABACKUP"; then
                DECOMPRESS_MSG="当前 PXB 支持 ZSTD"
                return 0
            else
                DECOMPRESS_MSG="COMPRESSION=zstd，但当前 PXB 不支持 ZSTD"
                return 1
            fi
            ;;
        "")
            DECOMPRESS_MSG="manifest 中 COMPRESSION 为空"
            return 2
            ;;
        *)
            DECOMPRESS_MSG="manifest 中 COMPRESSION 未知: $comp"
            return 2
            ;;
    esac
}

# -----------------------------------------------------------------------------
# 4.5 manifest 与 xtrabackup 元数据读写
# -----------------------------------------------------------------------------

# 安全读取 manifest：仅接收白名单字段，读取前先清空同名变量防止环境污染或残留
read_manifest() {
    local dir="$1"
    local file="$dir/$MANIFEST_FILE"
    [[ -r "$file" ]] || die "$EXIT_RESTORE_FAIL" "无法读取 manifest: $file"

    # 仅接受白名单内的键，避免恶意/异常 manifest 注入 PATH、LD_PRELOAD 等环境变量；
    # SOURCE_IS_REPLICA 为可选字段，保持对历史旧备份的兼容
    local allowed=" ID STATUS SERVER_VERSION PXB_VERSION COMPRESSION STREAM SIZE CHECKSUM_TYPE CHECKSUM START_TIME END_TIME SOURCE_IS_REPLICA "
    local k
    for k in $allowed; do
        unset "$k"
    done

    local key value
    while IFS='=' read -r key value; do
        [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]] && continue
        [[ "$allowed" == *" $key "* ]] || continue
        # 去掉可能存在的 Windows CR 换行符与首尾成对引号
        value="${value%$'\r'}"
        value="${value%\"}"
        value="${value#\"}"
        value="${value%\'}"
        value="${value#\'}"
        printf -v "$key" '%s' "$value"
    done < "$file"
}

# 原子写入 manifest：先写临时文件再 mv 替换，避免中断导致 manifest 半写损坏
write_manifest() {
    local dir="$1"
    local file="$dir/$MANIFEST_FILE"
    local tmp="$file.tmp.$$"

    cat > "$tmp" <<EOF
ID="$ID"
STATUS="$STATUS"
SERVER_VERSION="$SERVER_VERSION"
PXB_VERSION="$PXB_VERSION"
COMPRESSION="$COMPRESSION"
STREAM="$STREAM"
SIZE="$SIZE"
CHECKSUM_TYPE="$CHECKSUM_TYPE"
CHECKSUM="$CHECKSUM"
START_TIME="$START_TIME"
END_TIME="$END_TIME"
SOURCE_IS_REPLICA="${SOURCE_IS_REPLICA:-}"
EOF
    mv "$tmp" "$file"
}

# 校验恢复必需的 manifest 字段是否齐全且备份状态为 success（extract/prepare/copyback 共用）
validate_restore_manifest() {
    local missing=""
    [[ -n "${STATUS:-}" ]] || missing+="STATUS "
    [[ -n "${PXB_VERSION:-}" ]] || missing+="PXB_VERSION "
    [[ -n "${STREAM:-}" ]] || missing+="STREAM "
    [[ -n "${SIZE:-}" ]] || missing+="SIZE "
    [[ -z "$missing" ]] || die "$EXIT_RESTORE_FAIL" "manifest 缺少字段: $missing"
    [[ "$STATUS" == "success" ]] || die "$EXIT_RESTORE_FAIL" "manifest STATUS=$STATUS，不允许恢复（需 success）"
}

# 优先读取 work 目录内的 manifest 快照（extract 时复制），避免源备份目录中途变动
read_restore_manifest() {
    if [[ -r "$RESTORE_WORK_DIR/$MANIFEST_FILE" ]]; then
        read_manifest "$RESTORE_WORK_DIR"
    else
        read_manifest "$RESTORE_SOURCE_DIR"
    fi
}

# 读取 work/data/xtrabackup_checkpoints 中的 backup_type 字段
get_checkpoint_type() {
    local ckpt_file="$1/xtrabackup_checkpoints"
    [[ -r "$ckpt_file" ]] || return 0
    awk '$1 == "backup_type" { print $3; exit }' "$ckpt_file" 2>/dev/null
}

# 解析 xtrabackup_binlog_info 中的 GTID（拼接跨行多 UUID 集合）；
# 返回值：0=成功（结果写入 BINLOG_GTID），1=文件不存在，2=无 GTID 列（列数写入 BINLOG_COLS），3=GTID 为空
parse_binlog_info_gtid() {
    local binlog_info="$1"
    BINLOG_GTID=""
    BINLOG_COLS=0
    [[ -f "$binlog_info" ]] || return 1

    BINLOG_COLS=$(awk -F'\t' 'NR==1{print NF}' "$binlog_info")
    [[ "${BINLOG_COLS:-0}" -ge 3 ]] || return 2

    BINLOG_GTID=$(awk -F'\t' 'NR==1{printf "%s",$3; next}{printf "%s",$0}' "$binlog_info")
    [[ -n "$BINLOG_GTID" ]] || return 3
    return 0
}

# -----------------------------------------------------------------------------
# 4.6 容量统计与可读格式（仅打印日志供人工判断，不做磁盘空间拦截）
# -----------------------------------------------------------------------------

# 统计文件或目录的总字节数（du -sb）；失败返回空
get_size_bytes() {
    du -sb "$1" 2>/dev/null | awk '{print $1}'
}

# 将字节数格式化为人类可读单位（G / M / K / B）
human_size() {
    awk -v b="${1:-0}" 'BEGIN {
        if (b >= 1073741824)    printf "%.2fG", b / 1073741824
        else if (b >= 1048576)  printf "%.2fM", b / 1048576
        else if (b >= 1024)     printf "%.2fK", b / 1024
        else                    printf "%dB", b
    }'
}

# 打印备份流文件大小及当前恢复工作目录大小（仅信息展示，不阻塞流程）
log_restore_sizes() {
    local backup_bytes=""
    if [[ -n "${STREAM:-}" && -f "$RESTORE_SOURCE_DIR/$STREAM" ]]; then
        backup_bytes=$(get_size_bytes "$RESTORE_SOURCE_DIR/$STREAM")
    fi
    if [[ -n "$backup_bytes" ]]; then
        log_info "备份大小: $(human_size "$backup_bytes") ($backup_bytes 字节): $RESTORE_SOURCE_DIR/$STREAM"
    elif [[ -n "${SIZE:-}" ]]; then
        log_info "备份大小: $(human_size "$SIZE") ($SIZE 字节, 取自 manifest SIZE)"
    else
        log_warn "无法获取备份大小"
    fi

    if [[ -d "$RESTORE_WORK_DIR" ]]; then
        local work_bytes
        work_bytes=$(get_size_bytes "$RESTORE_WORK_DIR")
        if [[ -n "$work_bytes" ]]; then
            log_info "当前恢复目录大小: $(human_size "$work_bytes") ($work_bytes 字节): $RESTORE_WORK_DIR"
        else
            log_warn "无法统计恢复目录大小: $RESTORE_WORK_DIR"
        fi
    else
        log_info "恢复目录尚不存在: $RESTORE_WORK_DIR"
    fi
}

# 向上查找指定路径自身或最近的已存在父目录（用于目录尚未创建时的只读空间/权限探测）
nearest_existing_dir() {
    local p="$1"
    while [[ -n "$p" && "$p" != "/" && ! -e "$p" ]]; do
        p=$(dirname "$p")
    done
    [[ -e "$p" ]] || p="/"
    echo "$p"
}

# 打印指定路径所在文件系统的磁盘空间（若目录尚未创建，自动按最近的已存在父目录统计）
log_dir_disk_space() {
    local label="$1"
    local target_path="$2"
    local probe
    probe=$(nearest_existing_dir "$target_path")

    local df_line
    df_line=$(df -Pk "$probe" 2>/dev/null | awk 'NR==2 {
        mnt=$6; for (i=7; i<=NF; i++) mnt=mnt " " $i;
        print $2 "\t" $3 "\t" $4 "\t" $5 "\t" mnt
    }')
    if [[ -z "$df_line" ]]; then
        log_warn "无法获取${label}磁盘空间: $target_path"
        return 0
    fi

    local total_kb used_kb avail_kb usep mnt
    IFS=$'\t' read -r total_kb used_kb avail_kb usep mnt <<< "$df_line"
    local total_h used_h avail_h
    total_h=$(human_size $(( total_kb * 1024 )))
    used_h=$(human_size $(( used_kb * 1024 )))
    avail_h=$(human_size $(( avail_kb * 1024 )))

    local suffix=""
    [[ "$probe" != "$target_path" ]] && suffix="（目录尚不存在，按父目录 ${probe} 统计）"
    log_info "${label}磁盘空间${suffix}: 可用 ${avail_h} / 总计 ${total_h}（已用 ${used_h}, ${usep}, 挂载点 ${mnt}）: $target_path"
}

# -----------------------------------------------------------------------------
# 4.7 my.cnf 解析与目标环境安全检查
# -----------------------------------------------------------------------------

# 判断目录存在且完全为空（含隐藏文件）
is_dir_empty() {
    [[ -d "$1" ]] && [[ -z "$(ls -A "$1" 2>/dev/null || true)" ]]
}

# 从 my.cnf 解析指定配置项的值：
#   - 优先匹配 [mysqld]、[server] 或无段头全局区；无命中时回退至任意段最后一次出现的值
#   - 键名忽略大小写并将 "_" 归一化为 "-"（同时兼容 server-id 与 server_id）
#   - 支持前导缩进、成对单/双引号以及引号外的行尾 "#" 注释；不展开 !include/!includedir
parse_cnf_option() {
    local cnf="$1"
    local target_key="$2"
    [[ -r "$cnf" ]] || return 1

    awk -v key="$target_key" '
        function trim(s) {
            sub(/^[ \t\r]+/, "", s)
            sub(/[ \t\r]+$/, "", s)
            return s
        }
        function clean_val(v,    c, i, in_sq, in_dq, out) {
            v = trim(v)
            in_sq = 0; in_dq = 0; out = ""
            for (i = 1; i <= length(v); i++) {
                c = substr(v, i, 1)
                if (c == "\047" && !in_dq) { in_sq = !in_sq; out = out c; continue }
                if (c == "\"" && !in_sq)   { in_dq = !in_dq; out = out c; continue }
                if (c == "#" && !in_sq && !in_dq) break
                out = out c
            }
            out = trim(out)
            if ((substr(out, 1, 1) == "\"" && substr(out, length(out), 1) == "\"") ||
                (substr(out, 1, 1) == "\047" && substr(out, length(out), 1) == "\047")) {
                out = substr(out, 2, length(out) - 2)
            }
            return out
        }
        BEGIN {
            tk = tolower(key)
            gsub(/_/, "-", tk)
        }
        /^[ \t]*[#;]/ || /^[ \t\r]*$/ { next }
        /^[ \t]*\[[^]]+\]/ {
            sec = $0
            sub(/^[ \t]*\[/, "", sec)
            sub(/\].*$/, "", sec)
            sec = tolower(trim(sec))
            next
        }
        {
            eq = index($0, "=")
            if (eq == 0) next
            k = tolower(trim(substr($0, 1, eq - 1)))
            gsub(/_/, "-", k)
            if (k != tk) next
            val = clean_val(substr($0, eq + 1))
            if (sec == "mysqld" || sec == "server" || sec == "") mysqld_val = val
            any_val = val
        }
        END {
            if (mysqld_val != "") print mysqld_val
            else if (any_val != "") print any_val
        }
    ' "$cnf"
}

# 从目标机 TARGET_CONFIG 解析 datadir 路径
parse_target_datadir() {
    [[ -r "$TARGET_CONFIG" ]] || die "$EXIT_CONFIG" "目标配置文件不可读: $TARGET_CONFIG"
    local datadir
    datadir=$(parse_cnf_option "$TARGET_CONFIG" "datadir")
    [[ -z "$datadir" ]] && die "$EXIT_CONFIG" "无法从 $TARGET_CONFIG 解析 datadir"
    echo "$datadir"
}

# 检查目标 datadir 必须存在且完全为空，防止误覆盖已有实例数据
check_target_datadir_empty() {
    local datadir="$1"
    [[ -d "$datadir" ]] || die "$EXIT_PREFLIGHT" "目标 datadir 不存在: $datadir"
    is_dir_empty "$datadir" || die "$EXIT_PREFLIGHT" "目标 datadir 非空: $datadir"
}

# 检查目标 my.cnf 中的 log_bin 是否指向 datadir 之外的独立目录：
# 若是，则输出该目录路径并返回 0；否则（未配置/布尔值/相对路径/位于 datadir 内）返回 1
parse_target_external_log_bin_dir() {
    local cnf="$1"
    local datadir="$2"
    local raw=""
    raw=$(parse_cnf_option "$cnf" "log-bin" 2>/dev/null || true)
    [[ -n "$raw" ]] || return 1

    case "${raw^^}" in
        ON|OFF|1|0|TRUE|FALSE) return 1 ;;
    esac

    # 相对路径默认落在 datadir 内部
    [[ "$raw" == /* ]] || return 1

    local bl_dir=""
    if [[ "$raw" == */ ]]; then
        bl_dir="${raw%/}"
        [[ -z "$bl_dir" ]] && bl_dir="/"
    else
        bl_dir=$(dirname "$raw")
    fi

    local real_dd real_bl
    if command -v realpath >/dev/null 2>&1; then
        real_dd=$(realpath -m "$datadir" 2>/dev/null || echo "${datadir%/}")
        real_bl=$(realpath -m "$bl_dir" 2>/dev/null || echo "${bl_dir%/}")
    else
        real_dd="${datadir%/}"
        real_bl="${bl_dir%/}"
    fi
    [[ -z "$real_dd" ]] && real_dd="/"
    [[ -z "$real_bl" ]] && real_bl="/"

    # 位于 datadir 自身或其子目录内，已由 datadir 判空逻辑覆盖
    if [[ "$real_bl" == "$real_dd" || "$real_bl" == "${real_dd%/}/"* ]]; then
        return 1
    fi

    echo "$bl_dir"
    return 0
}

# 拦截校验独立 log_bin 目录存在且为空（PXB copy-back/move-back 会向其写入最后 binlog 与 index）
check_target_external_log_bin_empty() {
    local bl_dir="$1"
    if [[ ! -d "$bl_dir" ]]; then
        print_failure_hint \
            "1. 目标配置 $TARGET_CONFIG 中的 log_bin 指向独立目录: $bl_dir" \
            "2. 请先创建该目录并确保为空（且属主为 mysql:mysql）后再重试"
        die "$EXIT_PREFLIGHT" "目标独立 log_bin 目录不存在: $bl_dir"
    fi
    if ! is_dir_empty "$bl_dir"; then
        print_failure_hint \
            "1. 目标配置 $TARGET_CONFIG 中的 log_bin 指向独立目录: $bl_dir，但该目录非空" \
            "2. PXB --copy-back/--move-back 会把备份携带的最后 binlog 与 index 写入该目录，且不会自行校验是否为空" \
            "3. 若含旧文件可能混入脏文件或触发 File exists 中途失败；请先确认并清空 $bl_dir 后再重试"
        die "$EXIT_PREFLIGHT" "目标独立 log_bin 目录非空: $bl_dir"
    fi
}

# 探测目标 MySQL 实例是否已停止（综合 socket 探活与精确匹配多实例进程，避免误判同机其他实例）；
# 已停止返回 0；运行中返回 1 并在 TARGET_MYSQL_ERR 写入原因
check_target_mysql_stopped() {
    local datadir="$1"
    TARGET_MYSQL_ERR=""

    local sock
    sock=$(parse_cnf_option "$TARGET_CONFIG" "socket" 2>/dev/null || true)
    [[ -z "$sock" ]] && sock="$datadir/mysql.sock"

    local running=0
    if [[ -S "$sock" ]]; then
        if command -v mysqladmin >/dev/null 2>&1 && mysqladmin -S "$sock" ping >/dev/null 2>&1; then
            running=1
        elif command -v nc >/dev/null 2>&1 && nc -U -z "$sock" >/dev/null 2>&1; then
            running=1
        else
            log_warn "目标 socket 文件存在但无法连接，可能是残留文件: $sock"
        fi
    fi

    local pid=""
    pid=$(pgrep -f "mysqld.*--defaults-file=$TARGET_CONFIG" 2>/dev/null | head -1 || true)
    [[ -z "$pid" ]] && pid=$(pgrep -f "mysqld.*--datadir=$datadir" 2>/dev/null | head -1 || true)
    [[ -n "$pid" ]] && running=1

    if [[ "$running" -eq 1 ]]; then
        TARGET_MYSQL_ERR="目标 MySQL 正在运行 (socket=$sock, defaults-file=$TARGET_CONFIG, PID=${pid:-?})，请先停止"
        return 1
    fi
    return 0
}

check_mysql_not_running() {
    check_target_mysql_stopped "$1" || die "$EXIT_PREFLIGHT" "$TARGET_MYSQL_ERR"
}

# =============================================================================
# 5. 备份核心流程
# =============================================================================

# 只读探测源库复制角色（是否从库）与关键复制参数：
# 仅记录 SOURCE_IS_REPLICA 并打印风险提醒，不阻断备份，也不要求额外权限
check_source_repl_env() {
    local ver="$1"
    SOURCE_IS_REPLICA=""
    resolve_repl_terms "$ver"

    local repl_out=""
    if repl_out=$(mysql_query "$REPL_SHOW_SQL"); then
        if [[ -n "$repl_out" ]]; then
            SOURCE_IS_REPLICA="yes"
            log_info "源库角色: 从库（恢复建新从库时，建议先设 ${REPL_SKIP_OPT}，启动后先执行 ${REPL_RESET_CMD}）"
        else
            SOURCE_IS_REPLICA="no"
            log_info "源库角色: 主库（未检测到复制通道）"
        fi
    else
        log_warn "无法查询复制状态（${REPL_SHOW_SQL}），跳过从库角色标记（不影响备份）"
    fi

    local vars_out=""
    if ! vars_out=$(mysql_query "SELECT @@gtid_mode, @@binlog_format, @@log_bin, @@read_only, @@super_read_only;" | head -1) || [[ -z "$vars_out" ]]; then
        log_warn "无法查询源库 GTID/binlog/read_only 变量，跳过环境提醒（不影响备份）"
        return 0
    fi

    local gtid_mode binlog_fmt log_bin read_only super_ro
    IFS=$'\t' read -r gtid_mode binlog_fmt log_bin read_only super_ro <<< "$vars_out"
    gtid_mode="${gtid_mode^^}"
    binlog_fmt="${binlog_fmt^^}"
    log_info "源库参数: gtid_mode=${gtid_mode:-?}, binlog_format=${binlog_fmt:-?}, log_bin=${log_bin:-?}, read_only=${read_only:-?}, super_read_only=${super_ro:-?}"

    if [[ "$SOURCE_IS_REPLICA" == "yes" ]]; then
        if [[ "$gtid_mode" != "ON" ]]; then
            log_warn "从库未开启 GTID（gtid_mode=${gtid_mode:-?}），且当前脚本未传 --slave-info，不会生成主库 binlog 位点，不能直接用于一主两从的位点复制"
        elif [[ "$log_bin" == "0" ]]; then
            log_warn "从库未开启 log_bin，不会生成 xtrabackup_binlog_info（5.7 / 8.0.22- 将丢失 GTID 参考；建议开启 log_bin 或备份时使用 --slave-info）"
        fi
        if [[ -n "$binlog_fmt" && "$binlog_fmt" != "ROW" ]]; then
            log_warn "从库 binlog_format=${binlog_fmt}，若存在复制临时表可能不一致，建议改用 ROW 或备份时使用 --safe-slave-backup"
        fi
        if [[ "$read_only" == "0" && "$super_ro" == "0" ]]; then
            log_warn "从库 read_only/super_read_only 均关闭，存在本地直写并混入孤立 GTID 的风险"
        fi
    elif [[ "$gtid_mode" != "ON" ]]; then
        log_info "当前为非 GTID 模式（gtid_mode=${gtid_mode:-?}），恢复端需按 xtrabackup_binlog_info 的文件/位点手工配置复制"
    fi
}

# 统计源库数据目录大小（dry-run 专用，优先查询线上 @@datadir，回退解析 MYSQL_CONFIG）
log_source_datadir_size() {
    local src_datadir=""
    src_datadir=$(mysql_query "SELECT @@datadir;" | head -1 || true)
    [[ -z "$src_datadir" ]] && src_datadir=$(parse_cnf_option "$MYSQL_CONFIG" "datadir" 2>/dev/null || true)
    if [[ -z "$src_datadir" ]]; then
        log_warn "无法获取源库 datadir，跳过数据目录大小统计"
        return 0
    fi

    src_datadir="${src_datadir%/}"
    [[ -z "$src_datadir" ]] && src_datadir="/"
    if [[ ! -d "$src_datadir" ]]; then
        log_warn "本地未找到源库数据目录，请确认脚本在源库本机运行且路径正确: $src_datadir"
        return 0
    fi

    local src_data_bytes=""
    src_data_bytes=$(get_size_bytes "$src_datadir")
    if [[ -n "$src_data_bytes" ]]; then
        log_info "源库数据目录大小: $(human_size "$src_data_bytes") ($src_data_bytes 字节): $src_datadir"
    else
        log_warn "无法统计源库数据目录大小（可能无读取权限）: $src_datadir"
    fi
}

# 识别实际写入流中的压缩算法并设置全局变量 COMPRESSION（供恢复端自动适配）
# 优先级：1) 流头部文件后缀实测(.zst/.qp) -> 2) 备份日志 -> 3) --help 默认算法说明
detect_backup_compression() {
    local stream_file="$1"
    local log_file="$2"
    local compress_opt="$3"

    if [[ "$compress_opt" == "off" ]]; then
        COMPRESSION="none"
        log_info "未启用压缩 (COMPRESSION=none)"
        return 0
    fi

    local stream_ext=""
    stream_ext=$(head -c 65536 "$stream_file" 2>/dev/null | grep -aoE '(ibdata1|\.ibd|\.cnf|xtrabackup_info)\.(zst|qp)' | head -1 || true)
    if [[ "$stream_ext" == *.zst ]]; then
        COMPRESSION="zstd"
    elif [[ "$stream_ext" == *.qp ]]; then
        COMPRESSION="quicklz"
    else
        local compress_log=""
        compress_log=$(grep -E 'compress|zstd|qpress|QuickLZ' "$log_file" 2>/dev/null | head -5 || true)
        if grep -qi 'zstd' <<< "$compress_log"; then
            COMPRESSION="zstd"
        elif grep -qi "default algorithm is 'zstd'" < <("$PXB_XTRABACKUP" --help 2>&1 | grep -A 5 -E '^[[:space:]]*--compress\['); then
            COMPRESSION="zstd"
        else
            COMPRESSION="quicklz"
        fi
    fi
    log_info "检测到压缩算法: $COMPRESSION"
}

# 按配置计算并写入 md5sum.base，更新全局变量 CHECKSUM（超过 CHECKSUM_MAX_GB 时跳过）
write_backup_checksum() {
    local backup_dir="$1"
    local stream_name="$2"
    local size_bytes="$3"

    if [[ "$CHECKSUM_TYPE" != "md5" ]]; then
        CHECKSUM="none"
        return 0
    fi

    local size_gb=$(( size_bytes / 1024 / 1024 / 1024 ))
    if (( size_gb > CHECKSUM_MAX_GB )); then
        log_warn "stream 大小超过 ${CHECKSUM_MAX_GB}G，跳过 md5"
        CHECKSUM="skipped(size>${CHECKSUM_MAX_GB}G)"
        return 0
    fi

    if CHECKSUM=$(md5sum "$backup_dir/$stream_name" 2>/dev/null | awk '{print $1}') && [[ -n "$CHECKSUM" ]]; then
        echo "$CHECKSUM  $stream_name" > "$backup_dir/md5sum.base"
        log_info "md5 校验和已写入"
    else
        CHECKSUM="error"
        log_warn "md5 计算失败，未生成 md5sum.base，请人工核查: $backup_dir/$stream_name"
    fi
}

# 执行全量流式备份（入口命令：backup）
cmd_backup() {
    # ---------- 阶段 1：前置检查（在取锁和创建目录前完成，失败不残留空目录） ----------
    log_info "开始备份检查"

    [[ -x "$MYSQL_CLIENT" ]] || die "$EXIT_CONFIG" "MYSQL_CLIENT 不可执行: $MYSQL_CLIENT"

    local ver
    ver=$(mysql_version)
    [[ -n "$ver" ]] || die "$EXIT_PREFLIGHT" "无法连接 MySQL 获取版本"

    select_pxb_by_mysql_version "$ver"
    PXB_VERSION=$(pxb_version_string "$PXB_XTRABACKUP" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?' | head -1)
    [[ -n "$PXB_VERSION" ]] || die "$EXIT_CONFIG" "无法从 xtrabackup --version 解析版本号"

    [[ -r "$MYSQL_CONFIG" ]] || die "$EXIT_CONFIG" "MYSQL_CONFIG 不可读: $MYSQL_CONFIG"
    local compress_opt="${COMPRESS:-on}"
    compress_opt="${compress_opt,,}"
    [[ "$compress_opt" == "on" || "$compress_opt" == "off" ]] || \
        die "$EXIT_CONFIG" "COMPRESS 配置无效: ${COMPRESS:-}（仅支持 on|off）"

    check_source_repl_env "$ver"

    local xbk_conn_args=() xbk_compress_args=()
    if [[ -n "${MYSQL_SOCKET:-}" && -S "$MYSQL_SOCKET" ]]; then
        xbk_conn_args=(--socket="$MYSQL_SOCKET")
    else
        xbk_conn_args=(--host="$MYSQL_HOST" --port="$MYSQL_PORT")
    fi
    [[ "$compress_opt" == "on" ]] && xbk_compress_args=(--compress --compress-threads="$COMPRESS_THREADS")

    local ts
    ts=$(date '+%Y%m%d_%H%M%S')
    BACKUP_DIR="$BACKUP_ROOT/$ts"
    local tmpdir="$BACKUP_DIR/tmp"
    STREAM="stream.xbstream"

    # 注意：--defaults-file 必须位于首位，符合 MySQL/PXB 参数解析规范
    local backup_cmd=(
        "$PXB_XTRABACKUP"
        --defaults-file="$MYSQL_CONFIG"
        "${xbk_conn_args[@]}"
        --user="$MYSQL_USER"
        --password="$MYSQL_PASS"
        --tmpdir="$tmpdir"
        --extra-lsndir="$BACKUP_DIR"
        --stream=xbstream
        --parallel="$PARALLEL"
        "${xbk_compress_args[@]}"
        --backup
        --target-dir="$tmpdir"
    )

    if [[ "$DRY_RUN" -eq 1 ]]; then
        local backup_probe
        backup_probe=$(nearest_existing_dir "$BACKUP_ROOT")
        [[ -d "$backup_probe" && -w "$backup_probe" ]] || \
            die "$EXIT_PREFLIGHT" "BACKUP_ROOT 不可写（检查路径: $backup_probe）: $BACKUP_ROOT"
        check_lock_dry_run
        log_source_datadir_size
        log_dir_disk_space "备份根目录" "$BACKUP_ROOT"
        log_dry_run "预计创建备份目录: $BACKUP_DIR（临时目录: $tmpdir）"
        log_dry_run "预计执行命令（密码已脱敏）:"
        echo "  $(format_cmd_masked "${backup_cmd[@]}") > $BACKUP_DIR/$STREAM 2> $BACKUP_DIR/xtrabackup.log"
        log_dry_run "预计收尾动作: 压缩开关 COMPRESS=$compress_opt；复制 $MYSQL_CONFIG 副本；写入 manifest；校验和 CHECKSUM_TYPE=$CHECKSUM_TYPE（阈值 ${CHECKSUM_MAX_GB}G）"
        log_dry_run "backup 演练完成（未修改任何文件或目录）"
        return 0
    fi

    # ---------- 阶段 2：加锁并初始化本次备份目录与初始 manifest ----------
    acquire_lock
    [[ -d "$BACKUP_DIR" ]] && die "$EXIT_PREFLIGHT" "备份目录已存在: $BACKUP_DIR"
    mkdir -p "$BACKUP_DIR" "$tmpdir" || die "$EXIT_PREFLIGHT" "无法创建备份目录或临时目录: $BACKUP_DIR"
    log_info "备份目录: $BACKUP_DIR"

    ID="$ts"
    STATUS="running"
    SERVER_VERSION="$ver"
    COMPRESSION=""
    SIZE=0
    CHECKSUM=""
    START_TIME=$(date '+%Y-%m-%d %H:%M:%S')
    END_TIME=""
    write_manifest "$BACKUP_DIR"

    # ---------- 阶段 3：执行 xtrabackup 流式备份 ----------
    log_info "开始执行 xtrabackup 备份"
    if "${backup_cmd[@]}" > "$BACKUP_DIR/$STREAM" 2> "$BACKUP_DIR/xtrabackup.log"; then
        # ---------- 阶段 4A：备份成功收尾 ----------
        log_info "xtrabackup 备份成功"
        detect_backup_compression "$BACKUP_DIR/$STREAM" "$BACKUP_DIR/xtrabackup.log" "$compress_opt"
        cp "$MYSQL_CONFIG" "$BACKUP_DIR/my.cnf" || log_warn "复制 my.cnf 失败"
        rm -rf "$tmpdir"

        SIZE=$(stat -c%s "$BACKUP_DIR/$STREAM" 2>/dev/null || stat -f%z "$BACKUP_DIR/$STREAM" 2>/dev/null)
        log_info "stream 大小: $(human_size "$SIZE") ($SIZE 字节)"
        write_backup_checksum "$BACKUP_DIR" "$STREAM" "$SIZE"

        STATUS="success"
        END_TIME=$(date '+%Y-%m-%d %H:%M:%S')
        write_manifest "$BACKUP_DIR"
        log_info "备份完成: $BACKUP_DIR"
        return 0
    else
        # ---------- 阶段 4B：备份失败清理与标记 ----------
        local rc=$?
        log_error "xtrabackup 备份失败，退出码: $rc"

        STATUS="failed"
        END_TIME=$(date '+%Y-%m-%d %H:%M:%S')
        local failed_stream=""
        if [[ -f "$BACKUP_DIR/$STREAM" ]]; then
            failed_stream="$BACKUP_DIR/$STREAM.failed"
            mv "$BACKUP_DIR/$STREAM" "$failed_stream" || failed_stream=""
        fi
        rm -rf "$tmpdir"
        write_manifest "$BACKUP_DIR"
        print_failure_hint \
            "1. 查看备份详细日志: tail -n 50 $BACKUP_DIR/xtrabackup.log" \
            "2. 当前目录状态: manifest 已标为 STATUS=\"failed\"，tmp/ 已清理${failed_stream:+，残缺流已改名为 $failed_stream}" \
            "3. 该目录不会被 restore 使用，也不影响历史备份；修复原因后重新执行: $0 backup"
        return "$EXIT_BACKUP_FAIL"
    fi
}

# =============================================================================
# 6. 恢复核心流程
# =============================================================================

# -----------------------------------------------------------------------------
# 6.1 恢复前综合预检（命令：restore check）
# -----------------------------------------------------------------------------

record_check_err() {
    log_error "$*"
    ((_CHECK_ERRORS++))
}

# 逐项检查并累计错误（不因单项失败提前中止），方便一次排清所有环境问题
cmd_restore_check() {
    log_info "开始 restore check"
    _CHECK_ERRORS=0

    # 1. 源备份目录、manifest 与流文件检查
    [[ -d "$RESTORE_SOURCE_DIR" ]] || die "$EXIT_PREFLIGHT" "RESTORE_SOURCE_DIR 不存在: $RESTORE_SOURCE_DIR"
    read_manifest "$RESTORE_SOURCE_DIR"

    [[ "${STATUS:-}" == "success" ]] || record_check_err "manifest STATUS=${STATUS:-空}，不允许恢复"
    if [[ -n "${STREAM:-}" && ! -f "$RESTORE_SOURCE_DIR/$STREAM" ]]; then
        record_check_err "备份 stream 文件不存在: $RESTORE_SOURCE_DIR/$STREAM"
    fi

    # 2. 按 manifest.PXB_VERSION 探测目标机 PXB 工具是否可用
    local pxb_ok=0
    if [[ -z "${PXB_VERSION:-}" ]]; then
        record_check_err "manifest 中 PXB_VERSION 为空"
    else
        local pxb_major
        pxb_major=$(parse_major_version "$PXB_VERSION")
        if [[ "$pxb_major" != "2.4" && "$pxb_major" != "8.0" ]]; then
            record_check_err "manifest PXB_VERSION=$PXB_VERSION 主版本不识别: $pxb_major"
        elif resolve_pxb_bins "$pxb_major" "PXB $PXB_VERSION"; then
            pxb_ok=1
            log_info "恢复选择 PXB: $PXB_XTRABACKUP (manifest PXB_VERSION=$PXB_VERSION)"
        else
            local err_line
            while IFS= read -r err_line; do
                [[ -n "$err_line" ]] && record_check_err "$err_line"
            done <<< "$PXB_ERR"
        fi
    fi

    # 3. 解压依赖检查
    if check_decompress_deps "${COMPRESSION:-}" "$pxb_ok"; then
        log_info "$DECOMPRESS_MSG"
    else
        record_check_err "$DECOMPRESS_MSG"
    fi

    # 4. 目标机 my.cnf 与 datadir 解析
    TARGET_DATADIR=""
    if [[ ! -r "$TARGET_CONFIG" ]]; then
        record_check_err "目标配置文件不可读: $TARGET_CONFIG"
    elif TARGET_DATADIR=$(parse_target_datadir 2>/dev/null); then
        log_info "目标 datadir: $TARGET_DATADIR"
    else
        record_check_err "无法从 $TARGET_CONFIG 解析 datadir"
    fi

    # 5. 恢复工作目录父目录存在且可写
    local work_parent
    work_parent=$(dirname "$RESTORE_WORK_DIR")
    if [[ -d "$work_parent" && -w "$work_parent" ]]; then
        log_info "工作目录父目录可写: $work_parent"
    else
        record_check_err "工作目录父目录不存在或不可写: $work_parent"
    fi
    [[ -d "$RESTORE_WORK_DIR" ]] && log_warn "RESTORE_WORK_DIR 已存在: $RESTORE_WORK_DIR，extract 阶段会检查是否为空"

    # 6. 目标 datadir、独立 log_bin 目录与目标 MySQL 停止状态检查
    if [[ -n "$TARGET_DATADIR" ]]; then
        if [[ ! -d "$TARGET_DATADIR" ]]; then
            record_check_err "目标 datadir 不存在: $TARGET_DATADIR"
        elif ! is_dir_empty "$TARGET_DATADIR"; then
            record_check_err "目标 datadir 非空: $TARGET_DATADIR"
        else
            log_info "目标 datadir 为空: $TARGET_DATADIR"
        fi

        local ext_log_bin_dir=""
        if ext_log_bin_dir=$(parse_target_external_log_bin_dir "$TARGET_CONFIG" "$TARGET_DATADIR"); then
            if [[ ! -d "$ext_log_bin_dir" ]]; then
                log_warn "目标独立 log_bin 目录不存在: $ext_log_bin_dir（copyback/moveback 会拦截，请先创建并确保为空）"
            elif ! is_dir_empty "$ext_log_bin_dir"; then
                log_warn "目标独立 log_bin 目录非空: $ext_log_bin_dir（copyback/moveback 会拦截，请先备份/清理旧文件）"
            else
                log_info "目标独立 log_bin 目录为空: $ext_log_bin_dir"
            fi
        fi

        if check_target_mysql_stopped "$TARGET_DATADIR"; then
            log_info "目标 MySQL 未运行"
        else
            record_check_err "$TARGET_MYSQL_ERR"
        fi
    fi

    # 7. 打印备份大小、恢复目录大小及所在文件系统磁盘空间（供人工评估磁盘余量）
    log_restore_sizes
    log_dir_disk_space "恢复目录" "$RESTORE_WORK_DIR"
    [[ -n "$TARGET_DATADIR" ]] && log_dir_disk_space "目标 datadir " "$TARGET_DATADIR"

    # 8. MD5 完整性校验（dry-run 下跳过耗时的内容计算，仅检查 md5sum.base 是否存在）
    if [[ "${CHECKSUM_TYPE:-}" == "md5" ]]; then
        if [[ -f "$RESTORE_SOURCE_DIR/md5sum.base" ]]; then
            if [[ "$DRY_RUN" -eq 1 ]]; then
                log_dry_run "跳过 MD5 内容计算（已确认存在: $RESTORE_SOURCE_DIR/md5sum.base；正式执行将校验完整性）"
            else
                log_info "开始校验 md5"
                if (cd "$RESTORE_SOURCE_DIR" && md5sum -c md5sum.base >/dev/null 2>&1); then
                    log_info "md5 校验通过"
                else
                    record_check_err "md5 校验失败"
                fi
            fi
        elif [[ "${CHECKSUM:-}" == skipped* ]]; then
            log_info "备份时因超过 ${CHECKSUM_MAX_GB}G 跳过 md5，恢复侧同样跳过"
        else
            record_check_err "CHECKSUM_TYPE=md5 但缺少 md5sum.base: $RESTORE_SOURCE_DIR/md5sum.base"
        fi
    fi

    # 汇总预检结果
    if [[ "$_CHECK_ERRORS" -gt 0 ]]; then
        print_failure_hint \
            "1. 本次预检未修改备份目录、work 目录或目标 datadir" \
            "2. 请按上方 [ERROR] 逐项修复后重新执行: $0 restore check"
        die "$EXIT_PREFLIGHT" "restore check 失败，共 $_CHECK_ERRORS 项检查未通过"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "restore check 演练通过（未写持久化日志，已跳过 MD5 内容计算）"
    else
        log_info "restore check 通过"
    fi

    local recover_desc="解流+解压+prepare"
    [[ "${COMPRESSION:-}" == "none" ]] && recover_desc="解流+prepare"
    print_next_stage "下一阶段（两步恢复）" \
        "$0 restore recover [--background]     # 第 1 步：${recover_desc}" \
        "$0 restore copyback [--background]    # 第 2 步：或 moveback"
}

# -----------------------------------------------------------------------------
# 6.2 内部核心阶段：解流预检 / 解流解压 / prepare
# -----------------------------------------------------------------------------

# 解流（+解压）前置准备：校验源目录、manifest、工具与解压依赖 -> 判空 -> 加锁建 work/data -> 备份 manifest 快照
extract_preflight() {
    [[ -d "$RESTORE_SOURCE_DIR" ]] || die "$EXIT_RESTORE_FAIL" "RESTORE_SOURCE_DIR 不存在"
    read_manifest "$RESTORE_SOURCE_DIR"
    validate_restore_manifest
    [[ -f "$RESTORE_SOURCE_DIR/$STREAM" ]] || die "$EXIT_RESTORE_FAIL" "备份 stream 文件不存在: $RESTORE_SOURCE_DIR/$STREAM"
    select_pxb_by_manifest "$PXB_VERSION"

    local dep_rc=0
    check_decompress_deps "${COMPRESSION:-}" 1 || dep_rc=$?
    if [[ "$dep_rc" -eq 1 ]]; then
        die "$EXIT_PREFLIGHT" "$DECOMPRESS_MSG"
    elif [[ "$dep_rc" -ne 0 ]]; then
        die "$EXIT_RESTORE_FAIL" "$DECOMPRESS_MSG"
    fi

    local work_data="$RESTORE_WORK_DIR/data"
    if [[ -d "$work_data" ]] && ! is_dir_empty "$work_data"; then
        die "$EXIT_PREFLIGHT" "work/data 非空，请先清理: $work_data"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        local work_probe
        work_probe=$(nearest_existing_dir "$RESTORE_WORK_DIR")
        [[ -d "$work_probe" && -w "$work_probe" ]] || \
            die "$EXIT_PREFLIGHT" "RESTORE_WORK_DIR 不可写（检查路径: $work_probe）: $RESTORE_WORK_DIR"
        check_lock_dry_run
        log_dir_disk_space "恢复目录" "$RESTORE_WORK_DIR"
        return 0
    fi

    acquire_lock
    mkdir -p "$work_data" || die "$EXIT_PREFLIGHT" "无法创建 work/data"
    # 复制 manifest 快照到工作目录，后续 prepare/copyback 优先读取快照，避免源目录变动影响
    cp "$RESTORE_SOURCE_DIR/$MANIFEST_FILE" "$RESTORE_WORK_DIR/$MANIFEST_FILE" || die "$EXIT_RESTORE_FAIL" "无法复制 manifest 到 work 目录"
}

# 解流（及按需解压）到 $RESTORE_WORK_DIR/data：
#   - COMPRESSION=none：仅执行 xbstream -x 纯解流
#   - 压缩备份 + xbstream 支持 --decompress（PXB 8.0）：一步解流+解压（原生 quicklz/zstd，无需 qpress）
#   - 压缩备份 + 旧版 xbstream（PXB 2.4）：先 xbstream -x 解流，再 xtrabackup --decompress 两步解压
do_extract() {
    local work_data="$RESTORE_WORK_DIR/data"
    local extract_log="$RESTORE_WORK_DIR/extract.log"
    local decompress_log="$RESTORE_WORK_DIR/decompress.log"

    local xbstream_cmd=() decompress_cmd=()
    local extract_label="" dry_mode_desc=""
    if [[ "${COMPRESSION:-}" == "none" ]]; then
        xbstream_cmd=("$PXB_XBSTREAM" -x --verbose --parallel="$PARALLEL" -C "$work_data")
        extract_label="xbstream 解流"
        dry_mode_desc="未压缩纯解流（COMPRESSION=none，并行: $PARALLEL），日志: $extract_log"
    elif xbstream_supports_decompress "$PXB_XBSTREAM"; then
        xbstream_cmd=("$PXB_XBSTREAM" -x --decompress --verbose --parallel="$PARALLEL" --decompress-threads="$PARALLEL" -C "$work_data")
        extract_label="xbstream 解流+解压"
        dry_mode_desc="xbstream 一步解流+解压（COMPRESSION=${COMPRESSION:-}，并行: $PARALLEL），日志: $extract_log"
    else
        xbstream_cmd=("$PXB_XBSTREAM" -x --verbose --parallel="$PARALLEL" -C "$work_data")
        decompress_cmd=("$PXB_XTRABACKUP" --decompress --remove-original --parallel="$PARALLEL" --target-dir="$work_data")
        extract_label="xbstream 解流"
        dry_mode_desc="两步解流+解压（COMPRESSION=${COMPRESSION:-}，并行: $PARALLEL），日志: $extract_log / $decompress_log"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "预计准备目录: mkdir -p $work_data && cp $RESTORE_SOURCE_DIR/$MANIFEST_FILE $RESTORE_WORK_DIR/$MANIFEST_FILE"
        log_dry_run "模式: $dry_mode_desc"
        echo "  ${xbstream_cmd[*]} < $RESTORE_SOURCE_DIR/$STREAM >> $extract_log 2>&1"
        if [[ ${#decompress_cmd[@]} -gt 0 ]]; then
            echo "  ${decompress_cmd[*]} >> $decompress_log 2>&1"
        fi
        return 0
    fi

    : > "$extract_log"
    : > "$decompress_log"

    log_info "执行 ${extract_label}（并行: $PARALLEL），详细日志见 $extract_log"
    if ! "${xbstream_cmd[@]}" < "$RESTORE_SOURCE_DIR/$STREAM" >> "$extract_log" 2>&1; then
        print_failure_hint \
            "1. 查看解流日志: tail -n 50 $extract_log" \
            "2. 当前状态: 源备份与目标 datadir 均未修改；$work_data 可能残留半成品" \
            "3. 修复原因后须先清空工作数据再重试: rm -rf $work_data && $0 restore recover（或 restore extract）"
        die "$EXIT_RESTORE_FAIL" "${extract_label}失败，日志: $extract_log"
    fi

    if [[ ${#decompress_cmd[@]} -gt 0 ]]; then
        log_info "执行 xtrabackup --decompress（并行: $PARALLEL），详细日志见 $decompress_log"
        if ! "${decompress_cmd[@]}" >> "$decompress_log" 2>&1; then
            print_failure_hint \
                "1. 查看解压日志: tail -n 50 $decompress_log" \
                "2. 当前状态: 源备份与目标 datadir 均未修改；$work_data 可能混有已解压与未解压(.qp)文件" \
                "3. 修复原因后须先清空工作数据再重试: rm -rf $work_data && $0 restore recover（或 restore extract）"
            die "$EXIT_RESTORE_FAIL" "xtrabackup decompress 失败，日志: $decompress_log"
        fi
    fi
}

# 对 work/data 执行 xtrabackup --prepare，并双重校验日志出现 completed OK! 且达到 full-prepared
do_prepare() {
    local work_data="$RESTORE_WORK_DIR/data"
    local prepare_log="$RESTORE_WORK_DIR/prepare.log"
    local prepare_cmd=("$PXB_XTRABACKUP" --use-memory="$USE_MEMORY" --prepare --target-dir="$work_data")

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "预计执行 prepare（内存: $USE_MEMORY），日志: $prepare_log"
        echo "  ${prepare_cmd[*]} > $prepare_log 2>&1"
        log_dry_run "预计校验: $prepare_log 末尾包含 'completed OK!' 且 $work_data/xtrabackup_checkpoints 中 backup_type=full-prepared"
        return 0
    fi

    : > "$prepare_log"
    log_info "执行 xtrabackup --prepare（内存: $USE_MEMORY），详细日志见 $prepare_log"
    if ! "${prepare_cmd[@]}" > "$prepare_log" 2>&1; then
        print_failure_hint \
            "1. 查看 prepare 日志: tail -n 50 $prepare_log" \
            "2. 当前状态: 源备份与目标 datadir 均未修改；$work_data 处于未完成/半 prepare 状态（copyback/moveback 会拒绝执行）" \
            "3. 若明确是内存不足等资源问题且文件未受损，可调整 USE_MEMORY 后尝试: $0 restore prepare" \
            "4. 若不确定文件是否已损坏，建议清空工作数据并重跑: rm -rf $work_data && $0 restore recover"
        die "$EXIT_RESTORE_FAIL" "xtrabackup --prepare 失败，日志: $prepare_log"
    fi

    if ! grep -q 'completed OK!' < <(tail -20 "$prepare_log"); then
        print_failure_hint \
            "1. 查看 prepare 日志末尾: tail -n 50 $prepare_log" \
            "2. 当前状态: 源备份与目标 datadir 均未修改；$work_data 可能未完成 prepare" \
            "3. 排查原因后建议清空工作数据并重跑: rm -rf $work_data && $0 restore recover"
        die "$EXIT_RESTORE_FAIL" "prepare 日志未出现 completed OK!，日志: $prepare_log"
    fi

    local bk_type
    bk_type=$(get_checkpoint_type "$work_data")
    if [[ "$bk_type" != "full-prepared" ]]; then
        print_failure_hint \
            "1. 查看状态文件与日志: cat $work_data/xtrabackup_checkpoints && tail -n 50 $prepare_log" \
            "2. 当前状态: 源备份与目标 datadir 均未修改；$work_data 未达到 full-prepared" \
            "3. 排查原因后建议清空工作数据并重跑: rm -rf $work_data && $0 restore recover"
        die "$EXIT_RESTORE_FAIL" "xtrabackup_checkpoints backup_type != full-prepared: ${bk_type:-空}（文件: $work_data/xtrabackup_checkpoints，日志: $prepare_log）"
    fi
}

# -----------------------------------------------------------------------------
# 6.3 恢复第 1 步（合并入口及分步重试入口）
# -----------------------------------------------------------------------------

# 合并入口（推荐）：一次完成解流 + 解压 + prepare（两步恢复的第 1 步）
cmd_restore_recover() {
    log_info "开始 restore recover"
    extract_preflight
    do_extract
    do_prepare
    log_restore_sizes
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "restore recover 演练完成（未修改任何文件或目录）"
        return 0
    fi
    log_info "restore recover 完成，状态: full-prepared"
    print_next_stage "下一阶段（二选一）" \
        "$0 restore copyback [--background]    # 保留 work 数据" \
        "$0 restore moveback [--background]    # 移动 work 数据，节省空间"
}

# 分步重试入口：仅执行解流（+解压）到 work/data
cmd_restore_extract() {
    log_info "开始 restore extract"
    extract_preflight
    do_extract
    log_restore_sizes
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "restore extract 演练完成（未修改任何文件或目录）"
        return 0
    fi
    log_info "restore extract 完成: $RESTORE_WORK_DIR/data"
    print_next_stage "下一阶段" \
        "$0 restore prepare [--background]"
}

# 分步重试入口：仅对已解流的 work/data 执行 --prepare
cmd_restore_prepare() {
    log_info "开始 restore prepare"

    local work_data="$RESTORE_WORK_DIR/data"
    [[ -d "$work_data" ]] || die "$EXIT_RESTORE_FAIL" "work/data 不存在: $work_data"

    read_restore_manifest
    validate_restore_manifest
    select_pxb_by_manifest "$PXB_VERSION"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        if [[ -r "$work_data/xtrabackup_checkpoints" ]]; then
            local cur_type
            cur_type=$(get_checkpoint_type "$work_data")
            log_info "当前 work/data backup_type: ${cur_type:-未解析}"
        fi
        check_lock_dry_run
        do_prepare
        log_dry_run "restore prepare 演练完成（未修改任何文件或目录）"
        return 0
    fi

    acquire_lock
    do_prepare

    log_info "restore prepare 完成，状态: full-prepared"
    print_next_stage "下一阶段（二选一）" \
        "$0 restore copyback [--background]    # 保留 work 数据" \
        "$0 restore moveback [--background]    # 移动 work 数据，节省空间"
}

# -----------------------------------------------------------------------------
# 6.4 恢复第 2 步：数据落盘与后续接管指引（命令：restore copyback | moveback）
# -----------------------------------------------------------------------------

# 生成分版本、动态编号的后续人工接管操作清单（copyback/moveback 完成后调用）
print_post_restore_guide() {
    local work_data="$1"
    local ext_log_bin_dir="$2"

    local step=1
    local src_ver="${SERVER_VERSION:-}"
    local src_major=""
    [[ -n "$src_ver" ]] && src_major=$(parse_major_version "$src_ver")
    local src_is_replica="${SOURCE_IS_REPLICA:-}"
    resolve_repl_terms "$src_ver"

    echo ""
    echo "===== 后续操作提示 ====="

    # 1. 数据目录（及独立 log_bin 目录）属主修正
    echo "${step}. 修改数据目录属主："
    echo "   chown -R mysql:mysql $TARGET_DATADIR"
    [[ -n "$ext_log_bin_dir" ]] && echo "   chown -R mysql:mysql $ext_log_bin_dir"
    echo ""
    ((step++))

    # 2. 对比源库与目标库 server_id，降低主从拓扑 ID 冲突风险（仅提醒，不阻断）
    local src_cnf="$RESTORE_SOURCE_DIR/my.cnf"
    local src_sid="" tgt_sid=""
    [[ -r "$src_cnf" ]] && src_sid=$(parse_cnf_option "$src_cnf" "server-id" 2>/dev/null || true)
    [[ -r "$TARGET_CONFIG" ]] && tgt_sid=$(parse_cnf_option "$TARGET_CONFIG" "server-id" 2>/dev/null || true)

    if [[ -n "$src_sid" && -n "$tgt_sid" ]]; then
        if [[ "$src_sid" == "$tgt_sid" ]]; then
            echo "${step}. [WARN] 源端与目标端 server_id 均为 ${tgt_sid}！启动前请先修改 $TARGET_CONFIG 中的 server_id，确保拓扑内唯一。"
        elif [[ "$src_is_replica" == "yes" ]]; then
            echo "${step}. [INFO] server_id 检查: 源端=${src_sid}, 目标端=${tgt_sid}（不同）。本次备份源自从库，请同时确认与主库及其他从库均不同。"
        elif [[ "$src_is_replica" == "no" ]]; then
            echo "${step}. [INFO] server_id 检查: 源端=${src_sid}, 目标端=${tgt_sid}（不同）。"
        else
            echo "${step}. [INFO] server_id 检查: 源端=${src_sid}, 目标端=${tgt_sid}（不同；如本次从从库克隆，请同时确认与主库及其他从库均不同）。"
        fi
    else
        echo "${step}. [WARN] 无法完整对比 server_id（源端=${src_sid:-未解析}, 目标端=${tgt_sid:-未解析}）。启动前请人工确认 $TARGET_CONFIG 中的 server_id 唯一（8.0 默认 1、5.7 默认 0；不支持解析 !include/!includedir）。"
    fi
    echo ""
    ((step++))

    # 3. 提醒处理 auto.cnf（避免 server_uuid 冲突）与 mysqld-auto.cnf（8.0 持久化变量）
    if [[ -f "$TARGET_DATADIR/auto.cnf" ]]; then
        echo "${step}. 检测到 $TARGET_DATADIR/auto.cnf 存在，建议删除以避免 server_uuid 与源库重复："
        echo "   rm -f $TARGET_DATADIR/auto.cnf"
        echo ""
        ((step++))
    fi
    if [[ -f "$TARGET_DATADIR/mysqld-auto.cnf" ]]; then
        echo "${step}. 检测到 $TARGET_DATADIR/mysqld-auto.cnf 存在，请检查是否包含源库绝对路径，不要盲目删除："
        echo "   cat $TARGET_DATADIR/mysqld-auto.cnf"
        echo ""
        ((step++))
    fi

    # 4. 若备份源自从库，提醒先禁止自动拉起旧复制通道并清理旧通道信息
    if [[ "$src_is_replica" == "yes" ]]; then
        echo "${step}. 本次备份源自从库，启动新从库前建议在 $TARGET_CONFIG 中先设置 ${REPL_SKIP_OPT}（避免自动连接旧复制通道），启动后先执行："
        echo "   ${REPL_RESET_CMD}"
        echo ""
        ((step++))
    fi

    # 5. 分版本输出 GTID 处理指引：
    #    - MySQL 8.0 自动恢复 GTID，切勿用 xtrabackup_binlog_info 覆盖（规避 Bug #102175）
    #    - MySQL 5.7 需手工执行 RESET MASTER + SET GLOBAL gtid_purged
    local binlog_info="$work_data/xtrabackup_binlog_info"
    local gtid_rc=0
    parse_binlog_info_gtid "$binlog_info" || gtid_rc=$?

    if [[ "$src_major" == "8.0" ]]; then
        cat <<EOF
${step}. GTID 说明（MySQL 8.0）:
   无需执行 RESET MASTER / SET GLOBAL gtid_purged。
   8.0 启动后会自动结合 mysql.gtid_executed 与备份携带的最后 binlog 恢复 GTID；
   若启动后 @@GLOBAL.gtid_executed 与 xtrabackup_binlog_info 不一致，请以实例自身为准，切勿覆盖
   （受 MySQL Bug #102175 影响，8.0.41 及更早版本高并发下 xtrabackup_binlog_info 的 GTID 可能落后于实际数据）。
EOF
        if [[ -n "$ext_log_bin_dir" ]]; then
            echo "   备份携带的最后 binlog 与 index 已拷贝至独立目录 $ext_log_bin_dir，启动前勿清空该目录（并请确认已完成上方 chown）；"
        fi
        echo "   启动后核对 @@GLOBAL.gtid_executed 非空，再用 ${REPL_AUTO_POS_OPT} 配置复制。"
        [[ "$gtid_rc" -eq 0 ]] && echo "   （参考：xtrabackup_binlog_info 记录的 GTID='${BINLOG_GTID}'）"
    else
        case "$gtid_rc" in
            0)
                echo "${step}. 启动 MySQL 后设置 GTID："
                echo "   RESET MASTER;"
                echo "   SET GLOBAL gtid_purged='${BINLOG_GTID}';"
                ;;
            1) log_warn "未找到 xtrabackup_binlog_info，跳过 GTID 提示" ;;
            2) log_warn "xtrabackup_binlog_info 无 GTID 列（列数=$BINLOG_COLS），跳过 GTID 提示" ;;
            3) log_warn "xtrabackup_binlog_info 中 GTID 为空，跳过 GTID 提示" ;;
        esac
    fi

    echo ""
    echo "======================="
}

# 将已 full-prepared 的数据复制（copyback）或移动（moveback）到目标 datadir，不自动启动 MySQL
cmd_restore_copyback_or_moveback() {
    local mode="$1"  # copyback | moveback
    log_info "开始 restore $mode"

    # ---------- 阶段 1：严格前置安全校验 ----------
    [[ -r "$TARGET_CONFIG" ]] || die "$EXIT_CONFIG" "TARGET_CONFIG 不可读: $TARGET_CONFIG"
    TARGET_DATADIR=$(parse_target_datadir)
    local work_data="$RESTORE_WORK_DIR/data"

    check_mysql_not_running "$TARGET_DATADIR"
    check_target_datadir_empty "$TARGET_DATADIR"

    local ext_log_bin_dir=""
    if ext_log_bin_dir=$(parse_target_external_log_bin_dir "$TARGET_CONFIG" "$TARGET_DATADIR"); then
        check_target_external_log_bin_empty "$ext_log_bin_dir"
    fi

    [[ -d "$work_data" ]] || die "$EXIT_RESTORE_FAIL" "work/data 不存在: $work_data"
    [[ "$(get_checkpoint_type "$work_data")" == "full-prepared" ]] || \
        die "$EXIT_RESTORE_FAIL" "work/data 未 prepare 或 backup_type 不是 full-prepared"

    [[ "$(realpath "$TARGET_DATADIR")" == "$(realpath "$work_data")" ]] && \
        die "$EXIT_PREFLIGHT" "TARGET_DATADIR 与 work/data 是同一目录"

    read_restore_manifest
    validate_restore_manifest
    select_pxb_by_manifest "$PXB_VERSION"
    log_restore_sizes

    local action_flag="--copy-back"
    [[ "$mode" == "moveback" ]] && action_flag="--move-back"
    local copyback_log="$RESTORE_WORK_DIR/${mode}.log"
    local apply_cmd=("$PXB_XTRABACKUP" --defaults-file="$TARGET_CONFIG" "$action_flag" --target-dir="$work_data")

    if [[ "$DRY_RUN" -eq 1 ]]; then
        check_lock_dry_run
        log_dir_disk_space "目标 datadir " "$TARGET_DATADIR"
        log_dry_run "预计执行命令（日志: $copyback_log）:"
        echo "  ${apply_cmd[*]} > $copyback_log 2>&1"
        if [[ "$mode" == "moveback" ]]; then
            log_dry_run "数据影响: 将 $work_data 移动至 $TARGET_DATADIR（moveback 会移走 work/data，不自动启动 MySQL）"
        else
            log_dry_run "数据影响: 将 $work_data 复制至 $TARGET_DATADIR（copyback 会保留 work/data，不自动启动 MySQL）"
        fi
        [[ -n "$ext_log_bin_dir" ]] && log_dry_run "独立 log_bin 目录: 备份携带的最后 binlog 与 index 将写入 $ext_log_bin_dir"
        log_dry_run "restore $mode 演练完成（未修改任何文件或目录）"
        return 0
    fi

    # ---------- 阶段 2：加锁并执行 --copy-back 或 --move-back ----------
    acquire_lock
    : > "$copyback_log"

    if ! "${apply_cmd[@]}" > "$copyback_log" 2>&1; then
        # 失败提示按模式区分：copyback 可清空 datadir 直接重试；moveback 双目录均残缺须从头 recover
        if [[ "$mode" == "moveback" ]]; then
            print_failure_hint \
                "1. 查看 moveback 日志: tail -n 50 $copyback_log" \
                "2. 当前状态: $TARGET_DATADIR 与 $work_data 均可能残缺；源备份 $RESTORE_SOURCE_DIR/$STREAM 仍完好" \
                "3. 修复原因后须清空两者并从头恢复: rm -rf $TARGET_DATADIR/* $work_data && $0 restore recover" \
                "   （若 $TARGET_DATADIR 含隐藏文件，请确认清空后再执行）"
        else
            print_failure_hint \
                "1. 查看 copyback 日志: tail -n 50 $copyback_log" \
                "2. 当前状态: $work_data 仍完整且为 full-prepared；$TARGET_DATADIR 可能残留部分文件" \
                "3. 修复原因后清空 $TARGET_DATADIR 并直接重试（无需重跑 recover）: $0 restore copyback"
        fi
        die "$EXIT_RESTORE_FAIL" "xtrabackup $action_flag 失败，日志: $copyback_log"
    fi

    log_info "restore $mode 完成，数据已放置到: $TARGET_DATADIR"

    # ---------- 阶段 3：输出分版本后续人工接管提示 ----------
    print_post_restore_guide "$work_data" "$ext_log_bin_dir"
}

# =============================================================================
# 7. 主入口（参数解析、日志重定向与命令分发）
# =============================================================================

# 严格解析命令行选项与位置参数（在后台分发与日志重定向之前完成，避免生成空日志文件）
parse_cli_args() {
    local show_help=0 arg
    CLI_BACKGROUND=0
    CLI_COMMAND=""
    CLI_ACTION=""
    CLI_CLEAN_ARGS=()

    for arg in "$@"; do
        case "$arg" in
            --background) CLI_BACKGROUND=1 ;;
            --dry-run)    DRY_RUN=1 ;;
            --help|-h)    show_help=1 ;;
            -*)           usage_error "不支持的选项: $arg" ;;
            *)            CLI_CLEAN_ARGS+=("$arg") ;;
        esac
    done

    if [[ "$show_help" -eq 1 ]]; then
        usage
        exit "$EXIT_OK"
    fi
    if [[ ${#CLI_CLEAN_ARGS[@]} -lt 1 ]]; then
        brief_help
        exit "$EXIT_USAGE"
    fi
    if [[ "$DRY_RUN" -eq 1 && "$CLI_BACKGROUND" -eq 1 ]]; then
        usage_error "--dry-run 不能与 --background 同时使用"
    fi

    CLI_COMMAND="${CLI_CLEAN_ARGS[0]}"
    case "$CLI_COMMAND" in
        backup)
            [[ ${#CLI_CLEAN_ARGS[@]} -eq 1 ]] || usage_error "backup 不接受额外参数: ${CLI_CLEAN_ARGS[*]:1}"
            ;;
        restore)
            if [[ ${#CLI_CLEAN_ARGS[@]} -lt 2 ]]; then
                brief_help
                exit "$EXIT_USAGE"
            fi
            CLI_ACTION="${CLI_CLEAN_ARGS[1]}"
            case "$CLI_ACTION" in
                check|recover|extract|prepare|copyback|moveback) ;;
                *) usage_error "未知的 restore 子命令: $CLI_ACTION" ;;
            esac
            [[ ${#CLI_CLEAN_ARGS[@]} -eq 2 ]] || usage_error "restore $CLI_ACTION 不接受额外参数: ${CLI_CLEAN_ARGS[*]:2}"
            ;;
        *)
            usage_error "未知命令: $CLI_COMMAND"
            ;;
    esac
}

main() {
    # 1. 严格解析与校验参数
    parse_cli_args "$@"

    local log_prefix="backup"
    [[ "$CLI_COMMAND" == "restore" ]] && log_prefix="restore_${CLI_ACTION}"

    # 2. 后台模式分发（仅允许合法的 backup 或 restore <action>）
    if [[ "$CLI_BACKGROUND" -eq 1 ]]; then
        run_background "$log_prefix" "${CLI_CLEAN_ARGS[@]}"
    fi

    # 3. 前台模式日志重定向（dry-run 仅输出到终端，不持久化日志文件）
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry_run "已启用演练模式（--dry-run）：仅执行只读预检并打印计划命令，不修改任何文件/目录，不写持久化日志"
    elif [[ "$XBK_BG_CHILD" -ne 1 ]]; then
        if mkdir -p "$LOG_ROOT" 2>/dev/null; then
            XBK_LOG_FILE="$LOG_ROOT/${log_prefix}_$(date '+%Y%m%d_%H%M%S').log"
            export XBK_LOG_FILE
            exec > >(tee -a "$XBK_LOG_FILE") 2>&1
            log_info "前台日志已重定向到: $XBK_LOG_FILE"
        else
            log_warn "无法创建 LOG_ROOT: $LOG_ROOT，前台输出不写日志文件"
        fi
    fi

    # 4. 后台子进程：写入自身真实 PID 并注册 EXIT trap，退出时更新 .exit 状态并自动删除 .pid
    if [[ "$XBK_BG_CHILD" -eq 1 ]]; then
        [[ -n "${XBK_PID_FILE:-}" ]] && echo "$$" > "$XBK_PID_FILE"
        trap 'bg_on_exit $?' EXIT
    fi

    # 5. 分发并执行目标子命令
    local rc=0
    case "$CLI_COMMAND" in
        backup)
            cmd_backup
            ;;
        restore)
            case "$CLI_ACTION" in
                check)             cmd_restore_check ;;
                recover)           cmd_restore_recover ;;
                extract)           cmd_restore_extract ;;
                prepare)           cmd_restore_prepare ;;
                copyback|moveback) cmd_restore_copyback_or_moveback "$CLI_ACTION" ;;
            esac
            ;;
    esac
    rc=$?

    # 6. 释放互斥锁并输出最终状态（后台子进程的 .exit 写入与 .pid 删除由 EXIT trap 统一完成）
    release_lock

    if [[ "$rc" -eq 0 ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry_run "演练结束（退出码: 0）"
        else
            log_info "操作成功完成"
        fi
    else
        log_error "操作失败，退出码: $rc"
        [[ -n "${XBK_LOG_FILE:-}" ]] && log_error "主日志文件: $XBK_LOG_FILE"
    fi

    exit "$rc"
}

main "$@"
