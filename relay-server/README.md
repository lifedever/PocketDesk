# PocketDesk 中继服务

手机不在家里的 Wi-Fi 时，PocketDesk 经「中继」找到家里的电脑：能打通直连就直连（画面不经过服务器），打不通才由服务器转发。中继服务装在一台有公网 IP 的服务器上，自己用，不经过任何第三方。

一台服务器装一套 = 一个中继。可以在几台服务器上各装一套，都加到 PocketDesk 里，手机在它们之间切换。

## 准备

- 一台 Linux 服务器：有公网 IP、用 systemd（Ubuntu 20.04+、Debian 11+、CentOS / Rocky 8+ 都可以），x86_64 或 arm64
- 配置：1 核、1 GB 内存够用；第一次安装要编译一个程序，内存小于 1 GB 先加 swap
- 带宽：只在打不通直连时才经服务器转发，画面大约 2～6 Mbps 一路。国内服务器延迟低，更合适
- 云服务器的安全组（防火墙）里放开三个端口，入方向：TCP 50080、TCP 50443、UDP 3478

部分云服务商的轻量服务器条款不允许做流量转发，装之前看一下自己服务器的条款。

## 安装

登录服务器，运行：

```bash
curl -fsSL https://www.lifedever.com/PocketDesk/relay/install.sh | sudo bash
```

公网 IP 自动检测；检测不对时写上：

```bash
curl -fsSL https://www.lifedever.com/PocketDesk/relay/install.sh | sudo bash -s -- --address 203.0.113.10
```

也可以把 `install.sh` 拷到服务器上运行 `sudo bash install.sh`，效果一样。

装好后终端里会打印「服务器信息」（`pocketdesk://relay?...` 开头的一行，电脑粘贴用）和二维码（手机扫码用），并装上管理命令 `pocketdesk-relay`。

国内服务器连 GitHub 慢、下载失败时，可以用 `--mirror <加速前缀>`，下载失败也会自动改为从源码编译。

### 选项

| 选项 | 默认 | 说明 |
|---|---|---|
| `--address <IP>` | 自动检测 | 手机、电脑访问这台服务器用的公网 IP（IPv4 或 IPv6，暂不支持域名） |
| `--control-port <端口>` | 50080 | 控制服务，TCP |
| `--relay-port <端口>` | 50443 | 中继，TCP |
| `--stun-port <端口>` | 3478 | 打洞探测，UDP |
| `--mirror <前缀>` | 无 | 下载 GitHub 文件时加在网址前面 |

改了端口，安全组里放开的端口也要跟着改。

## 用 Docker 安装

服务器上装了 Docker 时，也可以用镜像 `ghcr.io/lifedever/pocketdesk-relay`（linux/amd64、linux/arm64）：不在系统里加服务和用户，也不用在服务器上编译。在一个空目录里：

```bash
curl -fsSLO https://www.lifedever.com/PocketDesk/relay/docker-compose.yml   # 就是 docker/docker-compose.yml
docker compose up -d
docker exec pocketdesk-relay pocketdesk-relay info      # 等中继启动完成，显示服务器信息和二维码
```

不用 docker compose：

```bash
docker run -d --name pocketdesk-relay --restart unless-stopped --network host \
  -v pocketdesk-relay:/data ghcr.io/lifedever/pocketdesk-relay
docker exec pocketdesk-relay pocketdesk-relay info
```

`info` 会等中继启动完成（第一次要检测公网 IP、生成证书，几秒钟）再显示，所以可以紧跟在启动命令后面用 `&&` 接上；不加 `-it` 在脚本里也能用。

- 用服务器自己的网络（`network_mode: host` / `--network host`）：打洞探测要看到真实地址，IPv6 也要
- 环境变量（都可以不写，写了每次启动都按它）：`PD_ADDRESS`（公网 IP，默认自动检测；写了就不能用 `address` 命令改）、`PD_CONTROL_PORT`、`PD_RELAY_PORT`、`PD_STUN_PORT`
- 管理命令和上面一样，前面换成 `docker exec -it pocketdesk-relay`：`… pocketdesk-relay status`、`info`、`devices`、`address [IP]`、`restart`；日志 `docker logs -f pocketdesk-relay`
- 配置、证书、钥匙、设备登记都在数据卷 `pocketdesk-relay`（容器里的 `/data`），删容器重建、更新镜像后服务器信息不变
- 更新：`docker compose pull && docker compose up -d`
- 卸载：`docker compose down`（或 `docker rm -f pocketdesk-relay`）保留数据；彻底删除再 `docker volume rm pocketdesk-relay && docker rmi ghcr.io/lifedever/pocketdesk-relay`

镜像由这个仓库的 GitHub Actions 从 `docker/Dockerfile` 构建（`.github/workflows/relay-image.yml`），两个程序从源码编译，不改代码。

## 加到 PocketDesk

- **电脑**：PocketDesk 主界面 › 中继 › 添加中继，粘贴服务器信息（剪贴板里有的话打开就填好了）。配对过的手机下次连上这台电脑时会自动拿到
- **手机**（不在电脑旁时）：设置 › 中继 › 添加中继，扫二维码或粘贴

## 常用命令

```bash
sudo pocketdesk-relay status      # 运行状态、地址、端口、设备数
sudo pocketdesk-relay info        # 服务器信息和二维码
sudo pocketdesk-relay devices     # 加入的设备
sudo pocketdesk-relay address     # 当前地址和这台机器可用的地址（公网 IPv4、公网 IPv6、局域网）
sudo pocketdesk-relay address <IP>   # 换成这个地址（服务器信息会变；换回用过的地址时服务器信息和原来一样）
sudo pocketdesk-relay logs [-f]   # 最近的日志（-f 持续显示）
sudo pocketdesk-relay restart     # 重启
sudo pocketdesk-relay update      # 更新到官网上的最新版本（钥匙、设备、服务器信息都不变）
sudo pocketdesk-relay install --control-port <端口>   # 改端口后重新安装
pocketdesk-relay help             # 全部命令和选项
```

换了公网 IP 要运行 `sudo pocketdesk-relay address <新 IP>`，之后电脑、手机上要删掉这个中继再重新添加。重新安装时如果上次用的是公网 IPv4，会重新检测一次，变了会问要不要换（默认不换）；上次用的是 IPv6、局域网地址，这台机器上没有了会提示。

在家里的网络（路由器后面）当中继：检测到的公网 IPv4 要在路由器上把三个端口映射到这台机器，而且宽带要有真正的公网 IPv4；这台机器有公网 IPv6 时，用 `address` 换成它、在路由器的 IPv6 防火墙里放行三个端口通常更省事。只在同一个局域网里测试可以用局域网地址，但同一个局域网里 PocketDesk 直接连电脑，不经过中继。

2026-12-06 以前装的服务器没有 `pocketdesk-relay` 命令，重新运行一次安装命令就有了（服务名、程序名会自动改成新的，服务器信息不变）。

## 卸载

```bash
sudo pocketdesk-relay uninstall           # 删程序、服务、pocketdesk-relay 命令、安装时在 ufw / firewalld 里放开的端口；保留配置和数据
sudo pocketdesk-relay uninstall --purge   # 彻底删除：再删配置、数据、系统用户 pocketdesk-relay，服务器上不留文件；原来的服务器信息作废
```

`--purge` 会先确认，脚本里调用时加 `-y`。只卸载、保留了数据，之后要彻底删除：

```bash
curl -fsSL https://www.lifedever.com/PocketDesk/relay/install.sh | sudo bash -s uninstall --purge
```

要自己处理的：云服务器安全组里放开的三个端口；安装时如果顺带装了 `qrencode`，不用了用系统的包管理器卸载。安装前就已在防火墙里放开的端口不会被删。

## 装了什么

| 位置 | 内容 |
|---|---|
| `/opt/pocketdesk-relay/bin/` | 两个程序：`control-server`（控制服务）、`relay-server`（中继），来源见「致谢与许可」 |
| `/usr/local/bin/pocketdesk-relay` | 管理命令（就是这个 `install.sh`）；`sudo` 找不到 `/usr/local/bin` 的系统（CentOS 这类）另有 `/usr/bin/pocketdesk-relay` 链接 |
| `/etc/pocketdesk-relay/` | 配置、管理钥匙（只有 root 能读） |
| `/var/lib/pocketdesk-relay/` | 设备登记数据库、控制服务和中继的密钥、两者共用的自签证书（10 年） |
| systemd 服务 | `pocketdesk-relay-control`（控制服务）、`pocketdesk-relay`（中继），以专用用户 `pocketdesk-relay` 运行，开机自启、退出自动重启。日志：`sudo pocketdesk-relay logs` |

## 安全

- 服务器信息里带着**管理钥匙**（`admin`）：拿到它的人能管理这个中继（加入、移除设备）。只发给自己；泄露了就 `sudo pocketdesk-relay uninstall --purge` 后重装换一把
- 电脑用管理钥匙给每台手机单独开一把**入网钥匙**，手机拿到的只有它自己的那把；在电脑上移除一台手机时，它登记的设备一并删掉、钥匙作废。电脑「中继」页能看到加入的设备，认不出的可以移除
- 加进来的设备之间只放行 PocketDesk 的两个端口（7690 配对、7691 远程控制），连上之后还要过 PocketDesk 自己的配对和加密，只拿到入网钥匙控制不了电脑
- 控制服务走 https，用自签证书（名字里是公网 IP），服务器信息里的 `tls` 是它的指纹；`pin` 是控制服务的 Noise 公钥。PocketDesk 两样都核对，别人冒充不了这台服务器
- 中继和控制服务共用那张证书，PocketDesk 按指纹核对；只给在这台服务器上登记过的设备转发
- 画面、键盘鼠标、文件在 PocketDesk 两端之间端到端加密，经服务器转发时服务器也看不到内容
- 终端里的二维码是给手机扫的短版：不带 `pin`，手机扫码后经按 `tls` 指纹核对过的 https 向服务器取，效果一样

## 从 2026-12-06 以前的版本升级

重新运行安装命令：控制服务改成 https、生成管理钥匙，原来所有设备共用的那把入网钥匙作废（已经加入的设备照常可用）。新的服务器信息在电脑上「添加中继」里粘贴一次，手机下次连上电脑时自动换成新的

## 原理

一套中继服务有两部分，用户看不到区别：

- **控制服务**：登记设备、告诉设备彼此的地址，帮它们打洞直连
- **中继**：打不通直连时转发加密后的数据；同时提供 STUN，帮设备探测自己的公网地址

电脑同时连着它绑定的所有中继；手机同一时间只用一个。家里宽带和手机流量多数都有公网 IPv6，通常能直连，画面不经过服务器。

## 致谢与许可

中继服务直接使用这两个开源项目发布的版本，没有改动它们的代码（Docker 镜像里的许可原文在 `/usr/share/licenses/pocketdesk-relay/`）：

- [Headscale](https://github.com/juanfont/headscale)（BSD-3-Clause）：控制服务
- [Tailscale](https://github.com/tailscale/tailscale) 的 derper（BSD-3-Clause）：中继

这个目录里的脚本和 Docker 文件按 MIT 许可开源，见 [LICENSE](LICENSE)。
