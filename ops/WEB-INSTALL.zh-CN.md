# 在 Ambari 页面安装 Hadoop 组件

本页按[三台 CentOS 7.9 共节点虚拟机的 Chromium 安装记录](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/46915218804)编写。点击截图可放大。开始前先按[管理面手册](QUICKSTART.zh-CN.md)装好 Ambari，确认清单内的 Agent 全部 HEALTHY。本次页面安装覆盖 HDFS、YARN、MapReduce2、ZooKeeper、Tez、Hive、Spark。

| 按页面顺序 | 运维操作与成功标志 |
|---|---|
| Get Started | 登录后点 **Launch Install Wizard**，填写集群名；测试用了 `prod`。点 **Next**。 |
| Select Version | 选择 **BIGTOP-3.3.0 → Use Local Repository**。仅保留 **redhat7**，Base URL 粘贴安装脚本最后打印的应用仓库地址。保留仓库校验。[实测截图](web-field-02-bigtop-redhat7-repository.png) |
| Install Options / Confirm Hosts | 每行输入一台已注册节点的完整主机名，选 **Perform manual registration**，SSH 私钥留空。确认提示后等待每台注册成功，再点 **Next**。[注册选项](web-field-03-manual-registration.png) · [主机结果](web-field-04-confirm-hosts.png) |
| Choose Services | 勾选 HDFS、YARN + MapReduce2、ZooKeeper、Tez、Hive、Spark。出现 **Limited Functionality Warning** 时，本次接受省略 Ambari Metrics 的影响，点 **Proceed Anyway**。[服务选择](web-field-04-services.png) |
| Assign Masters | 用各行下拉框选主机。实测 bd001 放 NameNode，bd002 放 SNameNode、ResourceManager、两项 Timeline 和 YARN Registry DNS，bd003 放 History Server、Hive Metastore、HiveServer2、Spark History Server。ZooKeeper 用绿色 **+** 增至三个成员，各选不同主机。生产按实际故障域调整。[主组件分布](web-field-05-masters.png) |
| Assign Slaves and Clients | 实测在 DataNode、NodeManager、Client 列选 **all**，Router 列选 **none**。生产按节点用途勾选；此三机示例使用一个 nameservice。[逐主机勾选](web-field-06-workers-clients.png) |
| Customize Services → Credentials / Databases | 在 Hive 的凭据行填写数据库账号和两次口令。进入 Databases，Hive Database 选 **Existing PostgreSQL**。Database Name 填 `hive`，Database Username 填 `hive_catalog`，Database URL 粘贴管理脚本打印的 JDBC 地址，Driver Class 为 `org.postgresql.Driver`。口令取自控制机现场目录下 `private/hive.password`。点 **Test Connection**，等到 **Connection OK**。[连接成功截图](web-field-07-database-connected.png) |
| Directories / Accounts / All Configurations | 本次测试在 Directories 沿用向导值，在 Accounts 核对运行身份后进入 All Configurations。生产在页面核对 `dfs.datanode.data.dir`、`yarn.nodemanager.local-dirs`、YARN 内存和核数，并检查目录所在的挂载盘。示例路径只用于说明；本次测试没有逐一改写这些值。[账号页](web-field-07-service-accounts.png) |
| Review / Install, Start and Test | 核对服务与节点，提交安装。保留任务结果，等到安装并启动成功再点 **Next**。[Review 截图](web-field-08-review.png) |
| Summary | 本次页面显示 **All services started**、**All tests passed**。确认成功主机数与清单一致，点 **Complete**。[最终结果](web-field-10-summary.png) |

## Kerberos 页面实测进度

三节点测试中，左侧 **Cluster Admin → Kerberos** 显示 Kerberos 已禁用。点击 **Enable Kerberos** 后出现警告：启用或停用会删除 YARN 的本地目录和日志目录，并格式化 ResourceManager 状态。生产有运行中的作业时应先取消，安排维护窗口、排空作业并确认恢复方案。[实际警告截图](web-kerberos-yarn-warning.png) · [本次操作记录](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/46919451421)

在无业务作业的测试集群点 **Proceed Anyway** 后，Get Started 页选中了 **Existing MIT KDC**。即使 KDC 是本次现场新建的，到这一步它已经运行。页面要求确认三项条件：各节点能访问 KDC 和管理服务、已备好 KDC 管理凭据、Ambari 与所有节点的 Java 已具备所需加密支持。核实并勾选三项后才能点 **Next**。[页面截图](web-kerberos-existing-mit.png) · [本次操作记录](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/47008338926)

逐项确认后点 **Next** 进入 **Configure Kerberos**。本次 **KDC hosts** 和 **Kadmin host** 均填 `yum.prod.example.internal`，**Realm name** 填 `PROD.EXAMPLE.INTERNAL`，**Admin principal** 填 `ambari/admin@PROD.EXAMPLE.INTERNAL`，**Admin password** 输入两遍。现场主机和域取自 `management.env` 的 `REPO_HOST`、`KRB_REALM`，口令取自现场目录的 `private/kdc-admin.password`。[配置页实测截图](web-kerberos-filled.png)

展开 **Advanced kerberos-env**，在 **Kadmin Service Principal Name** 填 `kadmin/admin`。这是本套 MIT KDC 的管理服务主体，上面的 **Admin principal** 仍填现场管理员主体。复测时点 **Next**，通过 **Install and Test Kerberos Client**，在 **Configure Identities** 和 **Confirm Configuration** 核对主体与配置后逐页点 **Next**。[实填截图](web-kerberos-admin-service.png)

**Stop Services** 显示服务均已停止后点 **Next**。等 **Kerberize Cluster** 完成主体和 keytab 创建、分发及配置更新，再点 **Next**。在第 8 步 **Start and Test Services** 看到绿色提示 **Services have been successfully tested with kerberos environment.** 后，点击 **Complete**。如显示失败，先打开失败任务保留日志，排除原因后点 **Retry**。[停服结果](web-kerberos-stop-services.png) · [主体与 keytab 结果](web-kerberos-keytabs.png) · [第 8 步成功截图](web-kerberos-completed.png)

### 启用 Kerberos 后验收 11 项服务

在三台 CentOS 7.9 虚机上，候选包 `el7-ambari-native-rc-49321196366` 的 62 个组件实例均达到预期状态。Ambari 返回 `KERBEROS`，10 项业务服务检查与 Kerberos 自检通过。现场组件数量取决于角色分配。用独立测试账号验证 HDFS 无票据时拒绝访问，取得票据后 `hdfs dfs -ls /` 成功。

Phoenix 只有客户端。用普通管理员登录同时安装了 Phoenix Client 的 HBase Master（实测为 bd001），确认使用默认主体 `hbase/本机全名@本域` 和 `/etc/security/keytabs/hbase.service.keytab`，执行下列命令。

```bash
bash "$HOME/ambari-guide/ops/verify-phoenix.sh" hbase kerberos
```

脚本使用独立票据缓存。看到 `Phoenix client obtained a ticket`、`Phoenix committed and read field=7` 且退出码为 0 即通过。[联合验收日志](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/50481761107)中 Phoenix 读写成功，Ranger 未查到列出根目录的事件，导致该次工作流失败。

**Ranger 审计**　新装时先执行[控制机准备第 5 步](QUICKSTART.zh-CN.md)。缺少 NameNode 身份映射时，服务检查可能全部成功，但 [NameNode 向 Solr 写入审计会收到 HTTP 401](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/50739053482)。已建集群请勿套用新装脚本。

[修复后复验](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/50761558894)用带票账号在 HDFS 的 `/tmp` 写入唯一文件，回读并删除。按完整路径查询 Ranger 审计接口，匹配到同一用户、路径及 `open / read` 放行事件。现场可按下文 **Audit → Access** 的路径筛选方法核对。复验沿用首次 Phoenix SQL 结果，未重复运行 SQL。

## 同时安装 HBase、Phoenix、Ranger 和 Infra Solr

| 已到达的页面 | 测试时实际看到的配置 |
|---|---|
| Choose Services | 在七项基础服务上增加勾选 **HBase、Phoenix、Ranger、Infra Solr**。[选择截图](web-extended-services.png) |
| Assign Masters | 此次三机分配为 bd001 运行 HBase Master 和 Infra Solr Instance，bd002 运行 Ranger Admin 和 Ranger Usersync。[主组件截图](web-extended-masters.png) |
| Assign Slaves and Clients | bd003 勾选 RegionServer 和 Ranger Tagsync；三台都勾选 Client，页面的客户端列表包含 Infra Solr Client 和 Phoenix Client。[节点截图](web-extended-clients.png) |
| Customize Services → Credentials | 除 Hive 外还有六组 Ranger 口令，每组都要确认。前三行分别对应 Ranger 管理员、Ambari 访问 Ranger 的账号、Ranger 数据库账号。页面初始用户名为 `admin`、`amb_ranger_admin`、`rangeradmin`。本套脚本创建的数据库账号是 `ranger`，口令在控制机现场目录的 `private/ranger.password`。后三行分别是 Usersync、Tagsync 和 KMS Keyadmin 的口令；用户名栏显示 N/A。[凭据页截图](web-extended-credentials.png) |

在 **Credentials** 将 Ranger 数据库用户名改成 `ranger`，填好 Hive 和上述六组 Ranger 口令，再点 **Next**。在 **Databases → Hive** 选择 **Existing PostgreSQL**，填写 Hive 连接参数，点 **Test Connection** 后页面显示 **Connection OK**。[已填写的凭据页](web-extended-credentials-filled.png) · [Hive 连接结果](web-extended-hive-connection.png) · [本次操作记录](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/47048872993)

在同一页切换到 **Ranger** 标签（右边的数字是待校验项数）。数据库类型选 **POSTGRES**，关闭由 Ambari 创建数据库及用户的选项。数据库主机填 `management.env` 的 `PG_HOST`，库名和用户名均填 `ranger`，驱动填 `org.postgresql.Driver`。复制已通过测试的 Hive JDBC 地址，把端口后面的库名从 `/hive?` 改为 `/ranger?`，保留其余 TLS 参数。点 **Test Connection** 后实测显示 **Connection OK**。[Ranger 连接成功截图](web-extended-ranger-connection.png)

经过 **Directories / Accounts** 后，进入 **All Configurations**，按左侧服务切换到 **Advanced**。下列六个配置组各有一项同名必填字段 `xasecure.policymgr.clientssl.keystore.password`。展开对应组，按页面要求输入并确认该组客户端密钥库口令。本次隔离测试为每组生成独立口令；生产填对应密钥库的实际口令。[Ranger 两个配置组](web-extended-tagsync-ssl.png)

| 服务 | 展开的配置组 |
|---|---|
| HDFS | Advanced ranger-hdfs-policymgr-ssl |
| YARN | Advanced ranger-yarn-policymgr-ssl |
| Hive | Advanced ranger-hive-policymgr-ssl |
| HBase | Advanced ranger-hbase-policymgr-ssl |
| Ranger | Advanced atlas-tagsync-ssl |
| Ranger | Advanced ranger-tagsync-policymgr-ssl |

校验提示清除后点 **Next**。在 **Review** 核对集群名、主机数、redhat7 仓库及角色分布，点 **Deploy**。等 **Install, Start and Test** 显示 **Successfully installed and started the services.** 后点 **Next**。核对 **Summary** 显示 **All services started** 和 **All tests passed**，点 **Complete**。[提交前核对页](web-extended-review.png) · [第 9 步](web-extended-started.png) · [第 10 步](web-extended-summary.png)

## 启用 Kerberos 前验收扩展服务

**Phoenix SQL**　在装有 Phoenix Client、HBase 配置及随包 JDK 的节点解压手册，用普通管理员运行下列脚本。脚本以 HBase 服务身份初始化系统表，创建随机测试表，写入、提交并回读一行，最后删除测试表。如果在 Ambari 更改了 HBase 服务账号，将命令末尾的 `hbase` 换为实际账号。

```bash
bash "$HOME/ambari-guide/ops/verify-phoenix.sh" hbase
```

退出码为 0 且输出包含 `Phoenix committed and read field=7` 即通过。本次在 bd001 以 `siteadmin` 启动脚本，使用默认服务账号 `hbase`。[读写记录](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/49568485766)

**Ranger 审计**　用凭据页设置的 Ranger 管理员登录 `http://Ranger主机:6080/login.jsp`。实测在登录后打开带资源路径的 **Audit → Access** 页面。将示例中的主机和路径换为现场值，路径中的斜线写作 `%2F`。

```text
http://bd002.field.test:6080/index.html#!/reports/audit/bigData?resourceName=%2Ftmp%2Fsample
```

确认顶部 **Resource Name** 显示目标路径，点右侧刷新按钮。按账号、时间和资源路径核对记录。实测账号 `siteadmin` 先被拒读，添加只允许读取该文件的策略后再读成功。页面显示两条 **Denied** 和一条 **Allowed**，放行记录的 **Policy ID** 为 17，**Access Type** 为 `open`，**Permission** 为 `read`。现场策略编号和记录数随实际操作变化。[实测审计列表](web-ranger-access-audit.png)

在 **Allowed** 行点击 **Access Type** 列的 `open`，弹出 **Audit Access Log Detail**。核对 **User**、**Resource Path** 和 **Policy ID**，记下 **Audit ID**。点击弹窗标题右侧的蓝色外链图标，在新标签页确认 **Audit ID** 与弹窗一致。本次按该编号查询 Solr 的 `ranger_audits`，只找到一条记录，账号、路径、策略编号和放行结果均与页面一致。[详情弹窗](web-ranger-access-detail.png) · [新标签页](web-ranger-access-event.png) · [审计核对记录](https://github.com/wenna/ambari-bigtop-centos7-build-public/actions/runs/49731826972)

下一步见 [HDFS/YARN 高可用验收](SITE-ACCEPTANCE.zh-CN.md)。
