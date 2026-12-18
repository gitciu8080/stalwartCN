#!/usr/bin/env sh
# shellcheck shell=dash

#
# SPDX-FileCopyrightText: 2020 Stalwart Labs LLC <hello@stalw.art>
#
# SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-SEL
#

# Stalwart 安装脚本 —— 基于 rustup 安装脚本修改。

set -e
set -u

readonly BASE_URL="${STALWART_BASE_URL:-https://github.com/gitciu8080/stalwartCN/releases/latest/download}"

main() {
    local _arg
    for _arg in "$@"; do
        case "$_arg" in
            -h|--help)
                print_usage
                exit 0
                ;;
        esac
    done

    downloader --check
    need_cmd uname
    need_cmd mktemp
    need_cmd chmod
    need_cmd chown
    need_cmd mkdir
    need_cmd rm
    need_cmd tar
    need_cmd cp
    need_cmd mv
    need_cmd hostname

    # 需要 root 权限
    if [ "$(id -u)" -ne 0 ]; then
        err "❌ 安装失败：此程序需要以 root 身份运行。"
    fi

    # 检测操作系统
    local _os _uname _account
    _uname="$(uname)"
    case "$_uname" in
        Linux)   _os="linux"; _account="stalwart" ;;
        Darwin)  _os="macos"; _account="_stalwart" ;;
        FreeBSD) _os="freebsd"; _account="stalwart" ;;
        *)       err "❌ 安装失败：不支持的操作系统：$_uname" ;;
    esac

    if [ "$_os" = "linux" ]; then
        if ! id -u "$_account" > /dev/null 2>&1; then
            need_cmd useradd
        fi
        if ! check_cmd systemctl; then
            local _dep
            for _dep in start-stop-daemon update-rc.d service; do
                if ! check_cmd "$_dep"; then
                    err "❌ 安装失败：未找到 systemd 且缺少 '$_dep'（Debian 请安装 'init-system-helpers' 和 'sysvinit-utils'）。请使用 Debian 风格的 init.d 系统或 Docker 镜像。"
                fi
            done
            for _dep in /etc/init.d /lib/lsb/init-functions /lib/init/vars.sh; do
                if [ ! -e "$_dep" ]; then
                    err "❌ 安装失败：未找到 systemd 且缺少 '$_dep'（Debian 请安装 'initscripts' 和 'sysvinit-utils'）。请使用 Debian 风格的 init.d 系统或 Docker 镜像。"
                fi
            done
        fi
    fi

    # 解析命令行参数
    local _prefix=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                print_usage
                exit 0
                ;;
            --*|-*)
                err "❌ 未知参数：$1（请尝试 --help）"
                ;;
            *)
                if [ -n "$_prefix" ]; then
                    err "❌ 只允许指定一个安装前缀参数，当前传入：$_prefix $1"
                fi
                _prefix="$1"
                ;;
        esac
        shift
    done

    # 计算安装路径 —— 默认遵循 FHS 标准，指定自定义前缀时采用独立目录布局
    local _bin_dir _bin_file _conf_dir _log_dir _data_dir _env_file _config_file
    if [ -z "$_prefix" ]; then
        _bin_dir="/usr/local/bin"
        _log_dir="/var/log/stalwart"
        if [ "$_os" = "freebsd" ]; then
            # hier(7)：第三方配置位于 /usr/local/etc，
            # 可变数据位于 /var/db
            _conf_dir="/usr/local/etc/stalwart"
            _data_dir="/var/db/stalwart"
        else
            _conf_dir="/etc/stalwart"
            _data_dir="/var/lib/stalwart"
        fi
    else
        _bin_dir="${_prefix}/bin"
        _conf_dir="${_prefix}/etc"
        _log_dir="${_prefix}/logs"
        _data_dir="${_prefix}/data"
    fi
    _bin_file="${_bin_dir}/stalwart"
    _config_file="${_conf_dir}/config.json"
    _env_file="${_conf_dir}/stalwart.env"

    local _upgrade=""
    if [ -e "$_config_file" ]; then
        _upgrade="1"
    fi

    # 检测系统架构
    get_architecture || return 1
    local _arch="$RETVAL"
    assert_nz "$_arch" "arch"

    # 下载并安装二进制文件
    say "⏳ 正在下载适用于 ${_arch} 的 Stalwart..."
    local _tmp _tar
    _tmp="$(mktemp -d)"
    _tar="${_tmp}/stalwart.tar.gz"
    ensure downloader "${BASE_URL}/stalwart-${_arch}.tar.gz" "$_tar" "$_arch"
    ensure downloader "${BASE_URL}/stalwart-${_arch}.tar.gz.sha256" "${_tar}.sha256" "$_arch" \
        "❌ 安装失败：发布版本中缺少 stalwart-${_arch}.tar.gz 的校验和文件。"
    if ! verify_sha256 "$_tar" "${_tar}.sha256" "stalwart-${_arch}.tar.gz"; then
        ignore rm -rf "$_tmp"
        exit 1
    fi
    ensure tar zxf "$_tar" -C "$_tmp"

    # 创建服务账户
    create_account "$_os" "$_account"

    # 创建目录
    ensure mkdir -p "$_bin_dir" "$_conf_dir" "$_log_dir" "$_data_dir"

    ensure cp "${_tmp}/stalwart" "${_bin_file}.new"
    ensure chmod 0755 "${_bin_file}.new"
    ensure mv -f "${_bin_file}.new" "$_bin_file"
    ensure rm -rf "$_tmp"

    # 若环境变量文件不存在则创建（重新安装时保留用户修改）
    if [ ! -e "$_env_file" ]; then
        say "📝 正在写入环境变量文件 ${_env_file}..."
        write_env_file "$_env_file"
    fi

    # 设置所有权和权限
    say "🔐 正在设置权限..."
    ensure chown "${_account}:${_account}" "$_conf_dir" "$_log_dir" "$_data_dir"
    ensure chmod 0750 "$_conf_dir" "$_log_dir" "$_data_dir"
    ensure chown "root:${_account}" "$_env_file"
    ensure chmod 0640 "$_env_file"

    # 安装并启动服务
    say "🚀 正在启动服务..."
    local _service_type=""
    case "$_os" in
        linux)
            if check_cmd systemctl; then
                create_service_linux_systemd "$_bin_file" "$_config_file" "$_env_file" "$_account" "$_conf_dir" "$_data_dir" "$_log_dir"
                _service_type="systemd"
            else
                create_service_linux_initd "$_bin_file" "$_config_file" "$_env_file" "$_account" "$_log_dir"
                _service_type="initd"
            fi
            ;;
        macos)
            create_service_macos "$_bin_file" "$_config_file" "$_env_file" "$_account"
            _service_type="launchd"
            ;;
        freebsd)
            create_service_freebsd "$_bin_file" "$_config_file" "$_env_file" "$_account" "$_log_dir"
            _service_type="rcd"
            ;;
    esac

    # 完成提示信息
    local _host _port
    _host="$(hostname -f 2>/dev/null || hostname)"
    _port="$(sed -n 's/^STALWART_RECOVERY_MODE_PORT=\([0-9][0-9]*\).*/\1/p' "$_env_file" 2>/dev/null | tail -n 1)"
    say ""
    if [ -n "$_upgrade" ]; then
        say "🎉 升级完成！服务已使用新的二进制文件重启。"
        say ""
        if [ "$_service_type" = "systemd" ]; then
            say_systemd_paths
        fi
        return 0
    fi
    say "🎉 安装完成！"
    say ""
    say "Stalwart 当前正以引导模式（bootstrap mode）运行。启动时已生成临时管理员"
    say "密码并输出到了服务日志中。"
    say ""
    say "👉 如需查找该密码，请查看服务日志："
    case "$_service_type" in
        systemd)
            say "     journalctl -u stalwart -n 200 | grep -A8 'bootstrap mode'"
            ;;
        initd)
            say "     grep -A8 'bootstrap mode' ${_log_dir}/stalwart.log"
            ;;
        launchd)
            say "     sudo log show --predicate 'process == \"stalwart\"' --last 5m"
            ;;
        rcd)
            say "     grep -A8 'bootstrap mode' ${_log_dir}/stalwart.log"
            ;;
    esac
    say ""
    say "   或者在 ${_env_file} 中设置 STALWART_RECOVERY_ADMIN=admin:<password>"
    say "   并重启服务，以指定固定的管理员凭据。"
    say ""
    say "   请访问以下地址完成初始化配置：http://${_host}:${_port:-8080}/admin"
    say ""
    if [ "$_service_type" = "systemd" ]; then
        say_systemd_paths
    fi

    return 0
}

print_usage() {
    cat <<'EOF'
用法：install.sh [PREFIX]

将 Stalwart 安装到标准 FHS 路径或指定的自定义前缀目录下。

选项：
  -h, --help  显示此帮助信息。

未指定 PREFIX 时，Stalwart 将安装到标准 FHS 路径：
  二进制文件  /usr/local/bin/stalwart
  配置文件    /etc/stalwart/config.json      （FreeBSD 为 /usr/local/etc/stalwart/config.json）
  环境变量    /etc/stalwart/stalwart.env     （FreeBSD 为 /usr/local/etc/stalwart/stalwart.env）
  日志目录    /var/log/stalwart/
  数据目录    /var/lib/stalwart/             （FreeBSD 为 /var/db/stalwart）

指定 PREFIX 时，将使用独立的目录布局：
  二进制文件  $PREFIX/bin/stalwart
  配置文件    $PREFIX/etc/config.json
  环境变量    $PREFIX/etc/stalwart.env
  日志目录    $PREFIX/logs/
  数据目录    $PREFIX/data/
EOF
}

write_env_file() {
    cat > "$1" <<'EOF'
# Stalwart 服务的环境变量配置。
# 取消注释并修改对应项以覆盖默认值。

# 覆盖 HTTP 响应中使用的主机名
#STALWART_HOSTNAME=mail.example.com

# 覆盖 OAuth、OIDC 和 JMAP 发现文档中发布的公开基础 URL。
# 仅支持协议、主机名和可选端口；不支持在路径前缀下部署 Stalwart。
#STALWART_PUBLIC_URL=https://mail.example.com

# 启动时启用引导 / 恢复模式。可选值：1、true。默认值：false。
#STALWART_RECOVERY_MODE=true

# 恢复模式下的日志级别。默认值：info。
#STALWART_RECOVERY_MODE_LOG_LEVEL=debug

# 恢复模式下使用的 HTTP 端口。默认值：8080。
#STALWART_RECOVERY_MODE_PORT=9090

# 固定的管理员凭据 —— 格式：username:password
# 默认值：生成临时随机密码并输出到日志中。
#STALWART_RECOVERY_ADMIN=admin:changeme

# 分配给此节点的集群角色。必须与集群注册表中定义的角色名称匹配。
# 单节点（非集群）部署请保持未设置。
#STALWART_ROLE=primary

# 在集群中运行时，此节点负责的推送通知分片（push-notification shard）。
#STALWART_PUSH_SHARD=1
EOF
}

create_account() {
    local _os="$1"
    local _account="$2"
    if id -u "$_account" > /dev/null 2>&1; then
        return 0
    fi
    say "🖥️  正在创建 '${_account}' 账户..."
    if [ "$_os" = "macos" ]; then
        local _last_uid _last_gid _uid _gid
        _last_uid="$(dscacheutil -q user | grep uid | awk '{print $2}' | sort -n | tail -n 1)"
        _last_gid="$(dscacheutil -q group | grep gid | awk '{print $2}' | sort -n | tail -n 1)"
        _uid="$((_last_uid+1))"
        _gid="$((_last_gid+1))"

        ensure dscl /Local/Default -create Groups/_stalwart
        ensure dscl /Local/Default -create Groups/_stalwart Password \*
        ensure dscl /Local/Default -create Groups/_stalwart PrimaryGroupID $_gid
        ensure dscl /Local/Default -create Groups/_stalwart RealName "Stalwart service"
        ensure dscl /Local/Default -create Groups/_stalwart RecordName _stalwart stalwart

        ensure dscl /Local/Default -create Users/_stalwart
        ensure dscl /Local/Default -create Users/_stalwart NFSHomeDirectory /var/empty
        ensure dscl /Local/Default -create Users/_stalwart Password \*
        ensure dscl /Local/Default -create Users/_stalwart PrimaryGroupID $_gid
        ensure dscl /Local/Default -create Users/_stalwart RealName "Stalwart service"
        ensure dscl /Local/Default -create Users/_stalwart RecordName _stalwart stalwart
        ensure dscl /Local/Default -create Users/_stalwart UniqueID $_uid
        ensure dscl /Local/Default -create Users/_stalwart UserShell /usr/bin/false

        ensure dscl /Local/Default -delete /Users/_stalwart AuthenticationAuthority
        ensure dscl /Local/Default -delete /Users/_stalwart PasswordPolicyOptions
    elif [ "$_os" = "freebsd" ]; then
        ensure pw useradd -n "$_account" -c "Stalwart service" -d /nonexistent -s /usr/sbin/nologin -w no
    else
        ensure useradd "$_account" -s /usr/sbin/nologin -M -r -U
    fi
}

config_store_dir() {
    local _config="$1" _json _type _path
    [ -r "$_config" ] || return 0
    _json="$(tr -d '\n\r' < "$_config")"
    _type="$(printf '%s' "$_json" | sed -n 's/.*"@type"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
    _path="$(printf '%s' "$_json" | sed -n 's/.*"path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
    case "$_path" in
        /) return 0 ;;
        /*) ;;
        *) return 0 ;;
    esac
    case "$_type" in
        RocksDb) printf '%s' "$_path" ;;
        Sqlite)
            _path="$(dirname "$_path")"
            [ "$_path" = "/" ] || printf '%s' "$_path"
            ;;
    esac
}

say_systemd_paths() {
    say "该服务仅可写入 /etc/systemd/system/stalwart.service 中"
    say "ReadWritePaths 列出的路径。如果数据存储、对象存储或备份"
    say "位于其他位置，请通过 drop-in 配置将其添加："
    say "     sudo systemctl edit stalwart.service"
    say "直接修改单元文件的其他更改将在升级时被覆盖。"
    say ""
}

create_service_linux_systemd() {
    local _bin="$1" _config="$2" _env="$3" _user="$4" _conf_dir="$5" _data_dir="$6" _log_dir="$7"
    local _unit="/etc/systemd/system/stalwart.service"
    local _protect_home="true" _path _store_dir _default_rw _rw_paths _kept_rw=""
    _store_dir="$(config_store_dir "$_config")"
    _default_rw="\"${_conf_dir}\" \"${_data_dir}\" \"${_log_dir}\""
    _rw_paths="$_default_rw"
    if [ -n "$_store_dir" ]; then
        _rw_paths="${_rw_paths} \"-${_store_dir}\""
    fi
    if [ -f "$_unit" ]; then
        _kept_rw="$(grep '^ReadWritePaths=' "$_unit" | grep -vF "ReadWritePaths=${_default_rw}" || true)"
    fi
    for _path in "$_bin" "$_conf_dir" "$_data_dir" "$_log_dir" "$_store_dir"; do
        case "$_path" in
            /home/*|/root/*|/run/user/*) _protect_home="false" ;;
        esac
    done
    case "$_kept_rw" in
        */home/*|*/root/*|*/run/user/*) _protect_home="false" ;;
    esac
    cat > "$_unit" <<EOF
[Unit]
Description=Stalwart
Conflicts=postfix.service sendmail.service exim4.service
After=network-online.target

[Service]
Type=notify
LimitNOFILE=65536
KillMode=process
KillSignal=SIGINT
Restart=on-failure
RestartSec=5
EnvironmentFile=-${_env}
ExecStart=${_bin} --config=${_config}
ExecReload=/bin/kill -HUP \$MAINPID
SyslogIdentifier=stalwart
User=${_user}
Group=${_user}
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
UMask=0077
NoNewPrivileges=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictNamespaces=true
PrivateTmp=true
PrivateDevices=true
ProtectClock=true
ProtectHostname=true
ProtectControlGroups=true
ProtectKernelLogs=true
ProtectKernelModules=true
ProtectKernelTunables=true
ProtectProc=invisible
ProcSubset=pid
ProtectHome=${_protect_home}
ProtectSystem=strict
ReadWritePaths=${_rw_paths}
${_kept_rw}
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged
SystemCallErrorNumber=EPERM

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable stalwart.service
    systemctl restart stalwart.service
}

create_service_linux_initd() {
    local _bin="$1" _config="$2" _env="$3" _user="$4" _log_dir="$5"
    local _start_opts _start_env=""
    if check_cmd setcap && setcap cap_net_bind_service=+ep "$_bin"; then
        _start_opts="--chuid ${_user}:${_user}"
    else
        _start_opts=""
        _start_env="export RUN_AS_USER=${_user} RUN_AS_GROUP=${_user}"
    fi
    local _output_opts _daemon_args
    if start-stop-daemon --help 2>&1 | grep -q -- '--output'; then
        _output_opts='--output $LOGFILE'
        _daemon_args='$DAEMON_ARGS'
    else
        _output_opts='--startas /bin/sh'
        _daemon_args='-c "exec $DAEMON $DAEMON_ARGS >> $LOGFILE 2>&1"'
    fi
    cat > /etc/init.d/stalwart <<EOF
#!/bin/sh
### BEGIN INIT INFO
# Provides:          stalwart
# Required-Start:    \$network
# Required-Stop:     \$network
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Stalwart Server
# Description:       Starts and stops the Stalwart Server
# Conflicts:         postfix sendmail exim4
### END INIT INFO

PATH=/sbin:/usr/sbin:/bin:/usr/bin

. /lib/init/vars.sh
. /lib/lsb/init-functions

DAEMON=${_bin}
DAEMON_ARGS="--config=${_config}"
ENV_FILE=${_env}
PIDFILE=/var/run/stalwart.pid
ULIMIT_NOFILE=65536
LOGFILE=${_log_dir}/stalwart.log

[ -x "\$DAEMON" ] || exit 0

if [ -r "\$ENV_FILE" ]; then
    set -a
    . "\$ENV_FILE"
    set +a
fi

ulimit -n \$ULIMIT_NOFILE
${_start_env}

do_start()
{
    start-stop-daemon --start --quiet --pidfile \$PIDFILE --exec \$DAEMON --test > /dev/null \\
        || return 1
    start-stop-daemon --start --quiet --pidfile \$PIDFILE --exec \$DAEMON \\
        --background --make-pidfile ${_output_opts} ${_start_opts} \\
        -- ${_daemon_args} \\
        || return 2
}

do_stop()
{
    start-stop-daemon --stop --quiet --retry=INT/30/KILL/5 --pidfile \$PIDFILE --name stalwart
    RETVAL="\$?"
    [ "\$RETVAL" = 2 ] && return 2
    start-stop-daemon --stop --quiet --oknodo --retry=0/30/KILL/5 --exec \$DAEMON
    [ "\$?" = 2 ] && return 2
    rm -f \$PIDFILE
    return "\$RETVAL"
}

case "\$1" in
  start)
    [ "\$VERBOSE" != no ] && log_daemon_msg "Starting Stalwart Server" "stalwart"
    do_start
    case "\$?" in
        0|1) [ "\$VERBOSE" != no ] && log_end_msg 0 ;;
        2)   [ "\$VERBOSE" != no ] && log_end_msg 1 ;;
    esac
    ;;
  stop)
    [ "\$VERBOSE" != no ] && log_daemon_msg "Stopping Stalwart Server" "stalwart"
    do_stop
    case "\$?" in
        0|1) [ "\$VERBOSE" != no ] && log_end_msg 0 ;;
        2)   [ "\$VERBOSE" != no ] && log_end_msg 1 ;;
    esac
    ;;
  status)
    status_of_proc "\$DAEMON" "stalwart" && exit 0 || exit \$?
    ;;
  restart)
    log_daemon_msg "Restarting Stalwart Server" "stalwart"
    do_stop
    case "\$?" in
      0|1)
        do_start
        case "\$?" in
            0) log_end_msg 0 ;;
            *) log_end_msg 1 ;;
        esac
        ;;
      *)
        log_end_msg 1
        ;;
    esac
    ;;
  reload|force-reload)
    log_daemon_msg "Reloading Stalwart Server" "stalwart"
    start-stop-daemon --stop --signal HUP --quiet --pidfile \$PIDFILE --name stalwart
    log_end_msg \$?
    ;;
  *)
    echo "Usage: /etc/init.d/stalwart {start|stop|status|restart|reload|force-reload}" >&2
    exit 3
    ;;
esac

exit 0
EOF
    ensure chmod +x /etc/init.d/stalwart
    if [ -d /etc/logrotate.d ]; then
        cat > /etc/logrotate.d/stalwart <<EOF
${_log_dir}/stalwart.log {
    su ${_user} ${_user}
    weekly
    rotate 4
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF
    fi
    ensure update-rc.d stalwart defaults
    service stalwart restart
}

create_service_macos() {
    local _bin="$1" _config="$2" _env="$3" _user="$4"
    local _plist="/Library/LaunchDaemons/stalwart.plist"

    # 移除之前安装遗留的 LaunchDaemons
    if [ -f "$_plist" ]; then
        launchctl bootout system/ "$_plist" 2>/dev/null || true
        rm -f "$_plist"
    fi

    # launchd 没有与 EnvironmentFile 等价的配置 —— 使用 sh 包装以加载环境变量文件
    cat > "$_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple Computer//DTD PLIST 1.0//EN"
    "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
    <dict>
        <key>Label</key>
        <string>stalwart</string>
        <key>ServiceDescription</key>
        <string>Stalwart</string>
        <key>UserName</key>
        <string>${_user}</string>
        <key>GroupName</key>
        <string>${_user}</string>
        <key>ProgramArguments</key>
        <array>
            <string>/bin/sh</string>
            <string>-c</string>
            <string>set -a; if [ -r "${_env}" ]; then . "${_env}"; fi; set +a; exec "${_bin}" --config="${_config}"</string>
        </array>
        <key>RunAtLoad</key>
        <true/>
        <key>KeepAlive</key>
        <true/>
    </dict>
</plist>
EOF
    chmod 0644 "$_plist"
    chown root:wheel "$_plist"
    launchctl bootout system/ "$_plist" 2>/dev/null || true
    launchctl bootstrap system/ "$_plist"
}

create_service_freebsd() {
    local _bin="$1" _config="$2" _env="$3" _user="$4" _log_dir="$5"
    ensure mkdir -p /usr/local/etc/rc.d
    cat > /usr/local/etc/rc.d/stalwart <<EOF
#!/bin/sh

# PROVIDE: stalwart
# REQUIRE: NETWORKING LOGIN
# KEYWORD: shutdown

. /etc/rc.subr

name="stalwart"
rcvar="stalwart_enable"
desc="Stalwart Server"

load_rc_config \$name

: \${stalwart_enable:="NO"}
: \${stalwart_runas_user:="${_user}"}
: \${stalwart_runas_group:="${_user}"}
: \${stalwart_config:="${_config}"}
: \${stalwart_envfile:="${_env}"}
: \${stalwart_logfile:="${_log_dir}/stalwart.log"}
: \${stalwart_fdlimit:="65536"}

pidfile="/var/run/stalwart.pid"
supervisor_pidfile="/var/run/stalwart_daemon.pid"
procname="${_bin}"
command="/usr/sbin/daemon"
command_args="-f -H -o \${stalwart_logfile} -p \${pidfile} -P \${supervisor_pidfile} ${_bin} --config=\${stalwart_config}"
sig_stop="INT"
extra_commands="reload"
sig_reload="HUP"
start_precmd="stalwart_precmd"

stalwart_precmd()
{
    # daemon(8) passes its environment through to the service
    if [ -r "\${stalwart_envfile}" ]; then
        set -a
        . "\${stalwart_envfile}"
        set +a
    fi

    # Stalwart binds its listeners as root, then setuid()s to this account
    export RUN_AS_USER="\${stalwart_runas_user}"
    export RUN_AS_GROUP="\${stalwart_runas_group}"

    ulimit -n "\${stalwart_fdlimit}"
}

run_rc_command "\$1"
EOF
    chmod +x /usr/local/etc/rc.d/stalwart
    ensure mkdir -p /usr/local/etc/newsyslog.conf.d
    cat > /usr/local/etc/newsyslog.conf.d/stalwart.conf <<EOF
${_log_dir}/stalwart.log ${_user}:${_user} 640 4 * \$W0D0 JC /var/run/stalwart_daemon.pid 1
EOF
    sysrc stalwart_enable=YES
    service stalwart stop > /dev/null 2>&1 || true
    service stalwart start
}


get_architecture() {
    local _ostype _cputype _bitness _arch _clibtype
    _ostype="$(uname -s)"
    _cputype="$(uname -m)"
    _clibtype="gnu"

    if [ "$_ostype" = Linux ]; then
        if [ "$(uname -o)" = Android ]; then
            _ostype=Android
        fi
        if ldd --version 2>&1 | grep -q 'musl'; then
            _clibtype="musl"
        fi
    fi

    if [ "$_ostype" = Darwin ] && [ "$_cputype" = i386 ]; then
        # Darwin 下的 `uname -m` 可能不准确
        if sysctl hw.optional.x86_64 | grep -q ': 1'; then
            _cputype=x86_64
        fi
    fi

    if [ "$_ostype" = Darwin ] && [ "$_cputype" = x86_64 ]; then
        if sysctl hw.optional.arm64 2>/dev/null | grep -q ': 1'; then
            _cputype=aarch64
        fi
    fi

    if [ "$_ostype" = SunOS ]; then
        # Solaris 和 illumos 目前在 "uname -s" 中都会返回 "SunOS"，
        # 因此使用 "uname -o" 来区分。这里使用系统 uname 的完整路径，
        # 以防用户在 PATH 中优先配置了 coreutils 的 uname（历史上它有时会返回错误的值）。
        if [ "$(/usr/bin/uname -o)" = illumos ]; then
            _ostype=illumos
        fi

        # illumos 系统具有多架构用户态，"uname -m" 返回的是机器硬件名称，
        # 例如在 32 位和 64 位 x86 系统上都会返回 "i86pc"。
        # 检查当前运行内核支持的原生（最宽）指令集：
        if [ "$_cputype" = i86pc ]; then
            _cputype="$(isainfo -n)"
        fi
    fi

    case "$_ostype" in

        Android)
            _ostype=linux-android
            ;;

        Linux)
            check_proc
            _ostype=unknown-linux-$_clibtype
            _bitness=$(get_bitness)
            ;;

        FreeBSD)
            _ostype=unknown-freebsd
            ;;

        NetBSD)
            _ostype=unknown-netbsd
            ;;

        DragonFly)
            _ostype=unknown-dragonfly
            ;;

        Darwin)
            _ostype=apple-darwin
            ;;

        illumos)
            _ostype=unknown-illumos
            ;;

        MINGW* | MSYS* | CYGWIN* | Windows_NT)
            _ostype=pc-windows-gnu
            ;;

        *)
            err "无法识别的操作系统类型：$_ostype"
            ;;

    esac

    case "$_cputype" in

        i386 | i486 | i686 | i786 | x86)
            _cputype=i686
            ;;

        xscale | arm)
            _cputype=arm
            if [ "$_ostype" = "linux-android" ]; then
                _ostype=linux-androideabi
            fi
            ;;

        armv6l)
            _cputype=arm
            if [ "$_ostype" = "linux-android" ]; then
                _ostype=linux-androideabi
            else
                _ostype="${_ostype}eabihf"
            fi
            ;;

        armv7l | armv8l)
            _cputype=armv7
            if [ "$_ostype" = "linux-android" ]; then
                _ostype=linux-androideabi
            else
                _ostype="${_ostype}eabihf"
            fi
            ;;

        aarch64 | arm64)
            _cputype=aarch64
            ;;

        x86_64 | x86-64 | x64 | amd64)
            _cputype=x86_64
            ;;

        mips)
            _cputype=$(get_endianness mips '' el)
            ;;

        mips64)
            if [ "$_bitness" -eq 64 ]; then
                # 目前仅支持 n64 ABI
                _ostype="${_ostype}abi64"
                _cputype=$(get_endianness mips64 '' el)
            fi
            ;;

        ppc)
            _cputype=powerpc
            ;;

        ppc64)
            _cputype=powerpc64
            ;;

        ppc64le)
            _cputype=powerpc64le
            ;;

        s390x)
            _cputype=s390x
            ;;
        riscv64)
            _cputype=riscv64gc
            ;;
        *)
            err "未知的 CPU 类型：$_cputype"

    esac

    # 检测运行 32 位用户态的 64 位 Linux
    if [ "${_ostype}" = unknown-linux-gnu ] && [ "${_bitness}" -eq 32 ]; then
        case $_cputype in
            x86_64)
                if [ -n "${RUSTUP_CPUTYPE:-}" ]; then
                    _cputype="$RUSTUP_CPUTYPE"
                else {
                    # amd64 架构下的 32 位可执行文件 = x32
                    if is_host_amd64_elf; then {
                         echo "当前主机运行的是 x32 用户态；目前对 x32 的支持较差，" 1>&2
                         echo "且没有原生工具链 —— 您需要安装 i686 和/或 amd64 的多架构兼容支持，" 1>&2
                         echo "然后将环境变量 RUSTUP_CPUTYPE 分别设置为 i686 或 x86_64 后" 1>&2
                         echo "重新运行此脚本以选择其一。" 1>&2
                         echo 1>&2
                         echo "安装完成后，您可以通过运行以下命令添加 x32 目标：" 1>&2
                         echo "  rustup target add x86_64-unknown-linux-gnux32" 1>&2
                         exit 1
                    }; else
                        _cputype=i686
                    fi
                }; fi
                ;;
            mips64)
                _cputype=$(get_endianness mips '' el)
                ;;
            powerpc64)
                _cputype=powerpc
                ;;
            aarch64)
                _cputype=armv7
                if [ "$_ostype" = "linux-android" ]; then
                    _ostype=linux-androideabi
                else
                    _ostype="${_ostype}eabihf"
                fi
                ;;
            riscv64gc)
                err "不支持运行 32 位用户态的 riscv64"
                ;;
        esac
    fi

    # 检测缺少 Rust 构建所需 CPU 特性的 armv7，并回退到 arm。
    # 参见 https://github.com/rust-lang/rustup.rs/issues/587。
    if [ "$_ostype" = "unknown-linux-gnueabihf" ] && [ "$_cputype" = armv7 ]; then
        if ensure grep '^Features' /proc/cpuinfo | grep -q -v neon; then
            # 至少有一个处理器不支持 NEON。
            _cputype=arm
        fi
    fi

    _arch="${_cputype}-${_ostype}"

    RETVAL="$_arch"
}

check_proc() {
    # 通过检查 /proc/self/exe 符号链接来确认 /proc 是否可用
    # 此函数仅在 Linux 上运行
    if ! test -L /proc/self/exe ; then
        err "致命错误：无法找到 /proc/self/exe。/proc 是否已挂载？没有 /proc 无法继续安装。"
    fi
}

get_bitness() {
    need_cmd head
    # 仅依赖 coreutils 进行架构位数检测。
    # ELF 文件以 "\x7fELF" 开头，紧随其后的字节为：
    #   0x01 表示 32 位，
    #   0x02 表示 64 位。
    # 某些 shell（如 dash）内置的 printf 仅支持八进制转义序列，因此这里使用八进制。
    local _current_exe_head
    _current_exe_head=$(head -c 5 /proc/self/exe )
    if [ "$_current_exe_head" = "$(printf '\177ELF\001')" ]; then
        echo 32
    elif [ "$_current_exe_head" = "$(printf '\177ELF\002')" ]; then
        echo 64
    else
        err "未知的平台位数"
    fi
}

is_host_amd64_elf() {
    need_cmd head
    need_cmd tail
    # 仅依赖 coreutils 检测 ELF e_machine 字段。
    # 偏移 0x12 处的双字节字段表示 CPU 类型，
    # 这里只关心它是否为 0x3E（代表 amd64）。
    local _current_exe_machine
    _current_exe_machine=$(head -c 19 /proc/self/exe | tail -c 1)
    [ "$_current_exe_machine" = "$(printf '\076')" ]
}

get_endianness() {
    local cputype=$1
    local suffix_eb=$2
    local suffix_el=$3

    # 与 get_bitness() 类似，不依赖 od/hexdump 检测字节序。
    need_cmd head
    need_cmd tail

    local _current_exe_endianness
    _current_exe_endianness="$(head -c 6 /proc/self/exe | tail -c 1)"
    if [ "$_current_exe_endianness" = "$(printf '\001')" ]; then
        echo "${cputype}${suffix_el}"
    elif [ "$_current_exe_endianness" = "$(printf '\002')" ]; then
        echo "${cputype}${suffix_eb}"
    else
        err "未知的平台字节序"
    fi
}

say() {
    printf '%s\n' "$1"
}

err() {
    say "$1" >&2
    exit 1
}

need_cmd() {
    if ! check_cmd "$1"; then
        err "缺少必需命令 '$1'（未找到该命令）"
    fi
}

check_cmd() {
    command -v "$1" > /dev/null 2>&1
}

assert_nz() {
    if [ -z "$1" ]; then err "assert_nz $2"; fi
}

verify_sha256() {
    local _expected _actual=""
    _expected="$(head -n 1 "$2")"
    _expected="${_expected%% *}"
    case "$_expected" in
        *[!0-9a-f]*) _expected="" ;;
    esac
    if [ "${#_expected}" -ne 64 ]; then
        say "❌ 安装失败：$3 的校验和文件格式错误。" >&2
        return 1
    fi
    if check_cmd sha256sum; then
        _actual="$(sha256sum "$1")" || _actual=""
    elif check_cmd shasum; then
        _actual="$(shasum -a 256 "$1")" || _actual=""
    elif check_cmd sha256; then
        _actual="$(sha256 -q "$1")" || _actual=""
    elif check_cmd openssl; then
        _actual="$(openssl dgst -sha256 -r "$1")" || _actual=""
    else
        say "❌ 安装失败：需要 'sha256sum'、'shasum'、'sha256' 或 'openssl' 来校验下载文件。" >&2
        return 1
    fi
    _actual="${_actual%% *}"
    if [ -z "$_actual" ]; then
        say "❌ 安装失败：无法计算 $3 的 SHA-256 校验和。" >&2
        return 1
    fi
    if [ "$_actual" != "$_expected" ]; then
        say "❌ 安装失败：$3 的校验和不匹配，下载的文件可能已损坏或被篡改。" >&2
        return 1
    fi
}

# 运行不应失败的命令。如果命令执行失败，将立即终止并输出失败的命令。
ensure() {
    if ! "$@"; then err "命令执行失败：$*"; fi
}

# 封装 curl 或 wget。优先尝试 curl；若未安装，则改用 wget。
downloader() {
    local _dld
    local _not_found="${4-}"
    if [ -z "$_not_found" ]; then
        _not_found="❌ 未找到适用于平台 '${3-}' 的二进制文件，当前平台可能不受支持。"
    fi
    local _ciphersuites
    local _err
    local _status
    local _retry
    if check_cmd curl; then
        _dld=curl
    elif check_cmd wget; then
        _dld=wget
    else
        _dld='curl 或 wget' # 用于 need_cmd 的错误提示中
    fi

    if [ "$1" = --check ]; then
        need_cmd "$_dld"
    elif [ "$_dld" = curl ]; then
        check_curl_for_retry_support
        _retry="$RETVAL"
        get_ciphersuites_for_curl
        _ciphersuites="$RETVAL"
        if [ -n "$_ciphersuites" ]; then
            _err=$(curl $_retry --proto '=https' --tlsv1.2 --ciphers "$_ciphersuites" --silent --show-error --fail --location "$1" --output "$2" 2>&1)
            _status=$?
        else
            echo "警告：未强制启用强 TLS 加密套件，安全性可能有所降低"
            if ! check_help_for "$3" curl --proto --tlsv1.2; then
                echo "警告：未强制启用 TLS v1.2，安全性可能有所降低"
                _err=$(curl $_retry --silent --show-error --fail --location "$1" --output "$2" 2>&1)
                _status=$?
            else
                _err=$(curl $_retry --proto '=https' --tlsv1.2 --silent --show-error --fail --location "$1" --output "$2" 2>&1)
                _status=$?
            fi
        fi
        if [ -n "$_err" ]; then
            if echo "$_err" | grep -q 404; then
                err "$_not_found"
            else
                echo "$_err" >&2
            fi
        fi
        return $_status
    elif [ "$_dld" = wget ]; then
        if [ "$(wget -V 2>&1|head -2|tail -1|cut -f1 -d" ")" = "BusyBox" ]; then
            echo "警告：正在使用 BusyBox 版本的 wget。未强制启用强 TLS 加密套件或 TLS v1.2，安全性可能有所降低"
            _err=$(wget "$1" -O "$2" 2>&1)
            _status=$?
        else
            get_ciphersuites_for_wget
            _ciphersuites="$RETVAL"
            if [ -n "$_ciphersuites" ]; then
                _err=$(wget --https-only --secure-protocol=TLSv1_2 --ciphers "$_ciphersuites" "$1" -O "$2" 2>&1)
                _status=$?
            else
                echo "警告：未强制启用强 TLS 加密套件，安全性可能有所降低"
                if ! check_help_for "$3" wget --https-only --secure-protocol; then
                    echo "警告：未强制启用 TLS v1.2，安全性可能有所降低"
                    _err=$(wget "$1" -O "$2" 2>&1)
                    _status=$?
                else
                    _err=$(wget --https-only --secure-protocol=TLSv1_2 "$1" -O "$2" 2>&1)
                    _status=$?
                fi
            fi
        fi
        if [ -n "$_err" ]; then
            if echo "$_err" | grep -q ' 404 Not Found'; then
                err "$_not_found"
            else
                echo "$_err" >&2
            fi
        fi
        return $_status
    else
        err "未知的下载工具"   # 正常情况下不应执行到此处
    fi
}

# 检查 curl 是否支持 --retry 参数，若支持则在调用 curl 时传入。
check_curl_for_retry_support() {
  local _retry_supported=""
  # 将架构参数设为 "notspecified"，以兼容在旧系统上使用 MacPorts、Homebrew 等情况
  if check_help_for "notspecified" "curl" "--retry"; then
    _retry_supported="--retry 3"
  fi

  RETVAL="$_retry_supported"

}

check_help_for() {
    local _arch
    local _cmd
    local _arg
    _arch="$1"
    shift
    _cmd="$1"
    shift

    local _category
    if "$_cmd" --help | grep -q '"--help all"'; then
      _category="all"
    else
      _category=""
    fi

    case "$_arch" in

        *darwin*)
        if check_cmd sw_vers; then
            case $(sw_vers -productVersion) in
                10.*)
                    # 若运行在低于 10.13 的 macOS 上，则始终视为不支持这些选项以强制回退
                    if [ "$(sw_vers -productVersion | cut -d. -f2)" -lt 13 ]; then
                        # 低于 10.13 版本
                        echo "警告：检测到低于 10.13 版本的 macOS 平台"
                        return 1
                    fi
                    ;;
                11.*)
                    # 暂时假定 Big Sur 可以正常支持
                    ;;
                *)
                    # 未知的系统版本，发出警告并继续
                    echo "警告：检测到未知的 macOS 主版本：$(sw_vers -productVersion)"
                    echo "警告：TLS 能力检测可能会失败"
                    ;;
            esac
        fi
        ;;

    esac

    for _arg in "$@"; do
        if ! "$_cmd" --help $_category | grep -q -- "$_arg"; then
            return 1
        fi
    done

    true # 非严格必需
}

# 返回用户指定的加密套件字符串；若未指定，则在检测到本地工具支持时返回强 TLS 1.2-1.3 加密套件。
# 当前检测支持以下 curl 后端：GnuTLS 和 OpenSSL（可能也支持 LibreSSL 和 BoringSSL）。返回值可能为空。
get_ciphersuites_for_curl() {
    if [ -n "${RUSTUP_TLS_CIPHERSUITES-}" ]; then
        # 用户指定了自定义加密套件，假定其清楚自己在做什么
        RETVAL="$RUSTUP_TLS_CIPHERSUITES"
        return
    fi

    local _openssl_syntax="no"
    local _gnutls_syntax="no"
    local _backend_supported="yes"
    if curl -V | grep -q ' OpenSSL/'; then
        _openssl_syntax="yes"
    elif curl -V | grep -iq ' LibreSSL/'; then
        _openssl_syntax="yes"
    elif curl -V | grep -iq ' BoringSSL/'; then
        _openssl_syntax="yes"
    elif curl -V | grep -iq ' GnuTLS/'; then
        _gnutls_syntax="yes"
    else
        _backend_supported="no"
    fi

    local _args_supported="no"
    if [ "$_backend_supported" = "yes" ]; then
        # 将架构参数设为 "notspecified"，以兼容在旧系统上使用 MacPorts、Homebrew 等情况
        if check_help_for "notspecified" "curl" "--tlsv1.2" "--ciphers" "--proto"; then
            _args_supported="yes"
        fi
    fi

    local _cs=""
    if [ "$_args_supported" = "yes" ]; then
        if [ "$_openssl_syntax" = "yes" ]; then
            _cs=$(get_strong_ciphersuites_for "openssl")
        elif [ "$_gnutls_syntax" = "yes" ]; then
            _cs=$(get_strong_ciphersuites_for "gnutls")
        fi
    fi

    RETVAL="$_cs"
}

# 返回用户指定的加密套件字符串；若未指定，则在检测到本地工具支持时返回强 TLS 1.2-1.3 加密套件。
# 当前检测支持以下 wget 后端：GnuTLS 和 OpenSSL（可能也支持 LibreSSL 和 BoringSSL）。返回值可能为空。
get_ciphersuites_for_wget() {
    if [ -n "${RUSTUP_TLS_CIPHERSUITES-}" ]; then
        # 用户指定了自定义加密套件，假定其清楚自己在做什么
        RETVAL="$RUSTUP_TLS_CIPHERSUITES"
        return
    fi

    local _cs=""
    if wget -V | grep -q '\-DHAVE_LIBSSL'; then
        # 将架构参数设为 "notspecified"，以兼容在旧系统上使用 MacPorts、Homebrew 等情况
        if check_help_for "notspecified" "wget" "TLSv1_2" "--ciphers" "--https-only" "--secure-protocol"; then
            _cs=$(get_strong_ciphersuites_for "openssl")
        fi
    elif wget -V | grep -q '\-DHAVE_LIBGNUTLS'; then
        # 将架构参数设为 "notspecified"，以兼容在旧系统上使用 MacPorts、Homebrew 等情况
        if check_help_for "notspecified" "wget" "TLSv1_2" "--ciphers" "--https-only" "--secure-protocol"; then
            _cs=$(get_strong_ciphersuites_for "gnutls")
        fi
    fi

    RETVAL="$_cs"
}

# 以 OpenSSL 或 GnuTLS 语法返回强 TLS 1.2-1.3 加密套件。TLS 1.2 排除了
# 非 ECDHE 和非 AEAD 加密套件。由于服务器常存在较弱的 DH 参数，因此排除了
# DHE（参见 RFC 7919）。套件顺序与在 about:config 中禁用弱加密套件后的
# Firefox 68 ESR 一致或相近。
# $1 必须为 openssl 或 gnutls。
get_strong_ciphersuites_for() {
    if [ "$1" = "openssl" ]; then
        # OpenSSL 对未知值具有容错性，在尚不支持 TLS 1.3 的版本上传入 TLS 1.3 套件也不会报错。
        echo "TLS_AES_128_GCM_SHA256:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_256_GCM_SHA384:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384"
    elif [ "$1" = "gnutls" ]; then
        # GnuTLS 对未知值不具容错性，因此即使 wget 不支持 TLS 1.3，也可能需要支持 TLS 1.3 的 GnuTLS 版本。
        # 从 SECURE128（及更高级别）开始增删以构建加密套件列表，生成的 9 个加密套件与 OpenSSL 相同，仅顺序略有差异。
        echo "SECURE128:-VERS-SSL3.0:-VERS-TLS1.0:-VERS-TLS1.1:-VERS-DTLS-ALL:-CIPHER-ALL:-MAC-ALL:-KX-ALL:+AEAD:+ECDHE-ECDSA:+ECDHE-RSA:+AES-128-GCM:+CHACHA20-POLY1305:+AES-256-GCM"
    fi
}

# 仅用于标明有意忽略命令的执行结果。
# 通常在错误处理流程中使用。
ignore() {
    "$@"
}

main "$@" || exit 1
