# CentOS 7.9 上安装 Ambari 和 BIGTOP 3.3.0

适用于全新 x86_64 主机。前四步在 Linux 控制机以普通账号执行，第五步在浏览器完成。示例为 10 台，管理节点为 bd004。[所有填写示例](examples/10-nodes/README.md)

### 1. 下载并校验

在空目录下载**同一发布版**的全部 `ambari-native-el7.tar.part-*`、`SHA256SUMS` 和 `kit-manifest.sha256`。执行成功后进入 kit 目录。

```bash
sha256sum -c SHA256SUMS &&
mkdir kit && cat ambari-native-el7.tar.part-* | tar xf - -C kit &&
cd kit && sha256sum -c ../kit-manifest.sha256 && sha256sum --quiet -c SHA256SUMS
```

### 2. 准备主机和 yum 源

每个节点都挂载或分发同一份受保护的交付目录，示例为 `/srv/bigtop-kit`。确认主机使用 systemd、禁用 root SSH 登录、初始普通管理员可由脚本非交互提权，准备好现场 DNS、NTP、数据盘和两个 PostgreSQL 库。按[上线核对表示例](examples/10-nodes/site-checklist.md)核对。

| 包内目录 | 内容 | 由谁使用 |
|---|---|---|
| `yum-staging/` | 已编译的应用 RPM，包括 Ambari、Hadoop、Hive、Tez、Spark、ZooKeeper 和 HBase 相关包 | 管理面安装脚本从节点本地读取；Ambari 页面填写这个目录的内网 URL |
| `runtime-repo/` | EL7 运行依赖 RPM、CentOS/EPEL 公钥和仓库元数据 | 节点 yum 安装依赖，安装脚本自动配置本地 file:// 仓库 |

两个目录都附带 `repodata/`。仓库管理员可以复用现有内网 Web 服务器，分别发布这两个目录，保留其完整结构。使用 Nginx 时，可参照[地址映射示例](examples/10-nodes/yum-locations.nginx.conf)配置已有 HTTPS 站点，该站点需能读取对应目录。安装器负责各节点的 yum 配置；内网 HTTP(S) 服务由现场提供。无需编译或运行 createrepo。

在控制机查看实际 RPM，在 Server 和每台 Agent 上检查两个现场 URL，均应返回成功。

```bash
# 控制机，在解包后的 kit 目录
ls yum-staging/*.rpm
# 节点，替换为现场地址
for url in https://yum.prod.example.internal/bigtop/3.3.0/el7/x86_64/ \
           https://yum.prod.example.internal/runtime/el7/x86_64/; do
  curl -fsS "${url}repodata/repomd.xml" -o /dev/null || exit 1
done
```

### 3. 复制示例并填入现场值

以下命令用于**首次创建**配置目录。已有配置时直接编辑。节点数不同可运行 `ops/generate-inventory.py --help`，按实际数量重新生成 hosts.csv 和 web-install.json，同时调整 bootstrap.csv 及 site.env 中的 AMBARI_FQDN。

```bash
umask 077
s="$HOME/bigtop-deploy"
ex=ops/examples/10-nodes
mkdir -m 700 "$s" &&
cp "$ex"/{hosts.csv,bootstrap.csv,access.env,site.env,site.json,web-install.json} "$s/" &&
cp ../kit-manifest.sha256 "$s/"
```

先改 CSV 的主机、机架、IP 和角色，再填两个 env 的账号、密钥路径、磁盘、NTP、数据库及两个 JSON 的服务参数和仓库 URL。把核验过的 SSH 主机公钥写到 site.env 的 SSH_KNOWN_HOSTS。由 DBA 和密钥管理员预置两个数据库、CA、Server 上的口令文件及 netrc。文件格式逐一见[示例索引](examples/10-nodes/README.md)。然后生成并检查页面填写单。

```bash
python3 ops/web-install-values.py --inventory "$s/hosts.csv" --site "$s/site.json" \
  --web "$s/web-install.json" > "$s/wizard-values.txt" && cat "$s/wizard-values.txt"
```

### 4. 安装 Ambari

先查看目标节点与授权动作，复核后执行后两行。脚本负责 sudo 提权。

```bash
bash ops/bootstrap-access.sh "$s/site.env" "$s/access.env" plan
mkdir "$s/review" && bash ops/deploy-cluster.sh "$s/site.env" ambari --export-actions "$s/review"
# 审阅 review 目录下各节点的命令后执行
bash ops/bootstrap-access.sh "$s/site.env" "$s/access.env" apply &&
bash ops/deploy-cluster.sh "$s/site.env" ambari
```

看到 `All 10 inventory hosts HEALTHY`（数量随清单变化）后，打开管理网的 `http://实际Ambari主机:8080` 或现场 HTTPS 地址。

### 5. 在 Ambari 页面安装 Hadoop 组件

打开 **Launch Install Wizard** → **BIGTOP-3.3.0** → **Use Local Repository**。仅保留 **redhat7**，Base URL 填第三步填写单中的 **application_repo 对应地址**。选择 **Perform manual registration**，留空 SSH 私钥。按填写单选服务、分配角色、填写磁盘及资源。Hive 选 **Existing PostgreSQL** 并执行 **Test Connection**。单 nameservice 集群将 Router 设为 none。在 **Review** 确认并提交，完成后核对服务检查和业务作业。[页面截图与逐屏说明](WEB-INSTALL.zh-CN.md) · [HA 启用和容灾验收](SITE-ACCEPTANCE.zh-CN.md)
