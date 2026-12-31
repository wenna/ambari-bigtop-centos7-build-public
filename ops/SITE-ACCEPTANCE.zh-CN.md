# Ambari 新建环境核对表

逐项核对，凭据只记录密钥系统中的引用。按[安装手册](QUICKSTART.zh-CN.md)在控制机填写两份文件并运行安装脚本。

| 责任人 / 项目 | 现场值或参数 | 提交安装前怎样确认 |
|---|---|---|
| 系统管理员 / 操作系统 | 每台 CentOS Linux 7.9.2009、x86_64；systemd 为 PID 1 | 逐台运行 `cat /etc/centos-release`、`uname -m`、`ps -p 1 -o comm=`、`systemctl show -p Version`。普通 sleep 容器不满足生产操作系统预检。镜像须提供 sshd、sudo、yum、系统 Python 和 util-linux。控制机提供 Bash、Python 3.6+、SSH。 |
| 架构和存储 / 数量与故障域 | 服务器数、实际机架、每个角色的机型、内存/vCPU、磁盘和冗余目标 | 每台一行 nodes.csv；清单只写 FQDN 和 IP，另对照资产表确认机架。3 个仲裁成员分别放在 3 个独立故障域；两台 NN、两台 RM 各自跨域。记录整机失效后剩余 YARN 资源和磁盘空间。现场需核实 Hadoop 拓扑映射（`hdfs dfsadmin -printTopology`）。 |
| 系统管理员 / 文件系统 | 数据盘挂载点及可用容量，HDFS、YARN 本地和日志路径 | `lsblk -f`、`findmnt --verify`、`df -hPT`、`df -i`，核对挂载持久化。脚本仅预检根分区 4096 MiB，逐盘核对实际容量，在 Ambari 填写数据目录。共节点主机须给 OS、Ambari、各 JVM 和页缓存留足内存，再确定 NM 内存和 vCore。 |
| 网络 / 名称与路由 | 管理和业务子网、网关、DNS、短名/FQDN、证书 SAN、SSH_PORT、已验证的 host keys | 控制机及节点对所有对端执行 `getent ahosts 实际FQDN`；每节点的 `hostname -f` 要与清单完全一致。多网卡选定实际互联地址。登记 DNS 和时间源，DNS 常用 UDP/TCP 53、NTP 用 UDP 123。|
| 网络 / 管理与数据流量 | 浏览器→Server 的管理地址；Agent→Server；各节点→两个 yum 根地址；Server/Hive→数据库；NN 间 fencing | 运维入口默认 TCP 8080（启用 TLS 后使用站点实际端口）；Agent 常用 TCP 8440、8441；数据库默认 TCP 5432。对照下方端口表，按真实配置、双向路由、防火墙及 SELinux 策略验收。所有节点执行 `curl -fsS 仓库根地址/repodata/repomd.xml -o /dev/null`，两个仓库各测一次。 |
| 系统管理员 / SSH 与时钟 | management.env 中的管理员、密钥及 UPSTREAM_NTP | 先确认初始普通管理员和公钥信任，再由管理脚本建立信任并安装。事先由现场维护时间时，运行 `chronyc -n sources` 和 `chronyc tracking`；须有选中的授时时钟源。管理脚本会配置 chrony、主机名及 hosts。 |
| DBA / 数据库 | 控制机的 PG_HOST、集群网段、私有口令目录及备份目标 | 管理脚本创建 Ambari 与 Hive 库，在扩展包中还创建 Ranger 库。核对脚本的 TLS 登录结果，在向导中测试业务库连接。生产如采用数据库主备，须另行验证写端点切换、证书域名及恢复。 |
| 运维 / 交付版本 | 发布标签、套件摘要、KIT_ROOT、应用/依赖仓库 URL | 分卷及包内校验均成功；所有节点的交付目录一致并受保护。对照 WEB-INSTALL 在 redhat7 行填应用仓库；各主机另启用系统依赖仓库。 |
| 运维 / 身份和上线入口 | 初始管理员、安装账号、管理网 URL、服务身份、API netrc | 脚本回报全部 Agent HEALTHY 后，用浏览器打开 `http://实际Ambari主机:8080` 或已配置的 HTTPS 管理入口。全新默认初始化下为 Ambari 应用账号 `admin`、初始口令 `admin`；首次在隔离管理网登录后立即轮换并更新 netrc。它与 Linux 安装账号分别维护。 |

### 常用端口核对

按页面实际监听地址和端口确认网络策略。除标注 UDP 外，表内为 TCP。

| 来源 → 目标 | 端口与用途 |
|---|---|
| 控制机 → 各节点，NN 之间 | SSH 22 或现场端口，HA 另核对 fencing |
| 各节点 → 控制机 | yum 443、PostgreSQL 5432、NTP UDP 123、KDC TCP/UDP 88、Kadmin 749 |
| 服务 → ZooKeeper，仲裁成员之间 | 2181，2888/3888 |
| NameNode → JournalNode，客户端和节点 → HDFS | JournalNode RPC 8485 和共享日志读取 8480（HTTP 实测，启用 TLS 后核对 HTTPS 端口）。NN RPC 8020，DataNode 按 dfs.datanode.address、dfs.datanode.http.address、dfs.datanode.ipc.address 核对，WebHDFS 按 dfs.namenode.http-address 核对。 |
| 客户端及节点 → RM、NM、作业历史 | 8030–8033、8088/8090、8042、13562、10020/19888，另核对任务间通信 |
| SQL 客户端 → HiveServer2 → Metastore，Spark History | 10000、9083、18080 |
| 管理终端 → Ranger，审计客户端 → Infra Solr | 测试环境使用 6080、8886 |
| HBase 客户端和服务端 | 核对向导中 Master 及 RegionServer 的 RPC、Web 端口 |

**SELinux 现场决策应在安装前完成。** 在管理节点记录 `getenforce` 的实际输出。Ambari 3.0 的上游 setup 检查到 Enforcing 时会尝试将运行模式临时切到 Permissive。要求全程 Enforcing 的站点应先在相同策略镜像中完成适配验证，再执行管理面安装。已按现场策略完成安装时，复核运行模式、持久配置和 AVC，再签收。[Apache Ambari 3.0 安装实现](https://github.com/apache/ambari/blob/release-3.0.0/ambari-server/src/main/python/ambari_server/serverSetup.py)

## Ambari 管理面首次启动

三台 CentOS 7.9 x86_64 虚机均以 systemd 作为 PID 1。测试从已校验的发布分卷开始，通过 siteadmin 初始化自定义账号 fielddeploy，管理脚本依次执行 `plan`、`apply` 和 `ambari`。三台主机在指定 chrony 源完成同步，Server 连接使用 TLS 的 PostgreSQL，最终输出 `All 3 inventory hosts HEALTHY`。[虚机安装原始日志](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/46268438359)

如果 Server 提示等待 8080 超过 90 秒，先保留管理库和安装状态。记录当时的监听端口、服务器内存、磁盘可用量、数据库连接情况以及 `/var/log/ambari-server/ambari-server.out`、`ambari-server.log` 和 `ambari-server-check-database.log` 的首个错误。虚机还应检查随机数设备及 `/proc/sys/kernel/random/entropy_avail`。本次虚机演练增加 virtio-rng 后通过；其他现场超时仍需结合各自的 JVM 和数据库日志判断。修复后在首次 Web 建群前复用原配置重跑管理面安装。进入 Web 建群阶段后在 Ambari 后台操作中定位和重试失败任务。

## 安装结束后启用和验收 HA

适用范围为本候选版新装集群，已执行[安装手册](QUICKSTART.zh-CN.md)第一部分第 5、6 步，完成 11 项服务的 Kerberos 联合检查。已有集群请勿补跑新装脚本。

**维护窗口开始前**，排空作业和写入，备份配置、NameNode 元数据和三个库，记录回退负责人。确认 3 个 ZooKeeper 正常，NN、RM 各自跨故障域，3 个 JournalNode 分散部署。两次向导都会停服务。页面要求重新验证时使用 KDC 管理员，截图中的测试域名按现场替换。

### 先启用 YARN HA

1. 打开 [YARN → Summary → Actions](web-ha-yarn-actions.png)，选 **Enable ResourceManager HA**，在 [Get Started](web-ha-yarn-ha-1.png) 点 Next。
2. 在 [Select Host](web-ha-yarn-ha-2.png) 选第二台 RM。[Review](web-ha-yarn-ha-3.png) 核对两个地址、ZooKeeper 和 ZKRMStateStore。实测 rm1 在 bd002，rm2 在 bd001，编号不代表当前主备。
3. 等 [Configure Components](web-ha-yarn-ha-4.png) 五项完成，点 Complete。保存配置并更新外部客户端。带票执行 `yarn rmadmin -getServiceState rm1`、`yarn rmadmin -getServiceState rm2`，应为一主一备。

### 再启用 HDFS HA

先停止 HBase，确认已停止。以下截图只用于对照页面，忽略页面中的切换用户示例。普通管理员在控制机原终端运行脚本，由脚本提权后以 hdfs 身份获取临时票据。每次只执行当前步骤，出错立即停止，保留请求号和日志。禁止强制覆盖或格式化原 NameNode。

1. 进入 [HDFS → Summary → Actions](web-ha-hdfs-actions.png)，选 **Enable NameNode HA**。[第 1 步](web-ha-hdfs-ha-1.png) 输入逻辑命名空间，示例为 `prodns`。[第 2 步](web-ha-hdfs-ha-2.png) 选备用 NN 和 3 个 JournalNode。[第 3 步](web-ha-hdfs-ha-3.png) 确认 nn1 为原 NN、nn2 为新增 NN，检查 `hdfs://prodns`、RPC 地址、共享日志目录和持久化挂载。
2. 停在[第 4 步](web-ha-hdfs-ha-4.png)。下面示例中两台 NN 也承担 JournalNode。按页面替换主机和命名空间。若 JournalNode 单独部署，最后一行改传那三台的完整主机名。

```bash
guide="$HOME/ambari-guide/ops"
nn1=bd001.prod.example.internal
nn2=bd003.prod.example.internal
jn3=bd002.prod.example.internal
ns=prodns
bash "$guide/prepare-journal-ha.sh" "$s" "$nn1" "$nn2" "$jn3"
```

该兼容脚本用于 Hadoop 3.3.6 的 [HDFS-17276](https://issues.apache.org/jira/browse/HDFS-17276)，参考[上游提案](https://github.com/apache/hadoop/pull/8763)。它在三个目标节点用已安装的 JDK 8 离线编译一个类，备份原 JAR 到 `/var/lib/bigtop-deploy/hdfs-17276/original.jar`，更新 HDFS JAR 的身份读取逻辑。RPM 文件未重建，节点的已安装文件会与 RPM 校验值不同。升级前需重新评估补丁。仅在首次部署 JournalNode 前使用，三台都显示 `HDFS-17276 ready` 才继续。

3. 在第 4 步运行下方命令，输入提示中的原 NN 主机名。检查点完成后点 Next，等[第 5 步](web-ha-hdfs-ha-5.png)六项全绿。

```bash
bash "$guide/hdfs-ha-step.sh" "$s" 4 "$nn1" "$nn2" "$ns"
```

4. 在[第 6 步](web-ha-hdfs-ha-6.png)初始化共享日志，确认页面识别到初始化完成才点 Next。

```bash
bash "$guide/hdfs-ha-step.sh" "$s" 6 "$nn1" "$nn2" "$ns"
```

5. 等[第 7 步](web-ha-hdfs-ha-7.png)原 NameNode 启动成功。进入[第 8 步](web-ha-hdfs-ha-8.png)，先在原 NN 初始化 ZooKeeper 的 HA 信息，再在新增 NN 引导备用节点。以下命令逐行运行，每次核对目标主机和成功提示。

```bash
bash "$guide/hdfs-ha-step.sh" "$s" 8a "$nn1" "$nn2" "$ns"
bash "$guide/hdfs-ha-step.sh" "$s" 8b "$nn1" "$nn2" "$ns"
```

6. 两条都成功后才点 Next，并在[弹窗](web-ha-hdfs-ha-8-confirm.png)点 OK 确认。等[第 9 步](web-ha-hdfs-ha-9.png)八项全绿，点 DONE。刷新后核对 `hdfs dfsadmin -safemode get` 显示已退出安全模式。检查两台 ZKFC、三台 JournalNode 和 HBase 已启动。同步外部客户端配置，带票分别运行 `hdfs haadmin -getServiceState nn1`、`hdfs haadmin -getServiceState nn2`，应为一主一备。

**出错时不要重跑已完成的初始化。** 第 4 步失败可能仍在安全模式，先检查 `hdfs dfsadmin -safemode get` 和日志。8a 已完成而 8b 失败时，保留 ZooKeeper 状态，核查备用节点目录和请求日志。辅助脚本不读取向导进度，已通过 18 项模拟检查。三机实测由验收程序按同一顺序直接执行相同的 HDFS 命令。

### 切换记录

[三机实测 51501038853](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/51501038853) 在启用 Kerberos 后通过 Ambari API 停止活动 rm2，8.18 秒时观察到 rm1 接管，79.8 秒时 `yarn node -list -all` 中 3 台 NodeManager 全部 RUNNING。重启后 rm2 回归 standby。计时从发出停止请求开始，包含轮询延迟。该轮随后在 HDFS 第 7 步读取共享日志收到 403。

[HDFS 专项复验 52554920161](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/52554920161) 使用同一候选包和上述兼容脚本。三台 JournalNode 均拒绝无票访问（401），带 NN 票据读取成功（200），内容与共享日志样本一致。通过 Ambari API 停止 bd001 上的 nn1，12.59 秒时观察到 bd003 的 nn2 接管。原 NN 停止期间从备份恢复 64 KiB 文件到另一条 HDFS 路径并逐字节比对，原 NN 重启为 standby，原文件校验仍一致。随后 HDFS、YARN、MapReduce2、Hive、Spark、HBase 的 Ambari 服务检查通过。

**生产注意**　以上两轮只验证受控进程停止。页面生成的 `dfs.ha.fencing.methods=shell(/bin/true)` 不会隔离旧主。现场必须补齐有效的隔离机制并验证。下方分区试验依赖独立测试控制程序，安装脚本不会将该程序部署到生产。

### 网络分区和在途作业实测

[首轮联合演练 52744556217](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/52744556217)使用同一候选包、3 台 CentOS 7.9 虚拟机和 Kerberos。整轮因 Tez 结果核对和关机前身份检查失败，仅签收以下两项。

- **Spark on YARN**　先等执行器启动，再停止活动 rm1。8.03 秒观察到 rm2 接管，77.73 秒时 3 台 NodeManager 全部运行。切换前后 `application_1798635858985_0003` 均在运行，放行后 YARN 报 SUCCEEDED，聚合结果为 alpha=5、beta=7。原 rm1 回到备用。
- **HDFS 部分网络分区**　测试程序单独设置隔离方法，阻断 bd002 的 hdfs 用户访问 ZooKeeper，并阻断对端向原 NN 的 8020 端口发起降级请求。分别拦截 29、28 个包。ZKFC 请求隔离后，测试控制程序经独立可达的管理通道确认旧 NN 进程退出、端口关闭才应答。32.22 秒观察到 bd001 接管。隔离期间文件恢复比对一致，3 台 JournalNode 的写入代次都由 3 变为 4。恢复网络后旧主回归备用。

**Hive on Tez**　[复验 52769262980](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/52769262980)使用带票的 Hive CLI 提交查询。执行期间对 bd001 制造上述分区，确认旧 NN 已隔离，32.47 秒观察到 bd002 接管。恢复网络后，切换前的 `application_1798645027399_0002` 仍在运行。放行后 YARN 终态为 FINISHED / SUCCEEDED，直接读取 HDFS 上提交的结果，核对应用 ID 和两行聚合值 alpha=5、beta=7。原 NN 回归备用。

两个在途试验都让执行中的任务等待切换完成，再允许其继续计算。结果不能证明业务无停顿、容器从未重试或 HiveServer2 客户端会话不中断。

## 容灾签收

第 51501038853 轮还验证了切换前从本机备份恢复 64 KiB 随机文件到新 HDFS 路径，逐字节一致。PostgreSQL 15 在原实例以新库名分别恢复，核对业务表清单及指定记录。下表耗时包括建库、恢复和比对，不含备份时间。

| 库 | 表数 | 抽查内容 | 恢复核对 |
|---|---:|---|---:|
| Ambari | 113 | 集群 ID 和名称，1 行 | 4 秒 |
| Hive | 74 | 版本与库名，4 行 | 3 秒 |
| Ranger | 76 | 服务 ID 和名称，5 行 | 2 秒 |

### 实际应用数据库切换

[实测 52771673067](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/52771673067)在三机集群启用 Kerberos 后，为正在使用的 PostgreSQL 15 主库建立同步流复制。确认 1,000 行标记和日志进度已追平，禁用旧主自动重启并停库，再提升备用库。三台机器通过修改本地解析，将同一数据库域名指向新主。

从开始停主计时，1 秒完成提升和写入检查，3 秒完成三台机器的解析更新。Ambari API 第 3 次探测恢复，Ranger 查询 HDFS 服务成功。Hive 创建和删除临时数据库后均直接核对新主的元数据。两项服务检查通过，新主确认 Ambari、Hive、Ranger 三个账号的 TLS 连接，旧主仍停止。该操作由脚本按顺序触发，现场须验证自己的故障检测、切换入口和连接池重试策略。

### 三台虚机全部停止后恢复三库

[实测 52769262980](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/52769262980)将三个应用库的副本导入临时主备环境。每库增加一张测试表，复制 1,000 行，停主提升后再写 100 行。将备份转出虚机并校验，确认 3 台虚机全部停止后，在同一 GitHub 执行机上新建禁用外部网络的 PostgreSQL 15 实例。

新建实例、恢复和校验共 4 秒。Ambari、Hive、Ranger 分别恢复 114、75、77 张表（各含一张测试表），表清单、上表所列抽样和每库 1,100 条标记的分组计数与序号总和均一致，各库追加写入成功。计时不含备份和传输。这里只恢复数据库，未在异地重建整个集群。

草稿附件 `cluster-resilience-evidence.zip` 按运行编号收录三轮切换记录和最后一轮恢复日志。首轮的 Tez 失败记录保留，最终结果以复验为准。

### 现场仍需签收

- 维护窗口每次只停一个活动进程。确认对端接管、客户端读写、在途和新提交的 YARN 作业、Hive on Tez 查询、Spark on YARN 输出。恢复原节点并确认回归 standby 再继续。双主、仲裁异常或数据不符立即停止。
- 确认可实际隔离旧主的 fencing，`shell(/bin/true)` 无法隔离旧主。按故障域另测整机重启、机架或网络中断、数据库主备切换。核对数据盘挂载、时钟、Agent 心跳、自启动和服务状态。
- 填写备份位置、保留期、恢复点、目标和实测 RPO/RTO、恢复负责人。独立保存 HDFS 数据与权限、NN 元数据、三个库、KDC 数据和主密钥、配置、证书与审计数据。在原站不可用的隔离环境按同一业务恢复点还原，核对校验值、权限、表分区、业务查询与作业结果。单机恢复用时不能作为异地恢复承诺。
