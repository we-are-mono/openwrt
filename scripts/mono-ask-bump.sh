#!/bin/sh
# Pin the tree to a released ASK tag: the userspace/modules pin (ask-version.mk + the
# package mirror hashes) AND the kernel pin (mono-sync-ask-kernel.sh), then re-sync the
# committed kernel patches/SDK/DTS from it and drift-check the result. Kernel and
# userspace must come from ONE ASK commit; this is the only supported way to move it.
#
# The pin is `git rev-parse <tag>` - for ASK's annotated tags that is the TAG OBJECT
# sha, not the commit. OpenWrt's git download peels it, and every pin so far uses it.
#
# Refuses a tag that is not on github, or whose RELEASED_LINES does not name this
# tree's kernel line (layerscape KERNEL_PATCHVER). Tags up to mono-1.3.1 predate
# RELEASED_LINES and are 6.12 releases (exit 2, so automation can tell "not ours" from
# a failure). A tag whose series is cut against another kernel than this tree's
# exits 3 (needs a hand kernel bump first). Already pinned to the tag: no-op, exit 0.
#
# Needs a configured tree (.config) for the tarball download that yields the mirror
# hash. Runs on the host, not in the nix FHS env (git is not in the flake).
#
# Usage: scripts/mono-ask-bump.sh [--commit] <mono-X.Y.Z | X.Y.Z>
#   --commit: commit the bump as "layerscape: bump ASK to <tag>" (needs a clean tree)
set -eu

cd "$(dirname "$0")/.."
COMMIT=""
[ "${1:-}" = --commit ] && { COMMIT=1; shift; }
TAG=${1:?usage: $0 [--commit] <mono-X.Y.Z>}
case "$TAG" in mono-*) ;; *) TAG="mono-$TAG" ;; esac
RELEASE=${TAG#mono-}

ASK_GH=https://github.com/we-are-mono/ASK
V=package/ask/ask-version.mk
K=scripts/mono-sync-ask-kernel.sh
PKGS="ask-modules ask-flowtable"
LINE=$(sed -n 's/^KERNEL_PATCHVER *:= *\([0-9.]*\).*/\1/p' target/linux/layerscape/Makefile | head -1)

[ -f .config ] || { echo "mono-ask-bump: no .config (seed it: cp configs/mono_gateway-dk.seed .config && make defconfig)" >&2; exit 1; }
# The hash must come from OpenWrt's OWN tar (staging_dir/host/bin, first in make's PATH),
# the one every later build re-packs with: it writes "root" into GNU long-name headers
# where a distro tar leaves them empty, so a tools-less tree yields a hash the real
# build then rejects as a mismatch.
[ -x staging_dir/host/bin/tar ] || { echo "mono-ask-bump: host tools not built (no staging_dir/host/bin/tar); build the tree once first" >&2; exit 1; }
if [ -n "$COMMIT" ] && [ -n "$(git status --porcelain)" ]; then
	echo "mono-ask-bump: working tree not clean, refusing to commit" >&2
	exit 1
fi

# 1. Resolve the tag from github itself (a bare cache of ASK keeps this a few seconds
#    after the first run). Fetching from github also proves the tag is pushed.
CACHE=${MONO_ASK_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/mono-ask.git}
[ -d "$CACHE" ] || git clone --quiet --bare --filter=blob:none "$ASK_GH.git" "$CACHE"
git -C "$CACHE" fetch --quiet --force --prune origin '+refs/tags/*:refs/tags/*'
NEW=$(git -C "$CACHE" rev-parse --verify --quiet "refs/tags/$TAG") \
	|| { echo "mono-ask-bump: $TAG is not on github" >&2; exit 1; }
if RL=$(git -C "$CACHE" show "$TAG:RELEASED_LINES" 2>/dev/null); then
	RLINES=$(printf '%s\n' "$RL" | sed 's/#.*//' | tr -s ' \t' '\n' | grep .)
else
	RLINES=6.12
fi
printf '%s\n' "$RLINES" | grep -qx "$LINE" || {
	echo "mono-ask-bump: $TAG is released for $(echo $RLINES), not this tree's $LINE - refusing" >&2
	exit 2
}
# ASK cuts each line's series against one exact kernel (LINUX_VERSION in its recipe);
# OpenWrt's kernel has to be on it first, or the series fails to apply mid-build.
# That is a hand kernel bump here, so refuse now (exit 3) rather than 30 min in.
ASK_K=$(git -C "$CACHE" show "$TAG:meta-ask/recipes-kernel/linux/linux-ask_$LINE.bb" 2>/dev/null \
	| sed -n 's/^LINUX_VERSION *= *"\(.*\)"/\1/p' | head -1)
OWRT_K=$LINE$(sed -n "s/^LINUX_VERSION-$LINE = //p" "target/linux/generic/kernel-$LINE")
if [ -n "$ASK_K" ] && [ "$ASK_K" != "$OWRT_K" ]; then
	echo "mono-ask-bump: $TAG's $LINE series is cut against Linux $ASK_K, this tree is on $OWRT_K - bump the kernel to $ASK_K first" >&2
	exit 3
fi
echo "mono-ask-bump: $TAG -> $NEW (commit $(git -C "$CACHE" rev-parse "$TAG^{commit}"), lines: $(echo $RLINES))"

if grep -qx "ASK_VERSION:=$NEW" "$V" && grep -qx "ASK_VERSION=\"$NEW\"" "$K" \
   && grep -qx "ASK_SOURCE_URL:=$ASK_GH" "$V"; then
	echo "mono-ask-bump: already pinned to $TAG, nothing to do"
	exit 0
fi
OLD_RELEASE=$(sed -n 's/^ASK_RELEASE:=//p' "$V")

# 2. Repoint both pins (URLs forced to github in case the tree was on a LOCAL file:// pin;
#    bare URL in ask-version.mk, .git in the sync script - both forms are deliberate).
sed -i -E "s#^ASK_VERSION:=.*#ASK_VERSION:=$NEW#" "$V"
sed -i -E "s#^ASK_RELEASE:=.*#ASK_RELEASE:=$RELEASE#" "$V"
sed -i -E "s#^ASK_SOURCE_URL:=.*#ASK_SOURCE_URL:=$ASK_GH#" "$V"
sed -i -E "s#^ASK_URL=.*#ASK_URL=\"$ASK_GH.git\"#" "$K"
sed -i -E "s#^ASK_VERSION=.*#ASK_VERSION=\"$NEW\"#" "$K"

# 3. Mirror hash: download the tarball with the hash check skipped, then write its real
#    sha256 to every ASK package (they share one tarball, dl/ask-<sha>.tar.xz).
for p in $PKGS; do
	sed -i -E "s#^PKG_MIRROR_HASH:=.*#PKG_MIRROR_HASH:=skip#" "package/ask/$p/Makefile"
done
rm -f "dl/ask-$NEW.tar.xz"
make package/ask/ask-modules/download V=s >/dev/null
HASH=$(sha256sum "dl/ask-$NEW.tar.xz" | cut -d' ' -f1)
for p in $PKGS; do
	sed -i -E "s#^PKG_MIRROR_HASH:=.*#PKG_MIRROR_HASH:=$HASH#" "package/ask/$p/Makefile"
done
echo "mono-ask-bump: mirror hash $HASH"

# 4. Re-sync the committed kernel patches/SDK/DTS from the new pin, then drift-check.
sh "$K"
sh "$K" --check

if [ -z "$COMMIT" ]; then
	echo "mono-ask-bump: pinned $TAG (not committed). A kernel-side change needs make target/linux/clean before building."
	exit 0
fi

# The body says whether the kernel side moved: a pin-only bump touches the two
# layerscape pin records, a real one rewrites patches/SDK/DTS files beside them.
git add -A package/ask "$K" target/linux/layerscape
KFILES=$(git diff --cached --name-only -- target/linux/layerscape \
	| grep -v -e '/\.nxp-sdk-ref$' -e '/\.ask-kernel-patches$' | wc -l)
if [ "$KFILES" -eq 0 ]; then
	KLINE="No kernel, SDK or DTS change: the layerscape tree only records the new pin."
else
	KLINE="The layerscape kernel patches, SDK and DTS are re-synced from it ($KFILES files)."
fi
git commit --quiet -F - <<EOF
layerscape: bump ASK to $TAG

Moves ASK from mono-$OLD_RELEASE to $TAG ($ASK_GH/releases/tag/$TAG).
$KLINE
EOF
echo "mono-ask-bump: committed $(git log -1 --format='%h %s')"
