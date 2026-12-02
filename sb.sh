#!/bin/bash

# 检查是否以 root 运行
if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请先切换到 root 用户再运行（Ubuntu 请先输入 sudo -i）"
    exit 1
fi

# 自动安装为快捷命令 /usr/local/bin/sb
SELF_PATH=$(readlink -f "$0")
if [ "$SELF_PATH" != "/usr/local/bin/sb" ]; then
    cp -f "$SELF_PATH" /usr/local/bin/sb
    chmod +x /usr/local/bin/sb
fi

# 内部辅助函数：修正目录权限并重启服务
sb_do_restart() {
    mkdir -p /etc/sing-box
    chown -R sing-box:sing-box /etc/sing-box 2>/dev/null || true
    systemctl restart sing-box
}

# 1 & 6. 安装 / 升级（支持正式版与测试版，免 API 限流 + 自动加速兜底）
sb_install() {
    echo ">>> [1/3] 正在检查依赖并获取版本信息..."
    if ! command -v curl >/dev/null 2>&1; then
        apt-get update && apt-get install -y curl
    fi

    local branch="stable"
    local is_beta="false"
    if [ "$1" = "--beta" ]; then
        branch="dev-next"
        is_beta="true"
    fi

    # 分段拼接域名与路径，彻底防止浏览器复制截断
    local gh_web="https://github.com"
    local gh_raw="https://raw.githubusercontent.com"
    local gh_proxy="https://gh-proxy.com"
    local repo="SagerNet/sing-box"

    # 通过网页提取最新版本号（绕过 GitHub API 60次/小时限流）
    local releases_html
    releases_html=$(curl -fsSL --connect-timeout 8 "${gh_web}/${repo}/releases" 2>/dev/null || \
                    curl -fsSL --connect-timeout 10 "${gh_proxy}/${gh_web}/${repo}/releases" 2>/dev/null)

    local target_ver=""
    if [ "$is_beta" = "true" ]; then
        target_ver=$(echo "$releases_html" | grep -oE 'tag/v[0-9]+\.[0-9]+\.[0-9]+-(alpha|beta|rc)\.[0-9]+' | head -n 1 | sed 's|tag/v||')
    else
        target_ver=$(echo "$releases_html" | grep -oE 'tag/v[0-9]+\.[0-9]+\.[0-9]+"' | head -n 1 | sed 's|tag/v||; s|"||')
    fi

    local ver_flag=""
    if [ -n "$target_ver" ]; then
        echo ">>> 锁定目标版本: v${target_ver}"
        ver_flag="--version ${target_ver}"
    elif [ "$is_beta" = "true" ]; then
        ver_flag="--beta"
    fi

    # 获取官方安装脚本（优先走当前代理直连，失败自动切换加速镜像）
    local script_path="${repo}/${branch}/docs/installation/tools/install.sh"
    local tmp_script="/tmp/sb_install.sh"

    if ! curl -fsSL --connect-timeout 8 "${gh_raw}/${script_path}" -o "$tmp_script" 2>/dev/null; then
        echo ">>> 直连超时，自动切换至国内加速通道下载..."
        if ! curl -fsSL --connect-timeout 10 "${gh_proxy}/${gh_raw}/${script_path}" -o "$tmp_script"; then
            echo ">>> 下载官方安装脚本失败！请检查网络连接。"
            return 1
        fi
        sed -i "s#${gh_web}/#${gh_proxy}/${gh_web}/#g" "$tmp_script"
    fi

    echo ">>> [2/3] 正在下载并覆盖安装 sing-box..."
    if ! sh "$tmp_script" $ver_flag; then
        echo ">>> 错误：安装或下载安装包失败！"
        rm -f "$tmp_script"
        return 1
    fi
    rm -f "$tmp_script"

    echo ">>> [3/3] 正在应用配置并重启 sing-box 服务..."
    systemctl enable sing-box >/dev/null 2>&1
    echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-sing-box.conf
    sysctl -p /etc/sysctl.d/99-sing-box.conf >/dev/null 2>&1 || true
    sb_do_restart

    echo ">>> 操作完成！当前运行版本："
    sing-box version
}

# 2. 更新配置
sb_update_config() {
    mkdir -p /etc/sing-box
    URL_FILE="/etc/sing-box/config.url"
    CONF_FILE="/etc/sing-box/config.json"
    TMP_FILE="/tmp/sing-box-test.json"

    if [ ! -s "$URL_FILE" ]; then
        read -rp "请输入你的 Sub-Store 订阅链接: " SUB_URL
        if [ -z "$SUB_URL" ]; then
            echo "错误：链接不能为空！"
            return 1
        fi
        echo "$SUB_URL" > "$URL_FILE"
    fi

    SUB_URL=$(cat "$URL_FILE")
    echo ">>> 正在下载最新配置..."
    if ! curl -fsSL "$SUB_URL" -o "$TMP_FILE"; then
        echo "错误：配置下载失败，已保留旧配置。"
        rm -f "$TMP_FILE"
        return 1
    fi

    echo ">>> 正在检查配置语法..."
    if sing-box check -c "$TMP_FILE"; then
        mv -f "$TMP_FILE" "$CONF_FILE"
        sb_do_restart
        echo ">>> 配置检查通过！已更新并重启 sing-box。"
    else
        echo "错误：新配置语法检查不通过！已保留旧配置，服务未受影响。"
        rm -f "$TMP_FILE"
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

# 5. 开启每天 4 点自动更新配置
sb_enable_cron() {
    echo ">>> 正在配置每天 4 点自动更新..."
    if ! command -v crontab >/dev/null 2>&1; then
        apt update && apt install -y cron
        systemctl enable cron
        systemctl start cron
    fi
    echo "0 4 * * * root /usr/local/bin/sb update" > /etc/cron.d/sing-box
    chmod 644 /etc/cron.d/sing-box
    echo ">>> 已开启！每天凌晨 4 点将自动更新配置。"
}

# 支持命令行直接运行 sb update
if [ "$1" = "update" ]; then
    sb_update_config
    exit $?
fi

# 数字交互菜单
while true; do
    echo ""
    echo "=============================="
    echo "     sing-box 极简管理菜单"
    echo "=============================="
    echo "  1. 安装 / 升级 (正式版)"
    echo "  2. 更新配置"
    echo "  3. 重启"
    echo "  4. 看日志"
    echo "  5. 开启每天 4 点自动更新配置"
    echo "  6. 安装 / 升级 (测试版 Beta)"
    echo "  0. 退出"
    echo "=============================="
    read -rp "请输入数字 [0-6]: " choice
    echo ""
    case "$choice" in
        1) sb_install ;;
        2) sb_update_config ;;
        3) sb_restart_menu ;;
        4) sb_view_logs ;;
        5) sb_enable_cron ;;
        6) sb_install --beta ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 6 之间的数字。" ;;
    esac
done
