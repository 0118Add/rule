#!/bin/bash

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

# 辅助函数：检测系统架构并匹配资产关键词
mh_get_arch_pattern() {
    local machine
    machine=$(uname -m)
    case "$machine" in
        x86_64|amd64)
            # 优先匹配兼容版或 v1/v2，避免老旧 CPU 出现 Illegal instruction
            echo "linux-amd64"
            ;;
        aarch64|arm64)
            echo "linux-arm64"
            ;;
        armv7l|armv7)
            echo "linux-armv7"
            ;;
        mips64el)
            echo "linux-mips64le"
            ;;
        mipsel)
            echo "linux-mipsle"
            ;;
        *)
            echo "linux-${machine}"
            ;;
    esac
}

# 核心安装函数：支持指定模式 (latest | prerelease | select)
mh_install() {
    local mode="${1:-latest}"

    echo ">>> [1/3] 正在检查环境与系统架构..."
    for cmd in curl tar gzip unzip; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            apt-get update && apt-get install -y curl tar gzip unzip
            break
        fi
    done

    local arch_pat
    arch_pat=$(mh_get_arch_pattern)
    local repo="liuran001/mihomo"
    local gh_web="https://github.com"
    local gh_proxy="https://gh-proxy.com"
    local api_url="https://github.com{repo}/releases?per_page=20"

    echo ">>> 正在从 ${repo} 检索可用版本列表..."
    local releases_json
    releases_json=$(curl -fsSL --connect-timeout 10 "$api_url" 2>/dev/null)

    # 提取所有 Release 的 tag_name 与 assets 下载链接
    local target_tag=""
    local download_url=""

    if [ -n "$releases_json" ]; then
        local all_tags
        mapfile -t all_tags < <(echo "$releases_json" | grep -oE '"tag_name":[[:space:]]*"[^"]+"' | cut -d'"' -f4)

        if [ "$mode" = "select" ] && [ ${#all_tags[@]} -gt 0 ]; then
            echo ""
            echo "=== 可选版本列表 (最近 ${#all_tags[@]} 个版本，按新到旧排列) ==="
            for i in "${!all_tags[@]}"; do
                printf "  %2d. %s\n" $((i+1)) "${all_tags[$i]}"
            done
            echo "   0. 手动输入其他版本号 / 标签"
            echo "==================================================="

            local ver_choice
            read -rp "请选择序号 [0-${#all_tags[@]}]: " ver_choice

            if [[ "$ver_choice" =~ ^[0-9]+$ ]] && [ "$ver_choice" -ge 1 ] && [ "$ver_choice" -le "${#all_tags[@]}" ]; then
                target_tag="${all_tags[$((ver_choice-1))]}"
            elif [ "$ver_choice" != "0" ]; then
                echo ">>> 输入无效，已取消操作。"
                return 1
            fi
        elif [ "$mode" = "prerelease" ] && [ ${#all_tags[@]} -gt 0 ]; then
            # 筛选包含 alpha/beta/rc/Prerelease 的最新标签，若无则取第一个
            for t in "${all_tags[@]}"; do
                if echo "$t" | grep -qiE '(alpha|beta|rc|prerelease)'; then
                    target_tag="$t"
                    break
                fi
            done
            [ -z "$target_tag" ] && target_tag="${all_tags[0]}"
        elif [ ${#all_tags[@]} -gt 0 ]; then
            # 默认最新正式版（排除预发布，若全为预发布则回退到最新）
            for t in "${all_tags[@]}"; do
                if ! echo "$t" | grep -qiE '(alpha|beta|rc|prerelease)'; then
                    target_tag="$t"
                    break
                fi
            done
            [ -z "$target_tag" ] && target_tag="${all_tags[0]}"
        fi
    fi

    # 手动输入兜底
    if [ -z "$target_tag" ]; then
        echo ">>> 未自动获取到版本，请手动输入目标 Tag（例如 Prerelease-Alpha 或 v1.19.x）："
        read -rp "Tag 名称: " target_tag
        [ -z "$target_tag" ] && return 1
    fi

    echo ">>> 锁定目标版本: ${target_tag} (匹配架构: ${arch_pat})"

    # 从 Release API 获取该 Tag 下匹配架构的精准资产链接
    local tag_api="https://github.com{repo}/releases/tags/${target_tag}"
    local tag_json
    tag_json=$(curl -fsSL --connect-timeout 10 "$tag_api" 2>/dev/null)

    if [ -n "$tag_json" ]; then
        # 优先匹配不带 v3/go 等特殊后缀的标准包，或匹配列表中的第一个对应架构包
        local candidate_urls
        candidate_urls=$(echo "$tag_json" | grep -oE '"browser_download_url":[[:space:]]*"[^"]+"' | cut -d'"' -f4 | grep -i "${arch_pat}" | grep -vE '\.(deb|rpm|sha256|txt)$')
        download_url=$(echo "$candidate_urls" | grep -E "${arch_pat}(-v1|-compatible)?(-[a-zA-Z0-9._-]+)?\.(gz|tar\.gz|zip)$" | head -n 1)
        [ -z "$download_url" ] && download_url=$(echo "$candidate_urls" | head -n 1)
    fi

    # 若 API 获取链接失败，允许手动粘贴下载链接或按常见命名拼接
    if [ -z "$download_url" ]; then
        echo ">>> 未能自动匹配资产包，请直接粘贴该版本的 GitHub 下载链接（或回车尝试默认命名）："
        read -rp "下载链接: " manual_url
        if [ -n "$manual_url" ]; then
            download_url="$manual_url"
        else
            download_url="${gh_web}/${repo}/releases/download/${target_tag}/mihomo-${arch_pat}-${target_tag}.gz"
        fi
    fi

    local pkg_name
    pkg_name=$(basename "$download_url")
    local tmp_pkg="/tmp/${pkg_name}"

    echo ">>> [2/3] 正在下载内核包: ${pkg_name}..."
    if ! curl -fSL --connect-timeout 10 "$download_url" -o "$tmp_pkg" 2>/dev/null; then
        echo ">>> 直连超时，自动切换至加速通道下载..."
        if ! curl -fSL --connect-timeout 15 "${gh_proxy}/${download_url}" -o "$tmp_pkg"; then
            echo ">>> 内核包下载失败！请检查网络、代理状态或确认资产文件名是否存在。"
            rm -f "$tmp_pkg"
            return 1
        fi
    fi

    echo ">>> 正在解压并安装 mihomo 内核..."
    rm -rf /tmp/mh_extract && mkdir -p /tmp/mh_extract

    case "$pkg_name" in
        *.tar.gz|*.tgz)
            tar -xzf "$tmp_pkg" -C /tmp/mh_extract || { echo ">>> 解压失败！"; rm -rf "$tmp_pkg" /tmp/mh_extract; return 1; }
            ;;
        *.gz)
            gunzip -c "$tmp_pkg" > /tmp/mh_extract/mihomo || { echo ">>> 解压失败！"; rm -rf "$tmp_pkg" /tmp/mh_extract; return 1; }
            ;;
        *.zip)
            unzip -q "$tmp_pkg" -d /tmp/mh_extract || { echo ">>> 解压失败！"; rm -rf "$tmp_pkg" /tmp/mh_extract; return 1; }
            ;;
        *)
            cp -f "$tmp_pkg" /tmp/mh_extract/mihomo
            ;;
    esac

    local bin_file
    bin_file=$(find /tmp/mh_extract -type f \( -name "mihomo*" -o -name "clash*" \) | head -n 1)
    if [ -z "$bin_file" ]; then
        echo ">>> 压缩包内未找到 mihomo 可执行文件！"
        rm -rf "$tmp_pkg" /tmp/mh_extract
        return 1
    fi

    mv -f "$bin_file" /usr/local/bin/mihomo
    chmod +x /usr/local/bin/mihomo
    rm -rf "$tmp_pkg" /tmp/mh_extract

    # 配置 systemd 服务（使用 root 运行以完整支持 eBPF map 挂载与 TUN 网卡创建）
    if [ ! -f "/etc/systemd/system/mihomo.service" ]; then
        cat > /etc/systemd/system/mihomo.service <<'UNIT'
[Unit]
Description=mihomo Daemon (smart + eBPF + Tailscale)
Documentation=https://github.com/liuran001/mihomo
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
        systemctl daemon-reload
    fi

    echo ">>> [3/3] 正在应用系统转发并重启 mihomo 服务..."
    systemctl enable mihomo >/dev/null 2>&1
    cat > /etc/sysctl.d/99-mihomo.conf <<'SYSCTL'
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
SYSCTL
    sysctl -p /etc/sysctl.d/99-mihomo.conf >/dev/null 2>&1 || true

    # 若尚无配置文件，提示用户导入
    if [ ! -f "/etc/mihomo/config.yaml" ]; then
        echo ">>> 提示：当前 /etc/mihomo/config.yaml 不存在，请随后选择菜单 [2] 导入配置。"
    else
        mh_do_restart
    fi

    echo ">>> mihomo 内核安装/切换完成！当前运行版本："
    /usr/local/bin/mihomo -v
}

# 2. 从 GitHub 远程下载并更新配置
mh_update_config() {
    mkdir -p /etc/mihomo
    URL_FILE="/etc/mihomo/config.url"
    CONF_FILE="/etc/mihomo/config.yaml"
    TMP_FILE="/tmp/mihomo-test.yaml"
    GH_PROXY="https://gh-proxy.com"

    if [ -s "$URL_FILE" ]; then
        SAVED_URL=$(cat "$URL_FILE")
        echo "当前已保存的配置链接: $SAVED_URL"
        read -rp "直接按回车使用此链接，或粘贴新的配置文件链接替换: " NEW_URL
        if [ -n "$NEW_URL" ]; then
            echo "$NEW_URL" > "$URL_FILE"
        fi
    else
        read -rp "请输入你的配置文件（YAML）下载链接: " SUB_URL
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

# 3. 重启
mh_restart_menu() {
    echo ">>> 正在重启 mihomo..."
    mh_do_restart
    echo ">>> 重启完成！"
}

# 4. 看日志
mh_view_logs() {
    echo ">>> 正在实时滚动输出 mihomo 运行日志 (按 Ctrl+C 退出)："
    journalctl -u mihomo -n 30 -f
}

while true; do
    echo ""
    echo "========================================"
    echo "  mihomo (liuran001 smart+eBPF) 管理菜单"
    echo "========================================"
    echo "  1. 安装 / 升级 (最新正式版)"
    echo "  2. 远程下载并更新配置 (config.yaml)"
    echo "  3. 重启服务"
    echo "  4. 查看实时日志"
    echo "  5. 安装 / 升级 (最新 Alpha/测试版)"
    echo "  6. 指定版本安装 / 降级"
    echo "  0. 退出"
    echo "========================================"
    read -rp "请输入数字 [0-6]: " choice
    echo ""
    case "$choice" in
        1) mh_install latest ;;
        2) mh_update_config ;;
        3) mh_restart_menu ;;
        4) mh_view_logs ;;
        5) mh_install prerelease ;;
        6) mh_install select ;;
        0) exit 0 ;;
        *) echo "输入无效，请输入 0 到 6 之间的数字。" ;;
    esac
done
