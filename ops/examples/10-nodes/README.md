# 十台服务器填写示例

同一套示例使用 bd001–bd010.prod.example.internal。bd004 安装 Ambari Server。各文件单独提供，完整安装命令见[快速安装手册](../../QUICKSTART.zh-CN.md)。

| 文件 | 用途与修改位置 |
|---|---|
| [foundation.env](foundation.env) | 专用 Ubuntu 控制机的内网 IP、集群网段、授时别名和可选上游。field-start.sh 按它搭建 PostgreSQL、HTTPS yum 和时间服务。 |
| [hosts.csv](hosts.csv) | 控制机。每台一行，填写 slot、完整域名、真实机架和角色。 |
| [bootstrap.csv](bootstrap.csv) | 控制机。PREPARE_OS=1 时逐台填初始 IP，同 hosts.csv 通过 slot 对应。 |
| [access.env](access.env) | 控制机。填写已有初始管理员及私钥路径，选择生成或复用部署密钥。 |
| [site.env](site.env) | 控制机。填写部署用户名、SSH、挂载、时钟、Server、数据库和凭据路径。摘要从同版已校验的 kit-manifest.sha256 读取。 |
| [site.json](site.json) | 控制机。填写 Hive JDBC、服务账号、数据目录、YARN 资源和 HA 参数。 |
| [web-install.json](web-install.json) | 控制机。填写集群名、两个内网仓库 URL、主组件和客户端的 slot。 |
| [wizard-values.txt](wizard-values.txt) | 上述文件生成的完整页面填写单。修改输入后重新生成，在 Ambari Web 按项填写。 |
| [known_hosts.example](known_hosts.example) | 仅演示 SSH 主机公钥的行格式。控制机上创建 known_hosts 时，用现场可信渠道核验过的各节点公钥替换全部示例值。 |
| [databases.sql](databases.sql) | DBA 在 psql 建两个空库、两个 owner；脚本通过交互提示设置实际口令。 |
| [ambari-db.password.example](ambari-db.password.example) | Server 上的管理库单行口令文件格式。现场密钥系统投放真实值，root 所有，0400 或 0600。 |
| [ambari.netrc.example](ambari.netrc.example) | Server 上的 API 凭据格式。设置当前 Ambari 管理口令，轮换后同步更新，权限同上。Hive 口令在向导中单独输入。 |
| [yum-locations.nginx.conf](yum-locations.nginx.conf) | 仓库服务器。两个目录在现有内网 HTTPS 虚拟主机中的 URL 映射示例。 |
| [bigtop-ambari-offline.repo.example](bigtop-ambari-offline.repo.example) | 各节点。管理面安装器自动生成的 yum 配置对照样本，使用本机交付目录。 |
| [site-checklist.md](site-checklist.md) | 系统、数据库和网络负责人填写的上线前核对表示例。 |
| [ha-record.md](ha-record.md) | HDFS、YARN 切换记录和业务回读示例。 |
| [dr-record.md](dr-record.md) | 备份、异地恢复、RPO/RTO 和业务签收示例。 |

SSH 私钥、真实主机公钥、生产 CA 证书和数据库密码来自现场。域名、地址、容量、凭据示例和演练时间均为虚构值。
