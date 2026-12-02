# 从全新主机到 Ambari Web 安装

节点使用 CentOS 7.9.2009 x86_64、systemd。下面以 **10 台节点，加 1 台独立的 Ubuntu Server 24.04 x86_64 控制机**为例。控制机兼任内网授时、HTTPS yum 和 PostgreSQL 15 主机。全程使用普通账号，默认 `siteadmin`。本流程创建单实例数据库；使用已有高可用数据库或已有基础服务的站点见[现场操作单](FIELD-SETUP.zh-CN.md)。

### 1. 下载软件，创建现场配置

在**控制机**准备可用的 APT 源（企业镜像或联网源），保证控制机和各节点内网互通。控制机至少留出解包、暂存及数据库空间；未挂载交付包的节点另留两份解包空间。用有仓库写权限的账号打开 [GitHub Releases](https://github.com/wenna/ambari-bigtop-centos7-build-public/releases)，进入交付指定的草稿版本。在控制机空目录放入这个版本的全部 `ambari-native-el7.tar.part-*`、`SHA256SUMS` 和 `kit-manifest.sha256`。逐段执行，只有校验全部通过才继续：

```bash
sha256sum -c SHA256SUMS &&
mkdir kit && cat ambari-native-el7.tar.part-* | tar xf - -C kit &&
cd kit && sha256sum -c ../kit-manifest.sha256 && sha256sum --quiet -c SHA256SUMS
umask 077
s="$HOME/bigtop-deploy"
mkdir -m 700 "$s" &&
cp ops/examples/10-nodes/{foundation.env,hosts.csv,bootstrap.csv,access.env,site.env,site.json,web-install.json} "$s/" &&
cp ../kit-manifest.sha256 "$s/" && mkdir "$s/host-keys"
```

| 必填或核对 | 可以沿用的设置 |
|---|---|
| `foundation.env` 填控制机真实内网 IP、集群 CIDR；控制机要有可达的上游 NTP，已有可用上游就留空 `UPSTREAM_NTP`，仅允许企业源时填写其地址。 | PostgreSQL、yum、授时的三个示例域名都可保留，脚本把它们解析到控制机。 |
| `hosts.csv`、`bootstrap.csv` 填每台的 FQDN、机架、角色和 IP；两表 slot 一一对应。非 10 台按下例先生成清单和配套页面配置，bootstrap.csv 按新清单逐行填写。 | 10 台示例选 bd004 为 Ambari Server；若换主机，更新 `site.env` 的 `AMBARI_FQDN` 或留空按角色选择。 |
| `site.env` 核对真实挂载点；`site.json`、`web-install.json` 核对数据目录及 YARN 内存/核数。 | 初始账号 siteadmin、安装账号 hadoopdeploy、SSH 22、目录 /srv/bigtop-kit 均可照用。[逐文件填写示例](examples/10-nodes/README.md) |

例如 20 台新节点，在填写模板前运行以下命令；把 20 和域名改为现场值，生成后按真实机架核对。

```bash
mkdir "$s/generated" &&
python3 ops/generate-inventory.py --nodes 20 --domain prod.example.internal \
  --web-out "$s/generated/web-install.json" > "$s/generated/hosts.csv" &&
cp "$s/generated/"{hosts.csv,web-install.json} "$s/"
```

### 2. 建立 SSH 信任

`siteadmin` 在控制机和节点上需能由脚本运行 `sudo -n /bin/bash -s`，节点已禁用 SSH root 登录。通过**节点控制台或可信资产系统**取得每台机器的公钥（控制台命令 `cat /etc/ssh/ssh_host_ed25519_key.pub`），在控制机保存为 `$s/host-keys/对应slot.pub`，如 `bd001.pub`。这是一次性确认机器身份。

在控制机执行下列命令。已有管理员密钥可直接在 access.env 指定其路径。首次仅有密码登录时脚本会逐台提示输入 siteadmin 的 SSH 密码。加密私钥须先加入当前 ssh-agent。

```bash
mkdir -p -m 700 "$HOME/.ssh"
test -f "$HOME/.ssh/site-bootstrap" || ssh-keygen -t ed25519 -f "$HOME/.ssh/site-bootstrap"
bash ops/field-start.sh "$s" trust
```

每台显示 `trusted` 后继续。默认由后续账号引导生成独立部署密钥。

### 3. 一键准备 DNS 解析、时间、数据库、yum 和节点文件

仍在**控制机的 kit 目录**运行。初始化仅用于新建站点。防火墙按集群网段放行：控制机→节点 TCP 22；节点→控制机 TCP 443、5432 和 UDP 123；Agent→Ambari Server TCP 8440/8441；管理终端→Ambari TCP 8080。其余数据服务端口见[上线核对表](SITE-ACCEPTANCE.zh-CN.md)。

```bash
bash ops/field-start.sh "$s" infra &&
bash ops/field-start.sh "$s" nodes
```

- **域名和时间**：脚本复用已有的正确 DNS 记录，缺失时写入 hosts，发现地址冲突会停止。控制机启动 chrony 并核对上游同步；第 4 步自动为各节点设置主机名、全体节点解析和 chrony 客户端，检查实际偏差。
- **数据库**：控制机载入随包的 PostgreSQL 15 镜像，创建两个库及独立账号，生成密码和 TLS 证书，并验证应用账号实际登录。数据位于 `/srv/bigtop-foundation/pgdata`。控制机的 `$s/private` 仅限管理员读取并需备份；默认证书有效期一年，纳入现场续期计划。脚本生成首次登录用的 ambari.netrc。首次安装完成后轮换 Ambari 管理口令，并同步更新控制机私有副本和 Server 上的 API_NETRC。
- **yum 和文件**：脚本安装 Nginx，仅发布 `yum-staging/`（已编译的应用 RPM）和 `runtime-repo/`（系统依赖）。各节点已有同版只读 kit 时复用，否则自动复制并校验；随后下发 CA 和所需凭据，从每个节点实测两个 HTTPS 仓库。脚本将系统自带、未经修改的失效 CentOS 镜像列表备份为原路径加 `.bigtop-saved`；企业源由现场维护。每台显示 `both repositories verified` 后继续。

### 4. 安装 Ambari

在控制机生成页面填写单，核对授权目标，然后安装：

```bash
python3 ops/web-install-values.py --inventory "$s/hosts.csv" --site "$s/site.json" \
  --web "$s/web-install.json" > "$s/wizard-values.txt" &&
bash ops/bootstrap-access.sh "$s/site.env" "$s/access.env" plan
mkdir "$s/review" && bash ops/deploy-cluster.sh "$s/site.env" ambari --export-actions "$s/review"
# 审阅 review 中各节点的动作后执行
bash ops/bootstrap-access.sh "$s/site.env" "$s/access.env" apply &&
bash ops/deploy-cluster.sh "$s/site.env" ambari
```

看到 `All 10 inventory hosts HEALTHY`（数量与清单一致）后，用浏览器打开 `http://实际Ambari主机:8080`。首次在受限管理网用 Ambari 账号 admin 登录。

### 5. 在 Ambari 页面安装服务

打开 **Launch Install Wizard → BIGTOP-3.3.0 → Use Local Repository**。仅保留 **redhat7**，Base URL 复制 `wizard-values.txt` 中的 **Base URL**。选 **Perform manual registration**，SSH 私钥栏留空。按填写单选择服务和主机，Hive 选 **Existing PostgreSQL**，从控制机受限文件 `$s/private/hive.password` 取口令并点 **Test Connection**。单 nameservice 的 Router 选 none。核对 **Review** 后提交，看到 **Summary** 后运行服务检查。需要 HA 的集群再启用 NN/RM 双机并做切换验收。[向导截图](WEB-INSTALL.zh-CN.md) · [HA 与容灾签收](SITE-ACCEPTANCE.zh-CN.md)
