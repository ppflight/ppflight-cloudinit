# PPFlight Proxmox Cloud-Init 模板安装

在 Proxmox VE 8/9 节点以 root 运行：

```bash
curl -fsSL https://raw.githubusercontent.com/ppflight/ppflight-cloudinit/main/install.sh | bash
```

无需 Git 或手动下载文件。启动脚本自动下载并校验完整安装程序，然后按菜单依次选择：

1. **模板**：输入 VMID；多个用空格或逗号分隔，`ALL` 全选。
2. **镜像下载位置**：选择保存云镜像和 Cloud-Init snippets 的存储。
3. **模板安装位置**：选择存放模板系统盘的存储。
4. **业务网桥与 VLAN**：查看网桥的上联、宿主地址和允许 VLAN，选择客户 VPS 使用的网络。

回车默认：模板 `ALL`、存储第 `1` 项、开始安装 `Yes`。网桥只有唯一无宿主地址且有上联的在线候选时提供回车推荐，多个候选必须明确选择。选完显示配置，按回车开始下载、校验和制作模板；输入 `n` 取消。无需命令参数，输入错误会重新提示，结束输入会取消安装。

完整操作示例、升级和常见问题见 [交互安装指南](docs/INTERACTIVE-INSTALL.md)，版本变化见 [CHANGELOG](CHANGELOG.md)。

确认开始制作后，自动关闭本机 PVE 的 APT 后台更新/无人值守升级及自动重启，并屏蔽相关定时器和服务。手动更新、PVE 日常维护和证书续期保留；已在执行的包管理操作不会被强行终止。此设置持久保存，即使后续模板制作失败也会保留。详情与恢复方式见安装指南。

| VMID | 模板 |
|---|---|
| 9000 | Ubuntu 22.04 |
| 9001 | Ubuntu 24.04 |
| 9002 | AlmaLinux 8 |
| 9003 | Debian 13 |
| 9004 | Debian 12 |
| 9005 | CentOS Stream 9 |
| 9006 | CentOS Stream 10 |
| 9007 | AlmaLinux 9 |
| 9008 | Rocky Linux 9 |
| 9009 | Ubuntu 26.04 LTS |
| 9010 | Ubuntu 24.04 LTS Legacy |
| 9011 | Debian 12 Legacy |

菜单显示已启用、在线且支持对应用途的 PVE 存储及剩余空间。镜像位置须支持 `iso,snippets`，安装目标须支持 `images`。没有合格存储时停止，请先在 PVE 配置相应内容类型。网桥不再固定选择 `vmbr0`：带宿主地址或默认路由的网桥会提示管理网络风险，选用时需输入 `USE` 确认；离线网桥不能选。VLAN-aware 网桥支持选择允许范围内的 VLAN，输入 `0` 使用无标签网络。

**PPFlight 当前双网桥示例**：`vmbr0` 是管理网，`vmbr1 → bond0` 是客户业务网，网桥仅允许 VLAN2100 时菜单推荐 `vmbr1` 和 `2100`；新模板 net0 将包含 `bridge=vmbr1,tag=2100,firewall=1`。用途推荐依据本机配置，仍须核对实际接线；脚本不修改宿主机网络、不启用全局 PVE 防火墙。

镜像固定到官方日期版地址，并同时验证目录 SHA-256 和官方 checksum，避免 `latest` 更新导致安装中断。

**3.3.4 镜像清单**：已于 2026-12-23 核对各保留系统分支最新发布的官方云镜像，
把这次选中的日期版和校验值写入清单，再在制作阶段安装剩余补丁。
不是永久沿用旧基础镜像，也不在执行中跟随可变的 `latest` 链接。
12 个系统/固件选项保留，TCP 首次初始化调优一并包含。
具体发布日期和来源见[本次镜像核对记录](docs/SOURCE-REVIEW-2026-12-23.md)。

新模板的克隆系统默认关闭自动升级：PVE `ciupgrade=0`，Cloud-Init 不做全系统升级或自动重启，APT unattended-upgrades 和 DNF/YUM 自动更新任务被屏蔽。Cloud-init、QGA、SSH、CA 证书、curl、Chrony、磁盘扩容、IP/DNS/路由诊断和基本编辑工具在制作阶段提前安装；首次启动不再依赖软件源安装这些软件。手动安装和更新仍可用。此策略只作用于使用新模板和新 Cloud-Init 配置的克隆，不修改 PVE 宿主机或已有克隆。

此入口可制作模板或单独配置客户 VPS 备份位置；不备份模板、不创建 VPS 备份任务，也不执行已有备份恢复。脚本不分区或格式化宿主物理盘；选择的本项目旧模板会重新制作，普通 VM、容器及其他项目模板保持保护。制作菜单会询问客户 VPS 备份存储，也可在首页选择 `2) 仅设置客户 VPS 备份位置`，无需重做模板。官网同步节点资源后匹配该目标；官网手动保存的目标（包括不配置）优先，是否允许备份及份数仍由官网套餐控制。配置保存在 PVE 节点备注，不通过模板克隆继承。

底层构建逻辑保留官方镜像校验、Cloud-Init 配置和安装结果检查。`tools/build-template-engine.sh` 是内部构建入口，供交互菜单和 Agent 共用。Agent 集成见 [接口文档](docs/AGENT-BOOTSTRAP.md) 和 [内置清单](docs/AGENT-VENDORING.md)。

## 重新制作与更新策略

### 3.3.4 首启队列检查

制作时将 `tcp_bbr` 和 `sch_fq` 写入同一份 `/etc/modules-load.d/ppflight-tcp-bbr.conf`，提前设置 BBR 和 FQ。使用 dracut 的 Ubuntu 同时将这份清单和早期 sysctl 配置放进 initramfs。

首启和制作验收均使用 `tc` 检查默认路由网卡。无默认路由时检查在线 VirtIO 网卡。单队列要求根队列为 `fq`，多队列支持 `mq` 下每个发送队列使用 `fq`。检查失败时显示实际队列，保留网卡现有队列规则。可在客户机内运行 `ppflight-tcp-tune --check-fq` 只读复查，首启结果见 `/var/lib/ppflight-template/tcp-tuning.json` 的 `qdiscs` 字段。

### 3.3.0：独立的首次启动 TCP 调优

保留上述 12 个系统选项，在各自发行版内安装当前官方补丁。镜像预装
`/usr/local/sbin/ppflight-tcp-tune`，由 cloud-init 的 per-instance 脚本调用，
无需官网发送内存/带宽参数；即使面板替换了 `cicustom` vendor-data 仍可执行。
不是在制作时运行调优，因此不会把制作器的 2GB 内存误当成客户规格。

- 首次启动读取客体 `/proc/meminfo`，参考带宽固定 300Mbps、RTT 固定 200ms。
- 使用发行版内核原生 BBR 和 FQ，按参考 BDP 与实际内存设置 TCP 收发缓冲上限；单个方向的上限不超过实际内存 4%。这不是所有连接总和的保证，系统总 TCP 内存仍交给内核管理。
- 300Mbps 是缓冲计算参考，不是限速，也不保证不同网络路径下的最佳吞吐；实际套餐限速仍在宿主侧。
- 不清空 `/etc/sysctl.conf`，不创建 Swap，不安装第三方内核，不执行远程脚本，不调整 MTU、ECN 或全局转发。配置只写入 `zz-ppflight-tcp.conf` 和 BBR 模块加载文件。
- 借鉴 [nuomiiiii/BBR](https://github.com/nuomiiiii/BBR/blob/main/bbr.sh) 的 BDP/RAM 预算思路，使用独立的非交互实现，并非原脚本所有设置的逐项复制；不使用新内核已废弃的 `tcp_adv_win_scale`。
- 客户以后修改参数不会在每次重启时被重算覆盖；主动升内存后可自行运行 `ppflight-tcp-tune` 重算。执行记录在 `/var/lib/ppflight-template/tcp-tuning.json`。

每个镜像替换前验证两次独立启动：2GB + vendor-data，以及 768MB + 无 vendor-data。
检查 cloud-init、QGA、内核实际 BBR/FQ、缓冲上限与重复执行一致性。此验证不等于公网吞吐或所有客户业务测试。

再次运行同一命令并选择 `ALL`，会重新制作所选模板：9000–9009 为 UEFI，9010–9011 为 Legacy。选定旧模板必须名称和 `ppflight-cloudinit` 标签均匹配、处于停止状态、无锁、没有关联克隆或其他 VM 磁盘引用。目前自动替换仅支持**本地 ZFS 模板存储**（如 PPFlight 的 `vpspool`）；其他存储上的旧模板会停止并保留，不猜测依赖关系。新模板仍支持符合原条件的存储。

构建流程为：检查所有 VMID 和克隆依赖 → 下载并验证官方镜像 → 在独立 qcow2 中扩容、安装发行版当前更新及基础软件 → 清理机器身份和 SSH 主机密钥 → 用临时 overlay 隔离启动，确认 QGA 和 Cloud-init 完成 → 再次检查旧模板 → 替换并回读验证。所有选定镜像都准备成功后才开始替换；下载、更新或依赖检查失败时，旧模板尚未被删除。开始替换后若 PVE 导入失败，会报告失败，不声称批次原子回滚；修复后可重新运行。

制作阶段保留官方镜像的软件源、发行版默认签名验证与官方镜像网络，不加入第三方源或切换国内镜像。更新包括当前发行版仓库提供的安全和维护更新，不跨发行版大版本。CentOS Stream 是滚动维护发行线，不能把其更新描述成“仅安全补丁”。交付后关闭自动升级和自动重启，管理员/客户仍可手动更新。固定源镜像 SHA-256 与更新后镜像 SHA-256 分开记录；更新后的包版本和时间保存在镜像 `/var/lib/ppflight-template/` 及宿主构建报告中。隔离启动报告另存为 `ppflight-template-VMID-boot.json`，不等于客户公网连通性与防冒用验收。

首次运行会按需安装 Debian 官方 `guestfs-tools`、`guestfish`（使用 `--no-remove`，不允许为满足依赖删除 PVE 包）。这些是制作时使用的离线工具，不是常驻 Agent，也不用额外给客户业务 VLAN 分配临时地址；它们使用宿主网络下载更新。预留独立镜像制作空间，默认磁盘 10 GiB（适配 LITE S，其他套餐在克隆时扩容）；根分区布局不能安全识别时停止。旧 VPS 不会随模板重做而重装或升级。

离线镜像安装工具的行为依据 [virt-customize 官方文档](https://libguestfs.org/virt-customize.1.html)；磁盘扩容依据 [virt-resize 官方文档](https://libguestfs.org/virt-resize.1.html)。

RHEL 系镜像若默认限制 QGA RPC，安装器仅补齐官网必需的 `guest-exec`、`guest-exec-status`、`guest-set-user-password` 和 `guest-network-get-interfaces`，保留其他限制。隔离启动会检查实际开放的能力，而不只检查 QGA 服务是否启动。

Ubuntu 官方镜像自带的 Snap 有独立后台刷新机制，因此默认同时屏蔽 snapd 服务/套接字和修复定时器；APT 手动更新正常可用。如客户主动要使用 Snap，可先 `systemctl unmask snapd.service snapd.socket snapd.seeded.service`、`systemctl start snapd.socket`，再按 [Snap 官方更新管理说明](https://snapcraft.io/docs/how-to-guides/manage-snaps/manage-updates/)执行 `snap refresh --hold=forever`，随后按需手动刷新。

更新 RHEL 系内核前会固定镜像自身的根文件系统 UUID 和启动参数，并构建通用 initramfs，防止离线环境的内核参数被带入客户系统。隔离启动使用与正式模板一致的 VirtIO SCSI 系统盘，并检查根文件系统扩容结果。

Debian/Ubuntu 镜像扩容后会重新安装 BIOS GRUB，并在内核启动阶段使用 `eth0`，避免新版本 Cloud-init 对已启用网卡重命名失败。RHEL 系在离线镜像内使用系统自带的 `setfiles` 和当前 SELinux 策略完整重标记；隔离启动还要求 SELinux 保持 Enforcing，不通过关闭防护来兼容更新。

**RHEL 系 QGA 权限边界**：官网需要通过 QGA 执行 root 级网络和时区配置，因此为 `qemu-guest-agent.service` 单独设置 `SELinuxContext=system_u:system_r:unconfined_service_t:s0`。这意味着 QGA 及其管理命令不再受默认 QGA SELinux 域限制；虚拟机全局仍是 Enforcing，其他服务保持发行版策略，QGA RPC 清单仍保留文件接口等默认限制。PVE 管理权限必须作为 root 管理权限保护。

## 启动方式（3.2.1）

9000–9009 使用 OVMF UEFI；EFI 变量盘采用 `efitype=4m,pre-enrolled-keys=0`，与系统盘放在同一所选存储（例如 `vpspool`），关闭 Secure Boot。
9010 为 Ubuntu 24.04 LTS Legacy，9011 为 Debian 12 Legacy，使用 SeaBIOS，不创建 EFI 变量盘。

制作器先检查 UEFI 镜像的 EFI 系统分区和 fallback 引导文件，再以全新 OVMF 变量盘启动独立 overlay，验证实际启动模式、Secure Boot 关闭、QGA、Cloud-init 和根分区容量；Legacy 镜像另以 BIOS 启动验证。全部选定镜像通过后才替换旧模板。已有克隆依赖时仍拒绝替换，不把已有 VPS 原地转换启动方式。

### 3.2.0 UEFI 模板首启兼容修复

3.2.1 将 UEFI 启动顺序设为 `scsi0;ide2`，确保 OVMF 首次启动初始化 Cloud-Init 光盘；系统盘仍优先。启动验证也使用相同的 IDE 通道和严格启动顺序。

已用 3.2.0 制作的模板不需要重做磁盘：在 PVE 上下载完整仓库后，先运行 `python3 tools/repair-uefi-boot.py` 检查，再加 `--apply` 应用。工具只接受目录内、停止且未锁定的项目 UEFI 模板，使用配置摘要防并发，并回读确认只改变启动顺序；不操作普通 VM、Legacy 模板或磁盘内容。

### 3.2.2：10 GiB 基础模板

默认 `DISK_SIZE=10G`，示例配置同步为 10 GiB。源镜像等于目标尺寸时独立转换，小于目标时扩容；大于目标时停止并保留原模板，禁止自动缩盘或悄悄改大交付容量。准备结束再次核对虚拟容量；仍须通过原有 UEFI/Legacy、Cloud-init、QGA 启动验证才替换模板。先前保存的配置若仍含 `DISK_SIZE=16G`，重建前需明确改为 `10G`。修改 GitHub 文件不会自动改变 PVE 里已经生成的 16 GiB 模板，须在每台 PVE 重新运行制作工具；已有客户 VM 不改动。

### 固定 CPU 与内存（3.3.2）

模板显式使用 `--sockets 1 --numa 0 --hotplug network,disk,usb`，CPU 核数按配置创建。
不启用 CPU、内存热插拔，不预留额外的 CPU 插槽或 DIMM 地址空间。
Guest Agent 与 Cloud-init 保留。官网克隆和重装也必须使用固定资源策略；单改模板不能覆盖控制面随后下发的热插拔配置。
已有客户 VPS 不因更新制作工具而被重启或修改，后续 CPU/内存变更需安排完整关机后生效。
