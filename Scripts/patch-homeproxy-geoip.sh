#!/bin/bash
# SPDX-License-Identifier: MIT
#
# 编译期处理 luci-app-homeproxy：
#   1) 把 geoip IP 源切回自建源 dominodu/china-geoip-srs，并把对应的 geoip_cn.srs 打进制件
#   2) 校验拿到的包确实是 VIKINGYFY/packages main 的最新提交（拿不到就报出来）
#   3) 校验后端是新形态（sing-box 原生 API）；旧形态会在首页显示“URLTest: 无效节点”
#
# 为什么需要这个脚本：
#   上游官方 CI（VIKINGYFY/OpenWRT-CI）本来就是直接拉 VIKINGYFY/packages。
#   之前这里拉的是自己的 fork（dominodu/packages），靠 fork 每日同步把上游改动带进来；
#   同步一旦失败或延迟，编译就会静默吃到旧包（2026-12-16、12-17 连着两天出的就是这个）。
#   现在包直接来自上游，geoip 定制在编译期打补丁，不再依赖任何同步。

set -u

HP_DIR="./package/packages/luci-app-homeproxy"
PKGS_REPO="https://github.com/VIKINGYFY/packages.git"
GEOIP_SOURCE="https://github.com/dominodu/china-geoip-srs/releases/latest/download/geoip_cn.srs"
GEOIP_VERSION_URL="https://github.com/dominodu/china-geoip-srs/releases/latest"

UPD="$HP_DIR/root/etc/homeproxy/scripts/update_resources.sh"
UCD="$HP_DIR/root/usr/share/rpcd/ucode/luci.homeproxy"
MK="$HP_DIR/Makefile"

echo "===== homeproxy 编译期处理 ====="

for f in "$UPD" "$UCD" "$MK"; do
	if [ ! -f "$f" ]; then
		echo "!! 缺少 $f —— homeproxy 包结构和预期不符，停止"
		exit 1
	fi
done

# ---------- 1) 校验并对齐上游 main 最新提交 ----------
echo "----- 校验包来源 -----"
CLONED_SHA=$(git -C "./package/packages" rev-parse HEAD 2>/dev/null || echo "")
UPSTREAM_SHA=$(git ls-remote "$PKGS_REPO" refs/heads/main 2>/dev/null | cut -f1)
echo "   克隆到的提交: $CLONED_SHA"
echo "   上游 main  : $UPSTREAM_SHA"

if [ -z "$CLONED_SHA" ]; then
	echo "!! 读不到克隆提交号，停止"
	exit 1
fi

if [ -z "$UPSTREAM_SHA" ]; then
	echo "?? 读不到上游提交号（网络问题），跳过新鲜度校验"
elif [ "$CLONED_SHA" != "$UPSTREAM_SHA" ]; then
	echo "   上游 main 有新提交，重新取一次"
	git -C "./package/packages" fetch --depth=1 origin main >/dev/null 2>&1
	git -C "./package/packages" reset --hard FETCH_HEAD >/dev/null 2>&1
	CLONED_SHA=$(git -C "./package/packages" rev-parse HEAD 2>/dev/null || echo "")
	echo "   更新后提交: $CLONED_SHA"
	if [ "$CLONED_SHA" != "$UPSTREAM_SHA" ]; then
		echo "!! 对不齐上游 main 最新提交，停止"
		exit 1
	fi
fi

# ---------- 2) geoip 源补丁 ----------
echo "----- geoip 源补丁 -----"
if ! python3 - "$UPD" "$UCD" "$GEOIP_SOURCE" "$GEOIP_VERSION_URL" <<'PYEOF'
import re, sys

upd, ucd, src, ver_url = sys.argv[1:5]

s = open(upd, encoding="utf-8").read()
s, n1 = re.subn(r'^GEOIP_SOURCE=.*$',
                'GEOIP_SOURCE="${GEOIP_SOURCE:-%s}"' % src, s, count=1, flags=re.M)
s, n2 = re.subn(r'^GEOIP_VERSION_URL=.*$',
                'GEOIP_VERSION_URL="${GEOIP_VERSION_URL:-%s}"' % ver_url, s, count=1, flags=re.M)
if n1 != 1 or n2 != 1:
    sys.exit("update_resources.sh 里 GEOIP_SOURCE/GEOIP_VERSION_URL 没匹配上 (n1=%d n2=%d)" % (n1, n2))
open(upd, "w", encoding="utf-8").write(s)

t = open(ucd, encoding="utf-8").read()
t, n3 = re.subn(r"(geoip_cn:\s*\{[\s\S]*?source:\s*)'[^']*'",
                lambda m: m.group(1) + "'%s'" % src, t, count=1)
if n3 != 1:
    sys.exit("luci.homeproxy 里 geoip_cn.source 没匹配上")
open(ucd, "w", encoding="utf-8").write(t)

print("   GEOIP_SOURCE=%d GEOIP_VERSION_URL=%d geoip_cn.source=%d" % (n1, n2, n3))
PYEOF
then
	echo "!! geoip 源补丁失败，停止"
	exit 1
fi

# ---------- 3) 后端形态检查 ----------
echo "----- 后端形态 -----"
NATIVE=$(grep -c 'sing-box api' "$UCD" 2>/dev/null || true)
CLASH=$(grep -c 'clash_api_port' "$UCD" 2>/dev/null || true)
NATIVE=${NATIVE:-0}
CLASH=${CLASH:-0}
echo "   sing-box 原生 API: $NATIVE 处 / clash_api_port: $CLASH 处"
if [ "$NATIVE" -gt 0 ]; then
	echo "   OK  新形态后端（sing-box 原生 API）"
elif [ "$CLASH" -gt 0 ]; then
	echo "!! 旧形态后端（还在读 clash_api_port）—— 首页会显示“URLTest: 无效节点”，停止"
	exit 1
else
	echo "?? 认不出后端形态，不阻断"
fi

# ---------- 4) 自建 geoip_cn.srs 打进包里 ----------
echo "----- 自建 geoip preset -----"
RES="$HP_DIR/root/etc/homeproxy/resources"
VER=$(curl -fsSL --max-time 30 -o /dev/null -w '%{url_effective}' "$GEOIP_VERSION_URL" 2>/dev/null | sed 's#.*/##')
TMP=$(mktemp)
if [ -n "$VER" ] && [ "$VER" != "$GEOIP_VERSION_URL" ] && curl -fsSL --max-time 120 -o "$TMP" "$GEOIP_SOURCE" 2>/dev/null; then
	SZ=$(wc -c < "$TMP" | tr -d ' ')
	if [ "$SZ" -gt 1000 ]; then
		mv -f "$TMP" "$RES/geoip_cn.srs"
		printf '%s\n' "$VER" > "$RES/geoip_cn.ver"
		echo "   OK  geoip_cn.srs $SZ 字节，版本 $VER"
	else
		rm -f "$TMP"
		echo "!! 下载到的 geoip_cn.srs 只有 $SZ 字节，沿用上游自带 preset"
	fi
else
	rm -f "$TMP"
	echo "!! 拿不到自建 geoip（版本号 '$VER'），沿用上游自带 preset；geoip 源仍指向自建源，路由器上点一次“更新资源”即可"
fi

# ---------- 5) 版本号 ----------
HP_VER=$(grep -Po 'PKG_VERSION:=\K.*' "$MK" | head -1)
HP_REL=$(grep -Po 'PKG_RELEASE:=\K.*' "$MK" | head -1)
echo "----- 版本 -----"
echo "   HomeProxy: $HP_VER r$HP_REL"
if [ -n "${GITHUB_ENV:-}" ]; then
	echo "HP_VERSION=$HP_VER-r$HP_REL" >> "$GITHUB_ENV"
fi
echo "===== 完成 ====="
