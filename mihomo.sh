#!/bin/sh

if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请先切换到 root 用户再运行（Ubuntu 请先输入 sudo -i）"
    exit 1
fi

SELF_PATH=$(readlink -f "$0")
if [ "$SELF_PATH" != "/usr/local/bin/mh" ]; then
    cp -f "$SELF_PATH" /usr/local/bin/mh
    chmod +x /usr/local/bin/mh
fi

mh_do_restart() {
    mkdir -p /etc/mihomo
    systemctl restart mihomo
}

mh_install() {
    mode="${1:-release}"

    echo ">>> [1/3] 正在检查环境与系统架构..."
    if ! command -v curl >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1 || ! command -v gunzip >/dev/null 2>&1; then
        apt-get update && apt-get install -y curl git gzip
    fi

    arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
    case "$arch" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7l|armv7) arch="armv7" ;;
    esac

    gh_web="https://github.com"
    gh_proxy="https://gh-proxy.com"
    repo="MetaCubeX/mihomo"
    git_url="${gh_web}/${repo}.git"

    echo ">>> 正在从仓库检索可用版本列表..."
    tags_list=$(git ls-remote --tags --refs "$git_url" 2>/dev/null || \
                git ls-remote --tags --refs "${gh_proxy}/${git_url}" 2>/dev/null)

    target_tag=""
    if [ -n "$tags_list" ]; then
        if [ "$mode" = "beta" ]; then
            target_tag=$(printf '%s\n' "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+-(alpha|beta|rc)' | sort -V | tail -n 1)
            [ -z "$target_tag" ] && target_tag="Prerelease-Alpha"
        elif [ "$mode" = "select" ]; then
            recent_tags=$(printf '%s\n' "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+' | sort -Vr | head -n 15)
            total_count=$(printf '%s\n' "$recent_tags" | grep -c .)

            if [ "$total_count" -gt 0 ]; then
                echo ""
                echo "=== 可选版本列表 (最近 ${total_count} 个版本，按新到旧排列) ==="
                idx=1
                printf '%s\n' "$recent_tags" | while IFS= read -r line; do
                    printf "  %2d. %s\n" "$idx" "$line"
                    idx=$((idx + 1))
                done
                echo "   0. 手动输入其他历史版本号 (或输入 Prerelease-Alpha)"
                echo "==================================================="

                printf "请选择序号 [0-%s]: " "$total_count"
                read -r ver_choice

                case "$ver_choice" in
                    ''|*[!0-9]*)
                        echo ">>> 输入无效，已取消操作。"
                        return 1
                        ;;
                    0)
                        target_tag=""
                        ;;
                    *)
                        if [ "$ver_choice" -ge 1 ] && [ "$ver_choice" -le "$total_count" ]; then
                            target_tag=$(printf '%s\n' "$recent_tags" | sed -n "${ver_choice}p")
                        else
                            echo ">>> 输入超出范围，已取消操作。"
                            return 1
                        fi
                        ;;
                esac
            fi
        else
            target_tag=$(printf '%s\n' "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)
        fi
    fi

    if [ -z "$target_tag" ]; then
        echo ">>> 请输入目标版本号（例如 1.19.12 或 v1.19.12 或 Prerelease-Alpha）："
        printf "版本号: "
        read -r input_ver
        [ -z "$input_ver" ] && return 1
        case "$input_ver" in
            v*|Prerelease*) target_tag="$input_ver" ;;
            *) target_tag="v${input_ver}" ;;
        esac
    fi

    arch_suffix="$arch"
    [ "$arch" = "amd64" ] && arch_suffix="amd64-compatible"

    pkg_ver="$target_tag"
    release_tag="$target_tag"
    pkg_name=""

    if [ "$target_tag" = "Prerelease-Alpha" ]; then
        ver_url="${gh_web}/${repo}/releases/download/Prerelease-Alpha/version.txt"
        alpha_ver=$(curl -fsSL --connect-timeout 10 "$ver_url" 2>/dev/null || \
                    curl -fsSL --connect-timeout 15 "${gh_proxy}/${ver_url}" 2>/dev/null)
        alpha_ver=$(printf '%s' "$alpha_ver" | tr -d '[:space:]')
        if [ -n "$alpha_ver" ]; then
            pkg_name="mihomo-linux-${arch_suffix}-${alpha_ver}.gz"
        else
            echo ">>> 无法自动获取 Alpha 版本号，请检查网络或手动指定正式版本号。"
            return 1
        fi
    else
        pkg_name="mihomo-linux-${arch_suffix}-${pkg_ver}.gz"
    fi

    raw_url="${gh_web}/${repo}/releases/download/${release_tag}/${pkg_name}"
    tmp_pkg="/tmp/${pkg_name}"

    echo ">>> 锁定 Mihomo 目标版本: ${target_tag} (${arch_suffix})"
    echo ">>> [2/3] 正在下载内核包: ${pkg_name}..."

    if ! curl -fSL --connect-timeout 10 "$raw_url" -o "$tmp_pkg" 2>/dev/null; then
        echo ">>> 直连超时，自动切换至加速通道下载..."
        if ! curl -fSL --connect-timeout 15 "${gh_proxy}/${raw_url}" -o "$tmp_pkg"; then
            echo ">>> 内核包下载失败！请检查网络、代理状态或确认该版本号是否存在。"
            rm -f "$tmp_pkg"
            return 1
        fi
    fi

    echo ">>> 正在解压并安装 Mihomo 内核..."
    if ! gunzip -c "$tmp_pkg" > /tmp/mihomo.bin; then
        echo ">>> 解压失败，安装包可能已损坏！"
        rm -f "$tmp_pkg" /tmp/mihomo.bin
        return 1
    fi

    mv -f /tmp/mihomo.bin /usr/local/bin/mihomo
    chmod +x /usr/local/bin/mihomo
    rm -f "$tmp_pkg"

    if [ ! -f "/etc/systemd/system/mihomo.service" ]; then
        cat > /etc/systemd/system/mihomo.service <<'UNIT'
[Unit]
Description=mihomo Daemon, Another Clash Kernel.
Documentation=https://metacubex.one
After=network.target nss-lookup.target network-online.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/mihomo -d /etc/mihomo
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
UNIT
        mkdir -p /etc/mihomo
        systemctl daemon-reload
    fi

    echo ">>> [3/3] 正在应用系统转发并重启 mihomo 服务..."
    systemctl enable mihomo >/dev/null 2>&1
    cat > /etc/sysctl.d/99-mihomo.conf <<'SYSCTL'
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
SYSCTL
    sysctl -p /etc/sysctl.d/99-mihomo.conf >/dev/null 2>&1 || true

    if [ -f "/etc/mihomo/config.yaml" ]; then
        mh_do_restart
    else
        echo ">>> 提示：当前 /etc/mihomo/config.yaml 不存在，请先通过菜单 [2] 导入配置后再启动服务。"
    fi

    echo ">>> Mihomo 内核安装/切换完成！当前运行版本："
    /usr/local/bin/mihomo -v
}

mh_update_config() {
    mkdir -p /etc/mihomo
    URL_FILE="/etc/mihomo/config.url"
    CONF_FILE="/etc/mihomo/config.yaml"
    TMP_FILE="/tmp/mihomo-test.yaml"
    GH_PROXY="https://gh-proxy.com"

    if [ -s "$URL_FILE" ]; then
        SAVED_URL=$(cat "$URL_FILE")
        echo "当前已保存的配置链接: $SAVED_URL"
        printf "直接按回车使用此链接，或粘贴新的配置文件链接替换: "
        read -r NEW_URL
        if [ -n "$NEW_URL" ]; then
            echo "$NEW_URL" > "$URL_FILE"
        fi
    else
        printf "请输入你的配置文件（YAML）下载链接: "
        read -r SUB_URL
        if [ -z "$SUB_URL" ]; then
            echo "错误：链接不能为空！"
            return 1
        fi
        echo "$SUB_URL" > "$URL_FILE"
    fi

    TARGET_URL=$(cat "$URL_FILE")
    echo ">>> 正在下载配置文件..."

    if ! curl -fsSL --connect-timeout 10 "$TARGET_URL" -o "$TMP_FILE" 2>/dev/null; then
        if echo "$TARGET_URL" | grep -qE '^https://(raw\.githubusercontent\.com|github\.com|gist\.githubusercontent\.com)/'; then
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
    if /usr/local/bin/mihomo -t -d /etc/mihomo -f "$TMP_FILE"; then
        mv -f "$TMP_FILE" "$CONF_FILE"
        mh_do_restart
        echo ">>> 配置检查通过！已更新并重启 mihomo。"
    else
        echo "错误：新配置语法检查不通过！已保留旧配置，服务未受影响。"
        rm -f "$TMP_FILE"
        return 1
    fi
}

mh_restart_menu() {
    echo ">>> 正在重启 mihomo..."
    mh_do_restart
    echo ">>> 重启完成！"
}

mh_view_logs() {
    echo ">>> 正在实时滚动输出 mihomo 运行日志 (按 Ctrl+C 退出)："
    journalctl -u mihomo -n 20 -f
}

while true; do
    echo ""
    echo "=============================="
    echo "  mihomo (MetaCubeX) 管理菜单"
    echo "=============================="
    echo "  1. 安装 / 升级 (最新正式版)"
    echo "  2. 远程下载并更新配置"
    echo "  3. 重启服务"
    echo "  4. 查看实时日志"
    echo "  5. 安装 / 升级 (Alpha 测试版)"
    echo "  6. 指定版本安装 / 降级"
    echo "  0. 退出"
    echo "=============================="
    printf "请输入数字 [0-6]: "
    read -r choice
    echo ""
    case "$choice" in
        1) mh_install release ;;
        2) mh_update_config ;;
        3) mh_restart_menu ;;
        4) mh_view_logs ;;
        5) mh_install beta ;;
        6) mh_install select ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 6 之间的数字。" ;;
    esac
done
