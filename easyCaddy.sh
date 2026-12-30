#!/usr/bin/env bash
# EASY_CADDY_SCRIPT_ID=duya07/easy_Caddy
SCRIPT_VERSION='1.2.0'
SCRIPT_UPDATE_SOURCE_URL='https://raw.githubusercontent.com/duya07/easy_Caddy/refs/heads/main/easyCaddy.sh'

# easy_Caddy —— Caddy 反向代理与证书的交互式管理脚本（单文件）
#   交互菜单：sudo bash easyCaddy.sh        命令行：ecaddy <命令>（运行 ecaddy -h 查看）
#   反向代理：你的域名 → 本机端口 / 其他网址；证书由 Caddy 自动申请与续签
#   证书管理：单独申请、删除、续签设置、复制到其他目录
# 适用于 Debian/Ubuntu（APT + systemd）

# Bash 会在外部命令之后自己改写 COLUMNS，窗口变化后留下旧值；关掉它，COLUMNS 只代表用户传入的宽度。
if [[ "${BASH_SOURCE[0]}" = "$0" ]]; then shopt -u checkwinsize; fi

# Production ignores environment-supplied test paths. Source callers can still set paths after loading.
if [ "${EASY_CADDY_TEST_MODE:-0}" = 1 ]; then
    CADDYFILE=${CADDYFILE:-/etc/caddy/Caddyfile}
    PROXY_CONFIG_FILE=${PROXY_CONFIG_FILE:-/root/caddy_reverse_proxies.txt}
    CERT_STATE_DIR=${CERT_STATE_DIR:-/etc/easy-caddy/certificates}
    CERT_WORKER_INSTALL_DIR=${CERT_WORKER_INSTALL_DIR:-/usr/local/lib/easy-caddy}
    CERT_SYSTEMD_UNIT_DIR=${CERT_SYSTEMD_UNIT_DIR:-/etc/systemd/system}
    DEPENDENCY_STATE_DIR=${DEPENDENCY_STATE_DIR:-/var/lib/easy-caddy/dependencies}
    LOG_MANAGER_STATE_DIR=${LOG_MANAGER_STATE_DIR:-/var/lib/easy-caddy/logs}
    LOG_SYSTEMD_UNIT_DIR=${LOG_SYSTEMD_UNIT_DIR:-/etc/systemd/system}
    # 默认跟随 CERT_STATE_DIR，避免卸载测试清理到隔离目录之外
    EASY_CADDY_CONFIG_DIR=${EASY_CADDY_CONFIG_DIR:-$CERT_STATE_DIR}
    EASY_CADDY_UNDO_DIR=${EASY_CADDY_UNDO_DIR:-$(dirname -- "$CERT_STATE_DIR")/undo}
    CADDY_APT_KEYRING=${CADDY_APT_KEYRING:-/usr/share/keyrings/caddy-stable-archive-keyring.gpg}
    CADDY_APT_LIST=${CADDY_APT_LIST:-/etc/apt/sources.list.d/caddy-stable.list}
    BACKUP_OUTPUT_DIR=${BACKUP_OUTPUT_DIR:-/root}
    # 测试模式默认不安装命令；需要时显式传入 ECADDY_BIN。
    ECADDY_BIN=${ECADDY_BIN:-}
else
    CADDYFILE=/etc/caddy/Caddyfile
    PROXY_CONFIG_FILE=/root/caddy_reverse_proxies.txt
    CERT_STATE_DIR=/etc/easy-caddy/certificates
    CERT_WORKER_INSTALL_DIR=/usr/local/lib/easy-caddy
    CERT_SYSTEMD_UNIT_DIR=/etc/systemd/system
    DEPENDENCY_STATE_DIR=/var/lib/easy-caddy/dependencies
    LOG_MANAGER_STATE_DIR=/var/lib/easy-caddy/logs
    LOG_SYSTEMD_UNIT_DIR=/etc/systemd/system
    EASY_CADDY_CONFIG_DIR=/etc/easy-caddy
    EASY_CADDY_UNDO_DIR=/etc/easy-caddy/undo
    CADDY_APT_KEYRING=/usr/share/keyrings/caddy-stable-archive-keyring.gpg
    CADDY_APT_LIST=/etc/apt/sources.list.d/caddy-stable.list
    BACKUP_OUTPUT_DIR=/root
    ECADDY_BIN=/usr/local/bin/ecaddy
    unset CERT_STORAGE_DIR_OVERRIDE CADDY_SERVICE_HOME_OVERRIDE CADDY_SERVICE_XDG_DATA_HOME_OVERRIDE
fi
CADDY_CONFIG_DIR=$(dirname -- "$CADDYFILE")
BACKUP_CADDYFILE="${CADDYFILE}.bak"

#--------------------------------------------
# 检查 Caddy 是否已安装
#--------------------------------------------
function check_caddy_installed() {
    if command -v caddy >/dev/null 2>&1; then
        return 0  # 已安装
    else
        return 1  # 未安装
    fi
}

#--------------------------------------------
# 安装 Caddy（官方仓库）
#--------------------------------------------
# 密钥和源列表先下载到临时目录，完整成功后才安装到位；任何一步失败都停下并返回 1。
function install_caddy() (
    local work
    # install_caddy_failed <哪一步> [apt]：第二个参数为 apt 时，从 apt 的报错判断是不是软件源的问题
    install_caddy_failed() {
        local errors='' missing early='not valid yet|已经过期了' expired='is expired|起处于无效状态'
        ui_warn "$1，站点配置未改。"
        # 去掉颜色码后只看 E: 开头的错误行。文件 404 或仓库没有 Release 文件：软件源的问题，重试没有用
        # “not valid yet”是本机时间慢了；apt 的中文译文把它写成“已经过期(已经过期了 …)”，真过期是“已经过期(自 … 起处于无效状态)”
        # 真过期分不清是软件源停更还是本机时间快了，两种都要说
        [ "${2:-}" != apt ] ||
            errors=$(sed 's/\x1b\[[0-9;]*m//g' -- "$work/apt.err" 2>/dev/null |
                grep -E '^E:.*( 404 |[^A-Za-z]Release (file|文件))')
        missing=$(grep -m1 -vE "$early|$expired" <<< "$errors")
        if [ -n "$missing" ]; then
            ui_sub "软件源 $(install_caddy_host "$missing") 找不到所需文件。"
            ui_sub '系统可能已停止维护，或软件源换了地址。'
            ui_sub '反复重试未必有用，可换软件源或升级系统。'
        elif grep -qE "$early" <<< "$errors"; then
            ui_sub '软件源的文件还没到生效时间。'$'\n''这台服务器的时间很可能慢了。'
            ui_sub '请用 date 核对时间，校准后再安装。'
        elif [ -n "$errors" ]; then
            ui_sub "软件源 $(install_caddy_host "$errors") 的文件已过期。"
            ui_sub '请用 date 核对时间。快了就校准后再试。'
            ui_sub '如果时间没错，可能是系统版本停止维护，'$'\n''或软件源换了地址。'
        else
            ui_sub '请先看上面的报错。如果是网络问题，'$'\n''等这台服务器能正常上网后再安装。'
        fi
        return 1
    }
    # install_caddy_host <报错>：取第一个网址里的主机名，不带账号密码
    install_caddy_host() {
        local host
        host=$(grep -oE "https?://[^][:space:]/'\"”]+" <<< "$1" | head -n 1)
        host=${host#*://}
        printf '%s' "${host##*@}"
    }
    # install_caddy_apt <参数…>：运行 apt-get；报错照常显示，另存一份用来判断原因
    # 只认得中文和英文的报错，系统是其他语言时让 apt 输出英文
    install_caddy_apt() {
        local rc english=(env LC_ALL=C)
        case "${LANGUAGE:-${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}}" in zh*) english=() ;; esac
        { sudo "${english[@]}" apt-get "$@" 2>&1 1>&3 3>&- | tee -- "$work/apt.err" >&2; rc=${PIPESTATUS[0]}; } 3>&1
        return "$rc"
    }
    echo "开始安装 Caddy..."
    work=$(mktemp -d) || { install_caddy_failed '无法创建临时目录'; return 1; }
    trap 'rm -rf -- "$work"' EXIT
    install_caddy_apt update || { install_caddy_failed '更新软件包列表失败' apt; return 1; }
    install_caddy_apt install -y debian-keyring debian-archive-keyring apt-transport-https gnupg curl jq openssl util-linux ||
        { install_caddy_failed '所需工具安装失败' apt; return 1; }

    # 官方 GPG key
    curl -1sSLf -o "$work/key.asc" 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' && [ -s "$work/key.asc" ] ||
        { install_caddy_failed 'Caddy 软件源密钥下载失败'; return 1; }
    gpg --batch --yes --dearmor -o "$work/key.gpg" "$work/key.asc" </dev/null && [ -s "$work/key.gpg" ] ||
        { install_caddy_failed 'Caddy 软件源密钥转换失败'; return 1; }
    # 官方源
    curl -1sSLf -o "$work/caddy.list" 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' && [ -s "$work/caddy.list" ] ||
        { install_caddy_failed 'Caddy 软件源列表下载失败'; return 1; }
    sudo install -D -m 644 -- "$work/key.gpg" "$CADDY_APT_KEYRING" ||
        { install_caddy_failed 'Caddy 软件源密钥保存失败'; return 1; }
    sudo install -D -m 644 -- "$work/caddy.list" "$CADDY_APT_LIST" ||
        { install_caddy_failed 'Caddy 软件源列表保存失败'; return 1; }

    install_caddy_apt update || { install_caddy_failed 'Caddy 软件包列表更新失败' apt; return 1; }
    install_caddy_apt install -y caddy || { install_caddy_failed 'Caddy 软件包安装失败' apt; return 1; }
    check_caddy_installed || { install_caddy_failed '安装后找不到 caddy 命令'; return 1; }
    echo "Caddy 安装成功！"
)

#--------------------------------------------
# 检查指定端口服务是否在运行
#--------------------------------------------
function check_port_running() {
    local port=$1
    if timeout 1 bash -c "echo > /dev/tcp/127.0.0.1/$port" 2>/dev/null; then
        echo "运行中"
    else
        echo "未运行"
    fi
}

#--------------------------------------------
# 判断 upstream 是否指向本机回环地址
# 匹配 http(s)://127.0.0.1、http(s)://localhost、http(s)://[::1]，可带或不带端口
#--------------------------------------------
function upstream_is_loopback() {
    local upstream=$1
    case "$upstream" in
        http://127.0.0.1|http://127.0.0.1:*|\
        https://127.0.0.1|https://127.0.0.1:*|\
        http://localhost|http://localhost:*|\
        https://localhost|https://localhost:*|\
        http://\[::1\]|http://\[::1\]:*|\
        https://\[::1\]|https://\[::1\]:*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

#--------------------------------------------
# 从回环 upstream 中取端口号
# 未写明端口且主机名干净时，按协议给默认端口（http=80 / https=443）；
# 端口段非法或主机名解析不出来时返回空串，由调用方如实显示「端口未知」，
# 不再静默回落成 80，避免把「解析失败」显示成「127.0.0.1:80 的状态」。
#--------------------------------------------
function loopback_port() {
    local upstream=$1
    local hostport host
    hostport=${upstream#*://}

    # 明确带端口：IPv6 字面量 [addr]:8080 与普通 host:8080
    if [[ "$hostport" =~ ^\[[^]]*\]:([0-9]+)$ ]]; then
        echo "${BASH_REMATCH[1]}"
        return
    fi
    if [[ "$hostport" =~ ^([^:]+):([0-9]+)$ ]]; then
        echo "${BASH_REMATCH[2]}"
        return
    fi

    # 未写明端口：主机名必须是干净的（非空、无空白、无游离冒号；IPv6 需写成 [addr]）
    host="$hostport"
    if [ -z "$host" ] || [[ "$host" == *[[:space:]]* ]]; then
        return
    fi
    if [[ "$host" != \[*\] ]] && [[ "$host" == *:* ]]; then
        return
    fi

    case "$upstream" in
        https://*) echo 443 ;;
        *)         echo 80 ;;
    esac
}

#--------------------------------------------
# 检查远程 upstream 是否可达（带超时，探测失败不影响菜单继续使用）
# 语义说明：这里用 curl -k 探测的是「目标主机是否在线」，不校验证书有效性 ——
#           自签名证书的内网上游也能被如实报告为可达；
#           因此「可达」只代表主机与 HTTP(S) 端口能连上，不代表 Caddy 反代一定成功
#           （Caddy 对 HTTPS 上游默认严格校验证书，证书不被信任时反代仍会失败）。
#--------------------------------------------
function check_remote_upstream() {
    local upstream=$1

    # 优先用 curl：连接超时 2 秒、总超时 4 秒
    if command -v curl >/dev/null 2>&1; then
        if curl -k -s -I -o /dev/null --connect-timeout 2 --max-time 4 "$upstream" 2>/dev/null; then
            echo "可达"
        else
            echo "不可达"
        fi
        return
    fi

    # 没有 curl 时退化为 /dev/tcp 探测主机端口
    local hostport host port
    hostport=${upstream#*://}
    hostport=${hostport%%/*}
    if [[ "$hostport" =~ ^\[[^]]*\]:([0-9]+)$ ]]; then
        host=${hostport%:*}
        port="${BASH_REMATCH[1]}"
    elif [[ "$hostport" =~ ^(.+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        host="$hostport"
        case "$upstream" in
            https://*) port=443 ;;
            *)         port=80 ;;
        esac
    fi
    if timeout 2 bash -c "echo > /dev/tcp/${host}/${port}" 2>/dev/null; then
        echo "可达"
    else
        echo "不可达"
    fi
}

#--------------------------------------------
# 生成单个反向代理的 Caddyfile 块（本地端口与远程网址共用）
# 注意：{upstream_hostport} 是 Caddy 占位符，printf 的格式串用单引号包裹，
#       不会被 shell 展开或吞掉，必须原样写进 Caddyfile。
#       反代 HTTPS 上游时，Caddy v2.11.0 起会自动把 Host 设为 {upstream_hostport}，
#       而更早的版本不会，因此这里默认就写入 header_up，跨版本都正确（新版只是冗余）。
#--------------------------------------------
function build_proxy_block() {
    local domain=$1
    local upstream=$2
    if upstream_is_loopback "$upstream"; then
        printf '%s {\n    reverse_proxy %s\n}\n' "$domain" "$upstream"
    else
        printf '%s {\n    reverse_proxy %s {\n        header_up Host {upstream_hostport}\n    }\n}\n' "$domain" "$upstream"
    fi
}

#--------------------------------------------
# 校验远程网址输入（不通过时输出错误提示，通过时不输出）
# 要求：必须显式带 http:// 或 https://，且不含 path / query / fragment
#--------------------------------------------
#--------------------------------------------
# 输入仅接受单个 DNS 主机/IP 与 http(s) authority，不让输入成为配置语法。
#--------------------------------------------
function valid_proxy_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

function valid_ipv4_literal() {
    local address=$1 part
    local -a parts
    [[ "$address" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS=. read -r -a parts <<< "$address"
    for part in "${parts[@]}"; do
        [[ ${#part} -le 3 ]] && (( 10#$part <= 255 )) || return 1
    done
}

function valid_ipv6_literal() {
    local address=$1 left right group suffix
    local -a groups
    if [[ "$address" == *.* ]]; then
        suffix=${address##*:}
        valid_ipv4_literal "$suffix" || return 1
        address="${address%:*}:0:0"
    fi
    [[ "$address" =~ ^[[:xdigit:]:]+$ && "$address" == *:* ]] || return 1
    if [[ "$address" == *::* ]]; then
        left=${address%%::*}
        right=${address#*::}
        [[ "$right" != *::* && "$left" != *: && "$right" != :* ]] || return 1
        address="${left}${left:+:}${right}"
        if [ -z "$address" ]; then return 0; fi
        IFS=: read -r -a groups <<< "$address"
        [ "${#groups[@]}" -lt 8 ] || return 1
    else
        [[ "$address" != :* && "$address" != *: ]] || return 1
        IFS=: read -r -a groups <<< "$address"
        [ "${#groups[@]}" -eq 8 ] || return 1
    fi
    for group in "${groups[@]}"; do
        [[ "$group" =~ ^[[:xdigit:]]{1,4}$ ]] || return 1
    done
}

function validate_proxy_domain() {
    local host=$1 label
    local -a labels
    if [[ "$host" == \[*\] ]]; then
        valid_ipv6_literal "${host:1:${#host}-2}" && return 0
    elif [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        valid_ipv4_literal "$host" && return 0
    elif [[ ${#host} -le 253 && "$host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?\.?$ ]]; then
        host=${host%.}
        IFS=. read -r -a labels <<< "$host"
        for label in "${labels[@]}"; do
            if [[ ! "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ || ${#label} -gt 63 ]]; then
                echo "错误：域名的标签格式不正确。"
                return 1
            fi
        done
        return 0
    fi
    echo "错误：请输入单个合法域名或 IP，不能包含路径、端口或配置语法。"
    return 1
}

function validate_remote_upstream() {
    local url=$1 authority host port=""
    case "$url" in
        http://*|https://*) authority=${url#*://} ;;
        *) echo "错误：远程网址必须以 http:// 或 https:// 开头。"; return 1 ;;
    esac
    if [[ "$authority" == \[* ]]; then
        if [[ "$authority" =~ ^\[([^]]+)\](:([0-9]+))?$ ]]; then
            host=${BASH_REMATCH[1]}
            port=${BASH_REMATCH[3]}
            if ! valid_ipv6_literal "$host"; then
                echo "错误：IPv6 主机地址不正确。"; return 1
            fi
        else
            echo "错误：IPv6 authority 应为 [地址] 或 [地址]:端口。"; return 1
        fi
    else
        if [[ "$authority" =~ ^([^:]+)(:([0-9]+))?$ ]]; then
            host=${BASH_REMATCH[1]}
            port=${BASH_REMATCH[3]}
            validate_proxy_domain "$host" || return 1
        else
            echo "错误：网址必须是 协议 + 主机名（可带数字端口），不能含空主机或空端口。"; return 1
        fi
    fi
    if [ -n "$port" ] && ! valid_proxy_port "$port"; then
        echo "错误：端口必须是 1-65535 之间的数字。"; return 1
    fi
    return 0
}

#--------------------------------------------
# awk 只定位词法 token 的字节范围；真正的裁剪由 head/tail 完成，保留 EOF/CRLF。
# 花括号仅在独立的未引用 token 时计入结构；引号/反引号/占位符不是块边界。
# 顶层 import、动态地址、共享地址及不完整边界无法安全编辑时失败。
# mode=check: 无重复返回0，有目标返回10；mode=delete: 输出开始/结束字节；
# mode=lines: 输出站点块里直接从顶层开始的行号（不含嵌套块、多行引号和续行里的行）。
#--------------------------------------------
function caddy_site_span() {
    local source=$1 domain=$2 mode=$3 size
    size=$(wc -c < "$source") || return 1
    LC_ALL=C awk -v wanted="${domain,,}" -v mode="$mode" -v total="$size" '
    function error(message) { print "错误：" message > "/dev/stderr"; bad=1 }
    function host(address, position) {
        address=tolower(address)
        sub(/^https?:\/\//, "", address)
        sub(/\/.*/, "", address)
        if (substr(address,1,1)=="[") {
            position=index(address,"]")
            if (!position) return ""
            return substr(address,1,position)
        }
        sub(/:.*/, "", address)
        sub(/\.$/, "", address)
        return address
    }
    function emit(value, quoted, finish, n, parts, j, target, addresses) {
        if (!quoted && value ~ /^<</) error("不支持 heredoc 多行内容，拒绝自动编辑。")
        if (mode=="list" && depth>0 && substr(text,1,token_start-1) ~ /^[ \t\r]*$/) {
            if (value=="import") imports++
            if (value=="reverse_proxy" && depth==1) {top++; where=NR}
            if (value=="reverse_proxy" && depth>1) nested++
        }
        if (!quoted && value=="{") {
            if (depth==0) {
                target=0; addresses=0; names=""
                for (j=1;j<=headers;j++) {
                    if (header[j]=="import" || header[j] ~ /[{}]/) error("不能安全识别顶层 import 或动态地址。")
                    n=split(header[j],parts,",")
                    for (k=1;k<=n;k++) if (parts[k]!="") {
                        addresses++; names=names (names=="" ? "" : ", ") parts[k]
                        if (host(parts[k])==wanted) target=1
                    }
                }
                if (target) {
                    found++
                    if (addresses!=1) error("目标在多地址共享站点中，拒绝删除别名。")
                    if (mode=="delete" && header[1] !~ /^(https?:\/\/)?[^/]+$/) error("不能安全删除带路径的站点。")
                    begin=header_start
                }
                deleting=target; many=addresses; top=nested=imports=where=0
                headers=0
            }
            depth++
        } else if (!quoted && value=="}") {
            depth--
            if (depth<0) error("Caddyfile 块边界不完整。")
            # 全局设置没有地址；(名称) 和 &(名称) 是可复用的片段，不是站点
            if (mode=="list" && depth==0 && names!="" && names !~ /^&?\(/) print many, top, nested, imports, where, names
            if (depth==0 && deleting) {
                if (substr(text,finish+1) !~ /^[ \t\r]*(#.*)?$/) error("目标结束行包含其他内容，拒绝编辑。")
                end=line_end
                deleting=0
            }
        } else if (depth==0) {
            # 列出时，顶层 import 只占它自己那一行，不算进后面站点的地址
            if (mode=="list" && headers && header[1]=="import" && header_line!=NR) headers=0
            if (headers==0) {
                header_line=NR
                if (substr(text,1,token_start-1) !~ /^[ \t\r]*$/) error("站点头与其他内容共用一行，拒绝编辑。")
                header_start=offset
            }
            header[++headers]=value
            if (value=="import") error("顶层 import 可能包含站点，拒绝自动编辑。")
        }
    }
    BEGIN { sub(/\.$/, "", wanted); depth=0; quote=""; token=""; offset=0 }
    {
        if (deleting && depth==1 && quote=="" && text !~ /\\\r?$/) lines=lines NR "\n"
        text=$0; line_end=offset+length(text)
        if (line_end<total) line_end++
        for (i=1;i<=length(text);i++) {
            c=substr(text,i,1)
            if (quote!="") {
                if (quote=="\"" && c=="\\") {
                    i++; if (i>length(text)) error("不支持跨行转义的引号内容。")
                    else token=token substr(text,i,1)
                } else if (c==quote) {
                    quote=""; in_quote=1
                } else token=token c
                continue
            }
            if (c ~ /[ \t\r]/) {
                if (started) { emit(token,in_quote,i-1); token=""; started=0; in_quote=0 }
            } else if (c=="#" && !started) {
                break
            } else if (c=="\"" || c=="`") {
                if (started) error("不能安全识别混合引用 token。")
                if (!started) token_start=i
                quote=c; started=1; in_quote=1
            } else {
                if (in_quote) error("引用 token 后缺少分隔符。")
                if (!started) token_start=i
                started=1; token=token c
            }
        }
        if (quote=="") {
            if (started) emit(token,in_quote,length(text))
            token=""; started=0; in_quote=0
        } else token=token "\n"
        offset=line_end
    }
    END {
        if (quote!="" || depth!=0 || headers!=0) error("Caddyfile 词法/块边界不完整，未编辑。")
        if (bad) exit 2
        if (mode=="list") exit 0
        if (mode=="check") { if (found) exit 10; exit 0 }
        if (found!=1) { error("未找到唯一目标站点，未编辑。"); exit 2 }
        if (mode=="lines") printf "%s", lines
        else print begin, end
    }' "$source"
}

function caddy_prepare_transaction() {
    local work=$1
    if [ ! -f "$CADDYFILE" ] || ! sudo cp -p "$CADDYFILE" "$work/original.caddy"; then
        echo "错误：无法读取现有 Caddyfile。"; return 1
    fi
    if [ -e "$PROXY_CONFIG_FILE" ]; then
        if [ ! -f "$PROXY_CONFIG_FILE" ] || ! sudo cp -p "$PROXY_CONFIG_FILE" "$work/original.registry"; then
            echo "错误：无法读取注册表。"; return 1
        fi
        : > "$work/had-registry" || return 1
    else
        : > "$work/original.registry" || return 1
    fi
    cp -p "$work/original.caddy" "$work/candidate.caddy" &&
        cp -p "$work/original.registry" "$work/candidate.registry"
}

function caddy_restore_transaction() {
    local work=$1 reload_attempted=$2 failed=0
    if [ "$reload_attempted" -eq 1 ] && ! sudo cmp -s "$work/candidate.caddy" "$CADDYFILE"; then
        echo "错误：reload失败后live已有外部变动，未覆盖；恢复材料：$work" >&2
        return 1
    fi
    sudo cp -p "$work/original.caddy" "$CADDYFILE" || failed=1
    if [ -f "$work/had-registry" ]; then
        sudo cp -p "$work/original.registry" "$PROXY_CONFIG_FILE" || failed=1
    else
        sudo rm -f "$PROXY_CONFIG_FILE" || failed=1
    fi
    if [ "$reload_attempted" -eq 1 ] && ! sudo systemctl reload caddy; then
        echo "错误：原文件已尝试恢复，但重新加载原配置失败，服务状态需确认。"
        failed=1
    fi
    if [ "$failed" -ne 0 ]; then
        echo "错误：恢复未完整完成，恢复材料保留在：$work"
    else
        echo "错误：变更失败，原配置和注册表已恢复。"
        sudo rm -rf "$work"
    fi
    return 1
}

# Caddy 的报错会带出配置里的内容，密码哈希不能显示出来
caddy_hide_hashes() { sed -E 's/\$(2[aby]|argon2id)\$[^[:space:]",]*/***/g'; }

# caddy validate 会以 root 建好日志文件（Caddy 自己反而打不开）、生成内部 CA，
#   所以先转成 JSON，只去掉会写盘的部分（日志写到哪、存储）再校验。
CADDY_CHECK_FILTER='del(.storage, .apps.tls.encrypted_client_hello, .apps.tls.certificates.automate) |
    if .logging.sink then del(.logging.sink.writer) else . end |
    if .logging.logs then .logging.logs |= map_values(del(.writer)) else . end |
    if .apps.tls.automation.policies then .apps.tls.automation.policies |= map(del(.storage)) else . end |
    if .apps.http.servers then .apps.http.servers[].automatic_https = {disable: true} else . end'

# caddy_config_json <Caddyfile>：输出转换后的 JSON；写法有错时改为输出原因，返回 1
caddy_config_json() {
    local json message pid
    if ! json=$(caddy adapt --adapter caddyfile --config "$1" 2>/dev/null); then
        message=$(caddy adapt --adapter caddyfile --config "$1" 2>&1 >/dev/null)
        # 用到环境变量时，换成正在运行的服务的环境再试
        pid=$(systemctl show caddy --property=MainPID --value 2>/dev/null)
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] && json=$(caddy_adapt_service_environment "$pid" "$1" 2>/dev/null) || {
            printf '%s\n' "$message"; return 1; }
    fi
    printf '%s\n' "$json"
}

# caddy_check_config <Caddyfile>：检查有没有写错，不写任何文件；出错时输出原因
#   返回 0 没有错，1 有错，2 只确认了写法（缺 jq，或配置离不开内部 CA）
caddy_check_config() {
    local json clean message
    json=$(caddy_config_json "$1") || { printf '%s\n' "$json"; return 1; }
    clean=$(jq -c "$CADDY_CHECK_FILTER"' | del(.apps.pki) |
        if .apps.tls.automation.policies then .apps.tls.automation.policies |= map(
            if .issuers then .issuers |= map(select(.module != "internal")) else . end |
            if .issuers == [] then del(.issuers) else . end) else . end' <<< "$json" 2>/dev/null) || return 2
    # 压缩后的 JSON 里，正文中的引号都带反斜杠，不会被误认
    ! grep -Eq '"(handler":"acme_server|module":"internal|provider":"pki_(root|intermediate))"' <<< "$clean" || return 2
    message=$(caddy validate --config - <<< "$clean" 2>&1) && return 0
    [[ "$message" != *'open -:'* ]] || return 2
    printf '%s\n' "$message"; return 1
}

# caddy_check_config_full <Caddyfile>：同上，但离不开内部 CA 的配置也完整校验，
#   CA 和存储放在用完就删的临时目录。只有缺 jq 或 Caddy 太旧时才返回 2
caddy_check_config_full() (
    local message code json clean scratch
    message=$(caddy_check_config "$1"); code=$?
    [ "$code" = 2 ] || { [ -z "$message" ] || printf '%s\n' "$message"; return "$code"; }
    json=$(caddy_config_json "$1") || { printf '%s\n' "$json"; return 1; }
    scratch=$(mktemp -d) || return 2
    trap 'rm -rf -- "$scratch"' EXIT
    clean=$(jq -c --arg root "$scratch/storage" "$CADDY_CHECK_FILTER"' | .storage = {module: "file_system", root: $root} |
        if .apps.pki.certificate_authorities then .apps.pki.certificate_authorities |= map_values(del(.storage)) else . end' \
        <<< "$json" 2>/dev/null) || return 2
    message=$(XDG_DATA_HOME=$scratch/data caddy validate --config - <<< "$clean" 2>&1) && return 0
    [[ "$message" != *'open -:'* ]] || return 2
    printf '%s\n' "$message"; return 1
)

# The adapter resolves imports relative to its input file, not the shell cwd.
# Keep a private validation copy beside live; never place candidate bytes in live.
function caddy_validate_live_context() (
    local candidate=$1 validation
    validation=$(sudo mktemp "$(dirname -- "$CADDYFILE")/.easy-caddy-validate.XXXXXX") || return 1
    trap 'sudo rm -f -- "$validation"' EXIT
    sudo cp -- "$candidate" "$validation" || return 1
    local message code=2
    # 非 root 读不了这份副本，仍由 sudo 完整校验
    if [ "$EUID" = 0 ]; then message=$(caddy_check_config_full "$validation"); code=$?; fi
    if [ "$code" = 2 ]; then message=$(sudo caddy validate --adapter caddyfile --config "$validation" 2>&1); code=$?; fi
    if [ "$code" = 0 ]; then
        printf '  配置检查通过，Caddy 可以读取这份配置。\n'
    else
        printf '配置检查没有通过，原文件不会被替换。具体原因：\n%s\n' "$message" | caddy_hide_hashes >&2
        return 1
    fi
)

#--------------------------------------------
# 撤销记录：只保留最近一次“添加、改后端、只删反代、访问密码”改动前的两份文件
#   undo/record 是逐行的“键=值”，undo/caddyfile 和 undo/registry 是改动前的原文
#   保存和清除都在 caddy_commit_transaction 持锁期间进行（清除也可单独调用）
#--------------------------------------------
undo_sha() { sha256sum < "$1" | cut -d' ' -f1; }

undo_clear() { rm -rf -- "${EASY_CADDY_UNDO_DIR:?}"; }

# undo_save <事务目录>：改动后的 sha256 取自候选文件，不重新读线上文件
undo_save() (
    umask 077
    local work=$1 parent stage had=no
    parent=$(dirname -- "$EASY_CADDY_UNDO_DIR")
    certificate_controlled_path "$parent" 2>/dev/null && mkdir -p -- "$parent" || return 1
    rm -rf -- "$parent"/.easy-caddy-undo.*
    stage=$(mktemp -d "$parent/.easy-caddy-undo.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    [ ! -f "$work/had-registry" ] || had=yes
    cp -- "$work/original.caddy" "$stage/caddyfile" && cp -- "$work/original.registry" "$stage/registry" || return 1
    printf '%s\n' format=1 "time=$(date +%s)" "had_registry=$had" "action=$(cat -- "$work/undo-action")" \
        "caddyfile=$(undo_sha "$stage/caddyfile")" "registry=$(undo_sha "$stage/registry")" \
        "after_caddyfile=$(undo_sha "$work/candidate.caddy")" "after_registry=$(undo_sha "$work/candidate.registry")" > "$stage/record" || return 1
    [ "$(grep -Ecx '(after_)?(caddyfile|registry)=[0-9a-f]{64}' "$stage/record")" = 4 ] || return 1
    chmod 600 -- "$stage"/* && undo_clear && mv -T -- "$stage" "$EASY_CADDY_UNDO_DIR"
)

# undo_load：读出记录放到 UNDO_*；没有记录或记录损坏时返回 1
undo_load() {
    local dir=$EASY_CADDY_UNDO_DIR file sums
    local -a rows
    certificate_controlled_path "$dir" 2>/dev/null && [ -d "$dir" ] || return 1
    for file in record caddyfile registry; do dependency_safe_record "$dir/$file" || return 1; done
    mapfile -t rows < "$dir/record"
    [ "${#rows[@]}" = 8 ] && [ "${rows[0]}" = format=1 ] && [[ "${rows[1]}" =~ ^time=[0-9]{1,12}$ ]] &&
        [[ "${rows[2]}" =~ ^had_registry=(yes|no)$ ]] && [[ "${rows[3]}" =~ ^action=[^[:cntrl:]]+$ ]] || return 1
    sums=$(printf '%s\n' "caddyfile=$(undo_sha "$dir/caddyfile")" "registry=$(undo_sha "$dir/registry")") || return 1
    [ "$sums" = "${rows[4]}"$'\n'"${rows[5]}" ] || return 1
    UNDO_TIME=${rows[1]#*=} UNDO_HAD_REGISTRY=${rows[2]#*=} UNDO_ACTION=${rows[3]#*=}
    UNDO_AFTER_CADDYFILE=${rows[6]#after_caddyfile=} UNDO_AFTER_REGISTRY=${rows[7]#after_registry=}
}

# undo_current <Caddyfile> <登记>：这两份文件是否仍是那次改动之后的样子
undo_current() {
    [ -f "$1" ] && [ -f "$2" ] &&
        [ "$(undo_sha "$1")" = "$UNDO_AFTER_CADDYFILE" ] && [ "$(undo_sha "$2")" = "$UNDO_AFTER_REGISTRY" ] && return 0
    ui_warn '上次改动之后，配置又有变化，不能自动撤销。'
    ui_sub '可以用 ecaddy caddyfile 手动改，或从备份恢复。'
    return 1
}

# undo_last [yes]：撤销最近一次改动；yes 时不再确认
undo_last() {
    local confirm=${1:-ask} age work
    if ! undo_load; then ui_warn '没有可以撤销的改动。'; return 1; fi
    undo_current "$CADDYFILE" "$PROXY_CONFIG_FILE" || return 1
    age=$((($(date +%s) - UNDO_TIME) / 60)); [ "$age" -ge 0 ] || age=0
    _ui_block '' '  ' '' "将撤销：$UNDO_ACTION（$age 分钟前）"
    [ "$confirm" = yes ] || ui_confirm '回车撤销，输入 n 取消：' || return 1
    work=$(mktemp -d) || return 1
    if ! caddy_prepare_transaction "$work"; then sudo rm -rf "$work"; return 1; fi
    # 以快照为准再核对一次；快照之后的变化由提交时的检查挡住
    if ! undo_current "$work/original.caddy" "$work/original.registry"; then sudo rm -rf "$work"; return 1; fi
    if ! cp -- "$EASY_CADDY_UNDO_DIR/caddyfile" "$work/candidate.caddy" ||
        ! cp -- "$EASY_CADDY_UNDO_DIR/registry" "$work/candidate.registry" ||
        { [ "$UNDO_HAD_REGISTRY" = no ] && ! : > "$work/drop-registry"; }; then
        echo '错误：读取撤销记录失败，未改动。'; sudo rm -rf "$work"; return 1
    fi
    caddy_commit_transaction "$work" || return 1
    ui_ok "已撤销：$UNDO_ACTION"
}

# 菜单里改完后提示可以撤销；命令行不提示
undo_hint() {
    [ "${UI_MENU:-0}" = 1 ] && [ -f "$EASY_CADDY_UNDO_DIR/record" ] || return 0
    ui_sub '改错了可以撤销：ecaddy undo'
}

# caddy_commit_transaction <事务目录>
#   目录里可以放：undo-action（动作说明，有才留撤销记录）、drop-registry（提交后不留登记文件）
function caddy_commit_transaction() (
    umask 077
    local work=$1
    caddy_config_lock || { sudo rm -rf "$work"; return 1; }
    if ! caddy_validate_live_context "$work/candidate.caddy"; then
        echo "错误：候选 Caddyfile 校验失败，原文件未改动。"
        sudo rm -rf "$work"; return 1
    fi
    # 拒绝覆盖读取快照后发生的外部变更。
    if ! sudo cmp -s "$work/original.caddy" "$CADDYFILE" ||
        { [ -f "$work/had-registry" ] && ! sudo cmp -s "$work/original.registry" "$PROXY_CONFIG_FILE"; } ||
        { [ ! -f "$work/had-registry" ] && [ -e "$PROXY_CONFIG_FILE" ]; }; then
        echo "错误：配置或注册表已被其他操作改动，未提交。"
        sudo rm -rf "$work"; return 1
    fi
    if [ ! -e "$BACKUP_CADDYFILE" ] && ! sudo cp -p "$work/original.caddy" "$BACKUP_CADDYFILE"; then
        echo "错误：无法创建首次备份，原配置未改动；恢复材料：$work"
        return 1
    fi
    if ! sudo cp "$work/candidate.caddy" "$CADDYFILE"; then
        echo "错误：提交 Caddyfile 失败。"
        caddy_restore_transaction "$work" 0; return 1
    fi
    if [ -f "$work/drop-registry" ]; then sudo rm -f -- "$PROXY_CONFIG_FILE"
    else sudo cp "$work/candidate.registry" "$PROXY_CONFIG_FILE"; fi || {
        echo "错误：提交注册表失败。"
        caddy_restore_transaction "$work" 0; return 1
    }
    if ! sudo systemctl reload caddy; then
        echo "错误：Caddy reload 失败。"
        caddy_restore_transaction "$work" 1; return 1
    fi
    # 放锁之前更新撤销记录；没有动作说明的提交让旧记录失效
    if [ ! -s "$work/undo-action" ]; then undo_clear
    elif ! undo_save "$work"; then
        undo_clear
        ui_warn '这次改动没有留下撤销记录。'
    fi
    sudo rm -rf "$work"
    return 0
)

#--------------------------------------------
# 写入配置并生效（本地端口与远程网址共用）
#--------------------------------------------
function apply_reverse_proxy() {
    # 第三个参数 replace：域名已登记时改为新的后端，只换脚本生成的那一段 reverse_proxy
    local domain=$1 upstream=$2 mode=${3:-add} work cfg_line cfg_domain wanted rc port adopted=0 replaced=0 lineno=0 old_line=0 old_upstream=''
    validate_proxy_domain "$domain" || return 1
    validate_remote_upstream "$upstream" || return 1
    work=$(mktemp -d) || { echo "错误：无法创建配置暂存目录。"; return 1; }
    if ! caddy_prepare_transaction "$work"; then
        sudo rm -rf "$work"; return 1
    fi
    wanted=${domain,,}; wanted=${wanted%.}
    while IFS= read -r cfg_line || [ -n "$cfg_line" ]; do
        lineno=$((lineno+1))
        [ -z "$cfg_line" ] && continue
        cfg_domain=${cfg_line%% -> *}
        cfg_domain=${cfg_domain,,}; cfg_domain=${cfg_domain%.}
        if [ "$cfg_domain" = "$wanted" ]; then
            if [ "$mode" != replace ] || [ "$old_line" != 0 ]; then
                echo "错误：${domain} 已有反代。要更换后端，请选主菜单 3。也可以先删除再添加。"
                sudo rm -rf "$work"; return 1
            fi
            old_line=$lineno; old_upstream=${cfg_line#* -> }
        fi
    done < "$work/original.registry"
    caddy_site_span "$work/original.caddy" "$domain" check
    rc=$?
    if [ "$old_line" != 0 ] && [ "$rc" = 0 ]; then
        # 只剩登记、站点已经不在：更新登记行，站点按新增写入
        if ! registry_without_line "$work/original.registry" "$work/candidate.registry" "$old_line"; then
            echo "错误：未能更新登记，配置未改动。"; sudo rm -rf "$work"; return 1
        fi
    elif [ "$old_line" != 0 ]; then
        if [ "$rc" != 10 ]; then
            echo "错误：在 Caddyfile 里找不到 ${domain} 的站点块，未修改。"; sudo rm -rf "$work"; return 1
        fi
        if ! proxy_replace_backend "$work/original.caddy" "$work/candidate.caddy" "$domain" "$old_upstream" "$upstream"; then
            ui_warn "$domain 的反代写法被手动改过，脚本不敢自动改。"
            ui_sub '请用 ecaddy caddyfile 直接改后端地址。'
            sudo rm -rf "$work"; return 1
        fi
        if ! registry_without_line "$work/original.registry" "$work/candidate.registry" "$old_line"; then
            echo "错误：未能安全替换旧的反代，配置未改动。"; sudo rm -rf "$work"; return 1
        fi
        replaced=1; rc=0
    fi
    if [ "$rc" -eq 10 ]; then
        # 之前“单独申请证书”留下的占位站点：换成反代，并保留其中的续签设置。
        if ! proxy_adopt_placeholder "$work" "$domain"; then
            site_read "$domain" "$work/original.caddy"
            case "$SITE_KIND" in static|redirect) site_domain_free "$domain" proxy; sudo rm -rf "$work"; return 1 ;; esac
            echo "错误：Caddyfile 里已经有 ${domain} 的站点，但它不是本脚本添加的反代。"
            echo "      请先在菜单 9 修改或删除该站点，避免覆盖手写配置。"
            sudo rm -rf "$work"; return 1
        fi
        adopted=1
    elif [ "$rc" -ne 0 ]; then
        sudo rm -rf "$work"; return 1
    fi
    if [ "$replaced" = 0 ] && ! {
        if [ -s "$work/candidate.caddy" ] && [ -n "$(tail -c 1 "$work/candidate.caddy")" ]; then printf '\n'; fi
        if [ "$adopted" = 1 ] && [ -s "$work/policy.txt" ]; then
            build_proxy_block_with_policy "$domain" "$upstream" "$work/policy.txt"
        else
            build_proxy_block "$domain" "$upstream"
        fi
    } >> "$work/candidate.caddy"; then
        echo "错误：生成候选配置失败。"; sudo rm -rf "$work"; return 1
    fi
    if ! {
        if [ -s "$work/candidate.registry" ] && [ -n "$(tail -c 1 "$work/candidate.registry")" ]; then printf '\n'; fi
        printf '%s -> %s\n' "$domain" "$upstream"
    } >> "$work/candidate.registry"; then
        echo "错误：生成候选注册表失败。"; sudo rm -rf "$work"; return 1
    fi
    if [ "$old_line" != 0 ]; then printf '把 %s 的后端改为 %s\n' "$domain" "$upstream"
    else printf '添加 %s\n' "$domain"; fi > "$work/undo-action"
    caddy_commit_transaction "$work" || return 1
    if [ "$replaced" = 1 ]; then
        ui_ok "反向代理修改成功：https://${domain} → ${upstream}"
        ui_sub "证书不受影响，继续使用原来的证书与续签设置。"
    else
        ui_ok "反向代理配置成功：https://${domain} → ${upstream}"
        if [ "$adopted" = 1 ]; then
            ui_sub "已沿用之前为 ${domain} 单独申请的证书和续签设置。"
        fi
    fi
    if upstream_is_loopback "$upstream"; then
        port=$(loopback_port "$upstream")
        ui_sub "后端服务（本机端口 ${port}）状态：$(check_port_running "$port")"
    else
        ui_sub "后端网址（${upstream}）状态：$(check_remote_upstream "$upstream")"
    fi
    return 0
}

# proxy_replace_backend <输入> <输出> <域名> <旧后端> <新后端>
#   在站点块顶层找到脚本生成的那一段 reverse_proxy，只换这一段，其余逐字节不变。
#   比较时不看每行首尾空白（容忍 caddy fmt 和 CRLF）；找不到或不止一处时返回 1。
function proxy_replace_backend() {
    local input=$1 output=$2 domain=$3 old=$4 new=$5 lines size span begin end
    lines=$(caddy_site_span "$input" "$domain" lines) && size=$(wc -c < "$input") || return 1
    span=$(LC_ALL=C awk -v total="$size" '
        function trim(value) {gsub(/^[ \t\r]+|[ \t\r]+$/, "", value); return value}
        FNR == 1 {file++}
        file == 1 {top[$1]=1; next}
        file == 2 {wanted[++count]=trim($0); next}
        {text[FNR]=trim($0); start[FNR]=offset; offset+=length($0)+1; finish[FNR]=offset; last=FNR}
        END {
            for (i=1; i<=last; i++) {
                if (!(i in top)) continue
                for (j=1; j<=count && text[i+j-1] == wanted[j]; j++) ;
                if (j > count) {found++; begin=start[i]; end=finish[i+count-1]}
            }
            if (found != 1) exit 1
            print begin, (end > total ? total : end)
        }' <(printf '%s\n' "$lines") <(build_proxy_block "$domain" "$old" | sed '1d;$d') "$input") || return 1
    read -r begin end <<< "$span"
    build_proxy_block "$domain" "$new" | sed '1d;$d' | caddy_replace_lines "$input" "$begin" "$end" > "$output"
}

# caddy_replace_lines <输入> <起> <止>：输出把这段字节换成标准输入之后的内容，其余逐字节不变
#   新内容按 4 个空格一级缩进给出，写入时沿用原来的缩进和换行符
caddy_replace_lines() {
    local input=$1 begin=$2 end=$3 first indent unit='    ' eol='' line
    IFS= read -r first < <(tail -c "+$((begin + 1))" -- "$input")
    indent=${first%%[![:space:]]*}
    [[ "$indent" != *$'\t'* ]] || unit=$'\t'
    [[ "$first" != *$'\r' ]] || eol=$'\r'
    head -c "$begin" -- "$input" &&
        while IFS= read -r line; do
            line=${line#'    '}
            [[ "$line" != '    '* ]] || line=$unit${line#'    '}
            printf '%s%s%s\n' "$indent" "$line" "$eol"
        done && tail -c "+$((end + 1))" -- "$input"
}

# registry_without_line <源> <输出> <物理行号>：按字节去掉注册表中的一行
function registry_without_line() {
    local source=$1 output=$2 number=$3 size span begin end
    [[ "$number" =~ ^[1-9][0-9]*$ ]] || return 1
    size=$(wc -c < "$source") || return 1
    span=$(LC_ALL=C awk -v selected="$number" -v total="$size" '
        BEGIN { offset=0 }
        { end=offset+length($0); if (end<total) end++; if (NR==selected) print offset,end; offset=end }
    ' "$source")
    [ -n "$span" ] || return 1
    read -r begin end <<< "$span"
    caddy_copy_without_range "$source" "$output" "$begin" "$end"
}

#--------------------------------------------
# 输入整理：用户常把整条网址粘贴进来，这里统一成 Caddy 需要的写法。
# 失败时在 stdout 输出“错误：原因”并返回 1（与 validate_* 的约定一致）。
#--------------------------------------------
function proxy_trim() {
    local value=$1
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    printf '%s' "$value"
}

# proxy_normalize_domain <输入>：输出“你的域名”（小写、无结尾点）
function proxy_normalize_domain() {
    local value
    value=$(proxy_trim "${1:-}")
    if [ -z "$value" ]; then echo "错误：域名不能为空。"; return 1; fi
    if [[ "$value" =~ ^[0-9]{1,5}$ ]]; then
        echo "错误：这里填你自己的域名（访问者在浏览器里输入的地址），后端端口在下一步填。"; return 1
    fi
    case "${value,,}" in http://*|https://*) value=${value#*://} ;; esac
    value=${value%/}
    if [[ "$value" == */* ]]; then
        echo "错误：只填域名本身，不要带路径，例如 app.example.com。"; return 1
    fi
    if [[ "$value" =~ ^[^\[].*:[0-9]+$ || "$value" =~ ^\[.*\]:[0-9]+$ ]]; then
        echo "错误：你的域名不需要带端口（Caddy 自动使用 80/443），后端端口在下一步填。"; return 1
    fi
    validate_proxy_domain "$value" || return 1
    value=${value,,}; value=${value%.}
    printf '%s\n' "$value"
}

# proxy_normalize_upstream <输入> [any|local]：输出后端地址
#   8080 / :8080 / localhost:8080 → http://127.0.0.1:8080
#   192.168.1.10:8080             → http://192.168.1.10:8080（未写协议按 http）
#   https://example.org/          → https://example.org（只去掉结尾的 /）
function proxy_normalize_upstream() {
    local value kind=${2:-any} port
    value=$(proxy_trim "${1:-}")
    [ -n "$value" ] || { echo "错误：后端地址不能为空。"; return 1; }
    if [[ "$value" =~ ^:?([0-9]{1,5})$ ]] ||
        [[ "$value" =~ ^(localhost|127\.0\.0\.1):([0-9]{1,5})$ ]]; then
        port=${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}
        valid_proxy_port "$port" || { echo "错误：端口必须是 1-65535 之间的数字。"; return 1; }
        printf 'http://127.0.0.1:%s\n' "$((10#$port))"; return 0
    fi
    if [ "$kind" = local ]; then
        echo "错误：这里只填本机端口，例如 8080（1-65535）。"; return 1
    fi
    if [[ "$value" == /* ]]; then
        echo "错误：后端不能只写路径。这台服务器上的服务填端口（例如 8080），其他机器填网址（例如 http://192.168.1.10:8080）。"; return 1
    fi
    if [[ ! "${value,,}" =~ ^https?:// ]]; then
        if [[ "$value" == *://* ]]; then echo "错误：后端网址只支持 http:// 或 https://。"; return 1; fi
        value="http://$value"
    fi
    value=${value%/}
    validate_remote_upstream "$value" || return 1
    printf '%s\n' "$value"
}

# 人能看懂的后端描述
function proxy_upstream_label() {
    local upstream=$1
    if upstream_is_loopback "$upstream"; then printf '本机端口 %s' "$(loopback_port "$upstream")"
    elif [[ "$upstream" == https://* ]]; then printf '其他地址 · HTTPS'
    else printf '其他地址 · HTTP'; fi
}

# proxy_registry_upstream <域名>：已登记时输出其后端
function proxy_registry_upstream() {
    local wanted=${1,,} line d
    wanted=${wanted%.}
    [ -f "$PROXY_CONFIG_FILE" ] && [ ! -L "$PROXY_CONFIG_FILE" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" == *' -> '* ]] || continue
        d=${line%% -> *}; d=${d,,}; d=${d%.}
        if [ "$d" = "$wanted" ]; then printf '%s\n' "${line#* -> }"; return 0; fi
    done < "$PROXY_CONFIG_FILE"
    return 1
}

# proxy_site_missing <域名>：Caddyfile 里确实没有这个站点；读不到或写法复杂无法判断时返回 1
function proxy_site_missing() {
    [ -f "$CADDYFILE" ] && caddy_site_span "$CADDYFILE" "$1" check 2>/dev/null
}

PROXY_SITE_ADD_AGAIN='Caddyfile 里没有这个站点，会按新后端重新加上。'

# proxy_registry_domains：按登记顺序输出域名（只含有效行）
function proxy_registry_domains() {
    local line
    [ -f "$PROXY_CONFIG_FILE" ] && [ ! -L "$PROXY_CONFIG_FILE" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" == *' -> '* ]] || continue
        printf '%s\n' "${line%% -> *}"
    done < "$PROXY_CONFIG_FILE"
}

# caddy_site_text <文件> <域名>：输出该站点块的原始字节
function caddy_site_text() {
    local file=$1 domain=$2 span start finish
    span=$(caddy_site_span "$file" "$domain" delete 2>/dev/null) || return 1
    read -r start finish <<< "$span"
    head -c "$finish" -- "$file" | tail -c "$((finish-start))"
}

CERT_PLACEHOLDER_RESPOND='    respond "This host is managed for certificate issuance." 404'

# certificate_site_policy <站点文件> <域名>：输出脚本管理的 TLS 标记段（含标记行）
# 返回 0 有，1 没有，2 标记不完整。标记行去掉首尾空白后比较：caddy fmt 会把缩进换成制表符
function certificate_site_policy() {
    LC_ALL=C awk -v domain="${2,,}" '
        {text=$0; gsub(/^[ \t\r]+|[ \t\r]+$/, "", text)}
        text == "# easy-caddy-certificate-policy-begin " domain {if (inside || seen) bad=1; inside=1; seen=1}
        inside {print}
        text == "# easy-caddy-certificate-policy-end " domain {if (!inside) bad=1; inside=0}
        END {if (bad || inside) exit 2; if (!seen) exit 1}
    ' "$1"
}

# certificate_site_is_placeholder <站点文件> <域名>：是否为“单独申请证书”生成的占位站点
function certificate_site_is_placeholder() {
    LC_ALL=C awk -v domain="${2,,}" -v respond="$CERT_PLACEHOLDER_RESPOND" '
        BEGIN {sub(/^ +/, "", respond)}
        NR == 1 {next}
        {text=$0; gsub(/^[ \t\r]+|[ \t\r]+$/, "", text)}
        text == "# easy-caddy-certificate-policy-begin " domain {inside=1; seen=1; next}
        text == "# easy-caddy-certificate-policy-end " domain {inside=0; next}
        inside {next}
        text == respond {marked=1; next}
        /^[ \t\r]*\}?[ \t\r]*$/ {next}
        {other=1}
        END {exit (seen && marked && !other) ? 0 : 1}
    ' "$1"
}

# certificate_placeholder_domains：列出仅申请了证书、尚未反代的域名
function certificate_placeholder_domains() {
    local domain tmp
    [ -f "$CADDYFILE" ] && [ -r "$CADDYFILE" ] || return 0
    tmp=$(mktemp) || return 1
    LC_ALL=C awk '{gsub(/^[ \t\r]+|[ \t\r]+$/, "")} /^# easy-caddy-certificate-policy-begin [^ ]+$/ {print $NF}' "$CADDYFILE" | LC_ALL=C sort -u |
        while IFS= read -r domain; do
            if caddy_site_text "$CADDYFILE" "$domain" > "$tmp" && certificate_site_is_placeholder "$tmp" "$domain"; then
                printf '%s\n' "$domain"
            fi
        done
    rm -f -- "$tmp"
}

# proxy_adopt_placeholder <事务目录> <域名>：从候选中移除占位站点，策略段存入 policy.txt
function proxy_adopt_placeholder() {
    local work=$1 domain=$2 span begin end
    caddy_site_text "$work/original.caddy" "$domain" > "$work/site.txt" || return 1
    certificate_site_is_placeholder "$work/site.txt" "$domain" || return 1
    certificate_site_policy "$work/site.txt" "$domain" > "$work/policy.txt"
    [ "$?" -le 1 ] || return 1
    span=$(caddy_site_span "$work/original.caddy" "$domain" delete) || return 1
    read -r begin end <<< "$span"
    caddy_copy_without_range "$work/original.caddy" "$work/candidate.caddy" "$begin" "$end"
}

# build_proxy_block_with_policy <域名> <后端> <策略文件>：策略段放在站点第一行之后
function build_proxy_block_with_policy() {
    local domain=$1 upstream=$2 policy=$3 first=1 line
    while IFS= read -r line; do
        printf '%s\n' "$line"
        if [ "$first" = 1 ]; then cat -- "$policy"; first=0; fi
    done < <(build_proxy_block "$domain" "$upstream")
}

# proxy_dns_hint <域名> [名称]：本机解析提示，只提示，不阻止（DNS 可能尚未生效）
function proxy_dns_hint() {
    local domain=$1 name=${2:-反代} addrs
    [ "${EASY_CADDY_TEST_MODE:-0}" != 1 ] || return 0
    [[ "$domain" =~ ^[0-9.]+$ || "$domain" == \[* ]] && return 0
    command -v getent >/dev/null 2>&1 || return 0
    addrs=$(timeout 5 getent ahosts "$domain" 2>/dev/null | awk '{print $1}' | LC_ALL=C sort -u | head -n 4 | paste -sd' ' -)
    if [ -n "$addrs" ]; then
        ui_sub "DNS 解析：$domain → $addrs（请确认是这台服务器的公网 IP）"
    else
        ui_warn "暂时解析不到 $domain。${name}会先加上，证书要等解析生效、80/443 可从公网访问后才能签发。"
    fi
}

#--------------------------------------------
# 添加 / 修改反向代理（向导）
#   “你的域名”= 访问者在浏览器里输入的地址，Caddy 为它申请证书
#   “后端地址”= 真正提供内容的服务（本机端口或其他网址），也就是被反代的目标
#--------------------------------------------
# proxy_backend_hint <any|local|remote>：后端地址的填写说明
function proxy_backend_hint() {
    case "${1:-any}" in
        local) ui_sub '填这台服务器上的服务端口，例如 8080（等同 http://127.0.0.1:8080）' ;;
        remote) ui_sub '填完整网址，例如 http://192.168.1.10:8080 或 https://example.org'
            ui_sub '只写协议、主机和端口，不能带路径（/xxx）' ;;
        *) ui_sub '服务在这台服务器上，填端口，如 8080。'
            ui_sub '在别处就填网址，如 https://example.org'
            ui_sub '不能带路径。没写协议时默认使用 HTTP。' ;;
    esac
}

# proxy_port_hint：列出反代 127.0.0.1 能连到的监听端口；只在终端里显示，读不到就什么都不显示
proxy_port_hint() {
    local LC_ALL=C.UTF-8 sockets port name width count=0
    local -a rows
    ui_interactive && command -v ss >/dev/null 2>&1 || return 0
    sockets=$(timeout 5 ss -Hltnp 2>/dev/null) || return 0
    mapfile -t rows < <(LC_ALL=C awk '
        {
            port=$4; sub(/^.*:/, "", port)
            address=substr($4, 1, length($4) - length(port) - 1); sub(/%lo$/, "", address)
            if (port !~ /^[0-9]+$/ || port == 53) next
            # [::] 是仅 IPv6（双栈显示为 *），从 127.0.0.1 连不上
            if (address !~ /^(127\.0\.0\.1|0\.0\.0\.0|\*|\[::ffff:(127\.0\.0\.1|0\.0\.0\.0)\])$/) next
            if ($0 ~ /"(caddy|sshd)",pid=/) next
            name=""
            if (match($0, /users:\(\(".*",pid=/)) {name=substr($0, RSTART + 9); sub(/",pid=.*/, "", name)}
            if (!(port in names) || names[port] == "") names[port]=name
        }
        END {for (port in names) print port, names[port]}' <<< "$sockets" | LC_ALL=C sort -n)
    [ "${#rows[@]}" -gt 0 ] || return 0
    ui_sub '这台服务器上正在使用的端口：'
    for port in "${rows[@]:0:12}"; do
        # 程序名来自外部：去掉控制字符，最多 20 列
        name=${port#* }; port=${port%% *}
        name=${name//[[:cntrl:]]/}
        [ "$name" != docker-proxy ] || name='Docker 容器'
        _ui_width "$name" width
        while [ "$width" -gt 20 ]; do name=${name%?}; _ui_width "$name" width; done
        printf '  %7s' "$port"; [ -z "$name" ] || printf '  %s' "$name"
        printf '\n'
    done
    count=$((${#rows[@]} - 12))
    [ "$count" -le 0 ] || ui_sub "还有 $count 个没有列出。"
}

# proxy_read_backend <any|local|remote>：循环读取直到合法，结果放 PROXY_BACKEND
function proxy_read_backend() {
    local kind=${1:-any} input result
    PROXY_BACKEND=''
    while true; do
        ui_read input '后端地址：' || { ui_warn '输入结束，已取消。'; return 1; }
        if result=$(proxy_normalize_upstream "$input" "$kind"); then
            PROXY_BACKEND=$result; return 0
        fi
        ui_warn "${result#错误：}"
    done
}

# proxy_read_domain：第 1 步，循环读取直到合法，结果放 PROXY_DOMAIN
proxy_read_domain() {
    local input
    ui_group '第 1 步：访客用哪个域名访问？'
    ui_sub '域名要指向这台服务器。'$'\n''如 app.example.com，不带 http:// 或端口。'
    while true; do
        ui_read input '你的域名：' || { ui_warn '输入结束，已取消。'; return 1; }
        ! PROXY_DOMAIN=$(proxy_normalize_domain "$input") || return 0
        ui_warn "${PROXY_DOMAIN#错误：}"
    done
}

# proxy_show_plan <域名> <后端>：执行前把“谁转给谁”讲清楚
function proxy_show_plan() {
    local domain=$1 upstream=$2 port
    printf '\n'
    ui_group '请核对以下地址'
    printf '  '; ui_paint '1;96' "https://$domain"; printf '  →  '; ui_paint '1' "$upstream"; printf '\n'
    ui_sub "请求会转给这个后端（$(proxy_upstream_label "$upstream")）"
    if upstream_is_loopback "$upstream"; then
        port=$(loopback_port "$upstream")
        if [ "$(check_port_running "$port")" != 运行中 ]; then
            ui_warn "没检测到有程序在用本机端口 $port。"$'\n'"可以先保存，稍后再启动后端。"
        fi
    fi
}

# proxy_wizard <any|local|remote>：交互式添加反代
function proxy_wizard() {
    local kind=${1:-any} input domain existing mode=add
    ui_sub 'Caddy 会把访客的请求转给后端服务。'
    ui_sub '它还会自动申请和续签 HTTPS 证书。'
    printf '\n'
    proxy_read_domain || return 1
    domain=$PROXY_DOMAIN
    if existing=$(proxy_registry_upstream "$domain"); then
        ui_warn "$domain 已经有反向代理：→ $existing"
        ui_read input '要把它改成新的后端吗？[y/N]：' || { ui_warn '输入结束，已取消。'; return 1; }
        case "${input,,}" in
            y|yes) mode=replace ;;
            *) ui_sub '已取消，原配置保持不变。'; return 1 ;;
        esac
    else site_domain_free "$domain" proxy || return 1; fi
    proxy_dns_hint "$domain"
    printf '\n'
    ui_group '第 2 步：后端地址（提供内容的服务）'
    proxy_backend_hint "$kind"
    proxy_port_hint
    proxy_read_backend "$kind" || return 1
    proxy_show_plan "$domain" "$PROXY_BACKEND"
    printf '\n'
    if [ "$mode" = replace ]; then
        # 只换后端：证书、复制登记都不动
        ! proxy_site_missing "$domain" || ui_warn "$PROXY_SITE_ADD_AGAIN"
        ui_confirm '回车修改，输入 n 取消：' || return 1
        apply_reverse_proxy "$domain" "$PROXY_BACKEND" replace || return 1
        undo_hint
        return 0
    fi
    ui_confirm '回车添加，输入 n 取消：' || return 1
    apply_reverse_proxy "$domain" "$PROXY_BACKEND" || return 1
    ui_sub '要把证书给其他程序用：证书管理 → 7。'
    undo_hint
    certificate_after_proxy "$domain" keep
}

# 兼容旧入口：本地端口 / 远程网址
function setup_reverse_proxy() { proxy_wizard local; }
function setup_reverse_proxy_remote() { proxy_wizard remote; }
function proxy_add_wizard() { proxy_wizard any; }

# proxy_pick_domain <提示>：列出已添加的反代，按编号或域名选一个，结果放 PROXY_PICKED
function proxy_pick_domain() {
    local prompt=${1:-请选择} input index=0 domain wanted
    local -a domains=()
    PROXY_PICKED=''
    mapfile -t domains < <(proxy_registry_domains)
    if [ "${#domains[@]}" -eq 0 ]; then
        ui_sub '还没有添加任何反向代理。'
        return 1
    fi
    proxy_print_registry_table no
    printf '\n'
    ui_read input "$prompt（编号或域名，0 取消）：" || { ui_warn '输入结束，已取消。'; return 1; }
    input=$(proxy_trim "$input")
    if [ -z "$input" ] || [ "$input" = 0 ]; then ui_sub '已取消。'; return 1; fi
    if [[ "$input" =~ ^[0-9]{1,6}$ ]]; then
        index=$((10#$input))
        if [ "$index" -lt 1 ] || [ "$index" -gt "${#domains[@]}" ]; then
            echo "错误：编号超出范围（1-${#domains[@]}）。"; return 1
        fi
        PROXY_PICKED=${domains[index-1]}; return 0
    fi
    wanted=${input,,}; wanted=${wanted#http://}; wanted=${wanted#https://}; wanted=${wanted%/}; wanted=${wanted%.}
    for domain in "${domains[@]}"; do
        local d=${domain,,}; d=${d%.}
        if [ "$d" = "$wanted" ]; then PROXY_PICKED=$domain; return 0; fi
    done
    echo "错误：没有找到这个反代：$input"
    return 1
}

# proxy_edit_wizard：只换后端
function proxy_edit_wizard() {
    proxy_pick_domain '要修改哪一个' || return 1
    proxy_edit_domain "$PROXY_PICKED"
}

# proxy_edit_domain <已登记的域名>
function proxy_edit_domain() {
    local domain=$1 current
    current=$(proxy_registry_upstream "$domain") || return 1
    printf '\n'
    ui_field '当前：' "https://$domain  →  $current"
    printf '\n'
    ui_group '新的后端地址'
    proxy_backend_hint any
    proxy_port_hint
    proxy_read_backend any || return 1
    if proxy_site_missing "$domain"; then
        ui_warn "$PROXY_SITE_ADD_AGAIN"
    elif [ "$PROXY_BACKEND" = "$current" ]; then
        ui_sub '后端没有变化，无需修改。'; return 0
    fi
    proxy_show_plan "$domain" "$PROXY_BACKEND"
    printf '\n'
    ui_confirm '回车修改，输入 n 取消：' || return 1
    apply_reverse_proxy "$domain" "$PROXY_BACKEND" replace || return 1
    undo_hint
}

#--------------------------------------------
# 查看 Caddy 服务状态
#--------------------------------------------
function show_caddy_status() {
    if check_caddy_installed; then
        echo "Caddy 服务状态："
        sudo systemctl status caddy --no-pager
    else
        echo "系统中未安装 Caddy。"
    fi
}

#--------------------------------------------
# 反代列表与状态
#--------------------------------------------
# proxy_backend_status <后端>：运行中/未运行（本机端口）或 可达/不可达（其他地址）
function proxy_backend_status() {
    if upstream_is_loopback "$1"; then check_port_running "$(loopback_port "$1")"
    else check_remote_upstream "$1"; fi
}

function ui_status_paint() {
    case "$1" in
        运行中|可达) ui_paint 32 "● $1" ;;
        *) ui_paint 33 "○ $1" ;;
    esac
}

# proxy_print_registry_table <yes|no>：编号与 proxy_pick_domain 一致
#   yes 时探测后端：同时开始（最多 32 个一批），按登记顺序输出
proxy_print_registry_table() (
    local probe=$1 line upstream label index work='' status cols width protected auth=no note
    local -a lines=() pids=()
    [ -f "$PROXY_CONFIG_FILE" ] && [ ! -L "$PROXY_CONFIG_FILE" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" == *' -> '* ]] && lines+=("$line")
    done < "$PROXY_CONFIG_FILE"
    _ui_cols cols
    ! grep -Eq 'basic_?auth|forward_auth|easy-caddy-auth-' "$CADDYFILE" 2>/dev/null || auth=yes
    if [ "$probe" = yes ]; then
        work=$(mktemp -d) || return 1
        trap 'rm -rf -- "$work"' EXIT
    fi
    for index in "${!lines[@]}"; do
        if [ "$probe" = yes ] && [ $((index % 32)) = 0 ]; then
            for ((status = index; status < index + 32 && status < ${#lines[@]}; status++)); do
                proxy_backend_status "${lines[status]#* -> }" > "$work/$status" 2>/dev/null &
                pids[status]=$!
            done
        fi
        upstream=${lines[index]#* -> }
        printf ' %3s  ' "$((index + 1))"; ui_paint '1;96' "https://${lines[index]%% -> *}"; printf '\n'
        label=$(proxy_upstream_label "$upstream")
        status=''
        if [ "$probe" = yes ]; then
            wait "${pids[index]}" 2>/dev/null
            status=$(cat -- "$work/$index")
        fi
        protected='' note=''
        if [ "$auth" = yes ]; then
            proxy_auth_read "${lines[index]%% -> *}"
            case "$PROXY_AUTH_STATE" in
                set|manual) protected='需要密码' ;;
                none) ;;
                *) proxy_site_missing "${lines[index]%% -> *}" || note="密码  $(proxy_auth_describe)" ;;
            esac
        fi
        printf '       '; ui_paint 90 '→ '; printf '%s' "$upstream"
        # 终端里一行放不下时，说明和状态放到下一行
        _ui_width "       → $upstream  $label${status:+  ● $status}${protected:+  $protected}" width
        if [ -t 1 ] && [ "$width" -gt "$cols" ]; then printf '\n       '; else printf '  '; fi
        ui_paint 90 "$label"
        if [ -n "$status" ]; then printf '  '; ui_status_paint "$status"; fi
        if [ -n "$protected" ]; then printf '  '; ui_paint 90 "$protected"; fi
        if [ -n "$note" ]; then printf '\n       '; ui_paint 33 "$note"; fi
        printf '\n'
    done
)

# 从 caddy adapt 的 JSON 里找出 reverse_proxy 路由，跳过脚本管理的域名
PROXY_VIEW_JQ='
def host_list: ([.match[]? | .host[]? ] | select(.!=null));
def walk(inherited):
  . as $r
  | (host_list // []) as $h
  | (if ($h|length)>0 then $h else inherited end) as $cur
  | ( ($r.handle[]? | select(.handler=="reverse_proxy")
        | {hosts:$cur, dials:[(.upstreams//[])[]? | .dial // empty]}),
      ($r.handle[]? | select(.handler=="subroute") | .routes[]? | walk($cur)) );
[.apps.http.servers[]?.routes[]? | walk([])]
| map(select((.hosts|length)==0 or ((.hosts|map(ascii_downcase)) - $managed | length) > 0))
| unique[]
'

function proxy_print_manual_sites() {
    local managed tmp_json tmp_err records obj hosts dials
    [ -f "$CADDYFILE" ] && [ -s "$CADDYFILE" ] || return 0
    if [ -L "$CADDYFILE" ]; then ui_warn "Caddyfile 是符号链接，已拒绝读取：$CADDYFILE"; return 1; fi
    if ! command -v caddy >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        printf '\n'; ui_sub '（缺少 caddy 或 jq，暂时无法列出 Caddyfile 里的手写站点）'; return 0
    fi
    managed=$({ proxy_registry_domains; certificate_placeholder_domains; site_domains; } 2>/dev/null |
        tr '[:upper:]' '[:lower:]' | sed 's/\.$//' | jq -R . | jq -sc .) || managed='[]'
    tmp_json=$(mktemp) || return 1
    tmp_err=$(mktemp) || { rm -f -- "$tmp_json"; return 1; }
    if ! proxy_view_adapt_json "$CADDYFILE" "$tmp_json" "$tmp_err"; then
        printf '\n'; ui_warn 'Caddyfile 解析失败，手写站点无法列出：'
        tail -n 5 -- "$tmp_err" | sed 's/^/    /'
        rm -f -- "$tmp_json" "$tmp_err"; return 1
    fi
    if ! records=$(jq -c --argjson managed "${managed:-[]}" "$PROXY_VIEW_JQ" "$tmp_json" 2>"$tmp_err"); then
        printf '\n'; ui_warn '解析 Caddy 配置失败：'; sed 's/^/    /' "$tmp_err"
        rm -f -- "$tmp_json" "$tmp_err"; return 1
    fi
    rm -f -- "$tmp_json" "$tmp_err"
    [ -n "$records" ] || return 0
    printf '\n'; ui_group 'Caddyfile 里手写的反代'
    while IFS= read -r obj; do
        [ -n "$obj" ] || continue
        hosts=$(jq -r 'if (.hosts|length)==0 then "（所有域名）" else (.hosts|join(", ")) end' <<< "$obj")
        dials=$(jq -r 'if (.dials|length)==0 then "（动态后端）" else (.dials|join(", ")) end' <<< "$obj")
        printf '   - %s  ' "$hosts"; ui_paint 90 '→ '; printf '%s\n' "$dials"
    done <<< "$records"
}

#--------------------------------------------
# 查看反向代理：脚本管理的 + 只申请证书的 + 手写的
#--------------------------------------------
show_reverse_proxies() (
    local count sites placeholders domain failed=0
    count=$(proxy_registry_domains | wc -l)
    ui_group "脚本添加的反向代理（${count} 个）"
    if [ -L "$PROXY_CONFIG_FILE" ]; then
        ui_warn "登记文件是符号链接，已拒绝读取：$PROXY_CONFIG_FILE"; failed=1
    elif [ "$count" = 0 ]; then
        ui_sub '还没有。可以在主菜单选“添加反向代理”。'
    else
        proxy_print_registry_table yes
    fi
    sites=$(site_domains | wc -l)
    if [ "$sites" -gt 0 ]; then
        printf '\n'; ui_group "静态网站和跳转（$sites 个）"
        site_print_table "$((count + 1))"
    fi
    placeholders=$(certificate_placeholder_domains 2>/dev/null)
    if [ -n "$placeholders" ]; then
        printf '\n'; ui_group '只申请了证书、还没有反代的域名'
        while IFS= read -r domain; do printf '   - %s\n' "$domain"; done <<< "$placeholders"
        ui_sub '给它们添加反代时会直接沿用已有证书。'
    fi
    proxy_print_manual_sites || failed=1
    if [ "$failed" != 0 ]; then
        printf '\n'; ui_warn '部分配置没能读取，以上列表可能不完整。'
        return 1
    fi
    return 0
)

#--------------------------------------------
# 访问密码：只存在 Caddyfile 的站点块里，由一对标记行圈出，没有另外的状态文件
#--------------------------------------------
# proxy_auth_read <域名> [Caddyfile]：结果放在 PROXY_AUTH_STATE
#   set 脚本设置的（用户名在 PROXY_AUTH_USER）；none 没有；manual 有手写的登录设置；
#   broken 标记不完整；unknown 站点找不到或写法复杂
#   PROXY_AUTH_SPAN：标记段的起止字节；没有标记段时起止相同，是可以插入的位置
proxy_auth_read() {
    local domain=${1,,} file=${2:-$CADDYFILE} span start finish result begin end
    domain=${domain%.}
    PROXY_AUTH_STATE=unknown PROXY_AUTH_USER='' PROXY_AUTH_SPAN=''
    [ -f "$file" ] && span=$(caddy_site_span "$file" "$domain" delete 2>/dev/null) || return 0
    read -r start finish <<< "$span"
    result=$(head -c "$finish" -- "$file" | tail -c "+$((start + 1))" | LC_ALL=C awk -v domain="$domain" '
        {
            begin=offset; offset+=length($0)+1
            text=$0; gsub(/^[ \t\r]+|[ \t\r]+$/, "", text)
            word=text; sub(/[ \t{].*/, "", word)
        }
        NR == 1 {if (text !~ /\{([ \t]+#.*)?$/) odd=1; insert=offset; next}
        text ~ /^# easy-caddy-auth-/ {
            if (text == "# easy-caddy-auth-begin " domain && !seen) {seen=inside=1; first=begin; next}
            if (text == "# easy-caddy-auth-end " domain && inside) {inside=0; last=offset; next}
            bad=1; next
        }
        inside {body[++count]=text; if (word ~ /^basic_?auth$/) kept=1; next}
        word ~ /^(basic_?auth|forward_auth)$/ {manual=1}
        text == "# easy-caddy-certificate-policy-end " domain {insert=offset}
        END {
            if (bad || inside || odd) {print "broken"; exit}
            if (!seen) {print (manual ? "manual" : "none"), insert, insert; exit}
            split(body[2], entry, /[ \t]+/)
            if (count != 4 || body[1] !~ /^basic_?auth \{$/ || body[3] != "}" || body[4] != "request_header -Authorization" ||
                entry[1] !~ /^[A-Za-z0-9._-]+$/ || length(entry[2]) != 60 ||
                body[2] !~ /^[^ \t]+[ \t]+\$2[aby]\$[0-9][0-9]\$[.\/A-Za-z0-9]+$/) {print (kept ? "manual" : "broken"); exit}
            print (manual ? "manual" : "set"), first, last, entry[1]
        }')
    read -r PROXY_AUTH_STATE begin end PROXY_AUTH_USER <<< "$result"
    [ -z "$end" ] || PROXY_AUTH_SPAN="$begin $end"
    [ -z "$PROXY_AUTH_SPAN" ] || PROXY_AUTH_SPAN="$((start + begin)) $((start + end))"
}

# proxy_auth_describe：把 proxy_auth_read 的结果写成一句话
proxy_auth_describe() {
    case "$PROXY_AUTH_STATE" in
        set) printf '已设置，用户名 %s' "$PROXY_AUTH_USER" ;;
        none) printf '未设置' ;;
        manual) printf '已设置（手写）' ;;
        *) printf '读不到，请检查 Caddyfile' ;;
    esac
}

# proxy_auth_editable <域名> [Caddyfile]：手写的登录设置和不完整的标记都不自动改
#   Caddy 先处理跳转再查密码，跳转设了密码也拦不住
proxy_auth_editable() {
    site_read "$1" "${2:-$CADDYFILE}"
    case "$SITE_KIND" in
        redirect) ui_warn '跳转不支持访问密码。'; return 1 ;;
        broken) site_broken_notice "$1"; return 1 ;;
    esac
    case "$PROXY_AUTH_STATE" in
        set|none) return 0 ;;
        manual) ui_warn '这个网站里已经有手写的登录设置，脚本不会改它。'; ui_sub '请用 ecaddy caddyfile 修改。' ;;
        *) ui_warn "读不到 $1 的密码设置，没有改动。"; ui_sub '请用 ecaddy caddyfile 检查这个站点。' ;;
    esac
    return 1
}

# proxy_auth_commit <域名> <用户名> <哈希>：写入标记段；用户名和哈希为空时去掉
proxy_auth_commit() {
    local domain=${1,,} user=$2 hash=$3 directive=basic_auth work begin end
    domain=${domain%.}
    if [ -n "$hash" ] && ! printf 'probe.invalid {\n    basic_auth {\n        %s %s\n    }\n}\n' "$user" "$hash" |
        caddy adapt --adapter caddyfile --config - >/dev/null 2>&1; then
        directive=basicauth   # Caddy 2.8 之前的写法
    fi
    work=$(mktemp -d) || return 1
    if ! caddy_prepare_transaction "$work"; then sudo rm -rf "$work"; return 1; fi
    proxy_auth_read "$domain" "$work/original.caddy"
    if ! proxy_auth_editable "$domain" "$work/original.caddy"; then sudo rm -rf "$work"; return 1; fi
    read -r begin end <<< "$PROXY_AUTH_SPAN"
    if ! {
        head -c "$begin" -- "$work/original.caddy" && {
            [ -z "$hash" ] || printf '%s\n' "    # easy-caddy-auth-begin $domain" "    $directive {" "        $user $hash" '    }' \
                '    request_header -Authorization' "    # easy-caddy-auth-end $domain"
        } && tail -c "+$((end + 1))" -- "$work/original.caddy"
    } > "$work/candidate.caddy"; then
        echo '错误：生成候选配置失败。'; sudo rm -rf "$work"; return 1
    fi
    if [ -n "$hash" ]; then printf '设置 %s 的访问密码\n' "$domain"
    else printf '取消 %s 的访问密码\n' "$domain"; fi > "$work/undo-action"
    caddy_commit_transaction "$work"
}

# proxy_auth_user_problem <用户名>：不能用时输出原因并返回 0
proxy_auth_user_problem() {
    if [[ ! "$1" =~ ^[A-Za-z0-9._-]{1,32}$ ]]; then printf '用户名只能用字母、数字、点、横线和下划线，最多 32 位。'
    elif [ "${1,,}" = import ]; then printf '这个用户名不能用，请换一个。'   # Caddy 会当成 import 指令
    else return 1; fi
}

# 只在 proxy_auth_set 里调用：密码从外层变量读，不作为参数传递
proxy_auth_password_problem() {
    local bytes
    bytes=$(LC_ALL=C; printf '%s' "${#password}")
    local LC_ALL=C.UTF-8
    if [[ "$password" =~ [[:cntrl:]] ]]; then printf '密码里有不能识别的字符。'
    elif [ "${#password}" -lt 8 ]; then printf '密码太短，至少 8 位。'
    elif [ "$bytes" -gt 72 ]; then printf '密码超过 72 字节，请缩短。'
    else return 1; fi
}

# proxy_auth_read_secret <变量名> <提示>
proxy_auth_read_secret() {
    printf '  '; ui_paint '1;36' '› '; printf '%s' "$2"
    IFS= read -rs "$1" || { printf '\n'; ui_warn '输入结束，已取消。'; return 1; }
    printf '\n'
}

proxy_auth_interrupted() {
    [ -z "$saved" ] || stty "$saved"
    printf '\n'
    trap - "$1"; kill -s "$1" "$BASHPID"
}

# proxy_auth_set <域名> [用户名]：读密码并写入。终端里提问；否则从标准输入读一行
#   明文只留在这个子 shell 的变量里：不导出、不进参数、不写文件（也不能用 here-string，它可能落到临时文件）
proxy_auth_set() (
    set +ax
    local +x password='' again='' hash=''
    local domain=$1 user=${2:-} problem saved=''
    if ui_interactive; then
        saved=$(stty -g 2>/dev/null) || saved=''
        trap 'proxy_auth_interrupted INT' INT
        trap 'proxy_auth_interrupted TERM' TERM
        trap 'proxy_auth_interrupted HUP' HUP
        while [ -z "$user" ]; do
            ui_read user '用户名：' || { ui_warn '输入结束，已取消。'; return 1; }
            user=$(proxy_trim "$user")
            if problem=$(proxy_auth_user_problem "$user"); then ui_warn "$problem"; user=''; fi
        done
        # 先关回显再显示提示：read -s 自己关得晚，提示一出现就输入或粘贴的内容会显示出来
        trap '[ -z "$saved" ] || stty "$saved"' EXIT
        [ -z "$saved" ] || stty -echo
        while true; do
            proxy_auth_read_secret password '密码（不显示，至少8位，最多72字节）：' || return 1
            if problem=$(proxy_auth_password_problem); then ui_warn "$problem"; continue; fi
            proxy_auth_read_secret again '再输一遍：' || return 1
            [ "$password" != "$again" ] || break
            ui_warn '两次输入不一样，请重新输入。'
        done
        [ -z "$saved" ] || stty "$saved"
    else
        IFS= read -r password || :
        if problem=$(proxy_auth_password_problem); then certificate_error "$problem"; return 1; fi
    fi
    hash=$(printf '%s\n' "$password" | caddy hash-password --algorithm bcrypt 2>/dev/null)
    password='' again=''
    problem='^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$'
    if [[ ! "$hash" =~ $problem ]]; then certificate_error 'Caddy 没能处理这个密码，没有改动。'; return 1; fi
    proxy_auth_commit "$domain" "$user" "$hash" || return 1
    ui_ok "访问密码已设置：$domain"
)

proxy_auth_off() {
    proxy_auth_read "$1"
    proxy_auth_editable "$1" || return 1
    if [ "$PROXY_AUTH_STATE" = none ]; then ui_sub "$1 没有设置访问密码。"; return 0; fi
    proxy_auth_commit "$1" '' '' || return 1
    ui_ok "访问密码已取消，任何人都能打开：$1"
}

# proxy_auth_menu <域名>：站点页和 ecaddy auth 共用；选择返回时返回 3
proxy_auth_menu() {
    local domain=$1 option
    proxy_auth_read "$domain"
    proxy_auth_editable "$domain" || return 1
    if [ "$PROXY_AUTH_STATE" = set ]; then
        ui_item 1 '换一个密码'
        ui_item 2 '取消访问密码，允许直接访问'
        ui_item 0 '返回'
        printf '\n'
        ui_read option '请选择：' || return 3
        case "$(proxy_trim "$option")" in
            1) proxy_auth_set "$domain" "$PROXY_AUTH_USER" ;;
            2) proxy_auth_off "$domain" ;;
            0|q|Q|'') return 3 ;;
            *) ui_warn "没有选项 $option，请输入菜单里的编号。"; return 1 ;;
        esac
        return $?
    fi
    ui_sub '打开这个网站时，要先输入用户名和密码。'
    ui_sub '手机 App 或 API 直接访问的网站不适合用，它们可能会连不上。'
    proxy_auth_set "$domain"
}

#--------------------------------------------
# 静态网站和跳转：只在 Caddyfile 的站点块里做标记段；登记文件里只有反代
#   （1.1.0 会把登记文件里的每一行都当成反代，改一次就会写坏这两类站点）
#--------------------------------------------
# site_text_bad <文本>：含有会改变 Caddyfile 写法的字符时返回 0
site_text_bad() {
    local LC_ALL=C pattern='[[:cntrl:]"{}\\`]'
    [[ "$1" =~ $pattern ]] && return 0
    # U+0080–U+009F：旧系统（Ubuntu 20.04）的 [[:cntrl:]] 不含这一段，按字节判断
    [[ "$1" != *$'\xc2'[$'\x80'-$'\x9f']* ]] || return 0
    LC_ALL=C.UTF-8 pattern='[[:cntrl:]]'
    [[ "$1" =~ $pattern ]]
}

# site_url_host <网址>：输出主机名（小写，不含账号、端口和结尾点）
site_url_host() {
    local host=${1#*://}
    host=${host%%[/?#]*}; host=${host##*@}
    [[ ! "$host" =~ ^(.*):[0-9]*$ ]] || host=${BASH_REMATCH[1]}
    host=${host,,}; printf '%s' "${host%.}"
}

# site_target_ok <static|redirect> <目标>：能不能安全地写进 Caddyfile
site_target_ok() {
    ! site_text_bad "$2" || return 1
    case "$1" in
        static) [[ "$2" == /* ]] ;;
        redirect)
            # Caddy 用 Unicode 空白分隔参数，比 [[:space:]] 多。按字节写：
            #   U+0085 U+00A0 U+1680 U+2000–200A U+2028 U+2029 U+202F U+205F U+3000
            local LC_ALL=C pattern=$'[ \t]|\xc2[\x85\xa0]|\xe1\x9a\x80|\xe2\x80[\x80\x81\x82\x83\x84\x85\x86\x87\x88\x89\x8a\xa8\xa9\xaf]|\xe2\x81\x9f|\xe3\x80\x80'
            [[ ! "$2" =~ $pattern ]] && [[ "$2" == http://* || "$2" == https://* ]] && [ -n "$(site_url_host "$2")" ] ;;
        *) return 1 ;;
    esac
}

# site_section <域名> <static|redirect> <目标>：输出标记段；目标不能用时不输出并返回 1
#   隐藏文件必须用具名匹配器：error */.* 404 会把所有页面都变成 404
site_section() {
    local domain=$1 kind=$2 target=$3
    validate_proxy_domain "$domain" >/dev/null && site_target_ok "$kind" "$target" || return 1
    printf '    # easy-caddy-site-begin %s %s\n' "$domain" "$kind"
    if [ "$kind" = static ]; then
        printf '    %s\n' "root * \"$target\"" '@easy_caddy_hidden {' '    path */.*' '    not path /.well-known/*' '}' \
            'error @easy_caddy_hidden 404' 'file_server'
    else
        # 只写到域名时保留访问的路径
        [[ "${target#*://}" == *[/?#]* ]] || target+='{uri}'
        printf '    redir %s\n' "$target"
    fi
    printf '    # easy-caddy-site-end %s\n' "$domain"
}

# site_read <域名> [Caddyfile]：结果放在 SITE_KIND 和 SITE_TARGET
#   static、redirect；none 没有标记段；broken 标记段被改过或站点写法认不出来
#   SITE_HINT：开始标记里写的类型，broken 时用来显示；SITE_SPAN：标记段的起止字节
site_read() {
    local domain=${1,,} file=${2:-$CADDYFILE} lines rc target
    local -a rows
    domain=${domain%.}
    SITE_KIND=none SITE_TARGET='' SITE_HINT='' SITE_SPAN=''
    [ -f "$file" ] && grep -Fq '# easy-caddy-site-' "$file" 2>/dev/null || return 0
    if ! lines=$(caddy_site_span "$file" "$domain" lines 2>/dev/null); then
        # 站点不在就是没有；写法认不出来而标记还在，按被改过处理
        caddy_site_span "$file" "$domain" check 2>/dev/null; rc=$?
        [ "$rc" != 0 ] || return 0
        SITE_HINT=$(LC_ALL=C awk -v domain="$domain" '
            $1 == "#" && $2 ~ /^easy-caddy-site-(begin|end)$/ && $3 == domain {found=1; if ($4 ~ /^(static|redirect)\r?$/) {sub(/\r$/, "", $4); hint=$4}}
            END {if (!found) exit 1; print hint}' "$file") && SITE_KIND=broken
        return 0
    fi
    mapfile -t rows < <(LC_ALL=C awk -v domain="$domain" '
        FNR == 1 {file++}
        file == 1 {if ($1 != "") {top[$1]=1; if (!low) low=$1+0; high=$1+0}; next}
        {begin=offset; offset+=length($0)+1}
        FNR < low+0 || FNR > high+0 {next}
        {text=$0; gsub(/^[ \t\r]+|[ \t\r]+$/, "", text)}
        text ~ /^# easy-caddy-site-/ {
            count=split(text, word, " ")
            if (word[4] == "static" || word[4] == "redirect") hint=word[4]
            if ((FNR in top) && !seen && count == 4 && text == "# easy-caddy-site-begin " domain " " hint) {seen=inside=1; first=begin; next}
            if ((FNR in top) && inside && text == "# easy-caddy-site-end " domain) {inside=0; last=offset; next}
            bad=1; next
        }
        inside {body[++size]=text}
        END {
            print ((bad || inside) ? "broken" : seen ? hint : "none"); print hint; print first+0, last+0
            for (i=1; i<=size; i++) print body[i]
        }' <(printf '%s\n' "$lines") "$file")
    SITE_KIND=${rows[0]:-broken} SITE_HINT=${rows[1]:-}
    case "$SITE_KIND" in
        static) target=${rows[3]:-}; target=${target#'root * "'}; target=${target%'"'} ;;
        redirect) target=${rows[3]:-}; target=${target#'redir '}; target=${target%'{uri}'} ;;
        *) return 0 ;;
    esac
    # 用取出的目标重新生成一遍，必须和文件里的完全一致
    #   末尾加 x：命令替换会吃掉结尾的空行
    if ! lines=$(site_section "$domain" "$SITE_KIND" "$target") ||
        [ "$(sed '1d;$d;s/^ *//' <<< "$lines"; printf x)" != "$(printf '%s\n' "${rows[@]:3}"; printf x)" ]; then
        SITE_KIND=broken; return 0
    fi
    SITE_TARGET=$target SITE_SPAN=${rows[2]}
}

# site_domains [Caddyfile]：按文件顺序列出有标记段的域名
site_domains() {
    local file=${1:-$CADDYFILE} domain
    [ -f "$file" ] && [ -r "$file" ] || return 0
    LC_ALL=C awk '{gsub(/^[ \t\r]+|[ \t\r]+$/, "")} /^# easy-caddy-site-(begin|end) / {if (!seen[$3]++) print $3}' "$file" |
        while IFS= read -r domain; do
            validate_proxy_domain "$domain" >/dev/null 2>&1 || continue
            site_read "$domain" "$file"
            [ "$SITE_KIND" = none ] || printf '%s\n' "$domain"
        done
}

# site_has_static [Caddyfile]
site_has_static() {
    local domain
    while IFS= read -r domain; do
        site_read "$domain" "${1:-$CADDYFILE}"
        [ "$SITE_HINT" != static ] || return 0
    done < <(site_domains "${1:-$CADDYFILE}")
    return 1
}

# site_label：把 site_read 的结果写成名称
site_label() {
    local name=站点
    case "$SITE_HINT" in static) name=静态网站 ;; redirect) name=跳转 ;; esac
    [ "$SITE_KIND" != broken ] || name+='（设置被手动改过）'
    printf '%s' "$name"
}

site_broken_notice() {
    ui_warn "$1 的设置被手动改过，脚本不敢自动改。"
    ui_sub '请用 ecaddy caddyfile 直接修改。'
}

# site_directory_class <解析后的目录>：ok、wide 范围太大、system 系统目录、tmp
#   末尾补上 / 再比较，/etcetera 才不会被当成 /etc
site_directory_class() {
    case "$1/" in
        /usr/share/nginx/html/*|/usr/share/caddy/*|/usr/local/nginx/html/*|/usr/local/openresty/nginx/html/*|/var/www/*) printf ok ;;
        /tmp/*|/var/tmp/*) printf tmp ;;
        //|/home/|/var/|/opt/|/mnt/|/media/|/www/) printf wide ;;
        /root/*|/etc/*|/proc/*|/sys/*|/dev/*|/boot/*|/run/*|/usr/*|/var/*|/bin/*|/sbin/*|/lib/*|/lib64/*|/www/server/*) printf system ;;
        /home/*/*/*) printf ok ;;
        /home/*) printf wide ;;
        *) printf ok ;;
    esac
}

# site_directory_readable <目录>：Caddy 的运行用户能不能读；0 能，1 不能，2 判断不了
site_directory_readable() {
    # 用 su（不带 -）切到 root 时，PATH 里可能没有 runuser 所在的 /usr/sbin
    local user PATH=$PATH:/usr/sbin:/sbin
    command -v systemctl >/dev/null 2>&1 && user=$(timeout 5 systemctl show caddy -p User --value 2>/dev/null) || return 2
    [ -n "$user" ] || return 0
    user=$(id -un -- "$user" 2>/dev/null) || return 2
    [ "$user" != root ] || return 0
    command -v runuser >/dev/null 2>&1 || return 2
    runuser -u "$user" -- test -r "$1" -a -x "$1" 2>/dev/null && return 0
    # 分清是目录读不了，还是 runuser 自己用不了
    runuser -u "$user" -- true 2>/dev/null || return 2
    return 1
}

# site_directory_check <目录> <域名>：不能公开时说明原因并返回 1
site_directory_check() {
    local real
    if [ ! -d "$1" ] || ! real=$(realpath -e -- "$1" 2>/dev/null); then ui_warn "没有这个目录：$1"; return 1; fi
    case "$(site_directory_class "$real")" in
        ok) ;;
        wide) ui_warn '这个目录范围太大，会公开不该公开的文件。请选里面具体的网站目录。'; return 1 ;;
        tmp) ui_warn 'Caddy 看不到 /tmp 里的文件（系统给它单独隔离了一份）。请换个目录。'; return 1 ;;
        *) ui_warn "这里是系统目录，不能公开。建议把网站文件放到 /var/www/$2。"; return 1 ;;
    esac
    site_directory_readable "$1"
    [ "$?" = 1 ] || return 0
    ui_warn 'Caddy 没有权限读取这个目录。'
    ui_sub "可以把文件放到 /var/www/$2，或给它读取权限。"
    return 1
}

# site_directory_notes <目录>：不拦，只提醒
site_directory_notes() {
    local real link target status='' deadline=$((SECONDS + 5))
    local -a outside=()
    [ -e "$1/index.html" ] || ui_warn '目录里没有 index.html，打开首页会显示 404。'
    real=$(realpath -e -- "$1" 2>/dev/null) || return 0
    # 点开头的不会公开，不用查
    while IFS= read -r -d '' link; do
        if [[ "$link" == end=* ]]; then status=${link#end=}; break; fi
        [ "$SECONDS" -lt "$deadline" ] || break
        target=$(realpath -e -- "$link" 2>/dev/null) || continue
        [[ "$target/" != "$real/"* ]] || continue
        outside+=("$link → $target")
        [ "${#outside[@]}" -lt 3 ] || { status=0; break; }
    done < <(timeout 5 find -P "$1/" -mindepth 1 -name '.*' ! -name .well-known -prune -o -type l -print0 2>/dev/null; printf 'end=%s\0' "$?")
    if [ "${#outside[@]}" -gt 0 ]; then
        ui_warn '有链接指到了目录外，那些文件也会公开：'
        for link in "${outside[@]}"; do ui_sub "${link//[[:cntrl:]]/?}"; done
    fi
    [ "$status" = 0 ] || ui_warn '文件太多，没有查完有没有链接指到目录外。'
}

# site_target_from <static|redirect> <输入> <域名>：整理并检查，结果放在 SITE_NEW；不能用时说明原因并返回 1
site_target_from() {
    local value host port
    SITE_NEW=''
    value=$(proxy_trim "$2"; printf x); value=${value%x}
    if [ "$1" = static ]; then
        [[ "$value" != '~/'* || "${HOME:-}" != /* ]] || value=$HOME/${value#'~/'}
        if [[ "$value" != /* ]]; then ui_warn '请填完整路径，例如 /var/www/site。'; return 1; fi
        if site_text_bad "$value"; then ui_warn '目录名里有不能用的字符：引号、大括号、反斜杠。'; return 1; fi
        # Caddy 按字面处理 ..，内核按链接处理；先按字面整理好，检查的才是 Caddy 会打开的那个目录
        value=$(realpath -ms -- "$value") && site_directory_check "$value" "$3" || return 1
    else
        case "${value,,}" in http://*|https://*) host=${value%%://*}; value=${host,,}://${value#*://} ;; esac
        if ! site_target_ok redirect "$value"; then
            if ! site_target_ok redirect "https://x/$value"; then ui_warn '网址里有不能用的字符：空格、引号、大括号、反斜杠。'
            else ui_warn '网址要以 http:// 或 https:// 开头，例如 https://new.example.com'; fi
            return 1
        fi
        [[ ! "${value#*://}" =~ ^[^/?#]+/$ ]] || value=${value%/}
        # 同一个域名的其他端口是另一个服务，可以跳；80 和 443 都会回到这个站点
        host=${value#*://}; host=${host%%[/?#]*}; port=443
        [[ ! "$host" =~ :([0-9]+)$ ]] || port=$((10#${BASH_REMATCH[1]}))
        host=${3,,}
        if [ "$(site_url_host "$value")" = "${host%.}" ] && { [ "$port" = 80 ] || [ "$port" = 443 ]; }; then
            ui_warn '不能跳转到自己。'; return 1
        fi
    fi
    SITE_NEW=$value
}

# site_domain_free <域名> <proxy|site>：能不能给它新增站点；不能时说明原因并返回 1
#   “单独申请证书”留下的占位站点可以直接沿用
site_domain_free() {
    local domain=$1 use=$2 tmp note='添加后会直接沿用这张证书'
    if [ "$use" = site ] && proxy_registry_upstream "$domain" >/dev/null; then
        ui_warn "$domain 已经是反向代理。要换成别的用途，请先删除反代。"; return 1
    fi
    [ -f "$CADDYFILE" ] || return 0
    site_read "$domain"
    case "$SITE_KIND" in
        static|redirect)
            if [ "$use" = proxy ]; then ui_warn "$domain 现在是$(site_label)，请先删除它再添加反代。"
            else ui_warn "$domain 已经是$(site_label)。"; ui_sub '要改的话，请在列表里选它。'; fi
            return 1 ;;
    esac
    caddy_site_span "$CADDYFILE" "$domain" check 2>/dev/null
    [ "$?" = 10 ] || return 0
    tmp=$(mktemp) || return 1
    if caddy_site_text "$CADDYFILE" "$domain" > "$tmp" && certificate_site_is_placeholder "$tmp" "$domain"; then
        rm -f -- "$tmp"
        [ "$use" != proxy ] || note='添加反代后会直接沿用这张证书'
        ui_sub "这个域名之前单独申请过证书，$note。"
        return 0
    fi
    rm -f -- "$tmp"
    ui_warn "Caddyfile 里已有 $domain 的手写站点，脚本不会覆盖它。"
    ui_sub '请先在菜单 9 修改或删除这个站点，再添加。'
    return 1
}

# site_apply <域名> <static|redirect> <目标> <add|replace>：replace 只换标记段，其余逐字节不变
site_apply() {
    local domain=$1 kind=$2 target=$3 mode=$4 work rc begin end name=静态网站 field=目录
    [ "$kind" = static ] || { name=跳转 field=网址; }
    work=$(mktemp -d) || return 1
    if ! caddy_prepare_transaction "$work"; then sudo rm -rf "$work"; return 1; fi
    if PROXY_CONFIG_FILE=$work/original.registry proxy_registry_upstream "$domain" >/dev/null; then
        ui_warn "$domain 已经是反向代理。要换成别的用途，请先删除反代。"; sudo rm -rf "$work"; return 1
    fi
    if ! site_section "$domain" "$kind" "$target" > "$work/section"; then
        echo '错误：生成候选配置失败。'; sudo rm -rf "$work"; return 1
    fi
    if [ "$mode" = replace ]; then
        site_read "$domain" "$work/original.caddy"
        if [ "$SITE_KIND" != "$kind" ]; then site_broken_notice "$domain"; sudo rm -rf "$work"; return 1; fi
        read -r begin end <<< "$SITE_SPAN"
        caddy_replace_lines "$work/original.caddy" "$begin" "$end" < "$work/section" > "$work/candidate.caddy" ||
            { echo '错误：生成候选配置失败。'; sudo rm -rf "$work"; return 1; }
        printf '把 %s 的%s改为 %s\n' "$domain" "$([ "$kind" = static ] && printf 目录 || printf 跳转)" "$target" > "$work/undo-action"
    else
        caddy_site_span "$work/original.caddy" "$domain" check; rc=$?
        if [ "$rc" = 10 ] && ! proxy_adopt_placeholder "$work" "$domain"; then
            site_domain_free "$domain" site; sudo rm -rf "$work"; return 1
        fi
        [ "$rc" = 0 ] || [ "$rc" = 10 ] || { sudo rm -rf "$work"; return 1; }
        if ! {
            if [ -s "$work/candidate.caddy" ] && [ -n "$(tail -c 1 "$work/candidate.caddy")" ]; then printf '\n'; fi
            printf '%s {\n' "$domain"
            if [ -s "$work/policy.txt" ]; then cat -- "$work/policy.txt"; fi
            cat -- "$work/section" && printf '}\n'
        } >> "$work/candidate.caddy"; then
            echo '错误：生成候选配置失败。'; sudo rm -rf "$work"; return 1
        fi
        printf '添加%s %s\n' "$name" "$domain" > "$work/undo-action"
    fi
    caddy_commit_transaction "$work" || return 1
    if [ "$mode" = replace ]; then ui_ok "$field已更换：https://$domain → $target"
    else ui_ok "$name已添加：https://$domain → $target"; fi
}

# site_ask_target <static|redirect> <域名>：循环读取直到合法，结果放在 SITE_NEW
site_ask_target() {
    local input prompt='目录：'
    if [ "$1" = static ]; then
        ui_sub '填服务器上的目录，例如 /var/www/site'
        ui_sub '不显示文件列表。以点开头的文件和目录（如 .git、.env）不会公开，/.well-known/ 下的内容除外。'
    else
        prompt='网址：'
        ui_sub '例如 https://new.example.com'
        ui_sub '网址只写到域名时，会保留访问的路径；写了路径，就都跳到那个地址。'
    fi
    while true; do
        ui_read input "$prompt" || { ui_warn '输入结束，已取消。'; return 1; }
        ! site_target_from "$1" "$input" "$2" || return 0
    done
}

site_show_plan() {
    printf '\n'
    ui_group '请核对以下内容'
    printf '  '; ui_paint '1;96' "https://$2"; printf '  →  '; ui_paint '1' "$SITE_NEW"; printf '\n'
    [ "$1" != static ] || site_directory_notes "$SITE_NEW"
    printf '\n'
}

# site_wizard <static|redirect>：交互式添加
site_wizard() {
    local kind=$1 domain
    if [ "$kind" = static ]; then ui_sub '访问者打开 https://你的域名 时，看到这个目录里的文件。'
    else ui_sub '访问者打开 https://你的域名 时，跳到别的网址。'; fi
    printf '\n'
    proxy_read_domain || return 1
    domain=$PROXY_DOMAIN
    site_domain_free "$domain" site || return 1
    proxy_dns_hint "$domain" 网站
    printf '\n'
    if [ "$kind" = static ]; then ui_group '第 2 步：网站目录'; else ui_group '第 2 步：跳到哪个网址'; fi
    site_ask_target "$kind" "$domain" || return 1
    site_show_plan "$kind" "$domain"
    ui_confirm '回车添加，输入 n 取消：' || return 1
    site_apply "$domain" "$kind" "$SITE_NEW" add || return 1
    undo_hint
    ! certificate_copy_registered "$domain" || sync_certificates "$domain"
    certificate_watch_domain "$domain"
}

# site_unchanged <static|redirect>
site_unchanged() {
    if [ "$1" = static ]; then ui_sub '目录没有变化，无需修改。'; else ui_sub '网址没有变化，无需修改。'; fi
}

# site_change <域名>：站点页的“更换目录 / 更换网址”
site_change() {
    local domain=$1 kind old
    site_read "$domain"; kind=$SITE_KIND old=$SITE_TARGET
    case "$kind" in static|redirect) ;; *) site_broken_notice "$domain"; return 1 ;; esac
    ui_field '当前：' "https://$domain  →  $old"
    printf '\n'
    site_ask_target "$kind" "$domain" || return 1
    if [ "$SITE_NEW" = "$old" ]; then site_unchanged "$kind"; return 0; fi
    site_show_plan "$kind" "$domain"
    ui_confirm '回车修改，输入 n 取消：' || return 1
    site_apply "$domain" "$kind" "$SITE_NEW" replace || return 1
    undo_hint
}

# site_command <static|redirect> <域名> <目标>：命令行入口；同类的已经有了就更换
site_command() {
    local kind=$1 domain=$2 mode=add old=''
    if ! proxy_registry_upstream "$domain" >/dev/null; then
        site_read "$domain"
        case "$SITE_KIND" in
            "$kind") mode=replace old=$SITE_TARGET ;;
            broken) site_broken_notice "$domain"; return 1 ;;
        esac
    fi
    [ "$mode" = replace ] || site_domain_free "$domain" site || return 1
    site_target_from "$kind" "$3" "$domain" || return 1
    if [ "$SITE_NEW" = "$old" ]; then site_unchanged "$kind"; return 0; fi
    [ "$kind" != static ] || site_directory_notes "$SITE_NEW"
    site_apply "$domain" "$kind" "$SITE_NEW" "$mode" || return 1
    [ "$mode" = replace ] || printf '证书由 Caddy 自动申请；查看进度：ecaddy cert ls\n'
}

# site_print_table <起始编号>
site_print_table() {
    local index=$1 domain text
    while IFS= read -r domain; do
        printf ' %3s  ' "$index"; ui_paint '1;96' "https://$domain"; printf '\n'
        index=$((index+1))
        site_read "$domain"
        text=$(site_label)${SITE_TARGET:+  $SITE_TARGET}
        proxy_auth_read "$domain"
        case "$SITE_KIND:$PROXY_AUTH_STATE" in static:set|static:manual) text+='  需要密码' ;; esac
        _ui_block '' '       ' '' "$text"
    done < <(site_domains)
}

# 菜单 19；输入结束时返回 1
site_menu() {
    local input
    local -a domains
    while true; do
        ui_page '静态网站和跳转'
        mapfile -t domains < <(site_domains)
        if [ "${#domains[@]}" = 0 ]; then ui_sub '还没有。'; else site_print_table 1; fi
        printf '\n'
        ui_item a '添加静态网站'
        ui_item b '添加跳转'
        ui_item 0 '返回'
        ui_read input '输入编号管理，或选 a / b：' || return 1
        input=$(proxy_trim "$input")
        case "$input" in
            a|A) ui_page '添加静态网站'; caddy_require_installed && site_wizard static ;;
            b|B) ui_page '添加跳转'; caddy_require_installed && site_wizard redirect ;;
            0|q|Q) return 0 ;;
            '') continue ;;
            *)
                if [[ "$input" =~ ^[0-9]{1,6}$ ]] && [ "$((10#$input))" -ge 1 ] && [ "$((10#$input))" -le "${#domains[@]}" ]; then
                    proxy_site_menu "${domains[10#$input - 1]}"; continue
                fi
                ui_warn "没有选项 $input，请输入菜单里的编号。" ;;
        esac
        ui_pause || return 1
    done
}

#--------------------------------------------
# 接管手写站点：只接脚本自己也会这样写的反代；块里其他内容一个字都不改
#--------------------------------------------
# adopt_sites [Caddyfile]：列出还没由脚本管理、写了 reverse_proxy 或 import 的站点
#   每行：地址数 顶层反代数 内层反代数 import 数 顶层反代的行号 地址…
adopt_sites() {
    local file=${1:-$CADDYFILE} count top nested imports line names domain
    [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 0
    # 整个文件里有认不出的写法时也列出来，由 adopt_inspect 说明原因
    caddy_site_span "$file" '' list 2>/dev/null | while read -r count top nested imports line names; do
        [ "$((top + nested + imports))" -gt 0 ] || continue
        if [ "$count" = 1 ] && domain=$(proxy_normalize_domain "$names"); then
            proxy_registry_upstream "$domain" >/dev/null && continue
            site_read "$domain" "$file"; [ "$SITE_KIND" = none ] || continue
        fi
        printf '%s\n' "$count $top $nested $imports $line $names"
    done
}

# adopt_inspect <Caddyfile> <adopt_sites 的一行>：能接管返回 0，否则原因放在 ADOPT_REASON
#   ADOPT_DOMAIN 域名，ADOPT_LINE 反代在第几行，ADOPT_OLD 原来的一行，ADOPT_UPSTREAM 接管后的后端
adopt_inspect() {
    local file=$1 count top nested imports names text word more new local_host='(localhost|127\.0\.0\.1|\[::1\])' port='[1-9][0-9]{0,4}'
    read -r count top nested imports ADOPT_LINE names <<< "$2"
    ADOPT_DOMAIN=$names ADOPT_OLD='' ADOPT_UPSTREAM='' ADOPT_REASON=''
    if [ "$count" != 1 ]; then ADOPT_REASON='一个站点写了多个域名'; return 1; fi
    text=${names#[Hh][Tt][Tt][Pp][Ss]://}
    if [[ "$text" != *'{'* && "$text" != *://* ]] && { [[ "$text" == *[/*]* ]] || [[ "$text" =~ ^([^:]*|\[.*\]):[0-9-]*$ ]]; }; then
        ADOPT_REASON='地址里带端口、路径或通配符'; return 1
    fi
    ADOPT_REASON='写法太特殊，脚本认不出来'
    [[ "$text" != *://* ]] && ADOPT_DOMAIN=$(proxy_normalize_domain "$text") || { ADOPT_DOMAIN=$names; return 1; }
    if [ "$imports" != 0 ]; then ADOPT_REASON='里面用了 import'; return 1; fi
    if [ "$top" != 1 ] || [ "$nested" != 0 ]; then ADOPT_REASON='有不止一个反代，或反代写在 handle 里'; return 1; fi
    caddy_site_span "$file" "$ADOPT_DOMAIN" delete >/dev/null 2>&1 || return 1
    text=$(proxy_trim "$(sed -n "${ADOPT_LINE}p" -- "$file")")
    read -r word new more <<< "$text"
    [ "$word" = reverse_proxy ] || return 1
    if [ -n "$more" ]; then
        [[ "$more" != '#'* ]] || return 1
        ADOPT_REASON='反代带有额外设置'
        # 其他地址：必须已经和脚本的写法一样
        [ "$more" = '{' ] && validate_remote_upstream "$new" >/dev/null && ! upstream_is_loopback "$new" &&
            proxy_replace_backend "$file" /dev/null "$ADOPT_DOMAIN" "$new" "$new" || return 1
        ADOPT_UPSTREAM=$new ADOPT_REASON=''; return 0
    fi
    if [ "$new" = '{' ] || [[ "$new" == [/@*]* ]]; then ADOPT_REASON='反代带有额外设置'; return 1; fi
    if [[ "$new" =~ ^$local_host:$port$ ]]; then new=http://$new
    elif [[ "$new" =~ ^:$port$ ]]; then new=http://127.0.0.1$new
    elif [[ "$new" =~ ^https?://$local_host(:$port)?$ ]]; then :
    else
        # 能认出来的其他地址单独说明；裸端口、带路径、h2c://、占位符等都算特殊写法
        [[ "$new" == *://* ]] || new=http://$new
        [[ ! "$new" =~ ^http://($local_host|[0-9]*)$ ]] && validate_remote_upstream "$new" >/dev/null &&
            ! upstream_is_loopback "$new" && ADOPT_REASON='后端是其他地址，接管会改变发给它的 Host'
        return 1
    fi
    validate_remote_upstream "$new" >/dev/null || return 1
    [ "$text" = "reverse_proxy $new" ] || ADOPT_OLD=$text
    ADOPT_UPSTREAM=$new ADOPT_REASON=''
}

# caddy_same_config <文件> <文件>：转换成 JSON 后是否完全相同
#   复制到 Caddyfile 旁边再转换，里面的相对路径才对得上
caddy_same_config() (
    local copy first second
    copy=$(sudo mktemp "$(dirname -- "$CADDYFILE")/.easy-caddy-validate.XXXXXX") || return 1
    trap 'sudo rm -f -- "$copy"' EXIT
    cat -- "$1" > "$copy" && first=$(caddy_config_json "$copy") &&
        cat -- "$2" > "$copy" && second=$(caddy_config_json "$copy") && [ -n "$first" ] && [ "$first" = "$second" ]
)

# adopt_candidate <输入> <输出>：按 adopt_inspect 的结果生成候选；接管后实际连接的地址不能变
adopt_candidate() {
    local begin end
    if [ -z "$ADOPT_OLD" ]; then cat -- "$1" > "$2"; return; fi
    begin=$(head -n "$((ADOPT_LINE - 1))" -- "$1" | wc -c) && end=$(head -n "$ADOPT_LINE" -- "$1" | wc -c) || return 1
    printf '    reverse_proxy %s\n' "$ADOPT_UPSTREAM" | caddy_replace_lines "$1" "$begin" "$end" > "$2" || return 1
    # :3000 只连得到 IPv4，写成 127.0.0.1:3000 行为不变，但 JSON 不同
    [[ "$ADOPT_OLD" =~ ^reverse_proxy[[:space:]]+:[0-9]+$ ]] || caddy_same_config "$1" "$2"
}

# adopt_site <域名> [yes]
adopt_site() (
    local domain=$1 confirm=${2:-ask} work entry found=no
    if site_known "$domain"; then ui_warn "$domain 已经由脚本管理，不用接管。"; return 1; fi
    work=$(mktemp -d) || return 1
    trap 'sudo rm -rf -- "$work"' EXIT
    caddy_prepare_transaction "$work" || return 1
    while IFS= read -r entry; do
        adopt_inspect "$work/original.caddy" "$entry"
        case ", ${entry#* * * * * }, " in *", $domain, "*) found=yes ;; esac
        [ "$ADOPT_DOMAIN" != "$domain" ] || found=yes
        [ "$found" = no ] || break
    done < <(adopt_sites "$work/original.caddy")
    if [ "$found" = no ]; then ui_warn "没有找到这个手写的反代：$domain"; return 1; fi
    if [ -z "$ADOPT_REASON" ] && { ! adopt_candidate "$work/original.caddy" "$work/candidate.caddy" ||
        ! proxy_replace_backend "$work/candidate.caddy" /dev/null "$domain" "$ADOPT_UPSTREAM" "$ADOPT_UPSTREAM"; }; then
        ADOPT_REASON='写法太特殊，脚本认不出来'
    fi
    if [ -n "$ADOPT_REASON" ]; then ui_warn "不能接管 $domain：$ADOPT_REASON。"; return 1; fi
    ui_sub '接管后，可以用脚本改后端、设密码、删除这个站点。'
    printf '  '; ui_paint '1;96' "$domain"; printf '  →  '; ui_paint '1' "$ADOPT_UPSTREAM"; printf '\n'
    if [ -n "$ADOPT_OLD" ]; then
        printf '  会改这一行：\n    - %s\n    + reverse_proxy %s\n  其他内容不动。\n' "$ADOPT_OLD" "$ADOPT_UPSTREAM"
    else printf '  Caddyfile 不用改。\n'; fi
    [ "$confirm" = yes ] || ui_confirm '回车接管，输入 n 取消：' || return 1
    if ! {
        if [ -s "$work/candidate.registry" ] && [ -n "$(tail -c 1 "$work/candidate.registry")" ]; then printf '\n'; fi
        printf '%s -> %s\n' "$domain" "$ADOPT_UPSTREAM"
    } >> "$work/candidate.registry"; then echo '错误：生成候选注册表失败。'; return 1; fi
    printf '接管 %s\n' "$domain" > "$work/undo-action"
    # 提交失败时目录里可能是恢复材料，由它自己决定删不删
    trap - EXIT
    caddy_commit_transaction "$work" || return 1
    ui_ok "已接管：$domain"
    undo_hint
)

# adopt_list：列出能接管的（编号，域名放在 ADOPT_CHOICES）和不能接管的原因
adopt_list() {
    local entry index
    local -a refused=() backends=()
    ADOPT_CHOICES=()
    while IFS= read -r entry; do
        if adopt_inspect "$CADDYFILE" "$entry"; then
            ADOPT_CHOICES+=("$ADOPT_DOMAIN"); entry=${ADOPT_OLD:-reverse_proxy $ADOPT_UPSTREAM}; backends+=("$(proxy_trim "${entry#reverse_proxy}")")
        else refused+=("${entry#* * * * * }"$'\t'"$ADOPT_REASON"); fi
    done < <(adopt_sites)
    if [ "${#ADOPT_CHOICES[@]}" = 0 ]; then ui_sub '没有可以接管的手写站点。'
    else
        ui_group "可以接管（${#ADOPT_CHOICES[@]} 个）"
        for index in "${!ADOPT_CHOICES[@]}"; do
            printf ' %3s  ' "$((index + 1))"; ui_paint '1;96' "https://${ADOPT_CHOICES[index]}"; printf '\n'
            _ui_block '' '       ' '' "→ ${backends[index]}"
        done
    fi
    [ "${#refused[@]}" -gt 0 ] || return 0
    printf '\n'; ui_group "不能接管（${#refused[@]} 个）"
    for entry in "${refused[@]}"; do
        _ui_block '' '   - ' '' "${entry%%$'\t'*}"
        _ui_block 90 '     ' '' "${entry#*$'\t'}"
    done
}

# 查看反向代理里输入 m；输入结束时返回 1
adopt_menu() {
    local input
    while true; do
        ui_page '接管手写站点'
        adopt_list
        printf '\n'
        if [ "${#ADOPT_CHOICES[@]}" = 0 ]; then ui_pause; return; fi
        ui_read input '输入编号接管，回车返回：' || return 1
        input=$(proxy_trim "$input")
        if [ -z "$input" ] || [ "$input" = 0 ]; then return 0; fi
        printf '\n'
        if [[ "$input" =~ ^[0-9]{1,6}$ ]] && [ "$((10#$input))" -ge 1 ] && [ "$((10#$input))" -le "${#ADOPT_CHOICES[@]}" ]; then
            adopt_site "${ADOPT_CHOICES[10#$input - 1]}"
        else ui_warn "请输入 1-${#ADOPT_CHOICES[@]} 之间的编号。"; fi
        ui_pause || return 1
    done
}

# site_has_manual <域名> [登记的后端]：站点块里除了脚本生成的内容，还有没有别的
site_has_manual() {
    local domain=${1,,} upstream=${2:-} text expected='' auth=no site=no
    domain=${domain%.}
    text=$(caddy_site_text "$CADDYFILE" "$domain") || return 1
    [ -z "$upstream" ] || expected=$(build_proxy_block "$domain" "$upstream" | sed '1d;$d;s/^ *//')
    proxy_auth_read "$domain"; [ "$PROXY_AUTH_STATE" != set ] || auth=yes
    site_read "$domain"; case "$SITE_KIND" in static|redirect) site=yes ;; esac
    text=$(LC_ALL=C awk -v domain="$domain" -v auth="$auth" -v site="$site" '
        {text=$0; gsub(/^[ \t\r]+|[ \t\r]+$/, "", text)}
        NR == 1 {if (text !~ /\{$/) print text; next}
        text == "" {next}
        text == "# easy-caddy-certificate-policy-begin " domain {inside="certificate-policy"; next}
        auth == "yes" && text == "# easy-caddy-auth-begin " domain {inside="auth"; next}
        site == "yes" && index(text, "# easy-caddy-site-begin " domain " ") == 1 {inside="site"; next}
        inside != "" && text == "# easy-caddy-" inside "-end " domain {inside=""; next}
        inside == "certificate-policy" && text !~ /^(tls .*|renewal_window_ratio .*|\}|# Waiting for the first certificate .*)$/ {print text; next}
        inside != "" {next}
        {print text}' <<< "$text" | sed '$d')
    [ "$text" != "$expected" ]
}

#--------------------------------------------
# 单个站点：摘要（ecaddy info 与站点页共用）和管理页，用于反代、静态网站和跳转
#--------------------------------------------
# site_known <域名>：是不是脚本管理的站点；类型放在 SITE_KIND（反代为 proxy）
site_known() {
    if proxy_registry_upstream "$1" >/dev/null; then SITE_KIND=proxy SITE_HINT='' SITE_TARGET=''; return 0; fi
    site_read "$1"
    [ "$SITE_KIND" != none ]
}

# proxy_site_summary <域名>：后端（或类型、目录、网址）、证书、复制、密码各一行；证书没下来时附上原因
proxy_site_summary() {
    local domain=$1 name=${1,,} upstream root cert rc times expires starts copy hint=''
    name=${name%.}
    if upstream=$(proxy_registry_upstream "$domain"); then
        printf '  '; ui_paint 90 '后端'; printf '  %s  ' "$upstream"
        ui_status_paint "$(proxy_backend_status "$upstream")"; printf '\n'
    else
        site_known "$domain" || return 1
        hint=$SITE_HINT
        printf '  '; ui_paint 90 '类型'; printf '  %s\n' "$(site_label)"
        case "$SITE_KIND" in
            static)
                printf '  '; ui_paint 90 '目录'; printf '  %s\n' "$SITE_TARGET"
                if [ ! -d "$SITE_TARGET" ]; then ui_warn "没有这个目录：$SITE_TARGET"
                else
                    site_directory_readable "$SITE_TARGET"
                    [ "$?" != 1 ] || ui_warn 'Caddy 没有权限读取这个目录。'
                fi ;;
            redirect) printf '  '; ui_paint 90 '网址'; printf '  %s\n' "$SITE_TARGET" ;;
        esac
    fi

    printf '  '; ui_paint 90 '证书'; printf '  '
    rc=1
    if root=$(certificate_storage_root 2>/dev/null); then
        cert=$(certificate_select_pair "$root" "$name" 2>/dev/null); rc=$?
    fi
    if [ "$rc" = 0 ] && times=$(certificate_pair_valid "$cert" "${cert%.crt}.key" "$name" 2>/dev/null); then
        read -r expires starts <<< "$times"
        ui_say 32 "有效，还剩 $(((expires - $(date +%s)) / 86400)) 天"
    elif [ "$rc" != 2 ]; then ui_say 33 '暂时读不到证书状态'
    elif [ -n "$(certificate_candidates "$root" "$name" 2>/dev/null | tr '\0' '\n')" ]; then
        ui_say 33 '已有证书不能使用（过期、尚未生效或配对异常）'
    else
        ui_say 33 '正在等待签发'
        CERT_FAILURE_STATE=''
        certificate_failure_show "$name"
    fi

    certificate_copy_registered "$name" 2>/dev/null; rc=$?
    case "$rc" in
        0) if copy=$(certificate_read_directory 2>/dev/null); then copy=$copy/$name; else copy='已开启，但还没有设置复制目录'; fi ;;
        1) copy='未开启' ;;
        *) copy='暂时读不到复制设置' ;;
    esac
    printf '  '; ui_paint 90 '证书复制'; printf '  %s\n' "$copy"
    [ "$hint" != redirect ] || return 0
    proxy_auth_read "$name"
    printf '  '; ui_paint 90 '访问密码'; printf '  %s\n' "$(proxy_auth_describe)"
}

# proxy_site_menu <域名>：站点管理页；删除成功或返回时结束
proxy_site_menu() {
    local domain=$1 option label kind hint change skip
    while site_known "$domain"; do
        kind=$SITE_KIND hint=$SITE_HINT change=更换目录 skip=0
        [ "$kind" != proxy ] || change=更换后端
        # 跳转没有“访问密码”，后面的编号往前移一位
        [ "$hint" != redirect ] || { change=更换网址; skip=1; }
        ui_page "$domain"
        proxy_site_summary "$domain"
        printf '\n'
        ui_item 1 "$change"
        if [ "$skip" = 0 ]; then
            proxy_auth_read "$domain"; label=$(proxy_auth_describe)
            ui_item 2 '访问密码' "${label%，用户名 *}"
        fi
        ui_item "$((3 - skip))" '证书设置' '续签 / 复制'
        ui_item "$((4 - skip))" '查看日志'
        ui_item "$((5 - skip))" '删除站点'
        ui_item 0 '返回'
        printf '\n'
        ui_read option '请选择：' || return 0
        option=$(proxy_trim "$option"); label=$option
        [[ ! "$option" =~ ^[2-5]$ ]] || label=$((option + skip))
        case "$label" in
            1) ui_page "$change"
                if [ "$kind" = proxy ]; then proxy_edit_domain "$domain"; else site_change "$domain"; fi ;;
            2) ui_page '访问密码'; proxy_auth_menu "$domain"; [ "$?" != 3 ] || continue ;;
            3) proxy_site_certificate_menu "$domain" || continue ;;
            4) ui_page '查看日志'; certificate_show_logs "$domain" ;;
            5) ui_page '删除站点'; delete_reverse_proxy "$domain" ;;
            0|q|Q) return 0 ;;
            '') continue ;;
            *) ui_warn "没有选项 $option，请输入菜单里的编号。" ;;
        esac
        ui_pause || return 0
    done
}

# 站点页的“证书设置”；没有执行操作时返回 1
proxy_site_certificate_menu() {
    local name=${1,,} option registered label='开启自动复制'
    name=${name%.}
    certificate_copy_registered "$name"; registered=$?
    [ "$registered" != 0 ] || label='停止自动复制'
    ui_page '证书设置'
    ui_sub "$name"
    printf '\n'
    ui_item 1 '自动续签'
    ui_item 2 "$label"
    ui_item 0 '返回'
    printf '\n'
    ui_read option '请选择：' || return 1
    case "$(proxy_trim "$option")" in
        1) certificate_renewal_domain "$name" ;;
        2) if [ "$registered" = 0 ]; then certificate_copy_cancel "$name"
           else certificate_copy_enable "$name" yes; fi ;;
        0|q|Q|'') return 1 ;;
        *) ui_warn "没有选项 $option，请输入菜单里的编号。" ;;
    esac
    return 0
}

# 菜单 2：交互终端里可以输入编号进入站点页；其他情况只显示列表
proxy_browse_menu() {
    local input index manual prompt
    local -a domains
    while true; do
        ui_page '管理站点'
        show_reverse_proxies
        mapfile -t domains < <(proxy_registry_domains; site_domains)
        # 只有 import 的站点看不出有没有反代，不为它提示接管
        manual=$(adopt_sites | awk '$2 + $3 > 0') prompt='输入编号管理，回车返回：'
        [ -z "$manual" ] || prompt='编号管理，m 接管手写站点，回车返回：'
        if ! ui_interactive || [ "${#domains[@]}$manual" = 0 ]; then ui_pause; return $?; fi
        printf '\n'
        while true; do
            ui_read input "$prompt" || return 0
            input=$(proxy_trim "$input")
            if [ -z "$input" ] || [ "$input" = 0 ]; then return 0; fi
            if [ -n "$manual" ] && [ "${input,,}" = m ]; then adopt_menu || return 0; continue 2; fi
            if [[ "$input" =~ ^[0-9]{1,6}$ ]]; then
                index=$((10#$input))
                [ "$index" -lt 1 ] || [ "$index" -gt "${#domains[@]}" ] || break
            fi
            if [ "${#domains[@]}" = 0 ]; then ui_warn '请输入 m，或直接回车返回。'
            else ui_warn "请输入 1-${#domains[@]} 之间的编号。"; fi
        done
        proxy_site_menu "${domains[index-1]}"
    done
}

#--------------------------------------------
# 从当前 Caddyfile 中按块删除指定域名的 site 块
# 用法：remove_proxy_block <域名>
# 说明：域名按字面比较（不用正则，域名里的 . 不会被当成通配），
#       并按花括号深度找到配对的 }，因此远程块里 reverse_proxy 的嵌套 { } 也能正确处理；
#       按原始字节保留目标外内容；找不到唯一目标或不能安全识别时返回失败。
#--------------------------------------------
function caddy_copy_without_range() {
    local source=$1 candidate=$2 begin=$3 end=$4
    [[ "$begin" =~ ^[0-9]+$ && "$end" =~ ^[0-9]+$ ]] && [ "$end" -ge "$begin" ] || return 1
    { head -c "$begin" "$source" && tail -c "+$((end + 1))" "$source"; } > "$candidate"
}

function remove_proxy_block() {
    local domain=$1 source=${2:-} candidate=${3:-} work span begin end
    validate_proxy_domain "$domain" || return 1
    if [ "$#" -eq 1 ]; then
        work=$(mktemp -d) || return 1
        if ! caddy_prepare_transaction "$work" ||
            ! remove_proxy_block "$domain" "$work/original.caddy" "$work/candidate.caddy"; then
            sudo rm -rf "$work"; return 1
        fi
        caddy_commit_transaction "$work"
        return $?
    fi
    [ "$#" -eq 3 ] && [ -f "$source" ] || return 1
    span=$(caddy_site_span "$source" "$domain" delete) || return 1
    read -r begin end <<< "$span"
    caddy_copy_without_range "$source" "$candidate" "$begin" "$end"
}

#--------------------------------------------
# 删除反向代理
#   delete_reverse_proxy [域名] [ask|yes] [keep|delete|leave]
#   没给第三个参数时询问：只删反代，或连证书一起删。静态网站和跳转也用它，只是没有登记要清
#--------------------------------------------
function delete_reverse_proxy() {
    local target=${1:-} confirm=${2:-ask} cert_mode=${3:-} upstream answer work line lineno=0 old_line=0
    local wanted d span begin end rule rule_rc keep_note missing=no kind=proxy name=反代
    if [ -z "$target" ]; then
        proxy_pick_domain '要删除哪一个' || return 1
        target=$PROXY_PICKED
    fi
    if ! upstream=$(proxy_registry_upstream "$target"); then
        if ! site_known "$target"; then echo "错误：没有找到这个站点：$target"; return 1; fi
        kind=site name=站点 upstream=${SITE_TARGET:-$(site_label)}
    fi
    printf '\n'; ui_field '将删除：' "https://$target  →  $upstream"
    rule=$(certificate_automation_read "$target" 2>/dev/null); rule_rc=$?
    if [ "$kind" = proxy ] && proxy_site_missing "$target"; then
        missing=yes
        ui_warn 'Caddyfile 里已经没有这个站点，只清掉登记。'
        [ "$cert_mode" = delete ] || cert_mode=leave
    elif { [ "$kind" = proxy ] && site_has_manual "$target" "$upstream"; } || { [ "$kind" = site ] && site_has_manual "$target"; }; then
        ui_warn '这个站点里还有手写的内容，会一起删掉。'
    fi
    if [ -z "$cert_mode" ]; then
        # 有续签记录的转为“仅证书”站点；没有的只删反代，不建占位站点
        if [ "$rule_rc" = 0 ]; then cert_mode=keep; else cert_mode=leave; fi
        if [ "$confirm" != yes ]; then
            case "$rule_rc:$rule" in
                0:on*) keep_note='保留证书，继续自动续签' ;;
                0:*) keep_note='证书保留，自动续签仍是关闭的' ;;
                *) keep_note='证书文件留着，但不再续签' ;;
            esac
            ui_item 1 "只删$name" "$keep_note"
            ui_item 2 '连证书一起删' '无法撤销。会删除证书和续签设置。'$'\n''自动复制会停止，已复制的文件会保留。'
            ui_item 0 '取消'
            ui_read answer '选 1 或 2 立即删除，回车取消：' || { ui_warn '输入结束，已取消。'; return 1; }
            case "$(proxy_trim "$answer")" in
                1) ;;
                2) cert_mode=delete ;;
                *) ui_sub '已取消，未改动。'; return 1 ;;
            esac
        fi
    elif [ "$confirm" != yes ]; then
        ui_read answer '确定删除？[y/N]：' || { ui_warn '输入结束，已取消。'; return 1; }
        case "${answer,,}" in y|yes) ;; *) ui_sub '已取消，未改动。'; return 1 ;; esac
    fi
    [ "$cert_mode" != keep ] || [ "$rule_rc" = 0 ] || cert_mode=leave
    work=$(mktemp -d) || return 1
    if ! caddy_prepare_transaction "$work"; then sudo rm -rf "$work"; return 1; fi
    wanted=${target,,}; wanted=${wanted%.}
    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno+1))
        [[ "$line" == *' -> '* ]] || continue
        d=${line%% -> *}; d=${d,,}; d=${d%.}
        if [ "$d" = "$wanted" ]; then old_line=$lineno; break; fi
    done < "$work/original.registry"
    if [ "$kind" = proxy ] && [ "$old_line" = 0 ]; then
        echo "错误：注册表里没有 $target，未改动。"; sudo rm -rf "$work"; return 1
    fi
    if [ "$kind" = site ]; then
        # 确认期间可能已经换成别的站点
        site_read "$target" "$work/original.caddy"
        if [ "$SITE_KIND" = none ] || [ "$old_line" != 0 ] || [ "${SITE_TARGET:-$(site_label)}" != "$upstream" ]; then
            echo "错误：配置刚刚被改过，未改动，请重试。"; sudo rm -rf "$work"; return 1
        fi
    fi
    if [ "$missing" = yes ]; then
        # 确认期间站点又被加了回来时不能只删登记
        if ! caddy_site_span "$work/original.caddy" "$target" check; then
            echo "错误：配置刚刚被改过，未改动，请重试。"; sudo rm -rf "$work"; return 1
        fi
    elif [ "$cert_mode" = keep ]; then
        # 把反代站点换成“仅证书”站点，续签标记段原样保留
        if ! caddy_site_text "$work/original.caddy" "$target" > "$work/site.txt" ||
            ! certificate_site_policy "$work/site.txt" "$target" > "$work/policy.txt" ||
            ! span=$(caddy_site_span "$work/original.caddy" "$target" delete); then
            echo "错误：找不到 $target 的证书设置，未修改。可用菜单 9 手动编辑，或选“连证书一起删”（无法撤销）。"
            sudo rm -rf "$work"; return 1
        fi
        read -r begin end <<< "$span"
        if ! {
            head -c "$begin" -- "$work/original.caddy"
            printf '%s {\n' "$target"; cat -- "$work/policy.txt"; printf '%s\n}\n' "$CERT_PLACEHOLDER_RESPOND"
            tail -c "+$((end + 1))" -- "$work/original.caddy"
        } > "$work/candidate.caddy"; then
            echo "错误：生成候选配置失败。"; sudo rm -rf "$work"; return 1
        fi
    elif ! remove_proxy_block "$target" "$work/original.caddy" "$work/candidate.caddy"; then
        echo "错误：未能安全删除目标（站点写法较复杂），配置和注册表未改动。"; sudo rm -rf "$work"; return 1
    fi
    if [ "$kind" = proxy ] && ! registry_without_line "$work/original.registry" "$work/candidate.registry" "$old_line"; then
        echo "错误：生成候选注册表失败。"; sudo rm -rf "$work"; return 1
    fi
    # 连证书一起删时不留撤销记录：反代能退回来，证书退不回来
    [ "$cert_mode" = delete ] || printf '删除 %s\n' "$target" > "$work/undo-action"
    caddy_commit_transaction "$work" || return 1
    if [ "$kind" = proxy ]; then ui_ok "反向代理删除成功：https://$target"
    else ui_ok "站点删除成功：https://$target"; fi
    case "$cert_mode" in
        keep) ui_sub "已保留 $target 的证书和原来的续签设置。以后再添加${name}时会沿用。" ;;
        delete) certificate_remove "$target" yes || return 1 ;;
        *) ui_sub "如果这个域名的证书也不要了：证书管理 → 删除证书。" ;;
    esac
    [ "$cert_mode" = delete ] || undo_hint
    return 0
}

#--------------------------------------------
# 重启 Caddy 服务
#--------------------------------------------
function restart_caddy() {
    echo "正在重启 Caddy（所有站点会短暂中断 1-2 秒）..."
    if sudo systemctl restart caddy; then echo "Caddy 已重启。"
    else echo "错误：重启失败，下面是服务状态与最近日志。"; fi
    sudo systemctl status caddy --no-pager -n 10
}

#--------------------------------------------
# backup_write <输出文件>：把配置打包成 0600 的 tar.gz（不拿锁）
#   内容：Caddy 配置目录、脚本设置目录、反代登记（相对 / 的路径）和 MANIFEST；
#   不含 Caddy 的证书存储、锁文件和临时文件。读通后才改名到位，失败不留半成品。
#--------------------------------------------
backup_write() (
    umask 077
    set -o pipefail
    local output directory stage='' archive='' path
    [ "$EUID" = 0 ] || { certificate_error '备份需要 root。'; return 1; }
    output=$(certificate_absolute_path "${1:-}") || return 1
    [ ! -e "$output" ] || { certificate_error "备份文件已经存在：$output"; return 1; }
    directory=$(dirname -- "$output")
    certificate_controlled_path "$directory" || return 1
    trap '[ -z "$stage" ] || rm -rf -- "$stage"; [ -z "$archive" ] || rm -f -- "$archive"' EXIT
    stage=$(mktemp -d "$directory/.easy-caddy-backup.XXXXXX") &&
        archive=$(mktemp "$directory/.easy-caddy-backup.XXXXXX") && mkdir -- "$stage/files" || return 1
    cd / || return 1
    for path in "$CADDY_CONFIG_DIR" "$EASY_CADDY_CONFIG_DIR" "$PROXY_CONFIG_FILE"; do
        [ ! -L "$path" ] || { certificate_error "符号链接不能备份：$path"; return 1; }
        [ -e "$path" ] || continue
        find "${path#/}" \( -path "${EASY_CADDY_UNDO_DIR#/}" -o -name '*.easy-caddy.lock' -o -name sync.lock -o -name automation.lock \
            -o -name '.easy-caddy-*' -o -name 'Caddyfile.candidate.*' -o -name 'Caddyfile.restore.*' \
            -o -name '.directory.*' -o -name '.domains.*' -o -name '.rule.*' -o -name '.candidate.*' \) -prune \
            -o \( -type f -o -type d -o -type l \) -print0 || return 1
    done | LC_ALL=C sort -zu > "$stage/list" || return 1
    # 先复制一份再计算校验值，清单与包内容必然一致
    tar --null --no-recursion -T "$stage/list" -cf - | tar -C "$stage/files" -xpf - || return 1
    cd -- "$stage/files" || return 1
    {
        printf 'format=1\nscript_version=%s\ncreated_utc=%s\n' "$SCRIPT_VERSION" "$(date -u +%FT%TZ)"
        find . -type f -printf '%P\0' | LC_ALL=C sort -z | xargs -0 -r sha256sum --
    } > "$stage/MANIFEST" && mv -- "$stage/MANIFEST" MANIFEST || return 1
    { printf 'MANIFEST\0'; cat -- "$stage/list"; } > "$stage/entries" || return 1
    # 带上用户名和组名：重装后 caddy 用户的编号可能变。硬链接展开成普通文件，恢复时只认普通文件
    tar --hard-dereference --null --no-recursion -T "$stage/entries" -czf "$archive" || return 1
    tar -tzf "$archive" >/dev/null || return 1
    mv -T -- "$archive" "$output" || return 1
    archive=''
)

# backup_create <输出文件>：尽量避开正在进行的配置事务；已经拿着配置锁时直接用 backup_write
backup_create() (
    umask 077
    [ "$EUID" != 0 ] || [ ! -d "$CADDY_CONFIG_DIR" ] || caddy_config_lock 2>/dev/null || :
    backup_write "${1:-}"
)

backup_default_path() {
    local base path number=1
    base=$BACKUP_OUTPUT_DIR/easy-caddy-backup-$(date +%Y%m%d-%H%M%S)
    path=$base.tar.gz
    while [ -e "$path" ] || [ -L "$path" ]; do number=$((number+1)); path=$base-$number.tar.gz; done
    printf '%s\n' "$path"
}

# backup_now [文件]
backup_now() {
    local output=${1:-}
    [ -n "$output" ] || output=$(backup_default_path)
    [[ "$output" == /* ]] || output=$PWD/$output
    [ -f "$CADDYFILE" ] && [ ! -L "$CADDYFILE" ] || { certificate_error "没有找到可以备份的 Caddyfile：$CADDYFILE"; return 1; }
    [ -d "$(dirname -- "$output")" ] || { certificate_error "目录不存在：$(dirname -- "$output")"; return 1; }
    backup_create "$output" || { ui_warn '备份没有成功。'; return 1; }
    ui_ok "已备份：$output"
    ui_sub '备份不含 Caddy 证书库。'$'\n''备份里可能有密码或私钥，请勿外传。'
    ! site_has_static || ui_sub '不含网站文件，请自己备份目录。'
}

#--------------------------------------------
# 从备份恢复：先完整校验，再逐个文件换。目录和三个锁文件始终留在原地，
# 整个目录改名会让别的进程拿到另一把锁。
#--------------------------------------------
# restore_unpack <备份文件> <工作目录>：校验并解到 <工作目录>/files，不碰现有文件
# 返回 0 通过，1 不完整或被改过，2 版本不认识
restore_unpack() (
    set -o pipefail
    local work=$2 format version created
    # 先复制再检查，检查的和使用的是同一份内容
    cp -- "$1" "$work/archive" && tar -xzOf "$work/archive" MANIFEST > "$work/manifest" 2>/dev/null || return 1
    { IFS= read -r format && IFS= read -r version && IFS= read -r created; } < "$work/manifest" || return 1
    [[ "$format" =~ ^format=[1-9][0-9]*$ ]] || return 1
    [ "$format" = format=1 ] || return 2
    [[ "$version" == script_version=* && "$created" =~ ^created_utc=[0-9]{4}(-[0-9]{2}){2}T[0-9]{2}(:[0-9]{2}){2}Z$ ]] || return 1
    # 解包前看清单：escape 样式下一个成员只占一行，类型取首字符（硬链接是 h）
    LC_ALL=C tar --quoting-style=escape -tzf "$work/archive" > "$work/names" 2>/dev/null &&
        LC_ALL=C tar --quoting-style=escape -tvzf "$work/archive" > "$work/verbose" 2>/dev/null || return 1
    cut -c1 -- "$work/verbose" | paste -d' ' - "$work/names" |
        R_CADDY=${CADDY_CONFIG_DIR#/} R_SETTINGS=${EASY_CADDY_CONFIG_DIR#/} R_REGISTRY=${PROXY_CONFIG_FILE#/} \
        R_FILE=${CADDYFILE#/} R_STATE=${CERT_STATE_DIR#/} R_UNDO=${EASY_CADDY_UNDO_DIR#/} LC_ALL=C awk '
        function under(path, root) { return path == root || index(path, root "/") == 1 }
        BEGIN { caddy=ENVIRON["R_CADDY"]; settings=ENVIRON["R_SETTINGS"]; registry=ENVIRON["R_REGISTRY"]
            file=ENVIRON["R_FILE"]; state=ENVIRON["R_STATE"]; undo=ENVIRON["R_UNDO"] }
        {
            type=substr($0,1,1); name=substr($0,3)
            if (type == "d") sub(/\/$/, "", name)
            if (type !~ /^[dl-]$/ || name ~ /(^|\/)\.?\.?(\/|$)/ || (name in seen)) bad=1
            seen[name]=type
            if (name == "MANIFEST" || name == registry || name == file) { if (type != "-") bad=1 }
            if (name == "MANIFEST" || name == registry) next
            if (!under(name, caddy) && !under(name, settings)) { bad=1; next }
            if (name == caddy || name == settings) { if (type != "d") bad=1; next }
            # 上级必须是包里的真实目录，不能经过链接
            parent=name; sub(/\/[^\/]*$/, "", parent)
            if (seen[parent] != "d") bad=1
            # 锁和撤销记录不属于备份，它们所在的目录也不能被换成别的东西
            if (name == file ".easy-caddy.lock" || name == state "/sync.lock" || name == state "/automation.lock" || under(name, undo)) bad=1
            if ((under(state, name) || under(undo, name)) && type != "d") bad=1
        }
        END { exit (bad || !("MANIFEST" in seen) || !(file in seen)) ? 1 : 0 }' || return 1
    mkdir -- "$work/files" && tar -C "$work/files" --same-owner -xpzf "$work/archive" 2>/dev/null && cd -- "$work/files" || return 1
    [ -z "$(find . \( ! -type f ! -type d ! -type l -o -type f -links +1 \) -print -quit)" ] || return 1
    [ -f "${CADDYFILE#/}" ] && [ ! -L "${CADDYFILE#/}" ] && [ ! -L "${PROXY_CONFIG_FILE#/}" ] || return 1
    # 按同样的写法重算清单，多一个、少一个、改过内容都对不上
    { head -n 3 MANIFEST; find . -type f ! -path ./MANIFEST -printf '%P\0' | LC_ALL=C sort -z | xargs -0 -r sha256sum --; } |
        cmp -s - MANIFEST
)

# restore_no_links：备份里的目录、Caddyfile 和登记，在现有系统里不能是链接
restore_no_links() {
    local entry
    while IFS= read -r -d '' entry; do
        [ ! -L "/$entry" ] || { ui_warn "现在的 /$entry 是链接，和备份里的不一样，没有恢复。"; return 1; }
    done < <(cd -- "$RESTORE_WORK/files" && find . -mindepth 1 -type d -printf '%P\0'; printf '%s\0' "${CADDYFILE#/}" "${PROXY_CONFIG_FILE#/}")
}

# 次序固定：automation.lock → 配置锁 → sync.lock，与续签设置一致
restore_lock() {
    local file
    certificate_state_prepare || return 1
    [ -d "$CADDY_CONFIG_DIR" ] || mkdir -m 755 -- "$CADDY_CONFIG_DIR" || return 1
    for file in "$CERT_STATE_DIR/automation.lock" "$CERT_STATE_DIR/sync.lock"; do
        { [ ! -e "$file" ] && [ ! -L "$file" ]; } || dependency_safe_record "$file" || { certificate_error "状态对象不安全：$file"; return 1; }
    done
    exec {RESTORE_LOCK_A}> "$CERT_STATE_DIR/automation.lock" || return 1
    flock -x -w 20 "$RESTORE_LOCK_A" || { certificate_error '另一项证书设置正在保存，请稍后再试。'; return 1; }
    caddy_config_lock || return 1
    exec {RESTORE_LOCK_B}> "$CERT_STATE_DIR/sync.lock" || return 1
    flock -x -w 20 "$RESTORE_LOCK_B" || { certificate_error '证书正在复制，请稍后再试。'; return 1; }
}

restore_unlock() {
    exec {RESTORE_LOCK_B}>&- {CADDY_LOCK_FD}<&- {RESTORE_LOCK_A}>&-
}

restore_exists() { [ -e "$1" ] || [ -L "$1" ]; }
restore_is_dir() { [ -d "$1" ] && [ ! -L "$1" ]; }

# restore_keep_original <路径>：把原件连同类型、属主、权限存一份
restore_keep_original() {
    mkdir -p -- "$RESTORE_WORK/saved${1%/*}" && cp -a -T -- "$1" "$RESTORE_WORK/saved$1"
}

# restore_plan：列出要换的和要移走的，并存好全部原件；这一步不改动任何现有文件
restore_plan() {
    local entry live last=''
    RESTORE_PUT=() RESTORE_GONE=()
    while IFS= read -r -d '' entry; do
        RESTORE_PUT+=("/$entry"); live=/$entry
        restore_exists "$live" || continue
        if restore_is_dir "$live" && restore_is_dir "$RESTORE_WORK/files$live"; then continue; fi
        restore_keep_original "$live" || return 1
    done < <(cd -- "$RESTORE_WORK/files" && find . -mindepth 1 -printf '%P\0')
    # 脚本设置目录和登记要与备份一致，多出来的移走；Caddy 配置目录里多出来的不动
    while IFS= read -r -d '' live; do
        ! restore_exists "$RESTORE_WORK/files$live" || continue
        [ -z "$last" ] || [[ "$live" != "$last"/* ]] || continue
        case "$live" in "$CERT_STATE_DIR/automation.lock"|"$CERT_STATE_DIR/sync.lock"|"$EASY_CADDY_UNDO_DIR"|"$EASY_CADDY_UNDO_DIR"/*) continue ;; esac
        case "$CERT_STATE_DIR/ $EASY_CADDY_UNDO_DIR/" in "$live"/*|*" $live"/*) continue ;; esac
        restore_keep_original "$live" || return 1
        RESTORE_GONE+=("$live"); last=$live
    done < <(find "$EASY_CADDY_CONFIG_DIR" -mindepth 1 -print0; ! restore_exists "$PROXY_CONFIG_FILE" || printf '%s\0' "$PROXY_CONFIG_FILE")
}

# restore_put <来源> <目标>：在同一目录写好再改名，不会出现半个文件
restore_put() {
    # 退回时它在 trap 里运行，那里不带参数的 return 返回的是中断之前的状态
    if restore_is_dir "$1"; then cp -a -T -- "$1" "$2"; return "$?"; fi
    RESTORE_TEMP=$(mktemp "${2%/*}/.easy-caddy-restore.XXXXXX") &&
        cp -a -T --remove-destination -- "$1" "$RESTORE_TEMP" && mv -fT -- "$RESTORE_TEMP" "$2" || return 1
    RESTORE_TEMP=''
}

# restore_swap：每一步先记账再动手，账本用来倒着退回
restore_swap() {
    local live source
    for live in "${RESTORE_GONE[@]}"; do
        RESTORE_LOG+=("old:$live"); rm -rf -- "$live" || return 1
    done
    for live in "${RESTORE_PUT[@]}"; do
        source=$RESTORE_WORK/files$live
        # 不在三处之下的只是上级目录，例如 /etc
        case "$live" in "$CADDY_CONFIG_DIR"|"$CADDY_CONFIG_DIR"/*|"$EASY_CADDY_CONFIG_DIR"|"$EASY_CADDY_CONFIG_DIR"/*|"$PROXY_CONFIG_FILE") ;; *) continue ;; esac
        if restore_is_dir "$source"; then
            if restore_is_dir "$live"; then RESTORE_LOG+=("attr:$(stat -c %u:%g:%a -- "$live"):$live")
            else
                if restore_exists "$live"; then RESTORE_LOG+=("old:$live"); rm -f -- "$live" || return 1
                else RESTORE_LOG+=("new:$live"); fi
                mkdir -- "$live" || return 1
            fi
            chown --reference="$source" -- "$live" && chmod --reference="$source" -- "$live" || return 1
        else
            if restore_exists "$live"; then RESTORE_LOG+=("old:$live"); else RESTORE_LOG+=("new:$live"); fi
            ! restore_is_dir "$live" || rm -rf -- "$live" || return 1
            restore_put "$source" "$live" || return 1
        fi
    done
}

# restore_rollback：按账本倒着退回；有一项没退成就返回 1
restore_rollback() {
    local i kind path owner mode saved failed=0
    [ -z "$RESTORE_TEMP" ] || rm -f -- "$RESTORE_TEMP" || failed=1
    for ((i=${#RESTORE_LOG[@]}-1; i>=0; i--)); do
        kind=${RESTORE_LOG[i]%%:*}; path=${RESTORE_LOG[i]#*:}
        case "$kind" in
            new) rm -rf -- "$path" || failed=1 ;;
            attr)
                mode=${path%%:/*}; path=/${path#*:/}
                owner=${mode%:*}; mode=${mode##*:}
                chown -- "$owner" "$path" && chmod -- "$mode" "$path" || failed=1 ;;
            old)
                saved=$RESTORE_WORK/saved$path
                if restore_exists "$path"; then
                    if restore_is_dir "$path" && ! restore_is_dir "$saved"; then rm -rf -- "$path"
                    elif ! restore_is_dir "$path" && restore_is_dir "$saved"; then rm -f -- "$path"; fi || failed=1
                fi
                restore_put "$saved" "$path" || failed=1 ;;
        esac
    done
    return "$failed"
}

# restore_fail [退出码]：退回原样并结束整个恢复；退回途中不再理会中断
restore_fail() {
    local message
    trap '' INT TERM HUP
    if [ "${#RESTORE_LOG[@]}" = 0 ]; then ui_warn '没有恢复，现在的配置没有改动。'
    elif restore_rollback; then
        ui_warn '恢复没有成功，已经退回原来的配置。'
        if [ "$RESTORE_RELOADED" = yes ]; then
            message='Caddy 没能重新加载原来的配置，请运行：ecaddy restart'
            if systemctl reload caddy; then caddy_reload_fixed_change "$RESTORE_WORK/files$CADDYFILE" "$CADDYFILE" "$message"
            else ui_warn "$message"; fi
        fi
    else
        RESTORE_KEEP=yes
        ui_warn "恢复没有成功，原来的文件也没能全部放回。原件在：$RESTORE_WORK/saved"
    fi
    exit "${1:-1}"
}

# restore_from <备份文件> [yes]
restore_from() (
    umask 077
    local source=$1 confirm=${2:-ask} answer backup count sites created mode message code domain root rule missing=no running=no
    local RESTORE_WORK='' RESTORE_KEEP=no RESTORE_TEMP='' RESTORE_RELOADED=no RESTORE_LOCK_A RESTORE_LOCK_B
    local -a RESTORE_LOG=() RESTORE_PUT=() RESTORE_GONE=()
    local broken='备份内容或文件权限未通过检查，没有恢复。'
    check_caddy_installed || { ui_warn '请先安装 Caddy：ecaddy install'; return 1; }
    [[ "$source" == /* ]] || source=$PWD/$source
    restore_exists "$source" || { ui_warn "找不到备份文件：$source"; return 1; }
    mode=$(stat -c %a -- "$source") || return 1
    if [ ! -f "$source" ] || [ -L "$source" ] || [ "$(stat -c %u -- "$source")" != 0 ] || (( (8#$mode & 0022) != 0 )); then
        ui_warn "$broken"; return 1
    fi
    certificate_controlled_path "$BACKUP_OUTPUT_DIR" || return 1
    trap '[ -z "$RESTORE_WORK" ] || [ "$RESTORE_KEEP" = yes ] || rm -rf -- "$RESTORE_WORK"' EXIT
    RESTORE_WORK=$(mktemp -d "$BACKUP_OUTPUT_DIR/.easy-caddy-restore.XXXXXX") || return 1
    restore_unpack "$source" "$RESTORE_WORK"
    case "$?" in
        0) ;;
        2) ui_warn '这份备份由更新的版本生成，请先更新脚本：ecaddy update'; return 1 ;;
        *) ui_warn "$broken"; return 1 ;;
    esac
    restore_no_links || return 1
    created=$(sed -n '3s/^created_utc=//p' "$RESTORE_WORK/manifest")
    count=$(PROXY_CONFIG_FILE=$RESTORE_WORK/files$PROXY_CONFIG_FILE proxy_registry_domains | wc -l)
    backup=$(backup_default_path)
    printf '  备份时间：%s\n  反代：%s 个\n' "$(date -d "$created" '+%F %H:%M:%S')" "$count"
    sites=$(site_domains "$RESTORE_WORK/files$CADDYFILE" | wc -l)
    [ "$sites" = 0 ] || printf '  静态网站和跳转：%s 个\n' "$sites"
    ! site_has_static "$RESTORE_WORK/files$CADDYFILE" || ui_sub '备份不含网站文件，请另行恢复网站目录。'
    ui_warn '请只恢复自己保存的备份。'$'\n''将覆盖 Caddyfile 和反代登记，'$'\n''续签和复制设置也会被替换。'
    ui_field '现在的配置会先备份到' "$backup"
    if [ "$confirm" != yes ]; then
        ui_read answer '确认恢复？[y/N，回车取消]：' || { ui_warn '输入结束，已取消。'; return 1; }
        case "${answer,,}" in y|yes) ;; *) ui_sub '已取消，没有改动。'; return 1 ;; esac
    fi

    restore_lock && restore_no_links || return 1
    if ! backup_write "$backup"; then ui_warn '现在的配置没有备份成功，没有恢复。'; return 1; fi
    # 从这里起，中断和失败都要退回；输出端关闭不能让退回半途而废
    trap '' PIPE
    trap 'restore_fail 130' INT; trap 'restore_fail 143' TERM; trap 'restore_fail 129' HUP
    restore_plan && restore_swap || restore_fail
    message=$(caddy_check_config_full "$CADDYFILE"); code=$?
    if [ "$code" = 2 ]; then message=$(caddy validate --adapter caddyfile --config "$CADDYFILE" 2>&1); code=$?; fi
    if [ "$code" != 0 ]; then
        printf '备份里的配置没有通过检查。具体原因：\n%s\n' "$message" | caddy_hide_hashes >&2
        restore_fail
    fi
    if systemctl is-active --quiet caddy 2>/dev/null; then
        running=yes; RESTORE_RELOADED=yes
        systemctl reload caddy || restore_fail
    fi
    trap '' INT TERM HUP
    [ "$running" = no ] || caddy_reload_fixed_change "$RESTORE_WORK/saved$CADDYFILE" "$CADDYFILE"
    undo_clear
    restore_unlock
    rm -rf -- "$RESTORE_WORK"; RESTORE_WORK=''
    trap - INT TERM HUP PIPE

    if [ "$sites" = 0 ]; then ui_ok "已恢复 $count 个反代。"
    else ui_ok "已恢复 $count 个反代、$sites 个静态网站和跳转。"; fi
    root=$(certificate_storage_root 2>/dev/null) && while IFS= read -r domain; do
        certificate_select_pair "$root" "$domain" >/dev/null 2>&1
        [ "$?" != 2 ] || { missing=yes; break; }
    done < <(proxy_registry_domains; site_domains)
    [ "$missing" = no ] || ui_sub '没有证书的域名会自动重新申请，通常几十秒。'
    [ "$running" = yes ] || ui_sub 'Caddy 没有在运行，启动后生效：ecaddy restart'
    # 它自己要拿同步锁，所以放在放锁之后；没装好不影响已经恢复的配置
    if ! install_certificate_sync_timer >/dev/null; then
        domain=$(certificate_read_domains 2>/dev/null | head -n 1)
        if [ -n "$domain" ]; then message="ecaddy cert copy $domain"
        else
            domain=$(certificate_automation_domains 2>/dev/null | head -n 1)
            rule=$(certificate_automation_read "$domain" 2>/dev/null)
            if [[ "$rule" == on\ * ]]; then rule=${rule#on }; message="ecaddy cert renew $domain --days ${rule%% *}"
            else message="ecaddy cert renew $domain --off"; fi
        fi
        ui_warn "后台证书任务没有装好，可以重试：$message"
    fi
    return 0
)

# restore_choose：列出最近的备份，也可以输入路径
restore_choose() {
    local entry answer i cols width
    local -a files=()
    while IFS= read -r -d '' entry; do files+=("${entry#* }"); done < <(
        find "$BACKUP_OUTPUT_DIR" -maxdepth 1 -type f -name 'easy-caddy-backup-*.tar.gz' -printf '%T@ %p\0' 2>/dev/null |
            LC_ALL=C sort -z -rn | head -z -n 10)
    if [ "${#files[@]}" = 0 ]; then ui_sub "$BACKUP_OUTPUT_DIR 下没有备份，可以输入备份文件的路径。"
    else
        _ui_cols cols
        for i in "${!files[@]}"; do
            entry=${files[i]##*/}; _ui_width "$entry" width
            # 窄屏放不下完整文件名时只留时间
            [ $((7 + width)) -le "$cols" ] || { entry=${entry#easy-caddy-backup-}; entry=${entry%.tar.gz}; }
            ui_item "$((i+1))" "$entry"
        done
    fi
    ui_read answer '编号或备份文件路径（直接回车返回）：' || return 1
    answer=$(proxy_trim "$answer")
    [ -n "$answer" ] || return 0
    if [[ "$answer" =~ ^[0-9]{1,2}$ ]]; then
        i=$((10#$answer))
        [ "$i" -ge 1 ] && [ "$i" -le "${#files[@]}" ] || { ui_warn "没有编号 $answer。"; return 1; }
        answer=${files[i-1]}
    fi
    printf '\n'
    restore_from "$answer"
}

backup_menu() {
    local choice
    while true; do
        ui_page '备份与恢复'
        ui_item 1 '立即备份'
        ui_item 2 '从备份恢复'
        ui_item 0 '返回'
        ui_read choice '请选择：' || return 1
        case "$choice" in
            1) backup_now ;;
            2) printf '\n'; restore_choose ;;
            0|q|Q|'') return 0 ;;
            *) ui_warn "没有选项 $choice，请输入菜单里的编号。" ;;
        esac
        ui_pause || return 1
    done
}

#--------------------------------------------
# 卸载 Caddy：先备份，再停后台任务、purge，最后清理脚本自己的登记与设置
#   保留依赖账本、worker 目录里的脚本备份、ecaddy 命令和已复制出去的证书
#--------------------------------------------
function remove_caddy() {
    local confirm unit backup timer program failed=0 caddy_active=no
    local -a stopped=()
    backup=$(backup_default_path)
    ui_warn '卸载 Caddy 后，所有站点会立即停用。'
    ui_sub '以下内容会被删除：'
    ui_sub "· $CADDY_CONFIG_DIR（含手写配置和历史备份）"
    ui_sub '· Caddy 申请的全部证书。重装后，'$'\n''要重新添加站点才会再次申请证书。'
    ui_sub '· 反代登记、续签和复制设置，'$'\n''以及脚本的两个后台任务'
    ui_sub "卸载前会备份配置，不含 Caddy 证书库。"$'\n'"备份可能含密码或私钥，请勿外传。"$'\n'"备份文件："$'\n'"$backup"
    ui_sub '保留：ecaddy 命令、已经复制出去的证书'
    ui_read confirm '输入 yes 卸载，其他输入取消：' || { ui_warn '输入结束，已取消。'; return 1; }
    if [ "$confirm" != yes ]; then ui_sub '已取消。'; return 0; fi
    if ! backup_create "$backup"; then
        ui_warn '备份没有成功，已停止卸载，什么都没有删除。'
        return 1
    fi
    # 不先停 caddy：软件包的 prerm 会停，先停只会让 apt 失败时站点白白中断
    ! systemctl is-active --quiet caddy 2>/dev/null || caddy_active=yes
    for timer in easy-caddy-cert-sync easy-caddy-logrotate; do
        ! systemctl is-active --quiet "$timer.timer" 2>/dev/null || stopped+=("$timer.timer")
        sudo systemctl stop "$timer.timer" "$timer.service" >/dev/null 2>&1
    done
    # 软件包早已不在时（例如旧版卸载过）只清理残留
    if check_caddy_installed || dpkg-query -W caddy >/dev/null 2>&1; then
        if ! sudo apt-get remove --purge -y caddy; then
            for timer in "${stopped[@]}"; do sudo systemctl start "$timer" >/dev/null 2>&1; done
            if [ "$caddy_active" = yes ] && check_caddy_installed && ! systemctl is-active --quiet caddy 2>/dev/null; then
                sudo systemctl start caddy >/dev/null 2>&1
            fi
            ui_warn "卸载没有完成，配置和登记都还在。备份：$backup"
            return 1
        fi
    fi
    # 不是用软件包装的 Caddy，apt 不会停也不会删；bash 还记着旧路径，先忘掉再找
    hash -r
    program=$(command -v caddy) && sudo systemctl disable --now caddy >/dev/null 2>&1
    for unit in easy-caddy-cert-sync easy-caddy-logrotate; do
        sudo systemctl disable --now "$unit.timer" >/dev/null 2>&1
    done
    sudo rm -f -- "$CERT_SYSTEMD_UNIT_DIR"/easy-caddy-cert-sync.{timer,service} \
        "$LOG_SYSTEMD_UNIT_DIR"/easy-caddy-logrotate.{timer,service} \
        "$PROXY_CONFIG_FILE" "$CERT_WORKER_INSTALL_DIR/easyCaddy.sh" "$CADDY_APT_LIST" "$CADDY_APT_KEYRING" || failed=1
    sudo rm -rf -- "${CADDY_CONFIG_DIR:?}" "${EASY_CADDY_CONFIG_DIR:?}" "${LOG_MANAGER_STATE_DIR:?}" || failed=1
    sudo systemctl daemon-reload >/dev/null 2>&1
    sudo apt-get update || ui_warn '软件包索引没有刷新，不影响卸载结果。'
    [ "$failed" = 0 ] || ui_warn '有些文件没能删除，请按上面的提示检查。'
    if [ -n "$program" ]; then
        failed=1
        ui_warn "配置已删除，但 Caddy 程序还在：$program"
        ui_sub '它不是用软件包安装的，脚本不会删。确定不用了，请手动删除。'
        ui_sub "配置备份：$backup"
    else ui_ok "Caddy 已卸载。配置备份：$backup"; fi
    ui_sub '备份里可能有密码或私钥，不要发给别人。'
    ui_sub "重装后可以恢复：ecaddy restore $backup"
    return "$failed"
}

#--------------------------------------------
# 终端界面（只定义函数，不在顶层执行）
#   颜色只在 stdout 是终端、未设置 NO_COLOR、TERM 不是 dumb 时启用；否则输出纯文本。
#   版式：标题 + 分隔线；分组标题；“编号  名称  说明”三列对齐；说明与提示统一灰色。
#   配色：标题 1 / 分组 1;36 / 编号 36 / 说明 90 / 警告 33 / 危险 31 / 成功 32 / 域名 96
#--------------------------------------------
ui_color_enabled() {
    [ -t 1 ] && [ -z "${NO_COLOR+x}" ] && [ "${TERM:-}" != "dumb" ]
}

# ui_paint <sgr> <text>：不换行输出
ui_paint() {
    if [ -n "$1" ] && ui_color_enabled; then printf '\033[%sm%s\033[0m' "$1" "$2"
    else printf '%s' "$2"; fi
}

ui_say() { ui_paint "$1" "$2"; printf '\n'; }

# ui_measure：读一次终端宽度，写入 UI_COLS
# 必须在父进程直接调用：在 $(…) 里 stdout 是管道，读不到宽度，变量也传不回来。
ui_measure() {
    local fd size=''
    UI_COLS=80
    [ -t 1 ] || return 0
    # stdin 可能是管道，所以从 stdout 的副本读
    exec {fd}>&1
    size=$(stty size <&"$fd" 2>/dev/null) || size=''
    exec {fd}>&-
    size=${size##* }
    if [[ "$size" =~ ^[1-9][0-9]{0,4}$ ]]; then UI_COLS=$size; fi
}

# _ui_cols [变量名]：当前列数；给出变量名时写入变量，不产生子进程
_ui_cols() {
    local __ui_cols=${COLUMNS:-}
    [[ "$__ui_cols" =~ ^[1-9][0-9]{0,4}$ ]] || __ui_cols=${UI_COLS:-80}
    if [ -n "${1:-}" ]; then printf -v "$1" '%s' "$__ui_cols"; else printf '%s' "$__ui_cols"; fi
}

# _ui_width <文本> [变量名]：显示宽度。中日韩文字和全角标点算 2，其余（含制表符线、· → ● “ ”）算 1
_ui_width() {
    # 没设 UTF-8 语言环境时也要按字符而不是按字节数
    local LC_ALL=C.UTF-8
    local __ui_text=${1:-} __ui_total=0 __ui_i __ui_code
    for ((__ui_i = 0; __ui_i < ${#__ui_text}; __ui_i++)); do
        printf -v __ui_code '%d' "'${__ui_text:__ui_i:1}" 2>/dev/null || __ui_code=0
        if [ "$__ui_code" -ge 11904 ]; then __ui_total=$((__ui_total + 2)); else __ui_total=$((__ui_total + 1)); fi
    done
    if [ -n "${2:-}" ]; then printf -v "$2" '%s' "$__ui_total"; else printf '%s' "$__ui_total"; fi
}

# _ui_wrap <文本> <列数>：按显示宽度折行，结果放 UI_LINES
# 连续的 ASCII（域名、路径、命令）不拆开，除非它自己就比一行长。
_ui_wrap() {
    local LC_ALL=C.UTF-8
    local text=$1 max=$2 line='' used=0 i=0 token width
    UI_LINES=()
    # 至少放得下一个汉字；每轮 i 至少前进一个字符，不会原地打转
    [ "$max" -ge 2 ] || max=2
    while [ "$i" -lt "${#text}" ]; do
        token=${text:i}
        if [[ "$token" =~ ^[[:graph:]]+ ]] && token=${BASH_REMATCH[0]} && token=${token%%[^[:ascii:]]*} && [ -n "$token" ]; then :
        else token=${text:i:1}; fi
        i=$((i + ${#token}))
        if [ "$token" = $'\n' ]; then UI_LINES+=("$line"); line=''; used=0; continue; fi
        _ui_width "$token" width
        if [ $((used + width)) -gt "$max" ]; then
            if [ "$used" -gt 0 ]; then UI_LINES+=("${line%"${line##*[! ]}"}"); line=''; used=0; fi
            [ "$token" != ' ' ] || continue
            while [ "$width" -gt "$max" ]; do
                UI_LINES+=("${token:0:max}"); token=${token:max}; width=$((width - max))
            done
        fi
        line+=$token; used=$((used + width))
    done
    if [ -n "$line" ] || [ "${#UI_LINES[@]}" -eq 0 ]; then UI_LINES+=("$line"); fi
}

# _ui_block <sgr> <首行前缀> <前缀后的标记> <文本>：终端里折行并对齐，其他输出不折行；文本自带的换行都对齐
_ui_block() {
    local sgr=$1 prefix=$2 mark=$3 text=$4 cols line indent
    if [ -z "$mark" ] && [[ "$text" == '· '* ]]; then mark='· '; text=${text#'· '}; fi
    if [ ! -t 1 ]; then
        if [[ "$text" == *$'\n'* ]]; then
            _ui_width "$prefix$mark" indent; printf -v line '\n%*s' "$indent" ''
            text=${text//$'\n'/$line}
        fi
        printf '%s' "$prefix"; ui_say "$sgr" "$mark$text"; return 0
    fi
    _ui_cols cols; _ui_width "$prefix$mark" indent
    _ui_wrap "$text" "$((cols - indent))"
    for line in "${UI_LINES[@]}"; do
        printf '%s' "$prefix"; ui_say "$sgr" "$mark$line"
        printf -v prefix '%*s' "$indent" ''; mark=''
    done
}

# ui_rule <sgr> [字符]：分隔线，宽度随终端（20-64 列）
ui_rule() {
    local i line='' char=${2:-─} width
    _ui_cols width; [ "$width" -gt 64 ] && width=64; [ "$width" -lt 20 ] && width=20
    ui_color_enabled || char=-
    for ((i = 2; i < width; i++)); do line+=$char; done
    printf '  '; ui_say "$1" "$line"
}

ui_header() {
    printf '\n  '; ui_say '1' "${1:-}"
    ui_rule 90
}

ui_group() {
    printf '  '; ui_say '1;36' "${1:-}"
}

# ui_pad <文本> <显示宽度>：按显示宽度（中文算 2）右侧补空格
ui_pad() {
    local text=$1 width=$2 w
    _ui_width "$text" w
    printf '%s' "$text"
    [ "$w" -lt "$width" ] && printf '%*s' "$((width - w))" ''
    return 0
}

# ui_item <编号> <名称> [说明] [名称 SGR] [说明 SGR]
#   形如 "    1  添加反向代理      本机端口或其他网址"，终端太窄时说明换到下一行
ui_item() {
    local num=${1:-} label=${2:-} desc=${3:-} lsgr=${4:-} dsgr=${5:-90} cols lw=18 w dw
    _ui_cols cols
    printf '  '; ui_paint 36 "$(printf '%3s' "$num")"; printf '  '
    if [ -z "$desc" ]; then ui_say "$lsgr" "$label"; return 0; fi
    _ui_width "$label" w; _ui_width "$desc" dw
    if [ $((7 + lw + 2 + dw)) -gt "$cols" ] || [ "$w" -gt "$lw" ] || [[ "$desc" == *$'\n'* ]]; then
        ui_say "$lsgr" "$label"
        _ui_block "$dsgr" '       ' '' "$desc"
        return 0
    fi
    if [ -n "$lsgr" ] && ui_color_enabled; then printf '\033[%sm' "$lsgr"; fi
    ui_pad "$label" "$lw"
    if [ -n "$lsgr" ] && ui_color_enabled; then printf '\033[0m'; fi
    printf '  '; ui_say "$dsgr" "$desc"
}

# ui_sub <说明>：灰色说明行
ui_sub() {
    [ -n "${1:-}" ] || return 0
    _ui_block 90 '  ' '' "$1"
}

ui_ask() {
    printf '  '; ui_say '1;36' "› ${1:-}"
}

ui_warn() {
    _ui_block 33 '  ' '! ' "${1:-}"
}

ui_ok() {
    _ui_block 32 '  ' '✓ ' "${1:-}"
}

# ui_field <名称> <值> [名称 SGR] [值 SGR]：终端里值太长时折行并对齐
ui_field() {
    local name=${1:-} value=${2:-} sgr=${4:-} cols indent width word line pad=''
    local -a words
    printf '  '; ui_paint "${3:-90}" "$name"
    if [ ! -t 1 ]; then printf ' '; ui_say "$sgr" "$value"; return 0; fi
    _ui_cols cols; _ui_width "  $name " indent
    read -r -a words <<< "$value"
    for word in "${words[@]}"; do
        # 网址在名称后面放不下时，值整个换到下一行，不把网址拆开
        _ui_width "$word" width
        if [ $((indent + width)) -gt "$cols" ]; then printf '\n'; indent=4; pad='    '; break; fi
    done
    [ -n "$pad" ] || printf ' '
    _ui_wrap "$value" "$((cols - indent))"
    for line in "${UI_LINES[@]}"; do
        printf '%s' "$pad"; ui_say "$sgr" "$line"
        printf -v pad '%*s' "$indent" ''
    done
}

# ui_read <变量名> <提示>：提示与输入在同一行；输入结束（EOF）返回 1
ui_read() {
    local __ui_var=$1 __ui_prompt=$2 __ui_line
    printf '  '; ui_paint '1;36' '› '; printf '%s' "$__ui_prompt"
    IFS= read -r __ui_line || { printf '\n'; return 1; }
    [ -t 0 ] || printf '\n'
    printf -v "$__ui_var" '%s' "$__ui_line"
}

# ui_confirm <提示>：回车或 y 继续；n 或输入结束返回 1
ui_confirm() {
    local answer
    while true; do
        ui_read answer "$1" || { ui_warn '输入结束，已取消。'; return 1; }
        answer=$(proxy_trim "$answer")
        case "${answer,,}" in
            ''|y|yes) return 0 ;;
            n|no) ui_sub '已取消，没有改动。'; return 1 ;;
            *) ui_warn '请输入 y 或 n。' ;;
        esac
    done
}

# Interactive page layer; business functions remain in the single-file script.
ui_interactive() { [ -t 0 ] && [ -t 1 ]; }

ui_page() {
    ui_measure
    if ui_interactive && [ "${TERM:-}" != dumb ]; then printf '\033[2J\033[H'; fi
    [ -z "$1" ] || ui_header "$1"
}

ui_pause() {
    if ! ui_interactive; then return 0; fi
    printf '\n  '; ui_say 90 "按回车返回…"
    read -r || return $?
    return 0
}

certificate_context_state() {
     local dest domains domain
     certificate_controlled_path "$CERT_STATE_DIR" || return 1
     if [ -e "$CERT_STATE_DIR/export-directory" ] || [ -L "$CERT_STATE_DIR/export-directory" ]; then
         dest=$(certificate_read_directory) || return 1
         if ui_color_enabled; then ui_field "目的目录:" "$dest" "90" "33"; else printf '当前目的目录（父目录）：%s\n' "$dest"; fi
         ui_sub '每个域名自动追加一层子目录'
     else
         if ui_color_enabled; then ui_paint "90" "  目的目录："; ui_paint "33" "未设置"; printf "\n"; else printf '当前目的目录：未设置\n'; fi
     fi
     domains=$(certificate_read_domains) || return 1
     ui_group '已登记域名'
     if [ -z "$domains" ]; then ui_sub '无已登记域名'
     else
         while IFS= read -r domain; do
             if ui_color_enabled; then printf '  '; ui_paint "96" "$domain"; printf ' '; ui_paint "32" "● 已登记"; printf '\n'; else printf '  %s  [已开启复制登记]\n' "$domain"; fi
             [ -z "${dest:-}" ] || { if ui_color_enabled; then ui_field "  证书" "$dest/$domain/fullchain.pem" "90" "33"; ui_field "  私钥" "$dest/$domain/privkey.pem" "90" "31"; else printf '    最终文件：%s/%s/fullchain.pem\n              %s/%s/privkey.pem\n' "$dest" "$domain" "$dest" "$domain"; fi; }
         done <<< "$domains"
     fi
}

# certificate_available_domains [nolog]
#   nolog：不含只在 sync.log 里出现过的域名（例如登记错又取消的），用于证书列表
certificate_available_domains() {
    local domains line domain with_logs=yes
    [ "${1:-}" != nolog ] || with_logs=no
    domains=$(certificate_read_domains) || return 1
    {
        [ -z "$domains" ] || printf '%s\n' "$domains"
        certificate_automation_domains || return 1
        if [ -e "$PROXY_CONFIG_FILE" ] || [ -L "$PROXY_CONFIG_FILE" ]; then
            certificate_safe_file "$PROXY_CONFIG_FILE" || return 1
            while IFS= read -r line || [ -n "$line" ]; do
                [[ "$line" == *' -> '* ]] || continue
                domain=${line%% -> *}
                validate_proxy_domain "$domain" >/dev/null 2>&1 || continue
                domain=${domain,,}; domain=${domain%.}
                printf '%s\n' "$domain"
            done < "$PROXY_CONFIG_FILE"
        fi
        site_domains
        if [ "$with_logs" = yes ] && certificate_safe_file "$CERT_STATE_DIR/sync.log"; then
            awk 'match($0, /\[[^]]+\]/) {print substr($0, RSTART+1, RLENGTH-2)}' "$CERT_STATE_DIR/sync.log" |
                while IFS= read -r domain; do
                    validate_proxy_domain "$domain" >/dev/null 2>&1 && printf '%s\n' "$domain"
                done
        fi
    } | sort -u
}

certificate_context_certificates() {
    local root cert subject expiry count=0
    if ! command -v caddy >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
        printf '\n已有证书：暂无法读取，请先在主菜单 11 检测并安装依赖。\n'
        return 0
    fi
    root=$(certificate_storage_root) || return 1
    printf '\n已有证书：\n'
    local -a candidates
    nul_records_read candidates certificate_candidates "$root" || return 1
    for cert in "${candidates[@]}"; do
        count=$((count+1)); subject=${cert%/*}; subject=${subject##*/}
        expiry=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null) || { printf '  %s：证书无法读取，请查看详细信息。\n' "$subject"; continue; }
        expiry=$(date -d "${expiry#notAfter=}" +%s) || continue
        printf '  %s：%s 到期。\n' "$subject" "$(certificate_ui_human_date "$expiry")"
    done
    [ "$count" -gt 0 ] || printf '  无已签发证书（尚未签发或未发现）。\n'
}

certificate_overview() {
    local scope=${1:-full}
    certificate_context_state || return 1
    case "$scope" in full|all) certificate_context_certificates || return 1 ;; esac
    printf '\n'
}

certificate_select_domain() {
    local scope=${1:-available} domains input domain index=0
    CERT_SELECTED_DOMAIN=''
    if [ "$scope" = registered ]; then domains=$(certificate_read_domains) || return 1
    else domains=$(certificate_available_domains) || return 1; fi
    local -a choices=()
    if [ -n "$domains" ]; then
        while IFS= read -r domain; do
            choices+=("$domain"); index=$((index+1))
            printf '  %s) %s\n' "$index" "$domain"
        done <<< "$domains"
    elif [ "$scope" = registered ]; then
        printf '当前没有已登记域名，无需取消复制。\n'; return 1
    else
        printf '当前没有可选域名，可输入已有站点的域名。\n'
    fi
    ui_read input '请选择域名编号或输入域名（0 取消）：' || return 1
    input=$(proxy_trim "$input")
    [ "$input" != 0 ] && [ -n "$input" ] || { printf '操作已取消。\n'; return 1; }
    if [[ "$input" =~ ^[0-9]+$ ]] && [ "${#input}" -le 6 ]; then
        index=$((10#$input))
        if [ "$index" -ge 1 ] && [ "$index" -le "${#choices[@]}" ]; then input=${choices[index-1]}
        else printf '域名编号无效。\n'; return 1; fi
    fi
    validate_proxy_domain "$input" || return 1
    input=${input,,}; input=${input%.}
    if [ "$scope" = registered ] && ! printf '%s\n' "$domains" | grep -Fxq -- "$input"; then
        printf '该域名未登记复制。\n'; return 1
    fi
    CERT_SELECTED_DOMAIN=$input
}

# 主菜单：组名占一行；其他行是 编号|名称|说明|名称颜色
MAIN_MENU=(
    '站点'
    '1|添加反向代理|你的域名 → 本机端口或其他网址'
    '2|管理站点|查看后端、设置密码、查看日志'
    '3|更换反代后端|证书和续签设置不变'
    '4|删除反向代理|可选保留或删除证书'
    '19|静态网站和跳转|打开目录里的文件 / 跳到别的网址'
    '证书'
    '5|证书管理|申请 / 删除 / 续签 / 复制'
    'Caddy 服务'
    '6|服务状态'
    '7|重启 Caddy|所有站点会短暂中断'
    '8|查看日志'
    '9|编辑 Caddyfile|检查通过后生效'
    '检查与恢复'
    '16|体检|只检查，不改动'
    '17|备份与恢复|备份配置，不含 Caddy 证书库'
    '18|撤销上次改动|如果连证书一起删了，就无法撤销'
    '安装与维护'
    '10|安装 Caddy|官方 APT 源'
    '11|检查并安装依赖|只安装缺少的软件包'
    '12|设置日志轮转|定期归档证书复制日志'
    '13|检查并更新脚本|确认后更新，不改配置和证书'
    '14|卸载 Caddy|停用站点，删除配置和证书|31'
    '15|卸载依赖|默认只卸载脚本安装并记录的包'
)

# show_menu_items <单列|两列>：两列时不显示说明和组名，左边 22 列
show_menu_items() {
    local entry number label desc sgr width left=0
    for entry in "${MAIN_MENU[@]}"; do
        if [[ "$entry" != *'|'* ]]; then
            [ "$left" = 0 ] || printf '\n'
            left=0
            if [ "$1" = 单列 ]; then printf '\n'; ui_group "$entry"
            elif [ "$entry" != "${MAIN_MENU[0]}" ]; then printf '\n'; fi
            continue
        fi
        IFS='|' read -r number label desc sgr <<< "$entry"
        if [ "$1" = 单列 ]; then ui_item "$number" "$label" "$desc" "$sgr"; continue; fi
        # 左边占到第几列记在 left，等右边那项出现时再补空格
        if [ "$left" = 0 ]; then printf ' '; else printf '%*s' "$((22 - left))" ''; fi
        ui_paint 36 "$(printf '%2s' "$number")"; printf ' '; ui_paint "$sgr" "$label"
        _ui_width " $number $label" width
        [ "$number" -ge 10 ] || width=$((width + 1))
        if [ "$left" = 0 ] && [ "$width" -lt 22 ]; then left=$width
        else printf '\n'; left=0; fi
    done
    [ "$left" = 0 ] || printf '\n'
    printf '\n'
}

show_menu() {
    local caddy_status count sites state color cols width narrow=no
    caddy_status=$(systemctl is-active caddy 2>/dev/null)
    count="反代 $(proxy_registry_domains 2>/dev/null | wc -l)"
    sites=$(site_domains 2>/dev/null | wc -l)
    [ "$sites" = 0 ] || count+="   静态/跳转 $sites"
    ui_page ''
    _ui_cols cols
    if [ -t 1 ] && [ "$cols" -lt 60 ]; then narrow=yes; else ui_header 'Caddy 一键部署与管理'; fi
    if [ "$caddy_status" = active ]; then color=32 state='● 运行中'
    elif check_caddy_installed; then color=33 state='○ 未运行'
    else color=33 state='○ 未安装'; fi
    printf '  Caddy '; ui_paint "$color" "$state"; ui_paint 90 "   $count"
    # 一行放不下时版本挪到下一行
    _ui_width "  Caddy $state   $count   脚本版本：$SCRIPT_VERSION" width
    if [ -t 1 ] && [ "$width" -gt "$cols" ]; then printf '\n  '; else printf '   '; fi
    ui_say 90 "脚本版本：$SCRIPT_VERSION"
    if [ "$narrow" = no ] && [ -n "${ECADDY_BIN:-}" ] && [ -x "$ECADDY_BIN" ]; then ui_sub '命令行用法：ecaddy -h'; fi
    certificate_main_summary 2>/dev/null || true
    if [ "$narrow" = yes ]; then
        ui_rule 90
        show_menu_items 两列
        printf '  '; ui_paint 36 0; printf ' 退出\n'
    else
        show_menu_items 单列
        ui_item 0 '退出'
    fi
    printf '\n'
}

# 需要 Caddy 的操作前调用：未安装时询问是否安装
caddy_require_installed() {
    local answer
    check_caddy_installed && return 0
    ui_warn '还没有安装 Caddy。'
    ui_read answer '现在安装吗？[Y/n]：' || return 1
    case "${answer,,}" in ''|y|yes) install_caddy ;; *) ui_sub '已取消。'; return 1 ;; esac
}

function certificate_menu() {
    local option
    while true; do
        ui_page '证书管理'
        ui_sub '添加反代时，Caddy 会自动申请证书。'
        printf '\n'
        ui_group '查看'
        ui_item 1 '证书列表' '有效期、续签、复制状态'
        ui_item 2 '等待证书签发' '查看签发进度'
        printf '\n'
        ui_group '申请、删除与续签'
        ui_item 3 '申请证书' '不添加反代'
        ui_item 4 '删除证书' '申请错了或不再需要'
        ui_item 5 '自动续签设置' '开关和提前天数'
        printf '\n'
        ui_group '复制证书和私钥给其他程序'
        ui_item 6 '设置复制目录' '按域名建子目录'
        ui_item 7 '开启自动复制'
        ui_item 8 '停止自动复制'
        ui_item 9 '立即复制一次'
        printf '\n'
        ui_group '诊断'
        ui_item 10 '查看域名日志'
        ui_item 11 '技术详情' '证书路径与原始字段'
        printf '\n'
        ui_item 0 '返回主菜单'
        printf '\n'
        ui_read option '请选择：' || return 0
        case "$option" in
            1) ui_page '证书列表'; certificate_browse_menu; continue ;;
            2) ui_page '等待证书签发'
                certificate_select_domain available && certificate_watch_domain "$CERT_SELECTED_DOMAIN" ;;
            3) ui_page '申请证书'; certificate_request_menu ;;
            4) ui_page '删除证书'; certificate_remove_menu ;;
            5) ui_page '自动续签设置'; certificate_renewal_menu ;;
            6) ui_page '设置复制目录'; certificate_set_directory_menu ;;
            7) ui_page '开启自动复制'
                if certificate_overview full && certificate_select_domain available; then
                    certificate_copy_enable "$CERT_SELECTED_DOMAIN" yes
                fi ;;
            8) ui_page '停止自动复制'
                if certificate_overview state && certificate_select_domain registered; then
                    certificate_copy_cancel "$CERT_SELECTED_DOMAIN"
                fi ;;
            9) ui_page '立即复制一次'; certificate_overview full && sync_certificates ;;
            10) ui_page '查看域名日志'
                if certificate_overview state && certificate_select_domain available; then
                    certificate_show_logs "$CERT_SELECTED_DOMAIN"
                fi ;;
            11) ui_page '证书技术详情'; certificate_technical_details ;;
            0|q|Q) return 0 ;;
            '') continue ;;
            *) ui_warn "没有选项 $option，请输入菜单里的编号。" ;;
        esac
        ui_pause || return 0
    done
}

# Debian/Ubuntu dependency ownership; records are data, never shell code.
dependency_manifest() {
    cat <<'PACKAGES'
curl|curl
gnupg|gpg
jq|jq
openssl|openssl
util-linux|flock
coreutils|realpath stat date sha256sum cp mv cmp mktemp install timeout tee cat chmod mkdir sort head tail cut tr readlink wc
findutils|find
grep|grep
sed|sed
mawk|awk
sudo|sudo
ca-certificates|
logrotate|logrotate
gzip|gzip
PACKAGES
}

dependency_package_name() { [[ "$1" =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9-]+)?$ ]]; }

dependency_installed() {
    local status
    status=$(dpkg-query -W -f='${db:Status-Status}\n' -- "$1" 2>/dev/null) || return 1
    [ "$status" = installed ]
}

dependency_related_packages() {
    local package tools
    while IFS='|' read -r package tools; do printf '%s\n' "$package"; done < <(dependency_manifest)
}

dependency_report() {
    local package tools tool available broken=0
    DEPENDENCY_MISSING_PACKAGES=()
    command -v dpkg-query >/dev/null 2>&1 || { certificate_error '需要 Debian/Ubuntu 的 dpkg-query。'; return 1; }
    printf '脚本依赖检测（仅安装缺失项）：\n'
    while IFS='|' read -r package tools; do
        available=1
        for tool in $tools; do command -v "$tool" >/dev/null 2>&1 || available=0; done
        [ -n "$tools" ] || { dependency_installed "$package" || available=0; }
        if [ "$available" -eq 1 ]; then printf '  已安装  %s\n' "$package"
        elif dependency_installed "$package"; then
            printf '  异常    %s（包已安装但命令不可用，未重复安装）\n' "$package"; broken=1
        else
            printf '  缺失    %s\n' "$package"; DEPENDENCY_MISSING_PACKAGES+=("$package")
        fi
    done < <(dependency_manifest)
    if command -v caddy >/dev/null 2>&1; then printf '  已安装  Caddy（由安装/卸载 Caddy 菜单管理）\n'
    else printf '  缺失    Caddy（请使用主菜单 10 安装）\n'; fi
    printf '\n'
    [ "$broken" -eq 0 ]
}

dependency_safe_record() {
    local mode
    certificate_safe_file "$1" || return 1
    mode=$(stat -c %a -- "$1") || return 1
    [ "$(stat -c %u -- "$1")" = 0 ] && (( (8#$mode & 0022) == 0 ))
}

dependency_prepare_state() {
    local file
    [ "$EUID" -eq 0 ] || { certificate_error '依赖管理需要 root。'; return 1; }
    command -v apt-get >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 || {
        certificate_error '依赖管理需要 apt-get 和 flock。'; return 1;
    }
    certificate_controlled_path "$DEPENDENCY_STATE_DIR" || return 1
    if [ -e "$DEPENDENCY_STATE_DIR" ]; then
        [ -d "$DEPENDENCY_STATE_DIR" ] && [ "$(stat -c %u -- "$DEPENDENCY_STATE_DIR")" = 0 ] || return 1
    else mkdir -p -m 700 -- "$DEPENDENCY_STATE_DIR" || return 1; fi
    for file in installed-packages pending-before pending-plan lock; do
        if [ -e "$DEPENDENCY_STATE_DIR/$file" ] || [ -L "$DEPENDENCY_STATE_DIR/$file" ]; then
            dependency_safe_record "$DEPENDENCY_STATE_DIR/$file" || { certificate_error "依赖记录不安全：$file"; return 1; }
        fi
    done
    chmod 700 -- "$DEPENDENCY_STATE_DIR"
}

dependency_read_owned() {
    local package file=$DEPENDENCY_STATE_DIR/installed-packages
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then return 0; fi
    dependency_safe_record "$file" || { certificate_error '安装归属记录不安全。'; return 1; }
    while IFS= read -r package || [ -n "$package" ]; do
        [ -n "$package" ] || continue
        dependency_package_name "$package" || { certificate_error '安装记录包含无效包名。'; return 1; }
        printf '%s\n' "$package"
    done < "$file"
}

dependency_snapshot() {
    local records
    records=$(dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\t${Essential}\t${Protected}\n') || return 1
    printf '%s\n' "$records" | awk -F '\t' '$2 == "installed" {print $1}' | LC_ALL=C sort -u > "$1" || return 1
    chmod 600 -- "$1"
}

dependency_save_owned() {
    local stage
    stage=$(mktemp "$DEPENDENCY_STATE_DIR/.owned.XXXXXX") || return 1
    if ! LC_ALL=C sort -u -- "$1" > "$stage" || ! chmod 600 -- "$stage" || ! mv -f -- "$stage" "$DEPENDENCY_STATE_DIR/installed-packages"; then
        rm -f -- "$stage"; certificate_error '依赖安装归属记录保存失败。'; return 1
    fi
}

dependency_pending_clear() { rm -f -- "$DEPENDENCY_STATE_DIR/pending-before" "$DEPENDENCY_STATE_DIR/pending-plan"; }

dependency_no_pending() {
    if [ -e "$DEPENDENCY_STATE_DIR/pending-before" ] || [ -e "$DEPENDENCY_STATE_DIR/pending-plan" ]; then
        certificate_error "发现未完成的安装事务。请核对 $DEPENDENCY_STATE_DIR/pending-before 与 pending-plan；为避免误归属，本次不自动认领或卸载现有包。"
        return 1
    fi
}

dependency_install_menu() (
    umask 077
    local answer package plan before after rc=0 owned actual stage lock_fd
    dependency_report || return 1
    [ "${#DEPENDENCY_MISSING_PACKAGES[@]}" -gt 0 ] || { printf '所有依赖已满足，无需安装；已有包归属保持不变。\n'; return 0; }
    printf '本次仅安装以下缺失项：\n'; printf '  %s\n' "${DEPENDENCY_MISSING_PACKAGES[@]}"
    printf '确认安装？[y/N，回车取消]：\n'
    IFS= read -r answer || return 0
    case "${answer,,}" in y|yes) ;; *) printf '操作已取消。\n'; return 0 ;; esac
    dependency_prepare_state || return 1
    exec {lock_fd}> "$DEPENDENCY_STATE_DIR/lock" || return 1
    flock -x -w 30 "$lock_fd" || { certificate_error '依赖管理锁暂忙。'; return 1; }
    dependency_no_pending || return 1
    stage=$(mktemp -d "$DEPENDENCY_STATE_DIR/.transaction.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    dependency_report || return 1
    [ "${#DEPENDENCY_MISSING_PACKAGES[@]}" -gt 0 ] || { printf '缺失项已由其他操作安装，本次未新增归属。\n'; return 0; }
    apt-get update || { certificate_error '软件包索引更新失败，未安装。'; return 1; }
    dependency_snapshot "$stage/before" || return 1
    plan=$(LC_ALL=C apt-get --simulate --no-remove --no-install-recommends install -- "${DEPENDENCY_MISSING_PACKAGES[@]}") || return 1
    if printf '%s\n' "$plan" | grep -q '^Remv '; then certificate_error '安装计划包含移除，已拒绝。'; return 1; fi
    printf '%s\n' "$plan" | awk '$1 == "Inst" {print $2}' | LC_ALL=C sort -u > "$stage/plan"
    while IFS= read -r package; do dependency_package_name "$package" || return 1; done < "$stage/plan"
    printf '\nAPT 本次安装计划（含所需传递依赖）：\n'; cat -- "$stage/plan"
    install -m 600 -- "$stage/before" "$DEPENDENCY_STATE_DIR/pending-before" &&
        install -m 600 -- "$stage/plan" "$DEPENDENCY_STATE_DIR/pending-plan" || return 1
    apt-get --no-remove --no-install-recommends install -y -- "${DEPENDENCY_MISSING_PACKAGES[@]}" || rc=$?
    dependency_snapshot "$stage/after" || { certificate_error '安装后状态读取失败；保留事务快照。'; return 1; }
    owned=$(dependency_read_owned) || return 1
    printf '%s\n' "$owned" | sed '/^$/d' > "$stage/owned"
    LC_ALL=C comm -13 "$stage/before" "$stage/after" > "$stage/new"
    local -A planned=()
    while IFS= read -r package; do planned["${package%%:*}"]=1; done < "$stage/plan"
    while IFS= read -r package; do
        [ -n "$package" ] || continue
        if [ "${planned[${package%%:*}]:-0}" = 1 ]; then
            printf '%s\n' "$package" >> "$stage/owned"
            printf '已记录本功能新安装：%s\n' "$package"
        fi
    done < "$stage/new"
    dependency_save_owned "$stage/owned" || return 1
    dependency_pending_clear || return 1
    if [ "$rc" -ne 0 ]; then certificate_error '安装未全部成功，已记录实际成功安装的新包。'; return "$rc"; fi
    printf '依赖安装完成；原有依赖未记为本功能安装。\n'
)

dependency_protected() {
    local flags base=${1%%:*}
    case "$base" in bash|apt|dpkg|systemd|systemd-sysv|coreutils|findutils|grep|sed|mawk|gawk|util-linux|libc6) return 0 ;; esac
    flags=$(dpkg-query -W -f='${Essential}\t${Protected}\n' -- "$1" 2>/dev/null) || return 0
    [[ "$flags" == *yes* ]]
}

dependency_uninstall_menu() (
    umask 077
    local choice answer owned candidates package plan rc=0 stage lock_fd
    printf '请选择要卸载的依赖：\n 1) 只卸载脚本安装并记录的包（默认）\n 2) 卸载所有可卸载的相关包，包括原有的包\n 0) 取消\n'
    IFS= read -r choice || return 0
    case "$choice" in ''|1) choice=1 ;; 2) ;; 0) return 0 ;; *) certificate_error '无效卸载范围。'; return 1 ;; esac
    dependency_prepare_state || return 1
    exec {lock_fd}> "$DEPENDENCY_STATE_DIR/lock" || return 1
    flock -x -w 30 "$lock_fd" || return 1
    dependency_no_pending || return 1
    owned=$(dependency_read_owned) || return 1
    if [ "$choice" = 1 ]; then candidates=$owned
    else candidates=$(printf '%s\n%s\n' "$(dependency_related_packages)" "$owned" | sed '/^$/d' | LC_ALL=C sort -u); fi
    local -a selected=()
    local -A allowed=()
    while IFS= read -r package; do
        [ -n "$package" ] || continue
        dependency_installed "$package" || continue
        if dependency_protected "$package"; then printf '保留系统基础/受保护包：%s\n' "$package"; continue; fi
        selected+=("$package"); allowed["${package%%:*}"]=1
    done <<< "$candidates"
    [ "${#selected[@]}" -gt 0 ] || { printf '本次范围内没有可卸载依赖。\n'; return 0; }
    plan=$(LC_ALL=C apt-get --simulate -o APT::Get::AutomaticRemove=false remove -- "${selected[@]}") || return 1
    local -a removals=()
    while IFS= read -r package; do
        [ -n "$package" ] || continue
        dependency_package_name "$package" || return 1
        if [ "${allowed[${package%%:*}]:-0}" != 1 ] || dependency_protected "$package"; then
            printf 'APT 还将移除清单外或受保护的包：%s\n' "$package"
            certificate_error '该卸载计划超出范围，已停止；没有卸载任何包。'; return 1
        fi
        removals+=("$package")
    done < <(printf '%s\n' "$plan" | awk '$1 == "Remv" {print $2}')
    [ "${#removals[@]}" -gt 0 ] || { printf 'APT 没有需要移除的项目。\n'; return 0; }
    printf '\n本次将卸载的具体项目：\n'; printf '  %s\n' "${removals[@]}"
    printf '只卸载列出的软件包，不运行 autoremove。\n确认卸载？[y/N，回车取消]：\n'
    IFS= read -r answer || return 0
    case "${answer,,}" in y|yes) ;; *) printf '操作已取消。\n'; return 0 ;; esac
    stage=$(mktemp -d "$DEPENDENCY_STATE_DIR/.uninstall.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    apt-get -o APT::Get::AutomaticRemove=false remove -y -- "${removals[@]}" || rc=$?
    : > "$stage/owned"
    while IFS= read -r package; do
        [ -n "$package" ] || continue
        dependency_installed "$package" && printf '%s\n' "$package" >> "$stage/owned"
    done <<< "$owned"
    dependency_save_owned "$stage/owned" || return 1
    if [ "$rc" -ne 0 ]; then certificate_error '卸载未全部成功；未卸载的安装记录已保留。'; return "$rc"; fi
    printf '依赖卸载完成；未选中的原有依赖保持不变。\n'
)

# Log views and dedicated rotation of easy_Caddy-owned files.
log_file_view() {
    local file=$1
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then printf '暂无日志（文件尚未生成）。\n'; return 0; fi
    certificate_safe_file "$file" || { certificate_error '日志不是安全普通文件。'; return 1; }
    if [ -s "$file" ]; then tail -n 200 -- "$file"
    else printf '暂无日志（文件为空）。\n'; fi
}

log_journal_view() {
    local output
    output=$(journalctl -u "$1" --no-pager -n 200 2>&1) || { certificate_error "日志读取失败：$output"; return 1; }
    if [ -n "$output" ]; then printf '%s\n' "$output"
    else printf '暂无服务日志。\n'; fi
}

logs_menu() {
     local option
     while true; do
         ui_page '查看日志'
         ui_item 1 'Caddy 服务日志' '最近 200 行'
         ui_item 2 '证书同步文件日志' '最近 200 行'
         ui_item 3 '证书同步任务日志' '最近 200 行'
         ui_item 4 '按域名查看日志' '先选择域名'
         ui_rule '90' '─'
         ui_item 0 '返回'
         printf '请选择：'
         IFS= read -r option || return 0
         case "$option" in
             1) ui_page 'Caddy 服务日志'; log_journal_view caddy ;;
             2) ui_page '证书同步文件日志'; log_file_view "$CERT_STATE_DIR/sync.log" ;;
             3) ui_page '证书同步任务日志'; log_journal_view easy-caddy-cert-sync ;;
             4) ui_page '按域名查看日志'
                 if certificate_overview state && certificate_select_domain available; then certificate_show_logs "$CERT_SELECTED_DOMAIN"; fi ;;
             0) return 0 ;;
             *) ui_page '选项提示'; ui_warn '无效日志选项。' ;;
         esac
         ui_pause || return 0
     done
}

log_rotation_safe_file() {
    local mode
    if [ ! -e "$1" ] && [ ! -L "$1" ]; then return 0; fi
    certificate_safe_file "$1" || return 1
    mode=$(stat -c %a -- "$1") || return 1
    [ "$(stat -c %u -- "$1")" = 0 ] && (( (8#$mode & 0022) == 0 ))
}

log_rotation_paths() {
    local path
    for path in "$LOG_MANAGER_STATE_DIR" "$LOG_SYSTEMD_UNIT_DIR" "$CERT_STATE_DIR"; do
        certificate_absolute_path "$path" >/dev/null && certificate_controlled_path "$path" || return 1
    done
    for path in "$LOG_MANAGER_STATE_DIR/logrotate.conf" "$LOG_MANAGER_STATE_DIR/period" "$LOG_MANAGER_STATE_DIR/logrotate.status" "$LOG_MANAGER_STATE_DIR/rotation.lock" \
                "$LOG_SYSTEMD_UNIT_DIR/easy-caddy-logrotate.service" "$LOG_SYSTEMD_UNIT_DIR/easy-caddy-logrotate.timer" "$CERT_STATE_DIR/sync.log"; do
        log_rotation_safe_file "$path" || { certificate_error "日志轮转对象不安全：$path"; return 1; }
    done
}

log_rotation_show() {
    local period='未设置' state='未启用' value
    log_rotation_paths || return 1
    if [ -e "$LOG_MANAGER_STATE_DIR/period" ]; then
        value=$(cat -- "$LOG_MANAGER_STATE_DIR/period") || return 1
        case "$value" in daily) period='每天' ;; weekly) period='每周' ;; monthly) period='每月' ;; *) certificate_error '轮转周期记录无效。'; return 1 ;; esac
    fi
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet easy-caddy-logrotate.timer; then state='运行中'; fi
    ui_group '当前设置'
    printf '  轮转周期：%s\n  定时检查：%s（每小时检查）\n' "$period" "$state"
    printf '  保留 14 份；超过 10 MiB 提前轮转。\n  轮转文件：\n  %s/sync.log\n' "$CERT_STATE_DIR"
    ui_sub 'Caddy 与任务服务日志：'
    ui_sub '沿用 journald 现有保留策略；'
    ui_sub '本设置管理脚本文件日志。'
    command -v logrotate >/dev/null 2>&1 || { printf '  '; ui_say '33' '缺少 logrotate。'; printf '  '; ui_say '33' '请先通过主菜单 11 安装依赖。'; }
}

log_rotation_quote() {
    local value=$1
    value=${value//\\/\\\\}; value=${value//\"/\\\"}
    printf '"%s"' "$value"
}

log_rotation_unit_quote() {
    local value=$1
    value=${value//%/%%}
    log_rotation_quote "$value"
}

log_rotation_atomic_file() {
    local stage
    stage=$(mktemp "${2}.stage.XXXXXX") || return 1
    if ! install -m 600 -- "$1" "$stage" || ! mv -f -- "$stage" "$2"; then rm -f -- "$stage"; return 1; fi
}

log_rotation_apply() (
    umask 077
    local period=$1 binary stage lock_fd path name was_active=0 restore_failed=0
    case "$period" in daily|weekly|monthly) ;; *) certificate_error '轮转周期只支持 daily、weekly、monthly。'; return 1 ;; esac
    [ "$EUID" -eq 0 ] || { certificate_error '日志轮转设置需要 root。'; return 1; }
    binary=$(command -v logrotate) || { certificate_error '缺少 logrotate，请先在主菜单 11 安装依赖。'; return 1; }
    binary=$(readlink -f -- "$binary") || return 1
    [[ "$binary" == /* && ! "$binary" =~ [[:cntrl:]] ]] || return 1
    command -v systemctl >/dev/null 2>&1 || { certificate_error '需要 systemd 执行定时轮转。'; return 1; }
    log_rotation_paths || return 1
    mkdir -p -m 700 -- "$LOG_MANAGER_STATE_DIR" || return 1
    [ "$(stat -c %u -- "$LOG_MANAGER_STATE_DIR")" = 0 ] || return 1
    exec {lock_fd}> "$LOG_MANAGER_STATE_DIR/rotation.lock" || return 1
    flock -x -w 30 "$lock_fd" || return 1
    log_rotation_paths || return 1
    stage=$(mktemp -d "$LOG_MANAGER_STATE_DIR/.rotation.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    {
        log_rotation_quote "$CERT_STATE_DIR/sync.log"; printf ' {\n    %s\n    rotate 14\n    maxsize 10M\n    missingok\n    notifempty\n    compress\n    delaycompress\n    copytruncate\n    su root root\n}\n' "$period"
    } > "$stage/logrotate.conf" || return 1
    if ! "$binary" --debug --state "$LOG_MANAGER_STATE_DIR/logrotate.status" "$stage/logrotate.conf" > "$stage/validation.log" 2>&1; then
        certificate_error '轮转配置校验失败；未启用。'; cat -- "$stage/validation.log" >&2; return 1
    fi
    {
        printf '[Unit]\nDescription=Rotate easy_Caddy file logs\n\n[Service]\nType=oneshot\nUser=root\nUMask=0077\n'
        printf 'ExecStart='; log_rotation_unit_quote "$binary"
        printf ' --state '; log_rotation_unit_quote "$LOG_MANAGER_STATE_DIR/logrotate.status"
        printf ' '; log_rotation_unit_quote "$LOG_MANAGER_STATE_DIR/logrotate.conf"; printf '\n'
    } > "$stage/easy-caddy-logrotate.service" || return 1
    printf '[Unit]\nDescription=Check easy_Caddy log rotation hourly\n\n[Timer]\nOnCalendar=hourly\nPersistent=true\nAccuracySec=1min\nUnit=easy-caddy-logrotate.service\n\n[Install]\nWantedBy=timers.target\n' > "$stage/easy-caddy-logrotate.timer" || return 1
    printf '%s\n' "$period" > "$stage/period"
    mkdir -p -m 700 -- "$LOG_SYSTEMD_UNIT_DIR" || return 1
    local -a names=(logrotate.conf period easy-caddy-logrotate.service easy-caddy-logrotate.timer)
    local -a targets=("$LOG_MANAGER_STATE_DIR/logrotate.conf" "$LOG_MANAGER_STATE_DIR/period" "$LOG_SYSTEMD_UNIT_DIR/easy-caddy-logrotate.service" "$LOG_SYSTEMD_UNIT_DIR/easy-caddy-logrotate.timer")
    local i failed=0
    for i in "${!targets[@]}"; do
        if [ -e "${targets[i]}" ]; then cp -p -- "${targets[i]}" "$stage/original-${names[i]}" || return 1; fi
    done
    systemctl is-active --quiet easy-caddy-logrotate.timer && was_active=1
    for i in "${!targets[@]}"; do
        log_rotation_atomic_file "$stage/${names[i]}" "${targets[i]}" || { failed=1; break; }
    done
    if [ "$failed" -eq 0 ]; then
        systemctl daemon-reload && systemctl enable --now easy-caddy-logrotate.timer || failed=1
    fi
    if [ "$failed" -ne 0 ]; then
        if [ "$was_active" -eq 0 ]; then
            systemctl stop easy-caddy-logrotate.timer >/dev/null 2>&1 || :
            systemctl disable easy-caddy-logrotate.timer >/dev/null 2>&1 || :
        fi
        for i in "${!targets[@]}"; do
            if [ -e "$stage/original-${names[i]}" ]; then cp -p -- "$stage/original-${names[i]}" "${targets[i]}" || restore_failed=1
            else rm -f -- "${targets[i]}" || restore_failed=1; fi
        done
        systemctl daemon-reload >/dev/null 2>&1 || restore_failed=1
        if [ "$was_active" -eq 1 ]; then systemctl restart easy-caddy-logrotate.timer >/dev/null 2>&1 || restore_failed=1; fi
        if [ "$restore_failed" -eq 0 ]; then certificate_error '轮转设置未启用，已恢复原设置。'
        else certificate_error '轮转设置失败，恢复未全部成功，请检查管理文件和专用 timer。'; fi
        return 1
    fi
    printf '日志轮转已启用：%s；每小时检查，14 份，超过 10 MiB 提前轮转。\n' "$period"
)

log_rotation_menu() {
     local choice period answer
     log_rotation_show || return 1
     ui_ask '请选择轮转周期：'
     ui_item 1 '每天'
     ui_item 2 '每周'
     ui_item 3 '每月'
     ui_rule '90' '─'
     ui_item 0 '返回'
     IFS= read -r choice || return 0
     case "$choice" in 1) period=daily ;; 2) period=weekly ;; 3) period=monthly ;; 0|'') return 0 ;; *) certificate_error '无效轮转周期。'; return 1 ;; esac
     printf '\n将轮转 %s/sync.log，保留14份，大小触发10MiB，周期%s。\n' "$CERT_STATE_DIR" "$period"
     ui_ask '确认应用？[y/N，回车取消]：'
     IFS= read -r answer || return 0
     case "${answer,,}" in y|yes) log_rotation_apply "$period" ;; *) printf '操作已取消。\n' ;; esac
}

#--------------------------------------------
# 证书导出：运行环境发现、受限数据文件、每域名单次同步
# 不执行配置数据；不读取 acme/pki 目录中的账户或 CA 私钥。
#--------------------------------------------
function certificate_error() { printf '错误：%s\n' "$*" >&2; }

function certificate_dependencies() {
    local tool missing=0
    for tool in caddy jq openssl flock realpath stat date sha256sum find cp mv cmp mktemp; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            certificate_error "缺少依赖 $tool（安装 jq、openssl、util-linux、coreutils 和 Caddy）。"
            missing=1
        fi
    done
    [ "$missing" -eq 0 ]
}

function certificate_absolute_path() {
    local path=$1 part current=/ normalized
    [[ "$path" == /* && ! "$path" =~ [[:cntrl:]] ]] || {
        certificate_error "需要不含控制字符的绝对路径：$path"; return 1;
    }
    # 先检查原输入中的祖先，再规范化；link/.. 不能隐藏被经过的链接。
    local -a parts
    IFS=/ read -r -a parts <<< "${path#/}"
    for part in "${parts[@]}"; do
        [ -z "$part" ] && continue
        current=${current%/}/$part
        if [ -L "$current" ]; then
            certificate_error "拒绝 symlink 路径：$current"; return 1
        fi
    done
    normalized=$(realpath -ms -- "$path") || return 1
    # 逐段检查，包括尚未创建的路径的现有祖先；不跟随符号链接。
    current=/
    IFS=/ read -r -a parts <<< "${normalized#/}"
    for part in "${parts[@]}"; do
        [ -z "$part" ] && continue
        current=${current%/}/$part
        if [ -L "$current" ]; then
            certificate_error "拒绝 symlink 路径：$current"; return 1
        fi
    done
    printf '%s\n' "$normalized"
}

function certificate_safe_file() {
    local file=$1
    [ -f "$file" ] && [ ! -L "$file" ] &&
        [ "$(stat -c %h -- "$file" 2>/dev/null)" = 1 ]
}

function certificate_controlled_path() {
    local path=$1 current=$1 mode uid
    certificate_absolute_path "$path" >/dev/null || return 1
    while [ "$current" != / ]; do
        if [ -e "$current" ]; then
            [ -d "$current" ] || { certificate_error "不是目录：$current"; return 1; }
            uid=$(stat -c %u -- "$current") || return 1
            mode=$(stat -c %a -- "$current") || return 1
            # root 的受限工作树；共享 /tmp 的 sticky bit 不允许替换 root 的子目录。
            if [ "$uid" != 0 ] || { (( (8#$mode & 0022) != 0 )) &&
                ! { [ "$current" = /tmp ] && (( (8#$mode & 01000) != 0 )); }; }; then
                certificate_error "目录不由 root 安全控制：$current"; return 1
            fi
        fi
        current=${current%/*}; [ -n "$current" ] || current=/
    done
}

# Service environment stays literal data in a subshell. Never eval it or print it.
function caddy_adapt_service_environment() (
    set +x
    local pid=$1 entry variable executable env_executable declaration
    shift
    executable=$(command -v caddy) || return 1
    env_executable=$(command -v env) || return 1
    set -- "$executable" "$1" "$env_executable"
    [ "$pid" -gt 0 ] && [ -r "/proc/$pid/environ" ] || {
        certificate_error '无法可靠读取运行 Caddy 服务环境，未执行 adapt。'; return 1;
    }
    while IFS= read -r variable; do
        export -n "$variable" || {
            certificate_error '无法隔离管理环境，未执行 adapt。'; return 1;
        }
    done < <(compgen -e)
    while IFS= read -r -d '' entry; do
        [[ "$entry" =~ ^[a-zA-Z_][a-zA-Z0-9_]*= ]] || {
            certificate_error '运行服务环境有无法安全处理的变量名称，未执行 adapt。'; return 1;
        }
        if [[ "$entry" = _=* ]]; then
            set -- "$1" "$2" "$3" "${entry#_=}"
        else
            variable=${entry%%=*}
            case "$variable" in
                pid|entry|variable|executable|env_executable|declaration|BASH*|RANDOM|SRANDOM|SECONDS|LINENO|HISTCMD|EPOCH*)
                    certificate_error '服务环境键与 Shell 内部状态冲突，无法可靠解析；未执行 adapt。'
                    return 1 ;;
            esac
            declaration=$(declare -p "$variable" 2>/dev/null) || declaration=''
            if [ -n "$declaration" ] && [[ ! "$declaration" =~ ^declare\ (-x|--)\  ]]; then
                certificate_error '服务环境键具有特殊 Shell 属性，无法按原值安全解析；未执行 adapt。'
                return 1
            fi
            export "$entry" || {
                certificate_error '无法设置运行服务环境，未执行 adapt。'; return 1;
            }
        fi
    done < "/proc/$pid/environ" || {
        certificate_error '读取运行服务环境失败，未执行 adapt。'; return 1;
    }
    # Bash would inject its executable into _. GNU env can preserve its real
    # service value (or absence) without exposing the complete environment.
    if [ "$#" -eq 4 ]; then
        exec "$3" "_=$4" "$1" adapt --adapter caddyfile --config "$2"
    else
        exec "$3" -u _ "$1" adapt --adapter caddyfile --config "$2"
    fi
)

function certificate_storage_root() {
    local tool json module root pid entry home='' xdg='' service_env environment_files token user cwd
    for tool in caddy jq realpath; do
        command -v "$tool" >/dev/null 2>&1 || { certificate_error "缺少依赖 $tool。"; return 1; }
    done
    if [ "${EASY_CADDY_TEST_MODE:-0}" = 1 ] && [ -n "${CERT_STORAGE_DIR_OVERRIDE:-}" ]; then
        certificate_absolute_path "$CERT_STORAGE_DIR_OVERRIDE"
        return $?
    fi
    [ -r "$CADDYFILE" ] || { certificate_error "无法读取 Caddyfile：$CADDYFILE"; return 1; }
    pid=$(systemctl show caddy --property=MainPID --value 2>/dev/null) || pid=0
    [[ "$pid" =~ ^[0-9]+$ ]] || pid=0
    if [ "$pid" -gt 0 ]; then
        json=$(caddy_adapt_quiet caddy_adapt_service_environment "$pid" "$CADDYFILE") || {
            certificate_error '无法使用运行服务环境解析 Caddyfile/import，未扫描证书。'; return 1;
        }
    else
        # Imports may introduce parse-time variables even when the main file has
        # none. A stopped service has no authoritative process environment.
        if grep -qF '{$' "$CADDYFILE" || grep -Eq '(^|[[:space:]])import([[:space:]]|$)' "$CADDYFILE"; then
            certificate_error 'Caddy 服务未运行，无法可靠解析 Caddyfile/import 的服务环境；未扫描证书。'
            return 1
        fi
        json=$(caddy_adapt_quiet caddy adapt --adapter caddyfile --config "$CADDYFILE") || {
            certificate_error 'Caddy adapt 失败，未扫描证书。'; return 1;
        }
    fi
    if ! jq -e 'type == "object"' >/dev/null 2>&1 <<< "$json"; then
        certificate_error 'Caddy adapt 未返回有效 JSON。'; return 1
    fi
    if jq -e 'any(.apps.tls.automation.policies[]?; .storage != null)' >/dev/null <<< "$json"; then
        certificate_error '不支持 TLS automation policy storage 覆盖的证书导出。'; return 1
    fi
    module=$(jq -er 'if .storage == null then "file_system" else .storage.module end | select(type == "string")' <<< "$json") || {
        certificate_error '无法识别 storage module。'; return 1;
    }
    [ "$module" = file_system ] || { certificate_error "不支持该 storage 导出：$module"; return 1; }
    root=$(jq -er '(.storage.root // "") | select(type == "string")' <<< "$json") || return 1
    if [ -n "$root" ]; then
        local reference variable value resolved=0
        while [[ "$root" =~ \{env\.([a-zA-Z_][a-zA-Z0-9_]*)\} ]]; do
            reference=${BASH_REMATCH[0]}; variable=${BASH_REMATCH[1]}; value=''
            [ "$pid" -gt 0 ] && [ -r "/proc/$pid/environ" ] || {
                certificate_error 'storage root 环境占位符无法取得运行服务环境。'; return 1;
            }
            while IFS= read -r -d '' entry; do
                if [[ "$entry" = "$variable="* ]]; then value=${entry#*=}; break; fi
            done < "/proc/$pid/environ"
            [ -n "$value" ] && [[ "$value" != *'{'* && "$value" != *'}'* ]] || {
                certificate_error "storage root 引用的服务变量未定义或未解析：$variable"; return 1;
            }
            root=${root//"$reference"/"$value"}
            resolved=$((resolved+1)); [ "$resolved" -le 16 ] || return 1
        done
        [[ "$root" != *'{'* && "$root" != *'}'* ]] || {
            certificate_error 'storage root 含未解析占位符，未扫描。'; return 1;
        }
        if [[ "$root" != /* ]]; then
            [ "$pid" -gt 0 ] && cwd=$(readlink -e "/proc/$pid/cwd") || {
                certificate_error '相对 storage root 无法确定运行进程 cwd。'; return 1;
            }
            root=$cwd/$root
        fi
        [ "$pid" -gt 0 ] || printf '提示：Caddy 服务未运行，按 literal storage root 只读查找。\n' >&2
        certificate_absolute_path "$root"
        return $?
    fi
    if [ "${EASY_CADDY_TEST_MODE:-0}" = 1 ] && [ -n "${CADDY_SERVICE_HOME_OVERRIDE:-}" ]; then
        home=$CADDY_SERVICE_HOME_OVERRIDE
        xdg=${CADDY_SERVICE_XDG_DATA_HOME_OVERRIDE:-}
    elif [ "$pid" -gt 0 ]; then
        [ -r "/proc/$pid/environ" ] || { certificate_error '无法读取 Caddy 进程环境。'; return 1; }
        while IFS= read -r -d '' entry; do
            case "$entry" in HOME=*) home=${entry#HOME=} ;; XDG_DATA_HOME=*) xdg=${entry#XDG_DATA_HOME=} ;; esac
        done < "/proc/$pid/environ"
    else
        # 仅接受无需 shell 解析的 unit 环境。不能推断管理脚本的 HOME/XDG。
        # A stopped service has no process environment to resolve EnvironmentFile overrides.
        environment_files=$(systemctl show caddy --property=EnvironmentFiles --value 2>/dev/null) || {
            certificate_error '无法读取服务 EnvironmentFile 来源，未扫描证书。'; return 1
        }
        if [[ "$environment_files" =~ [^[:space:]] ]]; then
            certificate_error '服务未运行，EnvironmentFile 环境无法可靠解析；未扫描证书。'
            return 1
        fi
        service_env=$(systemctl show caddy --property=Environment --value 2>/dev/null) || return 1
        [[ "$service_env" != *[\"\'\\]* ]] || { certificate_error '服务未运行，unit 环境无法安全解析。'; return 1; }
        local -a service_values
        read -r -a service_values <<< "$service_env"
        for token in "${service_values[@]}"; do
            case "$token" in HOME=*) home=${token#HOME=} ;; XDG_DATA_HOME=*) xdg=${token#XDG_DATA_HOME=} ;; esac
        done
        user=$(systemctl show caddy --property=User --value 2>/dev/null) || user=''
        if [ -z "$home" ] && [ -n "$user" ]; then
            home=$(getent passwd "$user" | cut -d: -f6)
        fi
        [ -n "$home" ] || { certificate_error '服务未运行，无法确定可信 HOME/XDG 数据目录。'; return 1; }
        printf '提示：Caddy 服务未运行，依据 service User/unit 环境推断数据目录。\n' >&2
    fi
    if [ -n "$xdg" ]; then root=$xdg/caddy
    elif [ -n "$home" ]; then root=$home/.local/share/caddy
    else certificate_error 'Caddy 进程没有可信 HOME/XDG_DATA_HOME，未扫描。'; return 1
    fi
    certificate_absolute_path "$root"
}

function certificate_validate_destination() {
    local path root protected
    path=$(certificate_absolute_path "$1") || return 1
    case "$path" in /|/etc|/usr|/var|/root|/tmp|/home|/opt|/srv|/bin|/sbin|/lib|/lib64|/run|/proc|/sys|/dev)
        certificate_error "目的目录过于宽泛：$path"; return 1 ;; esac
    certificate_controlled_path "$path" || return 1
    root=$(certificate_storage_root) || return 1
    if [[ "$path" = "$root" || "$path" = "$root/"* || "$root" = "$path/"* ]]; then
        certificate_error '目的目录与 Caddy storage 重叠。'; return 1
    fi
    for protected in "$CADDYFILE" "$PROXY_CONFIG_FILE" "$CERT_STATE_DIR" "$CERT_WORKER_INSTALL_DIR" "$CERT_SYSTEMD_UNIT_DIR"; do
        protected=$(realpath -ms -- "$protected") || return 1
        if [[ "$path" = "$protected" || "$path" = "$protected/"* || "$protected" = "$path/"* ]]; then
            certificate_error "目的目录与受保护路径重叠：$protected"; return 1
        fi
    done
    printf '%s\n' "$path"
}

function certificate_state_prepare() {
    [ "$EUID" -eq 0 ] || { certificate_error '证书设置/同步需要 root；请用 sudo bash easyCaddy.sh。'; return 1; }
    certificate_controlled_path "$CERT_STATE_DIR" || return 1
    if [ ! -d "$CERT_STATE_DIR" ]; then mkdir -p -m 700 -- "$CERT_STATE_DIR" || return 1; fi
    local file mode
    for file in "$CERT_STATE_DIR/export-directory" "$CERT_STATE_DIR/export-domains" "$CERT_STATE_DIR/sync.lock" "$CERT_STATE_DIR/sync.log"; do
        if [ -e "$file" ] || [ -L "$file" ]; then
            mode=$(stat -c %a -- "$file") || return 1
            certificate_safe_file "$file" && [ "$(stat -c %u -- "$file")" = 0 ] && (( (8#$mode & 0022) == 0 )) || {
                certificate_error "状态对象不安全：$file"; return 1;
            }
        fi
    done
}

function certificate_read_directory() {
    local path extra
    certificate_safe_file "$CERT_STATE_DIR/export-directory" || { certificate_error '尚未设置安全的证书目的目录。'; return 1; }
    { IFS= read -r path || [ -n "$path" ]; } < "$CERT_STATE_DIR/export-directory" || return 1
    if [ "$(awk 'END {print NR}' "$CERT_STATE_DIR/export-directory")" != 1 ]; then
        certificate_error '目录设置必须只有一行。'; return 1
    fi
    [ -n "$path" ] || { certificate_error '证书目的目录为空。'; return 1; }
    printf '%s\n' "$path"
}

function certificate_read_domains() {
    local domain canonical
    [ -e "$CERT_STATE_DIR/export-domains" ] || { [ ! -L "$CERT_STATE_DIR/export-domains" ]; return $?; }
    certificate_safe_file "$CERT_STATE_DIR/export-domains" || { certificate_error '域名登记对象不安全。'; return 1; }
    while IFS= read -r domain || [ -n "$domain" ]; do
        [ -n "$domain" ] || continue
        validate_proxy_domain "$domain" >/dev/null || { certificate_error "畸形域名登记：$domain"; return 1; }
        canonical=${domain,,}; canonical=${canonical%.}
        [ "$canonical" = "$domain" ] || { certificate_error "域名登记未规范化：$domain"; return 1; }
        printf '%s\n' "$domain"
    done < "$CERT_STATE_DIR/export-domains"
}

function set_certificate_export_directory() (
    umask 077
    local path lock_fd stage
    path=$(certificate_validate_destination "$1") || return 1
    certificate_state_prepare || return 1
    exec {lock_fd}> "$CERT_STATE_DIR/sync.lock" || return 1
    flock -x -w 20 "$lock_fd" || { certificate_error '证书状态锁暂忙。'; return 1; }
    stage=$(mktemp "$CERT_STATE_DIR/.directory.XXXXXX") || return 1
    if ! printf '%s\n' "$path" > "$stage" || ! mv -f -- "$stage" "$CERT_STATE_DIR/export-directory"; then
        rm -f -- "$stage"; certificate_error '目的目录设置保存失败。'; return 1
    fi
    printf '证书目的目录已保存：%s\n' "$path"
)

function certificate_update_registration() (
    umask 077
    local domain=$1 operation=$2 lock_fd domains line stage
    validate_proxy_domain "$domain" >/dev/null || { certificate_error '无效导出域名。'; return 1; }
    domain=${domain,,}; domain=${domain%.}
    if [ "$operation" = remove ] && [ ! -e "$CERT_STATE_DIR/export-domains" ]; then return 0; fi
    certificate_state_prepare || return 1
    exec {lock_fd}> "$CERT_STATE_DIR/sync.lock" || return 1
    flock -x -w 20 "$lock_fd" || { certificate_error '证书状态锁暂忙。'; return 1; }
    domains=$(certificate_read_domains) || return 1
    stage=$(mktemp "$CERT_STATE_DIR/.domains.XXXXXX") || return 1
    while IFS= read -r line; do
        [ -n "$line" ] && [ "$line" != "$domain" ] && printf '%s\n' "$line"
    done <<< "$domains" > "$stage"
    if [ "$operation" = add ]; then printf '%s\n' "$domain" >> "$stage" || return 1; fi
    if ! LC_ALL=C sort -u -o "$stage" "$stage" || ! mv -f -- "$stage" "$CERT_STATE_DIR/export-domains"; then
        rm -f -- "$stage"; certificate_error '导出登记保存失败。'; return 1
    fi
)
function register_certificate_export() { certificate_update_registration "$1" add; }
function unregister_certificate_export() { certificate_update_registration "$1" remove; }

# 输出：notAfter epoch、notBefore epoch；其余元信息在调用者显示。
function certificate_pair_valid() {
    local cert=$1 key=$2 domain=$3 allow_expired=${4:-0} before after now cert_public key_public san
    certificate_safe_file "$cert" && certificate_safe_file "$key" || {
        certificate_error "缺 key 或不安全的证书/key 文件：$cert / $key"; return 1;
    }
    certificate_absolute_path "$cert" >/dev/null && certificate_absolute_path "$key" >/dev/null || return 1
    before=$(openssl x509 -in "$cert" -noout -startdate 2>/dev/null) &&
        after=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null) || {
        certificate_error "坏 PEM 证书：$cert"; return 1;
    }
    before=$(date -d "${before#notBefore=}" +%s) && after=$(date -d "${after#notAfter=}" +%s) || return 1
    now=$(date +%s)
    [ "$allow_expired" = 1 ] || { [ "$before" -le "$now" ] && [ "$now" -lt "$after" ]; } || {
        certificate_error "证书过期或尚未生效：$cert"; return 1;
    }
    san=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null) || return 1
    [[ "$san" = *'Subject Alternative Name'* ]] || { certificate_error "证书缺 SAN：$cert"; return 1; }
    if [[ "$domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$domain" = *:* ]]; then
        if [ "$(LC_ALL=C openssl x509 -in "$cert" -noout -checkip "$domain" 2>/dev/null)" != "IP $domain does match certificate" ]; then
            certificate_error "SAN/IP 不匹配：$cert"; return 1
        fi
    else
        [[ "$san" = *'DNS:'* ]] || { certificate_error "证书缺 DNS SAN：$cert"; return 1; }
        if [ "$(LC_ALL=C openssl x509 -in "$cert" -noout -checkhost "$domain" 2>/dev/null)" != "Hostname $domain does match certificate" ]; then
            certificate_error "SAN/hostname 不匹配：$cert"; return 1
        fi
    fi
    cert_public=$(set -o pipefail; openssl x509 -in "$cert" -noout -pubkey 2>/dev/null |
        openssl pkey -pubin -outform DER 2>/dev/null | sha256sum) || return 1
    key_public=$(set -o pipefail; openssl pkey -in "$key" -passin pass: -pubout -outform DER 2>/dev/null | sha256sum) || {
        certificate_error "坏 key PEM 或不可读取 key：$key"; return 1;
    }
    [ "$cert_public" = "$key_public" ] || { certificate_error "证书与 key 不匹配：$cert"; return 1; }
    printf '%s %s\n' "$after" "$before"
}

# nul_records_read <数组名> <命令…>：读取命令输出的 NUL 分隔记录
# 子进程把退出码作为最后一条记录带回；不用 wait 取进程替换的状态，它会偶发取不到。
# 没有结束记录（子进程中途退出）或退出码非 0 都返回 1，并清空数组。
function nul_records_read() {
    local -n __nul_records=$1
    local __nul_count
    shift
    mapfile -d '' -t __nul_records < <("$@"; printf 'exit=%s\0' "$?")
    __nul_count=${#__nul_records[@]}
    if [ "$__nul_count" -eq 0 ] || [ "${__nul_records[__nul_count-1]}" != 'exit=0' ]; then
        __nul_records=(); return 1
    fi
    __nul_records=("${__nul_records[@]:0:__nul_count-1}")
}

function certificate_candidates() {
    local root=$1 domain=${2:-} cert subject issuer
    [ -e "$root" ] || return 0
    [ -d "$root" ] && [ -r "$root" ] && [ -x "$root" ] || {
        certificate_error "无法读取 storage：$root"; return 1;
    }
    [ -e "$root/certificates" ] || return 0
    [ -d "$root/certificates" ] && [ ! -L "$root/certificates" ] || {
        certificate_error 'storage certificates 不是安全目录。'; return 1;
    }
    # 固定三层，保持 subject 路径和 PEM basename 一致；不经过账户或 CA 目录。
    local -a candidates
    nul_records_read candidates find "$root/certificates" -mindepth 3 -maxdepth 3 -name '*.crt' -print0 || { certificate_error '证书目录遍历失败。'; return 1; }
    for cert in "${candidates[@]}"; do
        subject=${cert%/*}; subject=${subject##*/}
        issuer=${cert%/*}; issuer=${issuer%/*}; issuer=${issuer##*/}
        [[ ! "$issuer" =~ [[:cntrl:]] && ! "$subject" =~ [[:cntrl:]] ]] || continue
        validate_proxy_domain "$subject" >/dev/null || continue
        [ "${cert##*/}" = "$subject.crt" ] || continue
        [ -z "$domain" ] || [ "$subject" = "$domain" ] || continue
        printf '%s\0' "$cert"
    done
}

function certificate_log() {
    local domain=$1 status=$2 detail=${3:-} last=''
    # 后台任务每分钟跑一次：“已是最新”“还在等待”这类状态没变化时不重复写日志
    case "$status" in
        already-current|'待签发/未发现')
            [ -f "$CERT_STATE_DIR/sync.log" ] &&
                last=$(tac -- "$CERT_STATE_DIR/sync.log" 2>/dev/null | grep -m 1 -F -- " [$domain] ")
            last=${last#* } ;;
    esac
    if [ "$last" != "[$domain] $status $detail" ]; then
        printf '%s [%s] %s %s\n' "$(date -u +%FT%TZ)" "$domain" "$status" "$detail" >> "$CERT_STATE_DIR/sync.log"
    fi
    case "$status" in
        synced) printf '%s：证书已复制完成，可以在目的目录中使用。\n' "$domain" ;;
        already-current) printf '%s：副本已经是最新证书，无需重复复制。\n' "$domain" ;;
        '待签发/未发现') printf '%s：还在等待证书签发，后台会继续检查。\n' "$domain" ;;
        error) printf '%s：这次复制未完成，原有文件保留。%s\n' "$domain" "$detail" ;;
        *) printf '%s：%s %s\n' "$domain" "$status" "$detail" ;;
    esac
}

function certificate_sync_domain() {
    local domain=$1 root=$2 dest=$3 cert key times after before selected='' selected_key='' best_after=0 best_before=0 found=0
    local old=$dest/$domain stage rollback meta cert_hash key_hash mode owner group
    local -a candidates
    nul_records_read candidates certificate_candidates "$root" "$domain" || { certificate_log "$domain" 'error' '无法发现证书，旧副本保留。'; return 1; }
    for cert in "${candidates[@]}"; do
        found=1; key=${cert%.crt}.key
        times=$(certificate_pair_valid "$cert" "$key" "$domain") || continue
        read -r after before <<< "$times"
        if [ -z "$selected" ] || [ "$after" -gt "$best_after" ] ||
            { [ "$after" -eq "$best_after" ] && [ "$before" -gt "$best_before" ]; } ||
            { [ "$after" -eq "$best_after" ] && [ "$before" -eq "$best_before" ] && [[ "$cert" < "$selected" ]]; }; then
            selected=$cert; selected_key=$key; best_after=$after; best_before=$before
        fi
    done
    if [ -z "$selected" ]; then
        if [ "$found" -eq 0 ]; then certificate_log "$domain" '待签发/未发现'; return 0; fi
        certificate_log "$domain" 'error' '候选全失效，旧副本保留。'; return 1
    fi
    if [ -e "$old" ] || [ -L "$old" ]; then
        certificate_controlled_path "$old" || return 1
        if [ -n "$(find "$old" -mindepth 1 -maxdepth 1 ! -name fullchain.pem ! -name privkey.pem -print -quit)" ]; then
            certificate_log "$domain" 'error' "域名目录包含未知对象，未覆盖：$old"; return 1
        fi
        if [ -e "$old/fullchain.pem" ] || [ -L "$old/fullchain.pem" ] || [ -e "$old/privkey.pem" ] || [ -L "$old/privkey.pem" ]; then
            if ! certificate_pair_valid "$old/fullchain.pem" "$old/privkey.pem" "$domain" 1 >/dev/null ||
                [ "$(stat -c %u -- "$old/fullchain.pem")" != 0 ] || [ "$(stat -c %u -- "$old/privkey.pem")" != 0 ]; then
                certificate_log "$domain" 'error' "旧目标不安全/损坏，保留原对象：$old"; return 1
            fi
            if cmp -s -- "$selected" "$old/fullchain.pem" && cmp -s -- "$selected_key" "$old/privkey.pem"; then
                certificate_log "$domain" 'already-current' "$selected"; return 0
            fi
        elif [ -n "$(find "$old" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
            certificate_log "$domain" 'error' "域名目录包含未知对象，未覆盖：$old"; return 1
        fi
    fi
    certificate_controlled_path "$dest" || return 1
    if [ ! -d "$dest" ]; then mkdir -p -m 700 -- "$dest" || return 1; fi
    stage=$(mktemp -d "$dest/.pair.XXXXXX") || return 1
    cert_hash=$(sha256sum -- "$selected") && key_hash=$(sha256sum -- "$selected_key") || { rm -rf -- "$stage"; return 1; }
    if ! cp -- "$selected" "$stage/fullchain.pem" || ! cp -- "$selected_key" "$stage/privkey.pem" ||
        ! chmod 600 -- "$stage/fullchain.pem" "$stage/privkey.pem" ||
        ! certificate_pair_valid "$stage/fullchain.pem" "$stage/privkey.pem" "$domain" >/dev/null ||
        [ "$cert_hash" != "$(sha256sum -- "$selected")" ] || [ "$key_hash" != "$(sha256sum -- "$selected_key")" ]; then
        rm -rf -- "$stage"; certificate_log "$domain" 'error' '暂存失败/源轮换，旧副本保留，下一轮重试。'; return 1
    fi
    if [ -d "$old" ]; then
        if [ -f "$old/fullchain.pem" ]; then
            mode=$(stat -c %a -- "$old/privkey.pem") || { rm -rf -- "$stage"; return 1; }
            mode=$(printf '%03o' "$((8#$mode & 0600))")
            if ! chmod --reference="$old/fullchain.pem" -- "$stage/fullchain.pem" ||
                ! chmod "$mode" -- "$stage/privkey.pem" ||
                ! chown --reference="$old/fullchain.pem" -- "$stage/fullchain.pem" ||
                ! chown --reference="$old/privkey.pem" -- "$stage/privkey.pem"; then
                rm -rf -- "$stage"; return 1
            fi
        fi
        # 目录替换可有极短路径缺口；保留现有目录属性，不扩大权限。
        mode=$(stat -c %a -- "$old") && owner=$(stat -c %u -- "$old") && group=$(stat -c %g -- "$old") || { rm -rf -- "$stage"; return 1; }
        chmod "$mode" -- "$stage" && chown "$owner:$group" -- "$stage" || { rm -rf -- "$stage"; return 1; }
        rollback=$(mktemp -d "$dest/.previous.XXXXXX") || { rm -rf -- "$stage"; return 1; }
        rmdir -- "$rollback" || return 1
        if ! mv -T -- "$old" "$rollback"; then rm -rf -- "$stage"; return 1; fi
        if ! mv -T -- "$stage" "$old"; then
            if mv -T -- "$rollback" "$old"; then rm -rf -- "$stage"; certificate_log "$domain" 'error' '提交失败，旧pair已恢复。'
            else certificate_log "$domain" 'error' "恢复失败；旧pair：$rollback，候选：$stage"; fi
            return 1
        fi
        rm -rf -- "$rollback"
    elif ! mv -T -- "$stage" "$old"; then
        rm -rf -- "$stage"; certificate_log "$domain" 'error' 'pair提交失败。'; return 1
    fi
    certificate_log "$domain" 'synced' "issuer/path=$selected notAfter=$(date -u -d "@$best_after" +%FT%TZ)"
}

function sync_certificates() (
    umask 077
    local requested=${1:-} domains root dest domain lock_fd failed=0 selected=0
    if [ -n "$requested" ]; then
        validate_proxy_domain "$requested" >/dev/null || { certificate_error '无效同步域名。'; return 1; }
        requested=${requested,,}; requested=${requested%.}
    fi
    # 无登记直接退出，不创建目录/锁，不启动 Caddy，不等待签发。
    domains=$(certificate_read_domains) || return 1
    [ -n "$domains" ] || return 0
    if [ -n "$requested" ] && ! grep -Fxq -- "$requested" <<< "$domains"; then return 0; fi
    certificate_dependencies && certificate_state_prepare || return 1
    exec {lock_fd}> "$CERT_STATE_DIR/sync.lock" || return 1
    flock -x -w 20 "$lock_fd" || { certificate_error '证书同步锁暂忙。'; return 1; }
    domains=$(certificate_read_domains) || return 1
    root=$(certificate_storage_root) || return 1
    dest=$(certificate_read_directory) && dest=$(certificate_validate_destination "$dest") || return 1
    [ ! -e "$root" ] || { [ -d "$root" ] && [ -r "$root" ] && [ -x "$root" ]; } || { certificate_error "storage 无法读取：$root"; return 1; }
    while IFS= read -r domain; do
        [ -n "$domain" ] || continue
        [ -z "$requested" ] || [ "$requested" = "$domain" ] || continue
        if ! certificate_sync_domain "$domain" "$root" "$dest"; then failed=1; fi
    done <<< "$domains"
    return "$failed"
)

function certificate_technical_details() {
    local root cert subject key issuer count=0 result domains domain dest
    certificate_dependencies || return 1
    root=$(certificate_storage_root) || return 1
    printf 'Caddy storage：%s\n' "$root"
    local -a candidates
    nul_records_read candidates certificate_candidates "$root" || return 1
    for cert in "${candidates[@]}"; do
        count=$((count+1)); subject=${cert%/*}; subject=${subject##*/}; key=${cert%.crt}.key
        issuer=${cert%/*}; issuer=${issuer%/*}; issuer=${issuer##*/}
        printf '\n域名：%s\nissuer目录：%s\n证书：%s\nkey：%s\n' "$subject" "$issuer" "$cert" "$key"
        if certificate_pair_valid "$cert" "$key" "$subject" >/dev/null; then printf '状态：有效且key匹配（不代表公网信任）\n'
        else printf '状态：无效/缺失或不匹配key\n'; fi
        openssl x509 -in "$cert" -noout -issuer -startdate -enddate 2>/dev/null || :
    done
    [ "$count" -ne 0 ] || printf '待签发/未发现已签发证书。\n'
    if [ -f "$CERT_STATE_DIR/export-directory" ]; then
        dest=$(certificate_read_directory) || return 1
        printf '\n导出目的目录：%s\n' "$dest"
    else printf '\n导出目的目录：未设置\n'; fi
    domains=$(certificate_read_domains) || return 1
    if [ -z "$domains" ]; then printf '按域名复制：无登记\n'
    else
        while IFS= read -r domain; do
            printf '已登记：%s（下次同步检查签发/续期）\n' "$domain"
        done <<< "$domains"
    fi
}

function list_certificates() {
    local root domains known automated domain cert subject dest='' registered registered_domains
    local -a candidates
    certificate_dependencies || return 1
    root=$(certificate_storage_root) || return 1
    registered_domains=$(certificate_read_domains) || return 1
    known=$(certificate_available_domains nolog) || return 1
    nul_records_read candidates certificate_candidates "$root" || return 1
    domains=$known
    for cert in "${candidates[@]}"; do
        subject=${cert%/*}; subject=${subject##*/}
        domains+=$'\n'$subject
    done
    domains=$(printf '%s\n' "$domains" | sed '/^$/d' | LC_ALL=C sort -u)
    if [ -e "$CERT_STATE_DIR/export-directory" ] || [ -L "$CERT_STATE_DIR/export-directory" ]; then
        dest=$(certificate_read_directory) || return 1
        printf '证书复制父目录：%s（域名子目录由脚本自动追加）。\n' "$dest"
    else printf '自动复制尚未设置父目录；这不影响 Caddy 自己申请和使用证书。\n'; fi
    CERT_FAILURE_STATE=''
    [ -n "$domains" ] || { printf '\n还没有可显示的证书或域名（待签发/未发现）；可以选择“申请证书”。\n'; return 0; }
    while IFS= read -r domain; do
        registered=no
        if printf '%s\n' "$registered_domains" | grep -Fxq -- "$domain"; then registered=yes; fi
        certificate_ui_domain_status "$root" "$domain" "$registered" "$dest" || return 1
    done <<< "$domains"
    printf '\n需要内部目录、原始日期或错误原因时，请选择“查看技术详情”或“查看域名日志”。\n'
}

function install_certificate_sync_timer() (
    umask 077
    local domains automated script service timer lock_fd worker_argument=--sync-certificates
    domains=$(certificate_read_domains) || return 1
    automated=$(certificate_automation_domains) || return 1
    [ -z "$automated" ] || worker_argument=--certificate-maintenance
    [ -n "$domains$automated" ] || return 0
    [ "$EUID" -eq 0 ] || { certificate_error '安装自动同步需要 root。'; return 1; }
    command -v systemctl >/dev/null 2>&1 || { certificate_error 'systemd 不可用，自动同步未启用。'; return 1; }
    certificate_state_prepare || return 1
    exec {lock_fd}> "$CERT_STATE_DIR/sync.lock" || return 1
    flock -x -w 20 "$lock_fd" || return 1
    domains=$(certificate_read_domains) || return 1
    automated=$(certificate_automation_domains) || return 1
    [ -n "$domains$automated" ] || return 0
    certificate_controlled_path "$CERT_WORKER_INSTALL_DIR" && certificate_controlled_path "$CERT_SYSTEMD_UNIT_DIR" || return 1
    mkdir -p -m 700 -- "$CERT_WORKER_INSTALL_DIR" "$CERT_SYSTEMD_UNIT_DIR" || return 1
    script=$CERT_WORKER_INSTALL_DIR/easyCaddy.sh
    service=$CERT_SYSTEMD_UNIT_DIR/easy-caddy-cert-sync.service
    timer=$CERT_SYSTEMD_UNIT_DIR/easy-caddy-cert-sync.timer
    local file
    for file in "$script" "$service" "$timer"; do
        if [ -e "$file" ] || [ -L "$file" ]; then
            certificate_safe_file "$file" && [ "$(stat -c %u -- "$file")" = 0 ] || { certificate_error "worker对象不安全：$file"; return 1; }
        fi
    done
    # 快照保留单文件部署；不向 ExecStart 注入目的路径或域名。
    install -m 700 -- "${BASH_SOURCE[0]}" "$script" || return 1
    local escaped=$script
    escaped=${escaped//\\/\\\\}; escaped=${escaped//\"/\\\"}; escaped=${escaped//%/%%}
    {
        printf '[Unit]\nDescription=Synchronise opted-in Caddy leaf certificates\nAfter=caddy.service\n\n[Service]\nType=oneshot\nUser=root\nUMask=0077\n'
        printf 'ExecStart=/bin/bash "%s" %s\n' "$escaped" "$worker_argument"
    } > "$service" || return 1
    printf '[Unit]\nDescription=Check Caddy certificate exports each minute\n\n[Timer]\nOnBootSec=1min\nOnUnitActiveSec=1min\nAccuracySec=1s\nUnit=easy-caddy-cert-sync.service\n\n[Install]\nWantedBy=timers.target\n' > "$timer" || return 1
    chmod 600 -- "$service" "$timer" || return 1
    local service_message
    if ! service_message=$(systemctl daemon-reload 2>&1) || ! service_message=$(systemctl enable --now easy-caddy-cert-sync.timer 2>&1); then
        certificate_error '后台证书检查没有启用。设置仍保留，可重试开启；也可以用“立即复制一次”手动复制。'
        printf '%s\n' "$service_message" >&2
        return 1
    fi
    printf '后台证书检查已开启：每分钟检查一次，签发或续签完成后会更新已登记的副本。\n'
    printf '关闭此页面不会中断 Caddy 申请；也可以留在当前页面等待结果。\n'
)

# certificate_copy_registered <域名>：0 已登记复制，1 未登记，2 登记读不到
certificate_copy_registered() {
    local domains
    domains=$(certificate_read_domains) || return 2
    printf '%s\n' "$domains" | grep -Fxq -- "$1"
}

# certificate_ask_directory <域名>：询问复制父目录，结果放 CERT_CHOSEN_DIRECTORY（只收集，不保存）
certificate_ask_directory() {
    local domain=$1 path
    CERT_CHOSEN_DIRECTORY=''
    ui_sub "填一个父目录，脚本会在下面自动建 $domain 子目录。"
    ui_sub "例如填 /root/cert，证书和私钥分别存为 /root/cert/$domain/fullchain.pem 和 privkey.pem。"
    ui_read path '请输入证书父目录（绝对路径或 ~/）：' || { printf '输入结束，已取消。\n'; return 1; }
    certificate_check_directory "$path" "$domain"
}

certificate_check_directory() {
    local path=$1 domain=$2 answer
    path=$(certificate_normalize_destination_input "$path") || return 1
    path=$(certificate_validate_destination "$path") || return 1
    certificate_destination_preview "$path" "$domain" || return 1
    if [ "${path##*/}" = "$domain" ]; then
        ui_read answer '父目录末尾已经是域名，继续会多出一层。仍然使用？[y/N]：' || return 1
        case "${answer,,}" in y|yes) ;; *) printf '已取消，请重新选择父目录。\n'; return 1 ;; esac
    fi
    CERT_CHOSEN_DIRECTORY=$path
}

# certificate_copy_enable <域名> <yes|no>：开启复制（证书菜单 7 与 ecaddy cert copy 共用）
# 第二个参数为 yes 时，没设过父目录就询问；no 时直接报错。
certificate_copy_enable() {
    local domain=$1 ask=$2 rc=0 registered dest
    certificate_copy_registered "$domain"; registered=$?
    [ "$registered" -le 1 ] || return 1
    if [ ! -e "$CERT_STATE_DIR/export-directory" ]; then
        if [ "$ask" != yes ]; then
            certificate_error '还没有设置复制目录，请先运行：ecaddy cert dir <父目录>'; return 1
        fi
        certificate_ask_directory "$domain" && set_certificate_export_directory "$CERT_CHOSEN_DIRECTORY" || return 1
    fi
    if [ "$registered" = 0 ]; then ui_sub "$domain 已经开启自动复制，不用重复设置。"
    else register_certificate_export "$domain" || return 1; fi
    sync_certificates "$domain" || rc=1
    install_certificate_sync_timer || rc=1
    if [ "$rc" != 0 ]; then
        certificate_error '证书导出待完成/自动任务安装失败；登记保留供重试。'; return 1
    fi
    if [ "$registered" = 0 ]; then
        dest=$(certificate_read_directory) || return 1
        ui_sub "目标目录：$dest/$domain"
    else
        printf '已开启 %s 的自动复制，签发或续签后会更新证书和私钥副本。\n' "$domain"
    fi
}

certificate_copy_cancel() {
    unregister_certificate_export "$1" &&
        printf '已停止为 %s 自动复制证书。已复制的文件会保留。\n' "$1"
}

# 单独申请证书时询问是否复制；只收集输入，申请成功后才提交。
function certificate_collect_choice() {
    CERT_CHOICE=no; CERT_CHOSEN_DIRECTORY=''; CERT_DIRECTORY_IS_NEW=0
    local answer path domain=${1:-${CERT_SELECTED_DOMAIN:-example.com}}
    while true; do
        ui_read answer '要复制证书和私钥给其他程序吗？[y/N]：' || { printf '输入结束，已取消。\n'; return 1; }
        case "${answer,,}" in y|yes) CERT_CHOICE=yes; break ;; n|no|'') return 0 ;; *) printf '请输入 y/yes 或 n/no。\n' ;; esac
    done
    if [ -e "$CERT_STATE_DIR/export-directory" ]; then
        path=$(certificate_read_directory) || return 1
        certificate_check_directory "$path" "$domain"
    else
        CERT_DIRECTORY_IS_NEW=1
        certificate_ask_directory "$domain"
    fi
}

# certificate_after_proxy <域名> <keep|copy> [新的复制父目录]：配置生效之后的证书步骤
#   keep：不改动复制登记，已登记的照常同步一次；copy：登记并开启后台同步
# 行为只由参数决定，不读取会残留的全局变量；这里从不取消登记。
function certificate_after_proxy() {
    local domain=$1 action=$2 directory=${3:-} failed=0 registered
    if [ "$action" = copy ]; then
        if [ -n "$directory" ]; then
            set_certificate_export_directory "$directory" || {
                certificate_error '反代配置已应用，证书同步未启用（目录设置失败）。'; return 1;
            }
        fi
        register_certificate_export "$domain" || { certificate_error '反代配置已应用，证书登记失败。'; return 1; }
        sync_certificates "$domain" || failed=1
        install_certificate_sync_timer || failed=1
    else
        certificate_copy_registered "$domain"; registered=$?
        case "$registered" in 0) sync_certificates "$domain" || failed=1 ;; 1) ;; *) failed=1 ;; esac
    fi
    if [ "$failed" -ne 0 ]; then
        certificate_error '反代配置已应用，证书导出待完成/自动任务安装失败；登记保留供重试。'; return 1
    fi
    certificate_watch_domain "$domain"
}

# certificate_domain_lines <域名>：只留下含完整域名的行（前后不能是字母、数字、. 或 -）
certificate_domain_lines() {
    LC_ALL=C awk -v domain="${1,,}" '{
        text=tolower($0); from=1
        while ((at=index(substr(text,from),domain)) > 0) {
            start=from+at-1; finish=start+length(domain)
            before=start>1 ? substr(text,start-1,1) : ""; after=substr(text,finish,1)
            if (before !~ /[a-z0-9.-]/ && after !~ /[a-z0-9.-]/) {print; next}
            from=start+1
        }
    }'
}

function certificate_show_logs() {
    local domain=$1 output file_output='' journal_output=''
    validate_proxy_domain "$domain" >/dev/null || return 1
    domain=${domain,,}; domain=${domain%.}
    if [ -e "$CERT_STATE_DIR/sync.log" ] || [ -L "$CERT_STATE_DIR/sync.log" ]; then
        certificate_safe_file "$CERT_STATE_DIR/sync.log" || { certificate_error '同步日志不是安全普通文件。'; return 1; }
        file_output=$(tail -n 200 -- "$CERT_STATE_DIR/sync.log" | awk -v tag="[$domain]" '$2 == tag')
    fi
    output=$(journalctl -u caddy -u easy-caddy-cert-sync --no-pager -n 200 2>&1) || {
        certificate_error "journal 读取失败：$output"; return 1;
    }
    journal_output=$(printf '%s\n' "$output" | certificate_domain_lines "$domain")
    printf '域名日志：%s\n' "$domain"
    [ -z "$file_output" ] || printf '%s\n' "$file_output"
    [ -z "$journal_output" ] || printf '%s\n' "$journal_output"
    [ -n "$file_output$journal_output" ] || printf '该域名暂无日志。\n'
}


#--------------------------------------------
# 手动编辑：唯一备份、候选文件、独立 validate、锁下提交/reload/恢复
# 自动注册表保持字节不变；不会重建手工站点。
#--------------------------------------------
function caddy_config_lock() {
    local lock=$CADDYFILE.easy-caddy.lock
    certificate_controlled_path "$(dirname -- "$CADDYFILE")" || return 1
    # noclobber 不会截断另一事务刚创建且持锁的 inode。
    if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
        (umask 077; set -o noclobber; : > "$lock") 2>/dev/null || :
    fi
    certificate_safe_file "$lock" && [ "$(stat -c %u -- "$lock")" = 0 ] || {
        certificate_error "配置锁不安全/无法创建（请以 root 执行）：$lock"; return 1;
    }
    exec {CADDY_LOCK_FD}< "$lock" || { certificate_error '无法打开配置事务锁（请以 root 执行）。'; return 1; }
    flock -x -w 20 "$CADDY_LOCK_FD" || { certificate_error '配置事务锁暂忙。'; return 1; }
}

function caddy_manual_snapshot() {
    local work=$1 backup
    certificate_safe_file "$CADDYFILE" && certificate_absolute_path "$CADDYFILE" >/dev/null || {
        certificate_error "live Caddyfile 不是安全普通文件：$CADDYFILE"; return 1;
    }
    caddy_config_lock || return 1
    # inode、owner、mode、size 和时间戳也参与冲突检查，不只比较内容。
    stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$CADDYFILE" > "$work/original.identity" || return 1
    sudo cp -p -- "$CADDYFILE" "$work/original.caddy" && cp -p -- "$work/original.caddy" "$work/candidate.caddy" || return 1
    backup=$(sudo mktemp "${CADDYFILE}.manual-backup.$(date -u +%Y%m%dT%H%M%S).XXXXXX") || return 1
    if ! sudo cp -p -- "$CADDYFILE" "$backup"; then
        certificate_error "备份创建失败：$backup"; return 1
    fi
    printf '%s\n' "$backup" > "$work/backup-path"
    flock -u "$CADDY_LOCK_FD"
    exec {CADDY_LOCK_FD}<&-
}

function caddy_manual_current_matches() {
    local work=$1 current
    certificate_safe_file "$CADDYFILE" || return 1
    current=$(stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$CADDYFILE") || return 1
    [ "$current" = "$(cat "$work/original.identity")" ] &&
        sudo cmp -s -- "$work/original.caddy" "$CADDYFILE"
}

# caddy_fixed_certificates <Caddyfile>：每行一个“tls <证书> <私钥>”，去掉引号和缩进；注释不算
caddy_fixed_certificates() {
    LC_ALL=C awk '
        {
            sub(/\r$/, ""); rest=$0; count=0; split("", word)
            while (count < 4) {
                sub(/^[ \t]+/, "", rest)
                if (rest == "" || rest ~ /^#/) break
                quote=substr(rest, 1, 1)
                if (quote == "\"" || quote == "`") {
                    rest=substr(rest, 2); value=""
                    while (rest != "" && substr(rest, 1, 1) != quote) {
                        if (quote == "\"" && substr(rest, 1, 2) == "\\\"") rest=substr(rest, 2)
                        value=value substr(rest, 1, 1); rest=substr(rest, 2)
                    }
                    rest=substr(rest, 2)
                } else { match(rest, /^[^ \t]+/); value=substr(rest, 1, RLENGTH); rest=substr(rest, RLENGTH + 1) }
                word[++count]=value
            }
            if (word[1] == "tls" && word[3] != "" && word[3] != "{" && (count == 3 || word[4] == "{")) print word[2] "\t" word[3]
        }' "$1" 2>/dev/null
}

# caddy_reload_fixed_change <改动前> <改动后> [提示]
#   站点在自动管理和同一张证书的固定文件之间切换时，加载一次后 TLS 可能中断，再加载一次才恢复
#   （Caddy 2.11.9 实测：自动→固定每次都断，固定→自动约三成）。
#   所以在加载成功之后、放锁之前调用：固定证书有任何不同才多加载一次。失败只提示，不影响已经保存的设置。
caddy_reload_fixed_change() {
    local before after
    before=$(caddy_fixed_certificates "$1" | LC_ALL=C sort -u)
    after=$(caddy_fixed_certificates "$2" | LC_ALL=C sort -u)
    [ "$before" != "$after" ] || return 0
    sudo systemctl reload caddy >/dev/null 2>&1 ||
        ui_warn "${3:-设置已保存，但网站可能暂时打不开，请运行：ecaddy restart}"
    return 0
}

function caddy_manual_commit() {
    local work=$1 backup identity submitted
    local candidate=$work/candidate.caddy
    backup=$(cat "$work/backup-path") || return 1
    printf '备份：%s\n候选：%s\n' "$backup" "$candidate"
    certificate_safe_file "$candidate" || { certificate_error "候选不是安全普通文件；恢复材料：$work"; return 1; }
    if cmp -s -- "$work/original.caddy" "$candidate"; then
        printf '未修改，无需加载。\n'; rm -rf -- "$work"; return 0
    fi
    if ! caddy_validate_live_context "$candidate" > "$work/validate.log" 2>&1; then
        tail -n 30 -- "$work/validate.log" >&2
        certificate_error "候选 validate 校验失败；live 未改，草稿及日志保留：$work"; return 1
    fi
    caddy_config_lock || return 1
    if ! caddy_manual_current_matches "$work"; then
        certificate_error "Caddyfile 已有外部变动/身份变化，拒绝覆盖；草稿和备份：$work / $backup"; return 1
    fi
    # 提交副本保持 live 的 owner/mode，采用同目录 rename 防止半写入。
    submitted=$(sudo mktemp "${CADDYFILE}.candidate.XXXXXX") || return 1
    if ! sudo cp -p -- "$work/original.caddy" "$submitted" || ! sudo cp -- "$candidate" "$submitted" ||
        ! sudo mv -fT -- "$submitted" "$CADDYFILE"; then
        sudo rm -f -- "$submitted"
        certificate_error "Caddyfile 提交失败，草稿及备份保留：$work / $backup"; return 1
    fi
    identity=$(stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$CADDYFILE") || return 1
    if sudo systemctl reload caddy > "$work/reload.log" 2>&1; then
        caddy_reload_fixed_change "$work/original.caddy" "$candidate"
        printf 'Caddy 配置已校验并加载；自动反代注册表保持原样，手工站点不会登记。\n备份：%s\n' "$backup"
        rm -rf -- "$work"; return 0
    fi
    tail -n 30 -- "$work/reload.log" >&2
    if ! certificate_safe_file "$CADDYFILE" ||
        [ "$identity" != "$(stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$CADDYFILE")" ] ||
        ! sudo cmp -s -- "$candidate" "$CADDYFILE"; then
        certificate_error "reload 失败且 live 已有外部变动，未覆盖；live：$CADDYFILE，备份：$backup，草稿：$candidate"; return 1
    fi
    submitted=$(sudo mktemp "${CADDYFILE}.restore.XXXXXX") || return 1
    if ! sudo cp -p -- "$work/original.caddy" "$submitted" || ! sudo mv -fT -- "$submitted" "$CADDYFILE"; then
        certificate_error "reload 失败，恢复原件失败；live：$CADDYFILE，备份：$backup，草稿：$candidate"; return 1
    fi
    if sudo systemctl reload caddy >> "$work/reload.log" 2>&1; then
        certificate_error "reload 失败，原配置已恢复并重新加载；坏草稿及日志：$work，备份：$backup"
    else
        certificate_error "原文件已恢复，但恢复 reload 失败，服务状态需处理；live：$CADDYFILE，备份：$backup，草稿/日志：$work"
    fi
    return 1
}

function apply_manual_caddyfile() (
    umask 077
    local input=${1:-} work
    command -v flock >/dev/null 2>&1 || { certificate_error '缺少依赖 flock（util-linux）。'; return 1; }
    [ -n "$input" ] && certificate_safe_file "$input" && certificate_absolute_path "$(realpath -ms -- "$input")" >/dev/null || {
        certificate_error '候选不是安全普通文件。'; return 1;
    }
    work=$(mktemp -d "$(dirname -- "$CADDYFILE")/.easy-caddy-edit.XXXXXX") || {
        certificate_error '无法在 Caddyfile 目录建立0700候选目录，请以 root 执行。'; return 1;
    }
    caddy_manual_snapshot "$work" || { certificate_error "备份失败，材料：$work"; return 1; }
    cp -- "$input" "$work/candidate.caddy" || { certificate_error "候选复制失败：$work"; return 1; }
    caddy_manual_commit "$work"
)

function manual_edit_caddyfile() (
    umask 077
    local editor=${VISUAL:-${EDITOR:-}} work executable
    local -a argv
    command -v flock >/dev/null 2>&1 || { certificate_error '缺少依赖 flock（util-linux）。'; return 1; }
    if [ -n "$editor" ]; then
        # 安全简单 argv：常规 vim -f；引号/转义/shell metacharacter 不作 shell 语法解析。
        if [[ "$editor" =~ [[:cntrl:]] || "$editor" = *[\"\'\\\;\|\&\<\>\`\$\(\)]* ]]; then
            certificate_error 'EDITOR/VISUAL 不能安全拆为argv；请使用可执行文件名及普通参数，例如 vim -f。'; return 1
        fi
        read -r -a argv <<< "$editor"
    elif command -v nano >/dev/null 2>&1; then argv=(nano)
    elif command -v vi >/dev/null 2>&1; then argv=(vi)
    else certificate_error '没有可用编辑器，请设置 EDITOR 或安装 nano/vi。'; return 1
    fi
    [ "${#argv[@]}" -gt 0 ] && command -v "${argv[0]}" >/dev/null 2>&1 || { certificate_error '编辑器不存在。'; return 1; }
    work=$(mktemp -d "$(dirname -- "$CADDYFILE")/.easy-caddy-edit.XXXXXX") || return 1
    caddy_manual_snapshot "$work" || { certificate_error "备份失败，材料：$work"; return 1; }
    printf '编辑候选：%s\n备份：%s\n' "$work/candidate.caddy" "$(cat "$work/backup-path")"
    if ! "${argv[@]}" "$work/candidate.caddy"; then
        if certificate_safe_file "$work/candidate.caddy" && cmp -s -- "$work/original.caddy" "$work/candidate.caddy"; then
            printf '编辑已取消/失败，未修改 live。\n' >&2; rm -rf -- "$work"
        else certificate_error "编辑器失败；live 未修改，草稿保留：$work"; fi
        return 1
    fi
    caddy_manual_commit "$work"
)

# Certificate automation uses Caddy's own issuer; export registration is independent.
certificate_automation_domains() {
    local directory=$CERT_STATE_DIR/automation file domain
    [ -e "$directory" ] || { [ ! -L "$directory" ]; return $?; }
    certificate_controlled_path "$directory" || return 1
    for file in "$directory"/*; do
        [ -e "$file" ] || [ -L "$file" ] || continue
        domain=${file##*/}
        [[ "$domain" = .* ]] && continue
        validate_proxy_domain "$domain" >/dev/null 2>&1 && certificate_safe_file "$file" || {
            certificate_error '证书续签设置中有无法识别或不安全的记录，请先检查。'; return 1;
        }
        printf '%s\n' "$domain"
    done
}

certificate_automation_read() {
    local domain=$1 mode days phase extra file
    validate_proxy_domain "$domain" >/dev/null || return 1
    file=$CERT_STATE_DIR/automation/${domain,,}
    [ -e "$file" ] || { [ ! -L "$file" ] && return 2; return 1; }
    certificate_controlled_path "$CERT_STATE_DIR/automation" && certificate_safe_file "$file" || return 1
    [ "$(stat -c %u -- "$file")" = 0 ] && [ "$(awk 'END {print NR}' "$file")" = 1 ] || return 1
    read -r mode days phase extra < "$file" || return 1
    case "$mode:$phase" in on:waiting|on:active|off:waiting|off:fixed) ;; *) return 1 ;; esac
    [[ "$days" =~ ^[0-9]{1,3}$ ]] && [ -z "$extra" ] || return 1
    if [ "$mode" = on ]; then [ "$days" -ge 1 ] && [ "$days" -le 365 ] || return 1
    else [ "$days" = 0 ] || return 1; fi
    printf '%s %s %s\n' "$mode" "$days" "$phase"
}

certificate_select_pair() {
    local root=$1 domain=$2 cert times expires starts best='' best_end=0 best_start=0
    local -a choices
    nul_records_read choices certificate_candidates "$root" "$domain" || return 1
    local fixed rule fixed_file
    if rule=$(certificate_automation_read "$domain") && [[ "$rule" = 'off 0 fixed' ]]; then
        fixed=$(dirname -- "$CADDYFILE")/easy-caddy-fixed/$domain
        choices=()
        for fixed_file in "$fixed"/.pair.*/"$domain.crt"; do
            [ -f "$fixed_file" ] && choices+=("$fixed_file")
        done
    fi
    for cert in "${choices[@]}"; do
        times=$(certificate_pair_valid "$cert" "${cert%.crt}.key" "$domain" 2>/dev/null) || continue
        read -r expires starts <<< "$times"
        if [ -z "$best" ] || [ "$expires" -gt "$best_end" ] ||
            { [ "$expires" -eq "$best_end" ] && [ "$starts" -gt "$best_start" ]; } ||
            { [ "$expires" -eq "$best_end" ] && [ "$starts" -eq "$best_start" ] && [[ "$cert" < "$best" ]]; }; then
            best=$cert; best_end=$expires; best_start=$starts
        fi
    done
    [ -n "$best" ] || return 2
    printf '%s\n' "$best"
}

certificate_renewal_ratio() {
    local cert=$1 days=$2 first last lifetime
    [[ "$days" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$days" -le 365 ] || {
        certificate_error '请填写 1 到 365 之间的整数天数。'; return 1;
    }
    [ -n "$cert" ] || { printf '0.33333333\n'; return 0; }
    first=$(openssl x509 -in "$cert" -noout -startdate 2>/dev/null) &&
        last=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null) || return 1
    first=$(date -d "${first#notBefore=}" +%s) && last=$(date -d "${last#notAfter=}" +%s) || return 1
    lifetime=$((last-first))
    [ "$lifetime" -gt "$((days*86400))" ] || {
        certificate_error "提前 $days 天已达到或超过这张证书的总有效期，请选择更小的天数。"; return 1;
    }
    LC_ALL=C awk -v days="$days" -v seconds="$lifetime" 'BEGIN {printf "%.8f\n", days*86400/seconds}'
}

certificate_automation_describe() {
    local domain=$1 rule mode days phase rc
    rule=$(certificate_automation_read "$domain"); rc=$?
    if [ "$rc" = 2 ]; then printf '自动续签：沿用 Caddy 原有设置（尚未在此单独设置）。\n'; return 0; fi
    [ "$rc" = 0 ] || { certificate_error '暂时无法可靠读取此域名的续签设置。'; return 1; }
    read -r mode days phase <<< "$rule"
    if [ "$mode" = on ]; then
        printf '自动续签：已开启，目标在到期前 %s 天进入续签窗口。\n' "$days"
        [ "$phase" != waiting ] || printf '  首次签发后会按实际有效期换算；目前先使用 Caddy 默认窗口。\n'
        printf '  CA 可能要求更早续签；服务和域名验证必须保持可用。\n'
    elif [ "$phase" = fixed ]; then
        printf '自动续签：已关闭，当前加载固定证书；到期前需要手动重新开启续签。\n'
    else
        printf '自动续签：已选择关闭。等首次签发后，后台切换到固定证书才会生效。\n'
    fi
}

# Only the marked TLS segment is ours; the rest of the user's site is retained.
certificate_fixed_copy() (
    umask 077
    local cert=$1 domain=$2 top base stage key=${1%.crt}.key
    top=$(dirname -- "$CADDYFILE")/easy-caddy-fixed
    base=$top/$domain
    certificate_controlled_path "$base" || return 1
    # Caddy 通常以 caddy 用户运行，两级目录都要能进入；mkdir -p -m 只管最后一级，旧版因此把上一级建成了 700
    mkdir -p -- "$base" && chmod 755 -- "$top" "$base" || return 1
    stage=$(mktemp -d "$base/.pair.XXXXXX") || return 1
    if ! cp -- "$cert" "$stage/$domain.crt" || ! cp -- "$key" "$stage/$domain.key" ||
        ! chmod 600 -- "$stage/$domain.crt" "$stage/$domain.key" ||
        ! chown --reference="$key" -- "$stage" "$stage/$domain.crt" "$stage/$domain.key" ||
        ! certificate_pair_valid "$stage/$domain.crt" "$stage/$domain.key" "$domain" >/dev/null; then
        rm -rf -- "$stage"; certificate_error '固定证书副本未能安全保存，续签设置未改动。'; return 1
    fi
    printf '%s/%s.crt\n' "$stage" "$domain"
)

certificate_policy_candidate() {
    local input=$1 output=$2 domain=$3 policy=$4 allow_new=${5:-no} span start finish total first status
    caddy_site_span "$input" "$domain" check; status=$?
    if [ "$status" = 10 ]; then
        span=$(caddy_site_span "$input" "$domain" delete) || return 1
        read -r start finish <<< "$span"
        (set -o pipefail; head -c "$finish" -- "$input" | tail -c "$((finish-start))") > "$output.site" || return 1
        IFS= read -r first < "$output.site" || return 1
        if ! [[ "$first" =~ ^[[:space:]]*(https://)?${domain//./\.}[[:space:]]*\{[[:space:]]*$ ]]; then
            certificate_error '这个站点的地址写法较复杂或仅启用了 HTTP，请用菜单 9 调整 TLS；原配置保持不变。'; return 1
        fi
        LC_ALL=C awk -v domain="$domain" '
            {text=$0; gsub(/^[ \t\r]+|[ \t\r]+$/, "", text)}
            text == "# easy-caddy-certificate-policy-begin " domain {if (inside || seen++) exit 9; inside=1; next}
            text == "# easy-caddy-certificate-policy-end " domain {if (!inside) exit 9; inside=0; next}
            !inside {print}
            END {if (inside) exit 9}
        ' "$output.site" > "$output.clean" || { certificate_error '脚本管理的 TLS 标记不完整，未覆盖。'; return 1; }
        # basic_auth 里的“用户名 哈希”不是指令，用户名可能正好叫 tls
        if grep -Ev '^[[:space:]]*[A-Za-z0-9._-]+[[:space:]]+\$2[aby]\$' "$output.clean" | grep -Eq '^[[:space:]]*(tls|import)[[:space:]]'; then
            certificate_error '此站点已有手工 TLS 或 import 设置；为保留你的配置，请先用菜单 9 处理，未自动覆盖。'; return 1
        fi
        head -c "$start" -- "$input" > "$output" || return 1
        {
            IFS= read -r first
            printf '%s\n    # easy-caddy-certificate-policy-begin %s\n' "$first" "$domain"
            cat -- "$policy"
            printf '    # easy-caddy-certificate-policy-end %s\n' "$domain"
            cat
        } < "$output.clean" >> "$output" || return 1
        total=$(wc -c < "$input") || return 1
        tail -c "$((total-finish))" -- "$input" >> "$output" || return 1
    else
        [ "$status" = 0 ] || return 1
        [ "$allow_new" = yes ] || { certificate_error '没有找到可单独管理的站点；可先选择“申请证书”。'; return 1; }
        if grep -Eq '(^|[[:space:],])\*\.[^[:space:]]+' "$input"; then
            certificate_error '当前配置含通配域名，新增精确站点可能遮蔽原有内容；请用手动配置申请，原站点保持不变。'; return 1
        fi
        cat -- "$input" > "$output" || return 1
        {
            printf '\n%s {\n    # easy-caddy-certificate-policy-begin %s\n' "$domain" "$domain"
            cat -- "$policy"
            printf '    # easy-caddy-certificate-policy-end %s\n    respond "This host is managed for certificate issuance." 404\n}\n' "$domain"
        } >> "$output" || return 1
    fi
}

# certificate_fixed_discard <本次新建的副本目录>：切换没有成功时删掉，不留多余的私钥；配置里用到了就保留
certificate_fixed_discard() {
    [[ "$1" == "$(dirname -- "$CADDYFILE")"/easy-caddy-fixed/*/.pair.* ]] || return 0
    grep -Fq -- "$1/" "$CADDYFILE" 2>/dev/null
    [ "$?" != 1 ] || rm -rf -- "$1"
}

certificate_automation_set() (
    umask 077
    local domain=${1:-} mode=${2:-} days=${3:-30} origin=${4:-menu} root cert='' rule ratio phase
    local directory lock_fd work file stage backup candidate_copy result old_rule saved_mode saved_days saved_phase keep_work=0 config_changed=0 restore_work fixed_pair=''
    validate_proxy_domain "$domain" >/dev/null || return 1
    domain=${domain,,}; domain=${domain%.}
    case "$mode" in
        on) [[ "$days" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$days" -le 365 ] || {
                certificate_error '请填写 1 到 365 之间的整数天数。'; return 1; } ;;
        off) days=0 ;;
        *) certificate_error '续签选项无效，请选择开启或关闭。'; return 1 ;;
    esac
    if [ "$mode" = on ]; then
        if ! printf 'probe.invalid {\n tls {\n renewal_window_ratio 0.33333333\n }\n respond "test"\n}\n' |
            caddy adapt --adapter caddyfile --config - >/dev/null 2>&1; then
            certificate_error '当前 Caddy 不支持设置续签窗口，请先更新 Caddy 后重试（已验证 2.11.7 支持，2.10.2 不支持）；原配置未改动。'
            return 1
        fi
    fi
    certificate_dependencies && certificate_state_prepare || return 1
    directory=$CERT_STATE_DIR/automation
    certificate_controlled_path "$directory" || return 1
    [ -d "$directory" ] || mkdir -m 700 -- "$directory" || return 1
    file=$directory/$domain
    if [ -e "$file" ] || [ -L "$file" ]; then certificate_automation_read "$domain" >/dev/null || return 1; fi
    for stage in "$CERT_STATE_DIR/automation.lock"; do
        [ ! -e "$stage" ] && [ ! -L "$stage" ] || certificate_safe_file "$stage" || return 1
    done
    exec {lock_fd}> "$CERT_STATE_DIR/automation.lock" || return 1
    flock -x -w 20 "$lock_fd" || { certificate_error '另一项证书设置正在保存，请稍后再试。'; return 1; }
    # An old worker snapshot must not replace a concurrently changed user rule.
    if [ "$origin" = maintenance ]; then
        rule=$(certificate_automation_read "$domain") || return 1
        read -r mode days phase <<< "$rule"
    fi
    # Once disabled, expiry or storage cleanup must never re-enable issuance.
    if [ "$mode" = off ] && old_rule=$(certificate_automation_read "$domain"); then
        read -r saved_mode saved_days saved_phase <<< "$old_rule"
        if [ "$saved_mode:$saved_phase" = off:fixed ]; then
            [ "$origin" = maintenance ] || certificate_automation_describe "$domain"
            return 0
        fi
    fi
    root=$(certificate_storage_root) || return 1
    cert=$(certificate_select_pair "$root" "$domain"); result=$?
    [ "$result" = 0 ] || [ "$result" = 2 ] || return 1
    phase=waiting
    if [ "$mode" = on ]; then
        ratio=$(certificate_renewal_ratio "$cert" "$days") || return 1
        [ -z "$cert" ] || phase=active
    elif [ -n "$cert" ]; then
        # A loaded SAN certificate would affect other sites too; refuse that scope.
        if [ "$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | grep -oE '(DNS:|IP Address:)[^,]+' | wc -l)" != 1 ]; then
            certificate_error '当前证书覆盖多个域名，关闭其续签会影响其他站点，未自动修改。'; return 1
        fi
        phase=fixed
    fi
    work=$(mktemp -d "$(dirname -- "$CADDYFILE")/.easy-caddy-policy.XXXXXX") || return 1
    trap 'case "${stage:-}" in "$directory"/.rule.*) rm -f -- "$stage";; esac; [ -z "${candidate_copy:-}" ] || rm -f -- "$candidate_copy"; if [ "$keep_work" = 0 ]; then rm -rf -- "$work"; fi; certificate_fixed_discard "$fixed_pair"' EXIT
    caddy_config_lock || return 1
    stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$CADDYFILE" > "$work/original.identity" &&
        cp -p -- "$CADDYFILE" "$work/original.caddy" || return 1
    flock -u "$CADDY_LOCK_FD"
    exec {CADDY_LOCK_FD}<&-
    if grep -Eq '^[[:space:]]*auto_https([[:space:]]+|$)' "$work/original.caddy"; then
        certificate_error 'Caddyfile 已有全局 auto_https 自定义设置；请先手动核对，避免覆盖其签发意图。'; return 1
    fi
    if [ "$mode" = off ] && [ -n "$cert" ]; then
        cert=$(certificate_fixed_copy "$cert" "$domain") || return 1
        fixed_pair=${cert%/*}
        printf '    tls %s %s\n' "$(log_rotation_quote "$cert")" "$(log_rotation_quote "${cert%.crt}.key")" > "$work/policy"
    elif [ "$mode" = on ]; then
        printf '    tls {\n        renewal_window_ratio %s\n    }\n' "${ratio:-0.33333333}" > "$work/policy"
    else
        printf '    # Waiting for the first certificate before loading a fixed copy.\n' > "$work/policy"
    fi
    local allow_new=no
    [ "$origin" != request ] || allow_new=yes
    certificate_policy_candidate "$work/original.caddy" "$work/candidate.caddy" "$domain" "$work/policy" "$allow_new" || return 1
    stage=$(mktemp "$directory/.rule.XXXXXX") || return 1
    printf '%s %s %s\n' "$mode" "$days" "$phase" > "$stage" || return 1
    candidate_copy=$(mktemp "$directory/.candidate.XXXXXX") || return 1
    cp -- "$work/candidate.caddy" "$candidate_copy" || return 1
    if cmp -s -- "$work/original.caddy" "$work/candidate.caddy"; then
        rm -rf -- "$work"
    else
        backup=$(mktemp "${CADDYFILE}.manual-backup.$(date -u +%Y%m%dT%H%M%S).XXXXXX") || return 1
        cp -p -- "$work/original.caddy" "$backup" && printf '%s\n' "$backup" > "$work/backup-path" || return 1
        keep_work=1
        if ! caddy_manual_commit "$work"; then rm -f -- "$candidate_copy"; return 1; fi
        keep_work=0; config_changed=1
    fi
    if ! cmp -s -- "$stage" "$file"; then
        if ! mv -fT -- "$stage" "$file"; then
            if [ "$config_changed" = 0 ]; then
                certificate_error '续签记录未能保存；配置原本无需修改，原文件和原设置保持不变。'
            elif cmp -s -- "$candidate_copy" "$CADDYFILE"; then
                certificate_error '续签记录未能保存，正在恢复原配置。'
                restore_work=$(mktemp -d "$(dirname -- "$CADDYFILE")/.easy-caddy-policy-restore.XXXXXX") || return 1
                stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$CADDYFILE" > "$restore_work/original.identity" &&
                    cp -p -- "$CADDYFILE" "$restore_work/original.caddy" &&
                    cp -- "$backup" "$restore_work/candidate.caddy" &&
                    printf '%s\n' "$backup" > "$restore_work/backup-path" || return 1
                flock -u "$CADDY_LOCK_FD"
                exec {CADDY_LOCK_FD}<&-
                caddy_manual_commit "$restore_work" || return 1
            else certificate_error "配置另有变动，未覆盖；原配置备份：$backup"; fi
            rm -f -- "$candidate_copy"; return 1
        fi
    fi
    rm -f -- "$candidate_copy"
    if [ "$origin" != maintenance ]; then
        install_certificate_sync_timer || { certificate_error '续签设置已保存，但后台维护任务未启用，请重试；可暂时留在等待页面。'; return 1; }
        certificate_automation_describe "$domain"
    fi
)

certificate_automation_run() {
    local domains domain rule mode days phase failed=0
    domains=$(certificate_automation_domains) || return 1
    [ -n "$domains" ] || return 0
    while IFS= read -r domain; do
        rule=$(certificate_automation_read "$domain") || { failed=1; continue; }
        read -r mode days phase <<< "$rule"
        certificate_automation_set "$domain" "$mode" "$days" maintenance || failed=1
    done <<< "$domains"
    return "$failed"
}

certificate_request() {
    local domain=${1:-} mode=${2:-on} days=${3:-30}
    certificate_automation_set "$domain" "$mode" "$days" request || return 1
    printf '\n证书申请已交给 Caddy：%s。\n' "$domain"
    printf '签发完成时间由域名验证和 CA 决定；已存在的有效证书会直接使用，不会重复强制申请。\n'
}

certificate_renewal_choice() {
    local answer days
    CERT_RENEWAL_MODE=on; CERT_RENEWAL_DAYS=30
    ui_read answer '证书到期前自动续签吗？[Y/n，回车=开启]：' || return 1
    case "${answer,,}" in
        n|no) CERT_RENEWAL_MODE=off; CERT_RENEWAL_DAYS=0
            ui_sub '有证书就直接改用固定证书。还没有的，等首次签发后再切换。到期前请手动处理。'; return 0 ;;
        y|yes|'') ;;
        *) certificate_error '请输入 y 或 n。'; return 1 ;;
    esac
    ui_read days '提前多少天续签？[1-365，回车=30]：' || return 1
    days=${days:-30}
    [[ "$days" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$days" -le 365 ] || { certificate_error '请输入 1 到 365 的整数。'; return 1; }
    CERT_RENEWAL_DAYS=$days
    ui_sub '会按证书实际有效期换算成 Caddy 的续签窗口；CA 建议更早时以 CA 为准。'
}

certificate_request_menu() {
    local input domain action=keep directory='' registered
    ui_sub '只要证书、暂时不配置反代时使用；以后给这个域名添加反代，会直接沿用这张证书。'
    ui_sub '已经添加了反代的域名不用在这里申请，Caddy 已自动处理。'
    ui_sub '域名要指向这台服务器，公网要能访问 80 或 443 端口。通配符证书请手动配置。'
    printf '\n'
    ui_read input '要申请证书的域名（直接回车取消）：' || return 1
    [ -n "$(proxy_trim "$input")" ] || { ui_sub '已取消。'; return 0; }
    domain=$(proxy_normalize_domain "$input") || { printf '%s\n' "$domain"; return 1; }
    proxy_dns_hint "$domain"
    certificate_renewal_choice || return 1
    certificate_copy_registered "$domain"; registered=$?
    [ "$registered" -le 1 ] || return 1
    # 已经登记复制的不再问
    if [ "$registered" = 1 ]; then
        certificate_collect_choice "$domain" || return 1
        if [ "$CERT_CHOICE" = yes ]; then
            action=copy
            [ "$CERT_DIRECTORY_IS_NEW" = 0 ] || directory=$CERT_CHOSEN_DIRECTORY
        fi
    fi
    certificate_request "$domain" "$CERT_RENEWAL_MODE" "$CERT_RENEWAL_DAYS" || return 1
    certificate_after_proxy "$domain" "$action" "$directory"
}

certificate_renewal_menu() {
    certificate_overview state && certificate_select_domain available || return 1
    certificate_renewal_domain "$CERT_SELECTED_DOMAIN"
}

# certificate_renewal_domain <域名>：显示并修改一个域名的续签设置
certificate_renewal_domain() {
    certificate_automation_describe "$1" || return 1
    certificate_renewal_choice || return 1
    certificate_automation_set "$1" "$CERT_RENEWAL_MODE" "$CERT_RENEWAL_DAYS"
}

#--------------------------------------------
# 删除证书
#   certificate_remove <域名> [ask|yes]
#   清理：仅证书的占位站点、续签记录、复制登记、固定副本、Caddy 存储里的证书文件
#   仍有反代或手写站点在用该域名时不删除——否则 Caddy 会马上重新申请
#--------------------------------------------
# certificate_storage_dirs <存储根> <域名>：列出 <根>/certificates/<签发方>/<域名> 目录
certificate_storage_dirs() {
    local root=$1 domain=$2 dir
    [ -d "$root/certificates" ] && [ ! -L "$root/certificates" ] || return 0
    for dir in "$root/certificates"/*/"$domain"; do
        [ -d "$dir" ] && [ ! -L "$dir" ] || continue
        printf '%s\n' "$dir"
    done
}

certificate_remove() {
    local domain=${1:-} confirm=${2:-ask} answer root rc tmp work dirs dir fixed failed=0 site=none
    domain=$(proxy_normalize_domain "$domain") || { printf '%s\n' "$domain"; return 1; }
    if proxy_registry_upstream "$domain" >/dev/null; then
        ui_warn "$domain 还有反向代理在使用这张证书。"
        ui_sub '只删证书，Caddy 会立即重新申请。一起删除会停用反代，手写配置也会删除，无法撤销。'
        [ "$confirm" != yes ] || { echo "错误：$domain 仍有反代，未删除证书。"; return 1; }
        ui_read answer '连同反向代理一起删除？[y/N]：' || { ui_warn '输入结束，已取消。'; return 1; }
        case "${answer,,}" in
            y|yes) delete_reverse_proxy "$domain" yes delete; return $? ;;
            *) ui_sub '已取消，未改动。'; return 1 ;;
        esac
    fi
    site_read "$domain"
    if [ "$SITE_KIND" != none ]; then
        answer=站点
        case "$SITE_HINT" in static) answer=静态网站 ;; redirect) answer=跳转 ;; esac
        ui_warn "$domain 还有$answer在使用这张证书。"
        ui_sub '只删证书，Caddy 会立即重新申请。一起删除会停用站点，手写配置也会删除，无法撤销。'
        [ "$confirm" != yes ] || { echo "错误：$domain 仍有$answer，未删除证书。"; return 1; }
        ui_read answer '连同站点一起删除？[y/N]：' || { ui_warn '输入结束，已取消。'; return 1; }
        case "${answer,,}" in
            y|yes) delete_reverse_proxy "$domain" yes delete; return $? ;;
            *) ui_sub '已取消，未改动。'; return 1 ;;
        esac
    fi
    if [ -f "$CADDYFILE" ]; then
        caddy_site_span "$CADDYFILE" "$domain" check 2>/dev/null; rc=$?
        if [ "$rc" = 10 ]; then
            tmp=$(mktemp) || return 1
            if caddy_site_text "$CADDYFILE" "$domain" > "$tmp" && certificate_site_is_placeholder "$tmp" "$domain"; then
                site=placeholder
            else
                rm -f -- "$tmp"
                echo "错误：Caddyfile 里有手写的 $domain 站点在使用这张证书，删除后 Caddy 会立刻重新申请。"
                echo "      请先在菜单 9 删除该站点，再删除证书。"
                return 1
            fi
            rm -f -- "$tmp"
        elif [ "$rc" != 0 ]; then
            echo "错误：无法安全识别 Caddyfile 中 $domain 的站点，未改动。"; return 1
        fi
    fi
    certificate_dependencies || return 1
    root=$(certificate_storage_root) || { echo "错误：无法确定 Caddy 证书存储位置，未改动。"; return 1; }
    dirs=$(certificate_storage_dirs "$root" "$domain")
    fixed=$CADDY_CONFIG_DIR/easy-caddy-fixed/$domain
    if [ "$site" = none ] && [ -z "$dirs" ] && [ ! -e "$CERT_STATE_DIR/automation/$domain" ] && [ ! -e "$fixed" ] &&
        ! certificate_read_domains 2>/dev/null | grep -Fxq -- "$domain"; then
        ui_sub "没有找到 $domain 的证书或相关设置，无需删除。"
        return 0
    fi
    printf '\n'; ui_group "将删除 $domain 的证书"
    [ "$site" = none ] || ui_sub '· Caddyfile 里“仅申请证书”的占位站点（Caddy 不再为它申请或续签）'
    [ ! -e "$CERT_STATE_DIR/automation/$domain" ] || ui_sub '· 脚本里的续签设置'
    if [ -n "$dirs" ]; then
        while IFS= read -r dir; do ui_sub "· 证书文件：$dir"; done <<< "$dirs"
    fi
    [ ! -e "$fixed" ] || ui_sub "· 固定证书副本：$fixed"
    ui_sub '· 复制登记（已经复制出去的文件保留不动）'
    ui_warn '同一域名 7 天内最多签发 5 次（Let’s Encrypt 限制），不要反复删了重申。'
    if [ "$confirm" != yes ]; then
        ui_read answer '删除证书后无法撤销。确认删除？[y/N]：' || { ui_warn '输入结束，已取消。'; return 1; }
        case "${answer,,}" in y|yes) ;; *) ui_sub '已取消，未改动。'; return 1 ;; esac
    fi
    # 1. 先从配置里移除，Caddy 才不会再申请
    if [ "$site" = placeholder ]; then
        work=$(mktemp -d) || return 1
        if ! caddy_prepare_transaction "$work" ||
            ! remove_proxy_block "$domain" "$work/original.caddy" "$work/candidate.caddy"; then
            sudo rm -rf "$work"; echo "错误：未能移除占位站点，未改动。"; return 1
        fi
        caddy_commit_transaction "$work" || return 1
    fi
    # 2. 续签记录、复制登记、固定副本
    if [ -e "$CERT_STATE_DIR/automation/$domain" ] || [ -L "$CERT_STATE_DIR/automation/$domain" ]; then
        certificate_safe_file "$CERT_STATE_DIR/automation/$domain" &&
            rm -f -- "$CERT_STATE_DIR/automation/$domain" || { certificate_error '续签记录删除失败。'; failed=1; }
    fi
    unregister_certificate_export "$domain" || failed=1
    if [ -e "$fixed" ] || [ -L "$fixed" ]; then
        if [ -d "$fixed" ] && [ ! -L "$fixed" ]; then rm -rf -- "$fixed" || failed=1
        else certificate_error "固定副本路径异常，未删除：$fixed"; failed=1; fi
    fi
    # 3. Caddy 存储里的证书、私钥与元数据
    if [ -n "$dirs" ]; then
        while IFS= read -r dir; do
            rm -rf -- "$dir" || { certificate_error "删除失败：$dir"; failed=1; }
        done <<< "$dirs"
    fi
    undo_clear
    if [ "$failed" != 0 ]; then
        echo "错误：证书已部分删除，请根据上面的提示检查。"; return 1
    fi
    ui_ok "证书删除成功：$domain"
    ui_sub '如果马上要用正确的域名重新申请：证书管理 → 申请证书，或直接添加反代。'
    ui_sub '内存里可能还有旧证书。要彻底清除，请运行 ecaddy restart，所有站点会短暂中断。'
    return 0
}

# certificate_known_domains：所有和证书相关的域名，每行“域名<TAB>说明”
certificate_known_domains() {
    local root domain note
    local -a cands=()
    {
        proxy_registry_domains | sed 's/$/\t反代/'
        site_domains | while IFS= read -r domain; do site_read "$domain"; printf '%s\t%s\n' "$domain" "$(site_label)"; done
        certificate_placeholder_domains | sed 's/$/\t仅证书（未反代）/'
        certificate_automation_domains 2>/dev/null | sed 's/$/\t有续签设置/'
        if root=$(certificate_storage_root 2>/dev/null); then
            mapfile -d '' -t cands < <(certificate_candidates "$root" 2>/dev/null)
            for domain in "${cands[@]}"; do domain=${domain%/*}; printf '%s\t证书文件\n' "${domain##*/}"; done
        fi
    } | awk -F'\t' '{d=tolower($1); sub(/\.$/, "", d); if (!(d in n)) {order[++c]=d; n[d]=$2}} END {for (i=1;i<=c;i++) print order[i] "\t" n[order[i]]}'
}

certificate_remove_menu() {
    local input index=0 line domain
    local -a domains=()
    ui_sub '用于：域名填错了、或者不再使用的证书。还在用的域名会提示一起删除站点。'
    printf '\n'
    while IFS=$'\t' read -r domain line; do
        [ -n "$domain" ] || continue
        domains+=("$domain"); index=$((index+1))
        ui_item "$index" "$domain" "$line"
    done < <(certificate_known_domains)
    if [ "${#domains[@]}" -eq 0 ]; then
        ui_sub '没有找到任何证书。'
    fi
    printf '\n'
    ui_read input '要删除哪个域名的证书（编号或域名，0 取消）：' || { ui_warn '输入结束，已取消。'; return 1; }
    input=$(proxy_trim "$input")
    if [ -z "$input" ] || [ "$input" = 0 ]; then ui_sub '已取消。'; return 1; fi
    if [[ "$input" =~ ^[0-9]{1,6}$ ]]; then
        index=$((10#$input))
        if [ "$index" -lt 1 ] || [ "$index" -gt "${#domains[@]}" ]; then
            echo "错误：编号超出范围（1-${#domains[@]}）。"; return 1
        fi
        input=${domains[index-1]}
    fi
    certificate_remove "$input" ask
}

# Successful adapt warnings are diagnostics, never certificate states. Failed parses retain details.
caddy_adapt_quiet() (
    umask 077
    local diagnostic code
    diagnostic=$(mktemp) || return 1
    trap 'rm -f -- "$diagnostic"' EXIT
    "$@" 2> "$diagnostic"; code=$?
    if [ "$code" -ne 0 ]; then
        certificate_error 'Caddy 无法解析当前配置，暂时不能确认签发状态；请根据下方原因修正。'
        tail -n 20 -- "$diagnostic" >&2
    fi
    return "$code"
)

# Human-facing certificate views. Raw engine details remain available explicitly.
certificate_normalize_destination_input() {
    local input=${1:-}
    case "$input" in
        '~'|'~/'*) [[ "${HOME:-}" = /* ]] || { certificate_error '当前用户的主目录不可用，请输入绝对路径。'; return 1; }
            printf '%s\n' "$HOME${input#\~}" ;;
        '~'*) certificate_error '只支持 ~ 或 ~/；其他用户的目录请填写完整路径。'; return 1 ;;
        *) printf '%s\n' "$input" ;;
    esac
}

certificate_destination_preview() {
    local parent=$1 domain=$2
    validate_proxy_domain "$domain" >/dev/null || return 1
    parent=$(certificate_normalize_destination_input "$parent") || return 1
    parent=$(certificate_absolute_path "$parent") || return 1
    domain=${domain,,}; domain=${domain%.}
    printf '\n你选择的是父目录：%s\n' "$parent"
    printf '脚本会自动追加域名目录，最终文件是：\n  %s/%s/fullchain.pem\n  %s/%s/privkey.pem\n' "$parent" "$domain" "$parent" "$domain"
    if [ "${parent##*/}" = "$domain" ]; then
        printf '注意：父目录末尾已经是域名，以上路径会重复一层。通常应填它的上一级目录：%s\n' "${parent%/*}"
    else printf '请填写父目录即可，不需要再手动添加域名。\n'; fi
}

certificate_ui_human_date() { date -d "@$1" '+%Y-%m-%d %H:%M %Z'; }

certificate_ui_export_result() {
    local dest=$1 domain=$2 current=${3:-} pair
    if [ ! -e "$dest/$domain/fullchain.pem" ] && [ ! -e "$dest/$domain/privkey.pem" ]; then
        printf '尚未复制；签发完成后由后台任务复制。'; return 0
    fi
    if ! pair=$(certificate_pair_valid "$dest/$domain/fullchain.pem" "$dest/$domain/privkey.pem" "$domain" 2>&1); then
        printf '已有副本未通过校验，旧文件保留；请查看详细信息。'; return 1
    fi
    if [ -n "$current" ] && { ! cmp -s -- "$current" "$dest/$domain/fullchain.pem" || ! cmp -s -- "${current%.crt}.key" "$dest/$domain/privkey.pem"; }; then
        printf '已有副本；Caddy 已有更新版本，等待下一次同步。'
    else printf '已复制，证书与私钥配对有效。'; fi
}

# 证书失败原因：只读 Caddy 日志，读一次可供多个域名使用。
# certificate_failure_load：读日志，放进 CERT_FAILURE_LOG；CERT_FAILURE_STATE 为 ok 或 unreadable。
# 要让结果传回来，必须直接调用，不能放在 $(…) 里。
certificate_failure_load() {
    CERT_FAILURE_LOG=''
    if CERT_FAILURE_LOG=$(journalctl -u caddy -o cat -n 3000 2>/dev/null); then CERT_FAILURE_STATE=ok
    else CERT_FAILURE_STATE=unreadable; fi
    # 只留可能用到的行，后面逐个域名解析时更快
    CERT_FAILURE_LOG=$(grep -E 'challenge failed|could not get certificate from issuer|certificate obtained successfully' <<< "$CERT_FAILURE_LOG")
}

# 一轮以“could not get certificate from issuer”汇总行结尾；同一轮里的 challenge failed 更具体，
# 优先用它（多条时先选 http-01）。汇总行之后又有新的 challenge failed 就用新的；签发成功则清空。
# 日志来自外部：输出前去掉控制字符和文字方向控制符，原文最多 200 字。
CERT_FAILURE_JQ='
def clean: tostring | explode | map(select(. >= 32 and (. < 127 or . > 159)
    and (. < 8203 or . > 8207) and (. < 8232 or . > 8238) and (. < 8294 or . > 8297))) | implode;
def pick: (map(select(.challenge_type == "http-01")) | last) // last;
reduce (inputs | fromjson? | select(type == "object")
    | select((.identifier | type) == "string" and (.identifier | ascii_downcase) == $domain)) as $r
  ({round: [], result: null};
   if $r.msg == "certificate obtained successfully" then {round: [], result: null}
   elif $r.msg == "challenge failed" then .round += [$r]
   elif $r.msg == "could not get certificate from issuer" then {round: [], result: (if (.round | length) > 0 then (.round | pick) else $r end)}
   else . end)
| (if (.round | length) > 0 then (.round | pick) else .result end)
| select(. != null)
| (if .msg == "challenge failed" then (.problem | if type == "object" then . else {} end) else {detail: .error} end) as $p
| (($p.detail // "") | clean) as $text
| (($p.type // "" | clean | capture("error:(?<t>[A-Za-z]+)") | .t)
   // ($text | capture("urn:ietf:params:acme:error:(?<t>[A-Za-z]+)") | .t) // "-") as $type
| (($text | capture("retry after (?<t>[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(:[0-9]{2})?(Z| UTC)?)") | .t) // "-") as $retry
| [(if (.ts | type) == "number" then (.ts | floor | tostring) else "-" end), $type, $retry, $text[0:200],
   ($text | test("NXDOMAIN|[Nn]o valid A records|[Nn]o valid IP addresses") | tostring),
   ($text | test("Failed to connect|[Tt]imeout|[Tt]imed out|refused") | tostring),
   ($text | test("provisioning client|dial tcp") | tostring),
   ($text | test("HTTP 429|too many ") | tostring)]
| join("\u001f")
'

# certificate_failure_reason <域名>：输出三行——失败时间（epoch，未知为 -）、标题、下一步
# 返回 0 有失败，1 没有失败记录，2 日志读不到
certificate_failure_reason() {
    local domain=${1,,} record ts type retry text dns connect ca limited title next when
    [ -n "${CERT_FAILURE_STATE:-}" ] || certificate_failure_load
    [ "$CERT_FAILURE_STATE" = ok ] || return 2
    record=$(jq -nRr --arg domain "${domain%.}" "$CERT_FAILURE_JQ" <<< "$CERT_FAILURE_LOG" 2>/dev/null) || return 2
    [ -n "$record" ] || return 1
    IFS=$'\037' read -r ts type retry text dns connect ca limited <<< "$record"
    # 先看 ACME 类型，再看文字；有的 CA 会把连不上 443 归到 unauthorized
    case "$type" in
        dns|connection|caa|rejectedIdentifier) ;;
        rateLimited) type=rate ;;
        unauthorized)
            if [ "$connect" = true ]; then type=connection
            elif [ "$dns" = true ]; then type=dns; fi ;;
        -)  if [ "$limited" = true ]; then type=rate
            elif [ "$ca" = true ]; then type=ca
            elif [ "$dns" = true ]; then type=dns
            elif [ "$connect" = true ]; then type=connection
            else type=other; fi ;;
        *) type=other ;;
    esac
    case "$type" in
        dns) title='域名还没有解析'; next='到域名商添加 A 记录，指向这台服务器的公网 IP。' ;;
        connection) title='外面连不上这台服务器的 80 或 443 端口'; next='请检查云服务商的安全组和这台服务器的防火墙，放行 TCP 80 和 443。' ;;
        unauthorized) title='验证请求可能到了其他服务器或代理'
            next='确认域名指向这台服务器；有 AAAA 记录也要一起核对。用了 Cloudflare 小黄云的，先改成“仅 DNS”再等签发。' ;;
        rate) title='申请次数太多，CA 暂时不再受理'; next='不要反复删除重申。'
            if [ "$retry" = - ]; then next+='Caddy 稍后会自动再试。'
            else when=$(date -d "$retry" '+%Y-%m-%d %H:%M %Z' 2>/dev/null) || when=$retry; next+="$when 之后会自动再试。"; fi ;;
        caa) title='域名的 CAA 记录不允许这个 CA 签发'; next='到域名商修改或删除 CAA 记录。' ;;
        rejectedIdentifier) title='CA 不接受这个域名'; next='检查域名有没有写错；内网域名和示例域名申请不到公网证书。' ;;
        ca) title='这台服务器连不上证书颁发机构'; next='检查服务器能否访问外网、DNS 是否正常。' ;;
        *) title='Caddy 报告了一个错误'; next=$text ;;
    esac
    printf '%s\n%s\n%s\n' "$ts" "$title" "$next"
}

# certificate_failure_show <域名> [title]：显示失败原因；第二个参数为 title 时只显示标题一行
# 返回值同 certificate_failure_reason。等待页、站点页、证书详情共用。
certificate_failure_show() {
    local reason rc ts title next age=''
    [ -n "${CERT_FAILURE_STATE:-}" ] || certificate_failure_load
    reason=$(certificate_failure_reason "$1"); rc=$?
    if [ "$rc" = 2 ]; then
        # 列表里有多个域名时只说一次
        [ "$CERT_FAILURE_STATE" = unreadable-shown ] || ui_sub '读不到 Caddy 日志，暂时查不到原因。'
        CERT_FAILURE_STATE=unreadable-shown
        return 2
    fi
    [ "$rc" = 0 ] || return 1
    { IFS= read -r ts; IFS= read -r title; IFS= read -r next; } <<< "$reason"
    if [ "$ts" != - ]; then
        age=$((($(date +%s) - ts) / 60)); [ "$age" -ge 0 ] || age=0
        age="（$age 分钟前）"
    fi
    ui_warn "证书没有签发：$title$age"
    [ "${2:-}" != title ] || return 0
    ui_sub "$next"
    ui_sub '改好后不用重新添加，Caddy 会自动重试。'
}

certificate_ui_domain_status() {
     local root=$1 domain=$2 registered=$3 dest=$4 cert='' code times expires starts now days issuer found auto line
     if ui_color_enabled; then ui_paint "1;35" "  ◆ "; ui_paint "96" "$domain"; printf "\n"; else printf '\n  域名：%s\n' "$domain"; fi
     cert=$(certificate_select_pair "$root" "$domain"); code=$?
     if [ "$code" = 0 ]; then
         times=$(certificate_pair_valid "$cert" "${cert%.crt}.key" "$domain") || return 1
         read -r expires starts <<< "$times"
         now=$(date +%s); days=$(((expires-now)/86400))
         if ui_color_enabled; then printf '  '; ui_paint "1;32" "● 已签发"; ui_paint "90" " · 当前有效"; printf '\n'; else printf '  证书已签发，当前有效。\n'; fi
         if ui_color_enabled; then printf '  '; ui_paint "90" "证书与私钥匹配。"; printf '\n'; else printf '  证书与私钥匹配。\n'; fi
         if ui_color_enabled; then ui_field "生效:" "$(certificate_ui_human_date "$starts")" "90" "97"; ui_field "到期:" "$(certificate_ui_human_date "$expires")" "90" "97"; ui_field "剩余:" "${days} 天" "90" "93"; else printf '  生效时间：%s\n  到期时间：%s\n  距到期还有 %s 天\n' "$(certificate_ui_human_date "$starts")" "$(certificate_ui_human_date "$expires")" "$days"; fi
         issuer=$(openssl x509 -in "$cert" -noout -issuer -nameopt multiline 2>/dev/null | awk -F'= *' '/organizationName/{print $2; exit}')
         [ -n "$issuer" ] || issuer=$(openssl x509 -in "$cert" -noout -issuer -nameopt multiline 2>/dev/null | awk -F'= *' '/commonName/{print $2; exit}')
         if ui_color_enabled; then ui_field "签发:" "${issuer:-无法读取}" "90" "97"; else printf '  签发机构：%s\n' "${issuer:-无法读取}"; fi
         ui_sub '只核对文件与配对，未验证公网信任链'
     elif [ "$code" = 2 ]; then
         found=$(certificate_candidates "$root" "$domain" | tr '\0' '\n') || return 1
         if [ -n "$found" ]; then
             if ui_color_enabled; then printf '  '; ui_paint "1;33" "● 证书不可用"; printf '\n'; else printf '  已发现证书文件，但不能直接使用。\n'; fi
             ui_sub '已过期、尚未生效或配对异常 · 原副本不会被覆盖'
         elif [[ "$(certificate_automation_read "$domain")" = 'off 0 fixed' ]]; then
             if ui_color_enabled; then printf '  '; ui_paint "1;33" "● 固定证书已到期或无法读取"; printf '\n'; else printf '  固定证书已到期或不可读取\n'; fi
             ui_sub '自动续签已关闭，请手动检查证书。'
         else
             if ui_color_enabled; then printf '  '; ui_paint "1;33" "● 等待签发"; printf '\n'; else printf '  正在等待签发\n'; fi
             ui_sub '目前没有可用证书（待签发/未发现）'
             if [ -t 1 ]; then certificate_failure_show "$domain"; else certificate_failure_show "$domain" title; fi
         fi
     else return 1; fi
     auto=$(certificate_automation_describe "$domain") || return 1
     while IFS= read -r line; do
       if ui_color_enabled && [[ "$line" == 自动续签*已开启* ]]; then printf '  '; ui_paint "32" "$line"; printf '\n'
       elif ui_color_enabled && [[ "$line" == 自动续签*已关闭* ]]; then printf '  '; ui_paint "33" "$line"; printf '\n'
       elif ui_color_enabled && [[ "$line" == 自动续签*沿用* ]]; then printf '  '; ui_paint "90" "$line"; printf '\n'
       else printf '  %s\n' "$line"; fi
     done <<< "$auto"
     if [ "$registered" = yes ]; then
         if ui_color_enabled; then printf '  '; ui_paint "90" "自动复制："; ui_paint "32" "已登记"; printf '\n'; else printf '  自动复制：已登记。\n'; fi
         if [ -n "$dest" ]; then
             if ui_color_enabled; then printf '  '; ui_paint "90" "复制结果："; printf ' '; certificate_ui_export_result "$dest" "$domain" "$cert" | while IFS= read -r l; do ui_paint "97" "$l"; done; printf '\n'; else printf '  复制结果：\n      '; certificate_ui_export_result "$dest" "$domain" "$cert"; printf '\n'; fi
             if ui_color_enabled; then ui_field "证书:" "$dest/$domain/fullchain.pem" "90" "33"; ui_field "私钥:" "$dest/$domain/privkey.pem" "90" "31"; else printf '  证书文件：\n    %s/%s/fullchain.pem\n  私钥文件：\n    %s/%s/privkey.pem\n' "$dest" "$domain" "$dest" "$domain"; fi
         else printf '  复制位置尚未设置，请先选择父目录。\n'; fi
     else
       if ui_color_enabled; then printf '  '; ui_paint "90" "自动复制："; ui_paint "90" "未登记"; printf ' · 证书仍在 Caddy 目录'; printf '\n'; else printf '  自动复制：未登记。\n  证书仍保留在 Caddy 的证书目录里。\n'; fi
     fi
}

# certificate_failure_summary <域名>：原因的标题和下一步（不含时间），用来判断有没有变化
certificate_failure_summary() {
    local reason rc
    reason=$(certificate_failure_reason "$1"); rc=$?
    case "$rc" in 0) printf '%s\n' "${reason#*$'\n'}" ;; 2) printf 'unreadable\n' ;; esac
}

certificate_watch_domain() {
    local domain=$1 root domains dest='' registered=no answer code cert elapsed began=0 reason='' latest checked
    # Scripts and workers must never consume extra input or do interactive writes.
    ui_interactive || return 0
    validate_proxy_domain "$domain" >/dev/null || return 1
    root=$(certificate_storage_root) || return 1
    domains=$(certificate_read_domains) || return 1
    if printf '%s\n' "$domains" | grep -Fxq -- "$domain"; then
        registered=yes; dest=$(certificate_read_directory) || return 1
    fi
    printf '\n'; ui_group '证书签发进度'
    CERT_FAILURE_STATE=''
    certificate_ui_domain_status "$root" "$domain" "$registered" "$dest" || return 1
    cert=$(certificate_select_pair "$root" "$domain"); code=$?
    if [ "$code" = 0 ]; then
        certificate_automation_run || ui_warn '续签策略尚未完全应用，请查看证书管理中的提示。'
        [ "$registered" != yes ] || sync_certificates "$domain"
        printf '\n'; ui_ok '证书已经准备好，可以返回菜单。'; return 0
    fi
    printf '\n'
    ui_sub '证书通常在几十秒内签发；DNS 未生效或 80/443 不通时会一直等待（Caddy 会自动重试）。'
    ui_sub '回车 = 留在此页每 3 秒刷新　　r = 返回菜单（Caddy 和后台任务会继续申请）'
    ui_read answer '请选择：' || return 0
    [ -z "$answer" ] || return 0
    # 上面的状态里已经显示过这条原因；没变化就不再重复
    reason=$(certificate_failure_summary "$domain"); checked=$SECONDS
    began=$SECONDS
    while true; do
        cert=$(certificate_select_pair "$root" "$domain"); code=$?
        if [ "$code" = 0 ]; then
            printf '\n'; ui_ok '证书已经签发完成！'
            certificate_automation_run || ui_warn '续签设置尚待后台重试，请查看详细信息。'
            if [ "$registered" = yes ]; then
                if sync_certificates "$domain"; then printf '复制检查已完成，下面显示最终文件状态。\n'
                else printf '证书已签发，但复制没有成功；原有文件保留，可在菜单里重试复制。\n'; fi
            fi
            certificate_ui_domain_status "$root" "$domain" "$registered" "$dest"
            return 0
        fi
        [ "$code" = 2 ] || return 1
        elapsed=$((SECONDS-began)); ui_measure
        # 日志最多每 15 秒查一次
        if [ $((SECONDS-checked)) -ge 15 ]; then
            certificate_failure_load; checked=$SECONDS
            latest=$(certificate_failure_summary "$domain")
            if [ "$latest" != "$reason" ]; then
                reason=$latest
                [ -z "$reason" ] || certificate_failure_show "$domain"
            fi
        fi
        printf '\r  已等待 %s 秒，还在等待可用证书。输入 r 并回车可返回菜单。\n' "$elapsed"
        if [ "$elapsed" -ge 120 ]; then
            case "$reason" in ''|unreadable) ui_warn '已经等了两分钟还没签发。可另开终端运行 ecaddy logs 查看 Caddy 报的原因。' ;; esac
            ui_read answer '回车继续等待，输入其他内容返回菜单：' || return 0
            [ -z "$answer" ] || return 0
            began=$SECONDS
        fi
        if IFS= read -r -t 3 answer; then
            case "${answer,,}" in r|0|q) ui_sub '已返回；Caddy 与后台任务会继续处理。'; return 0 ;; esac
        else
            code=$?
            [ "$code" -gt 128 ] || return 0
        fi
    done
}

# 主菜单上的一行证书复制摘要（只在开启过复制时显示）
certificate_main_summary() {
    local domains domain dest='' total=0 ready=0
    if ! domains=$(certificate_read_domains 2>/dev/null); then
        ui_warn '证书复制状态暂时读不到，可到 证书管理 → 证书列表 查看原因。'; return 0
    fi
    [ -n "$domains" ] || return 0
    if ! dest=$(certificate_read_directory 2>/dev/null); then
        ui_warn '证书复制目录读不到，可到 证书管理 → 设置复制目录 处理。'; return 0
    fi
    while IFS= read -r domain; do
        total=$((total+1))
        certificate_pair_valid "$dest/$domain/fullchain.pem" "$dest/$domain/privkey.pem" "$domain" >/dev/null 2>&1 &&
            ready=$((ready+1))
    done <<< "$domains"
    if [ "$ready" = "$total" ]; then
        ui_sub "证书副本：$ready/$total 已复制到 $dest"
    else
        _ui_block 33 '  ' '' "证书副本：$ready/$total 通过检查。其余请到菜单 5 → 1 查看。"
    fi
}

certificate_set_directory_menu() {
    local path domains domain duplicate=no answer
    certificate_overview state || return 1
    ui_sub '填一个父目录，脚本会在下面为每个域名自动建子目录。'
    ui_read path '请输入证书父目录（绝对路径或 ~/，直接回车取消）：' || return 0
    [ -n "$path" ] || { printf '已取消。\n'; return 0; }
    path=$(certificate_normalize_destination_input "$path") || return 1
    path=$(certificate_validate_destination "$path") || return 1
    domains=$(certificate_read_domains) || return 1
    if [ -z "$domains" ]; then certificate_destination_preview "$path" example.com || return 1
    else
        while IFS= read -r domain; do
            certificate_destination_preview "$path" "$domain" || return 1
            [ "${path##*/}" != "$domain" ] || duplicate=yes
        done <<< "$domains"
    fi
    if [ "$duplicate" = yes ]; then
        ui_read answer '以上路径会重复一层域名，仍按这个父目录保存？[y/N]：' || return 1
        case "${answer,,}" in y|yes) ;; *) printf '已取消，请选择上一级父目录。\n'; return 0 ;; esac
    fi
    set_certificate_export_directory "$path"
}

_cb_domain_brief() {
  local root="$1" domain="$2" registered_list="$3"
  local crt rc pair_out pair_rc expires starts now days reg_flag
  crt=$(certificate_select_pair "$root" "$domain")
  rc=$?
  if [ "$rc" -eq 0 ]; then
    if printf "%s\n" "$registered_list" | grep -Fxq "$domain"; then
      reg_flag="复制已登记"
    else
      reg_flag="未登记"
    fi
    pair_out=$(certificate_pair_valid "$crt" "${crt%.crt}.key" "$domain")
    pair_rc=$?
    if [ "$pair_rc" -ne 0 ]; then
      printf "状态异常 · %s" "$reg_flag"
      return "$pair_rc"
    fi
    read -r expires starts <<<"$pair_out"
    now=$(date +%s)
    if [ -n "$expires" ] && [ "$expires" -gt 0 ] 2>/dev/null; then
      days=$(( (expires - now) / 86400 ))
      if [ "$days" -lt 0 ]; then days=0; fi
      printf "有效 · 剩%d天 · %s" "$days" "$reg_flag"
    else
      printf "有效 · %s" "$reg_flag"
    fi
    return 0
  elif [ "$rc" -eq 2 ]; then
    printf "待签发或暂无可用证书"
    return 0
  else
    printf "读取失败"
    return "$rc"
  fi
}

_cb_collect_domains() {
  local root="$1" registered="$2" available="$3"
  local -a cands=()
  local cand_domains="" p d
  nul_records_read cands certificate_candidates "$root" || return 1
  if [ "${#cands[@]}" -gt 0 ]; then
    for p in "${cands[@]}"; do
      [ -z "$p" ] && continue
      d="${p%/*}"; d="${d##*/}"
      [ -z "$d" ] && continue
      cand_domains+="${d}"$'\n'
    done
  fi
  printf "%s\n%s\n%s\n" "$registered" "$available" "$cand_domains" | sed '/^$/d' | LC_ALL=C sort -u
}

certificate_browse_menu() {
  if ! ui_interactive; then
    list_certificates
    return $?
  fi
  local dep_out dep_rc
  dep_out=$(certificate_dependencies 2>&1)
  dep_rc=$?
  if [ "$dep_rc" -ne 0 ]; then
    if [ -n "$dep_out" ]; then printf "%s\n" "$dep_out"; fi
    ui_pause || true
    return "$dep_rc"
  fi
  local root_out root_rc root
  root_out=$(certificate_storage_root)
  root_rc=$?
  if [ "$root_rc" -ne 0 ]; then
    if [ -n "$root_out" ]; then printf "%s\n" "$root_out"; fi
    ui_warn "无法确定证书存储位置"
    ui_pause || true
    return "$root_rc"
  fi
  root="$root_out"
  local registered registered_rc available available_rc
  registered=$(certificate_read_domains)
  registered_rc=$?
  if [ "$registered_rc" -ne 0 ]; then
    ui_warn "读取登记域名失败"
    ui_pause || true
    return "$registered_rc"
  fi
  available=$(certificate_available_domains nolog)
  available_rc=$?
  if [ "$available_rc" -ne 0 ]; then
    ui_warn "读取可用域名失败"
    ui_pause || true
    return "$available_rc"
  fi
  local all_domains
  if ! all_domains=$(_cb_collect_domains "$root" "$registered" "$available"); then
    ui_warn "证书候选读取失败"
    ui_pause || true
    return 1
  fi
  local -a domains=()
  if [ -n "$all_domains" ]; then
    mapfile -t domains <<<"$all_domains"
    local -a tmp=()
    local dd
    for dd in "${domains[@]}"; do [ -n "$dd" ] && tmp+=("$dd"); done
    domains=("${tmp[@]}")
  fi
  local total=${#domains[@]}
  if [ "$total" -eq 0 ]; then
    ui_page '证书浏览'
    ui_sub "暂无已登记或可发现的证书域名"
    printf "\n"
    ui_sub "添加反代后 Caddy 会自动申请证书；只要证书时用 证书管理 → 3 申请证书。"
    ui_sub "说明：未设置父目录不影响 Caddy 申请证书，仅影响自动复制"
    ui_pause || return 0
    return 0
  fi
  local dest="" dest_rc
  if [ -e "$CERT_STATE_DIR/export-directory" ] || [ -L "$CERT_STATE_DIR/export-directory" ]; then
    dest=$(certificate_read_directory)
    dest_rc=$?
    if [ "$dest_rc" -ne 0 ]; then
      ui_warn "读取复制目录失败"
      ui_pause || true
      return "$dest_rc"
    fi
  fi
  local page_size=14
  local page=0
  local pages input_error=""
  pages=$(( (total + page_size - 1) / page_size ))
  while true; do
    ui_page '证书浏览'
    if [ -n "$input_error" ]; then
      ui_warn "$input_error"
      printf "\n"
      input_error=""
    fi
    if [ "$pages" -gt 1 ]; then
      ui_sub "共 ${total} 个域名  ·  第 $((page+1))/${pages} 页  ·  输入编号查看详情，0 返回"
    else
      ui_sub "共 ${total} 个域名  ·  输入编号查看详情，0 返回"
    fi
    if [ -n "$dest" ]; then
      ui_sub "复制目录：$dest"
    else
      ui_sub "未设置父目录不影响 Caddy 申请证书，仅影响自动复制"
    fi
    printf "\n"
    local start end
    start=$((page * page_size))
    end=$((start + page_size))
    if [ "$end" -gt "$total" ]; then end="$total"; fi
    local i d brief brief_rc
    for ((i=start; i<end; i++)); do
      d="${domains[i]}"
      brief_rc=0
      brief=$(_cb_domain_brief "$root" "$d" "$registered")
      brief_rc=$?
      if [ "$brief_rc" -ne 0 ]; then
        ui_warn "$d: $brief"
        ui_pause || true
        return "$brief_rc"
      fi
      ui_item "$((i+1))" "$d" "$brief"
    done
    printf "\n"
    if [ "$pages" -gt 1 ]; then
      ui_sub "翻页：n 下一页 / p 上一页 / 0 返回证书菜单"
    else
      ui_sub "0 返回证书菜单"
    fi
    local choice
    printf "\n"
    if ! read -r -p "请输入编号 (0 返回): " choice; then
      return 0
    fi
    choice=$(printf "%s" "$choice" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    if [ "$choice" = "n" ] || [ "$choice" = "N" ]; then
      if [ "$pages" -gt 1 ]; then page=$(( (page + 1) % pages )); fi
      continue
    fi
    if [ "$choice" = "p" ] || [ "$choice" = "P" ]; then
      if [ "$pages" -gt 1 ]; then page=$(( (page - 1 + pages) % pages )); fi
      continue
    fi
    if [ "$choice" = "0" ]; then
      return 0
    fi
    if ! [[ "$choice" =~ ^[0-9]{1,6}$ ]]; then
      input_error="请输入有效编号 1-${total}，或 0 返回 / n/p 翻页（不支持超长数字）"
      continue
    fi
    local choice_num idx
    choice_num=$((10#$choice))
    if [ "$choice_num" -lt 1 ] || [ "$choice_num" -gt "$total" ]; then
      input_error="编号超出范围：1-${total}"
      continue
    fi
    idx=$((choice_num - 1))
    local sel_domain="${domains[idx]}"
    local reg_flag="no"
    if printf "%s\n" "$registered" | grep -Fxq "$sel_domain"; then reg_flag="yes"; fi
    ui_page '证书详情'
    ui_sub "$sel_domain"
    printf "\n"
    local detail_rc=0
    CERT_FAILURE_STATE=''
    certificate_ui_domain_status "$root" "$sel_domain" "$reg_flag" "$dest"
    detail_rc=$?
    if ! ui_pause; then
      return 0
    fi
    if [ "$detail_rc" -ne 0 ]; then
      return "$detail_rc"
    fi
  done
}

proxy_view_adapt_json() {
  local cf="$1" out="$2" err="$3"
  caddy_adapt_quiet caddy adapt --adapter caddyfile --config "$cf" >"$out" 2>"$err"
  return $?
}

proxy_view_format_one() {
   local obj="$1"
   local hosts paths dials dyn has_tls proto
   hosts=$(printf '%s' "$obj" | jq -r 'if (.hosts|length)==0 then "未限定域名" else (.hosts|join(", ")) end' 2>/dev/null)
   paths=$(printf '%s' "$obj" | jq -r 'if (.paths|length)==0 then "" else (.paths|join(", ")) end' 2>/dev/null)
   dials=$(printf '%s' "$obj" | jq -r '[.upstreams[]? | .dial // empty] | join(", ")' 2>/dev/null)
   dyn=$(printf '%s' "$obj" | jq -r '.dynamic // false' 2>/dev/null)
   has_tls=$(printf '%s' "$obj" | jq -r 'if .transport and (.transport|has("tls")) then "1" else "0" end' 2>/dev/null)
   proto=$(printf '%s' "$obj" | jq -r '.transport.protocol // ""' 2>/dev/null)
   if [ -z "$hosts" ]; then hosts="未限定域名"; fi
   if ui_color_enabled; then
     printf '  '; ui_paint "90" "-"; printf ' '; ui_paint "96" "$hosts"; printf '\n'
     if [ -n "$paths" ]; then printf '    '; ui_paint "90" "路径:"; printf ' '; ui_paint "33" "$paths"; printf '\n'; fi
     if [ -z "$dials" ]; then
       printf '    '; ui_paint "90" "上游:"; printf ' '; ui_paint "33" "(动态上游，无法列出完整 dial)"; printf '\n'
     else
       printf '    '; ui_paint "90" "上游:"; printf ' '
       if [ "$dyn" = "true" ]; then ui_paint "93" "$dials"; ui_paint "90" " (含动态，只读摘要)"; else ui_paint "97" "$dials"; fi; printf '\n'
     fi
     local tail=""; if [ "$has_tls" = "1" ]; then tail="${tail} [https]"; fi; if [ -n "$proto" ] && [ "$proto" != "http" ]; then tail="${tail} [协议:${proto}]"; fi
     if [ -n "$tail" ]; then printf '    '; ui_paint "90" "${tail# }"; printf ' '; ui_paint "90" "[只读/未登记]"; printf '\n'; else printf '    '; ui_paint "90" "[只读/未登记]"; printf '\n'; fi
   else
     printf '  - %s\n' "$hosts"
     if [ -n "$paths" ]; then printf '    路径: %s\n' "$paths"; fi
     if [ -z "$dials" ]; then printf '    上游: (动态上游，无法列出完整 dial)\n'
     else if [ "$dyn" = "true" ]; then printf '    上游: %s (含动态上游，展示为只读摘要)\n' "$dials"; else printf '    上游: %s\n' "$dials"; fi; fi
     local tail=""; if [ "$has_tls" = "1" ]; then tail="${tail} [https]"; fi; if [ -n "$proto" ] && [ "$proto" != "http" ]; then tail="${tail} [协议:${proto}]"; fi
     printf '    %s [配置来源，未探测 只读/未登记]\n' "$tail"
   fi
}

# Root already has privileges. Avoid repeated sudo hostname-resolution noise in
# this script process only; sourcing must not replace the caller's sudo command.
if [ "$EUID" = 0 ] && [ "${EASY_CADDY_TEST_MODE:-0}" != 1 ] && [[ "${BASH_SOURCE[0]}" = "$0" ]]; then
    sudo() { command "$@"; }
fi

# Script updates are explicit operations, independent of Caddy/configuration.
script_version_valid() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})$ ]]
}

script_version_from_file() {
    local file=$1 line version='' count=0
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ "$line" =~ ^SCRIPT_VERSION=\'([0-9]+\.[0-9]+\.[0-9]+)\'$ ]]; then
            version=${BASH_REMATCH[1]}; count=$((count+1))
        fi
    done < "$file"
    [ "$count" = 1 ] && script_version_valid "$version" || return 1
    printf '%s\n' "$version"
}

script_version_compare() {
    script_version_valid "$1" && script_version_valid "$2" || return 1
    local index left right
    local -a current candidate
    IFS=. read -r -a current <<< "$1"
    IFS=. read -r -a candidate <<< "$2"
    for index in 0 1 2; do
        left=$((10#${current[index]})); right=$((10#${candidate[index]}))
        if [ "$left" -lt "$right" ]; then printf '%s\n' -1; return 0; fi
        if [ "$left" -gt "$right" ]; then printf '%s\n' 1; return 0; fi
    done
    printf '0\n'
}

# Return 10 only after replacement: the caller must finish the old process.
script_update() (
    umask 077
    local action=${1:-check} target directory work stage='' backup='' lock lock_fd
    local original_identity original_hash current_identity remote_version comparison answer tool
    case "$action" in check|apply) ;; *) certificate_error '更新操作无效。'; return 2 ;; esac
    for tool in curl bash realpath stat sha256sum mktemp grep head wc cp mv chmod chown flock; do
        command -v "$tool" >/dev/null 2>&1 || { certificate_error "缺少 $tool，暂时无法检查或更新；请先在依赖菜单处理。"; return 1; }
    done
    target=$(certificate_absolute_path "$(realpath -ms -- "${BASH_SOURCE[0]}")") || return 1
    certificate_safe_file "$target" || { certificate_error '当前脚本不是独立普通文件，请先下载到本地再更新。'; return 1; }
    directory=$(dirname -- "$target")
    original_identity=$(stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$target") || return 1
    original_hash=$(sha256sum -- "$target") || return 1
    [ "$(script_version_from_file "$target")" = "$SCRIPT_VERSION" ] || {
        certificate_error '磁盘脚本与当前加载版本不同，请重新运行脚本后再检查更新。'; return 1;
    }
    printf '当前脚本版本：%s\n更新来源：duya07/easy_Caddy 的 main 分支。\n' "$SCRIPT_VERSION"
    work=$(mktemp -d) || return 1
    trap 'rm -rf -- "$work"; [ -z "$stage" ] || rm -f -- "$stage"' EXIT
    if ! curl --fail --silent --show-error --location --max-redirs 3 \
        --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 45 --retry 1 \
        --max-filesize 2097152 --output "$work/candidate.sh" "$SCRIPT_UPDATE_SOURCE_URL" 2> "$work/download.log"; then
        certificate_error '暂时无法下载新版脚本，可能是网络或下载源不可用；当前脚本保持不变。'
        return 1
    fi
    if [ ! -s "$work/candidate.sh" ] || [ "$(wc -c < "$work/candidate.sh")" -gt 2097152 ] ||
        [ "$(head -n 1 -- "$work/candidate.sh")" != '#!/usr/bin/env bash' ] ||
        ! grep -Fxq '# EASY_CADDY_SCRIPT_ID=duya07/easy_Caddy' "$work/candidate.sh"; then
        certificate_error '下载结果不是可识别的 easy_Caddy 脚本，当前文件保持不变。'; return 1
    fi
    remote_version=$(script_version_from_file "$work/candidate.sh") || {
        certificate_error '下载的脚本没有唯一、有效的版本号，可能是旧版或异常页面；当前文件保持不变。'; return 1;
    }
    if ! env -u BASH_ENV -u ENV bash --noprofile --norc -n "$work/candidate.sh" 2> "$work/syntax.log"; then
        certificate_error '下载的脚本没有通过 Bash 语法检查，当前文件保持不变。'; return 1
    fi
    comparison=$(script_version_compare "$SCRIPT_VERSION" "$remote_version") || return 1
    printf '线上脚本版本：%s\n' "$remote_version"
    case "$comparison" in
        0) printf '你已经在使用当前版本，无需更新。\n'; return 0 ;;
        1) printf '本地版本比线上版本更新，本次不降级。\n'; return 0 ;;
    esac
    if [ "$action" = check ]; then
        printf '有新版本可用。可运行 ecaddy update，或在主菜单 13 更新。\n'
        return 0
    fi
    [ "$(stat -c %u -- "$target")" = "$EUID" ] && [ -w "$directory" ] || {
        certificate_error '没有权限替换此脚本，请使用脚本所属用户执行（root 文件请用 sudo）。'; return 1;
    }
    if [ "$EUID" = 0 ]; then certificate_controlled_path "$directory" || return 1; fi
    printf '\n将把 %s 更新为 %s。\n' "$SCRIPT_VERSION" "$remote_version"
    printf '会先备份当前脚本；你的反代配置、证书、目录登记和运行中的服务不会被修改。\n'
    printf '更新成功后脚本会退出，请重新运行。\n确认更新？[y/N，回车取消]：\n'
    IFS= read -r answer || { printf '输入结束，已取消更新。\n'; return 0; }
    case "${answer,,}" in y|yes) ;; *) printf '已取消更新，当前脚本保持不变。\n'; return 0 ;; esac
    lock=$target.update.lock
    if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then (set -o noclobber; : > "$lock") 2>/dev/null || :; fi
    certificate_safe_file "$lock" && [ "$(stat -c %u -- "$lock")" = "$EUID" ] || {
        certificate_error '更新锁不可安全使用，当前脚本保持不变。'; return 1;
    }
    exec {lock_fd}< "$lock" || return 1
    flock -x -w 10 "$lock_fd" || { certificate_error '另一个更新正在进行，请稍后重试。'; return 1; }
    certificate_safe_file "$target" || return 1
    current_identity=$(stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$target") || return 1
    if [ "$original_identity" != "$current_identity" ] || [ "$original_hash" != "$(sha256sum -- "$target")" ]; then
        certificate_error '等待期间脚本被其他操作改动，未覆盖；请重新运行后再更新。'; return 1
    fi
    stage=$(mktemp "$directory/.easy-caddy-update.XXXXXX") || return 1
    cp -- "$work/candidate.sh" "$stage" && chmod --reference="$target" -- "$stage" &&
        chown --reference="$target" -- "$stage" || { certificate_error '新版暂存失败，当前脚本保持不变。'; return 1; }
    # ecaddy 在 PATH 目录里，备份不能留在旁边变成一个可执行命令
    local backup_base=$target
    if [ -n "${ECADDY_BIN:-}" ] && [ "$target" = "$ECADDY_BIN" ]; then
        mkdir -p -m 700 -- "$CERT_WORKER_INSTALL_DIR/backups" || return 1
        backup_base=$CERT_WORKER_INSTALL_DIR/backups/ecaddy
    fi
    backup=$(mktemp "$backup_base.backup.$SCRIPT_VERSION.$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") || return 1
    if ! cp -p -- "$target" "$backup" || ! cmp -s -- "$target" "$backup"; then
        certificate_error "备份没有完成，未替换脚本；请检查：$backup"; return 1
    fi
    if ! certificate_safe_file "$target" || [ "$original_identity" != "$(stat -c '%d:%i:%u:%g:%a:%s:%y:%z' -- "$target")" ] ||
        [ "$original_hash" != "$(sha256sum -- "$target")" ]; then
        certificate_error "脚本又发生了变动，未覆盖；备份：$backup"; return 1
    fi
    if ! mv -fT -- "$stage" "$target"; then
        certificate_error "替换失败，原脚本保留；备份：$backup"; return 1
    fi
    stage=''
    if [ -n "${ECADDY_BIN:-}" ] && [ "$target" = "$ECADDY_BIN" ]; then
        printf '\n更新成功：%s → %s。\n备份：%s\n请重新运行：ecaddy\n' "$SCRIPT_VERSION" "$remote_version" "$backup"
    else
        printf '\n更新成功：%s → %s。\n备份：%s\n请重新运行：bash "%s"\n' "$SCRIPT_VERSION" "$remote_version" "$backup" "$target"
        [ ! -x "${ECADDY_BIN:-/nonexistent}" ] || printf '已安装的 ecaddy 会在下次以 root 运行新脚本时自动更新。\n'
    fi
    certificate_worker_refresh "$target" "$remote_version"
    return 10
)

#--------------------------------------------
# ecaddy 命令
#   安装：交互菜单或命令行以 root 运行本脚本时，把脚本复制为 $ECADDY_BIN
#   （不存在、或已有的是本项目的旧版本时才写入；不会覆盖别的同名程序）
#--------------------------------------------
ecaddy_ensure_installed() {
    local source target=${ECADDY_BIN:-} current newer
    [ -n "$target" ] && [ "$EUID" = 0 ] || return 0
    source=$(realpath -e -- "${BASH_SOURCE[0]}" 2>/dev/null) || return 0
    [ -f "$source" ] && [ ! -L "${BASH_SOURCE[0]}" ] || return 0
    case "$source" in "$CERT_WORKER_INSTALL_DIR"/*) return 0 ;; esac
    [ "$source" != "$(realpath -m -- "$target")" ] || return 0
    if [ -e "$target" ] || [ -L "$target" ]; then
        [ -f "$target" ] && [ ! -L "$target" ] && grep -Fxq '# EASY_CADDY_SCRIPT_ID=duya07/easy_Caddy' "$target" 2>/dev/null || return 0
        current=$(script_version_from_file "$target") || current=0.0.0
        newer=$(script_version_compare "$current" "$SCRIPT_VERSION") || return 0
        [ "$newer" = -1 ] || return 0
    fi
    certificate_controlled_path "$(dirname -- "$target")" >/dev/null 2>&1 || return 0
    if install -m 755 -o root -g root -- "$source" "$target.tmp.$$" 2>/dev/null && mv -fT -- "$target.tmp.$$" "$target"; then
        printf '已安装命令 ecaddy（%s），以后可直接运行 ecaddy -h 查看用法。\n' "$target" >&2
    else
        rm -f -- "$target.tmp.$$"
    fi
    return 0
}

# certificate_worker_refresh [来源脚本] [来源版本]：把后台任务用的脚本快照换成新版
# 只替换已存在、root 所有、属于本项目且版本更低的快照；不创建，不改 unit，不重启任何东西。
# 失败只警告，不影响主操作。
certificate_worker_refresh() {
    local source=${1:-${BASH_SOURCE[0]}} version=${2:-$SCRIPT_VERSION} current stage=''
    local worker=$CERT_WORKER_INSTALL_DIR/easyCaddy.sh
    [ "$EUID" = 0 ] && [ -e "$worker" ] || return 0
    dependency_safe_record "$worker" && grep -Fxq '# EASY_CADDY_SCRIPT_ID=duya07/easy_Caddy' "$worker" || return 0
    current=$(script_version_from_file "$worker") || current=0.0.0
    [ "$(script_version_compare "$current" "$version")" = -1 ] || return 0
    if certificate_controlled_path "$CERT_WORKER_INSTALL_DIR" >/dev/null 2>&1 &&
        stage=$(mktemp "$CERT_WORKER_INSTALL_DIR/.easyCaddy.XXXXXX" 2>/dev/null) &&
        cat -- "$source" 2>/dev/null > "$stage" && chmod 700 -- "$stage" &&
        [ "$(script_version_from_file "$stage")" = "$version" ] && cmp -s -- "$source" "$stage" &&
        mv -fT -- "$stage" "$worker" 2>/dev/null; then
        return 0
    fi
    [ -z "$stage" ] || rm -f -- "$stage"
    ui_warn '后台证书任务没能更新到新版，仍按旧版运行。' >&2
    return 0
}

ecaddy_help() {
    local topic=${1:-}
    case "$topic" in
    add)
        cat <<'EOF'
用法：ecaddy add <你的域名> <后端>

添加反向代理：访问者打开 https://<你的域名> 时，Caddy 把请求转给 <后端>，
并自动为 <你的域名> 申请、续签 HTTPS 证书。

  <你的域名>  访问者在浏览器里输入的地址，必须已解析到这台服务器。
              只写域名本身：app.example.com
              不带 http://、端口或路径。
  <后端>      真正提供内容的服务，也就是被反代的目标：
                3000                     本机端口 → http://127.0.0.1:3000
                localhost:3000           同上
                192.168.1.10:8080        其他机器，未写协议按 http
                http://192.168.1.10:8080
                https://example.org      其他网站，用 HTTPS 连接
              不能带路径或参数（例如 https://example.org/app），这是 Caddy 的限制。

  该域名之前用 “ecaddy cert add” 单独申请过证书时，会直接沿用那张证书。
  该域名已经有反代时会报错，请改用 ecaddy edit。

示例：
  ecaddy add app.example.com 3000
  ecaddy add nas.example.com 192.168.1.10:5000
  ecaddy add mirror.example.com https://example.org
EOF
        ;;
    edit)
        cat <<'EOF'
用法：ecaddy edit <你的域名> <新后端>

只更换后端地址，证书和续签设置保持不变。<新后端> 的写法同 ecaddy add -h。

示例：
  ecaddy edit app.example.com 3001
EOF
        ;;
    static)
        cat <<'EOF'
用法：ecaddy static <你的域名> <目录>
打开这个目录里的文件。已经添加过就更换目录。
不显示文件列表。隐藏文件（如 .env）不公开，/.well-known/ 下除外。
例：ecaddy static www.example.com /var/www/site
EOF
        ;;
    redirect)
        cat <<'EOF'
用法：ecaddy redirect <你的域名> <网址>
访问这个域名时跳到别的网址。已经添加过就更换网址。
网址只写到域名时，会保留访问的路径；写了路径，就都跳到那个地址。
例：ecaddy redirect old.example.com https://new.example.com
EOF
        ;;
    adopt)
        cat <<'EOF'
用法：ecaddy adopt [你的域名]
把 Caddyfile 里手写的反代交给脚本管理，之后可以改后端、设密码、删除。
不写域名时，只列出哪些能接管，不会改动。
EOF
        ;;
    rm)
        cat <<'EOF'
用法：ecaddy rm <你的域名> [--keep-cert | --delete-cert] [-y]

删除反代、静态网站或跳转。
  --keep-cert    保留证书。设过续签的转为“仅证书”站点，沿用原设置。
                 没设过续签的域名只保留证书文件，不再续签。
  --delete-cert  同时删除证书，无法撤销。已复制的文件会保留。
  -y, --yes      不再询问确认。
  不指定证书选项时会询问。加 -y 跳过询问，默认按 --keep-cert 处理。
  即使只删除站点，站点里的手写配置也会一起删除。

示例：
  ecaddy rm app.example.com
  ecaddy rm old.example.com --delete-cert -y
EOF
        ;;
    logs|log)
        cat <<'EOF'
用法：ecaddy logs [-n 行数] [-f]

查看 Caddy 服务日志（journalctl -u caddy）。
  -n 行数   显示最近多少行，默认 200
  -f        持续显示新日志，按 Ctrl+C 退出

证书申请失败时，日志里通常能看到原因（DNS 未解析、80/443 端口不通等）。
单个域名的证书申请/复制记录请用：ecaddy cert log <域名>
EOF
        ;;
    ls|list)
        cat <<'EOF'
用法：ecaddy ls

列出脚本添加的反代（含后端是否可用）、静态网站和跳转、只申请了证书的域名，
以及 Caddyfile 里手写的反代（只显示，不会改动）。
EOF
        ;;
    cert)
        cat <<'EOF'
用法：ecaddy cert <子命令> [参数]

给反代过的域名 Caddy 会自动申请和续签证书，一般不用手动处理。
下面的命令用于“只要证书”“删掉申请错的证书”“把证书复制给其他程序”等情况。

  ls                       证书列表：有效期、续签方式、复制状态
  add <域名> [--days N | --no-renew]
                           只申请证书，不配置反代。
                           --days N    计划提前 N 天续签（1-365，默认 30）
                           --no-renew  只签发一次，之后改用固定证书、不再续签
                           前提：域名指向这台服务器，公网能访问 80 或 443 端口。
  rm <域名> [-y]           删除证书：占位站点、续签设置、复制登记，以及
                           Caddy 里的证书和固定副本都会删除。已复制的文件会保留。
                           还有反代在用时，需要先删反代（或 ecaddy rm <域名> --delete-cert）。
  renew <域名> --days N    开启自动续签，计划提前 N 天续签
  renew <域名> --off       关闭自动续签（改用固定证书）
  wait <域名>              留在终端等待证书签发结果（仅终端交互时）
  dir <父目录>             设置复制目录：证书会复制到 <父目录>/<域名>/fullchain.pem、privkey.pem
  copy <域名>              开启自动复制，非交互运行时须先设复制目录
  uncopy <域名>            停止自动复制（已复制出去的文件保留）
  sync [域名]              立即复制一次（不写域名则复制所有已开启的域名）
  log <域名>               查看该域名的申请/复制记录
  info                     技术详情：证书路径与原始字段

注意：Let’s Encrypt 对同一域名 7 天内最多签发 5 次，不要反复删除重申。

示例：
  ecaddy cert add mail.example.com
  ecaddy cert rm typo.exmaple.com
  ecaddy cert dir /root/cert && ecaddy cert copy mail.example.com
EOF
        ;;
    info)
        cat <<'EOF'
用法：ecaddy info <你的域名>
查看一个站点的后端（或目录、网址）、密码、证书和复制状态。
EOF
        ;;
    auth)
        cat <<'EOF'
用法：ecaddy auth <你的域名> [--user <用户名>] [--off]
给网站加访问密码：打开时要先输入用户名和密码。
  --user <用户名>   直接指定用户名
  --off             取消访问密码，允许直接访问
脚本里使用时，从标准输入读一行作为密码，并且必须写 --user：
  ecaddy auth app.example.com --user me < 密码文件
EOF
        ;;
    undo)
        cat <<'EOF'
用法：ecaddy undo [-y]
只撤销上次站点或密码改动（含接管）。连证书一起删或后来改过配置，就无法撤销。
EOF
        ;;
    doctor)
        cat <<'EOF'
用法：ecaddy doctor
检查 Caddy、反代、证书和后台任务有没有问题，并说明怎么处理。只检查，不改动任何东西。
发现问题返回 1，否则返回 0。没检查的项目不计入问题。
EOF
        ;;
    backup)
        cat <<'EOF'
用法：ecaddy backup [文件]
备份配置和设置，可能含密码或私钥，请勿外传。不含证书库，恢复后按需重新申请证书。
EOF
        ;;
    restore)
        cat <<'EOF'
用法：ecaddy restore <备份文件> [-y]
仅恢复自己的备份。先备份当前配置，再替换为备份中的配置。失败时尝试还原。
EOF
        ;;
    status)
        cat <<'EOF'
用法：ecaddy status
查看 Caddy 是否在运行，以及最近几行日志。
EOF
        ;;
    restart)
        cat <<'EOF'
用法：ecaddy restart
重启 Caddy，所有站点会中断 1-2 秒。只是改了配置时用 ecaddy reload，不会中断。
EOF
        ;;
    reload)
        cat <<'EOF'
用法：ecaddy reload
重新加载 Caddyfile，站点不中断。配置有错时继续使用旧配置。
EOF
        ;;
    check)
        cat <<'EOF'
用法：ecaddy check
检查 Caddyfile 有没有写错，不会生效，也不会改动文件。
EOF
        ;;
    caddyfile|config)
        cat <<'EOF'
用法：ecaddy caddyfile
用编辑器修改 Caddyfile。保存后先检查，通过才生效；没通过时原配置不变。
默认用 nano，没有则用 vi；想换编辑器：EDITOR=vim ecaddy caddyfile
EOF
        ;;
    install)
        cat <<'EOF'
用法：ecaddy install
从 Caddy 官方软件源安装 Caddy。已经安装时只显示版本。
EOF
        ;;
    update)
        cat <<'EOF'
用法：ecaddy update [--check]
更新这个脚本，不影响反代、证书和 Caddy 本身。更新前会备份旧脚本。
  --check   只检查有没有新版本
EOF
        ;;
    version)
        cat <<'EOF'
用法：ecaddy version
显示脚本版本。
EOF
        ;;
    *)
        cat <<EOF
ecaddy —— Caddy 反向代理与证书管理（easy_Caddy $SCRIPT_VERSION）

用法：
  ecaddy                         打开交互菜单
  ecaddy <命令> [参数] [选项]
  ecaddy <命令> -h               查看某个命令的详细说明

反向代理（访问 https://你的域名 → 转给后端）：
  add <你的域名> <后端>          添加反代，例如：ecaddy add app.example.com 3000
  edit <你的域名> <新后端>       只换后端，证书不变
  rm <你的域名>                  删除反代、静态网站或跳转（可选保留或删除证书）
  ls                             列出所有站点及后端状态
  info <你的域名>                查看一个站点的后端（或目录、网址）、密码、证书和复制状态
  adopt [你的域名]               把 Caddyfile 里手写的反代交给脚本管理；不写域名时只列出
  auth <你的域名>                给网站加访问密码，或用 --off 取消
  undo                           撤销上次站点或密码改动，连证书一起删的除外

静态网站和跳转：
  static <你的域名> <目录>       打开这个目录里的文件；已经添加过就更换目录
  redirect <你的域名> <网址>     访问时跳到这个网址；已经添加过就更换网址

  <你的域名>  访客输入的域名，须指向这台服务器，不带 http:// 和端口
  <后端>      被反代的服务：3000（本机端口）、192.168.1.10:8080、https://example.org

证书（Caddy 会为反代的域名自动申请和续签）：
  cert ls                        证书列表
  cert add <域名>                只申请证书，不配置反代
  cert rm <域名>                 删除证书（申请错了或不再需要）
  cert renew <域名> --days N|--off   修改自动续签
  cert -h                        更多：等待签发、复制给其他程序、日志

Caddy 服务：
  status                         服务状态
  restart                        重启（所有站点会中断 1-2 秒）
  reload                         重新加载配置（不中断）
  check                          校验 Caddyfile，不生效
  logs [-n 行数] [-f]            服务日志；-f 持续跟随
  caddyfile                      用编辑器修改 Caddyfile（先校验再生效）

安装与维护：
  doctor                         体检：只检查，不改动，告诉你哪里有问题
  backup [文件]                  备份配置，不含 Caddy 证书库，可能含私钥
  restore <备份文件>             从备份恢复，失败时尝试还原
  install                        安装 Caddy（官方 APT 源）
  update [--check]               更新本脚本；--check 只检查不更新
  version                        显示版本

通用选项：
  -y, --yes                      跳过确认（用于脚本/自动化）
  -h, --help                     显示帮助

退出码：0 成功；1 操作失败；2 命令或参数写错。
除 help/version 外都需要 root：sudo ecaddy ...
文件：Caddyfile $CADDYFILE，反代登记 $PROXY_CONFIG_FILE
EOF
        ;;
    esac
}

# ecaddy_suggest <前缀> <输入> <候选…>：编辑距离不超过 2 时提示最接近的一个（并列取靠前的），只提示不执行
ecaddy_suggest() {
    local prefix=$1 input=$2 best='' limit=3 word i j cost value
    local -a previous current
    shift 2
    [ "${#input}" -le 20 ] || return 0
    [ "${#input}" -ge "$limit" ] || limit=${#input}
    for word in "$@"; do
        previous=()
        for ((j = 0; j <= ${#word}; j++)); do previous[j]=$j; done
        for ((i = 1; i <= ${#input}; i++)); do
            current=("$i")
            for ((j = 1; j <= ${#word}; j++)); do
                cost=1; [ "${input:i-1:1}" != "${word:j-1:1}" ] || cost=0
                value=$((previous[j-1] + cost))
                [ $((previous[j] + 1)) -ge "$value" ] || value=$((previous[j] + 1))
                [ $((current[j-1] + 1)) -ge "$value" ] || value=$((current[j-1] + 1))
                current[j]=$value
            done
            previous=("${current[@]}")
        done
        if [ "${previous[${#word}]}" -lt "$limit" ]; then best=$word; limit=${previous[${#word}]}; fi
    done
    [ -z "$best" ] || printf '你是不是想用：ecaddy %s%s\n' "$prefix" "$best" >&2
}

# ecaddy_usage_error <命令> <说明>
ecaddy_usage_error() {
    certificate_error "$2"
    printf '运行 ecaddy %s-h 查看用法。\n' "${1:+$1 }" >&2
    return 2
}

ecaddy_need_root() {
    [ "$EUID" = 0 ] && return 0
    certificate_error '这个操作需要 root 权限，请用 sudo ecaddy ...'
    return 1
}

ecaddy_need_caddy() {
    check_caddy_installed && return 0
    certificate_error '还没有安装 Caddy，请先运行：sudo ecaddy install'
    return 1
}

# ecaddy_domain_arg <命令> <输入>：整理域名，失败时给出原因
ecaddy_domain_arg() {
    local out what=后端
    [ -n "${2:-}" ] || { ecaddy_usage_error "$1" '缺少域名。'; return 2; }
    if ! out=$(proxy_normalize_domain "$2"); then
        out=${out#错误：}
        # 交互向导里的“下一步”在命令行中是第二个参数
        case "$1" in
            add|edit) ;;
            static) what=目录 ;;
            redirect) what=网址 ;;
            *) out=${out/，后端端口在下一步填/} ;;
        esac
        out=${out//后端端口在下一步填/${what}写在第二个参数，顺序是：ecaddy $1 <你的域名> <$what>}
        certificate_error "$out"; return 1
    fi
    printf '%s\n' "$out"
}

ecaddy_cli() {
    local command=$1 yes=no cert_mode='' arg domain backend days='' renew=on lines=200 follow=no rc message
    local -a args=()
    shift
    # 通用选项可以出现在任何位置
    for arg in "$@"; do
        case "$arg" in
            -h|--help) ecaddy_help "$command"; return 0 ;;
        esac
    done
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -y|--yes) yes=yes ;;
            --keep-cert) cert_mode=keep ;;
            --delete-cert) cert_mode=delete ;;
            --) shift; args+=("$@"); break ;;
            *) args+=("$1") ;;
        esac
        shift
    done
    case "$command" in
        help) ecaddy_help "${args[0]:-}"; return 0 ;;
        version) printf 'easy_Caddy %s\n' "$SCRIPT_VERSION"; return 0 ;;
    esac
    ecaddy_need_root || return 1
    case "$command" in
        add|edit)
            [ "${#args[@]}" = 2 ] || { ecaddy_usage_error "$command" "需要两个参数：<你的域名> <后端>。"; return 2; }
            ecaddy_need_caddy || return 1
            domain=$(ecaddy_domain_arg "$command" "${args[0]}") || return $?
            backend=$(proxy_normalize_upstream "${args[1]}") || { certificate_error "${backend#错误：}"; return 1; }
            if [ "$command" = add ]; then
                if proxy_registry_upstream "$domain" >/dev/null; then
                    certificate_error "$domain 已经有反代了，换后端请用：ecaddy edit $domain ${args[1]}"; return 1
                fi
                apply_reverse_proxy "$domain" "$backend" || return 1
                printf '证书由 Caddy 自动申请；查看进度：ecaddy cert ls\n'
            else
                site_known "$domain"
                case "$SITE_KIND:$SITE_HINT" in
                    proxy:*|none:*) ;;
                    *:redirect) certificate_error "$domain 是跳转，请用：ecaddy redirect $domain <网址>"; return 1 ;;
                    *) certificate_error "$domain 是静态网站，请用：ecaddy static $domain <目录>"; return 1 ;;
                esac
                proxy_registry_upstream "$domain" >/dev/null || { certificate_error "$domain 还没有反代，添加请用：ecaddy add"; return 1; }
                ! proxy_site_missing "$domain" || ui_warn "$PROXY_SITE_ADD_AGAIN"
                apply_reverse_proxy "$domain" "$backend" replace
            fi ;;
        adopt)
            [ "${#args[@]}" -le 1 ] || { ecaddy_usage_error adopt '最多一个参数：[你的域名]。'; return 2; }
            ecaddy_need_caddy || return 1
            if [ "${#args[@]}" = 0 ]; then adopt_list; return 0; fi
            domain=$(ecaddy_domain_arg adopt "${args[0]}") || return $?
            adopt_site "$domain" "$yes" ;;
        static|redirect)
            arg=目录; [ "$command" = static ] || arg=网址
            [ "${#args[@]}" = 2 ] || { ecaddy_usage_error "$command" "需要两个参数：<你的域名> <$arg>。"; return 2; }
            ecaddy_need_caddy || return 1
            domain=$(ecaddy_domain_arg "$command" "${args[0]}") || return $?
            site_command "$command" "$domain" "${args[1]}" ;;
        rm|del|delete|remove)
            [ "${#args[@]}" = 1 ] || { ecaddy_usage_error rm '需要一个参数：<你的域名>。'; return 2; }
            domain=$(ecaddy_domain_arg rm "${args[0]}") || return $?
            if [ "$yes" = yes ]; then delete_reverse_proxy "$domain" yes "$cert_mode"
            else delete_reverse_proxy "$domain" ask "$cert_mode"; fi ;;
        ls|list)
            [ "${#args[@]}" = 0 ] || { ecaddy_usage_error ls 'ls 不需要参数。'; return 2; }
            show_reverse_proxies ;;
        info)
            [ "${#args[@]}" = 1 ] || { ecaddy_usage_error info '需要一个参数：<你的域名>。'; return 2; }
            domain=$(ecaddy_domain_arg info "${args[0]}") || return $?
            site_known "$domain" || { certificate_error "没有找到这个站点：$domain"; return 1; }
            proxy_site_summary "$domain" ;;
        auth)
            local user='' off=no
            domain=$(ecaddy_domain_arg auth "${args[0]:-}") || return $?
            set -- "${args[@]:1}"
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    --user) user=${2:-}; [ -n "$user" ] || { ecaddy_usage_error auth '--user 后面要跟用户名。'; return 2; }; shift ;;
                    --user=*) user=${1#--user=}; [ -n "$user" ] || { ecaddy_usage_error auth '--user 后面要跟用户名。'; return 2; } ;;
                    --off) off=yes ;;
                    *) ecaddy_usage_error auth "未知参数：$1"; return 2 ;;
                esac
                shift
            done
            [ "$off" = no ] || [ -z "$user" ] || { ecaddy_usage_error auth '--user 和 --off 不能一起用。'; return 2; }
            if [ "$off" = no ] && ! ui_interactive; then
                [ -n "$user" ] || { ecaddy_usage_error auth '不在终端里运行时，必须写 --user。'; return 2; }
                # 标准输入是终端而输出不是：提示看不见，直接读又会把密码显示出来
                [ ! -t 0 ] || { ecaddy_usage_error auth '请在终端里直接运行，或从标准输入传入密码。'; return 2; }
            fi
            ecaddy_need_caddy || return 1
            site_known "$domain" || { certificate_error "没有找到这个站点：$domain"; return 1; }
            if [ "$off" = yes ]; then proxy_auth_off "$domain"
            elif [ -n "$user" ]; then
                if arg=$(proxy_auth_user_problem "$user"); then certificate_error "$arg"; return 1; fi
                proxy_auth_read "$domain"
                proxy_auth_editable "$domain" || return 1
                proxy_auth_set "$domain" "$user"
            else
                proxy_auth_menu "$domain"; rc=$?
                [ "$rc" != 3 ] || rc=0
                return "$rc"
            fi ;;
        undo)
            [ "${#args[@]}" = 0 ] || { ecaddy_usage_error undo 'undo 不需要参数。'; return 2; }
            [ "$yes" = yes ] || ui_interactive || { ecaddy_usage_error undo '不在终端里运行时，需要加 -y。'; return 2; }
            ecaddy_need_caddy || return 1
            undo_last "$yes" ;;
        doctor)
            [ "${#args[@]}" = 0 ] || { ecaddy_usage_error doctor 'doctor 不需要参数。'; return 2; }
            doctor ;;
        backup)
            [ "${#args[@]}" -le 1 ] || { ecaddy_usage_error backup '最多一个参数：[文件]。'; return 2; }
            backup_now "${args[0]:-}" ;;
        restore)
            [ "${#args[@]}" = 1 ] || { ecaddy_usage_error restore '需要一个参数：<备份文件>。'; return 2; }
            [ "$yes" = yes ] || ui_interactive || { ecaddy_usage_error restore '不在终端里运行时，需要加 -y。'; return 2; }
            restore_from "${args[0]}" "$yes" ;;
        cert)
            local sub=${args[0]:-}
            args=("${args[@]:1}")
            case "$sub" in
                ''|ls|list) list_certificates ;;
                add|request)
                    domain=$(ecaddy_domain_arg cert "${args[0]:-}") || return $?
                    ecaddy_need_caddy || return 1
                    set -- "${args[@]:1}"
                    while [ "$#" -gt 0 ]; do
                        case "$1" in
                            --days) days=${2:-}; shift ;;
                            --days=*) days=${1#--days=} ;;
                            --no-renew) renew=off ;;
                            *) ecaddy_usage_error cert "未知参数：$1"; return 2 ;;
                        esac
                        shift
                    done
                    if [ "$renew" = off ]; then days=0; else days=${days:-30}; fi
                    certificate_request "$domain" "$renew" "$days" || return 1
                    printf '查看签发进度：ecaddy cert ls 或 ecaddy cert wait %s\n' "$domain" ;;
                rm|del|delete|remove)
                    domain=$(ecaddy_domain_arg cert "${args[0]:-}") || return $?
                    [ "${#args[@]}" = 1 ] || { ecaddy_usage_error cert '用法：ecaddy cert rm <域名> [-y]'; return 2; }
                    if [ "$yes" = yes ]; then certificate_remove "$domain" yes; else certificate_remove "$domain" ask; fi ;;
                renew)
                    domain=$(ecaddy_domain_arg cert "${args[0]:-}") || return $?
                    case "${args[1]:-}" in
                        --off) certificate_automation_set "$domain" off 0 ;;
                        --days) certificate_automation_set "$domain" on "${args[2]:-}" ;;
                        --days=*) certificate_automation_set "$domain" on "${args[1]#--days=}" ;;
                        *) ecaddy_usage_error cert '用法：ecaddy cert renew <域名> --days N 或 --off'; return 2 ;;
                    esac ;;
                wait)
                    domain=$(ecaddy_domain_arg cert "${args[0]:-}") || return $?
                    if ! ui_interactive; then certificate_error 'cert wait 需要在终端里交互运行；脚本里请用 ecaddy cert ls 查看状态。'; return 1; fi
                    certificate_watch_domain "$domain" ;;
                dir)
                    [ -n "${args[0]:-}" ] || { ecaddy_usage_error cert '用法：ecaddy cert dir <父目录>'; return 2; }
                    local path
                    path=$(certificate_normalize_destination_input "${args[0]}") &&
                        path=$(certificate_validate_destination "$path") || return 1
                    set_certificate_export_directory "$path" &&
                        printf '复制目录已设置：%s（每个域名一个子目录）\n' "$path" ;;
                copy)
                    domain=$(ecaddy_domain_arg cert "${args[0]:-}") || return $?
                    if ui_interactive; then certificate_copy_enable "$domain" yes
                    else certificate_copy_enable "$domain" no; fi ;;
                uncopy)
                    domain=$(ecaddy_domain_arg cert "${args[0]:-}") || return $?
                    certificate_copy_cancel "$domain" ;;
                sync) sync_certificates "${args[0]:-}" ;;
                log|logs)
                    domain=$(ecaddy_domain_arg cert "${args[0]:-}") || return $?
                    certificate_show_logs "$domain" ;;
                info) certificate_technical_details ;;
                *) ecaddy_usage_error cert "未知的证书子命令：$sub"
                    ecaddy_suggest 'cert ' "$sub" ls add rm renew wait dir copy uncopy sync log info
                    return 2 ;;
            esac ;;
        status) show_caddy_status ;;
        restart) ecaddy_need_caddy && restart_caddy ;;
        reload)
            ecaddy_need_caddy || return 1
            if sudo systemctl reload caddy; then printf 'Caddy 已重新加载配置。\n'
            else certificate_error '重新加载失败，可运行 ecaddy check 查看配置问题，或 ecaddy logs 查看日志。'; return 1; fi ;;
        check)
            ecaddy_need_caddy || return 1
            message=$(caddy_check_config_full "$CADDYFILE"); rc=$?
            case "$rc" in
                0) ui_ok 'Caddyfile 没有写错。' ;;
                2) ui_warn '写法没有错，但有些设置只有 Caddy 加载时才知道对不对。' ;;
                *) printf 'Caddyfile 有错误。具体原因：\n%s\n' "$message" | caddy_hide_hashes >&2; return 1 ;;
            esac ;;
        logs|log)
            set -- "${args[@]}"
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    -f|--follow) follow=yes ;;
                    -n) lines=${2:-}; shift ;;
                    -n*) lines=${1#-n} ;;
                    *) ecaddy_usage_error logs "未知参数：$1"; return 2 ;;
                esac
                shift
            done
            [[ "$lines" =~ ^[1-9][0-9]{0,5}$ ]] || { ecaddy_usage_error logs '-n 后面要跟正整数。'; return 2; }
            if [ "$follow" = yes ]; then journalctl -u caddy --no-pager -n "$lines" -f
            else journalctl -u caddy --no-pager -n "$lines"; fi ;;
        caddyfile|config) ecaddy_need_caddy && manual_edit_caddyfile ;;
        install)
            if check_caddy_installed; then printf 'Caddy 已安装：%s\n' "$(caddy version 2>/dev/null | head -n 1)"
            else install_caddy; fi ;;
        update)
            case "${args[0]:-}" in
                --check) script_update check ;;
                '') script_update apply; rc=$?; [ "$rc" != 10 ] || rc=0; return "$rc" ;;
                *) ecaddy_usage_error update "未知参数：${args[0]}"; return 2 ;;
            esac ;;
        *)
            certificate_error "未知命令：$command"
            ecaddy_suggest '' "$command" add edit rm ls info auth undo doctor backup restore cert status restart reload check logs caddyfile install update version help static redirect adopt
            printf '运行 ecaddy -h 查看全部命令。\n' >&2
            return 2 ;;
    esac
}

#--------------------------------------------
# 体检：只读，不写任何文件，也不启动、重启或修改什么。拿不准的一律说“没有检查”
#--------------------------------------------
doctor_good() { ui_ok "$1"; }
doctor_bad() { DOCTOR_COUNT=$((DOCTOR_COUNT+1)); ui_warn "$1"; ui_sub "处理：$2"; }
doctor_skip() { _ui_block 90 '  ' '— ' "没有检查：$1"; }

# doctor_each <函数> <参数…>：每个参数跑一次，最多 32 个同时跑，按顺序各输出一行；不用临时文件
doctor_each() {
    local run=$1 item fd line
    local -a batch fds
    shift
    while [ "$#" -gt 0 ]; do
        batch=("${@:1:32}") fds=(); shift "${#batch[@]}"
        for item in "${batch[@]}"; do exec {fd}< <("$run" "$item" 2>/dev/null); fds+=("$fd"); done
        for fd in "${fds[@]}"; do
            line=''; IFS= read -r line <&"$fd"; exec {fd}<&-
            printf '%s\n' "$line"
        done
    done
}

# doctor_active <单元>：yes、no，查不了时为空
doctor_active() {
    command -v systemctl >/dev/null 2>&1 || return 0
    case "$(timeout 5 systemctl is-active "$1" 2>/dev/null)" in
        active|reloading) printf yes ;;
        inactive|failed) printf no ;;
    esac
}

# 有解析 yes，明确没有 no，查询超时或查不了为空。hosts 不受本机有没有 IPv6 地址影响
doctor_probe_dns() {
    [[ ! "$1" =~ ^[0-9.]+$ && "$1" != \[* ]] || { printf 'yes\n'; return; }
    timeout 3 getent hosts "$1" >/dev/null
    case "$?" in 0) printf 'yes\n' ;; 2) printf 'no\n' ;; esac
}

doctor_probe_backend() { proxy_backend_status "$1"; }

# doctor_probe_cert <域名>：ok、none、soon <天>、off <天>，其他情况为空
doctor_probe_cert() {
    local domain=$1 cert times expires=0 starts=0 end begin left limit rule code
    local -a choices=()
    cert=$(certificate_select_pair "$DOCTOR_ROOT" "$domain"); code=$?
    if [ "$code" = 0 ]; then
        times=$(certificate_pair_valid "$cert" "${cert%.crt}.key" "$domain") || return
        read -r expires starts <<< "$times"
    elif [ "$code" = 2 ]; then
        nul_records_read choices certificate_candidates "$DOCTOR_ROOT" "$domain" || return
        [ "${#choices[@]}" -gt 0 ] || { printf 'none\n'; return; }
        for cert in "${choices[@]}"; do
            times=$(certificate_pair_valid "$cert" "${cert%.crt}.key" "$domain" 1) || continue
            read -r end begin <<< "$times"
            if [ "$end" -gt "$expires" ]; then expires=$end; starts=$begin; fi
        done
        # 没有一份能读，或者是还没生效
        [ "$expires" -gt 0 ] && [ "$expires" -le "$(date +%s)" ] || return
    else return; fi
    left=$((expires - $(date +%s))); [ "$left" -ge 0 ] || left=0
    # 有效期本来就短的证书，或者用户要求到期前几天才续，都不能按 7 天算
    limit=$((7 * 86400)); [ $(((expires - starts) / 6)) -ge "$limit" ] || limit=$(((expires - starts) / 6))
    rule=$(certificate_automation_read "$domain"); code=$?
    [ "$code" = 0 ] || [ "$code" = 2 ] || return
    if [[ "$rule" == on\ * ]]; then
        rule=${rule#on }; rule=$((10#${rule%% *} * 43200))
        [ "$rule" -ge "$limit" ] || limit=$rule
    fi
    if [ "$left" -gt "$limit" ]; then printf 'ok\n'
    elif [[ "$rule" == off\ * ]]; then printf 'off %s\n' "$((left / 86400))"
    else printf 'soon %s\n' "$((left / 86400))"; fi
}

# doctor_port <端口> <ss 输出>：caddy、free、busy <程序>、other
doctor_port() {
    awk -v port="$1" '
        {
            count=split($4, part, ":")
            if (part[count] != port) next
            seen=1; address=substr($4, 1, length($4) - length(port) - 1)
            if (index($0, "\"caddy\",pid=")) caddy=1
            else if ((address == "0.0.0.0" || address == "[::]" || address == "*") && match($0, /\(\("[^"]+"/))
                name=substr($0, RSTART + 3, RLENGTH - 4)
        }
        END {print (caddy ? "caddy" : !seen ? "free" : name != "" ? "busy " name : "other")}' <<< "$2"
}

doctor_check_registry() {
    local domain code unknown=0 clean=yes list=' ' twice=' '
    if [ -L "$PROXY_CONFIG_FILE" ] || { [ -e "$PROXY_CONFIG_FILE" ] && [ ! -r "$PROXY_CONFIG_FILE" ]; }; then
        doctor_skip "反代登记（读不了 $PROXY_CONFIG_FILE）"; return
    fi
    while IFS= read -r domain; do
        domain=${domain,,}; domain=${domain%.}
        if [[ "$list" == *" $domain "* ]]; then
            [[ "$twice" == *" $domain "* ]] || doctor_bad "$domain 登记了两次" "手动编辑 $PROXY_CONFIG_FILE，只留一行"
            twice+="$domain "; clean=no; continue
        fi
        list+="$domain "
        DOCTOR_DOMAINS+=("$domain"); DOCTOR_UPSTREAMS+=("$(proxy_registry_upstream "$domain")")
        [ -f "$CADDYFILE" ] || { unknown=$((unknown+1)); continue; }
        caddy_site_span "$CADDYFILE" "$domain" check 2>/dev/null; code=$?
        if [ "$code" = 0 ]; then
            doctor_bad "$domain 在登记里，但 Caddyfile 里没有" "ecaddy rm $domain 清掉登记，或 ecaddy edit 重新加上"
            clean=no; DOCTOR_ABSENT+="$domain "
        elif [ "$code" != 10 ]; then unknown=$((unknown+1)); fi
    done < <(proxy_registry_domains)
    if [ "$unknown" -gt 0 ]; then doctor_skip "$unknown 个反代的登记和配置是否一致（Caddyfile 里的写法，脚本认不出来）"
    elif [ "$clean" = yes ]; then doctor_good "反代登记和配置一致（${#DOCTOR_DOMAINS[@]} 个）"; fi
}

# 静态网站和跳转不在登记里；它们也要查解析和证书，静态网站另查目录
doctor_check_sites() {
    local domain seen=0 clean=yes
    while IFS= read -r domain; do
        [[ " ${DOCTOR_DOMAINS[*]} " != *" $domain "* ]] || continue
        DOCTOR_DOMAINS+=("$domain")
        site_read "$domain"
        [ "$SITE_HINT" = static ] || continue
        seen=1
        if [ "$SITE_KIND" = broken ]; then clean=no; doctor_skip "$domain 的目录（设置被手动改过）"; continue; fi
        if [ ! -d "$SITE_TARGET" ]; then
            clean=no; doctor_bad "$domain 的目录不见了：$SITE_TARGET" "ecaddy info $domain"; continue
        fi
        site_directory_readable "$SITE_TARGET"
        case "$?" in
            0) ;;
            1) clean=no; doctor_bad "$domain 的目录 Caddy 读不了：$SITE_TARGET" "ecaddy info $domain" ;;
            *) clean=no; doctor_skip "$domain 的目录 Caddy 能不能读（查不到它用哪个用户运行）" ;;
        esac
    done < <(site_domains)
    [ "$seen" = 0 ] || [ "$clean" = no ] || doctor_good '网站目录都正常'
}

doctor_check_ports() {
    local running=$1 sockets port state clean=yes hint
    if ! command -v ss >/dev/null 2>&1 || ! sockets=$(timeout 5 ss -Hltnp 2>/dev/null); then
        doctor_skip '80 和 443 端口（没有 ss 命令，或它用不了）'; return
    fi
    for port in 80 443; do
        state=$(doctor_port "$port" "$sockets")
        [ "$state" != caddy ] || continue
        case "$running:$state" in
            no:free) continue ;;
            no:busy\ *)
                state=${state#busy }; hint="停掉 $state，或让它换个端口"
                [ "$state" != docker-proxy ] || hint='用 docker ps 找到占用端口的容器，停掉它或换个端口'
                doctor_bad "$port 端口被 $state 占用，Caddy 收不到访问" "$hint" ;;
            no:*|yes:other) doctor_skip "$port 端口（只有某个地址被占用，或读不到程序名）" ;;
            yes:*) doctor_skip "$port 端口（Caddy 在运行，但没有使用它）" ;;
            *) doctor_skip "$port 端口（不确定 Caddy 有没有在运行）" ;;
        esac
        clean=no
    done
    [ "$clean" = no ] || doctor_good '80 和 443 端口没有被别的程序占用'
}

doctor_check_dns() {
    local i clean=yes able=''
    local -a results
    mapfile -t results < <(doctor_each doctor_probe_dns "${DOCTOR_DOMAINS[@]}")
    for i in "${!DOCTOR_DOMAINS[@]}"; do
        [ "${results[i]}" != yes ] || continue
        clean=no
        # 换一个肯定存在的域名对照，分清是域名没解析还是这台机器查不了
        [ -n "$able" ] || able=$(doctor_probe_dns acme-v02.api.letsencrypt.org)x
        if [ "$able" != yesx ]; then doctor_skip '这台服务器现在查不了域名'; return; fi
        if [ "${results[i]}" = no ]; then
            doctor_bad "${DOCTOR_DOMAINS[i]} 没有解析记录" '到域名商添加 A 记录，指向这台服务器的公网 IP'
        else doctor_skip "${DOCTOR_DOMAINS[i]} 的解析（查询超时）"; fi
    done
    [ "$clean" = no ] || doctor_good '域名都有解析记录'
}

doctor_check_backends() {
    local i clean=yes
    local -a results
    # 只有反代有后端；DOCTOR_DOMAINS 后面还接着静态网站和跳转
    [ "${#DOCTOR_UPSTREAMS[@]}" -gt 0 ] || return 0
    mapfile -t results < <(doctor_each doctor_probe_backend "${DOCTOR_UPSTREAMS[@]}")
    for i in "${!DOCTOR_UPSTREAMS[@]}"; do
        case "${results[i]}" in
            运行中|可达) ;;
            未运行|不可达) clean=no; doctor_bad "${DOCTOR_DOMAINS[i]} 的后端没有响应：${DOCTOR_UPSTREAMS[i]}" '请检查后端服务是否启动、端口是否正确' ;;
            *) clean=no; doctor_skip "${DOCTOR_DOMAINS[i]} 的后端" ;;
        esac
    done
    [ "$clean" = no ] || doctor_good '后端都有响应'
}

doctor_check_certificates() {
    local i domain clean=yes reason CERT_FAILURE_STATE='' CERT_FAILURE_LOG=''
    local -a results domains=()
    # 站点不在 Caddyfile 里，自然没有证书，前面已经报过
    for domain in "${DOCTOR_DOMAINS[@]}"; do [[ "$DOCTOR_ABSENT" == *" $domain "* ]] || domains+=("$domain"); done
    [ "${#domains[@]}" -gt 0 ] || return 0
    [ -n "$DOCTOR_ROOT" ] || { doctor_skip '证书（读不到 Caddy 存放证书的位置）'; return; }
    mapfile -t results < <(doctor_each doctor_probe_cert "${domains[@]}")
    for i in "${!domains[@]}"; do
        domain=${domains[i]}
        [ "${results[i]}" != ok ] || continue
        clean=no
        case "${results[i]}" in
            soon\ *) doctor_bad "$domain 的证书只剩 ${results[i]#* } 天，还没有续上" "ecaddy cert log $domain" ;;
            off\ *) doctor_skip "$domain 的证书只剩 ${results[i]#* } 天（自动续签已关闭）" ;;
            none)
                [ -n "$CERT_FAILURE_STATE" ] || certificate_failure_load
                if reason=$(certificate_failure_reason "$domain"); then
                    reason=${reason#*$'\n'}
                    doctor_bad "$domain 的证书没有签发：${reason%%$'\n'*}" "ecaddy info $domain"
                else doctor_skip "$domain 的证书（还没有找到，日志里也没有失败记录）"; fi ;;
            *) doctor_skip "$domain 的证书（文件读不出来）" ;;
        esac
    done
    [ "$clean" = no ] || doctor_good '证书都正常'
}

doctor_check_copies() {
    local domains domain first directory cert clean=yes state
    domains=$(certificate_read_domains 2>/dev/null) || { doctor_skip '证书复制（读不到复制设置）'; return; }
    [ -n "$domains" ] || return 0
    first=${domains%%$'\n'*}
    state=$(doctor_active easy-caddy-cert-sync.timer)
    case "$state" in
        yes) ;;
        no) clean=no; doctor_bad '证书复制的后台任务没有运行' "ecaddy cert copy $first 重新开启" ;;
        *) clean=no; doctor_skip '证书复制的后台任务（查不到它的状态）' ;;
    esac
    if [ -z "$DOCTOR_ROOT" ] || ! directory=$(certificate_read_directory 2>/dev/null); then
        doctor_skip '证书有没有复制出去（读不到证书或复制目录）'; return
    fi
    while IFS= read -r domain; do
        [ ! -s "$directory/$domain/fullchain.pem" ] || [ ! -s "$directory/$domain/privkey.pem" ] || continue
        cert=$(certificate_select_pair "$DOCTOR_ROOT" "$domain" 2>/dev/null) || continue
        # 后台每分钟复制一次，刚签发的再等等
        [ "$state" != yes ] || [ $(($(date +%s) - $(stat -c %Y -- "$cert"))) -ge 180 ] || continue
        clean=no; doctor_bad "$domain 的证书没有复制出去" "ecaddy cert sync $domain"
    done <<< "$domains"
    [ "$clean" = no ] || doctor_good '证书复制正常'
}

doctor_check_worker() {
    local worker=$CERT_WORKER_INSTALL_DIR/easyCaddy.sh current
    [ -f "$worker" ] && grep -Fxq '# EASY_CADDY_SCRIPT_ID=duya07/easy_Caddy' "$worker" 2>/dev/null || return 0
    current=$(script_version_from_file "$worker" 2>/dev/null) || return 0
    [ "$(script_version_compare "$current" "$SCRIPT_VERSION" 2>/dev/null)" = -1 ] || return 0
    doctor_bad '后台证书任务还是旧版本' '重新运行一次 ecaddy'
}

# 有问题返回 1，否则 0
doctor() {
    local running code DOCTOR_COUNT=0 DOCTOR_ROOT='' DOCTOR_ABSENT=' '
    local -a DOCTOR_DOMAINS=() DOCTOR_UPSTREAMS=()
    if ! check_caddy_installed; then doctor_bad '没有安装 Caddy' 'ecaddy install'
    else
        doctor_good "Caddy 已安装（$(caddy version 2>/dev/null | awk 'NR == 1 {print $1}')）"
        running=$(doctor_active caddy)
        # 服务没开，但有人手动运行着 Caddy
        if [ "$running" = no ] && pgrep -x caddy >/dev/null 2>&1; then running=''; fi
        case "$running" in
            yes) doctor_good 'Caddy 正在运行' ;;
            no) doctor_bad 'Caddy 没有运行' 'ecaddy restart' ;;
            *) doctor_skip 'Caddy 有没有在运行（查不到系统服务的状态）' ;;
        esac
        caddy_check_config "$CADDYFILE" >/dev/null; code=$?
        if [ "$code" = 0 ]; then doctor_good 'Caddyfile 没有写错'
        elif [ "$code" = 2 ]; then doctor_skip 'Caddyfile 能不能正常加载（写法没有错，但有些设置只有 Caddy 加载时才知道）'
        elif grep -rqsF '{$' "$CADDY_CONFIG_DIR"; then doctor_skip 'Caddyfile（里面用到了环境变量，这里读不到它们的值）'
        else doctor_bad 'Caddyfile 有错误，改动不会生效' 'ecaddy check 查看哪里错了'; fi
        doctor_check_registry
        doctor_check_sites
        doctor_check_ports "${running:-unknown}"
        DOCTOR_ROOT=$(certificate_storage_root 2>/dev/null) || DOCTOR_ROOT=''
        if [ "${#DOCTOR_DOMAINS[@]}" -gt 0 ]; then
            doctor_check_dns
            doctor_check_backends
            doctor_check_certificates
        fi
        doctor_check_copies
        doctor_check_worker
    fi
    doctor_skip '能否从外网访问这台服务器。'$'\n''请用手机流量打开网站。如果打不开，'$'\n''请核对域名指向和云服务商的安全组。'
    printf '\n'
    if [ "$DOCTOR_COUNT" = 0 ]; then _ui_block '' '  ' '' '已检查的项目中没有发现问题。'
    else _ui_block '' '  ' '' "发现 $DOCTOR_COUNT 个问题。"; return 1; fi
}

# Source callers load functions without reading stdin or entering any menu.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 0; fi
if [ "$#" -gt 0 ]; then
    case "$1" in
        -h|--help) ecaddy_help; exit 0 ;;
        --version|-V)
            [ "$#" = 1 ] || { certificate_error '用法：--version'; exit 2; }
            printf 'easy_Caddy %s\n' "$SCRIPT_VERSION"; exit 0 ;;
        --check-update|--update)
            [ "$#" = 1 ] || { certificate_error '用法：--check-update 或 --update'; exit 2; }
            if [ "$1" = --check-update ]; then script_update check; update_result=$?
            else script_update apply; update_result=$?; fi
            [ "$update_result" != 10 ] || update_result=0
            exit "$update_result" ;;
        # 后台任务入口（systemd 定时器调用）
        --sync-certificates)
            [ "$#" -le 2 ] || { certificate_error '用法：--sync-certificates [DOMAIN]'; exit 2; }
            sync_certificates "${2:-}"
            exit $? ;;
        --certificate-maintenance)
            [ "$#" = 1 ] || { certificate_error '用法：--certificate-maintenance'; exit 2; }
            certificate_automation_run; maintenance_result=$?
            sync_certificates || maintenance_result=1
            exit "$maintenance_result" ;;
        -*) certificate_error "未知参数：$1"; printf '运行 ecaddy -h 查看用法。\n' >&2; exit 2 ;;
        # 体检不能写文件；先更新后台脚本也会让它看不到旧版本
        *) [ "$1" = doctor ] || { ecaddy_ensure_installed; certificate_worker_refresh; }
            ui_measure
            ecaddy_cli "$@"; exit $? ;;
    esac
fi

#--------------------------------------------
# 主循环
#--------------------------------------------
ecaddy_ensure_installed
certificate_worker_refresh
UI_MENU=1
while true; do
    show_menu
    ui_read opt '请选择：' || break
    case "$opt" in
        1) ui_page '添加反向代理'; caddy_require_installed && proxy_add_wizard ;;
        2) proxy_browse_menu || break; continue ;;
        3) ui_page '更换反代后端'; proxy_edit_wizard ;;
        4) ui_page '删除反向代理'; delete_reverse_proxy ;;
        5) certificate_menu; continue ;;
        6) ui_page 'Caddy 服务状态'; show_caddy_status ;;
        7) ui_page '重启 Caddy'; restart_caddy ;;
        8) logs_menu; continue ;;
        9) ui_page '编辑 Caddyfile'; manual_edit_caddyfile ;;
        10) ui_page '安装 Caddy'
            if check_caddy_installed; then printf 'Caddy 已安装，无需重复安装。\n'
            else install_caddy; fi ;;
        11) ui_page '检查并安装依赖'; dependency_install_menu ;;
        12) ui_page '设置日志轮转'; log_rotation_menu ;;
        13) ui_page '检查并更新脚本'
            script_update apply; update_result=$?
            if [ "$update_result" = 10 ]; then exit 0; fi ;;
        14) ui_page '卸载 Caddy'; remove_caddy ;;
        15) ui_page '卸载依赖'; dependency_uninstall_menu ;;
        16) ui_page '体检'; doctor ;;
        17) backup_menu || break; continue ;;
        18) ui_page '撤销上次改动'; undo_last ;;
        19) site_menu || break; continue ;;
        0|q|Q) printf '退出脚本。\n'; exit 0 ;;
        '') continue ;;
        *) ui_page '选项提示'; ui_warn "没有选项 $opt，请输入菜单里的编号。" ;;
    esac
    ui_pause || break
done
