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

# 核心安装函数：支持指定模式 (release | beta | select)
sb_install() {
    local mode="${1:-release}"

    echo ">>> [1/3] 正在检查环境与系统架构..."
    if ! command -v curl >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
        apt-get update && apt-get install -y curl git
    fi

    local arch
    arch=$(dpkg --print-architecture 2>/dev/null || echo "amd64")

    local gh_web="https://github.com"
    local gh_proxy="https://gh-proxy.com"
    local repo="reF1nd/sing-box-releases"
    local git_url="${gh_web}/${repo}.git"

    echo ">>> 正在从仓库检索可用版本列表..."
    local tags_list
    tags_list=$(git ls-remote --tags --refs "$git_url" 2>/dev/null || \
                git ls-remote --tags --refs "${gh_proxy}/${git_url}" 2>/dev/null)

    local target_tag=""
    if [ -n "$tags_list" ]; then
        if [ "$mode" = "beta" ]; then
            target_tag=$(echo "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+-(alpha|beta|rc)\.[0-9]+-reF1nd$' | sort -V | tail -n 1)
        elif [ "$mode" = "select" ]; then
            local top_tags
            top_tags=$(echo "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+.*-reF1nd$' | sort -Vr | head -n 15)

            if [ -n "$top_tags" ]; then
                echo ""
                echo "=== 可选版本列表 (最近 15 个版本，按新到旧排列) ==="
                local idx=1
                for t in $top_tags; do
                    printf "  %2d. %s\n" "$idx" "$t"
                    idx=$((idx + 1))
                done
                local max_idx=$((idx - 1))
                echo "   0. 手动输入其他历史版本号"
                echo "==================================================="

                printf "请选择序号 [0-%d]: " "$max_idx"
                read -r ver_choice

                case "$ver_choice" in
                    ""|*[!0-9]*)
                        echo ">>> 输入无效，已取消操作。"
                        return 1
                        ;;
                    0)
                        ;;
                    *)
                        if [ "$ver_choice" -ge 1 ] && [ "$ver_choice" -le "$max_idx" ]; then
                            target_tag=$(echo "$top_tags" | sed -n "${ver_choice}p")
                        else
                            echo ">>> 序号超出范围，已取消操作。"
                            return 1
                        fi
                        ;;
                esac
            fi
        else
            target_tag=$(echo "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+-reF1nd$' | sort -V | tail -n 1)
        fi
    fi

    # 手动输入模式或自动检索未命中时的兜底
    if [ -z "$target_tag" ]; then
        echo ">>> 请输入目标版本号（例如 1.14.6 或 v1.14.6-reF1nd 或 v1.14.6-beta.1-reF1nd）："
        printf "版本号: "
        read -r input_ver
        [ -z "$input_ver" ] && return 1
        case "$input_ver" in
            v*) target_tag="$input_ver" ;;
            *)  target_tag="v${input_ver}" ;;
        esac
        case "$target_tag" in
            *-reF1nd) ;;
            *) target_tag="${target_tag}-reF1nd" ;;
        esac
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
            echo ">>> 内核包下载失败！请检查网络、代理状态或确认该版本号是否存在。"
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
Documentation=https://sagernet.org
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

    echo ">>> reF1nd 内核安装/切换完成！当前运行版本："
    sing-box version
}

# 2. 从 GitHub 远程下载并更新配置
sb_update_config() {
    mkdir -p /etc/sing-box
    URL_FILE="/etc/sing-box/config.url"
    CONF_FILE="/etc/sing-box/config.json"
    TMP_FILE="/tmp/sing-box-test.json"
    GH_PROXY="https://gh-proxy.com"

    if [ -s "$URL_FILE" ]; then
        SAVED_URL=$(cat "$URL_FILE")
        echo "当前已保存的配置链接: $SAVED_URL"
        printf "直接按回车使用此链接，或粘贴新的 GitHub Raw 链接替换: "
        read -r NEW_URL
        if [ -n "$NEW_URL" ]; then
            echo "$NEW_URL" > "$URL_FILE"
        fi
    else
        printf "请输入你的 GitHub 配置文件 Raw 链接: "
        read -r SUB_URL
        if [ -z "$SUB_URL" ]; then
            echo "错误：链接不能为空！"
            return 1
        fi
        echo "$SUB_URL" > "$URL_FILE"
    fi

    TARGET_URL=$(cat "$URL_FILE")
    echo ">>> 正在从 GitHub 下载配置文件..."

    if ! curl -fsSL --connect-timeout 10 "$TARGET_URL" -o "$TMP_FILE" 2>/dev/null; then
        if echo "$TARGET_URL" | grep -qE '^https://(raw\.githubusercontent\.com|github\.com)/'; then
            echo ">>> 直连超时，自动切换至加速通道下载..."
            if ! curl -fsSL --connect-timeout 15 "${GH_PROXY}/${TARGET_URL}" -o "$TMP_FILE"; then
                echo "错误：配置下载失败（直连与加速均未成功），已保留旧配置。"
                rm -f "$TMP_FILE"
                return 1
            fi
        else
            echo "错误：配置下载失败，已保留旧配置。"
            rm -f "$TMP_FILE"
            return 1
        fi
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

while true; do
    echo ""
    echo "=============================="
    echo "  sing-box (reF1nd) 管理菜单"
    echo "=============================="
    echo "  1. 安装 / 升级 (reF1nd 最新正式版)"
    echo "  2. 远程下载并更新配置"
    echo "  3. 重启服务"
    echo "  4. 查看实时日志"
    echo "  5. 安装 / 升级 (reF1nd 最新测试版)"
    echo "  6. 指定版本安装 / 降级"
    echo "  0. 退出"
    echo "=============================="
    printf "请输入数字 [0-6]: "
    read -r choice
    echo ""
    case "$choice" in
        1) sb_install release ;;
        2) sb_update_config ;;
        3) sb_restart_menu ;;
        4) sb_view_logs ;;
        5) sb_install beta ;;
        6) sb_install select ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 6 之间的数字。" ;;
    esac
done
