# Percona XtraBackup 统一备份/恢复脚本设计文档（V1.3）

- **实现文件**：[mysql-xbk-replica.sh](mysql-xbk-replica.sh)（V1.3）
- **更新日期**：2026-12-21
- **适用范围**：MySQL 5.7 + PXB 2.4.x；MySQL 8.0 + PXB 8.0.x
- **核心目标**：以单个脚本完成全量备份与全量恢复（用于搭建从库），路径集中在脚本顶部配置，支持前后台运行与精简元数据。

> 使用步骤与运维操作指引请参阅 [README.md](README.md)。

---

## 1. 设计边界与关键决策

| 维度 | 设计决策 |
|---|---|
| 备份/恢复类型 | 仅全量备份与全量恢复；不做增量与增量合并 |
| 自动清理 | 不提供 `prune` / `list` / `verify`，不自动删除历史备份 |
| 元数据模型 | 单备份一目录、文件平铺；使用精简 `manifest`，无 `meta/`、`chain`、`index`、`BASE_ID` |
| 配置方式 | 无独立配置文件，所有路径与参数固定在脚本顶部；命令行不接受路径参数 |
| 多实例 | 单脚本对应单实例（通过修改顶部配置或复制脚本区分实例） |
| PXB 选择 | 备份按源库 MySQL 主版本选择，恢复按 `manifest.PXB_VERSION` 主版本选择；仅校验被选中那一套 |
| 压缩与解压 | `COMPRESS=on\|off`（默认 `on`）；`on` 时 `--compress` 使用当前 PXB 默认算法，恢复端自动一步或两步解压；`off` 时不压缩，写入 `COMPRESSION=none`，恢复端仅纯 `xbstream -x` 解流 |
| 空间策略 | 不做空间预检与拦截；统一通过 `du -sb` 打印备份流与恢复目录大小供人工判断 |
| 安全前置 | `copyback`/`moveback` 要求目标 MySQL 已停、目标 `datadir` 存在且为空、`work/data` 已 `full-prepared` 且非同一目录 |
| 后续接管 | `copyback`/`moveback` 均不自动启动 MySQL，仅打印属主修改、`auto.cnf`/`mysqld-auto.cnf` 提醒及 `gtid_purged` SQL |
| 版本自校验 | 不传 `--slave-info` 与 `--no-server-version-check`，由 PXB 自身校验服务端版本 |
| 后台执行 | 内置 `--background`（`nohup`/`setsid`）；**注意**：仓库内 `mysql-xbk-replica.sh` 权限保持 `0644`，使用 `--background` 前须 `chmod +x` 并以 `./mysql-xbk-replica.sh` 或绝对路径调用（见 §9） |

---

## 2. 模块结构与执行架构

`mysql-xbk-replica.sh` 内部按 7 个主要区块顺序组织（配置与帮助置顶，便于运维直接阅读和修改）：

1. **用户配置区**（`1.1` backup 使用：源库连接与备份输出；`1.2` restore 使用：恢复路径；`1.3` 其他：工具、性能与校验）
2. **帮助信息**（`brief_help` / `usage`）
3. **内部常量与退出码**（`EXIT_OK=0`、`EXIT_USAGE=10`～`EXIT_RESTORE_FAIL=15`、`MANIFEST_FILE`、`LOCK_NAME`、`XBK_BG_CHILD`、`DRY_RUN`）
4. **基础工具函数**：
   - `4.1` 日志输出、提示块与错误处理（`log` / `log_info` / `log_warn` / `log_error` / `log_dry_run` / `usage_error` / `die` / `print_failure_hint` / `print_next_stage` / `format_cmd_masked`）
   - `4.2` 操作互斥锁（`acquire_lock` / `release_lock` / `check_lock_dry_run`，基于 `flock -n`）
   - `4.3` 后台运行与退出码落盘（`run_background` / `bg_on_exit`）
   - `4.4` MySQL 与 PXB 工具/版本能力探测（`mysql_query`、`mysql_version`、`parse_major_version`、`version_ge`、`resolve_repl_terms`、`pxb_version_string`、`resolve_pxb_bins`、`select_pxb_by_mysql_version`、`select_pxb_by_manifest`、`pxb_supports_zstd`、`xbstream_supports_decompress`、`check_decompress_deps`）
   - `4.5` `manifest` 与 `xtrabackup` 元数据读写（`read_manifest`、`write_manifest`、`validate_restore_manifest`、`read_restore_manifest`、`get_checkpoint_type`、`parse_binlog_info_gtid`）
   - `4.6` 容量统计与可读格式（`get_size_bytes`、`human_size`、`log_restore_sizes`、`nearest_existing_dir`、`log_dir_disk_space`）
   - `4.7` `my.cnf` 解析与目标环境安全检查（`is_dir_empty`、`parse_cnf_option`、`parse_target_datadir`、`check_target_datadir_empty`、`parse_target_external_log_bin_dir`、`check_target_external_log_bin_empty`、`check_target_mysql_stopped`、`check_mysql_not_running`）
5. **备份核心流程**（`check_source_repl_env`、`log_source_datadir_size`、`detect_backup_compression`、`write_backup_checksum`、`cmd_backup`）
6. **恢复核心流程**（`6.1` `record_check_err` / `cmd_restore_check`、`6.2` `extract_preflight` / `do_extract` / `do_prepare`、`6.3` `cmd_restore_recover` / `cmd_restore_extract` / `cmd_restore_prepare`、`6.4` `print_post_restore_guide` / `cmd_restore_copyback_or_moveback`）
7. **主入口**（`parse_cli_args` / `main`：严格选项与参数校验、`--dry-run`/`--background` 互斥检查、`--background` 分发、前台 `tee` 日志重定向、后台 `EXIT` trap 兜底、命令执行、锁释放与退出码输出）

---

## 3. 命令接口

```text
mysql-xbk-replica.sh
├── backup [--background | --dry-run]
├── restore
│   ├── check [--background | --dry-run]       # 可选预检，逐项收集错误后汇总退出（--dry-run 跳过 MD5 内容计算）
│   ├── recover [--background | --dry-run]     # 推荐第 1 步：解流 + 解压 + prepare
│   ├── extract [--background | --dry-run]     # 分步重试：仅解流 + 解压
│   ├── prepare [--background | --dry-run]     # 分步重试：仅执行 --prepare
│   ├── copyback [--background | --dry-run]    # 推荐第 2 步：复制到目标 datadir（保留 work）
│   └── moveback [--background | --dry-run]    # 推荐第 2 步：移动到目标 datadir（同文件系统下省空间）
└── --help | -h
```

- 仅 `copyback` / `moveback` 会写入目标 `datadir`。
- **严格参数校验**：未知选项、未知命令、`restore` 缺少子命令或带多余位置参数（如 `restore check xxx`、`backup xxx`）、以及 `--dry-run` 与 `--background` 同时传入时，均在创建日志/启动后台前直接输出 `brief_help` 并以退出码 `10` 退出，不生成空日志文件。
- **`--dry-run` 演练模式**：仅输出到终端（不写持久化日志文件）、不加锁、不创建或修改任何目录/文件；完整执行对应命令的只读前置检查，通过后打印 `[DRY-RUN]` 计划命令（`backup` 自动脱敏密码）。
- 脚本顶部使用 `BASH_VERSION` 检测，非 `bash` 调用直接以退出码 `10` 退出。

---

## 4. 目录布局与 `manifest` 规范

```text
$BACKUP_ROOT/<YYYYMMDD_HHMMSS>/         # 单次全量备份产物（可 rsync 到从库）
├── stream.xbstream                     # 失败时重命名为 stream.xbstream.failed
├── xtrabackup.log                      # 备份完整 stderr 日志
├── my.cnf                              # 源库配置副本（只读参考）
├── xtrabackup_checkpoints              # --extra-lsndir 产物
├── xtrabackup_info                     # --extra-lsndir 产物
├── manifest                            # 元数据清单
└── md5sum.base                         # CHECKSUM_TYPE=md5 且未超阈值时生成

$RESTORE_WORK_DIR/
├── manifest                            # extract_preflight 时复制的快照
├── data/                               # 解流解压及 prepare 后的数据目录
│   ├── ibdata1 / mysql/ / sys/ / <业务库>/ ...
│   ├── ib_logfile0/1 (5.7 / 8.0.29-) 或 #innodb_redo/ (8.0.30+)
│   └── xtrabackup_checkpoints / xtrabackup_binlog_info / backup-my.cnf
├── extract.log                         # 解流日志（xbstream --verbose 逐文件输出）
├── decompress.log                      # 2.4 两步解压日志（8.0 一步/未压缩时为空）
├── prepare.log                         # prepare 日志
└── copyback.log / moveback.log

$LOG_ROOT/
├── .xbk.lock                           # 跨操作互斥锁
└── <backup|restore_<action>>_<YYYYMMDD_HHMMSS>.log/.pid/.exit
```

**`manifest` 字段（白名单固定集合）**：

| 字段 | 说明 |
|---|---|
| `ID` | 备份时间戳目录名（`YYYYMMDD_HHMMSS`） |
| `STATUS` | `running` / `success` / `failed` |
| `SERVER_VERSION` | 源库 `SELECT VERSION()` 输出 |
| `PXB_VERSION` | 解析自 `xtrabackup --version`（如 `2.4.29`、`8.0.35-36`） |
| `COMPRESSION` | `none`（`COMPRESS=off`）或实测/回退识别出的算法：`quicklz` / `zstd` |
| `STREAM` | 流文件名，固定为 `stream.xbstream` |
| `SIZE` | `stream.xbstream` 字节数 |
| `CHECKSUM_TYPE` | `md5` / `none` |
| `CHECKSUM` | MD5 值、`skipped(size><N>G)` 或 `none` |
| `START_TIME` / `END_TIME` | `YYYY-MM-DD HH:MM:SS` |
| `SOURCE_IS_REPLICA` | **可选字段**：`yes` / `no` / 空（`cmd_backup` 探测复制通道写入；不参与必选校验，兼容历史旧备份） |

**安全与一致性机制**：
- `write_manifest` 通过写临时文件 `$file.tmp.$$` 后 `mv` 实现原子替换。
- `read_manifest` 读取前先对白名单内全部 12 个键执行 `unset`（防止外部环境变量或上次读取值残留污染），忽略空行与 `#` 注释行，仅接受白名单键（防止注入 `PATH`/`LD_PRELOAD`），并剥离行尾 `\r` 与首尾成对引号。
- `validate_restore_manifest` 在 `extract` / `prepare` / `recover` / `copyback` / `moveback` 均校验 `STATUS`、`PXB_VERSION`、`STREAM`、`SIZE` 齐全且 `STATUS=success`（`SOURCE_IS_REPLICA` 可选，不拦截旧备份）。
- `extract_preflight` 将 `manifest` 快照复制到 `$RESTORE_WORK_DIR/manifest`，后续 `prepare` / `copyback` / `moveback` 通过 `read_restore_manifest` 优先读取快照，避免源备份目录中途变动。

---

## 5. 版本兼容与压缩识别设计

### 5.1 版本匹配规则

| MySQL 版本 | PXB 版本 | 说明 |
|---|---|---|
| `5.7.x` | `2.4.x` | 仅使用 `PXB24_*` |
| `8.0.x` | `8.0.x` | 仅使用 `PXB80_*`；PXB 8.0 已 EOL，**`8.0.35-36` 为最终版本**，官方支持备份 `MySQL 8.0.34+` 及后续任意 `8.0.x` |

- `pxb_version_string` 先过滤 `grep -i 'xtrabackup version'` 再取首行，避免 PXB 2.4 首行输出 `xtrabackup: recognized server arguments:` 导致版本号解析失败。
- 版本号解析在 `cmd_backup` preflight 阶段完成（取锁与创建 `$BACKUP_DIR` 之前），解析失败直接以退出码 `11` 退出，不残留空目录。
- 不传 `--no-server-version-check`，低版本 PXB 遇到不兼容的高版本 MySQL 时由 PXB 报错并走失败清理流程（退出码 `14`、`STATUS="failed"`）。

### 5.2 压缩开关与算法探测（备份端）

顶部配置 `COMPRESS="on|off"`（默认 `on`，preflight 校验非法值退出码 `11`）：

- **`COMPRESS=off`**：不传递 `--compress` 与 `--compress-threads`，备份成功后直接写入 `COMPRESSION="none"`。
- **`COMPRESS=on`**：传递 `--compress --compress-threads="$COMPRESS_THREADS"`，备份成功后按以下优先级识别并写入 `COMPRESSION`：
  1. **流头部实测（优先）**：读取 `stream.xbstream` 前 `65536` 字节，正则匹配 `(ibdata1|\.ibd|\.cnf|xtrabackup_info)\.(zst|qp)`，命中 `.zst` 记 `zstd`，命中 `.qp` 记 `quicklz`。
  2. **日志回退**：检查 `xtrabackup.log` 前 5 条匹配 `compress|zstd|qpress|QuickLZ` 的行是否含 `zstd`。
  3. **默认算法回退**：检查 `$PXB_XTRABACKUP --help` 中 `--compress[` 说明是否包含 `default algorithm is 'zstd'`；否则记 `quicklz`。

### 5.3 解压策略与依赖（恢复端）

| `manifest.COMPRESSION` | PXB 版本 | 内部后缀 | 解流解压路径 | `qpress` 依赖 |
|---|---|---|---|---|
| `none` | `2.4.x` / `8.0.x` | 无（明文） | 纯解流：`xbstream -x --parallel`（跳过 `--decompress`） | 不需要 |
| `quicklz` | `2.4.x` | `.qp` | 两步：`xbstream -x` + `xtrabackup --decompress --remove-original` | **需要** |
| `quicklz` | `8.0.26`～`8.0.33` | `.qp` | 一步：`xbstream -x --decompress`（原生） | 不需要 |
| `zstd` | `8.0.34+` | `.zst` | 一步：`xbstream -x --decompress`（原生） | 不需要 |

- 通过 `xbstream_supports_decompress` 动态检测 `xbstream --help` 是否包含 `--decompress`。
- 通过 `pxb_supports_zstd` 动态检测 `xtrabackup --help` 是否包含 `--compress-zstd-level`。
- 解流统一加 `xbstream --verbose`（2.4 与 8.0 均支持），逐文件进度写入 `extract.log`（默认静默）；PXB 2.4 的 `xtrabackup --decompress` 日志单独写入 `decompress.log`。
- 实测结论：设计早期参考源码注记 `--decompress` 自 `8.0.28-21` 起支持；在 `PXB 8.0.26-18` 上实测已原生支持一步解流解压（无需 `qpress`）。

---

## 6. 核心流程设计

### 6.1 备份流程（`cmd_backup`）

1. **preflight**：检查 `MYSQL_CLIENT` 可执行 → 连接源库执行 `SELECT VERSION()`（`MYSQL_SOCKET` 非空且存在时优先 socket，否则走 `MYSQL_HOST:MYSQL_PORT`）→ 仅允许主版本 `5.7` / `8.0` → 选择 PXB 并解析 `PXB_VERSION` → 检查 `MYSQL_CONFIG` 可读与 `COMPRESS=on|off` 合法 → **只读环境探测（`check_source_repl_env`）**：
   - `8.0.22+` 查询 `SHOW REPLICA STATUS;`（`5.7` / `8.0.21-` 查询 `SHOW SLAVE STATUS;`），设置 `SOURCE_IS_REPLICA`（`yes` / `no` / `""`）；
   - 查询 `@@gtid_mode`、`@@binlog_format`、`@@log_bin`、`@@read_only`、`@@super_read_only`，针对从库非 GTID、从库关 `log_bin`、从库非 `ROW`、从库未开只读等场景仅打印 `[INFO]`/`[WARN]` 提醒，不阻断备份也不增加权限要求；
   → `acquire_lock` → 创建 `$BACKUP_ROOT/<ts>`（已存在则失败退出）→ 写入初始 `manifest`（`STATUS=running`）。
2. **执行备份**：`--defaults-file` 置为首参；使用 `--stream=xbstream`、`--parallel`、`--extra-lsndir="$BACKUP_DIR"`、`--tmpdir="$BACKUP_DIR/tmp"`、`--target-dir="$BACKUP_DIR/tmp"`（`COMPRESS=on` 时追加 `--compress`、`--compress-threads`）；stdout 重定向到 `stream.xbstream`，stderr 到 `xtrabackup.log`。
3. **成功收尾**：写入 `COMPRESSION`（`off` 直接记 `none`，`on` 按 5.2 探测）→ 复制 `my.cnf` 副本（失败仅告警）→ 删除 `tmp/` → 计算 `SIZE` 并打印可读大小 → `CHECKSUM_TYPE=md5` 且 `SIZE / 1024^3 <= CHECKSUM_MAX_GB` 时生成 `md5sum.base`（`md5sum` 失败则记 `CHECKSUM="error"` 且不写残缺文件；超限则告警并写 `skipped(size><N>G)`）→ 原子写 `manifest`（`STATUS=success`）。
4. **失败收尾**：`STATUS=failed`、`END_TIME` 落盘 → 若存在残缺 `stream.xbstream` 则改名为 `stream.xbstream.failed` → 删除 `tmp/` → 原子写 `manifest` → 打印 `print_failure_hint`（日志路径、残留状态与重跑提示）→ 返回退出码 `14`。

### 6.2 `my.cnf` 解析（`parse_cnf_option`）

针对 `datadir`、`socket` 与 `server-id`/`server_id` 的提取使用内置 `awk` 解析器 `parse_cnf_option`：
- 优先匹配 `[mysqld]`、`[server]` 或无段头全局区；无命中时回退至任意段最后一次出现的值。
- 键名比较时忽略大小写并将 `_` 归一化为 `-`（兼容 `server-id` 与 `server_id`）。
- 兼容前导空格/Tab、键与值周围空白、成对单引号/双引号；不支持展开 `!include`/`!includedir`。
- 忽略整行 `#`/`;` 注释与空行；支持**引号外**行尾 `#` 注释（与 MySQL `my_default.cc` 一致，不把行尾 `;` 视为注释）。
- 用于 `parse_target_datadir`、`check_mysql_not_running`、`cmd_restore_check` 与 `cmd_restore_copyback_or_moveback` 的 `server_id` 对比。

### 6.3 恢复流程

- **`restore check`**（可选预检）：逐项检查并累计错误（不因单项失败提前终止）：源目录与 `manifest`（`STATUS=success`、stream 文件存在）→ 按 `PXB_VERSION` 选工具 → 压缩与 `qpress`/ZSTD 依赖（`COMPRESSION=none` 直接放行）→ 解析 `TARGET_DATADIR` → `$RESTORE_WORK_DIR` 父目录存在且可写 → 目标 `datadir` 存在且为空 → 独立 `log_bin` 目录检查（若 `log_bin` 在 `datadir` 之外，仅 `[WARN]` 提醒不存在或非空，不阻断）→ 目标 MySQL 未运行（检测 socket 监听与匹配 `--defaults-file` 或 `--datadir` 的 `mysqld` 进程）→ `log_restore_sizes` → MD5 校验（`skipped*` 放行，缺 `md5sum.base` 报错）。任一失败输出排查提示并汇总退出码 `13`。
- **`extract_preflight`**：校验源目录/`manifest`/工具与解压依赖（`check_decompress_deps`）→ 检查 `work/data` 不存在或为空 → `acquire_lock` → 创建 `work/data` → 复制 `manifest` 快照到 `$RESTORE_WORK_DIR/manifest`。
- **`do_extract`**：`COMPRESSION=none` 时仅做纯 `xbstream -x` 解流；压缩备份按 `xbstream_supports_decompress` 走一步或两步解压。解流日志写 `extract.log`（`--verbose` 逐文件输出），2.4 两步的 `xtrabackup --decompress` 日志写 `decompress.log`；失败提示残留半成品需先清空 `work/data`。
- **`do_prepare`**：执行前打印阶段日志；执行 `--use-memory="$USE_MEMORY" --prepare --target-dir="$work_data"`，日志写入 `prepare.log`；双重校验：末尾 20 行包含 `completed OK!` 且 `xtrabackup_checkpoints` 中 `backup_type` 等于 `full-prepared`；失败均附带 `prepare.log` 与清理/重试指引。
- **`restore recover`**：`extract_preflight` → `do_extract` → `do_prepare` → `log_restore_sizes`。
- **`restore extract` / `restore prepare`**：上述两段的独立入口，供 `recover` 中途失败后分步重试。
- **`restore copyback` / `restore moveback`**：确认目标 MySQL 已停 → 目标 `datadir` 存在且为空 → 若 `TARGET_CONFIG` 的 `log_bin` 位于 `datadir` 之外，拦截检查独立 `log_bin` 目录存在且为空（因 PXB 不会自行校验空目录，且会将备份携带的最后 binlog 与 index 写入该目录）→ `work/data` 为 `full-prepared` → `realpath` 非同一目录 → `read_restore_manifest` + `validate_restore_manifest` + 选工具 → `log_restore_sizes` → `acquire_lock` → 执行 `--copy-back` / `--move-back`（日志写入 `copyback.log` / `moveback.log`；失败时区分 `copyback` 可直接重试 vs `moveback` 须清空双目录并从 `recover` 重跑）→ 打印动态编号的后续提示：
  - `chown -R mysql:mysql`（含独立 `log_bin` 目录，如配置）
  - **`server_id` 对比**（`$RESTORE_SOURCE_DIR/my.cnf` vs `$TARGET_CONFIG`，结合 `SOURCE_IS_REPLICA` 给出精准提醒）
  - 条件提示 `auto.cnf` / `mysqld-auto.cnf`
  - **`SOURCE_IS_REPLICA="yes"`** 时提示 `skip_replica_start=ON`（`5.7`/`8.0.25-` 为 `skip_slave_start=ON`）与启动后先执行 `RESET REPLICA ALL;`（`5.7`/`8.0.21-` 为 `RESET SLAVE ALL;`）
  - **GTID 提示按主版本区分**：
    - **`8.0.x`**：明确提示**无需执行 `RESET MASTER / SET GLOBAL gtid_purged`**；以启动后实例自身 `@@GLOBAL.gtid_executed` 为准，**切勿**用 `xtrabackup_binlog_info` 覆盖（因 MySQL Bug `#102175`，`8.0.41-` 高并发下 `performance_schema.log_status` 的 GTID 可能落后于实际 binlog 位点，而 PXB 8.0 会同时备份最后 binlog 并在启动时结合 `mysql.gtid_executed` 恢复正确值）；若配置独立 `log_bin` 目录，提醒启动前**不要**清空（里面已拷贝最后 binlog 与 index），并用 `SOURCE_AUTO_POSITION=1`（`8.0.22-` 为 `MASTER_AUTO_POSITION=1`）配复制。
    - **`5.7.x`**（及未知版本）：从 `work/data/xtrabackup_binlog_info` 读取（跨行多 UUID 拼接还原），继续打印 `RESET MASTER; SET GLOBAL gtid_purged='...';`。

---

## 7. 日志、锁与后台机制

- **前台日志**：除 `--help`/`-h`、参数错误、`--dry-run` 及 `--background` 启动器外，若 `LOG_ROOT` 可创建，则通过 `exec > >(tee -a "$XBK_LOG_FILE") 2>&1` 同时输出终端并写入 `$LOG_ROOT/<prefix>_<ts>.log`。
- **后台模式（`--background`）**：
  - 仅支持 `backup` 与 `restore <action>`（与 `--dry-run` 互斥）；启动前先向 `.exit` 写入 `STATUS=running`，再设置 `XBK_BG_CHILD=1`、`XBK_LOG_FILE`、`XBK_PID_FILE`、`XBK_EXIT_FILE`，通过 `nohup bash "$0" ...`（回退 `setsid`）启动子进程，父进程在子进程仍存活时写入 `.pid` 后立即以 `0` 退出。
  - 子进程启动后写入自身真实 PID 并注册 `trap 'bg_on_exit $?' EXIT`，无论正常返回或 `die` 异常退出，均原子更新 `.exit` 为 `STATUS=success|failed` + `EXIT_CODE=<rc>` 并自动删除 `.pid` 文件。
- **互斥锁**：统一使用 `$LOG_ROOT/.xbk.lock`（`exec 200>"$LOCK_FILE"; flock -n 200`）。覆盖 `backup`、`recover`、`extract`、`prepare`、`copyback`、`moveback`；拿锁失败返回退出码 `12`。放于 `LOG_ROOT` 而非备份目录的原因：它是操作级锁而非备份产物，可跨时间戳备份互斥，且不随 `rsync` 传往从库（从库备份目录可能只读）。

---

## 8. 退出码

| 退出码 | 常量 | 含义 |
|---:|---|---|
| `0` | `EXIT_OK` | 成功（`--background` 父进程仅表示后台已启动，最终结果以 `.exit` 为准） |
| `10` | `EXIT_USAGE` | 参数/用法错误或非 `bash` 执行 |
| `11` | `EXIT_CONFIG` | 配置缺失、工具不可执行、版本号解析失败或不支持的主版本 |
| `12` | `EXIT_LOCK` | 操作锁冲突（已有其他 `mysql-xbk-replica.sh` 实例在运行） |
| `13` | `EXIT_PREFLIGHT` | preflight 检查失败（`restore check` 未通过、目录非空、目标 MySQL 运行中等） |
| `14` | `EXIT_BACKUP_FAIL` | `xtrabackup --backup` 失败 |
| `15` | `EXIT_RESTORE_FAIL` | 恢复执行失败、`manifest` 缺失/不合法或 `full-prepared` 校验失败 |

---

## 9. 已知约束与注意事项

- **脚本权限与 `--background`**：仓库内 `mysql-xbk-replica.sh` 权限为 `0644`，`run_background` 通过 `nohup bash "$0" "${bg_args[@]}"`（或 `setsid`）重执行自身；建议配合 `chmod +x mysql-xbk-replica.sh` 并以 `./mysql-xbk-replica.sh` 或绝对路径调用。
- **无空间检查**：不做磁盘剩余空间预检或跨文件系统 `move-back` 告警。跨文件系统执行 `moveback` 时，PXB 会退化为 copy+unlink（不节省空间且需要双份临时空间）。
- **无敏感信息隐藏**：`--password="$MYSQL_PASS"` 直接作为命令行参数传递，`ps` 可见，且不修改 MySQL 原配置文件。
- **ShellCheck 状态**：静态检查无 error/warning（`SC2269` 等已消除；`SC2313` 已通过 `< <(...)`/here-string 避免，`SC2188` 已改为 `: > file`）。

---

## 10. 实测验证基线

以下组合均在真实 Docker MySQL + PXB 环境下完成端到端全链路验证（备份 → `restore check` → 解流解压+prepare → `copyback`/`moveback` → 拉起从库 → `CHECKSUM TABLE`、多 UUID `gtid_purged`、新 `server_uuid` 校验一致）：

| 类别 | 实测组合 | 压缩算法 | 结论 |
|---|---|---|---|
| MySQL 5.7 | `5.7.44` + `PXB 2.4.29` | `quicklz` | 两步解压通过（缺 `qpress` 时 `check` 拦截返回 `13`） |
| MySQL 8.0（旧 redo） | `8.0.26` + `PXB 8.0.26-18`、`8.0.29` + `PXB 8.0.29-22` | `quicklz` | 一步解流解压通过（移除 `qpress` 仍成功） |
| MySQL 8.0（新 redo / QuickLZ） | `8.0.33` + `PXB 8.0.33-28` | `quicklz` | 分步 `extract` → `prepare` → `copyback` 通过 |
| MySQL 8.0（ZSTD） | `8.0.34` + `PXB 8.0.34-29`、`8.0.35` + `PXB 8.0.35-36` | `zstd` | 前台与 `--background` 恢复均通过 |
| MySQL 8.0.43 & 最新 8.0 | `8.0.43` + `PXB 8.0.35-36`、`8.0.46` + `PXB 8.0.35-36` | `zstd` | 全链路通过（`8.0.35-36` 为 PXB 8.0 最终版） |
| 跨版本负向与兼容 | `8.0.29-22` 恢复 `8.0.35` ZSTD 备份；`8.0.33-28` 备份 `8.0.35`；`8.0.34-29` 备份 `8.0.46` | — | 分别返回退出码 `13`（拦截）、`14`（`STATUS=failed`）、`0`（`8.0.34+` 支持更高 `8.0.x`） |

- 另已通过 51 项单元与边界回归断言（覆盖退出码、`flock` 6 命令互斥、后台 `.pid`/`.exit`、单 PXB 版本、失败清理、`manifest` 防注入与环境变量隔离、`my.cnf` 复杂格式解析等）。

---

## 11. 设计依据与参考

- **PXB 源码（8.0.35-36 / 2.4.29，`storage/innobase/xtrabackup/src/`）**：`xbstream.cc` / `ds_decompress.cc`（一步解压与 2.4 差异）、`backup_copy.cc`（跨 FS `move-back` 回退、跳过 `xtrabackup_binlog_info`）、`backup_mysql.cc`（GTID 写入）、`xtrabackup.cc`（`--defaults-file` 首参、`--extra-lsndir`、`--prepare` 状态校验）。
- **MySQL 源码（5.7.44）**：`rpl_gtid_set.cc` / `rpl_master.cc`（多 UUID `,\n` 分隔格式）、`my_default.cc`（配置文件注释规则）。
- **官方文档**：[Percona XtraBackup 8.0 Supported Versions](https://docs.percona.com/percona-xtrabackup/8.0/supported-versions.html)（确认 `8.0.35-36` 为 8.0 最终版并支持 `8.0.34+`）。