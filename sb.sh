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

# 1. 安装 / 升级
sb_install() {
    echo ">>> [1/4] 正在通过当前代理通道获取官方安装脚本..."
    if ! command -v curl >/dev/null 2>&1; then
        apt-get update && apt-get install -y curl
    fi

    # 1. 区分稳定版与测试版参数
    local branch="stable"
    local beta_flag=""
    if [ "$1" = "--beta" ]; then
        branch="dev-next"
        beta_flag="--beta"
    fi

    # 2. 趁着 TUN 代理还在正常运行，直接走官方源下载脚本（不经过第三方镜像，避免限流）
    local tmp_script="/tmp/sb_install.sh"
    if ! curl -fsSL "https://githubusercontent.com{branch}/docs/installation/tools/install.sh" -o "$tmp_script"; then
        echo ">>> 下载官方安装脚本失败！请检查当前 TUN 代理节点是否正常联网。"
        return 1
    fi

    # 3. 停止 sing-box 服务，避免覆盖二进制文件时产生文件占用或路由冲突
    echo ">>> [2/4] 临时停止 sing-box 服务以准备覆盖安装..."
    systemctl stop sing-box

    # 4. 执行安装（若安装失败，确保重新拉起旧版服务以免断网）
    echo ">>> [3/4] 正在安装 / 升级 sing-box..."
    if ! sh "$tmp_script" $beta_flag; then
        echo ">>> 警告：安装过程出错！正在恢复原有 sing-box 服务..."
        rm -f "$tmp_script"
        systemctl start sing-box
        return 1
    fi
    rm -f "$tmp_script"

    # 5. 确保转发开启并重新启动新版本服务
    echo ">>> [4/4] 重新启动 sing-box 服务..."
    systemctl enable sing-box >/dev/null 2>&1
    echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-sing-box.conf
    sysctl --system >/dev/null 2>&1
    systemctl restart sing-box

    echo ">>> 升级完成！当前运行版本："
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
    echo "  1. 安装 / 升级"
    echo "  2. 更新配置"
    echo "  3. 重启"
    echo "  4. 看日志"
    echo "  5. 开启每天 4 点自动更新配置"
    echo "  0. 退出"
    echo "=============================="
    read -rp "请输入数字 [0-5]: " choice
    echo ""
    case "$choice" in
        1) sb_install ;;
        2) sb_update_config ;;
        3) sb_restart_menu ;;
        4) sb_view_logs ;;
        5) sb_enable_cron ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 5 之间的数字。" ;;
    esac
done
