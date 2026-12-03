#!/bin/bash

if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请先切换到 root 用户再运行（Ubuntu 请先输入 sudo -i）"
    exit 1
fi

SELF_PATH=$(readlink -f "$0")
if [ "$SELF_PATH" != "/usr/local/bin/sb" ]; then
    cp -f "$SELF_PATH" /usr/local/bin/sb
    chmod +x /usr/local/bin/sb
fi

sb_do_restart() {
    mkdir -p /etc/sing-box /var/lib/sing-box
    id -u sing-box >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin sing-box
    chown -R sing-box:sing-box /etc/sing-box /var/lib/sing-box 2>/dev/null || true
    systemctl restart sing-box
}

# 1 & 5. 安装 / 升级 reF1nd 版内核（支持正式版与测试版）
sb_install() {
    echo ">>> [1/3] 正在检查环境与系统架构..."
    if ! command -v curl >/dev/null 2>&1; then
        apt-get update && apt-get install -y curl
    fi

    local arch
    arch=$(dpkg --print-architecture 2>/dev/null || echo "amd64")

    local is_beta="false"
    [ "$1" = "--beta" ] && is_beta="true"

    local gh_web="https://github.com"
    local gh_proxy="https://gh-proxy.com"
    local repo="reF1nd/sing-box-releases"

    echo ">>> 正在检索 reF1nd 最新版本号..."
    local releases_html
    releases_html=$(curl -fsSL --connect-timeout 8 "${gh_web}/${repo}/releases" 2>/dev/null || \
                    curl -fsSL --connect-timeout 10 "${gh_proxy}/${gh_web}/${repo}/releases" 2>/dev/null)

    local target_tag=""
    if [ "$is_beta" = "true" ]; then
        target_tag=$(echo "$releases_html" | grep -oE 'tag/v[0-9]+\.[0-9]+\.[0-9]+-(alpha|beta|rc)\.[0-9]+-reF1nd' | head -n 1 | sed 's|tag/||')
    else
        target_tag=$(echo "$releases_html" | grep -oE 'tag/v[0-9]+\.[0-9]+\.[0-9]+-reF1nd' | head -n 1 | sed 's|tag/||')
    fi

    if [ -z "$target_tag" ]; then
        echo ">>> 获取版本号失败，请检查网络连接！"
        return 1
    fi

    local ver=${target_tag#v}
    local pkg_name="sing-box-${ver}-linux-${arch}-glibc.tar.gz"
    local raw_url="${gh_web}/${repo}/releases/download/${target_tag}/${pkg_name}"
    local tmp_pkg="/tmp/${pkg_name}"

    echo ">>> 锁定 reF1nd 目标版本: ${target_tag} (${arch}-glibc)"
    echo ">>> [2/3] 正在下载内核包: ${pkg_name}..."

    if ! curl -fSL --connect-timeout 10 "$raw_url" -o "$tmp_pkg" 2>/dev/null; then
        echo ">>> 直连超时，自动切换至加速通道下载..."
        if ! curl -fSL --connect-timeout 15 "${gh_proxy}/${raw_url}" -o "$tmp_pkg"; then
            echo ">>> 内核包下载失败！请检查网络或代理状态。"
            rm -f "$tmp_pkg"
            return 1
        fi
    fi

    echo ">>> 正在解压并安装 reF1nd 内核..."
    rm -rf /tmp/sb_ref1nd_extract && mkdir -p /tmp/sb_ref1nd_extract
    if ! tar -xzf "$tmp_pkg" -C /tmp/sb_ref1nd_extract; then
        echo ">>> 解压失败，安装包可能已损坏！"
        rm -rf "$tmp_pkg" /tmp/sb_ref1nd_extract
        return 1
    fi

    local bin_file
    bin_file=$(find /tmp/sb_ref1nd_extract -type f -name "sing-box" | head -n 1)
    if [ -z "$bin_file" ]; then
        echo ">>> 压缩包内未找到 sing-box 主程序！"
        rm -rf "$tmp_pkg" /tmp/sb_ref1nd_extract
        return 1
    fi

    mv -f "$bin_file" /usr/bin/sing-box
    chmod +x /usr/bin/sing-box
    rm -rf "$tmp_pkg" /tmp/sb_ref1nd_extract

    id -u sing-box >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin sing-box
    if [ ! -f "/etc/systemd/system/sing-box.service" ] && [ ! -f "/lib/systemd/system/sing-box.service" ]; then
        cat > /etc/systemd/system/sing-box.service <<'UNIT'
[Unit]
Description=sing-box service (reF1nd)
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target network-online.target

[Service]
User=sing-box
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
ExecStart=/usr/bin/sing-box -D /var/lib/sing-box -C /etc/sing-box run
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
UNIT
        mkdir -p /var/lib/sing-box
        chown -R sing-box:sing-box /var/lib/sing-box
        systemctl daemon-reload
    fi

    echo ">>> [3/3] 正在应用配置并重启 sing-box 服务..."
    systemctl enable sing-box >/dev/null 2>&1
    echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-sing-box.conf
    sysctl -p /etc/sysctl.d/99-sing-box.conf >/dev/null 2>&1 || true
    sb_do_restart

    echo ">>> reF1nd 内核安装/升级完成！当前运行版本："
    sing-box version
}

# 2. 应用手动上传的配置
sb_apply_manual_config() {
    mkdir -p /etc/sing-box
    CONF_FILE="/etc/sing-box/config.json"

    if [ ! -s "$CONF_FILE" ]; then
        echo "错误：未检测到配置文件！"
        echo "请先将你的配置文件上传并保存为：/etc/sing-box/config.json"
        return 1
    fi

    echo ">>> 正在检查 /etc/sing-box/config.json 语法..."
    if sing-box check -c "$CONF_FILE"; then
        sb_do_restart
        echo ">>> 配置检查通过！已自动修正 sing-box 用户权限并重启服务。"
    else
        echo "错误：配置文件语法检查不通过！请修改后重新上传。"
        return 1
    fi
}

# 3. 重启
sb_restart_menu() {
    echo ">>> 正在赋权并重启 sing-box..."
    sb_do_restart
    echo ">>> 重启完成！"
}

# 4. 看日志
sb_view_logs() {
    echo ">>> 正在实时滚动输出 sing-box 运行日志 (按 Ctrl+C 退出)："
    journalctl -u sing-box -n 20 -f
}

while true; do
    echo ""
    echo "=============================="
    echo "  sing-box (reF1nd) 管理菜单"
    echo "=============================="
    echo "  1. 安装 / 升级 (reF1nd 正式版)"
    echo "  2. 应用手动上传的配置 (/etc/sing-box/config.json)"
    echo "  3. 重启服务"
    echo "  4. 查看实时日志"
    echo "  5. 安装 / 升级 (reF1nd 测试版)"
    echo "  0. 退出"
    echo "=============================="
    read -rp "请输入数字 [0-5]: " choice
    echo ""
    case "$choice" in
        1) sb_install ;;
        2) sb_apply_manual_config ;;
        3) sb_restart_menu ;;
        4) sb_view_logs ;;
        5) sb_install --beta ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 5 之间的数字。" ;;
    esac
done
