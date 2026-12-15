#!/usr/bin/env bash
# Private File Browser + chroot SFTP. Existing native nginx coexistence edition.
# Ubuntu >= 20.04; read README and TEST_REPORT before production use.
set -Eeuo pipefail
umask 077
export LC_ALL=C
BASE=/srv/personal-vault
STATE=/var/lib/personal-vault
CONF=/etc/personal-vault
LIB=/usr/local/lib/personal-vault
MANAGER=/usr/local/sbin/personal-vault
UNIT=/etc/systemd/system/personal-vault.service
SSHCONF=/etc/ssh/sshd_config.d/70-personal-vault.conf
NGINXCONF=/etc/nginx/sites-available/personal-vault
NGINXLINK=/etc/nginx/sites-enabled/personal-vault
VERSION=v2.63.23
WORK=''
INSTALLING=0
NGINX_ADDED=0
log(){ printf '\n[私人文件柜] %s\n' "$*"; }
die(){ printf '\n错误：%s\n' "$*" >&2; exit 1; }
cleanup(){
    local rc=$?
    if ((rc!=0 && INSTALLING==1)); then
        systemctl disable --now personal-vault.service personal-vault-firewall.service 2>/dev/null || true
        if ((NGINX_ADDED==1)); then
            rm -f -- "$NGINXLINK" "$NGINXCONF" /etc/nginx/conf.d/personal-vault-limits.conf
            if nginx -t; then systemctl reload nginx || true; fi
        fi
        printf '\n安装未完成，已尝试撤下新增文件柜站点，自有服务已尝试停止；文件保留供排查。可用菜单卸载保留文件后重新安装。不要重复强行覆盖安装。\n' >&2
    fi
    [ -z "$WORK" ] || rm -rf -- "$WORK"
}
trap cleanup EXIT
trap 'printf "操作在第 %s 行失败（退出码 %s）。\n" "$LINENO" "$?" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
ask(){
    local _ask_var=$1 _ask_label=$2 _ask_default=${3:-} _ask_value
    printf '%s' "$_ask_label" >/dev/tty
    [ -z "$_ask_default" ] || printf ' [%s]' "$_ask_default" >/dev/tty
    printf ': ' >/dev/tty
    IFS= read -r _ask_value </dev/tty || die '输入已取消。'
    printf -v "$_ask_var" '%s' "${_ask_value:-$_ask_default}"
}
require_root(){ [ "$(id -u)" = 0 ] || die '请使用 sudo bash filecabinet-setup.sh'; }
require_install(){ [ -f "$CONF/install.json" ] && [ -f "$CONF/.managed" ] || die '找不到本脚本管理的安装记录。现有手工部署的文件柜不会被接管。'; }
load_config(){
    require_install
    local -a rows
    mapfile -t rows < <(python3 - "$CONF/install.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]))
for k in ['domain','username','sftp_host','firewall']:print(j[k])
print(j.get('https_port',443))
PY
)
    [ "${#rows[@]}" = 5 ] || die '配置记录损坏。'
    DOMAIN=${rows[0]}; VAULTUSER=${rows[1]}; SFTPHOST=${rows[2]}; FIREWALL=${rows[3]}; HTTPSPORT=${rows[4]}
    validate_port "$HTTPSPORT" legacy
    [[ $VAULTUSER =~ ^[a-z][a-z0-9_-]{0,23}$ ]] || die '配置中用户名不合法。'
}
lock_action(){
    exec 9>/run/lock/personal-vault-setup.lock
    flock -n 9 || die '另一个文件柜管理操作正在运行，请稍后重试。'
}
check_platform(){
    [ -r /etc/os-release ] || die '无法识别系统。'
    local ID VERSION_ID VERSION
    . /etc/os-release
    [ "$ID" = ubuntu ] || die '仅支持 Ubuntu；不会自动修改其他发行版。'
    if [[ ! $VERSION_ID =~ ^([0-9]{2})\.([0-9]{2})$ ]]; then die '无法识别Ubuntu版本号。'; fi
    ((10#${BASH_REMATCH[1]} > 20 || (10#${BASH_REMATCH[1]} == 20 && 10#${BASH_REMATCH[2]} >= 4))) || die '需要Ubuntu 20.04或更高版本。'
    log "检测到Ubuntu $VERSION_ID；版本检查通过不代表该版本已完成实机验证。"
    [ -d /run/systemd/system ] || die '需要正在运行 systemd，不支持普通容器或无systemd环境。'
    case "$(uname -m)" in
      x86_64) ARCH=amd64; HASH=b14db2bb8033caa3f80205eb6578b2ed0744ebd9e716b790bc4a9703ce909e88 ;;
      aarch64|arm64) ARCH=arm64; HASH=c55b3450b6ac07ef73b5b49f0b2955a8e755100b71af1df73f9e5d25b12fd27a ;;
      *) die '仅适配 x86_64 和 ARM64，不保证所有CPU/内核兼容。' ;;
    esac
}
check_existing_nginx(){
    if ! command -v nginx >/dev/null; then
        log '未检出 Nginx — 自动安装(Ubuntu 官方源)...'
        export DEBIAN_FRONTEND=noninteractive
        apt-get update && apt-get install -y --no-install-recommends nginx || die 'Nginx 自动安装失败,请手动 apt install nginx 后重试。'
        log "Nginx 已安装: $(nginx -v 2>&1)"
    fi
    if ! systemctl is-active --quiet nginx; then
        log 'Nginx 未运行 — 尝试启动...'
        systemctl enable --now nginx || die 'Nginx 启动失败,请先修复原网站再安装。'
    fi
    nginx -t || die 'Nginx 配置校验失败，未作更改。'
    [ -d /etc/nginx/sites-available ] && [ -d /etc/nginx/sites-enabled ] || die '需要Ubuntu标准sites-available/sites-enabled布局。'
    log "Nginx 就绪 ✓ ($(nginx -v 2>&1))"
}
check_nginx_domain(){
    # Parse expanded effective config, including wildcard/regex server names.
    # Regex names are deliberately refused: evaluating arbitrary PCRE as Python regex is unsafe/inexact.
    nginx -T >"$WORK/nginx-before.txt" 2>"$WORK/nginx-check.txt" || die '无法读取Nginx有效配置。'
    python3 - "$WORK/nginx-before.txt" "$DOMAIN" <<'PYCHECK'
import sys,shlex,fnmatch
text=open(sys.argv[1]).read();domain=sys.argv[2]
lexer=shlex.shlex(text,posix=True,punctuation_chars=';{}')
lexer.whitespace_split=True;lexer.commenters='#'
tokens=[p for t in lexer for p in (list(t) if all(c in ';{}' for c in t) else [t])]
for i,t in enumerate(tokens):
    if t=='server_name':
        for name in tokens[i+1:]:
            if name==';':break
            name=name.lower()
            if name.startswith('~') or '$' in name:
                sys.exit('检测到正则/动态server_name，需人工核对，拒绝自动添加站点。')
            if (domain==name or fnmatch.fnmatchcase(domain,name)
                or (name.startswith('.') and (domain==name[1:] or domain.endswith(name)))):
                sys.exit('新域名与已有server_name冲突：'+name+'；请选择未使用的独立子域名。')
if 'personal_vault_login' in text:
    sys.exit('发现同名限流区，拒绝覆盖。')
PYCHECK
}
validate_port(){
    local value=$1
    [[ $value =~ ^[1-9][0-9]{0,4}$ ]] || die '端口必须为数字。'
    [ "$value" != 443 ] || return 0
    ((value>=1024 && value<=65535 && value!=18088)) || die '请选择443或1024–65535，不能使用后端18088。'
}
port443_status(){
    # All listeners (IPv4/IPv6) must belong to the running nginx.service process tree.
    # An unknown owner is NOT assumed to be nginx.
    python3 - <<'PYSTATUS'
import os,re,subprocess
try:
    r=subprocess.run(['ss','-H','-lntp','sport = :443'],capture_output=True,text=True,check=True)
    lines=r.stdout.strip().splitlines()
    if not lines:print('FREE');raise SystemExit(0)
    master=subprocess.run(['systemctl','show','nginx.service','--property=MainPID','--value'],capture_output=True,text=True,check=True).stdout.strip()
    master=int(master)
    if master<=0:print('OTHER');raise SystemExit(0)
    executable=os.readlink('/proc/%d/exe'%master)
    def belongs(pid):
        if os.readlink('/proc/%d/exe'%pid)!=executable:return False
        seen=set()
        while pid>1 and pid not in seen:
            if pid==master:return True
            seen.add(pid)
            # The command name in /proc/PID/stat can contain spaces/parentheses.
            stat=open('/proc/%d/stat'%pid).read().rsplit(')',1)[1].split()
            pid=int(stat[1])
        return False
    for line in lines:
        pids=[int(x) for x in re.findall(r'pid=(\d+)',line)]
        if not pids:print('UNKNOWN');raise SystemExit(0)
        if not all(belongs(pid) for pid in pids):print('OTHER');raise SystemExit(0)
    print('NGINX')
except (OSError,ValueError,subprocess.SubprocessError):
    print('UNKNOWN')
PYSTATUS
}
show_443_listeners(){
    ss -H -lntp 'sport = :443' || true
}
cloudflare_port_notice(){
    printf '\n注意：9443／10443 不属于普通 Cloudflare 橙云通用支持的 HTTPS 端口，可能需要灰云直连。\n'
    printf '若使用这些端口，请核对代理支持情况；必要时将文件柜域名改为 DNS-only（灰云），并放行云安全组及本机对应 TCP 端口。\n'
}
select_https_port(){
    local status default_port='' candidate
    status=$(port443_status)
    log '安装前端口检查（不停止、不抢占任何程序）：'
    case "$status" in
      FREE) printf '  443：空闲，可用。\n';default_port=443 ;;
      NGINX) printf '  443：当前nginx.service占用，可按独立域名共用。\n';default_port=443;show_443_listeners ;;
      OTHER|UNKNOWN)
        printf '  443：其他程序占用或归属无法确认，不使用。\n'
        show_443_listeners
        ;;
      *) die '无法检测443占用状态，未作更改。' ;;
    esac
    for candidate in 8443 9443 10443; do
        if check_bind_ports "$candidate" 2>/dev/null; then
            printf '  %s：空闲，可用。\n' "$candidate"
            [ -n "$default_port" ] || default_port=$candidate
        else
            printf '  %s：已占用或不可用。\n' "$candidate"
            ss -H -lntp "sport = :$candidate" || true
        fi
    done
    if [ -n "$default_port" ]; then
        log "推荐使用HTTPS端口 $default_port；按回车接受，或手动输入其他空闲端口。"
    else
        log '候选端口均不可用，请手动选择其他空闲高端口；不会自动停止程序。'
    fi
    cloudflare_port_notice
    while true; do
        ask HTTPSPORT '请选择文件柜HTTPS端口' "$default_port"
        validate_port "$HTTPSPORT"
        if [ "$HTTPSPORT" = 443 ]; then
            status=$(port443_status)
            case "$status" in
              FREE) if check_bind_ports 443; then return; fi ;;
              NGINX) return ;;
              *) log '443仍被其他程序占用或归属不明，请选择空闲高端口。' ;;
            esac
        elif check_bind_ports "$HTTPSPORT"; then
            if [ "$HTTPSPORT" != 8443 ]; then
                log '所选端口可能不支持Cloudflare普通橙云；请核对支持情况，必要时使用灰云直连。'
                case "$HTTPSPORT" in 9443|10443) cloudflare_port_notice ;; esac
            fi
            return
        fi
        log '所选端口不可用，请另选空闲端口；不会停止其他程序。'
        default_port=''
    done
}
check_bind_ports(){
    python3 - "$@" <<'PYPORT'
import socket,sys
for p in map(int,sys.argv[1:]):
    for af,host in [(socket.AF_INET,'0.0.0.0'),(socket.AF_INET6,'::')]:
        s=socket.socket(af)
        try:
            if af==socket.AF_INET6:s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
            s.bind((host,p))
        except OSError as e:
            if af==socket.AF_INET6 and e.errno in (97,99):continue
            sys.exit('端口 %s 已占用或不可用：%s；不会停止现有进程，请另选端口。'%(p,e))
        finally:s.close()
PYPORT
}
free_ports(){
    local status
    if [ "$HTTPSPORT" = 443 ]; then
        status=$(port443_status)
        case "$status" in
          FREE) check_bind_ports 443 ;;
          NGINX) : ;;
          *) die '443占用状态已变化或归属不明，请重新选择端口；不会抢占。' ;;
        esac
    else
        check_bind_ports "$HTTPSPORT"
    fi
    check_bind_ports 18088
}
nginx_apply(){
    nginx -t || die '新增站点配置校验失败，将撤下新增配置；不会停止原Nginx。'
    systemctl reload nginx
}
validate_certificate(){
    local cert=$1 key=$2 domain=$3 a b
    [ -r "$cert" ] && [ -r "$key" ] || die '证书或私钥不可读。'
    openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null || die '证书无效或将在24小时内到期。'
    openssl x509 -in "$cert" -noout -checkhost "$domain" >/dev/null || die '证书不覆盖域名。'
    openssl verify -purpose sslserver -CAfile /etc/ssl/certs/ca-certificates.crt -untrusted "$cert" "$cert" >/dev/null || die '需要受系统信任的公网完整证书链；本版不接受Cloudflare源站/自签证书。'
    a=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1)
    b=$(openssl pkey -in "$key" -passin pass: -pubout -outform DER | sha256sum | cut -d' ' -f1)
    [ "$a" = "$b" ] || die '证书与私钥不匹配，或私钥有密码。'
}
firewall_apply(){
    load_config
    [ "$FIREWALL" = yes ] || return 0
    local command
    for command in iptables ip6tables; do
        command -v "$command" >/dev/null || continue
        "$command" -w -C INPUT -p tcp -m multiport --dports "80,$HTTPSPORT" -m comment --comment personal-vault-web -j ACCEPT 2>/dev/null || \
        "$command" -w -I INPUT 1 -p tcp -m multiport --dports "80,$HTTPSPORT" -m comment --comment personal-vault-web -j ACCEPT
    done
}
firewall_remove(){
    load_config
    local command
    for command in iptables ip6tables; do
        command -v "$command" >/dev/null || continue
        while "$command" -w -C INPUT -p tcp -m multiport --dports "80,$HTTPSPORT" -m comment --comment personal-vault-web -j ACCEPT 2>/dev/null; do
            "$command" -w -D INPUT -p tcp -m multiport --dports "80,$HTTPSPORT" -m comment --comment personal-vault-web -j ACCEPT
        done
    done
}
write_password_helper(){
    cat >"$LIB/passwords.py" <<'PYPASS'
#!/usr/bin/python3
import os,json,sys,subprocess
# LC_ALL=C would otherwise make Chinese prompts unreadable on Ubuntu 20.04–24.04.
try:sys.stdin.reconfigure(encoding='utf-8');sys.stdout.reconfigure(encoding='utf-8')
except Exception:pass
if os.geteuid()!=0:sys.exit('需要root权限。')
info=json.load(open('/etc/personal-vault/install.json'))
u=info['username'];db='/var/lib/personal-vault/filebrowser.db';binary='/usr/local/lib/personal-vault/filebrowser'
def secret(label):
    while True:
        a=input(label+'（14–72字节，明文显示）: ')
        b=input('再次输入: ')
        if a!=b:print('两次不一致，请重试。');continue
        if len(a)<14 or len(a.encode())>72 or any(c in a for c in '\r\n\x00'):
            print('要求至少14字符、最多72字节，不含换行或空字符。');continue
        return a
print('网页和SFTP用户名：'+u+'；建议两个密码不同，保存在密码管理器里。')
web=secret('网页密码');sftp=secret('SFTP密码')
initial='--initial' in sys.argv
was_active=subprocess.run(['systemctl','is-active','--quiet','personal-vault.service']).returncode==0
if was_active:subprocess.run(['systemctl','stop','personal-vault.service'],check=True)
try:
    if initial:args=[binary,'-d',db,'users','add',u,web]
    else:args=[binary,'-d',db,'users','update',u,'--password',web]
    args+=['--locale','zh-cn','--perm.admin=false','--perm.share=false','--perm.execute=false']
    # Upstream CLI accepts passwords only as arguments, briefly visible to local process inspectors.
    # No shell interpolation; stdout/stderr suppressed so secrets/hashes are not logged.
    r=subprocess.run(args,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    if r.returncode:sys.exit('网页密码更新失败，未修改SFTP密码。')
    subprocess.run(['chpasswd'],input=u+':'+sftp+'\n',text=True,check=True)
    print('网页与SFTP密码均已设置。')
finally:
    if was_active:subprocess.run(['systemctl','start','personal-vault.service'],check=True)
PYPASS
    chmod 700 "$LIB/passwords.py"
}
render_vault_site(){
    local sslcert=$1 sslkey=$2
    cat >/etc/nginx/conf.d/personal-vault-limits.conf <<'EOF'
limit_req_zone $binary_remote_addr zone=personal_vault_login:1m rate=10r/m;
EOF
    cat >"$NGINXCONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ { root /var/www/personal-vault-acme; }
    location / { return 301 https://$DOMAIN:$HTTPSPORT\$request_uri; }
}
server {
    listen $HTTPSPORT ssl;
    server_name $DOMAIN;
    ssl_certificate $sslcert;
    ssl_certificate_key $sslkey;
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 90m;
    client_body_timeout 120s;
    add_header X-Personal-Vault managed always;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy same-origin always;
    location = /api/login {
        limit_req zone=personal_vault_login burst=5 nodelay;
        limit_req_status 429;
        proxy_pass http://127.0.0.1:18088;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Forwarded-Proto https;
    }
    location ^~ /api/public { return 403; }
    location ^~ /api/share { return 403; }
    location /share { return 403; }
    location / {
        proxy_pass http://127.0.0.1:18088;
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 300s;
        proxy_request_buffering off;
    }
}
EOF
    install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
    cat >/etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx <<'EOF'
#!/bin/sh
/usr/sbin/nginx -t && /bin/systemctl reload nginx
EOF
    chmod 750 /etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx
}
check_local_https(){
    local attempt result
    # reload completion does not guarantee new workers/listeners are ready yet.
    for attempt in {1..20}; do
        ((attempt % 5 != 0)) || log "等待本机HTTPS就绪（第$attempt次），保持证书校验。"
        if curl --noproxy '*' --proto '=https' --tlsv1.2 -fsS --connect-timeout 2 --max-time 4 \
            --resolve "$DOMAIN:$HTTPSPORT:127.0.0.1" "https://$DOMAIN:$HTTPSPORT/" \
            -D "$WORK/https-headers" -o /dev/null 2>"$WORK/https-error"; then
            if grep -Eiq '^X-Personal-Vault: managed[[:space:]]*$' "$WORK/https-headers"; then
                result=$(curl --noproxy '*' --proto '=https' --tlsv1.2 -sS --max-time 4 \
                    --resolve "$DOMAIN:$HTTPSPORT:127.0.0.1" -o /dev/null -w '%{http_code}' \
                    "https://$DOMAIN:$HTTPSPORT/api/resources/") || result=000
                if [ "$result" = 401 ]; then return 0; fi
            fi
        fi
        sleep 1
    done
    cat "$WORK/https-error" >&2
    die '本机HTTPS/站点标记/匿名401检查未通过。未跳过证书验证；将撤下新增配置。请检查端口、证书和文件柜日志。'
}
mark_complete(){
    python3 - "$CONF/install.json" <<'PYDONE'
import json,sys
from pathlib import Path
p=Path(sys.argv[1]);j=json.loads(p.read_text());j['complete']=True;p.write_text(json.dumps(j,indent=2)+'\n')
PYDONE
}
install_app(){
    lock_action
    check_platform
    [ -f "${BASH_SOURCE[0]}" ] || die '请先下载脚本到文件，不要通过管道运行。'
    local p certmode email consent cert key fwanswer sslcert sslkey backup package
    local -a missing_packages=()
    for p in "$CONF" "$LIB" "$STATE" "$BASE" "$MANAGER" "$UNIT" "$SSHCONF" "$NGINXCONF" "$NGINXLINK" /var/www/personal-vault-acme /etc/nginx/conf.d/personal-vault-limits.conf /etc/systemd/system/personal-vault-firewall.service; do
        [ ! -e "$p" ] && [ ! -L "$p" ] || die "发现已有路径 $p，不覆盖。请人工核对该路径归属；不要先删数据。"
    done
    check_existing_nginx
    [ ! -e /etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx ] && [ ! -L /etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx ] || die '证书钩子路径已存在，不覆盖。'
    getent group personal-vault >/dev/null && die 'personal-vault组已存在，不自动复用。'
    ask DOMAIN '请输入网页域名（不带https://，例如 f.example.com）'
    DOMAIN=${DOMAIN,,}
    [[ $DOMAIN =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]] && ((${#DOMAIN}<=253)) || die '域名格式错误。'
    WORK=$(mktemp -d)
    check_nginx_domain
    select_https_port
    free_ports
    ask VAULTUSER '请输入网页和SFTP共同用户名（不能使用已有系统用户）' vaultadmin
    [[ $VAULTUSER =~ ^[a-z][a-z0-9_-]{0,23}$ ]] || die '用户名须以小写字母开头，最长24位，仅小写字母、数字、下划线和短横线。'
    case "$VAULTUSER" in root|ubuntu|admin|www-data|personal-vault) die '此用户名不允许使用，请另选专用用户名。';; esac
    if getent passwd "$VAULTUSER" >/dev/null; then die '该用户已存在，不修改已有账户。'; fi
    ask SFTPHOST '请输入SFTP连接地址（真实公网IP或另设的灰云域名，不要填橙云地址）'
    [[ -n $SFTPHOST && $SFTPHOST != *[[:space:]/]* && $SFTPHOST != -* && ${#SFTPHOST} -le 253 ]] || die 'SFTP地址格式不正确。'
    ask certmode '证书方式：1=自动申请Lets Encrypt；2=已有公网可信证书' 1
    case "$certmode" in
      1)
        [ ! -e /etc/letsencrypt/renewal/personal-vault.conf ] || die 'personal-vault证书记录已存在。请先核对原证书；可选择方式2使用已有证书。'
        ask email '请输入证书账户邮箱'
        [[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die '邮箱格式不正确。'
        ask consent '同意Lets Encrypt订户协议并申请证书？输入 yes' no
        [ "$consent" = yes ] || die '已取消。'
        ;;
      2)
        ask cert '请输入PEM完整证书链的绝对路径'
        ask key '请输入匹配的未加密PEM私钥绝对路径（不是内容）'
        [[ $cert = /* && $key = /* && $cert != *$'\n'* && $key != *$'\n'* ]] || die '需要绝对文件路径。'
        # Keep live certificate symlink paths so external renewals remain effective.
        [ -f "$cert" ] && [ -f "$key" ] || die '证书文件不存在。'
        ;;
      *) die '请选择1或2。';;
    esac
    ask fwanswer "是否增加本机TCP 80/$HTTPSPORT 放行规则？不改SSH和其他服务，云安全组仍需手动放行。输入 yes" no
    case "$fwanswer" in yes|no) FIREWALL=$fwanswer ;; *) die '请输入yes或no。';; esac
    log '共存模式：保留所有原站点，新增独立文件柜域名。先备份Nginx配置，再安装缺少的依赖；不包含博客备份。'
    log '请避开业务高峰。系统包管理/服务钩子仍可能影响服务，无法承诺绝对零中断。'
    ask consent '确认开始安装？输入 yes' no
    [ "$consent" = yes ] || die '已取消。'
    backup=/var/backups/personal-vault/preinstall-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$backup"
    tar -czf "$backup/nginx-config.tar.gz" -C / etc/nginx
    cp "$WORK/nginx-before.txt" "$backup/nginx-effective.txt"
    cp -a /etc/ssh/sshd_config "$backup/sshd_config"
    [ ! -d /etc/ssh/sshd_config.d ] || cp -a /etc/ssh/sshd_config.d "$backup/sshd_config.d"
    printf '%s\n' "$DOMAIN" >"$backup/new-domain.txt"
    log "原Nginx及SSH配置快照：$backup（root私有）。不包含网站文件或数据库。"
    export DEBIAN_FRONTEND=noninteractive
    # Do not install/upgrade nginx; install missing dependencies only.
    for package in certbot acl ca-certificates curl python3 iproute2 util-linux iptables; do
        if ! dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -qx 'install ok installed'; then
            missing_packages+=("$package")
        fi
    done
    if ((${#missing_packages[@]})); then
        apt-get update
        apt-get install -y --no-install-recommends --no-upgrade "${missing_packages[@]}"
    fi
    check_existing_nginx
    check_nginx_domain
    free_ports
    curl --proto '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 --max-time 300 \
       "https://github.com/filebrowser/filebrowser/releases/download/$VERSION/linux-$ARCH-filebrowser.tar.gz" -o "$WORK/filebrowser.tar.gz"
    printf '%s  %s\n' "$HASH" "$WORK/filebrowser.tar.gz" | sha256sum -c -
    python3 - "$WORK" <<'PYEXTRACT'
import tarfile,sys,os
from pathlib import Path
w=Path(sys.argv[1])
with tarfile.open(w/'filebrowser.tar.gz') as t:
    candidates=[m for m in t.getmembers() if m.name.rsplit('/',1)[-1]=='filebrowser' and m.isfile()]
    if len(candidates)!=1 or not 0<candidates[0].size<200*1024**2:sys.exit('Unexpected release archive')
    f=t.extractfile(candidates[0]);(w/'filebrowser').write_bytes(f.read())
(w/'filebrowser').chmod(0o755)
PYEXTRACT
    "$WORK/filebrowser" version
    if [ "$certmode" = 2 ]; then validate_certificate "$cert" "$key" "$DOMAIN"; fi
    INSTALLING=1
    install -d -m 700 "$CONF" "$LIB"
    chmod 755 "$LIB" # service UID must be able to traverse to the root-owned executable
    touch "$CONF/.managed"
    python3 - "$CONF/install.json" "$DOMAIN" "$VAULTUSER" "$SFTPHOST" "$FIREWALL" "$certmode" "$HTTPSPORT" <<'PYCONFIG'
import json,sys
from pathlib import Path
path,domain,user,host,fw,mode,port=sys.argv[1:]
Path(path).write_text(json.dumps({'domain':domain,'username':user,'sftp_host':host,'firewall':fw,'certmode':mode,'https_port':int(port),'complete':False},indent=2)+'\n')
PYCONFIG
    # Save the manager early so an interrupted installation can be diagnosed/uninstalled.
    if [ "$(readlink -f -- "${BASH_SOURCE[0]}")" != "$MANAGER" ]; then
        install -o root -g root -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
    fi
    if [ "$FIREWALL" = yes ]; then
        cat >/etc/systemd/system/personal-vault-firewall.service <<EOF
[Unit]
Description=Private vault web port firewall rules only
After=network-pre.target
Before=nginx.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$MANAGER firewall-apply
ExecStop=$MANAGER firewall-remove
[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now personal-vault-firewall.service
    fi
    install -d -m 755 /var/www/personal-vault-acme/.well-known/acme-challenge
    # Never unlink the original default site or edit any original server block.
    NGINX_ADDED=1
    cat >"$NGINXCONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ { root /var/www/personal-vault-acme; }
    location / { return 503; }
}
EOF
    ln -s "$NGINXCONF" "$NGINXLINK"
    nginx_apply
    nginx -T >"$WORK/nginx-added.txt" 2>/dev/null
    if ! grep -Fq "# configuration file $NGINXLINK:" "$WORK/nginx-added.txt" && \
       ! grep -Fq "# configuration file $NGINXCONF:" "$WORK/nginx-added.txt"; then die '原Nginx未包含新增站点文件，已停止并撤下新增配置。'; fi
    if [ "$certmode" = 1 ]; then
        log '自动证书需公网HTTP80可达。若橙云规则把验证跳转到已由OverTLS占用的443，会导致验证失败；请单独调整验证规则或临时将文件柜域名设灰云。'
        certbot certonly --webroot -w /var/www/personal-vault-acme --cert-name personal-vault \
            -d "$DOMAIN" --non-interactive --agree-tos --email "$email" --keep-until-expiring
        sslcert=/etc/letsencrypt/live/personal-vault/fullchain.pem
        sslkey=/etc/letsencrypt/live/personal-vault/privkey.pem
    else
        # Preserve the existing chain paths through root-only symlinks; original files are not modified.
        ln -s "$cert" "$CONF/fullchain.pem"
        ln -s "$key" "$CONF/privkey.pem"
        sslcert=$CONF/fullchain.pem;sslkey=$CONF/privkey.pem
    fi
    validate_certificate "$sslcert" "$sslkey" "$DOMAIN"
    if [ "$certmode" = 1 ]; then systemctl enable --now certbot.timer; fi
    groupadd --system personal-vault
    useradd --no-create-home --home-dir /files --shell /usr/sbin/nologin --gid personal-vault "$VAULTUSER"
    install -d -m 755 -o root -g root "$BASE"
    install -d -m 2770 -o "$VAULTUSER" -g personal-vault "$BASE/files"
    setfacl -m d:u::rwx,d:g::rwx,d:o::--- "$BASE/files"
    install -d -m 700 -o "$VAULTUSER" -g personal-vault "$STATE"
    install -o root -g root -m 755 "$WORK/filebrowser" "$LIB/filebrowser"
    "$LIB/filebrowser" -d "$STATE/filebrowser.db" config init \
        --address 127.0.0.1 --port 18088 --root "$BASE/files" \
        --locale zh-cn --signup=false --disableExec=true --perm.execute=false --perm.share=false \
        --disableThumbnails --disablePreviewResize --disableImageResolutionCalc \
        --fileMode 0660 --dirMode 02770 --minimumPasswordLength 14 \
        --branding.name '私人文件柜' --branding.disableExternal >/dev/null
    write_password_helper
    PYTHONUTF8=1 python3 "$LIB/passwords.py" --initial
    chown -R "$VAULTUSER":personal-vault "$STATE"
    chmod 600 "$STATE/filebrowser.db"
    cat >"$UNIT" <<EOF
[Unit]
Description=Private web file cabinet
After=network.target
[Service]
User=$VAULTUSER
Group=personal-vault
WorkingDirectory=$STATE
ExecStart=$LIB/filebrowser --database $STATE/filebrowser.db
Restart=on-failure
RestartSec=5
UMask=0007
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$STATE $BASE/files
MemoryMax=256M
[Install]
WantedBy=multi-user.target
EOF
    cat >"$SSHCONF" <<EOF
Match User $VAULTUSER
    ChrootDirectory $BASE
    ForceCommand internal-sftp -d /files -u 0007
    PasswordAuthentication yes
    KbdInteractiveAuthentication no
    DisableForwarding yes
    PermitTTY no
    X11Forwarding no
Match all
EOF
    sshd -t
    # Verify effective rules, not just syntax; existing ssh policies can override a Match block.
    sshd -T -C "user=$VAULTUSER,host=localhost,addr=127.0.0.1" >"$WORK/sshd-effective"
    grep -qx "chrootdirectory $BASE" "$WORK/sshd-effective" || die 'SFTP隔离规则没有生效，已停止安装。'
    grep -qx 'passwordauthentication yes' "$WORK/sshd-effective" || die '现有SSH策略阻止此用户密码认证。'
    grep -qx 'disableforwarding yes' "$WORK/sshd-effective" || die '转发限制没有生效。'
    systemctl reload ssh
    render_vault_site "$sslcert" "$sslkey"
    nginx -t
    systemctl daemon-reload
    systemctl enable --now personal-vault.service
    systemctl reload nginx
    check_local_https
    mark_complete
    INSTALLING=0
    log '安装及本机HTTPS/匿名访问检查通过。请另行测试公网网页和SFTP。'
    connection_info
}
change_passwords(){
    lock_action
    require_install
    [ -f "$LIB/passwords.py" ] || die '安装未到密码设置阶段，请排查或卸载未完成的安装。'
    PYTHONUTF8=1 python3 "$LIB/passwords.py"
}
connection_info(){
    load_config
    printf '\n网页：https://%s:%s\n网页用户名：%s\nSFTP主机：%s\nSFTP用户名：%s\nSFTP目录：/files\n服务器实际文件目录：%s/files\n' "$DOMAIN" "$HTTPSPORT" "$VAULTUSER" "$SFTPHOST" "$VAULTUSER" "$BASE"
    printf '\nSSH当前配置端口（SFTP使用相同端口）：\n'
    sshd -T | awk '$1=="port" {print $2}'
    printf '\n服务器ED25519主机指纹（首次连接时核对）：\n'
    if [ -f /etc/ssh/ssh_host_ed25519_key.pub ]; then ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub; fi
    printf '\n密码不会显示。两端共用文件，删除同样生效；文件没有独立备份功能。\n'
    printf '访问地址必须带HTTPS端口；橙云需支持该端口且使用完全（严格）。SFTP必须连接真实IP或灰云域名。\n'
    case "$HTTPSPORT" in 9443|10443) cloudflare_port_notice ;; esac
    printf '若从旧版修复，可能保留旧80/443防火墙规则以免影响其他服务，请核对后自行管理。\n'
}
status_app(){
    load_config
    systemctl --no-pager --full status personal-vault.service nginx.service || true
    printf '\n磁盘/内存：\n';df -h "$BASE";free -h
    printf '\n监听：\n';ss -lntp | grep -E "(:22 |:80 |:443 |:$HTTPSPORT |:18088 )" || true
    printf '\n续期定时器（仅自动证书模式负责续期）：\n';systemctl list-timers certbot.timer --no-pager || true
    printf '\n文件柜日志：\n';journalctl -u personal-vault.service -n 12 --no-pager
}
uninstall_app(){
    lock_action
    load_config
    local mode reply
    printf '卸载方式：\n  1. 保留文件：只移除服务和账户，上传文件、数据库和证书保留（原行为）\n  2. 完全卸载：服务和数据全部删除，不可恢复\n'
    ask mode '请选择卸载方式' 1
    case "$mode" in
      1) MODE=keep;;
      2) MODE=full;;
      *) log '无效选择，已取消。';return 0;;
    esac
    if [ "$MODE" = keep ]; then
        printf '将停止文件柜、移除本脚本服务/SSH限制/网页配置。上传文件、数据库和原证书会保留。\n'
        printf '为避免遗留账户和UID复用风险，专用账户会删除，保留数据改为root所有并限制目录访问。\n'
    else
        printf '将停止文件柜并移除全部相关配置，同时永久删除上传文件、数据库、证书和账户，不可恢复。\n'
    fi
    ask reply '确认卸载？输入 yes' no
    if [ "$reply" != yes ]; then log '已取消。';return 0;fi
    # Back up authentication data and operational settings, not a duplicate of all uploaded data.
    local backup
    backup=/var/backups/personal-vault/uninstall-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$backup"
    systemctl disable --now personal-vault.service 2>/dev/null || true
    # If an SFTP connection remains active, stop here before deleting account or chroot policy.
    if id "$VAULTUSER" >/dev/null 2>&1 && pgrep -u "$VAULTUSER" >/dev/null; then
        die '专用用户仍有连接/进程。请关闭SFTP后重试卸载；文件柜现已停止。'
    fi
    cp -a "$CONF" "$backup/config"
    [ ! -d "$STATE" ] || cp -a "$STATE" "$backup/state"
    # Lock/delete account BEFORE removing Match restrictions. Retain restrictions if deletion fails.
    if id "$VAULTUSER" >/dev/null 2>&1; then
        usermod -L "$VAULTUSER"
        userdel "$VAULTUSER" || die '用户删除失败，已保留SFTP限制，请排查。'
    fi
    # Keep retained data private even if this numeric UID is assigned to a future user.
    local retained_dir
    for retained_dir in "$BASE" "$STATE"; do
        if [ -d "$retained_dir" ]; then
            chown -hR -P root:root "$retained_dir"
            chmod 700 "$retained_dir"
        fi
    done
    if [ "$MODE" = keep ]; then
        for retained_dir in "$BASE" "$STATE"; do
            if [ -d "$retained_dir" ]; then
                chown -hR -P root:root "$retained_dir"
                chmod 700 "$retained_dir"
            fi
        done
    fi
    if getent group personal-vault >/dev/null; then groupdel personal-vault; fi
    rm -f "$SSHCONF"
    sshd -t
    systemctl reload ssh
    rm -f "$NGINXLINK" "$NGINXCONF" /etc/nginx/conf.d/personal-vault-limits.conf
    nginx -t
    systemctl reload nginx
    systemctl disable --now personal-vault-firewall.service 2>/dev/null || true
    firewall_remove
    rm -f "$UNIT" /etc/systemd/system/personal-vault-firewall.service /etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx
    systemctl daemon-reload
    # Keep certbot certificate/account untouched; the user can explicitly manage it later.
    rm -rf -- "$LIB" "$CONF"
    rm -f "$MANAGER"
    if [ "$MODE" = keep ]; then
        log "已卸载；文件保留在 $BASE/files，数据库保留在 $STATE。账户配置备份：$backup"
        printf 'Nginx、certbot及系统依赖包未卸载；证书账户/原证书、数据目录和运行日志保留。\n'
        printf '不会自动清空文件或重用保留目录。若重装，请先核对并迁移数据，不要盲目删除。\n'
    else
        rm -rf --one-file-system -- "$BASE" "$STATE" "$backup"
        rm -rf -- /etc/letsencrypt/renewal/personal-vault.conf /var/log/personal-vault* 2>/dev/null || true
        certbot delete --cert-name personal-vault --non-interactive >/dev/null 2>&1 || true
        log '已完全卸载：服务、账户、上传文件、数据库、证书及备份全部删除。'
        printf 'Nginx、certbot及系统依赖包未卸载；certbot账户保留。\n'
    fi
}
#═══════════════════════════════════════════════════════════════
# 下面的磁力下载中枢段(vault-download-hub.sh v1.2 全函数并入) 
#═══════════════════════════════════════════════════════════════


#──────── 可调参数(换机器改这里) ────────
DOMAIN="vault.example.com"   # ← 改成你的域名
NGINX_CONF="/etc/nginx/sites-enabled/personal-vault"
AUTH_USER="${AUTH_USER:-vaultadmin}"   # ← 面板门禁用户名
AUTH_PASS="${AUTH_PASS:-}"             # ← 必须用 env AUTH_PASS=... 传入(至少16字符)
RPC_PORT=6800
BT_PORT=26881
UPLOAD_LIMIT="250K"                    # 分享(做种/上传)限速 — 用户拍板; "0"=不限
DOWNLOAD_LIMIT="0"                     # 下载不限速 — 用户拍板
DL_DIR="/srv/personal-vault/files/下载"
SECRET_FILE="/etc/aria2/rpc-secret.txt"
CONF_FILE="/etc/aria2/aria2.conf"
SESSION_DIR="/var/lib/aria2-session"
LOG_DIR="/var/log/aria2"
ARIANG_DIR="/var/www/ariang"
HTPASSWD_FILE="/etc/nginx/htpasswd-ariang"
FALLBACK_TRACKERS="udp://tracker.opentrackr.org:1337/announce,udp://open.stealth.si:80/announce,udp://tracker.torrent.eu.org:451/announce,udp://open.demonii.com:1337/announce,udp://open.tracker.cl:1337/announce,udp://exodus.desync.com:6969/announce,udp://tracker.qu.ax:6969/announce,udp://explodie.org:6969/announce,udp://tracker-udp.gbitt.info:80/announce,http://tracker2.dler.org:80/announce"
#────────────────────────────────────────

ok(){  echo "  ✓ $*"; }
warn(){ echo "  ⚠ $*"; }

preflight(){
  echo "[0/8] 文件柜体检(装中枢前先验柜)"
  [ "$(id -u)" = 0 ] || die "请 root 运行"
  local MISS=0
  id hjm >/dev/null 2>&1                || { warn "缺 hjm 用户(vault 服务账号)"; MISS=1; }
  getent group personal-vault >/dev/null || { warn "缺 personal-vault 组"; MISS=1; }
  [ -d /srv/personal-vault/files ]       || { warn "缺文件区 /srv/personal-vault/files"; MISS=1; }
  [ -f "$NGINX_CONF" ]                   || { warn "缺 nginx 柜配置 $NGINX_CONF"; MISS=1; }
  systemctl is-active --quiet personal-vault 2>/dev/null && ok "文件柜服务在跑 ✓" || { warn "personal-vault 服务未运行"; MISS=1; }
  if [ "$MISS" = 1 ]; then
    cat <<'MISSMSG'

  ════════════════════════════════════════════════════
   ✗ 未检出文件柜(personal-vault) — 中枢没有柜可挂!
   本脚本只是"给柜子加装下载中枢", 不负责造柜。
   正确姿势: 先在目标机部署文件柜(vault 本体一键件),
   再回来跑: bash vault-download-hub.sh install
  ════════════════════════════════════════════════════
MISSMSG
    exit 1
  fi
  command -v python3 >/dev/null || die "缺 python3 (apt install python3)"
  ok "前置检查通过(柜在/hjm/组/文件区/nginx conf)"
}

install_deps(){
  echo "[1/8] 依赖安装"
  if ! command -v aria2c >/dev/null; then
    apt-get -o DPkg::Lock::Timeout=120 install -y aria2 >/dev/null 2>&1 && ok "aria2 已装" || die "aria2 安装失败"
  else ok "aria2 $(aria2c --version|head -1|awk '{print $3}') 已在"; fi
  command -v unzip >/dev/null || apt-get -o DPkg::Lock::Timeout=120 install -y unzip >/dev/null 2>&1
  command -v curl >/dev/null || apt-get -o DPkg::Lock::Timeout=120 install -y curl >/dev/null 2>&1
  ok "依赖就绪"
}

make_dirs(){
  echo "[2/8] 目录落位"
  install -d -m 2770 -o hjm -g personal-vault "$DL_DIR" || die "下载目录建失败"
  chmod g+s "$DL_DIR"
  install -d -m 750 -o hjm -g personal-vault "$SESSION_DIR"
  install -d -m 750 -o hjm -g personal-vault "$SESSION_DIR/dht-cache"
  install -d -m 750 -o root -g personal-vault /etc/aria2   # 新机首装必踩坑修复(166老目录遮丑多年)
  install -d -m 750 -o hjm -g personal-vault "$LOG_DIR"
  touch "$SESSION_DIR/aria2.session" && chown hjm:personal-vault "$SESSION_DIR/aria2.session"
  ok "下载/会话/DHT缓存/日志 全部落位"
}

gen_secret(){
  echo "[3/8] RPC 密钥"
  if [ -s "$SECRET_FILE" ]; then
    warn "密钥已存在,保留不动(幂等)"
  else
    openssl rand -base64 24 2>/dev/null | tr -d '\n' > "$SECRET_FILE" || die "密钥生成失败"
    ok "新密钥已生成"
  fi
  chown root:personal-vault "$SECRET_FILE"; chmod 640 "$SECRET_FILE"   # 640! 600=engine读不了(血案在案)
}

write_conf(){
  echo "[4/8] aria2 配置"
  if [ -f "$CONF_FILE" ]; then
    warn "$CONF_FILE 已存在,保留不动(手工调过的尊重现状)"
  else
    local TRACKERS
    TRACKERS=$(curl -s -m 15 "https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt" | grep -vE '^#|^$' | head -20 | paste -sd,)
    [ -n "$TRACKERS" ] || TRACKERS="$FALLBACK_TRACKERS"
    cat > "$CONF_FILE" <<'CONF'
# 磁力/BT/HTTP 下载中枢 — vault-download-hub.sh 生成
dir=__DL__
enable-rpc=true
rpc-secret=__SECRET__
rpc-listen-port=__RPCPORT__
rpc-listen-all=false
listen-port=__BT__
bt-max-peers=120
bt-enable-lpd=false
bt-save-metadata=true
follow-torrent=true
bt-tracker=__TRACKERS__
bt-tracker-connect-timeout=10
dht-file-path=__SESS__/dht-cache/dht.dat
dht-file-path6=__SESS__/dht-cache/dht6.dat
max-overall-download-limit=__DLLIM__
max-overall-upload-limit=__UPLIM__
input-file=__SESS__/aria2.session
save-session=__SESS__/aria2.session
save-session-interval=30
log=__LOG__/aria2.log
log-level=info
CONF
    sed -i "s|__DL__|$DL_DIR|; s|__SECRET__|$(cat "$SECRET_FILE")|; s|__RPCPORT__|$RPC_PORT|; s|__BT__|$BT_PORT|; s|__SESS__|$SESSION_DIR|g; s|__LOG__|$LOG_DIR|; s|__TRACKERS__|$TRACKERS|; s|__DLLIM__|$DOWNLOAD_LIMIT|; s|__UPLIM__|$UPLOAD_LIMIT|" "$CONF_FILE"
    chown root:personal-vault "$CONF_FILE"; chmod 640 "$CONF_FILE"
    ok "conf 落位(tracker $(echo "$TRACKERS"|tr ',' '\n'|wc -l) 条注入)"
  fi
}

write_units(){
  echo "[5/8] systemd 单元+磁盘保险"
  cat > /etc/systemd/system/aria2-vault.service <<'UNIT'
[Unit]
Description=aria2 download engine for personal-vault
After=network.target
[Service]
User=hjm
Group=personal-vault
Environment=HOME=/var/lib/aria2-session
ExecStart=/usr/bin/aria2c --conf-path=/etc/aria2/aria2.conf --daemon=false
Restart=on-failure
RestartSec=5
UMask=0007
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/srv/personal-vault/files /var/lib/aria2-session /var/log/aria2
MemoryMax=512M
[Install]
WantedBy=multi-user.target
UNIT
  cat > /usr/local/bin/aria2-disk-guard.sh <<'GUARD'
#!/bin/bash
AVAIL=$(df /srv/personal-vault/files --output=avail | tail -1)
AVAIL_G=$(( AVAIL/1048576 ))
if [ "$AVAIL_G" -lt 5 ]; then
  SECRET=$(cat /etc/aria2/rpc-secret.txt)
  curl -s -m 5 -X POST http://127.0.0.1:6800/jsonrpc \
    -H "Content-Type: application/json" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":\"guard\",\"method\":\"aria2.pauseAll\",\"params\":[\"token:$SECRET\"]}" >/dev/null
  echo "$(date '+%F %T') 剩余${AVAIL_G}G<5G → 已暂停全部下载任务" >> /var/log/aria2/disk-guard.log
fi
GUARD
  chmod +x /usr/local/bin/aria2-disk-guard.sh
  cat > /etc/systemd/system/aria2-disk-guard.timer <<'TIMER'
[Unit]
Description=aria2 disk guard hourly
[Timer]
OnCalendar=hourly
Persistent=true
[Install]
WantedBy=timers.target
TIMER
  cat > /etc/systemd/system/aria2-disk-guard.service <<'SVC'
[Unit]
Description=aria2 disk guard
[Service]
Type=oneshot
ExecStart=/usr/local/bin/aria2-disk-guard.sh
SVC
  systemctl daemon-reload
  systemctl enable --now aria2-vault.service aria2-disk-guard.timer >/dev/null 2>&1
  sleep 4
  systemctl is-active --quiet aria2-vault && ok "引擎已起(RPC:$RPC_PORT)" || die "引擎没起来 — journalctl -u aria2-vault 查"
  systemctl is-active --quiet aria2-disk-guard.timer && ok "磁盘保险已挂(<5G自动暂停)"
}

install_ariang(){
  echo "[6/8] AriaNg 前端"
  local VER
  VER=$(curl -s -m 12 https://api.github.com/repos/mayswind/AriaNg/releases/latest | grep -oE '"tag_name": "[^"]+"' | cut -d'"' -f4)
  [ -n "$VER" ] || VER="1.3.15"
  if [ -f "$ARIANG_DIR/index.html" ] && [ "$(cat "$ARIANG_DIR/.version" 2>/dev/null)" = "$VER" ]; then
    ok "AriaNg $VER 已在(幂等跳过)"
  else
    mkdir -p "$ARIANG_DIR"
    curl -sL -m 90 -o /tmp/ariang.zip "https://github.com/mayswind/AriaNg/releases/download/$VER/AriaNg-$VER.zip" || die "AriaNg 下载失败"
    unzip -q -o /tmp/ariang.zip -d "$ARIANG_DIR/" && rm -f /tmp/ariang.zip
    echo "$VER" > "$ARIANG_DIR/.version"
    chown -R root:www-data "$ARIANG_DIR"
    find "$ARIANG_DIR" -type d -exec chmod 755 {} \;
    find "$ARIANG_DIR" -type f -exec chmod 644 {} \;
    ok "AriaNg $VER 落位 $ARIANG_DIR"
  fi
}

install_auth(){
  echo "[7/8] 面板门禁"
  if [ -f "$HTPASSWD_FILE" ]; then
    warn "htpasswd 已存在,保留不动"
  else
    # 公开版: 密码不能写死在脚本里 — 环境变量传入或现场交互输入
    if [ -z "$AUTH_PASS" ]; then
      ask AUTH_PASS '设置 AriaNg 面板密码（≥8字符，输入时明文显示）'
      [ "${#AUTH_PASS}" -ge 8 ] || die '密码至少8字符'
    fi
    echo "$AUTH_USER:$(openssl passwd -apr1 "$AUTH_PASS")" > "$HTPASSWD_FILE" || die "htpasswd 生成失败"
    chown root:www-data "$HTPASSWD_FILE"; chmod 640 "$HTPASSWD_FILE"
    ok "门禁就位(用户 $AUTH_USER / naive 同款)"
  fi
}

patch_nginx(){
  echo "[8/8] nginx 注入(红线区手术:先备份+最小diff+nginx -t)"
  if grep -q "location /ariang/" "$NGINX_CONF"; then
    warn "location 块已在,跳过(幂等)"
  else
    local BAK="/etc/nginx/personal-vault.bak-$(date +%Y%m%d-%H%M%S)"
    cp "$NGINX_CONF" "$BAK" && ok "备份: $BAK"
    NGINX_CONF="$NGINX_CONF" HTPASSWD_FILE="$HTPASSWD_FILE" python3 <<'PYEOF'
import os
p = os.environ["NGINX_CONF"]; hf = os.environ["HTPASSWD_FILE"]
c = open(p).read()
block = """
    # ==== aria2 下载中枢 (vault-download-hub.sh) ====
    location /ariang/ {
        auth_basic "vault-ariang";
        auth_basic_user_file HTPASSWD;
        alias ARIANGDIR/;
        index index.html;
        add_header X-Content-Type-Options nosniff always;
    }
    location = /ariang {
        return 301 /ariang/;
    }
    location /jsonrpc {
        auth_basic "vault-ariang";
        auth_basic_user_file HTPASSWD;
        proxy_pass http://127.0.0.1:RPCPORT/jsonrpc;
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_read_timeout 3600s;
        proxy_request_buffering off;
    }
    # ==== end aria2 ====
""".replace("HTPASSWD", hf).replace("RPCPORT", "6800").replace("ARIANGDIR", "/var/www/ariang")
marker = "    location / {\n"
assert c.count(marker) == 1, "锚点 location / 异常,人工检查!"
c2 = c.replace(marker, block + "\n" + marker)
open(p, "w").write(c2)
print("  location 注入 ✓")
PYEOF
    if nginx -t 2>/dev/null; then
      systemctl reload nginx && ok "nginx -t ✓ reload ✓"
    else
      cp "$BAK" "$NGINX_CONF"; warn "nginx -t 不过 → 已自动还原备份"; die "nginx 注入失败(自动回滚)"
    fi
  fi
  echo "[附] BT 入站口 $BT_PORT"
  if iptables -S INPUT | grep -q "dport $BT_PORT"; then
    ok "$BT_PORT 口已在"
  else
    N=$(iptables -S INPUT | grep -n "RELATED,ESTABLISHED" | cut -d: -f1 || true)
    iptables -I INPUT ${N:-1} -p tcp -m tcp --dport $BT_PORT -m comment --comment "aria2-bt-download" -j ACCEPT
    command -v netfilter-persistent >/dev/null && netfilter-persistent save >/dev/null 2>&1 || true
    ok "$BT_PORT 口已开+落盘(云层零改动)"
  fi
  systemctl restart aria2-vault; sleep 4
  systemctl is-active --quiet aria2-vault && ok "引擎带 BT 口重启完毕" || die "重启失败"
}

card(){
  local SEC
  SEC=$(cat "$SECRET_FILE")
  local B64
  B64=$(printf '%s' "$SEC" | base64 -w0 | tr '+/' '-_' | tr -d '=')
  echo ""
  echo "════════════════ 部署完成 ════════════════"
  echo "  面板:   https://$DOMAIN/ariang/"
  echo "  门禁:   $AUTH_USER / $AUTH_PASS (浏览器记住免输)"
  echo "  密钥:   cat $SECRET_FILE"
  echo "  一键配置: https://$DOMAIN/ariang/#!/settings/rpc/set/https/$DOMAIN/443/jsonrpc/$B64"
  echo "          (收藏此链接, 换浏览器/手机打开即自动写入RPC密钥)"
  echo "  落盘:   $DL_DIR (文件柜'下载'文件夹自动可见)"
  echo "  BT口:   $BT_PORT/tcp (唯一例外口,回滚见下)"
  echo "  保险:   剩余<5G自动暂停(小时巡)"
  echo "  ────────────────────────────────"
  echo "  回滚:   菜单→卸载(保留文件) / 命令行 hub-rollback"
  echo "══════════════════════════════════════════"
}

hub_do_install(){
  hub_sync_domain
  preflight; install_deps; make_dirs; gen_secret; write_conf; write_units; install_ariang; install_auth; patch_nginx; card
}

hub_do_verify(){
  hub_sync_domain
  local PASS=0 FAIL=0 SEC
  SEC=$(cat "$SECRET_FILE" 2>/dev/null)
  chk(){ local r=$1; if [ "$r" = 0 ]; then ok "$2"; PASS=$((PASS+1)); else echo "  ✗ $2"; FAIL=$((FAIL+1)); fi }
  systemctl is-active --quiet aria2-vault;          chk $? "aria2 引擎"
  systemctl is-active --quiet aria2-disk-guard.timer; chk $? "磁盘保险"
  ss -tln | grep -q ":$RPC_PORT ";                  chk $? "RPC 本地口 $RPC_PORT"
  ss -tln | grep -q ":$BT_PORT ";                   chk $? "BT 入站口 $BT_PORT"
  [ "$(curl -sk -m 10 -o /dev/null -w '%{http_code}' "https://$DOMAIN/ariang/")" = 401 ]; chk $? "面板无凭据→401"
  [ "$(curl -sk -m 10 -u "$AUTH_USER:$AUTH_PASS" -o /dev/null -w '%{http_code}' "https://$DOMAIN/ariang/")" = 200 ]; chk $? "面板有凭据→200"
  curl -sk -m 10 -u "$AUTH_USER:$AUTH_PASS" -X POST "https://$DOMAIN/jsonrpc" \
    -H "Content-Type: application/json" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":\"v\",\"method\":\"aria2.getVersion\",\"params\":[\"token:$SEC\"]}" | grep -q '"version"'; chk $? "RPC 全链(凭据+secret)"
  iptables -S INPUT | grep -q "$BT_PORT";           chk $? "防火墙白名单条目"
  echo ""
  echo "体检: $PASS 过 / $FAIL 挂 $([ $FAIL = 0 ] && echo '→ 全绿 ✓')"
}

hub_do_rollback(){
  echo "秒回滚开始(数据不动)"
  local BAK
  BAK=$(ls -1t /etc/nginx/personal-vault.bak-* 2>/dev/null | head -1)
  if [ -n "$BAK" ]; then
    cp "$BAK" "$NGINX_CONF" && nginx -t 2>/dev/null && systemctl reload nginx \
      && ok "nginx 已还原($BAK)" || warn "nginx 还原异常,人工查"
  else warn "无备份可还原"; fi
  systemctl disable --now aria2-vault.service aria2-disk-guard.timer >/dev/null 2>&1
  rm -f /etc/systemd/system/aria2-vault.service /etc/systemd/system/aria2-disk-guard.{service,timer}
  systemctl daemon-reload
  iptables -D INPUT -p tcp -m tcp --dport $BT_PORT -m comment --comment "aria2-bt-download" -j ACCEPT 2>/dev/null
  command -v netfilter-persistent >/dev/null && netfilter-persistent save >/dev/null 2>&1 || true
  ok "服务已撤/口子已关(aria2 conf+secret+下载文件原样保留)"
  echo "回滚完毕 — 系统回到装中枢之前,文件柜本体不受影响"
}


# hub 域名自适配: 柜已装(install.json有domain)则用柜域名, 否则用中枢参数区默认
hub_sync_domain(){
  if [ -f /etc/personal-vault/install.json ]; then
    local JD
    JD=$(python3 -c "import json;print(json.load(open('/etc/personal-vault/install.json')).get('domain',''))" 2>/dev/null)
    [ -n "$JD" ] && DOMAIN="$JD" && ok "域名取自文件柜安装记录: $DOMAIN"
  fi
}

show_menu(){
    WORK=$(mktemp -d)
    local runner="$WORK/menu-runner.sh" choice action rc
    cp -- "$(readlink -f -- "${BASH_SOURCE[0]}")" "$runner";chmod 700 "$runner"
    while true; do
        printf 'HTTPS端口自动检测版 | 默认443，冲突推荐空闲备用端口 | Ubuntu 20.04及以上\n'
        if [ -f "$CONF/.managed" ]; then printf '发现安装记录（含未完成安装）\n';else printf '未发现本脚本安装记录\n';fi
        printf '\n  1. 安装网页文件柜 + SFTP\n  2. 安装磁力下载中枢（需先装文件柜）\n  3. 修改网页 / SFTP 密码\n  4. 查看连接信息\n  5. 查看服务状态\n  6. 下载中枢体检\n  7. 卸载（保留文件）\n  8. 退出\n\n'
        ask choice '请输入 1–8' 8
        case "$choice" in
          1) action=install;;2) action=hub-install;;3) action=passwords;;4) action=info;;5) action=status;;6) action=hub-verify;;7) action=uninstall;;
          8) printf '已退出。\n';return 0;;*) printf '无效选项，请重新输入。\n';continue;;
        esac
        if bash "$runner" "$action"; then printf '\n操作结束，返回菜单。\n';else rc=$?;printf '\n操作失败或取消（%s），请查看上方提示。\n' "$rc";fi
    done
}
usage(){
    cat <<'EOF'
私人文件柜+磁力下载中枢 二合一脚本（与现有原生Nginx网站共存，Ubuntu 20.04及以上，x86_64/ARM64）
  sudo bash filecabinet-setup.sh             中文菜单
  sudo bash filecabinet-setup.sh install     安装文件柜+SFTP
  sudo bash filecabinet-setup.sh hub-install 安装磁力下载中枢(先有柜)
  sudo bash filecabinet-setup.sh hub-verify  下载中枢体检
  sudo bash filecabinet-setup.sh hub-rollback 中枢秒回滚
  sudo bash filecabinet-setup.sh install     安装
  sudo personal-vault                    安装后管理菜单
  sudo personal-vault passwords          修改密码
  sudo personal-vault info               查看连接信息
  sudo personal-vault status             查看服务状态
  sudo personal-vault uninstall          卸载，保留上传文件和数据库
  bash filecabinet-setup.sh help          帮助
保留原网站，新增独立域名；不迁移已有文件柜；不支持宝塔/Apache/Caddy。
不包含博客备份；无无人值守自动更新。
EOF
}
TITLE='文件柜协议安装脚本（由 孤海独舟 制作）'
SITE='Personal Vault + Download Hub'
main(){
    local action=${1:-menu}
    case "$action" in firewall-apply|firewall-remove) ;; *) printf '\n\033[1;32m=== %s ===\033[0m\n\033[0;32m%s\033[0m\n' "$TITLE" "$SITE";;esac
    case "$action" in help|-h|--help) usage;return;;esac
    require_root
    case "$action" in
      menu) show_menu;;install) install_app;;passwords) change_passwords;;info) connection_info;;status) status_app;;uninstall) uninstall_app;;
      firewall-apply) firewall_apply;;firewall-remove) firewall_remove;;
      hub-install) hub_do_install;;hub-verify) hub_do_verify;;hub-rollback) hub_do_rollback;;
      *) die '未知命令，请用help。';;
    esac
}
if [[ ${BASH_SOURCE[0]} = "$0" ]];then main "$@";fi
