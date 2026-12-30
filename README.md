# `mysql-xbk-replica.sh` 使用文档

`mysql-xbk-replica.sh` 是面向 **MySQL 5.7 / 8.0** 的 Percona XtraBackup 统一全量备份与全量恢复脚本（主要用于快速搭建从库），通过顶部固定配置与精简 `manifest` 元数据简化备份/恢复流程。

> 架构设计、源码依据与边界说明请参阅 [design.md](design.md)。

---

## 1. 支持版本与环境依赖

### 1.1 版本对应关系

| MySQL 版本 | Percona XtraBackup 版本 | 默认压缩算法 | 恢复时是否需要 `qpress` |
|---|---|---|---|
| `5.7.x` | `2.4.x` | `quicklz` (`.qp`) | **需要**（两步解压） |
| `8.0.26`～`8.0.33` | `8.0.x` | `quicklz` (`.qp`) | 不需要（`xbstream --decompress` 一步解压） |
| `8.0.34`～`8.0.46+` | `8.0.34+`（推荐最终版 **`8.0.35-36`**） | `zstd` (`.zst`) | 不需要（`xbstream --decompress` 一步解压） |

> Percona XtraBackup `8.0` 系列已 EOL，`8.0.35-36` 是最终发布版本，官方支持备份 `MySQL 8.0.34`、`8.0.35`、`8.0.36` 及后续任意 `8.0.x`。脚本不传递 `--no-server-version-check`，若 PXB 版本过低（如 `8.0.33` 备份 `8.0.35`），将直接由 PXB 报错并中断。

### 1.2 系统工具依赖

- `bash`（必须使用 `bash` 执行，不能用 `sh`）
- `flock`（操作互斥锁）
- `md5sum`（当 `CHECKSUM_TYPE=md5` 时）
- `du`、`stat`、`awk`、`grep`、`pgrep`
- `nohup` 或 `setsid`（仅 `--background` 需要）
- `mysql` 客户端（仅 `backup` 需要）
- `mysqladmin` 或 `nc`（可选，用于在 `restore` 时探测目标 socket 是否在监听）
- `qpress`（仅恢复 PXB `2.4.x` 的 `quicklz` 备份时需要）

### 1.3 MySQL 备份账号最小权限

**MySQL 8.0**：
```sql
CREATE USER 'backup'@'localhost' IDENTIFIED BY 'StrongPassword!';
GRANT BACKUP_ADMIN, PROCESS, RELOAD, LOCK TABLES, REPLICATION CLIENT, SELECT ON *.* TO 'backup'@'localhost';
FLUSH PRIVILEGES;
```

**MySQL 5.7**：
```sql
CREATE USER 'backup'@'localhost' IDENTIFIED BY 'StrongPassword!';
GRANT PROCESS, RELOAD, LOCK TABLES, REPLICATION CLIENT, SELECT ON *.* TO 'backup'@'localhost';
FLUSH PRIVILEGES;
```

---

## 2. 部署与顶部配置

### 2.1 赋予执行权限（重要）

仓库默认文件权限为 `0644`。**使用 `--background` 前必须先赋予执行权限**，并通过 `./mysql-xbk-replica.sh` 或绝对路径调用：

```bash
chmod +x /path/to/mysql-xbk-replica.sh
```

### 2.2 修改脚本顶部变量

所有路径与参数都在 [mysql-xbk-replica.sh](mysql-xbk-replica.sh) 顶部修改，**命令行不接收路径参数**。

| 分组 | 变量名 | 说明 |
|---|---|---|
| **1.1 backup 使用**（源库连接与备份输出） | `MYSQL_CLIENT` | `mysql` 客户端绝对路径 |
| | `MYSQL_CONFIG` | 源库 `my.cnf` 路径（只读，会复制副本到备份目录） |
| | `MYSQL_SOCKET` | 本地 socket 路径；非空且文件存在时优先走 socket |
| | `MYSQL_HOST` / `MYSQL_PORT` | socket 不可用时的 TCP 连接地址 |
| | `MYSQL_USER` / `MYSQL_PASS` | 备份账号与密码 |
| | `BACKUP_ROOT` | 备份输出根目录，每次备份在其下创建 `YYYYMMDD_HHMMSS/` |
| **1.2 restore 使用**（恢复路径） | `RESTORE_SOURCE_DIR` | 待恢复的单次备份目录（含 `manifest` 与 `stream.xbstream`） |
| | `RESTORE_WORK_DIR` | 恢复工作目录（解压与 prepare 在 `$RESTORE_WORK_DIR/data`） |
| | `TARGET_CONFIG` | 目标从库 `my.cnf` 路径（只读，从中解析 `datadir` 与 `socket`） |
| **1.3 其他**（工具、性能与校验） | `LOG_ROOT` | 前后台日志、`.pid`、`.exit` 与 `.xbk.lock` 所在目录（必须可写） |
| | `PXB24_XTRABACKUP` / `PXB24_XBSTREAM` | PXB 2.4 工具路径（不使用 5.7 时可留空或注释） |
| | `PXB80_XTRABACKUP` / `PXB80_XBSTREAM` | PXB 8.0 工具路径（不使用 8.0 时可留空或注释） |
| | `PARALLEL` | `backup` 流式并行度与 `restore` 解流/解压线程数（默认 `4`） |
| | `COMPRESS` | `on` 或 `off`（默认 `on`）：备份是否启用压缩；`off` 时仅流式打包不压缩（恢复端按 `manifest.COMPRESSION=none` 自动纯解流，无需 `qpress`/ZSTD，适合高速 NFS 或 5.7 降写盘开销场景） |
| | `COMPRESS_THREADS` | `backup` 压缩线程数（默认 `4`，仅 `COMPRESS=on` 时生效） |
| | `USE_MEMORY` | `restore prepare` 内存大小（默认 `1024MB`） |
| | `CHECKSUM_TYPE` | `md5` 或 `none`（默认 `md5`） |
| | `CHECKSUM_MAX_GB` | 超过该大小（GB）自动跳过 MD5 计算与校验（默认 `50`） |

---

## 3. 命令速查

```bash
./mysql-xbk-replica.sh --help                                             # 查看完整帮助与退出码
./mysql-xbk-replica.sh backup [--background | --dry-run]                  # 全量备份
./mysql-xbk-replica.sh restore check [--background | --dry-run]           # 可选预检（推荐恢复前执行）
./mysql-xbk-replica.sh restore recover [--background | --dry-run]         # 恢复第 1 步（推荐）：解流+解压+prepare
./mysql-xbk-replica.sh restore copyback [--background | --dry-run]        # 恢复第 2 步：复制到 datadir（保留 work）
./mysql-xbk-replica.sh restore moveback [--background | --dry-run]        # 恢复第 2 步：移动到 datadir（省空间）

# 分步恢复（仅在 recover 中途失败需要单独重试时使用）
./mysql-xbk-replica.sh restore extract [--background | --dry-run]         # 仅解流+解压到 work/data
./mysql-xbk-replica.sh restore prepare [--background | --dry-run]         # 仅对 work/data 执行 --prepare
```

> `--dry-run` 为演练模式：仅执行只读预检并打印即将执行的底层命令（密码自动脱敏），**不创建/修改任何文件或目录、不加锁、不写持久化日志文件**（仅输出到终端），且与 `--background` 互斥；`restore check --dry-run` 会跳过耗时的 MD5 内容计算。

---

## 4. 典型操作流程（备份并搭建从库）

### 第 1 步：在源库执行全量备份

```bash
# 前台执行（输出同时打印到终端并写入 $LOG_ROOT/backup_<ts>.log）
./mysql-xbk-replica.sh backup

# 或后台执行（推荐大库使用）
./mysql-xbk-replica.sh backup --background
```

后台执行后会输出日志与 PID 文件路径，可通过以下命令跟踪进度与最终结果：

```bash
tail -f <LOG_ROOT>/backup_<ts>.log
cat <LOG_ROOT>/backup_<ts>.pid     # 仅运行中存在，任务结束后自动删除
cat <LOG_ROOT>/backup_<ts>.exit    # 运行中为 STATUS=running；结束后为 STATUS=success|failed 与 EXIT_CODE=<退出码>
```

备份完成后，在 `$BACKUP_ROOT/<ts>/` 下会生成：
`stream.xbstream`、`manifest`、`xtrabackup.log`、`my.cnf`、`xtrabackup_checkpoints`、`xtrabackup_info`、以及（启用 MD5 且未超阈值时的）`md5sum.base`。确认 `manifest` 中 `STATUS="success"`。

### 第 2 步：传输备份到目标机

```bash
rsync -avP /backup/mysql3306/20261209_111336/ target-host:/data/backup/20261209_111336/
```

### 第 3 步：在目标机配置并预检

1. 确认目标机 `TARGET_CONFIG` 中的 `datadir` **已存在且为空**，且目标 MySQL **已停止**。
2. 修改目标机 `mysql-xbk-replica.sh` 顶部的 `RESTORE_SOURCE_DIR`、`RESTORE_WORK_DIR`、`TARGET_CONFIG`、`LOG_ROOT` 及对应的 `PXB*` 路径。
3. 执行预检：

```bash
./mysql-xbk-replica.sh restore check
```

预检会一次性检查：`manifest` 合法性与 `STATUS=success`、`stream.xbstream` 存在、对应 PXB 可执行、压缩算法与 `qpress`/ZSTD 依赖、目标 `datadir` 存在且为空、目标 MySQL 未运行、`$RESTORE_WORK_DIR` 父目录可写、备份与恢复目录大小、恢复目录与目标 `datadir` 所在文件系统磁盘空间（目录尚不存在时自动按最近父目录统计）以及 MD5 校验（`--dry-run` 时跳过 MD5 内容计算）。

### 第 4 步：两步恢复

```bash
# 第 1 步：解流 + 解压 + prepare（大库建议加 --background）
./mysql-xbk-replica.sh restore recover

# 第 2 步（二选一）：
./mysql-xbk-replica.sh restore copyback    # 复制到目标 datadir，保留 work/data（便于出问题重试）
./mysql-xbk-replica.sh restore moveback    # 移动到目标 datadir，同文件系统下节省一份空间
```

> 前台日志会依次打印「解流 → 解压 → prepare」三个阶段及对应日志路径：`extract.log`（解流）、`decompress.log`（仅 PXB 2.4 两步解压时产生）、`prepare.log`（prepare）。8.0 一步解流解压与 `COMPRESSION=none` 时没有独立解压步骤，`decompress.log` 为空。

> 若 `restore recover` 在 `prepare` 阶段失败（例如内存不足），调整 `USE_MEMORY` 后可直接运行 `./mysql-xbk-replica.sh restore prepare` 重试，无需重新解流解压。若需要重新解流解压，需先清空 `$RESTORE_WORK_DIR/data` 再运行 `extract` 或 `recover`。

### 第 5 步：手工收尾与启动从库

`copyback` / `moveback` **不会自动启动 MySQL**，执行完成后会打印后续提示，按顺序人工执行：

1. 修复数据目录（以及独立 `log_bin` 目录，如配置在 `datadir` 之外）属主：
   ```bash
   chown -R mysql:mysql <TARGET_DATADIR>
   # 若 TARGET_CONFIG 中 log_bin 位于 datadir 之外的独立目录，一并执行：
   chown -R mysql:mysql <EXT_LOG_BIN_DIR>
   ```
2. 确认目标机 `TARGET_CONFIG` 中的 `server_id` 在整个主从拓扑内唯一（脚本会对比源端 `my.cnf` 与 `TARGET_CONFIG` 中的 `server-id`/`server_id` 并给出提示）。
3. 若存在 `auto.cnf`，删除它以避免 `server_uuid` 与源库冲突：
   ```bash
   rm -f <TARGET_DATADIR>/auto.cnf
   ```
4. 若存在 `mysqld-auto.cnf`（MySQL 8.0），先查看是否包含源库绝对路径，按需调整，勿盲目删除：
   ```bash
   cat <TARGET_DATADIR>/mysqld-auto.cnf
   ```
5. **若备份源自从库（一主两从场景）**：启动前先在 `TARGET_CONFIG` 设置 `skip_replica_start=ON`（`5.7`/`8.0.25-` 为 `skip_slave_start=ON`），启动后先执行 `RESET REPLICA ALL;`（`5.7`/`8.0.21-` 为 `RESET SLAVE ALL;`），避免自动连接旧复制通道。
6. 启动目标 MySQL 实例（注意：若 `log_bin` 位于独立目录，**必须在 `copyback`/`moveback` 前**确保该目录存在且为空；`copyback`/`moveback` 后里面已包含备份携带的最后 binlog 与 index，启动前**不要**清空）。
7. **GTID 处理（按版本区分）**：
   - **MySQL 8.0**：**无需执行 `RESET MASTER; SET GLOBAL gtid_purged=...`**。8.0 启动后会自动结合 `mysql.gtid_executed` 与备份携带的最后 binlog 恢复 GTID；若与 `xtrabackup_binlog_info` 不一致，**以实例自身的 `@@GLOBAL.gtid_executed` 为准，切勿覆盖**（受 MySQL Bug `#102175` 影响，`8.0.41-` 高并发下 `xtrabackup_binlog_info` 的 GTID 可能落后于实际数据）。
   - **MySQL 5.7**：使用脚本输出的 SQL 设置 `gtid_purged`（脚本已自动拼接多 UUID 跨行集合）：
     ```sql
     RESET MASTER;
     SET GLOBAL gtid_purged='<脚本提示输出的完整 GTID>';
     ```
8. 配置主从复制（`CHANGE REPLICATION SOURCE TO ... SOURCE_AUTO_POSITION=1` / `CHANGE MASTER TO ... MASTER_AUTO_POSITION=1` 并启动复制）。

---

## 5. 退出码说明

| 退出码 | 含义 | 常见原因 |
|---:|---|---|
| `0` | 成功 | 后台模式下父进程返回 `0` 仅代表启动成功，需查 `.exit` |
| `10` | 参数/用法错误 | 命令拼写错误、`restore` 缺子命令、非 `bash` 调用 |
| `11` | 配置或工具错误 | `MYSQL_CLIENT`/PXB 不可执行、`--version` 无法解析、不支持的 MySQL 主版本 |
| `12` | 锁冲突 | 另一个 `mysql-xbk-replica.sh` 进程持有 `$LOG_ROOT/.xbk.lock` |
| `13` | 预检失败 | `restore check` 未通过、`datadir` 非空或目标 MySQL 运行中、`work/data` 非空 |
| `14` | 备份失败 | `xtrabackup --backup` 异常退出（查看备份目录内 `xtrabackup.log`） |
| `15` | 恢复/校验失败 | `manifest` 不合法、`STATUS != success`、解流/解压/`prepare`/`copyback` 失败 |

---

## 6. 常见问题与注意事项

- **一主一从备份“从库 1”再搭“从库 2”（一主两从）**：
  - `GTID=ON` + `binlog_format=ROW` + 从库开启 `log_bin` 与 `read_only` 时，当前脚本直接适用，无需 `--slave-info` 或 `--safe-slave-backup`。
  - 脚本在 `backup` 阶段会只读探测源库角色（写入可选 `manifest` 字段 `SOURCE_IS_REPLICA`）与关键参数；若遇非 GTID、关闭 `log_bin`、`STATEMENT`/`MIXED` 或未开只读，会自动打印 `[WARN]` 提醒（不阻断备份）。
- **目标 `datadir` 与源库路径不同时**：不要用备份目录里的 `my.cnf` 覆盖目标机配置。请检查目标机 `TARGET_CONFIG` 中的 `innodb_data_file_path`、`innodb_log_group_home_dir`、`innodb_undo_directory`、`innodb_temp_data_file_path`、`log_bin`/`relay_log`/`tmpdir`、`general_log_file`/`slow_query_log_file` 是否为目标机路径；`innodb_page_size` 与 `lower_case_table_names` 必须与源库一致。
- **不做空间检查与自动清理**：脚本只打印备份大小与恢复目录大小，不拦截磁盘不足，也不会自动删除历史备份或 `$RESTORE_WORK_DIR`。请在备份和恢复前自行确认磁盘余量；跨文件系统使用 `moveback` 时 PXB 会退化为 copy+unlink，无法省空间。
- **备份失败后的产物**：残缺的 `stream.xbstream` 会被重命名为 `stream.xbstream.failed`，`tmp/` 会被删除，`manifest` 标记为 `STATUS="failed"`，`xtrabackup.log` 会保留供排查；该目录会被 `restore` 拒绝使用，不会覆盖历史备份。
- **恢复失败重试**：`extract` / `prepare` 失败需按日志提示先清空 `work/data`；`copyback` 失败时 `work/data` 仍完整，清空目标 `datadir` 后可直接重试 `restore copyback`；`moveback` 失败时两者均可能残缺，须同时清空并从 `restore recover` 重来（源备份始终完好）。
- **单机只用 5.7 或只用 8.0**：把不使用的 `PXB24_*` 或 `PXB80_*` 留空或注释即可，preflight 只校验本次选中的工具。
- **后台模式报 `Permission denied`**：检查是否已对脚本执行 `chmod +x`，并且是否使用 `./mysql-xbk-replica.sh` 或绝对路径调用（不要用 `bash mysql-xbk-replica.sh ... --background`）。
- **锁冲突（退出码 `12`）**：同一 `LOG_ROOT` 下所有写操作（`backup`、`recover`、`extract`、`prepare`、`copyback`、`moveback`）互斥；确认无其他任务运行后重试，无需手动删除 `.xbk.lock`。
