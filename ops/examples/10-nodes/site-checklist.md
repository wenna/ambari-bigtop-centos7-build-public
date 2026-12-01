# 上线前核对表示例 · 10 台

以下为虚构现场的填写样式。执行人用现场记录和工单替换示例后签字。

| 项目 | 示例现场值 | 核验记录示例 |
|---|---|---|
| 主机 | bd001–bd010.prod.example.internal，192.0.2.11–20；CentOS Linux 7.9.2009，x86_64，systemd | 系统组，资产单 AS-010；逐台 hostname -f、uname -m 与清单相符 |
| 角色与故障域 | 三个机架轮流分配；bd001/002 为 NN，bd002/003 为 RM，bd001–003 各运行 ZK、JN；bd004 安装 Ambari；bd006–010 为 Worker | 架构组，逐台对照 hosts.csv 与实际机架 |
| 磁盘与资源 | 所有机器挂载 /data；Worker 另挂 /disk1 和 /disk2，64 GiB / 16 核，分给 YARN 32768 MiB / 12 vCore | 系统组，核对 findmnt、df 和重启后的挂载 |
| 网络与 DNS | 管理网 192.0.2.0/24，DNS 192.0.2.53，网关 192.0.2.1；管理 SSH 22、Agent 到 Server 8440/8441 | 网络组，ACL-010；从控制机及节点验证正向解析、路由和服务端口 |
| 时钟 | ntp1.prod.example.internal、ntp2.prod.example.internal，容许偏差 0.5 秒 | 系统组，逐台保存 chronyc tracking 与 sources |
| 身份 | 初始账号 siteadmin，部署账号 hadoopdeploy；两套密钥分开保管 | 系统组，SSH 指纹来自资产系统；每节点的授权检查通过 |
| 数据库 | pg-writer.prod.example.internal:5432；管理库 ambari、Hive 库 hive，各有独立 owner；CA 和口令引用见 site.env、site.json | DBA 验证 TLS、备份与可写连接 |
| 交付与 yum | 各机 /srv/bigtop-kit；内网 HTTPS 地址见 web-install.json | 交付负责人登记下载的发布标签及两份摘要；实际值取自同版校验文件 |
| 运维入口 | 管理网 http://bd004.prod.example.internal:8080；初次登录轮换口令 | 平台组记录全部 10 个 Agent 的心跳及 Ambari 请求编号 |
| SELinux 与防火墙 | 本示例按站点审批的 Permissive 镜像，firewalld 使用角色规则 | 系统组核对实际模式及变更审批；Enforcing 站点先看上线核对表中的 setup 行为 |
