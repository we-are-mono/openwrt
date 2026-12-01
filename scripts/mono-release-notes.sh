#!/bin/sh
# Draft the release notes for the next release from HEAD, with Claude. They become
# the GitHub release body and the Discord announcement (mono-publish-release.sh
# reads releases/<tag>/RELEASE_NOTES.md), so a human reads and edits the draft
# before the release is approved - this only saves writing it from scratch.
#
# Inputs, all relative to the last stable release that HEAD contains:
#   - every ASK tag message between that release's ASK and HEAD's (they hold the
#     user-visible story of each ASK release; the OpenWrt bump diff is just pins)
#   - the OpenWrt first-parent commits since it (an upstream merge shows as one line)
#   - the kernel version before and after
#   - that release's notes, as the style example
# The upgrade blockquote at the end is copied verbatim from that release's notes,
# not generated: the owut commands must be exact.
#
# Calls Claude through the Claude Code CLI (`claude -p`) on the host's logged-in
# account, so it runs where Claude Code is set up (the self-hosted runner), with
# no API key. MONO_NOTES_MODEL overrides the model.
# Usage: scripts/mono-release-notes.sh [--dry-run] <out.md>
#   --dry-run: print the prompt instead of calling Claude
set -eu

cd "$(dirname "$0")/.."
DRY=""
[ "${1:-}" = --dry-run ] && { DRY=1; shift; }
OUTF=${1:?usage: $0 [--dry-run] <out.md>}
MODEL=${MONO_NOTES_MODEL:-claude-opus-5-5}
ASK_GH=https://github.com/we-are-mono/ASK
CACHE=${MONO_ASK_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/mono-ask.git}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Last stable release HEAD contains: highest rN among the mono-v* tags merged into HEAD.
PREV=$(git tag --merged HEAD -l 'mono-v*-r*' | awk -F-r '{print $NF" "$0}' | sort -n | tail -1 | cut -d' ' -f2)
[ -n "$PREV" ] || { echo "mono-release-notes: no mono-v*-r* release in HEAD's history" >&2; exit 1; }

askrel() { git show "$1:package/ask/ask-version.mk" | sed -n 's/^ASK_RELEASE:=//p'; }
kver() {
	l=$(git show "$1:target/linux/layerscape/Makefile" | sed -n 's/^KERNEL_PATCHVER *:= *\([0-9.]*\).*/\1/p' | head -1)
	echo "$l$(git show "$1:target/linux/generic/kernel-$l" | sed -n "s/^LINUX_VERSION-$l = //p")"
}
OLD_ASK=$(askrel "$PREV"); NEW_ASK=$(askrel HEAD)
OLD_K=$(kver "$PREV");     NEW_K=$(kver HEAD)

# ASK tag messages for every release in (OLD_ASK, NEW_ASK], oldest first.
[ -d "$CACHE" ] || git clone --quiet --bare --filter=blob:none "$ASK_GH.git" "$CACHE"
git -C "$CACHE" fetch --quiet --force origin '+refs/tags/*:refs/tags/*'
: > "$TMP/ask"
if [ "$OLD_ASK" != "$NEW_ASK" ]; then
	for t in $(git -C "$CACHE" tag -l 'mono-*' | sort -V); do
		v=${t#mono-}
		[ "$(printf '%s\n%s\n' "$OLD_ASK" "$v" | sort -V | tail -1)" = "$v" ] || continue
		[ "$v" = "$OLD_ASK" ] && continue
		[ "$(printf '%s\n%s\n' "$v" "$NEW_ASK" | sort -V | tail -1)" = "$NEW_ASK" ] || continue
		{ echo "### $t"; git -C "$CACHE" for-each-ref "refs/tags/$t" --format='%(contents)'; echo; } >> "$TMP/ask"
	done
fi

git log --first-parent --reverse --format='- %s (%ad)%n%w(0,2,2)%b' --date=short "$PREV..HEAD" \
	| grep -v -e '^  Co-Authored-By:' -e '^  Signed-off-by:' > "$TMP/commits"
[ -s "$TMP/commits" ] || { echo "mono-release-notes: no commits since $PREV" >&2; exit 1; }

# Style example: the published body of the previous release (falls back to a local copy).
# The forge repo comes from the 'mono' remote (origin is upstream OpenWrt), as in
# mono-publish-release.sh.
REPO=$(git remote get-url mono | sed -E 's#(git@[^:]+:|https://[^/]+/)##; s#\.git$##')
gh release view "$PREV" -R "$REPO" --json body -q .body > "$TMP/prev" 2>/dev/null \
	|| cp "releases/$PREV/RELEASE_NOTES.md" "$TMP/prev"
# Its trailing blockquote (the owut upgrade instructions) is reused as-is.
awk '/^>/ { q = q $0 "\n"; next } /^[[:space:]]*$/ { if (q != "") q = q "\n"; next } { q = "" } END { printf "%s", q }' \
	"$TMP/prev" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' > "$TMP/footer"
# Body of the example without that footer, so the model doesn't copy it.
n=$(grep -c '' "$TMP/footer" || true)
head -n "-$n" "$TMP/prev" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' > "$TMP/example"

cat > "$TMP/system" <<'EOF'
You write the release notes for Mono Gateway, an OpenWrt-based router. The notes
are posted as the GitHub release description and announced on Discord, so they
are read by router owners, not by kernel developers.

Write the notes in the same shape and voice as the example you are given:
- A level-2 heading naming the one or two changes owners will care about most,
  ending with the ASK release in parentheses, e.g. "## WireGuard hardware offload
  (ASK mono-1.3.1)". Name the kernel in the heading too if it moved.
- One line saying what moved: "This release takes ASK from mono-A to mono-B." and,
  if the kernel changed, the kernel versions in the same sentence.
- A bullet list, most important first. Each bullet opens with a bold sentence that
  states the effect an owner notices, then one to three plain sentences on what was
  wrong before and what happens now. Say what owners must do, if anything (reboot,
  install a package, re-apply a setting).
- If the commits include a merge of the upstream OpenWrt branch, end the list with
  "Includes the <branch> branch fixes up to <date of that merge>."
- Wrap lines at about 78 columns, as the example does.

Leave out: internal issue numbers (like A460), commit hashes, test and
qualification details, CI or tooling changes, refactors with no visible effect,
and the names of any specific installation or customer. Do not invent effects the
inputs do not state; if a change's effect on owners is unclear, describe it
plainly and briefly rather than guessing. Do not add upgrade instructions: they
are appended separately.

Reply with the Markdown notes only, starting with the heading.
EOF

{
	echo "<example_notes>"; cat "$TMP/example"; echo "</example_notes>"; echo
	echo "<facts>"
	echo "Previous release: $PREV"
	echo "ASK: mono-$OLD_ASK -> mono-$NEW_ASK"
	echo "Kernel: $OLD_K -> $NEW_K"
	echo "</facts>"; echo
	echo "<ask_release_messages>"; cat "$TMP/ask"; echo "</ask_release_messages>"; echo
	echo "<openwrt_commits>"; cat "$TMP/commits"; echo "</openwrt_commits>"; echo
	echo "Write the release notes for the next release from these inputs."
} > "$TMP/user"

if [ -n "$DRY" ]; then
	printf '=== system ===\n'; cat "$TMP/system"
	printf '\n=== user ===\n'; cat "$TMP/user"
	printf '\n=== footer appended verbatim ===\n'; cat "$TMP/footer"
	exit 0
fi

# Headless Claude Code on the runner host's own login (the subscription), not an
# API key. Nothing of the host session leaks in: our system prompt replaces the
# default, no tools, no MCP servers, no user/project settings (so no hooks), no
# saved session, and it runs from the empty temp dir (no CLAUDE.md, no memory).
( cd "$TMP" && claude -p --model "$MODEL" --effort high \
	--system-prompt "$(cat "$TMP/system")" \
	--tools "" --strict-mcp-config --setting-sources "" \
	--no-session-persistence --output-format json < "$TMP/user" ) > "$TMP/resp.json" || {
	echo "mono-release-notes: claude -p failed:" >&2; cat "$TMP/resp.json" >&2; exit 1; }
if [ "$(jq -r '.is_error' "$TMP/resp.json")" != false ]; then
	echo "mono-release-notes: claude reported an error:" >&2; jq -r '.result // .' "$TMP/resp.json" >&2; exit 1
fi
jq -r '.result' "$TMP/resp.json" > "$TMP/body"
grep -q '^## ' "$TMP/body" || { echo "mono-release-notes: reply has no heading:" >&2; cat "$TMP/body" >&2; exit 1; }

{ sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$TMP/body"; echo; cat "$TMP/footer"; } > "$OUTF"
echo "mono-release-notes: drafted $OUTF ($PREV -> HEAD, ASK mono-$OLD_ASK -> mono-$NEW_ASK, $(jq -r '.modelUsage | keys | join(",")' "$TMP/resp.json"))"
