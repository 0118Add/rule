#!/bin/sh

if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请先切换到 root 用户再运行（Ubuntu 请先输入 sudo -i）"
    exit 1
fi

SELF_PATH=$(readlink -f "$0" 2>/dev/null || echo "$0")
if [ "$SELF_PATH" != "/usr/local/bin/concord-mgr" ] && [ -f "$SELF_PATH" ]; then
    cp -f "$SELF_PATH" /usr/local/bin/concord-mgr
    chmod +x /usr/local/bin/concord-mgr
    echo ">>> 已注册快捷管理命令，后续可直接在终端输入 concord-mgr 打开菜单。"
fi

concord_do_restart() {
    mkdir -p /etc/concord /var/lib/concord
    id -u concord >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin concord
    chown -R concord:concord /etc/concord /var/lib/concord 2>/dev/null || true
    systemctl restart concord
}

concord_install() {
    mode="${1:-release}"

    echo ">>> [1/3] 正在检查环境与系统架构..."
    if ! command -v curl >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
        apt-get update && apt-get install -y curl git tar
    fi

    raw_arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
    target_triple=""
    fallback_triple=""
    case "$raw_arch" in
        amd64|x86_64)
            # 优先使用 musl 静态兼容版本，避免 GLIBC 版本过低及老旧 CPU 指令集不兼容问题
            target_triple="x86_64-unknown-linux-musl"
            fallback_triple="x86_64-unknown-linux-gnu"
            ;;
        arm64|aarch64)
            target_triple="aarch64-unknown-linux-musl"
            fallback_triple="aarch64-unknown-linux-gnu"
            ;;
        *)
            echo "错误：Concord 官方目前仅支持 x86_64 和 arm64 架构（当前架构: $raw_arch）。"
            return 1
            ;;
    esac

    gh_host="github.com"
    gh_web="https://${gh_host}"
    gh_proxy="https://gh-proxy.com"
    repo="concord-net/concord"
    git_url="${gh_web}/${repo}.git"

    echo ">>> 正在从仓库检索可用版本列表..."
    tags_list=$(git ls-remote --tags --refs "$git_url" 2>/dev/null || \
                git ls-remote --tags --refs "${gh_proxy}/${git_url}" 2>/dev/null)

    target_tag=""
    if [ -n "$tags_list" ]; then
        if [ "$mode" = "beta" ]; then
            target_tag=$(echo "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+-(alpha|beta|rc)' | sort -V | tail -n 1)
        elif [ "$mode" = "select" ]; then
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
            target_tag=$(echo "$tags_list" | awk -F'refs/tags/' '{print $2}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+(\+[0-9]+)?$' | sort -V | tail -n 1)
        fi
    fi

    if [ -z "$target_tag" ]; then
        echo ">>> 请输入目标版本号（例如 0.1.0 或 v0.1.0 或 v0.1.0+1）："
        printf "版本号: "
        read -r input_ver
        [ -z "$input_ver" ] && return 1
        case "$input_ver" in
            v*) target_tag="$input_ver" ;;
            *)  target_tag="v${input_ver}" ;;
        esac
    fi

    file_ver=$(printf "%s" "$target_tag" | tr '+' '.')

    # 候选资产列表：优先 musl 兼容单文件/压缩包，其次 gnu 兼容版本
    bin_musl="concord-${file_ver}-${target_triple}"
    pkg_musl="${bin_musl}.tar.gz"
    bin_gnu="concord-${file_ver}-${fallback_triple}"
    pkg_gnu="${bin_gnu}.tar.gz"

    echo ">>> 锁定 Concord 目标版本: ${target_tag} (优先兼容架构: ${target_triple})"
    echo ">>> [2/3] 正在尝试下载兼容内核包..."

    dl_success=0
    dl_is_pkg=0
    tmp_file="/tmp/concord_download.tmp"
    rm -f "$tmp_file"

    for candidate in "$bin_musl" "$pkg_musl" "$bin_gnu" "$pkg_gnu"; do
        cand_url="${gh_web}/${repo}/releases/download/${target_tag}/${candidate}"
        echo ">>> 尝试获取: ${candidate} ..."
        if curl -fSL --connect-timeout 8 "$cand_url" -o "$tmp_file" 2>/dev/null || \
           curl -fSL --connect-timeout 12 "${gh_proxy}/${cand_url}" -o "$tmp_file" 2>/dev/null; then
            dl_success=1
            case "$candidate" in
                *.tar.gz) dl_is_pkg=1 ;;
                *)        dl_is_pkg=0 ;;
            esac
            echo ">>> 成功匹配并下载: ${candidate}"
            break
        fi
    done

    if [ "$dl_success" -ne 1 ]; then
        echo ">>> 所有兼容包均下载失败！请检查网络、代理状态或确认该版本号是否存在。"
        rm -f "$tmp_file"
        return 1
    fi

    echo ">>> 正在安装 Concord 内核..."
    if [ "$dl_is_pkg" -eq 0 ]; then
        mv -f "$tmp_file" /usr/bin/concord
        chmod +x /usr/bin/concord
    else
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
        find /tmp/concord_extract -type f -name "*.so*" -exec mv -f {} /usr/bin/ \; 2>/dev/null || true
        rm -rf "$tmp_file" /tmp/concord_extract
    fi

    id -u concord >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin concord
    if [ ! -f "/etc/systemd/system/concord.service" ] && [ ! -f "/lib/systemd/system/concord.service" ]; then
        cat > /etc/systemd/system/concord.service <<UNIT
[Unit]
Description=Concord Proxy Service
Documentation=https://${gh_host}/${repo}
After=network.target nss-lookup.target network-online.target

[Service]
User=concord
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
ExecStart=/usr/bin/concord run -d /var/lib/concord -c /etc/concord/config.yaml
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
UNIT
        mkdir -p /var/lib/concord
        chown -R concord:concord /var/lib/concord
        systemctl daemon-reload
    fi

    echo ">>> [3/3] 正在应用配置并重启 Concord 服务..."
    systemctl enable concord >/dev/null 2>&1
    echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-concord.conf
    sysctl -p /etc/sysctl.d/99-concord.conf >/dev/null 2>&1 || true
    concord_do_restart

    echo ">>> Concord 内核安装/切换完成！验证运行状态："
    concord --version 2>/dev/null || concord -h | head -n 2
}

concord_update_config() {
    mkdir -p /etc/concord
    URL_FILE="/etc/concord/config.url"
    CONF_FILE="/etc/concord/config.yaml"
    TMP_FILE="/tmp/concord-test.yaml"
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
    if concord -t -c "$TMP_FILE"; then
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
    journalctl -u concord -n 20 -f
}

while true; do
    echo ""
    echo "=============================="
    echo "     Concord 内核管理菜单"
    echo "=============================="
    echo "  1. 安装 / 升级 (最新正式版)"
    echo "  2. 远程下载并更新配置"
    echo "  3. 重启服务"
    echo "  4. 查看实时日志"
    echo "  5. 安装 / 升级 (最新测试版)"
    echo "  6. 指定版本安装 / 降级"
    echo "  0. 退出"
    echo "=============================="
    printf "请输入数字 [0-6]: "
    read -r choice
    echo ""
    case "$choice" in
        1) concord_install release ;;
        2) concord_update_config ;;
        3) concord_restart_menu ;;
        4) concord_view_logs ;;
        5) concord_install beta ;;
        6) concord_install select ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 6 之间的数字。" ;;
    esac
done
