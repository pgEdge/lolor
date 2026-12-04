#!/bin/sh
# Smoke test for install-hook.sh and review-staged.sh against a throwaway
# HOME, so the real global git config, hooks and skills are not touched, and
# with a stub claude on PATH that records its prompt and prints the verdict
# named in STUB_VERDICT.  Run: sh scripts/selftest.sh

set -eu

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SKILL_NAME="$(basename "$SKILL_DIR")"
NAME="${SKILL_NAME%-commit-review}"
T="$(mktemp -d "${TMPDIR:-/tmp}/commit-review-selftest.XXXXXX")"
trap 'rm -rf "$T"' EXIT

export HOME="$T/home" XDG_CONFIG_HOME="$T/home/.config" CLAUDE_SKILLS_DIR="$T/home/.claude/skills"
# git reads these over HOME, so without this a user who keeps the global
# config elsewhere would have the real one changed.
unset GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM
# A caller that runs this from a hook or a script may export these, and git
# would then use the caller's repository and index instead of the throwaway
# one.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir -p "$HOME" "$T/bin"
cat > "$T/bin/claude" <<'STUB'
#!/bin/sh
case "$1" in --help) echo "  --tools <tools...>"; exit 0 ;; esac
cat > "$STUB_PROMPT"
snap="$(sed -n 's/^Repository snapshot: \([^ ]*\) .*/\1/p' "$STUB_PROMPT")"
[ -f "$snap/a.txt" ] && cp "$snap/a.txt" "$STUB_PROMPT.a.txt"
[ -f "$snap/big.csv" ] && cp "$snap/big.csv" "$STUB_PROMPT.big.csv"
bef="$(dirname "$snap")/before"
[ -f "$bef/gone.txt" ] && cp "$bef/gone.txt" "$STUB_PROMPT.gone.txt"
[ -f "$bef/a.txt" ] && cp "$bef/a.txt" "$STUB_PROMPT.before.a.txt"
[ -f "$bef/kind.txt" ] && cp "$bef/kind.txt" "$STUB_PROMPT.before.kind.txt"
if [ -L "$snap/out.link" ] || [ -e "$snap/out.link" ]; then touch "$STUB_PROMPT.link"; fi
[ -n "${STUB_SLEEP:-}" ] && sleep "$STUB_SLEEP"
case "${STUB_VERDICT:-APPROVE}" in
    TWO) printf 'VERDICT: APPROVE\n\nVERDICT: REJECT\n' ;;
    APPROVED) printf 'VERDICT: APPROVED\n\nSummary: stub.\n' ;;
    *) printf 'VERDICT: %s\n\nSummary: stub.\n' "${STUB_VERDICT:-APPROVE}" ;;
esac
STUB
chmod +x "$T/bin/claude"
export PATH="$T/bin:$PATH" STUB_PROMPT="$T/prompt"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }

# The committer's own diff and filter configuration must not reach the
# reviewer: an external diff, and a required smudge filter (as git-lfs
# installs) whose command fails because the object is not here.
printf '#!/bin/sh\necho EXTERNAL-DIFF\n' > "$T/bin/extdiff"
chmod +x "$T/bin/extdiff"
git config --global diff.external "$T/bin/extdiff"
git config --global filter.lfs.process "$T/bin/lfs-fails"
git config --global filter.lfs.smudge "$T/bin/lfs-fails"
git config --global filter.lfs.clean cat
git config --global filter.lfs.required true
printf '#!/bin/sh\ntouch "%s/lfs-ran"\nexit 1\n' "$T" > "$T/bin/lfs-fails"
chmod +x "$T/bin/lfs-fails"

# A global hooks directory that was already configured, with one hook, and
# with one of the hooks that replace a step of git.
mkdir -p "$T/oldhooks"
printf '#!/bin/sh\necho OLD-GLOBAL-PRE-COMMIT\n' > "$T/oldhooks/pre-commit"
printf '#!/bin/sh\nexit 0\n' > "$T/oldhooks/push-to-checkout"
chmod +x "$T/oldhooks/pre-commit" "$T/oldhooks/push-to-checkout"
git config --global core.hooksPath "~/../oldhooks"

sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null
[ "$(git config --global core.hooksPath)" = "$HOME/.config/git/hooks" ] || fail "core.hooksPath not set"
[ "$(cat "$HOME/.config/git/hooks/previous-hooks-path")" = "$HOME/../oldhooks" ] || fail "previous hooks path not recorded or not expanded"
pass "install records the previous global hooks path with tilde expanded"
[ "$HOME/.config/git/hooks/push-to-checkout" -ef "$T/oldhooks/push-to-checkout" ] || fail "the previous push-to-checkout is not linked"
[ ! -e "$HOME/.config/git/hooks/proc-receive" ] || fail "a proc-receive hook appeared from nowhere"
pass "a push-to-checkout hook of the previous global directory is still found by git"

# The dispatcher is renamed into place, so a reinstall gives it a new inode
# and a hook that is running keeps the file it started with; no temporary
# copy is left behind.
ino="$(ls -i "$HOME/.config/git/hooks/commit-review-dispatch" | awk '{print $1}')"
sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null
[ "$(ls -i "$HOME/.config/git/hooks/commit-review-dispatch" | awk '{print $1}')" != "$ino" ] || fail "the dispatcher was rewritten in place"
[ -x "$HOME/.config/git/hooks/commit-review-dispatch" ] || fail "the dispatcher is not executable after a reinstall"
ls "$HOME/.config/git/hooks"/.commit-review-dispatch.* >/dev/null 2>&1 && fail "a temporary dispatcher was left behind"
pass "a reinstall replaces the dispatcher by rename"

# Repository named after the skill, with its own pre-commit and commit-msg.
R="$T/$NAME"
git init -q "$R"
cd "$R"
git remote add origin "https://github.invalid/someone/$NAME.git"
printf '#!/bin/sh\necho LOCAL-PRE-COMMIT\n' > .git/hooks/pre-commit
printf '#!/bin/sh\necho LOCAL-COMMIT-MSG\n' > .git/hooks/commit-msg
chmod +x .git/hooks/pre-commit .git/hooks/commit-msg

# The previously configured global directory's hook runs.  The repository's
# own hooks do not: with a global hooks directory git did not run them
# before the install either.
printf 'zero\n' > z.txt
git add z.txt
out="$(STUB_VERDICT=APPROVE git commit -q -m 'Zero.' 2>&1)" || fail "first commit refused: $out"
echo "$out" | grep -q OLD-GLOBAL-PRE-COMMIT || fail "previous global pre-commit did not run"
echo "$out" | grep -q LOCAL-PRE-COMMIT && fail "the local pre-commit ran although a global hooks directory was in use"
pass "the previous global hooks directory is chained, and local hooks stay off as before"

# Per-commit review is opt-in; turn it on for the checks that follow.  The
# default-off behaviour is checked at the end.
git config --global "$NAME.commitReview" true

# A hook file sitting in the hooks directory itself is moved aside and kept,
# and a relative symlink there still resolves after the move.
printf '#!/bin/sh\necho IN-PLACE-POST-COMMIT\n' > "$HOME/.config/git/hooks/post-commit.real"
chmod +x "$HOME/.config/git/hooks/post-commit.real"
# From here on, as on a machine that had no global hooks directory: the
# repository's own hooks run.
rm -f "$HOME/.config/git/hooks/previous-hooks-path" "$HOME/.config/git/hooks/local-hooks-off"
mv "$HOME/.config/git/hooks/post-commit.real" "$HOME/.config/git/hooks/post-commit"
# The hooks directory itself sits behind a symlinked ancestor of another
# depth, as dotfiles layouts do, and the relative link is written for the
# physical location.
mkdir -p "$HOME/src/dotfiles/config"
mv "$HOME/.config/git" "$HOME/src/dotfiles/config/git"
ln -s "$HOME/src/dotfiles/config/git" "$HOME/.config/git"
printf '#!/bin/sh\necho DOTFILES-POST-MERGE\n' > "$HOME/src/dotfiles/post-merge"
chmod +x "$HOME/src/dotfiles/post-merge"
rm -f "$HOME/.config/git/hooks/post-merge"
ln -s ../../../post-merge "$HOME/.config/git/hooks/post-merge"
[ -x "$HOME/.config/git/hooks/post-merge" ] || fail "test setup: relative link does not resolve"
sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null
[ -x "$HOME/.config/git/hooks/previous/post-commit" ] || fail "in-place hook not moved to previous/"
[ -x "$HOME/.config/git/hooks/previous/post-merge" ] || fail "relative symlink hook dangles after the move"
pass "install keeps a hook file and a relative symlink behind a symlinked ancestor"

# A conflict with an entry already in previous/ stops the install before
# anything is moved: the other in-place hook stays where it was.
printf '#!/bin/sh\necho A\n' > "$HOME/.config/git/hooks/pre-rebase.real"
printf '#!/bin/sh\necho B\n' > "$HOME/.config/git/hooks/post-checkout.real"
chmod +x "$HOME/.config/git/hooks/pre-rebase.real" "$HOME/.config/git/hooks/post-checkout.real"
mv "$HOME/.config/git/hooks/pre-rebase.real" "$HOME/.config/git/hooks/pre-rebase"
mv "$HOME/.config/git/hooks/post-checkout.real" "$HOME/.config/git/hooks/post-checkout"
printf '#!/bin/sh\necho OLD\n' > "$HOME/.config/git/hooks/previous/post-checkout"
if sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null 2>&1; then
    fail "install went ahead over a previous/ conflict"
fi
[ -f "$HOME/.config/git/hooks/pre-rebase" ] && ! [ -L "$HOME/.config/git/hooks/pre-rebase" ] || fail "a hook was moved despite the conflict"
rm -f "$HOME/.config/git/hooks/previous/post-checkout"
sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null
[ -x "$HOME/.config/git/hooks/previous/pre-rebase" ] && [ -x "$HOME/.config/git/hooks/previous/post-checkout" ] || fail "hooks not moved after the conflict was cleared"
pass "a previous/ conflict moves nothing, and the install completes once cleared"

# Stage one content and leave different content in the working tree: the
# reviewer must see the staged one.
printf 'one\n' > a.txt
git add a.txt
printf 'unstaged\n' > a.txt
out="$(STUB_VERDICT=APPROVE git commit -q -m 'First.' 2>&1)" || fail "approved commit refused: $out"
[ "$(cat "$STUB_PROMPT.a.txt")" = one ] || fail "reviewer saw the working tree, not the index"
echo "$out" | grep -q LOCAL-PRE-COMMIT || fail "local pre-commit did not run"
echo "$out" | grep -q LOCAL-COMMIT-MSG || fail "local commit-msg did not run"
echo "$out" | grep -q IN-PLACE-POST-COMMIT || fail "moved post-commit did not run"
grep -q '^## Commit message' "$STUB_PROMPT" || fail "prompt has no commit message"
grep -q '^+one$' "$STUB_PROMPT" || fail "prompt has no diff"
grep -q 'EXTERNAL-DIFF' "$STUB_PROMPT" && fail "the committer's external diff reached the prompt"
pass "APPROVE commits, local and kept hooks run, prompt carries message and diff, reviewer sees the index"
git checkout -q -- a.txt
grep -q '^# Reviewing a change' "$STUB_PROMPT" && fail "a repository without REVIEW.md got a checklist from somewhere"

# REVIEW.md at the root reaches the prompt once it is committed, and the
# committed copy is used: a staged edit to it shows only in the diff.
printf '# Reviewing a change\n\nREVIEW-GUIDE-ONE\n' > REVIEW.md
git add REVIEW.md
STUB_VERDICT=APPROVE git commit -q -m 'Guide.' >/dev/null 2>&1 || fail "commit adding REVIEW.md refused"
grep -q '^REVIEW-GUIDE-ONE$' "$STUB_PROMPT" && fail "the index copy of REVIEW.md was used before it was committed"
printf '# Reviewing a change\n\nREVIEW-GUIDE-TWO\n' > REVIEW.md
git add REVIEW.md
STUB_VERDICT=APPROVE git commit -q -m 'Guide two.' >/dev/null 2>&1 || fail "commit editing REVIEW.md refused"
grep -q '^REVIEW-GUIDE-ONE$' "$STUB_PROMPT" || fail "the committed REVIEW.md is missing from the prompt"
grep -q '^REVIEW-GUIDE-TWO$' "$STUB_PROMPT" && fail "the staged REVIEW.md replaced the committed one"
grep -q '^+REVIEW-GUIDE-TWO$' "$STUB_PROMPT" || fail "the staged edit to REVIEW.md is missing from the diff"
pass "the committed REVIEW.md is appended to the prompt and a staged edit to it is only diffed"

# The first commit of a repository has no HEAD.  Its staged REVIEW.md is part
# of the change under review, so it is diffed and not used as the rules.
F="$T/first/$NAME"
git init -q "$F"
cd "$F"
git remote add origin "https://github.invalid/someone/$NAME.git"
printf '# Reviewing a change\n\nREVIEW-GUIDE-FIRST\n' > REVIEW.md
git add REVIEW.md
STUB_VERDICT=APPROVE git commit -q -m 'Initial.' >/dev/null 2>&1 || fail "initial commit refused"
grep -q '^REVIEW-GUIDE-FIRST$' "$STUB_PROMPT" && fail "the staged REVIEW.md was used as the rules for the initial commit"
grep -q '^+REVIEW-GUIDE-FIRST$' "$STUB_PROMPT" || fail "the staged REVIEW.md is missing from the diff of the initial commit"
pass "an initial commit does not take its rules from the staged REVIEW.md"

# A repository under another name is reviewed once it names the skill, and
# one that only shares the name is left alone once it says none.
E="$T/enrol/renamed-fork"
git init -q "$E"
cd "$E"
git remote add origin "https://github.invalid/someone/renamed-fork.git"
printf 'e\n' > e.txt
git add e.txt
STUB_VERDICT=REJECT git commit -q -m 'Other name.' >/dev/null 2>&1 || fail "a repository under another name was reviewed"
printf 'e2\n' > e.txt
git add e.txt
git config commitReview.skill "$(printf '%s' "$NAME" | tr 'a-z' 'A-Z')"
if STUB_VERDICT=REJECT git commit -q -m 'Enrolled.' >/dev/null 2>&1; then
    fail "commitReview.skill did not route the commit to the reviewer"
fi
cd "$F"
printf 'f2\n' > f.txt
git add f.txt
git config commitReview.skill none
STUB_VERDICT=REJECT git commit -q -m 'Opted out.' >/dev/null 2>&1 || fail "commitReview.skill none did not keep the repository out"
git config --unset commitReview.skill
pass "commitReview.skill routes a repository to a skill in any letter case, and none keeps it out"
cd "$R"

printf 'two\n' > a.txt
git add a.txt
if STUB_VERDICT=REJECT git commit -q -m 'Second.' >/dev/null 2>&1; then
    fail "rejected commit went through"
fi
[ "$(git log --oneline | wc -l | tr -d ' ')" = 4 ] || fail "rejected commit landed"
ls "$R/.git/$NAME-reviews"/*.md >/dev/null 2>&1 || fail "no report written"
pass "REJECT refuses the commit and writes a report"

if STUB_VERDICT=APPROVE git commit -q -m 'Third.' >/dev/null 2>&1; then
    git mv a.txt b.txt
    git add b.txt
    STUB_VERDICT=APPROVE git commit -q -m 'Rename.' >/dev/null 2>&1 || fail "rename commit refused"
    grep -q '^-two$' "$STUB_PROMPT" || fail "rename hides the removal"
    grep -q '^+two$' "$STUB_PROMPT" || fail "rename hides the addition"
    pass "a rename is shown as removal and addition"
else
    fail "third commit refused"
fi

# A path with a quote, a bracket, a space and a non-ASCII byte is diffed
# literally, so the prompt carries its change and no empty diff block.
odd='we"ird [1] é.txt'
printf 'odd\n' > "$odd"
printf 'plain\n' > 'é.txt'
git add -- "$odd" 'é.txt'
STUB_VERDICT=APPROVE git commit -q -m 'Odd.' >/dev/null 2>&1 || fail "odd path commit refused"
grep -q '^+odd$' "$STUB_PROMPT" || fail "odd path's diff is missing from the prompt"
grep -q '^+plain$' "$STUB_PROMPT" || fail "non-ASCII path's diff is missing from the prompt"
grep -q '^+++ b/é.txt$' "$STUB_PROMPT" || fail "non-ASCII path is quoted in the diff header"
grep -q 'not included' "$STUB_PROMPT" && fail "odd path was listed as not included"
pass "paths with quote, bracket, space and non-ASCII bytes are diffed literally and shown unquoted"

# A temporary directory that cannot be created refuses the commit instead of
# reviewing a partial tree.
printf 'y\n' > a.txt
git add a.txt
if out="$(TMPDIR="$T/does-not-exist" STUB_VERDICT=APPROVE git commit -q -m 'Notmp.' 2>&1)"; then
    fail "commit went through with an unusable TMPDIR"
fi
echo "$out" | grep -q 'cannot create a temporary directory' || fail "refused for another reason: $out"
pass "an unusable temporary directory refuses the commit"

# A file behind the required lfs filter, whose process command fails here,
# is snapshotted as its index content, and the commit is not refused.  A
# -diff attribute staged with it does not hide its hunk.
printf 'big.csv filter=lfs -diff\n' > .gitattributes
printf 'pointer\n' > big.csv
# Added with the filter off, and with an old mtime so git's index refresh
# at commit time does not run the clean side of the failing filter, which
# a real git-lfs would pass.
touch -t 200001010000 big.csv
git -c filter.lfs.process= -c filter.lfs.clean= -c filter.lfs.required=false add .gitattributes big.csv
out="$(STUB_VERDICT=APPROVE git commit -q -m 'Pointer.' 2>&1)" || fail "commit refused with a failing lfs filter: $out"
[ "$(cat "$STUB_PROMPT.big.csv")" = pointer ] || fail "snapshot did not hold the index content of the filtered file"
[ ! -e "$T/lfs-ran" ] || fail "the lfs process filter was started for the snapshot"
grep -q '^+pointer$' "$STUB_PROMPT" || fail "a -diff attribute hid the hunk"
pass "the lfs filter is not started for the snapshot, the index content is used, and -diff hides nothing"

# A byte that is not valid UTF-8 is text all the same.  (Such a byte in a
# path is not tried: the macOS filesystem refuses the name.)
# Run under a UTF-8 locale explicitly, which is where BSD tr would stop.
printf 'caf\351\n' > latin1.txt
git add latin1.txt
LC_ALL=en_US.UTF-8 STUB_VERDICT=APPROVE git commit -q -m 'Latin.' >/dev/null 2>&1 || fail "latin-1 commit refused"
LC_ALL=C grep -q '^+caf' "$STUB_PROMPT" || fail "latin-1 content missing from the prompt"
grep -q '(binary)' "$STUB_PROMPT" && fail "latin-1 content listed as binary"
pass "a byte invalid in UTF-8 is still diffed as text"

# A small binary is listed, not dumped into the prompt.
printf 'PNG\000\001\002BINARY-MARK\000\n' > pic.bin
git add pic.bin
STUB_VERDICT=APPROVE git commit -q -m 'Binary.' >/dev/null 2>&1 || fail "binary commit refused"
grep -q '^pic.bin (binary)$' "$STUB_PROMPT" || fail "binary file not listed"
grep -q 'BINARY-MARK' "$STUB_PROMPT" && fail "binary bytes reached the prompt"
pass "a small binary is listed instead of diffed"

# Over budget, the file is listed instead of diffed.
printf 'budget\n' > a.txt
git add a.txt
COMMIT_REVIEW_MAX_DIFF_BYTES=10 STUB_VERDICT=APPROVE git commit -q -m 'Budget.' >/dev/null 2>&1 || fail "over-budget commit refused"
grep -q '^+budget$' "$STUB_PROMPT" && fail "over-budget diff was included"
grep -q 'not included' "$STUB_PROMPT" || fail "over-budget file was not listed"
grep -Fxq 'a.txt (pre-image under before/)' "$STUB_PROMPT" || fail "over-budget file name missing from the list"
[ "$(cat "$STUB_PROMPT.before.a.txt" 2>/dev/null)" = y ] || fail "pre-image of the modified file not available under before/"
pass "a diff over the budget is listed for reading, with the version it replaces under before/"

# An added file over the budget has no pre-image and is read from the
# snapshot; a file that becomes a symbolic link keeps its old content.
printf 'regular content\n' > kind.txt
git add kind.txt
rm -f "$STUB_PROMPT.before.kind.txt"
COMMIT_REVIEW_MAX_DIFF_BYTES=10 STUB_VERDICT=APPROVE git commit -q -m 'Add kind.' >/dev/null 2>&1 || fail "over-budget addition refused"
grep -Fxq 'kind.txt' "$STUB_PROMPT" || fail "over-budget addition not listed plainly"
[ ! -e "$STUB_PROMPT.before.kind.txt" ] || fail "an added file got a pre-image"
rm -f kind.txt
ln -s a.txt kind.txt
git add kind.txt
COMMIT_REVIEW_MAX_DIFF_BYTES=10 STUB_VERDICT=APPROVE git commit -q -m 'Link kind.' >/dev/null 2>&1 || fail "type change commit refused"
grep -Fxq 'kind.txt (pre-image under before/)' "$STUB_PROMPT" || fail "type change not listed with a pre-image"
[ "$(cat "$STUB_PROMPT.before.kind.txt" 2>/dev/null)" = 'regular content' ] || fail "content replaced by a symbolic link not kept under before/"
git rm -q kind.txt
STUB_VERDICT=APPROVE git commit -q -m 'Drop kind.' >/dev/null 2>&1 || fail "commit removing the link refused"
pass "an over-budget addition has no pre-image, and a file turned into a link keeps its old content"

# A deletion whose diff is over the budget: the snapshot cannot hold the gone
# file, so its pre-image is written under before/ for the reviewer to read.
printf 'secret line one\nsecret line two\n' > gone.txt
git add gone.txt
STUB_VERDICT=APPROVE git commit -q -m 'Add gone.' >/dev/null 2>&1 || fail "setup commit for deletion refused"
git rm -q gone.txt
COMMIT_REVIEW_MAX_DIFF_BYTES=10 STUB_VERDICT=APPROVE git commit -q -m 'Remove gone.' >/dev/null 2>&1 || fail "deletion commit refused"
grep -q '^gone.txt (deleted; pre-image under before/)$' "$STUB_PROMPT" || fail "deleted file not listed as recoverable"
[ "$(cat "$STUB_PROMPT.gone.txt" 2>/dev/null)" = "$(printf 'secret line one\nsecret line two')" ] \
    || fail "pre-image of the deleted file not available under before/"
pass "a deletion over budget leaves its pre-image under before/"

# A binary deletion: its pre-image is written too, listed as binary.
printf 'OBJ\000\001\002GONE-BIN\000\n' > gone.bin
git add gone.bin
STUB_VERDICT=APPROVE git commit -q -m 'Add gone.bin.' >/dev/null 2>&1 || fail "setup commit for binary deletion refused"
git rm -q gone.bin
STUB_VERDICT=APPROVE git commit -q -m 'Remove gone.bin.' >/dev/null 2>&1 || fail "binary deletion commit refused"
grep -q '^gone.bin (deleted, binary; pre-image under before/)$' "$STUB_PROMPT" || fail "binary deletion not listed"
grep -q 'GONE-BIN' "$STUB_PROMPT" && fail "binary pre-image bytes reached the prompt"
pass "a binary deletion is listed with its pre-image kept under before/"

# A symbolic link in the index is not written into the snapshot, where the
# reviewer's tools would follow it out; it is listed with its target.
printf 'OUTSIDE-SECRET\n' > "$T/outside"
ln -s "$T/outside" out.link
git add out.link
rm -f "$STUB_PROMPT.link"
STUB_VERDICT=APPROVE git commit -q -m 'Link.' >/dev/null 2>&1 || fail "symlink commit refused"
[ ! -e "$STUB_PROMPT.link" ] || fail "a symbolic link reached the snapshot"
grep -Fxq "out.link -> $T/outside" "$STUB_PROMPT" || fail "the symbolic link is not listed with its target"
grep -q 'OUTSIDE-SECRET' "$STUB_PROMPT" && fail "the link's target content reached the prompt"
git rm -q out.link
STUB_VERDICT=APPROVE git commit -q -m 'Unlink.' >/dev/null 2>&1 || fail "commit removing the symlink refused"
pass "a symbolic link is left out of the snapshot and listed with its target"

# A scan for links that fails refuses the commit: the reviewer must not
# start on a snapshot that may still hold one.
mkdir -p "$T/nofind"
printf '#!/bin/sh\nexit 1\n' > "$T/nofind/find"
chmod +x "$T/nofind/find"
printf 'nofind\n' > a.txt
git add a.txt
rm -f "$STUB_PROMPT"
if out="$(PATH="$T/nofind:$PATH" STUB_VERDICT=APPROVE git commit -q -m 'Nofind.' 2>&1)"; then
    fail "commit went through although the scan for links failed"
fi
echo "$out" | grep -q 'symbolic links could not be removed' || fail "refused for another reason: $out"
[ ! -e "$STUB_PROMPT" ] || fail "the reviewer ran although the scan for links failed"
STUB_VERDICT=APPROVE git commit -q -m 'Nofind.' >/dev/null 2>&1 || fail "commit refused once the scan works"
pass "a failed scan for symbolic links refuses the commit"

# A staged path that spells a grep option is matched as a name, so the
# files after it are still diffed.
printf 'DASH\000BIN\000\n' > ./-n
printf 'after-dash\n' > a.txt
git add -- ./-n a.txt
STUB_VERDICT=APPROVE git commit -q -m 'Dash.' >/dev/null 2>&1 || fail "commit with a path named -n refused"
grep -q '^-n (binary)$' "$STUB_PROMPT" || fail "the path named -n is not listed as binary"
grep -q '^+after-dash$' "$STUB_PROMPT" || fail "a path named -n dropped the diffs after it"
git rm -q -- ./-n
STUB_VERDICT=APPROVE git commit -q -m 'Undash.' >/dev/null 2>&1 || fail "commit removing the path named -n refused"
grep -q '^-n (deleted, binary; pre-image under before/)$' "$STUB_PROMPT" || fail "deletion of the path named -n not listed"
pass "a path that spells a grep option hides no later diff"

# Two verdict lines refuse the commit, so does a verdict that only starts
# with APPROVE; a timeout refuses it and is recorded.
printf 'two\n' > a.txt
git add a.txt
if STUB_VERDICT=TWO git commit -q -m 'Two.' >/dev/null 2>&1; then
    fail "two verdict lines were accepted"
fi
if STUB_VERDICT=APPROVED git commit -q -m 'Approved.' >/dev/null 2>&1; then
    fail "VERDICT: APPROVED was accepted"
fi
if out="$(COMMIT_REVIEW_TIMEOUT_SECS=1 STUB_SLEEP=3 git commit -q -m 'Slow.' 2>&1)"; then
    fail "timed-out review was accepted"
fi
echo "$out" | grep -q 'timed out' || fail "timeout not reported: $out"
grep -l '^TIMEOUT after 1 s' "$R/.git/$NAME-reviews"/*.md >/dev/null || fail "timeout not recorded in a report"
pass "two verdict lines and a timeout both refuse the commit"

# A zero timeout, however spelled, does not disable the alarm: the hook
# reports the timeout it armed, and it must be the default.
printf 'zero\n' > a.txt
git add a.txt
out="$(COMMIT_REVIEW_TIMEOUT_SECS=000 STUB_VERDICT=APPROVE git commit -q -m 'Zerotimeout.' 2>&1)" || fail "zero timeout refused a quick review: $out"
echo "$out" | grep -q 'timeout 900 s' || fail "a zero timeout did not fall back to the default: $out"
pass "a zero timeout falls back to the default"

# A budget that is not a number falls back to the default the same way.
printf 'budgetdefault\n' > a.txt
git add a.txt
out="$(COMMIT_REVIEW_MAX_DIFF_BYTES=lots STUB_VERDICT=APPROVE git commit -q -m 'Budgetdefault.' 2>&1)" || fail "bad budget refused a review: $out"
echo "$out" | grep -q 'budget 250000 bytes' || fail "a bad budget did not fall back to the default: $out"
pass "a budget that is not a number falls back to the default"

# A path with a newline cannot be diffed one file at a time; the commit is
# refused rather than reviewed without that change.
nl_name="$(printf 'new\nline.txt')"
printf 'nl\n' > "$nl_name"
git add -- "$nl_name"
if out="$(STUB_VERDICT=APPROVE git commit -q -m 'Newline.' 2>&1)"; then
    fail "a path with a newline was reviewed without its diff"
fi
echo "$out" | grep -q 'contains a newline' || fail "refused for another reason: $out"
git rm -q --cached -- "$nl_name" && rm -f "$nl_name"
pass "a staged path with a newline refuses the commit"

# The snapshot holds the committed bytes, not what a checkout would write:
# an eol attribute staged in the same commit does not turn LF into CRLF.
printf 'a.txt text eol=crlf\n' > .gitattributes
printf 'raw\n' > a.txt
git add .gitattributes a.txt 2>/dev/null
STUB_VERDICT=APPROVE git commit -q -m 'Attributes.' >/dev/null 2>&1 || fail "commit with an eol attribute refused"
if git --attr-source="$(git hash-object -t tree /dev/null)" rev-parse --git-dir >/dev/null 2>&1; then
    [ "$(wc -c < "$STUB_PROMPT.a.txt" | tr -d ' ')" = 4 ] || fail "the snapshot was converted as a checkout would be"
    pass "the snapshot holds the committed bytes, whatever the attributes say"
else
    pass "this git has no --attr-source; the raw snapshot is not checked"
fi
git rm -q --cached .gitattributes && rm -f .gitattributes

# A prompt that cannot be written in full refuses the commit.  Here the first
# write of the prompt fails: a cat that cannot read the skill text.
mkdir -p "$T/nocat"
real_cat="$(command -v cat)"
printf '#!/bin/sh\ncase "$1" in */SKILL.md) exit 1 ;; esac\nexec "%s" "$@"\n' "$real_cat" > "$T/nocat/cat"
chmod +x "$T/nocat/cat"
printf 'nocat\n' > a.txt
git add a.txt
if out="$(PATH="$T/nocat:$PATH" STUB_VERDICT=APPROVE git commit -q -m 'No cat.' 2>&1)"; then
    fail "a prompt without the skill text was sent to the reviewer"
fi
echo "$out" | grep -q 'could not be written' || fail "refused for another reason: $out"
pass "a prompt that could not be written in full refuses the commit"

# A submodule that moves is in the file list and the diff, also with
# diff.ignoreSubmodules set.
git init -q "$T/sub"
( cd "$T/sub" && printf 's1\n' > s.txt && git add s.txt \
  && git -c core.hooksPath=/dev/null commit -q -m 'Sub one.' )
git -c protocol.file.allow=always -c core.hooksPath=/dev/null submodule --quiet add "$T/sub" sub >/dev/null 2>&1 \
    || fail "test setup: could not add a submodule"
STUB_VERDICT=APPROVE git commit -q -m 'Submodule.' >/dev/null 2>&1 || fail "commit adding a submodule refused"
( cd sub && printf 's2\n' > s.txt && git add s.txt \
  && git -c core.hooksPath=/dev/null commit -q -m 'Sub two.' )
git config --global diff.ignoreSubmodules all
git add sub
: > "$STUB_PROMPT"
STUB_VERDICT=APPROVE git commit -q -m 'Move the submodule.' >/dev/null 2>&1 || fail "commit moving a submodule refused"
git config --global --unset diff.ignoreSubmodules
grep -q 'Subproject commit' "$STUB_PROMPT" || fail "a submodule that moved is missing from the prompt with diff.ignoreSubmodules set"
pass "a submodule that moves is reviewed, whatever diff.ignoreSubmodules says"

# Unsetting the global hooks path and reinstalling drops the stale record,
# and the link to a push-to-checkout hook of that directory with it.
printf '%s\n' "$T/gone" > "$HOME/.config/git/hooks/previous-hooks-path"
ln -sf "$T/gone/push-to-checkout" "$HOME/.config/git/hooks/push-to-checkout"
printf 'push-to-checkout\n' > "$HOME/.config/git/hooks/linked-hooks"
git config --global --unset core.hooksPath
sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null
[ ! -e "$HOME/.config/git/hooks/previous-hooks-path" ] || fail "stale previous-hooks-path kept after reinstall"
[ ! -e "$HOME/.config/git/hooks/local-hooks-off" ] || fail "local hooks stay off after the global hooks path was unset"
[ ! -L "$HOME/.config/git/hooks/push-to-checkout" ] || fail "the link to the old push-to-checkout outlived its directory's record"
pass "a stale previous hooks path is removed on reinstall"

printf 'skip\n' > a.txt
git add a.txt
SKIP_VAR="$(printf '%s' "$NAME" | LC_ALL=C tr 'a-z' 'A-Z' | LC_ALL=C tr -c 'A-Z0-9' '_')_REVIEW"
rm -f "$STUB_PROMPT"
env "$SKIP_VAR=skip" git commit -q -m 'Skip.' >/dev/null 2>&1 || fail "skip did not commit"
[ ! -e "$STUB_PROMPT" ] || fail "skip still ran the reviewer"
grep -l SKIPPED "$R/.git/$NAME-reviews"/*.md >/dev/null || fail "skip not recorded"
pass "$SKIP_VAR=skip bypasses and is recorded"

# A refusal and the skip that follows it within the same second each keep
# their own report.  The clock is fixed for the two attempts by a date stub,
# so the names differ only by what the hook adds to the timestamp.
real_date="$(command -v date)"
mkdir -p "$T/fixdate"
cat > "$T/fixdate/date" <<FIXDATE
#!/bin/sh
case "\${1:-}" in +%Y%m%d-%H%M%S) echo 20000101-000000 ;; *) exec "$real_date" "\$@" ;; esac
FIXDATE
chmod +x "$T/fixdate/date"
before="$(ls "$R/.git/$NAME-reviews"/*.md | wc -l | tr -d ' ')"
printf 'again\n' > a.txt
git add a.txt
if PATH="$T/fixdate:$PATH" STUB_VERDICT=REJECT git commit -q -m 'Again.' >/dev/null 2>&1; then
    fail "rejected commit went through"
fi
env PATH="$T/fixdate:$PATH" "$SKIP_VAR=skip" git commit -q -m 'Again.' >/dev/null 2>&1 || fail "skip after a refusal did not commit"
after="$(ls "$R/.git/$NAME-reviews"/*.md | wc -l | tr -d ' ')"
[ "$after" -eq $((before + 2)) ] || fail "a report was overwritten: $before before, $after after"
[ "$(ls "$R/.git/$NAME-reviews"/20000101-000000-*.md | wc -l | tr -d ' ')" -eq 2 ] || fail "the fixed clock was not used for both reports"
pass "two attempts in quick succession write separate reports"

# A repository with another name is not reviewed.
O="$T/other"
git init -q "$O"
cd "$O"
git remote add origin "https://github.invalid/someone/other.git"
rm -f "$STUB_PROMPT"
printf 'o\n' > o.txt
git add o.txt
git commit -q -m 'Other.' >/dev/null 2>&1 || fail "other repository commit refused"
[ ! -e "$STUB_PROMPT" ] || fail "other repository was reviewed"
pass "a repository with another name is not reviewed"

# Opt-in default: with the review turned off, even a REJECT verdict does not
# block the commit and the reviewer is not run.  A local setting of false
# overrides the global true the rest of the test enabled.
cd "$R"
git config "$NAME.commitReview" false
rm -f "$STUB_PROMPT"
printf 'off\n' > a.txt
git add a.txt
out="$(STUB_VERDICT=REJECT git commit -q -m 'Off.' 2>&1)" || fail "commit blocked while review is off: $out"
[ ! -e "$STUB_PROMPT" ] || fail "the reviewer ran while review is off"
echo "$out" | grep -q 'per-commit review is off by default' || fail "no opt-in-off note printed: $out"
# With it off, <NAME>_REVIEW=on and COMMIT_REVIEW=on each review one commit.
printf 'on\n' > a.txt
git add a.txt
if env "$SKIP_VAR=on" STUB_VERDICT=REJECT git commit -q -m 'On.' >/dev/null 2>&1; then
    fail "$SKIP_VAR=on did not run the review"
fi
if COMMIT_REVIEW=on STUB_VERDICT=REJECT git commit -q -m 'On.' >/dev/null 2>&1; then
    fail "COMMIT_REVIEW=on did not run the review"
fi
env "$SKIP_VAR=on" STUB_VERDICT=APPROVE git commit -q -m 'On.' >/dev/null 2>&1 || fail "$SKIP_VAR=on refused an approved commit"
git config --unset "$NAME.commitReview"
pass "per-commit review is off by default, and $SKIP_VAR=on or COMMIT_REVIEW=on turns it on for one commit"

# A first install over a global hooks directory that is the hooks directory
# itself, with the user's own hook in it: git did not run the repositories'
# own hooks there, and it must not start to.
H2="$T/home2"
mkdir -p "$H2/.config/git/hooks"
printf '#!/bin/sh\necho IN-PLACE-GLOBAL-PRE-COMMIT\n' > "$H2/.config/git/hooks/pre-commit"
chmod +x "$H2/.config/git/hooks/pre-commit"
(
    HOME="$H2" XDG_CONFIG_HOME="$H2/.config" CLAUDE_SKILLS_DIR="$H2/.claude/skills"
    export HOME XDG_CONFIG_HOME CLAUDE_SKILLS_DIR
    git config --global core.hooksPath "$H2/.config/git/hooks"
    sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null || exit 1
    [ -e "$H2/.config/git/hooks/local-hooks-off" ] || exit 2
    [ -x "$H2/.config/git/hooks/previous/pre-commit" ] || exit 3
    sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null || exit 4
    [ -e "$H2/.config/git/hooks/local-hooks-off" ] || exit 5
) || fail "first install over an in-place global hooks directory (step $?)"
pass "an in-place global hooks directory keeps the local hooks off, also after a reinstall"

# An install made before local-hooks-off existed, over another global hooks
# directory: a reinstall turns the local hooks off, as they were before the
# first install.
H3="$T/home3"
mkdir -p "$H3/oldglobal"
printf '#!/bin/sh\necho H3-GLOBAL-PRE-COMMIT\n' > "$H3/oldglobal/pre-commit"
chmod +x "$H3/oldglobal/pre-commit"
(
    HOME="$H3" XDG_CONFIG_HOME="$H3/.config" CLAUDE_SKILLS_DIR="$H3/.claude/skills"
    export HOME XDG_CONFIG_HOME CLAUDE_SKILLS_DIR
    git config --global core.hooksPath "$H3/oldglobal"
    sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null || exit 1
    # as the earlier revision left it
    rm -f "$H3/.config/git/hooks/local-hooks-off"
    sh "$SKILL_DIR/scripts/install-hook.sh" >/dev/null || exit 2
    [ -e "$H3/.config/git/hooks/local-hooks-off" ] || exit 3
    git init -q "$H3/repo" && cd "$H3/repo" || exit 4
    printf '#!/bin/sh\necho H3-LOCAL-PRE-COMMIT\n' > .git/hooks/pre-commit
    chmod +x .git/hooks/pre-commit
    printf 'x\n' > x.txt && git add x.txt
    out="$(git commit -q -m 'X.' 2>&1)" || exit 5
    echo "$out" | grep -q H3-GLOBAL-PRE-COMMIT || exit 6
    echo "$out" | grep -q H3-LOCAL-PRE-COMMIT && exit 7
    exit 0
) || fail "reinstall over an install without local-hooks-off (step $?)"
pass "a reinstall over an older install turns the local hooks off when a global directory was recorded"

echo "all passed"
