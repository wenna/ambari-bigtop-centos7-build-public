# CentOS 7.9 共节点安装手册

**部署顺序**：先安装 Ambari Server 和全部 Agent，再登录 Ambari Web 选择 Hadoop 服务。控制机可以是清单中任意节点，也可独立部署。以下示例三台全部是 CentOS 7.9.2009 x86_64，第一台同时运行控制脚本、Ambari Server、HTTPS yum、PostgreSQL 15 和授时服务。单机数据库与 KDC 需要独立备份；角色共置时为系统和服务预留内存、磁盘。

## 一、在控制机安装 Ambari

1. 在新机器上准备普通管理员（默认 `siteadmin`）、SSH 服务、公钥认证和非交互 `/bin/bash -s` sudo 授权，禁用 root SSH 登录。控制机也要允许管理员通过自己的内网地址登录。控制机要有可达的上游 NTP、足够空间存放分卷、解包和数据库。放通控制机→节点 TCP 22、节点→控制机 TCP 443/5432 和 UDP 123、Agent→Server TCP 8440/8441、管理终端→Server TCP 8080。确保 Hadoop 数据盘已经持久挂载。
2. 从同一个发布草稿下载所有 tar 分卷、SHA256SUMS、kit-manifest.sha256 和 ambari-web-guide.zip，放进空目录。将手册 ZIP 解压到控制机 `$HOME/ambari-guide`，从其中 `ops/QUICKSTART.zh-CN.md` 开始。在控制机以普通管理员逐段执行，任何一步报错先停止。

```bash
sha256sum -c SHA256SUMS &&
mkdir kit && cat ambari-native-el7.tar.part-* | tar xf - -C kit &&
cd kit && sha256sum -c ../kit-manifest.sha256 && sha256sum --quiet -c SHA256SUMS
umask 077
s="$HOME/ambari-site"
mkdir -p "$s/host-keys"
cp ops/examples/web-first/{nodes.csv,management.env} "$s/"
cp ../kit-manifest.sha256 "$s/"
```

3. **只填两份文件**。`$s/nodes.csv` 每台一行，填写完整主机名和内网 IPv4，包括兼任节点的控制机；增减行即可改变台数。`$s/management.env` 填本机 IP、网段、Ambari Server 主机名、上游时钟及现场账号，其他项有中文说明和默认值。通过各节点控制台获取 `cat /etc/ssh/ssh_host_ed25519_key.pub`，以完整主机名保存到控制机，例如 `$s/host-keys/bd001.prod.example.internal.pub`。首次仅有密码登录时按提示逐台输入 SSH 密码。
4. 在控制机 kit 目录执行。以下命令在缺少管理员密钥时生成一对密钥，并将私钥加载到当前会话。已有免口令私钥且公钥已分发时，可直接运行最后一行。

```bash
source "$s/management.env"
mkdir -p -m 700 "$(dirname "$BOOTSTRAP_IDENTITY_FILE")"
test -f "$BOOTSTRAP_IDENTITY_FILE" || ssh-keygen -t ed25519 -f "$BOOTSTRAP_IDENTITY_FILE"
eval "$(ssh-agent -s)"
ssh-add "$BOOTSTRAP_IDENTITY_FILE"
bash ops/install-management.sh "$s" install
```

脚本从随包仓库安装控制机依赖，建立信任、配置主机名和解析、同步时钟，准备 Ambari 与 Hive 数据库（扩展包还建立 Ranger 库及同名账号）、发布两套 yum 源、分发已校验的包，再安装 Ambari Server/Agent。控制机从上游授时，其他节点从控制机授时。看到 `All N inventory hosts HEALTHY`，数量与 nodes.csv 一致，再检查第 5 步。记录脚本打印的页面地址、仓库地址和 Hive JDBC 地址。节点清单仅用于远程准备及注册；中间生成的 hosts.csv、bootstrap.csv 无需编辑。

使用新建 MIT KDC 时，在控制机当前的 kit 目录执行 `bash ops/install-management.sh "$s" kdc`。成功取得本域票据后继续。

5. **同时使用 Ranger、Infra Solr 和 Kerberos 时，建集群前必须执行。** 在控制机原终端运行下面的脚本。它从手册目录读取，自动备份 Ambari Server 的 HDFS 身份配置，补齐 NameNode 向 Solr 写审计所需的身份映射，并重启 Ambari Server。已有集群会拒绝修改。看到 `HDFS Ranger Kerberos audit mapping ready` 后再检查第 6 步。

```bash
bash "$HOME/ambari-guide/ops/prepare-kerberos-audit.sh" "$s"
```

6. **计划在启用 Kerberos 和内置 Ranger 后开启 HA 时执行。** 在控制机原终端运行下列脚本。它检查集群尚未创建，逐台备份并修正本版 Agent 的 Python 3 兼容问题。新增主节点会核实已有 Ranger 服务。每台节点都应显示 `HA agent ready`，出现错误立即停止。备份位于各节点 `/var/lib/bigtop-deploy/agent-ha/`。在隔离管理网内操作，现场保护 Ranger 管理接口的传输安全，实验室 HTTP 配置仅用于封闭测试网。

```bash
bash "$HOME/ambari-guide/ops/prepare-secure-ha.sh" "$s"
```

## 二、在浏览器安装 Hadoop 服务

1. 从隔离管理网打开脚本打印的 Ambari 地址，新站点首次使用 admin/admin 登录。立即更改 admin 口令，EL7 的 netrc 要求口令不含空白和控制字符。在控制机原终端运行 `bash "$HOME/ambari-guide/ops/sync-ambari-login.sh" "$s"`，按提示输入新口令，确认 API 登录成功。同步失败时检查 SSH 信任和新口令，先重跑同步命令，成功后再继续安装。
2. 点击 **Launch Install Wizard**，填写集群名；选择 **BIGTOP-3.3.0 → Use Local Repository**。保留 redhat7，将脚本输出的应用仓库 URL 填入 Base URL。
3. **Install Options** 每行一个 nodes.csv 中的完整主机名，选 **Perform manual registration**，私钥留空。**Confirm Hosts** 核对全部已注册。
4. **Choose Services** 选择 HDFS、YARN + MapReduce2、ZooKeeper、Tez、Hive、Spark。需要扩展服务时在同一页勾选 **HBase、Phoenix、Ranger、Infra Solr**，按[扩展服务截图](WEB-INSTALL.zh-CN.md#同时安装-hbasephoenixranger-和-infra-solr)填写。**Assign Masters / Assign Slaves and Clients** 指定主组件、DataNode、NodeManager 和客户端。
5. **Customize Services** 直接填数据目录和资源，例如 DataNode 的 `dfs.datanode.data.dir=/disk1/hdfs/data,/disk2/hdfs/data`，对应真实挂载盘。YARN 的本地目录、内存和 vCore 同样在这一页填写。Hive 选 **Existing PostgreSQL**，库名 hive、账号 hive_catalog、口令在控制机 `$s/private/hive.password`，粘贴脚本输出的 JDBC 地址，点击 **Test Connection**。
6. **Review → Install, Start and Test → Summary**。检查服务状态及任务结果。安装了扩展服务时，先完成 [Phoenix 读写和 Ranger 审计检查](WEB-INSTALL.zh-CN.md#启用-kerberos-前验收扩展服务)，再执行第三部分。

## 三、启用 Kerberos

三节点实测中，11 项服务在同一集群完成 Kerberos 向导。启用前先排空 YARN 作业并备份，向导会清理 YARN 本地目录和日志、格式化 ResourceManager 状态。请在维护窗口操作。

确认第一部分新建的 KDC 已通过验票。共节点实测使用 krb5-server、krb5-workstation 和 krb5-libs 1.15.1-55.el7_9.x86_64，成功取得本域票据。备份 KDC 数据库、主密钥与 ACL。所有节点须能访问 KDC 的 TCP/UDP 88 和管理端 TCP 749，并保持时钟同步。

KDC 验票成功后，再在 Ambari 启用集群 Kerberos。现场参数为 MIT KDC、management.env 的 KRB_REALM、KDC 和管理地址 REPO_HOST，以及管理员 `ambari/admin@实际REALM`。管理员口令在 `$s/private/kdc-admin.password`。在 Advanced kerberos-env 将 Kadmin Service Principal Name 填为 `kadmin/admin`。按[实测截图](WEB-INSTALL.zh-CN.md)完成第 8 步，并核实无票据拒绝、有票据可读。

安装扩展服务后，按[联合验收步骤](WEB-INSTALL.zh-CN.md#启用-kerberos-后验收-11-项服务)检查 Phoenix 带票读写和 Ranger 审计。

## 四、启用高可用与验收恢复

按[高可用和恢复核对表](SITE-ACCEPTANCE.zh-CN.md#安装结束后启用和验收-ha)先配置 YARN，再配置 HDFS。使用最新手册 ZIP 内的脚本。先核对实测范围和现场待签收项，再安排停服窗口。

解包后，Phoenix 客户端、Ranger 和 Infra Solr 的 RPM 在 `yum-staging/`，管理脚本将其发布为页面要填的内网应用源。依赖的 EL7 RPM 在 `runtime-repo/`。逐包依赖见 `manifests/application-rpm-requires.txt`，系统包版本见 `manifests/runtime-versions.tsv`。
