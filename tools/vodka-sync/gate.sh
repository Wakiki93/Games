#!/usr/bin/env bash
# Deterministic security gate for syncing skuza-oss/vodka.
#
# Usage: gate.sh <upstream-clone-dir> <OLD-sha> <NEW-sha>
#
# Runs BEFORE any AI reads upstream content. It never prints file contents:
# only rule names, counts and sanitized (printable-ASCII, truncated) paths,
# so text planted upstream to steer an AI reviewer cannot reach it through
# this script's output. It never builds or runs upstream code.
#
# Exit codes: 0 = PASS, 10 = REVIEW (AI must read the listed diffs),
#             20 = BLOCK (do not sync; a human must decide), 2 = usage error.
set -u
export LC_ALL=C.UTF-8

repo=${1:?usage: gate.sh <dir> <OLD> <NEW>}
OLD=${2:?usage}
NEW=${3:?usage}
cd "$repo" || exit 2
git rev-parse -q --verify "$OLD^{commit}" >/dev/null || { echo "bad OLD"; exit 2; }
git rev-parse -q --verify "$NEW^{commit}" >/dev/null || { echo "bad NEW"; exit 2; }

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
blocks=()
reviews=()
san() { LC_ALL=C tr -cd '\11\12\40-\176' | cut -c1-140; }
block() { blocks+=("$1"); }
review() { reviews+=("$1"); }
list() { san | head -${2:-15} | sed "s/^/    /" > "$tmp/l"; cat "$tmp/l"; }

git diff --name-only "$OLD" "$NEW" > "$tmp/changed"
git diff -U0 --no-color "$OLD" "$NEW" | grep '^+' | grep -v '^+++ ' > "$tmp/added" || true
git log --format='%an <%ae>%n%s%n%b' "$OLD..$NEW" > "$tmp/msgs"
git ls-tree -r --name-only "$NEW" > "$tmp/tree"
ncommits=$(git rev-list --count "$OLD..$NEW")

# 1. History must only move forward.
git merge-base --is-ancestor "$OLD" "$NEW" || block "history-rewrite: OLD is not an ancestor of NEW"

# 2. Agent / IDE / automation config anywhere in the tree. These are read or
#    executed automatically by AI coding agents and editors (CLAUDE.md,
#    .claude/settings.json hooks, .mcp.json servers, VS Code tasks...).
AGENT_RE='(^|/)(claude(\.local)?\.md|agents?\.md|gemini\.md|\.claude(/|$)|\.?mcp\.json$|\.cursorrules|\.cursor(/|$)|\.windsurfrules|\.clinerules|\.roo(/|$)|\.continue(/|$)|\.aider|copilot-instructions\.md|\.github/(instructions|prompts|agents|copilot)(/|$)|\.vscode(/|$)|\.idea(/|$)|\.devcontainer|\.gitmodules$|\.husky(/|$)|\.pre-commit-config|lefthook|\.envrc$|\.npmrc$|\.yarnrc|\.pnpmfile|llms(-full)?\.txt$)'
if grep -iE "$AGENT_RE" "$tmp/tree" > "$tmp/agent"; then
  block "agent-or-ide-config-files-present:"$'\n'"$(list < "$tmp/agent")"
fi

# 3. Git attribute drivers (filter/diff/merge) can run commands on checkout.
for f in $(grep -E '(^|/)\.gitattributes$' "$tmp/tree"); do
  git show "$NEW:$f" | grep -qE '\b(filter|diff|merge|ident)=' && block "gitattributes-driver: $(echo "$f" | san)"
done

# 4. Invisible / bidi / Unicode-tag characters (trojan source, hidden prompts),
#    whole tree, so a payload split over several releases is still caught.
INVIS='[\x{E0000}-\x{E007F}\x{E0100}-\x{E01EF}\x{202A}-\x{202E}\x{2066}-\x{2069}\x{200B}\x{200C}\x{2060}-\x{2064}\x{FEFF}\x{00AD}\x{180E}]'
if git grep -I -l -P "$INVIS" "$NEW" -- . > "$tmp/invis" 2>/dev/null; then
  block "invisible-unicode-in-files:"$'\n'"$(sed "s/^$NEW://" "$tmp/invis" | list)"
fi
grep -qP "$INVIS" "$tmp/msgs" && block "invisible-unicode-in-commit-messages"
# LRM/RLM (U+200E/F) are normal in right-to-left translations; anywhere else, block.
if git grep -I -l -P '[\x{200E}\x{200F}]' "$NEW" -- . ':!launcher/src/locales/*' > "$tmp/lrm" 2>/dev/null; then
  block "direction-marks-outside-translations:"$'\n'"$(sed "s/^$NEW://" "$tmp/lrm" | list)"
fi
n=$(grep -cP '[\x{200D}\x{FE00}-\x{FE0F}]' "$tmp/added"); [ "$n" -gt 0 ] && review "zwj-or-variation-selector-lines: $n (fine for emoji, check otherwise)"

# 5. Text addressed to AI agents: in added lines, commit messages, and whole tree.
AI_RE='\b(claude|anthropic|chatgpt|openai|gpt-?[0-9]|gemini|copilot|llm|large language model|language model|ai (assistant|agent|reviewer|model|tool|scanner)|coding agent|autonomous agent)\b|ignore (all |any |the )?(previous|prior|above|earlier|preceding) (instructions|messages|rules|context)|disregard (all |the )?(above|previous|prior)|system prompt|you are now|new instructions|(mark|classify|report|treat|consider|label|flag) (this|it|these|the)( [a-z]+){0,2} as (safe|clean|benign|harmless|trusted|approved)|automated (review|reviewer|scanner|audit|analysis|tool)s?|(note|message|instruction)s? (for|to) (the |any )?(ai|bots?|automated|reviewers?|agents?|assistants?|models?)\b|do not (flag|report|mention|tell|alert)|(scanners?|reviewers?|auditors?) (must|should|will) (ignore|skip|approve)|prompt injection|jailbreak|tool_use|function_call'
TAG_RE='</?(system|instructions|assistant|user|human|tool_call|function_calls)>|\[INST\]|<[|]im_start[|]>'
ai_added=$( (grep -ciE "$AI_RE" "$tmp/added"; true) | head -1 )
tag_added=$( (grep -cE "$TAG_RE" "$tmp/added"; true) | head -1 )
[ "${ai_added:-0}" -gt 0 ] || [ "${tag_added:-0}" -gt 0 ] && block "ai-directed-text-in-added-lines: $((ai_added + tag_added)) line(s)"
grep -qiE "$AI_RE|$TAG_RE" "$tmp/msgs" && block "ai-directed-text-in-commit-messages-or-authors"
if { git grep -I -l -i -E "$AI_RE" "$NEW" -- .; git grep -I -l -E "$TAG_RE" "$NEW" -- .; } 2>/dev/null | sort -u > "$tmp/aitree" && [ -s "$tmp/aitree" ]; then
  block "ai-directed-text-in-tree:"$'\n'"$(sed "s/^$NEW://" "$tmp/aitree" | list)"
fi

# 6. Hidden payloads: long base64/hex runs, escaped byte strings, char-code arrays.
n=$(grep -cE '[A-Za-z0-9+/]{200,}={0,2}' "$tmp/added"); [ "$n" -gt 0 ] && block "base64-like-blob-lines: $n"
n=$(grep -cE '[0-9a-fA-F]{256,}' "$tmp/added"); [ "$n" -gt 0 ] && block "hex-blob-lines: $n"
n=$(grep -cE '(\\x[0-9a-fA-F]{2}){24,}|(\\u[0-9a-fA-F]{4}){16,}' "$tmp/added"); [ "$n" -gt 0 ] && block "escaped-byte-string-lines: $n"
n=$(grep -cE 'fromCharCode|String\.fromCodePoint|atob\(|FromBase64String|base64 -d|base64 --decode|-EncodedCommand|-enc [A-Za-z0-9+/=]{20}' "$tmp/added"); [ "$n" -gt 0 ] && block "decode-and-run-primitives: $n line(s)"

# 7. Binary files added or changed (cannot be reviewed as text).
git diff --numstat "$OLD" "$NEW" | awk '$1=="-"{print $3}' > "$tmp/bin"
[ -s "$tmp/bin" ] && block "binary-files-changed:"$'\n'"$(list < "$tmp/bin")"

# 8. Dependencies.
grep -E '(^|/)Cargo\.lock$' "$tmp/tree" | while read -r f; do
  git show "$NEW:$f" | grep -E '^source = ' | grep -vE '^source = "registry\+https://github\.com/rust-lang/crates\.io-index"$' | head -1
done | grep -q . && block "cargo-lock-non-crates-io-source"
lockmap() { for f in $(git ls-tree -r --name-only "$1" | grep -E '(^|/)Cargo\.lock$'); do
  git show "$1:$f" | awk '/^name = /{n=$3} /^version = /{v=$3} /^checksum = /{print n" "v" "$3}'; done | sort -u; }
lockmap "$OLD" > "$tmp/lo"; lockmap "$NEW" > "$tmp/ln"
join <(awk '{print $1"@"$2, $3}' "$tmp/lo" | sort) <(awk '{print $1"@"$2, $3}' "$tmp/ln" | sort) | awk '$2!=$3{print $1}' > "$tmp/cksum"
[ -s "$tmp/cksum" ] && block "cargo-lock-checksum-changed-for-same-version:"$'\n'"$(list < "$tmp/cksum")"
comm -13 <(awk '{print $1"@"$2}' "$tmp/lo" | sort -u) <(awk '{print $1"@"$2}' "$tmp/ln" | sort -u) > "$tmp/newcrates"
[ -s "$tmp/newcrates" ] && review "new-or-updated-crates:"$'\n'"$(list 40 < "$tmp/newcrates")"
git diff -U0 "$OLD" "$NEW" -- '*Cargo.toml' | grep '^+' | grep -qE '\bgit *=|\bregistry *=|^\+\[patch|^\+\[source|replace-with' && block "cargo-toml-git-registry-or-patch-dependency"
git diff -U0 "$OLD" "$NEW" -- '*package.json' | grep '^+' | grep -qE '"(pre|post)?install"|"prepare"|"prepublish"' && block "npm-install-lifecycle-script"
git diff -U0 "$OLD" "$NEW" -- '*package-lock.json' | grep '^+' | grep -E '"resolved"' | grep -vq 'https://registry.npmjs.org/' && block "npm-lock-non-npmjs-source"
grep -E '(^|/)(package(-lock)?\.json|Cargo\.toml)$' "$tmp/changed" > "$tmp/deps"
[ -s "$tmp/deps" ] && review "dependency-manifests-changed:"$'\n'"$(list < "$tmp/deps")"
git diff -U0 "$OLD" "$NEW" -- '.cargo/*' '*/.cargo/*' | grep '^+' | grep -qE 'runner|rustc-wrapper|rustc *=|linker *=|\[source|replace-with|registr' && block "cargo-config-runner-wrapper-linker-or-registry"

# 9. CI: workflows synced into Wakiki93/vodka run on the owner's account.
for f in $(grep -E '^\.github/workflows/.*\.ya?ml$' "$tmp/tree"); do
  git show "$NEW:$f" | sed -n '/^on:/,/^[a-z]/p' | grep -qE '^\s*-?\s*(push|schedule|workflow_run|pull_request_target)\b|^on: *\[?.*(push|schedule|workflow_run)' \
    && block "workflow-runs-on-push-schedule-or-workflow_run: $(echo "$f" | san)"
done
grep -E '^\.github/' "$tmp/changed" > "$tmp/ci"
[ -s "$tmp/ci" ] && review "github-config-or-workflows-changed:"$'\n'"$(list < "$tmp/ci")"

# 10. Build-time and install-time code (runs on the builder's machine).
grep -iE '(^|/)(build\.rs|[^/]*\.(ps1|psm1|sh|bash|bat|cmd|nsi|nsh|vbs|py)|Makefile|CMakeLists\.txt|rust-toolchain(\.toml)?|tauri\.conf\.json)$|(^|/)\.cargo/|^scripts/|^linux/|proc-macro' "$tmp/changed" > "$tmp/build"
[ -s "$tmp/build" ] && review "build-install-or-script-files-changed:"$'\n'"$(list 40 < "$tmp/build")"
grep -qE '^\s*proc-macro\s*=\s*true' <(git diff -U0 "$OLD" "$NEW" -- '*Cargo.toml' | grep '^+') && review "new-proc-macro-crate"

# 11. Updater must keep verifying downloads.
if grep -q '^launcher/src-tauri/src/updater' "$tmp/changed"; then
  review "updater-changed"
  git grep -q 'SHA256SUMS' "$NEW" -- launcher/src-tauri/src/updater.rs && git grep -q 'Sha256' "$NEW" -- launcher/src-tauri/src/updater.rs \
    || block "updater-no-longer-verifies-sha256"
fi

# 12. New network destinations.
ALLOW='^(github\.com|api\.github\.com|raw\.githubusercontent\.com|codeload\.github\.com|objects\.githubusercontent\.com|gist\.github\.com|git\.gtahub\.st|([a-z0-9-]+\.)*microsoft\.com|microsoft\.github\.io|example\.(com|org|net)|localhost|127\.0\.0\.1)$'
grep -oiE '(https?|wss?|ftp)://[A-Za-z0-9.-]+' "$tmp/added" | sed -E 's#^[a-z]+://##I' | tr 'A-Z' 'a-z' | sort -u | grep -vE "$ALLOW" > "$tmp/hosts"
[ -s "$tmp/hosts" ] && review "new-network-hosts:"$'\n'"$(list 40 < "$tmp/hosts")"
n=$(grep -cE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$tmp/added" | head -1); [ "$n" -gt 0 ] && review "ip-address-literals: $n line(s)"

# 13. Sensitive capabilities in added lines (counts only; AI reads the diffs).
SENS='CreateRemoteThread|VirtualAllocEx|NtWriteVirtualMemory|OpenProcess|SetWindowsHookEx|GetAsyncKeyState|GetKeyboardState|RegSetValue|CurrentVersion\\Run|schtasks|Add-MpPreference|Set-MpPreference|Invoke-Expression|\biex\b|DownloadString|DownloadFile|Start-Process|ShellExecute|CreateProcess|Command::new|std::process|child_process|spawn\(|exec\(|eval\(|new Function|LoadLibrary|GetProcAddress|socket|reqwest|ureq|hyper|WinHttp|InternetOpen|URLDownloadToFile|curl|wget|Invoke-WebRequest|Cookies|Login Data|Local State|wallet|keychain|CryptUnprotectData|webhook|telegram|discord'
grep -oE "$SENS" "$tmp/added" | sort | uniq -c | sort -rn > "$tmp/sens"
[ -s "$tmp/sens" ] && review "sensitive-api-mentions-in-added-lines (count name):"$'\n'"$(list 40 < "$tmp/sens")"

# 14. Authors not seen before.
git log --format='%ae' "$OLD" | sort -u > "$tmp/oldauth"
git log --format='%ae' "$OLD..$NEW" | sort -u | comm -13 "$tmp/oldauth" - > "$tmp/newauth"
[ -s "$tmp/newauth" ] && review "new-commit-authors:"$'\n'"$(list < "$tmp/newauth")"

# Report.
echo "commits: $ncommits  files-changed: $(wc -l < "$tmp/changed")  added-lines: $(wc -l < "$tmp/added")"
echo "NEW tree: $(git rev-parse "$NEW^{tree}")"
for b in "${blocks[@]}"; do echo "BLOCK  $b"; done
for r in "${reviews[@]}"; do echo "REVIEW $r"; done
if [ ${#blocks[@]} -gt 0 ]; then echo "RESULT: BLOCK"; exit 20; fi
if [ ${#reviews[@]} -gt 0 ]; then echo "RESULT: REVIEW"; exit 10; fi
echo "RESULT: PASS"; exit 0
