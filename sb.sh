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
    mkdir -p /etc/sing-box
    chown -R sing-box:sing-box /etc/sing-box 2>/dev/null || true
    systemctl restart sing-box
}

# 核心安装函数：支持最新正式版、最新测试版、指定版本号安装/降级（兼容 sh 与 bash）
sb_install() {
    echo ">>> [1/3] 正在检查环境与系统架构..."
    if ! command -v curl >/dev/null 2>&1; then
        apt-get update && apt-get install -y curl
    fi

    local arch
    arch=$(dpkg --print-architecture 2>/dev/null || echo "amd64")

    local mode="$1"
    local gh_web="https://github.com"
    local gh_proxy="https://gh-proxy.com"
    local repo="SagerNet/sing-box"
    local target_ver=""

    if [ "$mode" = "--custom" ]; then
        echo ">>> 正在获取最近可用版本列表..."
        local releases_html
        releases_html=$(curl -fsSL --connect-timeout 8 "${gh_web}/${repo}/releases" 2>/dev/null || \
                        curl -fsSL --connect-timeout 10 "${gh_proxy}/${gh_web}/${repo}/releases" 2>/dev/null)

        local ver_list=""
        if [ -n "$releases_html" ]; then
            ver_list=$(echo "$releases_html" | grep -oE 'tag/v[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9\.]+)?' | sed 's|tag/v||' | awk '!seen[$0]++' | head -n 10)
        fi

        if [ -n "$ver_list" ]; then
            echo "------------------------------"
            echo " 最近可用版本列表："
            echo "$ver_list" | awk '{printf "  %2d. v%s\n", NR, $0}'
            echo "------------------------------"
            local max_count
            max_count=$(echo "$ver_list" | wc -l | tr -d ' ')
            printf "请输入列表序号 [1-%s]，或直接输入目标版本号 (如 1.10.0): " "$max_count"
            read -r ver_input

            if echo "$ver_input" | grep -qE '^[0-9]+$' && [ "$ver_input" -ge 1 ] && [ "$ver_input" -le "$max_count" ]; then
                target_ver=$(echo "$ver_list" | sed -n "${ver_input}p")
            else
                target_ver="${ver_input#v}"
            fi
        else
            echo ">>> 列表获取失败，请手动输入目标版本号。"
            printf "请输入目标版本号 (例如 1.10.0 或 1.11.0-beta.1): "
            read -r ver_input
            target_ver="${ver_input#v}"
        fi

        if [ -z "$target_ver" ]; then
            echo ">>> 版本号不能为空，已取消操作。"
            return 1
        fi
    else
        echo ">>> 正在获取最新版本号..."
        local releases_html
        releases_html=$(curl -fsSL --connect-timeout 8 "${gh_web}/${repo}/releases" 2>/dev/null || \
                        curl -fsSL --connect-timeout 10 "${gh_proxy}/${gh_web}/${repo}/releases" 2>/dev/null)

        if [ "$mode" = "--beta" ]; then
            target_ver=$(echo "$releases_html" | grep -oE 'tag/v[0-9]+\.[0-9]+\.[0-9]+-(alpha|beta|rc)\.[0-9]+' | head -n 1 | sed 's|tag/v||')
        else
            target_ver=$(echo "$releases_html" | grep -oE 'tag/v[0-9]+\.[0-9]+\.[0-9]+"' | head -n 1 | sed 's|tag/v||; s|"||')
        fi

        if [ -z "$target_ver" ]; then
            echo ">>> 获取版本号失败，请检查网络连接！"
            return 1
        fi
    fi

    echo ">>> 锁定目标版本: v${target_ver} (${arch})"

    local deb_name="sing-box_${target_ver}_linux_${arch}.deb"
    local raw_url="${gh_web}/${repo}/releases/download/v${target_ver}/${deb_name}"
    local tmp_deb="/tmp/${deb_name}"

    echo ">>> [2/3] 正在下载安装包: ${deb_name}..."
    if ! curl -fSL --connect-timeout 10 "$raw_url" -o "$tmp_deb" 2>/dev/null; then
        echo ">>> 直连超时或文件未找到，尝试切换至加速通道下载..."
        if ! curl -fSL --connect-timeout 15 "${gh_proxy}/${raw_url}" -o "$tmp_deb"; then
            echo ">>> 安装包下载失败！请检查版本号是否正确或网络状态。"
            rm -f "$tmp_deb"
            return 1
        fi
    fi

    echo ">>> 正在安装 / 覆盖 sing-box v${target_ver}..."
    if ! dpkg -i "$tmp_deb"; then
        echo ">>> 安装过程出错！"
        rm -f "$tmp_deb"
        return 1
    fi
    rm -f "$tmp_deb"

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
        printf "请输入你的 Sub-Store 订阅链接: "
        read -r SUB_URL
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

if [ "$1" = "update" ]; then
    sb_update_config
    exit $?
fi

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
    echo "  7. 指定版本安装 / 降级"
    echo "  0. 退出"
    echo "=============================="
    printf "请输入数字 [0-7]: "
    read -r choice
    echo ""
    case "$choice" in
        1) sb_install ;;
        2) sb_update_config ;;
        3) sb_restart_menu ;;
        4) sb_view_logs ;;
        5) sb_enable_cron ;;
        6) sb_install --beta ;;
        7) sb_install --custom ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 7 之间的数字。" ;;
    esac
done
