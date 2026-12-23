#!/bin/sh

if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请先切换到 root 用户再运行"
    exit 1
fi

SELF_PATH=$(readlink -f "$0" 2>/dev/null || echo "$0")
if [ "$SELF_PATH" != "/usr/local/bin/concord-mgr" ] && [ -f "$SELF_PATH" ]; then
    mkdir -p /usr/local/bin
    cp -f "$SELF_PATH" /usr/local/bin/concord-mgr
    chmod +x /usr/local/bin/concord-mgr
fi

# 多节点加速下载辅助函数
dl_with_mirrors() {
    target_url="$1"
    out_file="$2"
    if curl -fsSL --connect-timeout 8 "$target_url" -o "$out_file" 2>/dev/null; then
        return 0
    fi
    for mirror in "https://ghfast.top" "https://ghproxy.net" "https://gh-proxy.com" "https://ghproxy.com"; do
        echo ">>> 尝试加速节点: ${mirror} ..."
        if curl -fsSL --connect-timeout 12 "${mirror}/${target_url}" -o "$out_file" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

concord_do_restart() {
    mkdir -p /etc/concord /var/lib/concord /var/log
    id -u concord >/dev/null 2>&1 || adduser -D -H -s /sbin/nologin concord 2>/dev/null || true
    chown -R concord:concord /etc/concord /var/lib/concord 2>/dev/null || true
    touch /var/log/concord.log
    chown concord:concord /var/log/concord.log 2>/dev/null || true
    rc-service concord restart
}

concord_install() {
    mode="${1:-release}"

    echo ">>> [1/3] 正在检查 Alpine 环境、基础运行库与系统架构..."
    apk update >/dev/null 2>&1
    apk add --no-cache curl git tar ca-certificates libstdc++ libgcc libcap >/dev/null 2>&1

    raw_arch=$(uname -m)
    arch_prefix=""
    case "$raw_arch" in
        x86_64|amd64)  arch_prefix="x86_64-unknown-linux" ;;
        aarch64|arm64) arch_prefix="aarch64-unknown-linux" ;;
        *)
            echo "错误：当前架构 ($raw_arch) 不受支持。"
            return 1
            ;;
    esac

    gh_host="github.com"
    gh_web="https://${gh_host}"
    repo="concord-net/concord"
    git_url="${gh_web}/${repo}.git"

    echo ">>> 正在从仓库检索可用版本列表..."
    tags_list=$(git ls-remote --tags --refs "$git_url" 2>/dev/null)
    if [ -z "$tags_list" ]; then
        for mirror in "https://ghfast.top" "https://ghproxy.net" "https://gh-proxy.com"; do
            tags_list=$(git ls-remote --tags --refs "${mirror}/${git_url}" 2>/dev/null)
            [ -n "$tags_list" ] && break
        done
    fi

    target_tag=""
    if [ -n "$tags_list" ]; then
        if [ "$mode" = "select" ]; then
            top_tags=$(echo "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+' | sort -Vr | head -n 15)
            if [ -n "$top_tags" ]; then
                echo ""
                echo "=== 可选版本列表 (最近 15 个版本，按新到旧排列) ==="
                idx=1
                for t in $top_tags; do
                    printf "  %2d. %s\n" "$idx" "$t"
                    idx=$((idx + 1))
                done
                max_idx=$((idx - 1))
                echo "   0. 手动输入其他历史版本号"
                echo "==================================================="

                printf "请选择序号 [0-%d]: " "$max_idx"
                read -r ver_choice

                case "$ver_choice" in
                    ""|*[!0-9]*) echo ">>> 输入无效，已取消操作。"; return 1 ;;
                    0) ;;
                    *)
                        if [ "$ver_choice" -ge 1 ] && [ "$ver_choice" -le "$max_idx" ]; then
                            target_tag=$(echo "$top_tags" | sed -n "${ver_choice}p")
                        else
                            echo ">>> 序号超出范围，已取消操作。"; return 1
                        fi
                        ;;
                esac
            fi
        else
            target_tag=$(echo "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+(\+[0-9]+)?$' | sort -V | tail -n 1)
        fi
    fi

    if [ -z "$target_tag" ]; then
        echo ">>> 请输入目标版本号（例如 0.1.0 或 v0.1.0）："
        printf "版本号: "
        read -r input_ver
        [ -z "$input_ver" ] && return 1
        case "$input_ver" in
            v*) target_tag="$input_ver" ;;
            *)  target_tag="v${input_ver}" ;;
        esac
    fi

    echo ">>> 锁定 Concord 目标版本: ${target_tag} (匹配架构: ${arch_prefix}-musl)"
    echo ">>> 正在解析 Release 资产列表..."

    assets_url="${gh_web}/${repo}/releases/expanded_assets/${target_tag}"
    tmp_html="/tmp/concord_assets.html"
    assets_html=""
    if dl_with_mirrors "$assets_url" "$tmp_html"; then
        assets_html=$(cat "$tmp_html")
        rm -f "$tmp_html"
    fi

    all_matches=$(echo "$assets_html" | grep -oE "/${repo}/releases/download/[^\"]+" | grep "${arch_prefix}" | grep -vE '\.(sha256|txt|sig)$')

    matched_path=$(echo "$all_matches" | grep "musl" | head -n 1)
    [ -z "$matched_path" ] && matched_path=$(echo "$all_matches" | head -n 1)

    download_url=""
    if [ -n "$matched_path" ]; then
        download_url="${gh_web}${matched_path}"
    else
        file_ver=$(printf "%s" "$target_tag" | tr '+' '.')
        download_url="${gh_web}/${repo}/releases/download/${target_tag}/concord-${file_ver}-${arch_prefix}-musl"
    fi

    pkg_name=$(basename "$download_url")
    tmp_file="/tmp/${pkg_name}"

    echo ">>> [2/3] 正在下载内核文件: ${pkg_name}..."
    if ! dl_with_mirrors "$download_url" "$tmp_file"; then
        echo ">>> 所有通道均下载失败！请检查网络或配置环境变量 http_proxy 后重试。"
        rm -f "$tmp_file"
        return 1
    fi

    echo ">>> 正在安装 Concord 内核..."
    case "$pkg_name" in
        *.tar.gz|*.tgz)
            rm -rf /tmp/concord_extract && mkdir -p /tmp/concord_extract
            if ! tar -xzf "$tmp_file" -C /tmp/concord_extract; then
                echo ">>> 解压失败，安装包可能已损坏！"
                rm -rf "$tmp_file" /tmp/concord_extract
                return 1
            fi
            bin_file=$(find /tmp/concord_extract -type f -name "concord*" ! -name "*.so*" | head -n 1)
            if [ -z "$bin_file" ]; then
                echo ">>> 压缩包内未找到 concord 主程序！"
                rm -rf "$tmp_file" /tmp/concord_extract
                return 1
            fi
            mv -f "$bin_file" /usr/bin/concord
            chmod +x /usr/bin/concord
            find /tmp/concord_extract -type f -name "*.so*" -exec mv -f {} /usr/lib/ \; 2>/dev/null || true
            rm -rf "$tmp_file" /tmp/concord_extract
            ;;
        *)
            mv -f "$tmp_file" /usr/bin/concord
            chmod +x /usr/bin/concord
            ;;
    esac

    setcap 'cap_net_admin,cap_net_raw,cap_net_bind_service=+ep' /usr/bin/concord 2>/dev/null || true

    id -u concord >/dev/null 2>&1 || adduser -D -H -s /sbin/nologin concord 2>/dev/null || true
    mkdir -p /etc/concord /var/lib/concord /var/log
    chown -R concord:concord /etc/concord /var/lib/concord

    cat > /etc/init.d/concord <<'OPENRC'
#!/sbin/openrc-run

name="concord"
description="Concord Proxy Service"
command="/usr/bin/concord"
command_args="run -d /var/lib/concord -c /etc/concord/config.yaml"
command_user="root:root"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/concord.log"
error_log="/var/log/concord.log"

depend() {
    need net
    after firewall
}

start_pre() {
    mkdir -p /etc/concord /var/lib/concord
    touch /var/log/concord.log
    setcap 'cap_net_admin,cap_net_raw,cap_net_bind_service=+ep' /usr/bin/concord 2>/dev/null || true
}
OPENRC
    chmod +x /etc/init.d/concord

    echo ">>> [3/3] 正在配置开机自启、内核转发并启动 Concord 服务..."
    rc-update add concord default >/dev/null 2>&1
    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/99-concord.conf <<'SYSCTL'
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
SYSCTL
    sysctl -p /etc/sysctl.d/99-concord.conf >/dev/null 2>&1 || true

    if [ -f "/etc/concord/config.yaml" ]; then
        concord_do_restart
    else
        echo ">>> 提示：当前 /etc/concord/config.yaml 不存在，请先运行菜单 [2] 导入配置后再启动服务。"
    fi

    echo ">>> Concord 内核安装/切换完成！验证运行状态："
    /usr/bin/concord --version 2>/dev/null || /usr/bin/concord -h | head -n 2
}

concord_update_config() {
    if [ ! -x "/usr/bin/concord" ]; then
        echo "错误：尚未检测到 /usr/bin/concord 内核！请先选择菜单 [1] 安装内核。"
        return 1
    fi

    mkdir -p /etc/concord
    URL_FILE="/etc/concord/config.url"
    CONF_FILE="/etc/concord/config.yaml"
    TMP_FILE="/tmp/concord-test.yaml"

    if [ -s "$URL_FILE" ]; then
        SAVED_URL=$(cat "$URL_FILE")
        echo "当前已保存的配置链接: $SAVED_URL"
        printf "直接按回车使用此链接，或粘贴新的 GitHub Raw 链接替换: "
        read -r NEW_URL
        if [ -n "$NEW_URL" ]; then
            echo "$NEW_URL" > "$URL_FILE"
        fi
    else
        printf "请输入你的 Clash/Concord 配置文件 Raw 链接: "
        read -r SUB_URL
        if [ -z "$SUB_URL" ]; then
            echo "错误：链接不能为空！"
            return 1
        fi
        echo "$SUB_URL" > "$URL_FILE"
    fi

    TARGET_URL=$(cat "$URL_FILE")
    echo ">>> 正在下载配置文件..."

    if echo "$TARGET_URL" | grep -qE '^https://(raw\.githubusercontent\.com|github\.com)/'; then
        if ! dl_with_mirrors "$TARGET_URL" "$TMP_FILE"; then
            echo "错误：配置下载失败（直连与所有加速节点均未成功），已保留旧配置。"
            rm -f "$TMP_FILE"
            return 1
        fi
    else
        if ! curl -fsSL --connect-timeout 15 "$TARGET_URL" -o "$TMP_FILE"; then
            echo "错误：配置下载失败，已保留旧配置。"
            rm -f "$TMP_FILE"
            return 1
        fi
    fi

    echo ">>> 正在检查配置语法..."
    if /usr/bin/concord -t -c "$TMP_FILE"; then
        mv -f "$TMP_FILE" "$CONF_FILE"
        concord_do_restart
        echo ">>> 配置检查通过！已更新并重启 Concord。"
    else
        echo "错误：新配置语法检查不通过！已保留旧配置，服务未受影响。"
        rm -f "$TMP_FILE"
        return 1
    fi
}

concord_restart_menu() {
    echo ">>> 正在赋权并重启 Concord..."
    concord_do_restart
    echo ">>> 重启完成！"
}

concord_view_logs() {
    echo ">>> 正在实时滚动输出 Concord 运行日志 (按 Ctrl+C 退出)："
    touch /var/log/concord.log
    tail -n 30 -f /var/log/concord.log
}

while true; do
    echo ""
    echo "=================================="
    echo "   Concord (Alpine OpenRC) 管理"
    echo "=================================="
    echo "  1. 安装 / 升级 (最新正式版)"
    echo "  2. 远程下载并更新配置"
    echo "  3. 重启服务"
    echo "  4. 查看实时日志"
    echo "  5. 指定版本安装 / 降级"
    echo "  0. 退出"
    echo "=================================="
    printf "请输入数字 [0-5]: "
    read -r choice
    echo ""
    case "$choice" in
        1) concord_install release ;;
        2) concord_update_config ;;
        3) concord_restart_menu ;;
        4) concord_view_logs ;;
        5) concord_install select ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 5 之间的数字。" ;;
    esac
done
