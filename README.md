# LinuxScripts — Gentoo 安装脚本

一组用于 Gentoo Linux 的交互式 Bash 安装脚本，面向 **UEFI + systemd** 环境，默认使用国内镜像，支持 WiFi 与内存盘编译。

**仓库地址：** https://github.com/vonkycity/LinuxScripts

```bash
git clone git@github.com:vonkycity/LinuxScripts.git
```

## 脚本列表

| 脚本 | 用途 | 运行环境 |
|------|------|----------|
| `gentoo-install.sh` | 全新安装 Gentoo 系统 | Gentoo Live CD / 安装介质 |
| `gentoo-desktop.sh` | 安装桌面环境 | 已安装好的 Gentoo 系统 |

推荐顺序：先运行 `gentoo-install.sh` 完成基础系统安装，重启后再运行 `gentoo-desktop.sh`。

---

## 如何将脚本复制到 Live 环境

安装脚本需要在 **Gentoo Live 介质**（或同类 Live 环境）中运行。以下是几种常用方法，可按是否有网络选择。

### 方法对比

| 方法 | 需要网络 | 难度 | 适用场景 |
|------|----------|------|----------|
| [wget / curl 下载](#1-wget--curl-从仓库下载) | 是 | 低 | 脚本托管在 GitHub |
| [第二个 U 盘](#2-第二个-u-盘拷贝) | 否 | 低 | 无网络、最稳妥 |
| [局域网 HTTP 下载](#3-局域网临时-http-服务) | 是（局域网） | 中 | Mac/PC 与 Live 在同一 WiFi |
| [制作 Live U 盘时预置](#4-制作-live-u-盘时预置脚本) | 否 | 中 | 经常安装、一劳永逸 |

> **提示：** `gentoo-install.sh` 运行后会帮你配置 WiFi，但**第一次**仍需先把脚本弄进 Live 环境——通常用 **第二个 U 盘** 或 **局域网 wget** 最方便。

### 1. wget / curl 从仓库下载

将本仓库推送到 GitHub 后，在 Live 环境中连上 WiFi，执行：

```bash
# GitHub（本仓库）
wget https://raw.githubusercontent.com/vonkycity/LinuxScripts/main/gentoo-install.sh
wget https://raw.githubusercontent.com/vonkycity/LinuxScripts/main/gentoo-desktop.sh

# 或 git clone（Live 环境需已安装 git）
git clone git@github.com:vonkycity/LinuxScripts.git
cd LinuxScripts

chmod +x gentoo-install.sh
./gentoo-install.sh
```

若 Live 环境还没有网络，可先用下面的 [Live WiFi 连接](#live-环境中连接-wifi) 连网，再 wget。

### 2. 第二个 U 盘拷贝

1. 在 Mac / Windows 上，将脚本复制到 **另一块 U 盘**（分区格式为 **FAT32 / exFAT**）
2. 从 Gentoo Live U 盘启动后，插入存有脚本的 U 盘
3. 在 Live 终端中执行：

```bash
lsblk                          # 确认 U 盘设备名，例如 /dev/sdb1

mkdir -p /mnt/usb
mount /dev/sdb1 /mnt/usb       # 替换为实际分区

ls /mnt/usb                    # 确认能看到 gentoo-install.sh
cp /mnt/usb/gentoo-install.sh /root/
cp /mnt/usb/gentoo-desktop.sh /root/   # 可选，安装完系统后再用
chmod +x /root/gentoo-install.sh

umount /mnt/usb
cd /root
./gentoo-install.sh
```

### 3. 局域网临时 HTTP 服务

Live 已连 WiFi，且局域网内有 Mac 或 Linux 电脑时：

**在存放脚本的电脑上**（例如 Mac）：

```bash
cd /path/to/LinuxScripts
python3 -m http.server 8080
```

**在 Live 环境中**（将 `192.168.x.x` 替换为上面那台电脑的局域网 IP）：

```bash
wget http://192.168.1.50:8080/gentoo-install.sh
wget http://192.168.1.50:8080/gentoo-desktop.sh
chmod +x gentoo-install.sh
./gentoo-install.sh
```

下载完成后，可在 Mac 上按 `Ctrl+C` 停止 HTTP 服务。

### 4. 制作 Live U 盘时预置脚本

制作 Gentoo minimal 启动 U 盘时，在 **EFI 分区** 或额外的 **FAT32 分区** 中创建目录并放入脚本：

```
USB 存储设备
├── Gentoo Live 镜像（启动用，勿随意改动）
└── scripts/                    # 自建目录
    ├── gentoo-install.sh
    └── gentoo-desktop.sh
```

每次从该 U 盘启动后：

```bash
# 挂载 EFI/FAT 分区（设备名因机器而异）
lsblk
mount /dev/sdb1 /mnt/usb        # 示例
cp /mnt/usb/scripts/gentoo-install.sh /root/
chmod +x /root/gentoo-install.sh
./gentoo-install.sh
```

### Live 环境中连接 WiFi

若需先联网再 wget，Gentoo minimal 通常可用 `iwctl`：

```bash
iwctl device list
iwctl station wlan0 get-networks          # 设备名可能是 wlp0s0 等
iwctl station wlan0 connect "你的WiFi名"   # 按提示输入密码

ping -c 3 mirrors.tuna.tsinghua.edu.cn    # 测试网络
```

若 `iwctl` 不可用，可尝试 `nmcli` 或 `wpa_supplicant`（与 `gentoo-install.sh` 内逻辑相同）。

---

## 在 macOS 上制作 Gentoo Live U 盘

将 Gentoo minimal ISO 写入 U 盘后，才能在目标机器上启动 Live 环境并运行安装脚本。

### 准备工作

1. 从 [Gentoo 官方下载页](https://www.gentoo.org/downloads/) 下载 **amd64 minimal ISO**
2. 准备 **8GB 以上** U 盘（数据会被清空，请先备份）
3. 写入前用 `diskutil list` 确认 U 盘设备名，**切勿选错磁盘**

### 方法一：Balena Etcher（推荐）

1. 下载并安装 [Balena Etcher](https://etcher.balena.io/)
2. **Flash from file** → 选择下载的 `.iso`
3. **Select target** → 选择 U 盘
4. 点击 **Flash**，等待完成
5. 弹出 U 盘，在目标机器上从 U 盘启动

### 方法二：终端 dd

**1. 插入 U 盘，查看设备名**

```bash
diskutil list
```

示例输出（U 盘可能是 `/dev/disk4`）：

```
/dev/disk4 (external, physical)
   1: DOS_FAT_32 ...    disk4s1
```

写入时使用 **`/dev/disk4`（整盘）**，不是 `disk4s1`（分区）。

**2. 卸载 U 盘**

```bash
diskutil unmountDisk /dev/disk4
```

**3. 写入镜像**

```bash
sudo dd if=~/Downloads/install-amd64-minimal-*.iso of=/dev/rdisk4 bs=4m status=progress
```

- `if=`：ISO 文件路径（按实际路径修改）
- `of=`：U 盘设备，使用 **`/dev/rdisk4`**（`rdisk` 比 `disk` 写入更快）
- 将 `disk4` 替换为你的实际编号

**4. 完成后弹出**

```bash
diskutil eject /dev/disk4
```

### 安全提示

| 注意 | 说明 |
|------|------|
| 确认磁盘编号 | 选错设备可能抹掉 Mac 内置硬盘 |
| 插拔对比 | 插入 U 前后各运行一次 `diskutil list`，多出来的即为 U 盘 |
| 勿写 `disk0` | 通常是 Mac 系统盘 |
| 写入后无法读取 | Mac 提示「无法识别」属正常，这是 Linux 启动盘 |

### Apple Silicon 说明

| Mac 类型 | 说明 |
|----------|------|
| **Intel Mac** | 可按住 **Option (⌥)** 开机，选择 U 盘启动 amd64 Gentoo |
| **Apple Silicon (M1/M2/M3 等)** | **无法**直接启动 amd64 ISO，请在 PC / Intel Mac 上使用，或通过 Parallels / UTM 虚拟机安装 |

本仓库脚本面向 **amd64 + UEFI**，适用于 PC 或 Intel Mac 物理机安装。

---

## gentoo-install.sh — 系统安装

### 功能概览

- **UEFI** 引导，整盘分区
- **systemd** stage3，根分区可选 **ext4 / Btrfs / XFS**
- 默认 **国内镜像**（清华 TUNA，可选 USTC / 阿里云 / 官方）
- **WiFi** 支持（iwd + systemd-networkd），适合无网口设备
- **预编译内核**（`gentoo-kernel-bin`），减少安装阶段编译
- **内存盘编译**（tmpfs），降低 SSD 写入
- 交互式配置：磁盘、主机名、时区、locale、密码、用户等

### 分区布局

```
整盘 (例如 /dev/nvme0n1)
├── p1   512 MiB   FAT32   /boot/efi
├── p2     2 GiB   swap
└── p3   剩余空间  ext4/btrfs/xfs   /   (含 /home，无独立 home 分区)
```

安装时可交互选择根分区文件系统：

| 选项 | 文件系统 | 说明 |
|------|----------|------|
| 1 | **ext4**（默认） | 成熟稳定，兼容性好 |
| 2 | **Btrfs** | 支持快照、zstd 压缩；创建 `@` 子卷作为根 |
| 3 | **XFS** | 大文件与高并发表现好 |

选择 Btrfs 时可额外开启 **zstd 透明压缩**（默认开启）。

### 使用方法

1. 从 [Gentoo 官方下载页](https://www.gentoo.org/downloads/) 获取 amd64 minimal ISO，在 macOS 上 [制作 Live U 盘](#在-macos-上制作-gentoo-live-u-盘)
2. 将脚本复制到 Live 环境（见上文 [如何将脚本复制到 Live 环境](#如何将脚本复制到-live-环境)）
3. 从 U 盘启动；若 Live 未联网，脚本会尝试用你输入的 WiFi 信息连接
4. 运行脚本：

```bash
chmod +x gentoo-install.sh
./gentoo-install.sh
```

5. 按提示选择镜像、网络、磁盘及系统参数
6. 确认时输入磁盘名（如 `nvme0n1`）以防误删
7. 等待 chroot 内 `emerge` 完成（约 30 分钟到数小时）
8. 移除安装介质后重启：

```bash
reboot
```

### 交互选项说明

| 步骤 | 说明 |
|------|------|
| 镜像源 | 默认清华 TUNA |
| 网络 | 默认「仅 WiFi」，需填写 SSID / 密码 |
| 磁盘 | 列出可用磁盘，需输入磁盘名确认 |
| 文件系统 | 根分区：ext4 / Btrfs / XFS |
| 基本设置 | 主机名、时区（默认 `Asia/Shanghai`）、locale、键盘 |
| 编译 | 默认启用 tmpfs 内存盘编译，可写入 fstab 永久保留 |
| 用户 | 可选创建普通用户 |

### 安装后包含

- GRUB (UEFI)
- `gentoo-kernel-bin` + `linux-firmware`
- iwd（WiFi）+ systemd-networkd（DHCP）
- systemd-timesyncd
- vim、curl、wget、htop

### 日志

```
/var/log/gentoo-install.log
```

---

## gentoo-desktop.sh — 桌面环境安装

### 功能概览

- 交互式选择 **桌面环境**、**显示管理器**、**显卡驱动**
- 安装 Xorg、Mesa、PipeWire 等基础图形栈
- 可选 **中文字体**（Noto CJK）、**Fcitx 5** 输入法、浏览器
- 支持 **内存盘编译**（tmpfs）
- 默认同步 **国内 Portage 镜像**

### 支持的桌面环境

| 选项 | 桌面 | 默认显示管理器 | 说明 |
|------|------|----------------|------|
| 1 | KDE Plasma | SDDM | 功能全面，编译时间长 |
| 2 | GNOME | GDM | 与 systemd 集成好 |
| 3 | Xfce | LightDM | 轻量稳定（默认选项） |
| 4 | Cinnamon | LightDM | 类 Windows 布局 |
| 5 | MATE | LightDM | GNOME 2 风格 |
| 6 | LXQt | LightDM | 非常轻量 |
| 7 | i3 | LightDM | 平铺窗口管理器 |

### 使用方法

在已安装并联网的 Gentoo 上以 **root** 运行：

```bash
chmod +x gentoo-desktop.sh
./gentoo-desktop.sh
```

按提示选择桌面、显卡、用户及附加组件，确认后开始 `emerge`。完成后重启进入图形界面：

```bash
reboot
```

### 附加组件

- **中文字体**：`media-fonts/noto-cjk`
- **输入法**：Fcitx 5 + 中文插件，并写入用户环境变量
- **浏览器**：Firefox 或 Chromium（可选不安装）
- **显卡**：Intel / AMD / NVIDIA（NVIDIA 会安装闭源驱动，耗时更长）

### 日志

```
/var/log/gentoo-desktop.log
```

---

## 常见问题

### 安装阶段需要编译吗？

基础安装脚本使用 **预编译内核**（`gentoo-kernel-bin`），安装阶段编译量较小。桌面脚本会编译所选桌面及依赖，KDE / GNOME 可能需要 **数小时**。

### 如何减少 SSD 写入？

两个脚本均支持将 Portage 编译目录 `/var/tmp/portage` 挂载到 **tmpfs 内存盘**。内存建议至少 8 GiB；16 GiB 及以上可分配约 8 GiB tmpfs。

### 只有 WiFi、没有网线怎么办？

`gentoo-install.sh` 默认按 WiFi 配置。Live 环境若无网络，脚本会尝试用 `iwctl` / `nmcli` / `wpa_supplicant` 连接；安装后的系统使用 **iwd** 管理 WiFi。

安装完成后管理 WiFi：

```bash
iwctl device list
iwctl station wlp0s0 get-networks
iwctl station wlp0s0 connect "你的SSID"
```

### gentoo-kernel-bin 和自编译内核的区别？

| | gentoo-kernel-bin | 自编译 (gentoo-sources) |
|---|---|---|
| 速度 | 快 | 慢 |
| 定制 | 通用配置 | 完全可定制 |
| 适用 | 快速装系统 | 硬件特殊或需深度优化 |

系统稳定后如需更换，可再 `emerge sys-kernel/gentoo-sources` 自行编译。

### 安装失败如何排查？

1. 查看日志：`/var/log/gentoo-install.log` 或 `/var/log/gentoo-desktop.log`
2. 检查网络与镜像是否可达
3. 检查磁盘空间：`df -h`
4. 内存不足时可关闭 tmpfs 或减少 `MAKEOPTS -j` 线程数

---

## 注意事项

- **分区操作会清空目标磁盘全部数据**，请务必确认磁盘选择
- 脚本面向 **UEFI + amd64 + systemd**，不支持 BIOS/Legacy 引导
- 建议在物理机或虚拟机中从 Gentoo Live 环境运行安装脚本
- 桌面环境编译耗时与 CPU、网络、所选 DE 有关，请保持电源与网络稳定
- NVIDIA 闭源驱动可能需要额外 ACCEPT_KEYWORDS 配置

---

## 许可证

脚本以实用为目的自由使用与修改；Gentoo 及相关软件包遵循各自上游许可证。
