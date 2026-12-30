<div align="center">

# 🛡️ easy_Caddy

**单文件 Bash 脚本：交互菜单 + `ecaddy` 命令，管理 Caddy 反向代理与 HTTPS 证书**

反代向导 · 静态网站和跳转 · 证书申请 / 删除 / 续签 · 复制同步 · 日志轮转 · 依赖账本 · 事务式配置编辑

[⚡ 快速开始](#-快速开始) · [🧭 两个域名](#-先弄清两个地址) · [📋 主菜单](#-主菜单) · [⌨️ ecaddy 命令](#️-ecaddy-命令) · [🔀 反向代理](#-反向代理) · [📁 静态网站和跳转](#-静态网站和跳转菜单-19) · [🔐 证书](#-证书管理菜单-5) · [✏️ 编辑 Caddyfile](#️-编辑-caddyfile菜单-9) · [📦 依赖](#-依赖账本与卸载菜单-11--15) · [📜 日志](#-日志与轮转菜单-8--12) · [🩺 体检、备份与撤销](#-体检备份与撤销菜单-16--17--18) · [⏪ 回退](#-回退与停止) · [🧪 测试](#-开发与测试)

</div>

---

## ⚡ 快速开始

```bash
curl -o easyCaddy.sh https://raw.githubusercontent.com/duya07/easy_Caddy/refs/heads/main/easyCaddy.sh && chmod +x easyCaddy.sh && sudo bash ./easyCaddy.sh
```

第一次以 root 运行后，脚本会把自己安装为 **`/usr/local/bin/ecaddy`**，以后直接：

```bash
sudo ecaddy                               # 打开交互菜单
sudo ecaddy add app.example.com 3000      # 一条命令加反代
ecaddy -h                                 # 查看全部命令
```

`ecaddy` 不占用、也不修改原本的 `caddy` 命令。

| 项 | 说明 |
| --- | --- |
| 🐧 **系统** | Debian / Ubuntu（APT + systemd） |
| 🔑 **权限** | 除查看帮助和版本外都需要 root |
| 📄 **形态** | 只有这一个 `.sh` 文件；**使用时不需要 Python**（Python 只用于开发测试） |

> 仓库另附菜单风格相近的 nginx 版本（`easy_nginx.sh`，见[文末](#-附带nginx-版easy_nginxsh)）。

## 🧭 先弄清两个地址

反向代理只涉及两个地址，脚本里的所有提示都用这两个名字：

```
访问者浏览器 ──▶ https://你的域名 ──(Caddy)──▶ 后端
                 app.example.com              127.0.0.1:3000
```

| 名称 | 是什么 | 怎么填 |
| --- | --- | --- |
| **你的域名** | 访问者在浏览器里输入的地址；Caddy 自动为它申请 HTTPS 证书 | 只写域名：`app.example.com`。必须已解析（A/AAAA 记录）到这台服务器 |
| **后端** | 真正提供内容的服务，也就是“被反代”的那一方 | 本机服务填端口 `3000`；其他机器填 `192.168.1.10:8080`；其他网站填 `https://example.org` |

填错位置时脚本会说明原因，不会悄悄猜，例如：

- 在“你的域名”里写了端口 → “你的域名不需要带端口（Caddy 自动使用 80/443），后端端口在下一步填。”
- 在“你的域名”里写了纯数字 → 提示这里填域名、端口在下一步。
- `http://`、`https://` 前缀和末尾 `/` 会自动去掉；后端带路径（如 `https://example.org/app`）会被拒绝，因为 [Caddy 的 `reverse_proxy` 上游地址不能带路径](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy#upstream-addresses)。

## 📋 主菜单

```
  Caddy ● 运行中   反代 2   静态/跳转 1   脚本版本：1.2.1

  站点
     1  添加反向代理        你的域名 → 本机端口或其他网址
     2  管理站点            查看后端、设置密码、查看日志
     3  更换反代后端        证书和续签设置不变
     4  删除反向代理        可选保留或删除证书
    19  静态网站和跳转      打开目录里的文件 / 跳到别的网址

  证书
     5  证书管理            申请 / 删除 / 续签 / 复制

  Caddy 服务
     6  服务状态
     7  重启 Caddy          所有站点会短暂中断
     8  查看日志
     9  编辑 Caddyfile      检查通过后生效

  检查与恢复
    16  体检                只检查，不改动
    17  备份与恢复          备份配置，不含 Caddy 证书库
    18  撤销上次改动        如果连证书一起删了，就无法撤销

  安装与维护
    10  安装 Caddy          官方 APT 源
    11  检查并安装依赖      只安装缺少的软件包
    12  设置日志轮转        定期归档证书复制日志
    13  检查并更新脚本      确认后更新，不改配置和证书
    14  卸载 Caddy          停用站点，删除配置和证书
    15  卸载依赖            默认只卸载脚本安装并记录的包

     0  退出
```

- 常用的反代操作放在最前面；危险操作（卸载）放在最后并标红，执行前需要输入 `yes` 确认。
- 排版跟随终端宽度。窄窗口（不到 60 列，如手机 SSH）里首页改为两列，只显示编号和名称，编号不变。
- 添加或修改反代时，会列出这台服务器上正在使用的端口，方便对照；不会自动填写。
- 交互终端会翻页清屏，结果停留到按回车返回；非交互输入/输出不清屏、不暂停。非 TTY、设置了 `NO_COLOR` 或 `TERM=dumb` 时不输出颜色码。

## ⌨️ ecaddy 命令

完整说明以 `ecaddy -h` 和 `ecaddy <命令> -h` 为准，这里是速查：

| 命令 | 作用 |
| --- | --- |
| `ecaddy` | 打开交互菜单 |
| `ecaddy add <你的域名> <后端>` | 添加反代 |
| `ecaddy edit <你的域名> <新后端>` | 只换后端，证书与续签设置不变 |
| `ecaddy rm <你的域名> [--keep-cert\|--delete-cert] [-y]` | 删除反代、静态网站或跳转，可保留或一起删除证书 |
| `ecaddy static <你的域名> <目录>` | 打开这个目录里的文件；已经添加过就更换目录 |
| `ecaddy redirect <你的域名> <网址>` | 访问时跳到这个网址；已经添加过就更换网址 |
| `ecaddy adopt [你的域名]` | 把 Caddyfile 里手写的反代交给脚本管理；不写域名时只列出 |
| `ecaddy ls` | 列出反代、静态网站和跳转、仅证书域名、Caddyfile 里手写的反代 |
| `ecaddy info <你的域名>` | 一个站点的后端（或目录、网址）、证书、复制和密码状态 |
| `ecaddy auth <你的域名> [--user <用户名>] [--off]` | 给网站加访问密码，或取消 |
| `ecaddy undo [-y]` | 撤销最近一次添加、修改、接管、删除站点或密码改动 |
| `ecaddy doctor` | 体检：只检查，不改动，说明哪里有问题、怎么处理 |
| `ecaddy backup [文件]` | 备份配置和设置（不含证书） |
| `ecaddy restore <备份文件> [-y]` | 从备份恢复，失败时退回原样 |
| `ecaddy cert ls` | 证书列表（有效期、续签方式、复制状态） |
| `ecaddy cert add <域名> [--days N\|--no-renew]` | 只申请证书，不配反代 |
| `ecaddy cert rm <域名> [-y]` | 删除证书（申请错了或不再需要） |
| `ecaddy cert renew <域名> --days N\|--off` | 修改自动续签 |
| `ecaddy cert wait\|dir\|copy\|uncopy\|sync\|log\|info` | 等待签发、复制给其他程序、日志、技术详情 |
| `ecaddy status` / `restart` / `reload` / `check` | 服务状态 / 重启 / 重新加载（不中断）/ 只校验 Caddyfile |
| `ecaddy logs [-n 行数] [-f]` | Caddy 服务日志 |
| `ecaddy caddyfile` | 用编辑器修改 Caddyfile（先校验再生效） |
| `ecaddy install` / `update [--check]` / `version` | 安装 Caddy / 更新脚本 / 版本 |

```bash
sudo ecaddy add app.example.com 3000                 # 本机 3000 端口
sudo ecaddy add nas.example.com 192.168.1.10:5000    # 局域网另一台机器
sudo ecaddy add mirror.example.com https://example.org
sudo ecaddy edit app.example.com 3001
sudo ecaddy static www.example.com /var/www/site      # 静态网站
sudo ecaddy redirect old.example.com https://new.example.com
sudo ecaddy rm old.example.com --delete-cert -y
sudo ecaddy cert rm typo.exmaple.com
```

- **退出码**：`0` 成功；`1` 操作失败；`2` 命令或参数写错。适合写进脚本。
- `-y` / `--yes` 跳过确认；`-h` 可以放在任何位置。
- 命令打错时会提示最接近的命令，只提示、不执行。
- **安装规则**：以 root 运行脚本时，若 `/usr/local/bin/ecaddy` 不存在，或已有的是本项目更旧的版本，就复制过去；**同名的其他程序不会被覆盖**。后台证书任务的快照不会触发安装。
- 旧参数继续可用：`--version`、`--check-update`、`--update`、`--sync-certificates [域名]`、`--certificate-maintenance`。

## 🔀 反向代理

### 添加（菜单 1 / `ecaddy add`）

向导分两步：先填**你的域名**，再填**后端**；提交前显示“请核对以下地址”和完整映射，例如 `https://app.example.com → http://127.0.0.1:3000`，并检查本机端口是否有服务在监听、DNS 是否已解析到本机（只提示，不阻止）。按回车确认后才写入，输入 `n` 不做任何改动。

- 域名已经有反代 → 询问是否改成新后端（命令行会提示改用 `ecaddy edit`）。
- 域名之前**单独申请过证书**（菜单 5 → 3 或 `ecaddy cert add`）→ 直接把那个“仅证书”站点改成反代，**沿用已有证书和续签设置**。旧版本在这种情况下会报“已存在域名”而无法添加。
- 域名已经是静态网站或跳转 → 请先删除它再添加。
- 域名是 Caddyfile 里手写的站点 → 拒绝改动，可以先[接管](#接管手写站点菜单-2-输入-m--ecaddy-adopt)，或用菜单 9 手动编辑。
- 要把证书给其他程序用，添加完再到菜单 `5 → 7` 开启复制。已经开启过复制的域名不受影响。
- 证书没签发下来时，等待页会直接说明原因和下一步，例如“域名还没有解析”。

### 查看 / 修改 / 删除（菜单 2 / 3 / 4）

- **查看**：脚本添加的反代按编号列出（含后端是否在线）；只申请了证书的域名单独一栏；Caddyfile 里手写或 `import` 进来的反代只读展示。
- **站点页**：在查看列表里输入编号，可以在一页里换后端、设置访问密码、设置续签和复制、看日志、删除站点。命令行用 `ecaddy info <你的域名>` 看同样的状态。
- **修改**：选编号或输入域名，只换后端那一处，确认后生效；站点里的其他内容（证书设置、访问密码、你手写的指令）都不变。反代那几行被手动改过时，脚本不会自动改，请用 `ecaddy caddyfile`。
- **登记和 Caddyfile 对不上**（例如手动卸载过 Caddy）：删除时只清掉登记，修改时按新后端重新加上。
- **删除**：选一次就执行，不再二次确认；回车或其他输入都算取消。
  - **只删反代**：证书文件留着。设置过自动续签的域名会变回“仅证书”站点并继续续签；没设置过的不再续签。
  - **连证书一起删**：同 `ecaddy cert rm`，见下文。
  - 站点里有手写的内容时，确认前会提醒：删除时会一起删掉。

### 接管手写站点（菜单 2 输入 m / `ecaddy adopt`）

Caddyfile 里手写的反代，接管后就能用脚本改后端、设密码、删除。

```bash
sudo ecaddy adopt                    # 只列出哪些能接管，不改动
sudo ecaddy adopt app.example.com    # 确认后接管
```

- 能接管的：一个站点只有一个域名，里面只有一处简单的反代，例如 `reverse_proxy localhost:3000`。
- 最多只改反代那一行（补上 `http://`），块里的其他内容一个字都不动。可以用 `ecaddy undo` 撤销。
- 后端是其他地址的，只有写法和脚本生成的一样时才能接管，否则会改变发给后端的 Host。
- 不能接管的会列出原因。

### 访问密码（站点页 2 / `ecaddy auth`）

反代和静态网站可以用，跳转不支持。
打开网站时要先输入用户名和密码。手机 App 或 API 直接访问的网站不适合用，它们可能会连不上。

```bash
sudo ecaddy auth app.example.com                        # 按提示输入，密码不显示
sudo ecaddy auth app.example.com --user me < 密码文件   # 脚本里用，从标准输入读一行
sudo ecaddy auth app.example.com --off                  # 取消
```

- 密码 8 位以上、最多 72 字节，只保存 bcrypt 哈希，写在 Caddyfile 该站点的标记段里；密码本身不会出现在命令行、日志或临时文件里，也不会转给后端。
- 改后端、换目录、开关续签和后台维护都会保留密码；删除站点时一起去掉。
- 站点里已经有手写的 `basic_auth` 或 `forward_auth` 时，脚本不会改它。

> **写入是事务式的**：先生成候选配置并 `caddy validate`，再保存并 `systemctl reload caddy`；失败时恢复原文件。删除只动目标站点，共享地址或边界不清的站点需手动处理。登记文件 `/root/caddy_reverse_proxies.txt`（每行 `域名 -> 后端`）格式与旧版兼容。

<details>
<summary>⚠️ <b>已知限制（反代其他网站时）</b></summary>

- 目标页面里写死的绝对链接、JS 里写死的域名不会被改写（Caddy 没有 nginx `sub_filter` 那类响应体改写能力），站内跳转或静态资源可能仍指向原站。
- 目标站点可能有 WAF / Cloudflare 反爬 / 地域限制，可能出现 403 或验证码。
- 后端是其他网址时，脚本生成 `header_up Host {upstream_hostport}`，把 Host 改为后端主机名（[Caddy 文档 HTTPS 一节](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy#https)建议的写法；Caddy 2.11 起对 HTTPS 上游默认如此）。后端依赖原始域名时需自行调整。

</details>

## 📁 静态网站和跳转（菜单 19）

```bash
sudo ecaddy static www.example.com /var/www/site                # 打开目录里的文件
sudo ecaddy redirect old.example.com https://new.example.com    # 跳到别的网址
```

再执行一次就是更换目录或网址。删除、证书、撤销的用法和反代一样，也可以在菜单 19 里选编号操作。

**静态网站**

- 目录要写完整路径。建议放在 `/var/www/<域名>`。
- 系统目录、整个家目录、`/tmp`，以及 Caddy 没有权限读取的目录会被拒绝。脚本不会改目录权限。
- `.` 开头的文件和目录（`.git`、`.env` 等）一律显示 404，`/.well-known/` 除外；不显示文件列表。
- 目录里的链接会照常打开。有链接指到目录外时，添加前会提醒。
- 目录可以是链接（例如 `current` 指向某个版本），切换链接后立即生效。

**跳转**

- 网址只写到域名时，保留访问的路径：`/a` 跳到 `https://new.example.com/a`。写了路径，就都跳到那个地址。
- 用的是临时跳转（302），填错了改过来就好，浏览器不会一直记着。

这两类站点只写在 Caddyfile 里，由一对 `# easy-caddy-site-…` 标记行圈出，不写进反代登记文件。标记里的内容被手动改过后，脚本只显示和删除，不会自动改。

## 🔐 证书管理（菜单 5）

给反代的域名 Caddy 会[自动申请和续签证书](https://caddyserver.com/docs/automatic-https)，一般不用手动处理。前提是：域名解析到本机、公网能访问本机的 80/443 端口、Caddy 数据目录可写。证书菜单用于“只要证书”“删掉申请错的证书”“改续签”“复制给其他程序”。

| 编号 | 操作 | 命令行 |
| --- | --- | --- |
| `1` | 证书列表：签发状态、起止日期、续签方式、复制结果；选编号看详情 | `ecaddy cert ls` |
| `2` | 留在页面等待签发结果，每 3 秒刷新 | `ecaddy cert wait <域名>` |
| `3` | 只申请证书，不配置反代 | `ecaddy cert add <域名>` |
| `4` | **删除证书** | `ecaddy cert rm <域名>` |
| `5` | 开启 / 关闭自动续签，设置到期前多少天续签 | `ecaddy cert renew` |
| `6` | 设置复制目录 | `ecaddy cert dir <父目录>` |
| `7` / `8` | 开启 / 取消某个域名的证书复制 | `ecaddy cert copy` / `uncopy` |
| `9` | 立即复制一次 | `ecaddy cert sync [域名]` |
| `10` | 查看域名的申请 / 复制记录 | `ecaddy cert log <域名>` |
| `11` | 技术详情：Caddy 存储位置、issuer 目录、证书路径与原始日期 | `ecaddy cert info` |

### 🗑️ 删除证书

申请错了域名（比如拼错）时，用菜单 `5 → 4` 或 `ecaddy cert rm <域名>`。执行前会列出要清理的内容，确认后一起删除：

1. Caddyfile 里“仅申请证书”的占位站点（Caddy 不再为它申请或续签）；
2. 脚本保存的续签设置和固定证书副本（`easy-caddy-fixed/<域名>/`）；
3. Caddy 存储里的证书文件：`<storage>/certificates/<issuer>/<域名>/`；
4. 复制登记（已复制出去的文件保留不动）。

注意：

- 域名**还有反代在用**时，单删证书没有意义（Caddy 会立刻重新申请），脚本会询问是否连反代一起删。
- 手写在 Caddyfile 里的站点不会被改动。
- Caddy 在 reload 时会沿用内存里的证书，[只有重启进程才会清掉](https://caddy.community/t/renew-on-demand-tls-certificates-in-caddy/24550/4)；删除后如需彻底清掉，执行一次 `ecaddy restart`。
- Let’s Encrypt 对[同一组域名 7 天内最多签发 5 张证书](https://letsencrypt.org/docs/rate-limits/)，撤销也不会恢复额度，不要反复删了重申。

### 🆕 单独申请与自动续签

菜单 `5 → 3` 或 `ecaddy cert add <域名>`：为新域名建立一个仅用于签发的 HTTPS 站点（其他请求返回 404），以后给这个域名加反代时会直接沿用。已有可安全编辑的站点保留原内容，只加续签设置。通配符、DNS 验证和复杂 TLS 配置请用菜单 9 手动编辑。

- **开启续签**：提前 `1–365` 天（默认 30）。首次签发前使用 Caddy 默认窗口；拿到证书后按实际有效期换算成 [`renewal_window_ratio`](https://caddyserver.com/docs/caddyfile/directives/tls)，有效期变化时重新换算。CA 的 ARI 建议可能让续签更早，这是目标窗口，不承诺固定时刻。
- **关闭续签**（`--no-renew` / `--off`）：已有证书立即改为固定证书；首次尚未签发时等后台任务拿到证书后再切换，显示“已关闭”才表示完成。固定副本保存在 Caddyfile 同目录的 `easy-caddy-fixed/<域名>/.pair.*/`。到期不会自动重开申请。
- **兼容性**：实测 Caddy `2.11.7` 支持该续签窗口设置，`2.10.2` 不支持；脚本先检查，不支持时说明原因并保留原配置。

### 📤 复制证书给其他程序

例如复制目录设为 `/root/cert`，域名 `example.com` 的证书就在 `/root/cert/example.com/fullchain.pem` 与 `privkey.pem`（不要把域名再写进父目录）。

- 用菜单 `5 → 7` 或 `ecaddy cert copy <域名>` 开启。选了域名就会开启，还没设置过复制目录时才问目录。
- 只有菜单 `5 → 8`、`ecaddy cert uncopy` 或删除证书会取消复制；添加、修改反代和重新申请证书都不会。
- 开启后安装 root 拥有的快照 `/usr/local/lib/easy-caddy/easyCaddy.sh` 与 `easy-caddy-cert-sync.service`/`.timer`（每分钟一次），证书签发或续签后自动更新副本；退出脚本、重启机器都不影响。
- 取消复制不删除已复制的文件，也不改变续签设置；停止 timer 不等于停止 Caddy 自己的续签。

<details>
<summary>证书选择、覆盖保护与 storage 目录定位</summary>

**证书选择**

- 只复制已登记域名中有效、SAN 匹配且公私钥匹配的 leaf/fullchain。
- 多个 issuer 时先过滤坏候选，再按 notAfter → notBefore → 路径字节序选取（不一定是 Caddy 当前连接选中的那张）。
- 内部 CA / staging 证书会显示 issuer，存在不代表公网信任。

**覆盖保护**

- 保留原 PEM 链顺序；新目录 `0700`、文件 `0600`，既有目录属性保留、不放宽私钥权限。
- 先在同一文件系统暂存并重新验证整对证书/key，再替换域名目录。
- 坏证书、key 不匹配、过期、源轮换或写入失败时保留旧的正确副本并报错；旧目标损坏、半对、symlink、危险硬链接或不受 root 控制时拒绝覆盖。
- 复制目录须为受控绝对路径，不得与 Caddy storage、配置、登记、worker 或系统单元重叠。
- 复制功能不会移动、删除或导出 storage 里的 ACME 账户 / CA 私钥（只有“删除证书”会删除对应域名的证书目录）。

**storage 目录定位**

- 运行中的 Caddy 按进程环境解析（默认 `$XDG_DATA_HOME/caddy`，未设置时 `$HOME/.local/share/caddy`；官方 Debian 包的服务通常是 `/var/lib/caddy/.local/share/caddy`）。全局 `storage file_system` 的 root 用 `caddy adapt` 的 JSON 解析，支持服务进程环境里的 `{$VAR}` / `import` / `{env.VAR}`。
- 服务停止时，主配置含 `{$VAR}` 或 `import` 会拒绝解析；相对 root、存在 `EnvironmentFile` 时也不猜测。
- 未解析的占位符、未知 storage module、TLS automation policy 的 storage 覆盖都会明确报错，不扫描猜测的目录。

</details>

### 🔧 手动同步与排障

```bash
sudo ecaddy cert sync                     # 等同 --sync-certificates
sudo ecaddy cert sync example.com
sudo ecaddy cert ls                       # 没签发的域名会写明原因
sudo ecaddy cert log example.com          # 只看这个域名的记录
sudo ecaddy logs -n 100                   # Caddy 原始日志
sudo systemctl status easy-caddy-cert-sync.timer
sudo journalctl -u easy-caddy-cert-sync.service -n 100 --no-pager
```

失败原因取自 Caddy 最近 3000 行日志。显示“正在等待签发”而没有原因，表示日志里还没有这个域名的失败记录。

状态文件在 `/etc/easy-caddy/certificates/`：`export-directory`、`export-domains`、`automation/<域名>`、`sync.log`（目录 `0700`、文件 `0600`，修改经 flock 串行化）。后台任务每分钟检查一次，但“副本已是最新”“还在等待签发”这类状态没变化时不会重复写进 `sync.log`。

## ✏️ 编辑 Caddyfile（菜单 9）

`ecaddy caddyfile` 同效。先在 Caddyfile 同目录创建唯一 `.manual-backup.<时间>.<随机后缀>` 备份，在 `0700` 工作目录编辑候选；保存后先用 Caddy 检查（检查时不会建日志文件，免得 Caddy 之后打不开），再持配置锁核对原文件没被外部改动，通过后保持原 owner/mode 提交并 reload。

- 编辑器取 `VISUAL` → `EDITOR` → 已安装的 nano/vi；允许 `vim -f` 这类简单参数，拒绝需要 shell 展开的值。未修改时不 validate/reload。
- reload 失败会恢复原件并重新加载，恢复失败单独报告，草稿与日志位置会打印出来。
- 手写的站点不进入脚本的反代登记，脚本也不会去改它们。

**回滚手动编辑**（路径换成实际打印的备份；走同一套校验与冲突保护）：

```bash
sudo bash -s -- '/etc/caddy/Caddyfile.manual-backup.实际时间.实际后缀' <<'BASH'
source /usr/local/bin/ecaddy
apply_manual_caddyfile "$1"
BASH
```

## 🔄 脚本版本与更新（菜单 13）

当前版本 **1.2.1**。平常运行不联网检查；需要时用菜单 `13` 或：

```bash
ecaddy version              # 只显示版本，不联网
sudo ecaddy update --check  # 只检查
sudo ecaddy update          # 检查后询问，确认才更新
```

- 更新源固定为本仓库 `main` 分支的 `easyCaddy.sh`。先下载到临时文件，检查脚本标识、唯一版本号和 Bash 语法，候选不会被执行；同版本不覆盖，不降级。
- 确认后先保存唯一备份再原子替换：更新 `ecaddy` 时备份放在 `/usr/local/lib/easy-caddy/backups/`（避免在 PATH 里多出一个可执行文件）；更新下载的 `easyCaddy.sh` 时备份在它旁边。之后以 root 运行新脚本，`ecaddy` 会自动更新。
- 只替换脚本，不改反代、证书、依赖或 Caddy 本身。后台证书任务用的脚本副本会一起更新；没更新成功时会提示，不影响使用。

## 📦 依赖账本与卸载（菜单 11 / 15）

证书与日志功能需要 `jq`、OpenSSL、`flock`（util-linux）、GNU coreutils/findutils、logrotate 等。菜单 11 显示已安装/缺失状态，只安装缺失项；缺依赖时证书菜单会明确报错，不在后台装软件。

- **账本**（`/var/lib/easy-caddy/dependencies/installed-packages`）只记录本脚本安装前不存在、安装后实际存在的包；重复执行不会把已有包认领为自己装的。
- **菜单 15 卸载**默认只移除账本里的包；执行前展示 APT 模拟的移除清单并确认，清单外的连带移除会被拒绝；不运行 `autoremove`，不动 Caddy 和系统基础包。

## 📜 日志与轮转（菜单 8 / 12）

菜单 8 查看 Caddy 与证书任务的 journal、同步日志和按域名日志，每次最多最近 200 行。按域名查看时只匹配完整域名，`example.com` 不会混入 `app.example.com`。命令行用 `ecaddy logs [-n 行数] [-f]`。

菜单 12 为 `/etc/easy-caddy/certificates/sync.log` 设置 **daily / weekly / monthly** 轮转：保留 14 份、超过 10 MiB 提前轮转、旧文件压缩，由 `easy-caddy-logrotate.timer` 每小时检查；配置先经 `logrotate --debug` 校验。只轮转 sync.log，不改系统 journald。

## 🩺 体检、备份与撤销（菜单 16 / 17 / 18）

**体检**（`ecaddy doctor`）检查 Caddy 是否在运行、Caddyfile、登记、80/443 端口、域名解析、后端、网站目录、证书、证书复制和后台任务。它不改动任何东西。

- `✓` 正常；`!` 有问题，下一行写着怎么处理；`—` 没有检查，或在这台机器上判断不了。
- 有 `!` 时退出码为 `1`，否则为 `0`。外网能不能连进来，要从别的网络试。

**备份与恢复**

```bash
sudo ecaddy backup                                       # 存到 /root/easy-caddy-backup-<时间>.tar.gz
sudo ecaddy restore /root/easy-caddy-backup-<时间>.tar.gz
```

- 备份包含 `/etc/caddy`、`/etc/easy-caddy` 和反代登记，不含 Caddy 申请的证书，也不含静态网站的文件。里面可能有密码哈希或私钥，不要发给别人。
- 恢复前先检查备份是否完整，再把现在的配置另外备份一份。校验、重新加载失败或中途按 Ctrl-C，都会退回原样。
- `/etc/caddy` 里多出来的文件会保留；登记、续签和复制设置以备份为准。
- 包里的 sha256 只用来发现文件损坏，不能证明备份没被人动过手脚。只恢复自己保存的备份。
- 换服务器或重装后：先 `ecaddy install`，再恢复。没有证书的域名会自动重新申请。

**撤销**（`ecaddy undo`）只能撤最近一次：添加、修改、接管、只删站点，或设置、取消访问密码。之后配置又有变化（包括后台续签维护改过 Caddyfile）就不能自动撤销；连证书一起删的不能撤销。

## ⏪ 回退与停止

- **停止证书复制 / 维护任务**：`sudo systemctl disable --now easy-caddy-cert-sync.timer`。这不等于关闭 Caddy 自己的续签；要关闭某个域名的续签请用 `ecaddy cert renew <域名> --off`。彻底移除时再删除 `/etc/systemd/system/easy-caddy-cert-sync.{service,timer}` 与 `/usr/local/lib/easy-caddy/`，然后 `sudo systemctl daemon-reload`。
- **移除 ecaddy 命令**：`sudo rm /usr/local/bin/ecaddy`（不影响 Caddy 与配置；下次以 root 运行 `easyCaddy.sh` 会重新安装）。
- **删除单个反代**：菜单 4 或 `ecaddy rm`。
- **卸载 Caddy**：菜单 14，需输入 `yes`。
  - 会删除：`/etc/caddy`（含手写配置和历史备份）、Caddy 申请的全部证书、反代登记、续签和复制设置、脚本的两个后台任务。
  - 会保留：`ecaddy` 命令、已经复制出去的证书。
  - 卸载前先把配置备份到 `/root/easy-caddy-backup-<时间>.tar.gz`（不含证书）；备份不成功就不卸载。备份里可能有密码或私钥，不要发给别人。
  - 重装后恢复：`sudo ecaddy restore <备份文件>`。
  - 查看备份内容：`sudo tar -tzf <备份文件>`。包里是相对于 `/` 的路径，`MANIFEST` 记录了每个文件的 sha256。

## 🧪 开发与测试

回归测试是开发工具，运行方式见 [tests/README.md](tests/README.md)。需要 Linux、Bash、Python 3 和对应的 Caddy/nginx 二进制。`systemctl`/`journalctl` 等使用隔离模拟，配置解析走真实 `caddy validate` / `nginx -t`；**模拟结果不代表生产环境已部署**，真实 HTTPS 签发需在有公网域名的机器上验证。

## 🌿 附带：nginx 版（easy_nginx.sh）

同仓库附带的 nginx 一键管理脚本，菜单为：1 安装 Nginx、2 添加反代（本地端口 / 远程网址二级菜单）、3 删除反代、4 查看所有配置、5 修改配置、6 重启、7 卸载、8 退出。

```bash
curl -o easy_nginx.sh https://raw.githubusercontent.com/duya07/easy_Caddy/refs/heads/main/easy_nginx.sh && chmod +x easy_nginx.sh && ./easy_nginx.sh
```

nginx 版额外限制（远程上游为 `http(s)://host[:port]`，IPv6 用方括号；必须带协议前缀，不支持路径、查询串、锚点或认证信息）：

- `proxy_pass` 域名在启动 / reload 时解析一次并缓存，上游 IP 变化后需 reload。
- HTTPS 上游靠脚本生成的 `proxy_ssl_server_name on;` 发 SNI。
- nginx 默认不验证 HTTPS 上游证书（`proxy_ssl_verify` 默认 off）；需要时自行配置 `proxy_ssl_verify on` 与 `proxy_ssl_trusted_certificate`。Caddy 默认验证。
- 上文“已知限制”三条对 nginx 版同样适用。
- nginx 修改配置保留手工设置；无法确定目标代理位置时拒绝修改。

---

<div align="center">
<sub>easy_Caddy · 单文件 Bash · Caddy 反向代理管理</sub>
</div>
