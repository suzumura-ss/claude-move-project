#!/usr/bin/env bash
#
# test.sh - Test suite for clamp
#
# Usage: ./test.sh [test_name]
#   Run all tests: ./test.sh
#   Run single test: ./test.sh test_basic_move
#

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Test directory setup
TEST_DIR=""
MOCK_CLAUDE_DIR=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAMP_BIN="$SCRIPT_DIR/clamp"

# Most tests build mock data with POSIX-form paths, but under Git Bash clamp
# auto-selects Windows encoding. Tests therefore call clamp through a wrapper
# that passes --encoding posix first (a later --encoding windows overrides it).
WRAPPER_DIR=$(mktemp -d)
trap 'rm -rf "$WRAPPER_DIR"' EXIT
SCRIPT="$WRAPPER_DIR/clamp"
printf '#!/usr/bin/env bash\nexec bash "%s" --encoding posix "$@"\n' "$CLAMP_BIN" > "$SCRIPT"
chmod +x "$SCRIPT"

# Real $HOME captured at script load (each test overrides HOME to its sandbox).
ORIGINAL_HOME="$HOME"

# Source clamp so tests can call its helpers; sourceability guard skips main().
source "$CLAMP_BIN"

# Test counters
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

log_test() {
    echo -e "${BLUE}[TEST]${NC} $1"
}

log_pass() {
    echo -e "${GREEN}[PASS]${NC} $1"
    ((TESTS_PASSED++)) || true  # ((0++)) returns 1 under set -e
}

log_fail() {
    echo -e "${RED}[FAIL]${NC} $1"
    ((TESTS_FAILED++)) || true  # ((0++)) returns 1 under set -e
}

log_skip() {
    echo -e "${YELLOW}[SKIP]${NC} $1"
    ((TESTS_SKIPPED++)) || true  # ((0++)) returns 1 under set -e
}

# Setup test environment
setup_test_env() {
    # Sandbox under $HOME, not /tmp.
    # (MSYS auto-aliases /tmp cd-paths to forward-slash format).
    TEST_DIR=$(TMPDIR="$ORIGINAL_HOME" mktemp -d -t clamp-test.XXXXXX)
    MOCK_CLAUDE_DIR="$TEST_DIR/.claude"
    mkdir -p "$MOCK_CLAUDE_DIR/projects"
    touch "$MOCK_CLAUDE_DIR/history.jsonl"

    # Export for the script to use
    export HOME="$TEST_DIR"

    # Never touch the real Claude Desktop records (e.g. %APPDATA% under Git Bash):
    # point clamp at a sandbox folder and pretend the app is not running
    export CLAMP_DESKTOP_SESSIONS_DIR="$TEST_DIR/desktop-sessions"
    export CLAMP_DESKTOP_RUNNING=0
}

# Cleanup test environment
cleanup_test_env() {
    # Return to original directory first (in case test changed cwd)
    cd "$SCRIPT_DIR" 2>/dev/null || true
    if [[ -n "$TEST_DIR" && -d "$TEST_DIR" ]]; then
        rm -rf "$TEST_DIR"
    fi
}

# Create a mock project with history
create_mock_project() {
    local project_path="$1"
    local project_name="${2:-test-project}"

    mkdir -p "$project_path"
    mkdir -p "$project_path/.claude"
    echo "# Test Project" > "$project_path/README.md"
    echo "test content" > "$project_path/.claude/settings.json"

    # Create encoded history folder
    local abs_path
    abs_path=$(cd "$project_path" && pwd)
    local encoded="$(encode_path "$abs_path")"

    mkdir -p "$MOCK_CLAUDE_DIR/projects/$encoded"
    echo '{"type":"session","data":"test"}' > "$MOCK_CLAUDE_DIR/projects/$encoded/session1.jsonl"

    # Add entry to history.jsonl
    echo "{\"project\":\"$abs_path\",\"session\":\"session1\"}" >> "$MOCK_CLAUDE_DIR/history.jsonl"
}

# create_mock_project, adjusted for Windows
# (embeds a path reference in session JSONL for rewrite testing)
create_mock_windows_project() {
    local project_path="$1"

    mkdir -p "$project_path"
    mkdir -p "$project_path/.claude"
    echo "# Test Project" > "$project_path/README.md"
    echo "test content" > "$project_path/.claude/settings.json"

    local saved_encoding="$PATH_ENCODING"
    PATH_ENCODING="windows"
    local win_abs win_encoded win_hist
    win_abs=$(get_absolute_path "$project_path")
    win_encoded=$(encode_path "$win_abs")
    win_hist=$(to_history_form "$win_abs")
    PATH_ENCODING="$saved_encoding"

    mkdir -p "$MOCK_CLAUDE_DIR/projects/$win_encoded"
    echo "{\"type\":\"session\",\"cwd\":\"$win_hist\",\"data\":\"test\"}" \
        > "$MOCK_CLAUDE_DIR/projects/$win_encoded/session1.jsonl"

    # Add entry to history.jsonl with Windows-form path
    echo "{\"project\":\"$win_hist\",\"session\":\"session1\"}" \
        >> "$MOCK_CLAUDE_DIR/history.jsonl"
}

# Create a project recorded only by the "cwd" of its session JSONL, with no
# history.jsonl entry (projects opened from the desktop app look like this).
create_session_only_project() {
    local project_path="$1"
    mkdir -p "$project_path"
    local abs_path
    abs_path=$(cd "$project_path" && pwd)
    local encoded
    encoded=$(encode_path "$abs_path")
    mkdir -p "$MOCK_CLAUDE_DIR/projects/$encoded"
    echo "{\"type\":\"user\",\"cwd\":\"$abs_path\",\"data\":\"test\"}" \
        > "$MOCK_CLAUDE_DIR/projects/$encoded/session1.jsonl"
}

# Create a desktop-app SSH session folder (ssh-<uuid>); its cwd is a remote path.
create_remote_session_folder() {
    local name="ssh-00c6079e-de60-4a46-bafa-0d912a9ec4ad"
    mkdir -p "$MOCK_CLAUDE_DIR/projects/$name"
    echo '{"type":"user","cwd":"/home/remote/app","data":"test"}' \
        > "$MOCK_CLAUDE_DIR/projects/$name/session1.jsonl"
    echo "$name"
}

# clamp reads answers from /dev/tty, so feed input through a pseudo-terminal
# (util-linux script). Returns 1 where that is unavailable (caller skips).
run_with_tty_input() {
    local input="$1"; shift
    script --version 2>/dev/null | grep -q util-linux || return 1
    local cmd
    printf -v cmd '%q ' "$@"
    printf '%s' "$input" | script -qec "$cmd" /dev/null 2>&1 || true
}

# Create a vanished project (old/proj) and two same-named candidates (a/proj, b/proj).
create_broken_project_with_two_matches() {
    create_mock_project "$TEST_DIR/old/proj"
    rm -rf "$TEST_DIR/old"
    mkdir -p "$TEST_DIR/a/proj" "$TEST_DIR/b/proj"
}

# Create a Claude Desktop session record (one-line JSON, like the app writes)
# whose path fields point at <cwd> (filesystem form). Prints the record path.
create_desktop_record() {
    local cwd="$1"
    local kind="${2:-local}"   # local | ssh | ssh-transcript-only
    local hist sep="/"
    hist=$(to_history_form "$cwd")
    [[ "$PATH_ENCODING" == "windows" ]] && sep='\\'   # JSON-escaped backslash
    local dir="$CLAMP_DESKTOP_SESSIONS_DIR/account-id/org-id"
    mkdir -p "$dir"
    local file="$dir/local_$(printf '%04d' $RANDOM)-$(date +%s%N).json"
    local ssh=""
    [[ "$kind" == "ssh" ]] && ssh=',"sshConfig":{"host":"example"},"sshRemoteTranscriptPath":"/home/remote/t.jsonl"'
    # Some SSH records written by the app have no sshConfig, only the remote transcript path
    [[ "$kind" == "ssh-transcript-only" ]] && ssh=',"sshRemoteTranscriptPath":"/home/remote/t.jsonl"'
    printf '{"sessionId":"local_x","cliSessionId":"session1","cwd":"%s","originCwd":"%s","gitAnchors":[{"gitRoot":"%s","commonDir":"%s"}],"folderPlace":{"cwd":"%s","realPath":"%s"},"writtenBranches":["%s\\u0000main"],"title":"t"%s}' \
        "$hist" "$hist" "$hist" "$hist${sep}.git" "$hist" "$hist" "$hist" "$ssh" > "$file"
    echo "$file"
}

# Write ~/.claude.json the way Claude Code does (JSON.stringify(..., null, 2),
# no trailing newline) with the given "projects" keys (history form, i.e.
# JSON-escaped). Each entry holds a trust flag and an allowed tool.
write_claude_json() {
    local out='{
  "numStartups": 3,
  "projects": {'
    local key first=true
    for key in "$@"; do
        $first || out="$out,"
        first=false
        out="$out
    \"$key\": {
      \"allowedTools\": [
        \"Bash(ls)\"
      ],
      \"hasTrustDialogAccepted\": true
    }"
    done
    out="$out
  },
  \"userID\": \"test\"
}"
    printf '%s' "$out" > "$HOME/.claude.json"
}

# Pre-create "<base>.<timestamp>" for the next few seconds, as if an earlier run
# in the same second had already made those backups. Prints the names.
plant_backups_for_next_seconds() {
    local base="$1" i name
    for i in 0 1 2 3 4 5; do
        name="$base.$(date -d "+$i seconds" +%Y%m%d-%H%M%S 2>/dev/null || date -v+${i}S +%Y%m%d-%H%M%S)"
        echo "earlier backup" > "$name"
        echo "$name"
    done
}

# Assert file exists
assert_exists() {
    local path="$1"
    local msg="${2:-File should exist: $path}"
    if [[ -e "$path" ]]; then
        return 0
    else
        echo "  Assertion failed: $msg"
        return 1
    fi
}

# Assert file does not exist
assert_not_exists() {
    local path="$1"
    local msg="${2:-File should not exist: $path}"
    if [[ ! -e "$path" ]]; then
        return 0
    else
        echo "  Assertion failed: $msg"
        return 1
    fi
}

# Assert directory exists
assert_dir_exists() {
    local path="$1"
    local msg="${2:-Directory should exist: $path}"
    if [[ -d "$path" ]]; then
        return 0
    else
        echo "  Assertion failed: $msg"
        return 1
    fi
}

# Assert file contains string
assert_contains() {
    local file="$1"
    local pattern="$2"
    local msg="${3:-File should contain: $pattern}"
    if grep -qF -- "$pattern" "$file" 2>/dev/null; then
        return 0
    else
        echo "  Assertion failed: $msg"
        return 1
    fi
}

# Assert file does not contain string
assert_not_contains() {
    local file="$1"
    local pattern="$2"
    local msg="${3:-File should not contain: $pattern}"
    if ! grep -qF -- "$pattern" "$file" 2>/dev/null; then
        return 0
    else
        echo "  Assertion failed: $msg"
        return 1
    fi
}

# Assert two strings are equal
assert_eq() {
    local actual="$1"
    local expected="$2"
    local msg="${3:-Expected [$expected] but got [$actual]}"
    if [[ "$actual" == "$expected" ]]; then
        return 0
    else
        echo "  Assertion failed: $msg"
        return 1
    fi
}

# Assert command fails
assert_fails() {
    local msg="$1"
    shift
    if ! "$@" >/dev/null 2>&1; then
        return 0
    else
        echo "  Assertion failed: $msg"
        return 1
    fi
}

# Run a single test with setup/teardown
run_test() {
    local test_name="$1"
    log_test "Running: $test_name"

    setup_test_env

    local result=0
    if $test_name; then
        log_pass "$test_name"
    else
        log_fail "$test_name"
        result=1
    fi

    cleanup_test_env
    return $result
}

# ============================================================================
# TEST CASES
# ============================================================================

test_basic_move() {
    # Create source project
    create_mock_project "$TEST_DIR/source-project"
    local source_abs="$TEST_DIR/source-project"
    local dest_abs="$TEST_DIR/dest-project"

    # Run migration
    "$SCRIPT" "$source_abs" "$dest_abs" -f

    # Verify project moved
    assert_not_exists "$source_abs" "Source should be gone" || return 1
    assert_dir_exists "$dest_abs" "Destination should exist" || return 1
    assert_exists "$dest_abs/README.md" "README should be moved" || return 1
    assert_exists "$dest_abs/.claude/settings.json" "Settings should be moved" || return 1

    # Verify history folder renamed
    local old_encoded="$(encode_path "$source_abs")"
    local new_encoded="$(encode_path "$dest_abs")"
    assert_not_exists "$MOCK_CLAUDE_DIR/projects/$old_encoded" "Old history folder should be gone" || return 1
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$new_encoded" "New history folder should exist" || return 1

    # Verify history.jsonl updated
    assert_not_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$source_abs" "Old path should not be in history" || return 1
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$dest_abs" "New path should be in history" || return 1
}

test_relative_source() {
    # Create source project
    mkdir -p "$TEST_DIR/workspace"
    create_mock_project "$TEST_DIR/workspace/my-app"

    # Run from workspace with relative source
    (
        cd "$TEST_DIR/workspace"
        "$SCRIPT" "./my-app" "$TEST_DIR/moved-app" -f
    )

    assert_not_exists "$TEST_DIR/workspace/my-app" "Source should be gone" || return 1
    assert_dir_exists "$TEST_DIR/moved-app" "Destination should exist" || return 1
}

test_relative_dest() {
    # Create source project
    mkdir -p "$TEST_DIR/workspace"
    create_mock_project "$TEST_DIR/workspace/project"
    mkdir -p "$TEST_DIR/workspace/subdir"

    # Run with relative destination
    (
        cd "$TEST_DIR/workspace"
        "$SCRIPT" "$TEST_DIR/workspace/project" "./subdir/renamed" -f
    )

    assert_not_exists "$TEST_DIR/workspace/project" "Source should be gone" || return 1
    assert_dir_exists "$TEST_DIR/workspace/subdir/renamed" "Destination should exist" || return 1
}

test_dest_is_directory() {
    # Create source project
    create_mock_project "$TEST_DIR/my-project"

    # Create destination directory (should move INTO it)
    mkdir -p "$TEST_DIR/target-dir"

    "$SCRIPT" "$TEST_DIR/my-project" "$TEST_DIR/target-dir" -f

    # Should be moved INTO target-dir, not replace it
    assert_not_exists "$TEST_DIR/my-project" "Source should be gone" || return 1
    assert_dir_exists "$TEST_DIR/target-dir/my-project" "Should be moved into target dir" || return 1
    assert_exists "$TEST_DIR/target-dir/my-project/README.md" "Files should be in new location" || return 1
}

test_special_chars_brackets() {
    # Create project with brackets in name
    create_mock_project "$TEST_DIR/project [test]"
    local source_abs="$TEST_DIR/project [test]"
    local dest_abs="$TEST_DIR/renamed [test]"

    "$SCRIPT" "$source_abs" "$dest_abs" -f

    assert_not_exists "$source_abs" "Source should be gone" || return 1
    assert_dir_exists "$dest_abs" "Destination should exist" || return 1

    # Verify history was updated correctly
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$dest_abs" "New path should be in history" || return 1
}

test_special_chars_spaces() {
    # Create project with spaces in name
    create_mock_project "$TEST_DIR/my project name"
    local source_abs="$TEST_DIR/my project name"
    local dest_abs="$TEST_DIR/new project name"

    "$SCRIPT" "$source_abs" "$dest_abs" -f

    assert_not_exists "$source_abs" "Source should be gone" || return 1
    assert_dir_exists "$dest_abs" "Destination should exist" || return 1
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$dest_abs" "New path should be in history" || return 1
}

test_special_chars_dots() {
    # Create project with dots in name
    create_mock_project "$TEST_DIR/my.project.v1.0"
    local source_abs="$TEST_DIR/my.project.v1.0"
    local dest_abs="$TEST_DIR/my.project.v2.0"

    "$SCRIPT" "$source_abs" "$dest_abs" -f

    assert_not_exists "$source_abs" "Source should be gone" || return 1
    assert_dir_exists "$dest_abs" "Destination should exist" || return 1
}

test_special_chars_underscore() {
    # Claude Code encodes "_" as "-" in the history folder name, so the folder
    # for /tmp/my_project is "-tmp-my-project". Moving must find and rename it.
    create_mock_project "$TEST_DIR/my_project"
    local source_abs="$TEST_DIR/my_project"
    local dest_abs="$TEST_DIR/renamed_project"

    "$SCRIPT" "$source_abs" "$dest_abs" -f

    assert_not_exists "$source_abs" "Source should be gone" || return 1
    assert_dir_exists "$dest_abs" "Destination should exist" || return 1

    local old_encoded new_encoded
    old_encoded=$(encode_path "$source_abs")
    new_encoded=$(encode_path "$dest_abs")
    assert_not_exists "$MOCK_CLAUDE_DIR/projects/$old_encoded" "Old history folder should be gone" || return 1
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$new_encoded" "New history folder should exist" || return 1
    assert_exists "$MOCK_CLAUDE_DIR/projects/$new_encoded/session1.jsonl" "Session should be migrated" || return 1
}

test_symlink_source() {
    # Create actual project
    create_mock_project "$TEST_DIR/real-project"

    # Create symlink to it
    ln -s "$TEST_DIR/real-project" "$TEST_DIR/link-project"

    # Skip if FS lacks real symlinks (MSYS without admin: `ln -s` makes a copy).
    if [[ ! -L "$TEST_DIR/link-project" ]]; then
        log_skip "Filesystem doesn't support symlinks (e.g. MSYS without admin), skipping"
        return 0
    fi

    # Move the symlink (should warn but proceed)
    local output
    output=$("$SCRIPT" "$TEST_DIR/link-project" "$TEST_DIR/moved-link" -f 2>&1)

    if ! echo "$output" | grep -q "symlink"; then
        echo "  Should warn about symlink"
        echo "  Output was: $output"
        return 1
    fi

    # The symlink should have been moved, not the target
    assert_not_exists "$TEST_DIR/link-project" "Symlink source should be gone" || return 1
    assert_dir_exists "$TEST_DIR/real-project" "Original project should still exist" || return 1
}

test_dry_run() {
    # Create source project
    create_mock_project "$TEST_DIR/dry-project"
    local source_abs="$TEST_DIR/dry-project"
    local dest_abs="$TEST_DIR/dry-dest"

    # Run with --dry-run
    "$SCRIPT" "$source_abs" "$dest_abs" --dry-run

    # Nothing should have changed
    assert_dir_exists "$source_abs" "Source should still exist" || return 1
    assert_not_exists "$dest_abs" "Destination should not exist" || return 1

    # History should be unchanged
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$source_abs" "History should still have old path" || return 1
}

test_nonexistent_source() {
    # Try to move nonexistent source
    assert_fails "Should fail with nonexistent source" \
        "$SCRIPT" "$TEST_DIR/does-not-exist" "$TEST_DIR/dest" -f
}

test_dest_exists() {
    # Create source and destination
    create_mock_project "$TEST_DIR/source"
    mkdir -p "$TEST_DIR/dest-exists"
    touch "$TEST_DIR/dest-exists/file.txt"

    # Try to move to existing destination (not a directory case - exact path exists)
    # First, move source into dest-exists (mv-like behavior)
    "$SCRIPT" "$TEST_DIR/source" "$TEST_DIR/dest-exists" -f

    # Should succeed by moving INTO the directory
    assert_dir_exists "$TEST_DIR/dest-exists/source" "Should move into existing dir" || return 1
}

test_dest_file_exists() {
    # Create source
    create_mock_project "$TEST_DIR/source"

    # Create a file (not directory) at destination path
    touch "$TEST_DIR/dest-file"

    # Should fail - destination exists but is a file
    # Note: This might need to be handled differently depending on implementation
    assert_fails "Should fail when destination is a file" \
        "$SCRIPT" "$TEST_DIR/source" "$TEST_DIR/dest-file" -f
}

test_missing_parent() {
    # Create source project
    create_mock_project "$TEST_DIR/source"

    # Try to move to location where parent doesn't exist
    assert_fails "Should fail when parent doesn't exist" \
        "$SCRIPT" "$TEST_DIR/source" "$TEST_DIR/nonexistent/subdir/dest" -f
}

test_no_history() {
    # Create project without history
    mkdir -p "$TEST_DIR/no-history-project"
    echo "# Test" > "$TEST_DIR/no-history-project/README.md"

    # Should still move the project folder (with warning)
    local output
    output=$("$SCRIPT" "$TEST_DIR/no-history-project" "$TEST_DIR/moved-no-history" -f 2>&1)

    if ! echo "$output" | grep -q "No Claude history"; then
        echo "  Should warn about missing history"
        echo "  Output was: $output"
        return 1
    fi

    assert_not_exists "$TEST_DIR/no-history-project" "Source should be gone" || return 1
    assert_dir_exists "$TEST_DIR/moved-no-history" "Destination should exist" || return 1
}

test_verbose_output() {
    # Create source project
    create_mock_project "$TEST_DIR/verbose-test"

    # Run with verbose flag
    local output
    output=$("$SCRIPT" "$TEST_DIR/verbose-test" "$TEST_DIR/verbose-dest" -f -v 2>&1)

    # Check for verbose output
    if echo "$output" | grep -q "\[VERBOSE\]"; then
        return 0
    else
        echo "  Verbose output not found"
        return 1
    fi
}

test_backup_created() {
    # Create source project
    create_mock_project "$TEST_DIR/backup-test"

    # Run migration
    "$SCRIPT" "$TEST_DIR/backup-test" "$TEST_DIR/backup-dest" -f

    # Check backup was created
    local backup_count
    backup_count=$(ls "$MOCK_CLAUDE_DIR"/history.jsonl.backup.* 2>/dev/null | wc -l | tr -d ' ')
    if [[ "$backup_count" -ge 1 ]]; then
        return 0
    else
        echo "  Backup file not found"
        return 1
    fi
}

test_no_backup_flag() {
    # Create source project
    create_mock_project "$TEST_DIR/no-backup-test"

    # Run migration with --no-backup
    "$SCRIPT" "$TEST_DIR/no-backup-test" "$TEST_DIR/no-backup-dest" -f --no-backup

    # Check no backup was created
    local backup_count
    backup_count=$(ls "$MOCK_CLAUDE_DIR"/history.jsonl.backup.* 2>/dev/null | wc -l | tr -d ' ')
    if [[ "$backup_count" -eq 0 ]]; then
        return 0
    else
        echo "  Backup file should not exist"
        return 1
    fi
}

test_same_source_dest() {
    # Create source project
    create_mock_project "$TEST_DIR/same-project"

    # Try to move to same location
    assert_fails "Should fail when source and dest are same" \
        "$SCRIPT" "$TEST_DIR/same-project" "$TEST_DIR/same-project" -f
}

# ============================================================================
# NEW FEATURE TESTS (v1.2.0)
# ============================================================================

test_list_basic() {
    # Create two projects
    create_mock_project "$TEST_DIR/project-a"
    create_mock_project "$TEST_DIR/project-b"

    # Run --list
    local output
    output=$("$SCRIPT" --list 2>&1)

    # Should show both projects
    if echo "$output" | grep -q "project-a" && echo "$output" | grep -q "project-b"; then
        return 0
    else
        echo "  Expected both projects in output"
        echo "  Output: $output"
        return 1
    fi
}

test_list_json() {
    # Create a project
    create_mock_project "$TEST_DIR/json-project"

    # Run --list --json
    local output
    output=$("$SCRIPT" --list --json 2>&1)

    # Should be valid JSON-ish (starts with [)
    if echo "$output" | grep -q '^\['; then
        return 0
    else
        echo "  Expected JSON output starting with ["
        echo "  Output: $output"
        return 1
    fi
}

test_list_session_only_project() {
    # A project known only from session cwd records is listed by its path
    create_session_only_project "$TEST_DIR/desktop-project"
    local abs
    abs=$(cd "$TEST_DIR/desktop-project" && pwd)

    local output
    output=$("$SCRIPT" --list 2>&1) || true

    if ! echo "$output" | grep -qF -- "$abs"; then
        echo "  Expected the project path in output"
        echo "  Output: $output"
        return 1
    fi
    if echo "$output" | grep -qF -- "orphaned session"; then
        echo "  Should not report it as an orphaned session"
        echo "  Output: $output"
        return 1
    fi
}

test_list_ignores_remote_session() {
    # SSH session folders are not listed as orphans
    create_mock_project "$TEST_DIR/real-project"
    local name
    name=$(create_remote_session_folder)

    local output
    output=$("$SCRIPT" --list 2>&1) || true

    if echo "$output" | grep -qF -- "$name"; then
        echo "  Remote session folder should not be listed"
        echo "  Output: $output"
        return 1
    fi
}

test_list_empty() {
    # No projects created — empty env
    local output
    output=$("$SCRIPT" --list 2>&1)

    if echo "$output" | grep -q "No Claude projects found"; then
        return 0
    else
        echo "  Expected 'No Claude projects found' message"
        echo "  Output: $output"
        return 1
    fi
}

test_list_broken_project() {
    # Create project then delete the folder (simulate manual rm)
    create_mock_project "$TEST_DIR/broken-project"
    local abs_path
    abs_path=$(cd "$TEST_DIR/broken-project" && pwd)
    rm -rf "$TEST_DIR/broken-project"

    local output
    output=$("$SCRIPT" --list 2>&1)

    # Should show as broken/missing
    if echo "$output" | grep -q "missing"; then
        return 0
    else
        echo "  Expected 'missing' marker for broken project"
        echo "  Output: $output"
        return 1
    fi
}

test_remove_missing_project_deletes_claude_data() {
    # The project folder is already gone: --remove deletes only the session
    # folder and history.jsonl entries, and leaves other projects alone
    create_mock_project "$TEST_DIR/gone-project"
    create_mock_project "$TEST_DIR/kept-project"
    local gone_abs kept_abs
    gone_abs=$(cd "$TEST_DIR/gone-project" && pwd)
    kept_abs=$(cd "$TEST_DIR/kept-project" && pwd)
    rm -rf "$TEST_DIR/gone-project"

    "$SCRIPT" --remove "$gone_abs" -f >/dev/null 2>&1 </dev/null || true

    assert_not_exists "$MOCK_CLAUDE_DIR/projects/$(encode_path "$gone_abs")" "Session folder should be deleted" || return 1
    assert_not_contains "$MOCK_CLAUDE_DIR/history.jsonl" "\"project\":\"$gone_abs\"" "History entries should be removed" || return 1
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$(encode_path "$kept_abs")" "Other project's sessions must remain" || return 1
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "\"project\":\"$kept_abs\"" "Other project's history must remain"
}

test_remove_missing_project_preview() {
    # The preview says the project folder is already gone, instead of offering to delete it
    create_mock_project "$TEST_DIR/gone-project"
    local gone_abs
    gone_abs=$(cd "$TEST_DIR/gone-project" && pwd)
    rm -rf "$TEST_DIR/gone-project"

    local output
    output=$("$SCRIPT" --remove "$gone_abs" --dry-run 2>&1 </dev/null) || true

    if ! echo "$output" | grep -qF -- "already deleted" || echo "$output" | grep -qF -- "Project to DELETE"; then
        echo "  Expected the preview to say the project folder is already deleted"
        echo "  Output: $output"
        return 1
    fi
}

test_remove_missing_project_summary() {
    # After removal, the summary does not claim the (already gone) project folder was deleted
    create_mock_project "$TEST_DIR/gone-project"
    local gone_abs
    gone_abs=$(cd "$TEST_DIR/gone-project" && pwd)
    rm -rf "$TEST_DIR/gone-project"

    local output
    output=$("$SCRIPT" --remove "$gone_abs" -f 2>&1 </dev/null) || true

    if echo "$output" | grep -qF -- "Deleted project folder" \
        || echo "$output" | grep -qF -- "Project and all session data"; then
        echo "  Summary should not mention deleting the project folder"
        echo "  Output: $output"
        return 1
    fi
}

test_remove_unknown_missing_path_fails() {
    # A path with no folder and no Claude Code data (e.g. a typo) is an error
    create_mock_project "$TEST_DIR/real-project"

    local output status=0
    output=$("$SCRIPT" --remove "$TEST_DIR/no-such-project" -f 2>&1 </dev/null) || status=$?

    if [[ $status -eq 0 ]] || ! echo "$output" | grep -qF -- "No Claude Code data found"; then
        echo "  Expected an error for an unknown path (status: $status)"
        echo "  Output: $output"
        return 1
    fi
}

test_desktop_move_rewrites_record() {
    # Moving a project rewrites every path field of its Claude Desktop session record
    create_mock_project "$TEST_DIR/src-proj"
    local src dest record
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    dest="$TEST_DIR/dest-proj"
    record=$(create_desktop_record "$src")

    "$SCRIPT" "$src" "$dest" -f >/dev/null 2>&1 </dev/null || true

    local expected
    expected=$(PATH_ENCODING=posix create_desktop_record "$dest")
    if ! diff <(cat "$record") <(cat "$expected") >/dev/null; then
        echo "  Record should be rewritten to the new path"
        echo "  Actual:   $(cat "$record")"
        echo "  Expected: $(cat "$expected")"
        return 1
    fi
}

test_desktop_move_leaves_other_records() {
    # A sibling with the same prefix (src-proj-v2) and SSH session records are not rewritten
    create_mock_project "$TEST_DIR/src-proj"
    local src sibling_record ssh_record sibling_before ssh_before
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    sibling_record=$(create_desktop_record "$src-v2")
    ssh_record=$(create_desktop_record "$src" ssh)
    sibling_before=$(cat "$sibling_record")
    ssh_before=$(cat "$ssh_record")

    "$SCRIPT" "$src" "$TEST_DIR/dest-proj" -f >/dev/null 2>&1 </dev/null || true

    assert_eq "$(cat "$sibling_record")" "$sibling_before" "Sibling project's record must not change" || return 1
    assert_eq "$(cat "$ssh_record")" "$ssh_before" "SSH session record must not change"
}

test_desktop_move_backs_up_record() {
    # The original record is copied to ~/.claude/desktop-sessions.backup.<timestamp>/ before rewriting
    create_mock_project "$TEST_DIR/src-proj"
    local src record original
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    record=$(create_desktop_record "$src")
    original=$(cat "$record")

    "$SCRIPT" "$src" "$TEST_DIR/dest-proj" -f >/dev/null 2>&1 </dev/null || true

    local backup
    backup=$(find "$MOCK_CLAUDE_DIR" -path '*desktop-sessions.backup.*' -name "$(basename "$record")" -type f | head -1)
    if [[ -z "$backup" ]]; then
        echo "  Expected a backup of the record under $MOCK_CLAUDE_DIR/desktop-sessions.backup.*"
        return 1
    fi
    assert_eq "$(cat "$backup")" "$original" "Backup should hold the original record"
}

test_desktop_move_while_running() {
    # While Claude Desktop runs, its records are left alone with a hint to run --fix later;
    # the CLI-side move still happens
    create_mock_project "$TEST_DIR/src-proj"
    local src dest record before
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    dest="$TEST_DIR/dest-proj"
    record=$(create_desktop_record "$src")
    before=$(cat "$record")

    local output
    output=$(CLAMP_DESKTOP_RUNNING=1 "$SCRIPT" "$src" "$dest" -f 2>&1 </dev/null) || true

    assert_dir_exists "$dest" "Project should still be moved" || return 1
    assert_eq "$(cat "$record")" "$before" "Record must not change while the app runs" || return 1
    if ! echo "$output" | grep -qF -- "Claude Desktop is running" \
        || ! echo "$output" | grep -qF -- "clamp --fix --from \"$src\" --to \"$dest\""; then
        echo "  Expected a warning with the --fix command to run later"
        echo "  Output: $output"
        return 1
    fi
}

test_desktop_remove_deletes_records() {
    # --remove deletes the project's desktop records (after backing them up) and keeps others
    create_mock_project "$TEST_DIR/gone-project"
    local gone record other
    gone=$(cd "$TEST_DIR/gone-project" && pwd)
    record=$(create_desktop_record "$gone")
    other=$(create_desktop_record "$gone-v2")

    "$SCRIPT" --remove "$gone" -f >/dev/null 2>&1 </dev/null || true

    assert_not_exists "$record" "Desktop record should be deleted" || return 1
    assert_exists "$other" "Other project's record must remain" || return 1
    if [[ -z "$(find "$MOCK_CLAUDE_DIR" -path '*desktop-sessions.backup.*' -name "$(basename "$record")")" ]]; then
        echo "  Expected a backup of the deleted record"
        return 1
    fi
}

test_desktop_remove_missing_project_with_only_records() {
    # A deleted folder that left only desktop records can still be cleaned up with --remove
    local gone="$TEST_DIR/gone-project" record
    record=$(create_desktop_record "$gone")

    local output status=0
    output=$("$SCRIPT" --remove "$gone" -f 2>&1 </dev/null) || status=$?

    if [[ $status -ne 0 ]]; then
        echo "  --remove should accept a path that has desktop records (status: $status)"
        echo "  Output: $output"
        return 1
    fi
    assert_not_exists "$record" "Desktop record should be deleted"
}

test_desktop_remove_while_running() {
    # While Claude Desktop runs, --remove keeps its records and says how to finish later
    create_mock_project "$TEST_DIR/gone-project"
    local gone record
    gone=$(cd "$TEST_DIR/gone-project" && pwd)
    record=$(create_desktop_record "$gone")

    local output
    output=$(CLAMP_DESKTOP_RUNNING=1 "$SCRIPT" --remove "$gone" -f 2>&1 </dev/null) || true

    assert_exists "$record" "Record must remain while the app runs" || return 1
    if ! echo "$output" | grep -qF -- "Claude Desktop is running" \
        || ! echo "$output" | grep -qF -- "clamp --remove \"$gone\""; then
        echo "  Expected a warning with the --remove command to run later"
        echo "  Output: $output"
        return 1
    fi
}

test_desktop_move_preview_shows_count() {
    # The move preview (--dry-run) lists how many desktop records will be updated
    create_mock_project "$TEST_DIR/src-proj"
    local src
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    create_desktop_record "$src" >/dev/null

    local output
    output=$("$SCRIPT" "$src" "$TEST_DIR/dest-proj" --dry-run 2>&1 </dev/null) || true

    if ! echo "$output" | grep -qF -- "Claude Desktop session records to update: 1"; then
        echo "  Expected the desktop record count in the preview"
        echo "  Output: $output"
        return 1
    fi
}

test_desktop_remove_preview_shows_count() {
    # The remove preview lists how many desktop records will be deleted
    create_mock_project "$TEST_DIR/gone-project"
    local gone
    gone=$(cd "$TEST_DIR/gone-project" && pwd)
    create_desktop_record "$gone" >/dev/null

    local output
    output=$("$SCRIPT" --remove "$gone" --dry-run 2>&1 </dev/null) || true

    if ! echo "$output" | grep -qF -- "Claude Desktop session records to DELETE: 1"; then
        echo "  Expected the desktop record count in the preview"
        echo "  Output: $output"
        return 1
    fi
}

test_remove_missing_path_under_root_is_resolved_cleanly() {
    # A missing path right under the filesystem root resolves without a doubled slash
    local missing="/clamp-no-such-$RANDOM-$$/project"

    local output
    output=$("$SCRIPT" --remove "$missing" -f 2>&1 </dev/null) || true

    if ! echo "$output" | grep -qF -- "No Claude Code data found for: $missing" \
        || echo "$output" | grep -qF -- "//"; then
        echo "  Expected 'No Claude Code data found for: $missing'"
        echo "  Output: $output"
        return 1
    fi
}

test_claude_json_move_renames_project_key() {
    # Moving a project renames its ~/.claude.json "projects" entry (trust, allowed
    # tools, ...) to the new path; other entries and settings stay as they are
    create_mock_project "$TEST_DIR/src-proj"
    create_mock_project "$TEST_DIR/other-proj"
    local src dest other
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    other=$(cd "$TEST_DIR/other-proj" && pwd)
    dest="$TEST_DIR/dest-proj"
    write_claude_json "$other" "$src"

    "$SCRIPT" "$src" "$dest" -f >/dev/null 2>&1 </dev/null || true

    local actual
    actual=$(cat "$HOME/.claude.json")
    write_claude_json "$other" "$dest"
    assert_eq "$actual" "$(cat "$HOME/.claude.json")" "The project key should be renamed in place"
}

test_claude_json_move_subfolders_only() {
    # Entries of folders below the project move along; a sibling with the same prefix
    # (src-proj-v2) and SSH session keys ("ssh:...") are left alone
    create_mock_project "$TEST_DIR/src-proj"
    local src dest
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    dest="$TEST_DIR/dest-proj"
    write_claude_json "$src" "$src/web" "$src-v2" "ssh:remote-host:$src"

    "$SCRIPT" "$src" "$dest" -f >/dev/null 2>&1 </dev/null || true

    local actual
    actual=$(cat "$HOME/.claude.json")
    write_claude_json "$dest" "$dest/web" "$src-v2" "ssh:remote-host:$src"
    assert_eq "$actual" "$(cat "$HOME/.claude.json")" "Only the project and its subfolders should be renamed"
}

test_claude_json_move_keeps_existing_target() {
    # If the new path already has an entry (e.g. re-trusted after a manual move),
    # it is not overwritten: the old entry stays and a warning is shown
    create_mock_project "$TEST_DIR/src-proj"
    local src dest
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    dest="$TEST_DIR/dest-proj"
    write_claude_json "$src" "$dest"
    local before
    before=$(cat "$HOME/.claude.json")

    local output
    output=$("$SCRIPT" "$src" "$dest" -f 2>&1 </dev/null) || true

    assert_eq "$(cat "$HOME/.claude.json")" "$before" "Existing entries must not change" || return 1
    if ! echo "$output" | grep -qF -- "already has settings in ~/.claude.json"; then
        echo "  Expected a warning about the existing entry"
        echo "  Output: $output"
        return 1
    fi
}

test_claude_json_move_backs_up_file() {
    # ~/.claude.json is copied to ~/.claude.json.backup.<timestamp> before it is changed
    create_mock_project "$TEST_DIR/src-proj"
    local src
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    write_claude_json "$src"
    local before
    before=$(cat "$HOME/.claude.json")

    "$SCRIPT" "$src" "$TEST_DIR/dest-proj" -f >/dev/null 2>&1 </dev/null || true

    local backup
    backup=$(ls "$HOME"/.claude.json.backup.* 2>/dev/null | head -1)
    if [[ -z "$backup" ]]; then
        echo "  Expected $HOME/.claude.json.backup.*"
        return 1
    fi
    assert_eq "$(cat "$backup")" "$before" "Backup should hold the original file"
}

test_claude_json_remove_deletes_entries() {
    # --remove deletes the project's entries (and its subfolders') wherever they are,
    # keeping the JSON valid (no dangling comma when the last entry goes)
    create_mock_project "$TEST_DIR/gone-proj"
    local gone
    gone=$(cd "$TEST_DIR/gone-proj" && pwd)
    write_claude_json "/keep/first" "$gone" "/keep/middle" "$gone/web"

    "$SCRIPT" --remove "$gone" -f >/dev/null 2>&1 </dev/null || true

    local actual
    actual=$(cat "$HOME/.claude.json")
    write_claude_json "/keep/first" "/keep/middle"
    assert_eq "$actual" "$(cat "$HOME/.claude.json")" "Only the project's entries should be removed"
}

test_claude_json_remove_last_remaining_entry() {
    # Removing the only entry leaves an empty "projects" object
    create_mock_project "$TEST_DIR/gone-proj"
    local gone
    gone=$(cd "$TEST_DIR/gone-proj" && pwd)
    write_claude_json "$gone"

    "$SCRIPT" --remove "$gone" -f >/dev/null 2>&1 </dev/null || true

    local actual
    actual=$(cat "$HOME/.claude.json")
    write_claude_json
    assert_eq "$actual" "$(cat "$HOME/.claude.json")" "projects should be left empty"
}

test_claude_json_remove_missing_project_with_only_settings() {
    # A deleted folder that left only a ~/.claude.json entry can be cleaned up with --remove
    local gone="$TEST_DIR/gone-proj"
    write_claude_json "/keep/first" "$gone"

    local output status=0
    output=$("$SCRIPT" --remove "$gone" -f 2>&1 </dev/null) || status=$?

    if [[ $status -ne 0 ]]; then
        echo "  --remove should accept a path that has ~/.claude.json settings (status: $status)"
        echo "  Output: $output"
        return 1
    fi
    local actual
    actual=$(cat "$HOME/.claude.json")
    write_claude_json "/keep/first"
    assert_eq "$actual" "$(cat "$HOME/.claude.json")" "The entry should be removed"
}

test_claude_json_previews_show_count() {
    # The move and remove previews show how many ~/.claude.json entries will change
    create_mock_project "$TEST_DIR/src-proj"
    local src
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    write_claude_json "$src" "$src/web"

    local move_out remove_out
    move_out=$("$SCRIPT" "$src" "$TEST_DIR/dest-proj" --dry-run 2>&1 </dev/null) || true
    remove_out=$("$SCRIPT" --remove "$src" --dry-run 2>&1 </dev/null) || true

    if ! echo "$move_out" | grep -qF -- "Claude Code project settings (~/.claude.json) to update: 2" \
        || ! echo "$remove_out" | grep -qF -- "Claude Code project settings (~/.claude.json) to DELETE: 2"; then
        echo "  Expected the ~/.claude.json entry count in both previews"
        echo "  Move:   $move_out"
        echo "  Remove: $remove_out"
        return 1
    fi
}

test_backups_do_not_overwrite_same_second() {
    # A backup made in the same second as an earlier one gets its own name instead of
    # overwriting it (history.jsonl and ~/.claude.json)
    create_mock_project "$TEST_DIR/src-proj"
    local src planted
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    write_claude_json "$src"
    planted=$( { plant_backups_for_next_seconds "$MOCK_CLAUDE_DIR/history.jsonl.backup"
                 plant_backups_for_next_seconds "$HOME/.claude.json.backup"; } )

    "$SCRIPT" "$src" "$TEST_DIR/dest-proj" -f >/dev/null 2>&1 </dev/null || true

    local f
    while IFS= read -r f; do
        if [[ "$(cat "$f")" != "earlier backup" ]]; then
            echo "  Earlier backup was overwritten: $f"
            return 1
        fi
    done <<< "$planted"
    local history_backups claude_json_backups
    history_backups=$(ls "$MOCK_CLAUDE_DIR"/history.jsonl.backup.* | wc -l | tr -d ' ')
    claude_json_backups=$(ls "$HOME"/.claude.json.backup.* | wc -l | tr -d ' ')
    assert_eq "$history_backups" "7" "A new history.jsonl backup should be added" || return 1
    assert_eq "$claude_json_backups" "7" "A new ~/.claude.json backup should be added"
}

test_desktop_backup_does_not_mix_into_earlier_backup() {
    # The desktop-record backup folder of an earlier run in the same second is not reused
    create_mock_project "$TEST_DIR/src-proj"
    local src record planted
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    record=$(create_desktop_record "$src")
    planted=$(plant_backups_for_next_seconds "$MOCK_CLAUDE_DIR/desktop-sessions.backup")
    local f
    while IFS= read -r f; do rm -f "$f"; mkdir -p "$f"; done <<< "$planted"

    "$SCRIPT" "$src" "$TEST_DIR/dest-proj" -f >/dev/null 2>&1 </dev/null || true

    while IFS= read -r f; do
        if [[ -n "$(ls -A "$f")" ]]; then
            echo "  Records were copied into an earlier backup: $f"
            return 1
        fi
    done <<< "$planted"
    if [[ -z "$(find "$MOCK_CLAUDE_DIR" -path '*desktop-sessions.backup.*' -name "$(basename "$record")")" ]]; then
        echo "  Expected the record in a new backup folder"
        return 1
    fi
}

test_here_mode() {
    # Create source project
    create_mock_project "$TEST_DIR/source-for-here"
    local source_abs="$TEST_DIR/source-for-here"

    # Create target dir and run --here from it
    mkdir -p "$TEST_DIR/target-dir"
    (
        cd "$TEST_DIR/target-dir"
        "$SCRIPT" --here "$source_abs" -f
    )

    assert_not_exists "$source_abs" "Source should be gone" || return 1
    assert_dir_exists "$TEST_DIR/target-dir/source-for-here" "Project should be in target dir" || return 1
    assert_exists "$TEST_DIR/target-dir/source-for-here/README.md" "Files should be moved" || return 1
}

test_parents_flag() {
    # Create source project
    create_mock_project "$TEST_DIR/parents-source"
    local source_abs="$TEST_DIR/parents-source"

    # Move to deeply nested non-existent path with -p
    "$SCRIPT" "$source_abs" "$TEST_DIR/deep/nested/new/location" -f -p

    assert_not_exists "$source_abs" "Source should be gone" || return 1
    assert_dir_exists "$TEST_DIR/deep/nested/new/location" "Nested destination should exist" || return 1
    assert_exists "$TEST_DIR/deep/nested/new/location/README.md" "Files should be moved" || return 1
}

test_parents_flag_not_set() {
    # Create source project
    create_mock_project "$TEST_DIR/no-parents-source"

    # Move to non-existent nested path WITHOUT -p should fail
    assert_fails "Should fail without -p flag" \
        "$SCRIPT" "$TEST_DIR/no-parents-source" "$TEST_DIR/nonexistent/deep/path" -f
}

test_verify_healthy() {
    # Create a healthy project
    create_mock_project "$TEST_DIR/healthy-project"

    local output
    output=$("$SCRIPT" --verify 2>&1)

    if echo "$output" | grep -q "All checks passed"; then
        return 0
    else
        echo "  Expected all checks to pass"
        echo "  Output: $output"
        return 1
    fi
}

test_verify_session_only_project_healthy() {
    # A session whose cwd exists is not reported as orphaned, even without history
    create_mock_project "$TEST_DIR/real-project"
    create_session_only_project "$TEST_DIR/desktop-project"

    local output
    output=$("$SCRIPT" --verify 2>&1) || true

    if ! echo "$output" | grep -q "All checks passed"; then
        echo "  Expected all checks to pass"
        echo "  Output: $output"
        return 1
    fi
}

test_verify_ignores_remote_session() {
    # SSH session folders are not reported as orphans
    create_mock_project "$TEST_DIR/real-project"
    create_remote_session_folder >/dev/null

    local output
    output=$("$SCRIPT" --verify 2>&1) || true

    if ! echo "$output" | grep -q "All checks passed"; then
        echo "  Expected all checks to pass"
        echo "  Output: $output"
        return 1
    fi
}

test_verify_broken() {
    # Create project then delete it
    create_mock_project "$TEST_DIR/verify-broken"
    rm -rf "$TEST_DIR/verify-broken"

    local output
    output=$("$SCRIPT" --verify 2>&1)

    if echo "$output" | grep -q "broken project reference"; then
        return 0
    else
        echo "  Expected broken project reference"
        echo "  Output: $output"
        return 1
    fi
}

test_verify_broken_suggests_remove() {
    # For a project whose folder is gone, verify also points to --remove (not only --fix)
    create_mock_project "$TEST_DIR/verify-broken"
    rm -rf "$TEST_DIR/verify-broken"

    local output
    output=$("$SCRIPT" --verify 2>&1) || true

    if ! echo "$output" | grep -qF -- "clamp --fix" || ! echo "$output" | grep -qF -- "clamp --remove"; then
        echo "  Expected hints for both --fix and --remove"
        echo "  Output: $output"
        return 1
    fi
}

test_verify_healthy_no_remove_hint() {
    # A healthy setup shows no repair hints
    create_mock_project "$TEST_DIR/healthy-project"

    local output
    output=$("$SCRIPT" --verify 2>&1) || true

    if echo "$output" | grep -qF -- "clamp --remove"; then
        echo "  Healthy verify should not suggest --remove"
        echo "  Output: $output"
        return 1
    fi
}

test_verify_reports_missing_session_only_project() {
    # A deleted project known only from session cwd records is reported as broken,
    # with the --remove hint (it has no history.jsonl entry to flag it)
    create_session_only_project "$TEST_DIR/desktop-project"
    local abs
    abs=$(cd "$TEST_DIR/desktop-project" && pwd)
    rm -rf "$TEST_DIR/desktop-project"

    local output
    output=$("$SCRIPT" --verify 2>&1) || true

    if ! echo "$output" | grep -qF -- "$abs" || ! echo "$output" | grep -qF -- "clamp --remove"; then
        echo "  Expected the missing project and the --remove hint"
        echo "  Output: $output"
        return 1
    fi
}

test_desktop_verify_reports_missing_project() {
    # A deleted project known only from a desktop record is reported, with the --remove hint
    local gone="$TEST_DIR/gone-project"
    create_desktop_record "$gone" >/dev/null

    local output
    output=$("$SCRIPT" --verify 2>&1) || true

    if ! echo "$output" | grep -qF -- "$gone" || ! echo "$output" | grep -qF -- "clamp --remove"; then
        echo "  Expected the missing project and the --remove hint"
        echo "  Output: $output"
        return 1
    fi
}

test_desktop_list_shows_record_count() {
    # --list shows each project's desktop session count (a nested project's records
    # are not counted for its parent)
    create_mock_project "$TEST_DIR/parent"
    create_mock_project "$TEST_DIR/parent/child"
    local parent child
    parent=$(cd "$TEST_DIR/parent" && pwd)
    child=$(cd "$TEST_DIR/parent/child" && pwd)
    create_desktop_record "$parent" >/dev/null
    create_desktop_record "$child" >/dev/null
    create_desktop_record "$child" >/dev/null

    local output
    output=$("$SCRIPT" --list 2>&1) || true

    local plain parent_line child_line
    plain=$(echo "$output" | sed $'s/\x1b\\[[0-9;]*m//g')
    parent_line=$(echo "$plain" | grep -A1 -xF -- "  ● $parent" | tail -1)
    child_line=$(echo "$plain" | grep -A1 -xF -- "  ● $child" | tail -1)
    if ! echo "$parent_line" | grep -qF -- "desktop: 1" || ! echo "$child_line" | grep -qF -- "desktop: 2"; then
        echo "  Expected 'desktop: 1' for the parent and 'desktop: 2' for the child"
        echo "  Output: $output"
        return 1
    fi
}

test_desktop_info_shows_record_count() {
    # --info shows the project's desktop session count
    create_mock_project "$TEST_DIR/info-project"
    local abs
    abs=$(cd "$TEST_DIR/info-project" && pwd)
    create_desktop_record "$abs" >/dev/null

    local output
    output=$("$SCRIPT" --info "$abs" 2>&1) || true

    if ! echo "$output" | grep -qF -- "Claude Desktop sessions: 1"; then
        echo "  Expected 'Claude Desktop sessions: 1'"
        echo "  Output: $output"
        return 1
    fi
}

test_desktop_verify_ignores_ssh_record_without_sshconfig() {
    # An SSH record that has only sshRemoteTranscriptPath (no sshConfig) is still an SSH
    # session: its remote cwd is not reported as a broken local project
    create_mock_project "$TEST_DIR/real-project"
    create_desktop_record "/home/remote/app" ssh-transcript-only >/dev/null

    local output
    output=$("$SCRIPT" --verify 2>&1) || true

    if echo "$output" | grep -qF -- "/home/remote/app"; then
        echo "  SSH record's remote cwd must not be reported"
        echo "  Output: $output"
        return 1
    fi
}

test_claude_json_info_shows_count() {
    # --info shows how many ~/.claude.json entries the project has
    create_mock_project "$TEST_DIR/info-project"
    local abs
    abs=$(cd "$TEST_DIR/info-project" && pwd)
    write_claude_json "$abs" "$abs/web"

    local output
    output=$("$SCRIPT" --info "$abs" 2>&1) || true

    if ! echo "$output" | grep -qF -- "Claude Code project settings (~/.claude.json): 2"; then
        echo "  Expected the ~/.claude.json entry count"
        echo "  Output: $output"
        return 1
    fi
}

test_info_basic() {
    # Create a project
    create_mock_project "$TEST_DIR/info-project"

    local output
    output=$("$SCRIPT" --info "$TEST_DIR/info-project" 2>&1)

    # Should show path and session info
    if echo "$output" | grep -q "info-project" && echo "$output" | grep -q "Sessions:"; then
        return 0
    else
        echo "  Expected project info with sessions"
        echo "  Output: $output"
        return 1
    fi
}

test_info_shows_session_dates() {
    # Newest/oldest session dates are shown (not "unknown")
    create_mock_project "$TEST_DIR/info-project"
    local encoded
    encoded=$(encode_path "$(cd "$TEST_DIR/info-project" && pwd)")
    echo '{"type":"session"}' > "$MOCK_CLAUDE_DIR/projects/$encoded/session2.jsonl"
    touch -d "2024-01-02 03:04" "$MOCK_CLAUDE_DIR/projects/$encoded/session1.jsonl"
    touch -d "2025-05-06 07:08" "$MOCK_CLAUDE_DIR/projects/$encoded/session2.jsonl"

    local output
    output=$("$SCRIPT" --info "$TEST_DIR/info-project" 2>&1) || true

    if ! echo "$output" | grep -qF -- "Newest session: 2025-05-06 07:08" \
        || ! echo "$output" | grep -qF -- "Oldest session: 2024-01-02 03:04"; then
        echo "  Expected newest/oldest session dates"
        echo "  Output: $output"
        return 1
    fi
}

test_fix_explicit() {
    # Create project, simulate manual mv
    create_mock_project "$TEST_DIR/fix-before"
    local old_abs
    old_abs=$(cd "$TEST_DIR/fix-before" && pwd)

    # Manual mv (breaking history)
    mv "$TEST_DIR/fix-before" "$TEST_DIR/fix-after"

    # Run fix with --from/--to
    "$SCRIPT" --fix --from "$old_abs" --to "$TEST_DIR/fix-after" -f

    # Verify history.jsonl was updated
    local new_abs
    new_abs=$(cd "$TEST_DIR/fix-after" && pwd)
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$new_abs" "History should point to new path" || return 1
    assert_not_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$old_abs" "History should not contain old path" || return 1

    # Verify session folder was renamed
    local old_encoded="$(encode_path "$old_abs")"
    local new_encoded="$(encode_path "$new_abs")"
    assert_not_exists "$MOCK_CLAUDE_DIR/projects/$old_encoded" "Old session folder should be gone" || return 1
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$new_encoded" "New session folder should exist" || return 1
}

test_fix_to_session_only_project() {
    # --fix --to finds the old path of a manually moved project that has no history entry
    create_session_only_project "$TEST_DIR/old/desktop-project"
    local old_abs
    old_abs=$(cd "$TEST_DIR/old/desktop-project" && pwd)
    mkdir -p "$TEST_DIR/new"
    mv "$TEST_DIR/old/desktop-project" "$TEST_DIR/new/desktop-project"
    local new_abs
    new_abs=$(cd "$TEST_DIR/new/desktop-project" && pwd)

    "$SCRIPT" --fix --to "$TEST_DIR/new/desktop-project" -f >/dev/null 2>&1 </dev/null || true

    assert_not_exists "$MOCK_CLAUDE_DIR/projects/$(encode_path "$old_abs")" "Old session folder should be gone" || return 1
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$(encode_path "$new_abs")" "New session folder should exist"
}

test_fix_to_without_history_file() {
    # Without history.jsonl, --fix --to still finds the old path from cwd records
    create_session_only_project "$TEST_DIR/old/desktop-project"
    local old_abs
    old_abs=$(cd "$TEST_DIR/old/desktop-project" && pwd)
    rm -f "$MOCK_CLAUDE_DIR/history.jsonl"
    mkdir -p "$TEST_DIR/new"
    mv "$TEST_DIR/old/desktop-project" "$TEST_DIR/new/desktop-project"
    local new_abs
    new_abs=$(cd "$TEST_DIR/new/desktop-project" && pwd)

    "$SCRIPT" --fix --to "$TEST_DIR/new/desktop-project" -f >/dev/null 2>&1 </dev/null || true

    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$(encode_path "$new_abs")" "New session folder should exist"
}

test_desktop_fix_updates_records_left_behind() {
    # After a move done while the app was running, only the desktop record has the old
    # path; --fix --from/--to still updates it
    create_mock_project "$TEST_DIR/src-proj"
    local src dest record
    src=$(cd "$TEST_DIR/src-proj" && pwd)
    dest="$TEST_DIR/dest-proj"
    record=$(create_desktop_record "$src")
    CLAMP_DESKTOP_RUNNING=1 "$SCRIPT" "$src" "$dest" -f >/dev/null 2>&1 </dev/null || true

    "$SCRIPT" --fix --from "$src" --to "$dest" -f >/dev/null 2>&1 </dev/null || true

    local expected
    expected=$(create_desktop_record "$dest")
    assert_eq "$(cat "$record")" "$(cat "$expected")" "Desktop record should point to the new path"
}

test_claude_json_fix_renames_entry_left_behind() {
    # When only the ~/.claude.json entry still has the old path (e.g. the folder was
    # moved by an older clamp), --fix --from/--to renames it
    create_mock_project "$TEST_DIR/new-proj"
    local new old="$TEST_DIR/old-proj"
    new=$(cd "$TEST_DIR/new-proj" && pwd)
    write_claude_json "$old"

    "$SCRIPT" --fix --from "$old" --to "$new" -f >/dev/null 2>&1 </dev/null || true

    local actual
    actual=$(cat "$HOME/.claude.json")
    write_claude_json "$new"
    assert_eq "$actual" "$(cat "$HOME/.claude.json")" "The entry should be renamed to the new path"
}

test_fix_auto_detect() {
    # Create project with a known name, simulate manual mv
    create_mock_project "$TEST_DIR/auto-project"
    local old_abs
    old_abs=$(cd "$TEST_DIR/auto-project" && pwd)

    # Manual mv to a different location
    mkdir -p "$TEST_DIR/new-home"
    mv "$TEST_DIR/auto-project" "$TEST_DIR/new-home/auto-project"

    local new_abs
    new_abs=$(cd "$TEST_DIR/new-home/auto-project" && pwd)

    # Run fix with just the new path — should auto-detect old
    "$SCRIPT" --fix "$new_abs" -f

    # Verify history was updated
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$new_abs" "History should point to new path" || return 1
    assert_not_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$old_abs" "History should not contain old path" || return 1
}

test_fix_auto_names_session_only_project() {
    # A vanished project with no history entry is reported by its original path
    # from cwd records, not as "(orphaned session: ...)"
    create_session_only_project "$TEST_DIR/desktop-project"
    local abs
    abs=$(cd "$TEST_DIR/desktop-project" && pwd)
    rm -rf "$TEST_DIR/desktop-project"

    local output
    output=$("$SCRIPT" --fix --dry-run 2>&1 </dev/null) || true

    if ! echo "$output" | grep -qF -- "$abs"; then
        echo "  Expected the original path in output"
        echo "  Output: $output"
        return 1
    fi
    if echo "$output" | grep -qF -- "orphaned session"; then
        echo "  Should not report it as an orphaned session"
        echo "  Output: $output"
        return 1
    fi
}

test_fix_auto_ignores_remote_session() {
    # SSH session folders are not treated as broken references
    create_mock_project "$TEST_DIR/real-project"
    local name
    name=$(create_remote_session_folder)

    local output
    output=$("$SCRIPT" --fix --dry-run 2>&1 </dev/null) || true

    if echo "$output" | grep -qF -- "$name"; then
        echo "  Remote session folder should not be reported"
        echo "  Output: $output"
        return 1
    fi
}

test_fix_auto_rejects_non_numeric_selection() {
    # A non-numeric selection fixes nothing (it must never reach sed as a command)
    create_broken_project_with_two_matches

    local output
    if ! output=$(run_with_tty_input $'abc\ny' "$SCRIPT" --fix); then
        log_skip "util-linux script is not available"
        return 0
    fi

    if echo "$output" | grep -qF -- "Fixing:"; then
        echo "  Non-numeric selection must not start a fix"
        echo "  Output: $output"
        return 1
    fi
}

test_fix_auto_accepts_numeric_selection() {
    # A valid selection fixes to the chosen candidate
    create_broken_project_with_two_matches
    local new_abs
    new_abs=$(cd "$TEST_DIR/b/proj" && pwd)

    if ! run_with_tty_input $'2\ny' "$SCRIPT" --fix >/dev/null; then
        log_skip "util-linux script is not available"
        return 0
    fi

    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "\"project\":\"$new_abs\"" "History should point to the selected match"
}

test_fix_to_rejects_non_numeric_selection() {
    # With several old-path candidates for --fix --to, a non-numeric answer fixes nothing
    create_mock_project "$TEST_DIR/x/proj"
    create_mock_project "$TEST_DIR/y/proj"
    rm -rf "$TEST_DIR/x" "$TEST_DIR/y"
    mkdir -p "$TEST_DIR/new/proj"

    local output
    if ! output=$(run_with_tty_input $'abc\ny' "$SCRIPT" --fix --to "$TEST_DIR/new/proj"); then
        log_skip "util-linux script is not available"
        return 0
    fi

    if echo "$output" | grep -qF -- "Fixing:" || ! echo "$output" | grep -qF -- "Invalid selection"; then
        echo "  Non-numeric selection must be reported as invalid, without starting a fix"
        echo "  Output: $output"
        return 1
    fi
}

test_fix_auto_cancelled_not_counted() {
    # A fix cancelled by answering n is not counted as fixed
    create_broken_project_with_two_matches

    local output
    if ! output=$(run_with_tty_input $'1\nn' "$SCRIPT" --fix); then
        log_skip "util-linux script is not available"
        return 0
    fi

    if ! echo "$output" | grep -qF -- "Fixed 0 of 1"; then
        echo "  Expected 'Fixed 0 of 1' after cancelling"
        echo "  Output: $output"
        return 1
    fi
}

test_fix_auto_without_history_file() {
    # --fix does not crash without history.jsonl (#10); projects come from cwd records
    create_session_only_project "$TEST_DIR/desktop-project"
    rm -f "$MOCK_CLAUDE_DIR/history.jsonl"

    local output status=0
    output=$("$SCRIPT" --fix --dry-run 2>&1 </dev/null) || status=$?

    if [[ $status -ne 0 ]] || echo "$output" | grep -qF -- "unbound variable"; then
        echo "  --fix should succeed without history.jsonl (status: $status)"
        echo "  Output: $output"
        return 1
    fi
}

test_fix_nothing_broken() {
    # Create healthy project
    create_mock_project "$TEST_DIR/all-good"

    local output
    output=$("$SCRIPT" --fix -f 2>&1)

    if echo "$output" | grep -q "No broken references found"; then
        return 0
    else
        echo "  Expected 'No broken references found'"
        echo "  Output: $output"
        return 1
    fi
}

# ============================================================================
# PRUNE TESTS
# ============================================================================

test_prune_orphaned() {
    # Create a real project (so history has entries)
    create_mock_project "$TEST_DIR/real-project"

    # Create an orphaned session folder (not referenced in history.jsonl)
    mkdir -p "$MOCK_CLAUDE_DIR/projects/-orphaned-session-folder"
    echo '{"type":"session","data":"orphaned"}' > "$MOCK_CLAUDE_DIR/projects/-orphaned-session-folder/session1.jsonl"

    # Run prune
    local output
    output=$("$SCRIPT" --prune -f 2>&1)

    # Orphaned folder should be removed
    assert_not_exists "$MOCK_CLAUDE_DIR/projects/-orphaned-session-folder" "Orphaned session should be removed" || return 1

    # Real project session folder should still exist
    local real_abs
    real_abs=$(cd "$TEST_DIR/real-project" && pwd)
    local real_encoded="$(encode_path "$real_abs")"
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$real_encoded" "Real project session should remain" || return 1

    # Output should mention pruning
    if echo "$output" | grep -q "Pruned"; then
        return 0
    else
        echo "  Expected 'Pruned' in output"
        echo "  Output: $output"
        return 1
    fi
}

test_prune_keeps_session_only_project() {
    # A session whose cwd exists is not an orphan, even without a history entry
    create_mock_project "$TEST_DIR/real-project"
    create_session_only_project "$TEST_DIR/desktop-project"
    local encoded
    encoded=$(encode_path "$(cd "$TEST_DIR/desktop-project" && pwd)")

    "$SCRIPT" --prune -f >/dev/null 2>&1 || true

    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$encoded" "Session of an existing project must not be pruned"
}

test_prune_keeps_remote_session() {
    # SSH session folders belong to a remote machine, so prune leaves them alone
    create_mock_project "$TEST_DIR/real-project"
    local name
    name=$(create_remote_session_folder)

    "$SCRIPT" --prune -f >/dev/null 2>&1 || true

    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$name" "Remote (SSH) session folder must not be pruned"
}

test_prune_nothing() {
    # Create a healthy project (no orphans)
    create_mock_project "$TEST_DIR/healthy-project"

    local output
    output=$("$SCRIPT" --prune 2>&1)

    if echo "$output" | grep -q "No orphaned session folders found"; then
        return 0
    else
        echo "  Expected 'No orphaned session folders found'"
        echo "  Output: $output"
        return 1
    fi
}

test_prune_dry_run() {
    # Create a real project
    create_mock_project "$TEST_DIR/real-project"

    # Create an orphaned session folder
    mkdir -p "$MOCK_CLAUDE_DIR/projects/-orphaned-dry-run"
    echo '{"type":"session"}' > "$MOCK_CLAUDE_DIR/projects/-orphaned-dry-run/session1.jsonl"

    # Run prune with --dry-run
    local output
    output=$("$SCRIPT" --prune --dry-run 2>&1)

    # Orphaned folder should still exist
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/-orphaned-dry-run" "Orphaned session should NOT be removed in dry-run" || return 1

    # Output should indicate dry-run
    if echo "$output" | grep -q "Would remove"; then
        return 0
    else
        echo "  Expected 'Would remove' in output"
        echo "  Output: $output"
        return 1
    fi
}

# ============================================================================
# CASE-SENSITIVITY TESTS
# ============================================================================

test_case_insensitive_path() {
    # Skip on case-sensitive filesystems
    local testdir="$TEST_DIR/CaSeTest"
    mkdir -p "$testdir"
    if ! ls "$TEST_DIR/casetest" &>/dev/null 2>&1; then
        log_skip "Filesystem is case-sensitive, skipping"
        return 0
    fi
    rm -rf "$testdir"

    # Create project with lowercase path
    mkdir -p "$TEST_DIR/projects/myapp"
    create_mock_project "$TEST_DIR/projects/myapp"
    local source_abs
    source_abs=$(cd "$TEST_DIR/projects/myapp" && pwd)

    # Overwrite history.jsonl with canonical (lowercase) path
    # (simulating what Claude Code stores)
    echo "{\"project\":\"$source_abs\",\"session\":\"s1\"}" > "$MOCK_CLAUDE_DIR/history.jsonl"

    # Run clamp using UPPERCASE path (simulating user's shell casing)
    # On case-insensitive FS, this resolves to the same directory
    local upper_source="$TEST_DIR/PROJECTS/myapp"

    "$SCRIPT" "$upper_source" "$TEST_DIR/newloc/myapp" -f -p

    # Verify history was updated (the critical assertion)
    assert_not_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$source_abs" \
        "Old path should not be in history" || return 1
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$TEST_DIR/newloc/myapp" \
        "New path should be in history" || return 1
}

# ============================================================================
# WINDOWS PATH HANDLING - HELPER TESTS
# ============================================================================

test_encode_path_posix_basic() {
    PATH_ENCODING="posix"
    assert_eq "$(encode_path /home/me/foo)" "-home-me-foo"
}

test_encode_path_windows_git_bash_form() {
    PATH_ENCODING="windows"
    assert_eq "$(encode_path /d/projects/foo)" "D--projects-foo"
}

test_encode_path_windows_forward_slash() {
    PATH_ENCODING="windows"
    assert_eq "$(encode_path D:/projects/foo)" "D--projects-foo"
}

test_encode_path_windows_backslash() {
    PATH_ENCODING="windows"
    assert_eq "$(encode_path 'D:\projects\foo')" "D--projects-foo"
}

test_encode_path_windows_lowercase_drive() {
    PATH_ENCODING="windows"
    assert_eq "$(encode_path /c/users/me)" "C--users-me"
}

test_encode_path_windows_deep_multi_segment() {
    PATH_ENCODING="windows"
    assert_eq "$(encode_path /d/dev/example/some-deep-project)" \
        "D--dev-example-some-deep-project"
}

test_encode_path_windows_non_alnum() {
    # Every non-alphanumeric character becomes "-", including "_" and "." in Windows paths
    PATH_ENCODING="windows"
    assert_eq "$(encode_path 'D:\projects\my_app.v2')" "D--projects-my-app-v2"
}

test_encode_path_hyphen_collision_documented() {
    # Lossy encoding: different paths can produce the same encoded form.
    PATH_ENCODING="windows"
    local a b
    a=$(encode_path 'D:/my-cool-project')
    b=$(encode_path 'D:/my/cool/project')
    assert_eq "$a" "$b" "Both paths should encode identically (documented collision)"
}

test_to_history_form_posix_identity() {
    PATH_ENCODING="posix"
    assert_eq "$(to_history_form /home/me/foo)" "/home/me/foo"
}

test_to_history_form_windows() {
    PATH_ENCODING="windows"
    assert_eq "$(to_history_form 'D:/projects/foo')" 'D:\\projects\\foo'
}

test_to_history_form_windows_byte_exact() {
    # Verify byte-for-byte that to_history_form produces 2 backslash bytes per separator.
    PATH_ENCODING="windows"
    local got_hex
    got_hex=$(printf '%s' "$(to_history_form 'D:/projects/foo')" | xxd -p)
    # Expected: D:\\projects\\foo as raw bytes — 5c5c per separator
    assert_eq "$got_hex" "443a5c5c70726f6a656374735c5c666f6f"
}

test_from_history_form_posix_identity() {
    PATH_ENCODING="posix"
    assert_eq "$(from_history_form /home/me/foo)" "/home/me/foo"
}

test_from_history_form_windows() {
    PATH_ENCODING="windows"
    assert_eq "$(from_history_form 'D:\\projects\\foo')" "D:/projects/foo"
}

test_from_history_form_windows_byte_exact() {
    PATH_ENCODING="windows"
    local got_hex
    got_hex=$(printf '%s' "$(from_history_form 'D:\\projects\\foo')" | xxd -p)
    # Expected: D:/projects/foo as raw bytes — 2f per separator
    assert_eq "$got_hex" "443a2f70726f6a656374732f666f6f"
}

test_to_from_roundtrip_basic() {
    PATH_ENCODING="windows"
    local sample="D:/projects/foo"
    assert_eq "$(from_history_form "$(to_history_form "$sample")")" "$sample"
}

test_to_from_roundtrip_non_ascii() {
    PATH_ENCODING="windows"
    local sample='D:/Документы/foo'
    assert_eq "$(from_history_form "$(to_history_form "$sample")")" "$sample"
}

test_to_from_roundtrip_with_spaces() {
    PATH_ENCODING="windows"
    local sample='D:/My Projects/cool app'
    assert_eq "$(from_history_form "$(to_history_form "$sample")")" "$sample"
}

test_to_from_roundtrip_with_parens() {
    PATH_ENCODING="windows"
    local sample='D:/foo (copy)/bar'
    assert_eq "$(from_history_form "$(to_history_form "$sample")")" "$sample"
}

test_is_absolute_path_posix_relative_rejected() {
    PATH_ENCODING="posix"
    if is_absolute_path "rel/path"; then
        echo "  rel/path should not be absolute"
        return 1
    fi
}

test_is_absolute_path_windows_forms_accepted() {
    PATH_ENCODING="windows"
    is_absolute_path "D:/foo"   || { echo "  D:/foo should be absolute"; return 1; }
    is_absolute_path 'D:\foo'   || { echo "  D:\\foo should be absolute"; return 1; }
    is_absolute_path "/d/foo"   || { echo "  /d/foo should be absolute"; return 1; }
}

test_encode_path_unc_documented() {
    # UNC handling is out of scope; encoded form indistinguishable.
    # Test pins this behavior as baseline for improvement.
    PATH_ENCODING="windows"
    local back fwd
    back=$(encode_path '\\server\share\foo')
    fwd=$(encode_path '//server/share/foo')
    assert_eq "$back" "--server-share-foo"
    assert_eq "$fwd"  "--server-share-foo"
}

# ============================================================================
# WINDOWS MODE - INTEGRATION TESTS
# ============================================================================

test_win_list_with_real_projects() {
    create_mock_windows_project "$TEST_DIR/proj-a"
    create_mock_windows_project "$TEST_DIR/proj-b"

    PATH_ENCODING="windows"
    local proj_a_win proj_b_win
    proj_a_win=$(get_absolute_path "$TEST_DIR/proj-a")
    proj_b_win=$(get_absolute_path "$TEST_DIR/proj-b")

    local output
    output=$("$SCRIPT" --encoding windows --list 2>&1)

    if ! echo "$output" | grep -qF -- "$proj_a_win"; then
        echo "  Expected proj-a in Windows form in output"
        echo "  Output: $output"
        return 1
    fi
    if ! echo "$output" | grep -qF -- "$proj_b_win"; then
        echo "  Expected proj-b in Windows form in output"
        echo "  Output: $output"
        return 1
    fi
    # User-facing output should be in filesystem form, not history form.
    if echo "$output" | grep -qE '\\\\'; then
        echo "  Output should not contain double-backslash JSON-escape form"
        echo "  Output: $output"
        return 1
    fi
}

test_win_list_normalizes_git_bash_cwd() {
    # A cwd recorded in Git Bash form (/d/projects/foo) is merged into D:/projects/foo
    local encoded="D--projects-foo"
    mkdir -p "$MOCK_CLAUDE_DIR/projects/$encoded"
    printf '%s\n' '{"type":"user","cwd":"/d/projects/foo"}' '{"type":"user","cwd":"D:\\projects\\foo"}' \
        > "$MOCK_CLAUDE_DIR/projects/$encoded/session1.jsonl"

    local output
    output=$("$SCRIPT" --encoding windows --list 2>&1) || true

    if ! echo "$output" | grep -qF -- "D:/projects/foo" || echo "$output" | grep -qF -- "/d/projects/foo"; then
        echo "  Expected only the native form D:/projects/foo"
        echo "  Output: $output"
        return 1
    fi
}

test_win_verify_broken() {
    create_mock_windows_project "$TEST_DIR/broken-proj"

    PATH_ENCODING="windows"
    local proj_win
    proj_win=$(get_absolute_path "$TEST_DIR/broken-proj")

    rm -rf "$TEST_DIR/broken-proj"

    local output
    output=$("$SCRIPT" --encoding windows --verify 2>&1)

    if ! echo "$output" | grep -qF -- "$proj_win"; then
        echo "  Expected broken path (Windows form) in verify output"
        echo "  Output: $output"
        return 1
    fi
    if echo "$output" | grep -qE '\\\\'; then
        echo "  Output should not contain double-backslash JSON-escape form"
        echo "  Output: $output"
        return 1
    fi
}

test_win_prune_keeps_session_only_project() {
    # A session recorded only by a Windows-form cwd ("D:\\projects\\foo") is kept if the project exists
    create_mock_windows_project "$TEST_DIR/desktop-project"
    : > "$MOCK_CLAUDE_DIR/history.jsonl"

    PATH_ENCODING="windows"
    local encoded
    encoded=$(encode_path "$(get_absolute_path "$TEST_DIR/desktop-project")")

    "$SCRIPT" --encoding windows --prune -f >/dev/null 2>&1 || true

    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$encoded" "Session of an existing project must not be pruned"
}

test_win_remove_missing_project() {
    # Windows-form history entries ("D:\\projects\\foo") of a deleted project are removed too
    create_mock_windows_project "$TEST_DIR/gone-project"
    PATH_ENCODING="windows"
    local gone_win
    gone_win=$(get_absolute_path "$TEST_DIR/gone-project")
    rm -rf "$TEST_DIR/gone-project"

    "$SCRIPT" --encoding windows --remove "$gone_win" -f >/dev/null 2>&1 </dev/null || true

    assert_not_exists "$MOCK_CLAUDE_DIR/projects/$(encode_path "$gone_win")" "Session folder should be deleted" || return 1
    assert_not_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$(to_history_form "$gone_win")" "History entries should be removed"
}

test_win_desktop_move_rewrites_record() {
    # Windows-form desktop records ("D:\\projects\\foo", "\\.git", "\u0000main") are rewritten on move
    create_mock_windows_project "$TEST_DIR/source-proj"
    PATH_ENCODING="windows"
    local source_win dest_win record expected
    source_win=$(get_absolute_path "$TEST_DIR/source-proj")
    dest_win=$(get_absolute_path "$TEST_DIR/dest-proj")
    record=$(create_desktop_record "$source_win")

    "$SCRIPT" --encoding windows "$source_win" "$dest_win" -f >/dev/null 2>&1 </dev/null || true

    expected=$(create_desktop_record "$dest_win")
    assert_eq "$(cat "$record")" "$(cat "$expected")" "Windows-form record should point to the new path"
}

test_win_remove_path_with_missing_drive_folder() {
    # A path whose parents are missing up to the drive (D:/no-such/x) must not hang:
    # resolving it used to recurse forever on "D:" under Git Bash
    if [[ ! "$(uname -s)" =~ ^(MINGW|MSYS) ]]; then
        log_skip "Drive-letter paths need Git Bash"
        return 0
    fi
    PATH_ENCODING="windows"
    local drive missing
    drive=$(get_absolute_path "$TEST_DIR" | cut -c1-2)          # e.g. C:
    missing="$drive/clamp-no-such-$RANDOM-$$/project"

    local output status=0
    # FUNCNEST turns runaway recursion into a quick error instead of a hang
    output=$(FUNCNEST=100 "$SCRIPT" --encoding windows --remove "$missing" -f 2>&1 </dev/null) || status=$?

    if ! echo "$output" | grep -qxF -- "$(echo -e "${RED}[ERROR]${NC}") No Claude Code data found for: $missing"; then
        echo "  Expected 'No Claude Code data found for: $missing' (status: $status)"
        echo "  Output: $output"
        return 1
    fi
}

test_win_claude_json_move_renames_both_key_forms() {
    # On Windows ~/.claude.json has keys as D:/foo and as D:\\foo; both are renamed,
    # each keeping its own form
    if [[ ! "$(uname -s)" =~ ^(MINGW|MSYS) ]]; then
        log_skip "Drive-letter paths need Git Bash"
        return 0
    fi
    create_mock_windows_project "$TEST_DIR/source-proj"
    PATH_ENCODING="windows"
    local src dest
    src=$(get_absolute_path "$TEST_DIR/source-proj")      # C:/Users/.../source-proj
    dest=$(get_absolute_path "$TEST_DIR/dest-proj")
    write_claude_json "$src" "$(to_history_form "$src")" "$src/web"

    "$SCRIPT" --encoding windows "$src" "$dest" -f >/dev/null 2>&1 </dev/null || true

    local actual
    actual=$(cat "$HOME/.claude.json")
    write_claude_json "$dest" "$(to_history_form "$dest")" "$dest/web"
    assert_eq "$actual" "$(cat "$HOME/.claude.json")" "Both key forms should be renamed"
}

test_win_move_basic() {
    create_mock_windows_project "$TEST_DIR/source-proj"

    PATH_ENCODING="windows"
    local source_win dest_win source_encoded dest_encoded
    source_win=$(get_absolute_path "$TEST_DIR/source-proj")
    dest_win=$(get_absolute_path "$TEST_DIR/dest-proj")
    source_encoded=$(encode_path "$source_win")
    dest_encoded=$(encode_path "$dest_win")

    "$SCRIPT" --encoding windows "$source_win" "$dest_win" -f

    assert_not_exists "$TEST_DIR/source-proj"           "Source folder should be gone" || return 1
    assert_dir_exists "$TEST_DIR/dest-proj"             "Destination folder should exist" || return 1
    assert_not_exists "$MOCK_CLAUDE_DIR/projects/$source_encoded" \
        "Old encoded session folder should be gone" || return 1
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$dest_encoded" \
        "New encoded session folder should exist" || return 1

    local source_hist dest_hist
    source_hist=$(to_history_form "$source_win")
    dest_hist=$(to_history_form "$dest_win")
    assert_not_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$source_hist" \
        "History should not contain old path" || return 1
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$dest_hist" \
        "History should contain new path" || return 1

    # Session JSONL's embedded path reference should be updated too.
    local jsonl="$MOCK_CLAUDE_DIR/projects/$dest_encoded/session1.jsonl"
    assert_contains "$jsonl" "$dest_hist" \
        "Session JSONL should contain new path" || return 1
    assert_not_contains "$jsonl" "$source_hist" \
        "Session JSONL should not contain old path" || return 1
}

test_win_move_rewrites_all_path_forms() {
    # Session JSONLs hold the same path in three forms:
    #   "D:\\projects\\foo" (JSON-escaped) / "D:/projects/foo" / "/d/projects/foo" (Git Bash)
    # After a move, all three are rewritten to the new path
    if [[ ! "$(uname -s)" =~ ^(MINGW|MSYS) ]]; then
        log_skip "Windows path forms need Git Bash (drive-letter paths)"
        return 0
    fi
    create_mock_windows_project "$TEST_DIR/source-proj"

    PATH_ENCODING="windows"
    local source_win dest_win
    source_win=$(get_absolute_path "$TEST_DIR/source-proj")   # C:/Users/.../source-proj
    dest_win=$(get_absolute_path "$TEST_DIR/dest-proj")
    local source_msys dest_msys
    source_msys=$(cygpath -u "$source_win")                    # /c/Users/.../source-proj
    dest_msys=$(cygpath -u "$dest_win")
    local jsonl_old="$MOCK_CLAUDE_DIR/projects/$(encode_path "$source_win")/session1.jsonl"
    echo "{\"type\":\"tool\",\"cmd\":\"cd $source_msys/src\",\"file\":\"$source_win/README.md\"}" >> "$jsonl_old"

    "$SCRIPT" --encoding windows "$source_win" "$dest_win" -f >/dev/null 2>&1

    local jsonl="$MOCK_CLAUDE_DIR/projects/$(encode_path "$dest_win")/session1.jsonl"
    assert_contains "$jsonl" "$(to_history_form "$dest_win")" "Backslash form should be rewritten" || return 1
    assert_contains "$jsonl" "$dest_win/README.md" "Forward-slash form should be rewritten" || return 1
    assert_contains "$jsonl" "$dest_msys/src" "Git Bash form should be rewritten" || return 1
    assert_not_contains "$jsonl" "$source_win" "Old forward-slash form should be gone" || return 1
    assert_not_contains "$jsonl" "$source_msys" "Old Git Bash form should be gone"
}

test_win_fix_explicit() {
    create_mock_windows_project "$TEST_DIR/old-loc"

    PATH_ENCODING="windows"
    local old_win
    old_win=$(get_absolute_path "$TEST_DIR/old-loc")

    # Move project outside of clamp (history.jsonl will reference missing path).
    mkdir -p "$TEST_DIR/new-loc"
    cp -R "$TEST_DIR/old-loc/." "$TEST_DIR/new-loc/"
    rm -rf "$TEST_DIR/old-loc"

    local new_win old_encoded new_encoded
    new_win=$(get_absolute_path "$TEST_DIR/new-loc")
    old_encoded=$(encode_path "$old_win")
    new_encoded=$(encode_path "$new_win")

    "$SCRIPT" --encoding windows --fix --from "$old_win" --to "$new_win" -f

    assert_not_exists "$MOCK_CLAUDE_DIR/projects/$old_encoded" || return 1
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$new_encoded" || return 1

    local new_hist old_hist
    new_hist=$(to_history_form "$new_win")
    old_hist=$(to_history_form "$old_win")
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$new_hist" || return 1
    assert_not_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$old_hist" || return 1

    local jsonl="$MOCK_CLAUDE_DIR/projects/$new_encoded/session1.jsonl"
    assert_contains "$jsonl" "$new_hist" \
        "Session JSONL should contain new path" || return 1
}

test_win_fix_auto_find_no_posix_leak() {
    create_mock_windows_project "$TEST_DIR/auto-proj"

    PATH_ENCODING="windows"
    local old_win
    old_win=$(get_absolute_path "$TEST_DIR/auto-proj")

    # Manual mv to a location find can discover (under $HOME = $TEST_DIR)
    mkdir -p "$TEST_DIR/new-home"
    mv "$TEST_DIR/auto-proj" "$TEST_DIR/new-home/auto-proj"

    local new_win
    new_win=$(get_absolute_path "$TEST_DIR/new-home/auto-proj")

    "$SCRIPT" --encoding windows --fix -f

    local new_hist
    new_hist=$(to_history_form "$new_win")
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$new_hist" \
        "History should contain new Windows-form path after auto-fix" || return 1

    # Regression check: no POSIX-mounted /c/... leak in history.jsonl.
    if grep -qE '"project":"/[a-z]/' "$MOCK_CLAUDE_DIR/history.jsonl"; then
        echo "  history.jsonl contains a POSIX-mounted-form path"
        echo "  Indicates cd && pwd POSIX-form leak regression"
        cat "$MOCK_CLAUDE_DIR/history.jsonl"
        return 1
    fi
}

test_win_move_with_spaces() {
    create_mock_windows_project "$TEST_DIR/my proj"

    PATH_ENCODING="windows"
    local source_win dest_win dest_encoded
    source_win=$(get_absolute_path "$TEST_DIR/my proj")
    dest_win=$(get_absolute_path "$TEST_DIR/new proj")
    dest_encoded=$(encode_path "$dest_win")

    "$SCRIPT" --encoding windows "$source_win" "$dest_win" -f

    assert_not_exists "$TEST_DIR/my proj"           "Source with space should be gone" || return 1
    assert_dir_exists "$TEST_DIR/new proj"          "Destination with space should exist" || return 1
    assert_dir_exists "$MOCK_CLAUDE_DIR/projects/$dest_encoded" \
        "New encoded session folder should exist" || return 1

    local dest_hist
    dest_hist=$(to_history_form "$dest_win")
    assert_contains "$MOCK_CLAUDE_DIR/history.jsonl" "$dest_hist" \
        "History should contain new Windows-form path (with spaces)" || return 1
}

test_win_encoding_auto_detected() {
    # Under Git Bash (MINGW/MSYS), Windows encoding is used without --encoding
    if [[ ! "$(uname -s)" =~ ^(MINGW|MSYS) ]]; then
        log_skip "Auto-detection only applies under Git Bash"
        return 0
    fi
    create_mock_windows_project "$TEST_DIR/proj-a"
    PATH_ENCODING="windows"
    local proj_a_win
    proj_a_win=$(get_absolute_path "$TEST_DIR/proj-a")

    local output
    output=$("$CLAMP_BIN" --list 2>&1) || true

    if ! echo "$output" | grep -qF -- "$proj_a_win" || echo "$output" | grep -qF -- "orphaned session"; then
        echo "  Expected proj-a in Windows form without --encoding"
        echo "  Output: $output"
        return 1
    fi
}

test_encoding_flag_validation() {
    if ! "$SCRIPT" --encoding posix --list > /dev/null 2>&1; then
        echo "  --encoding posix should be accepted"
        return 1
    fi
    if ! "$SCRIPT" --encoding windows --list > /dev/null 2>&1; then
        echo "  --encoding windows should be accepted"
        return 1
    fi
    assert_fails "Invalid --encoding value should be rejected" \
        "$SCRIPT" --encoding invalid --list || return 1
    assert_fails "--encoding with no argument should be rejected" \
        "$SCRIPT" --encoding || return 1
}

# ============================================================================
# MAIN
# ============================================================================

main() {
    echo ""
    echo "clamp Test Suite"
    echo "==============================="
    echo ""

    # Check script exists
    if [[ ! -x "$SCRIPT" ]]; then
        echo "Error: Script not found or not executable: $SCRIPT"
        exit 1
    fi

    # List of all tests
    local all_tests=(
        test_basic_move
        test_relative_source
        test_relative_dest
        test_dest_is_directory
        test_special_chars_brackets
        test_special_chars_spaces
        test_special_chars_dots
        test_special_chars_underscore
        test_symlink_source
        test_dry_run
        test_nonexistent_source
        test_dest_exists
        test_dest_file_exists
        test_missing_parent
        test_no_history
        test_verbose_output
        test_backup_created
        test_no_backup_flag
        test_same_source_dest
        # v1.2.0 tests
        test_list_basic
        test_list_json
        test_list_session_only_project
        test_list_ignores_remote_session
        test_list_empty
        test_list_broken_project
        test_remove_missing_project_deletes_claude_data
        test_remove_missing_project_preview
        test_remove_missing_project_summary
        test_remove_unknown_missing_path_fails
        test_desktop_move_rewrites_record
        test_desktop_move_leaves_other_records
        test_desktop_move_backs_up_record
        test_desktop_move_while_running
        test_desktop_remove_deletes_records
        test_desktop_remove_missing_project_with_only_records
        test_desktop_remove_while_running
        test_desktop_move_preview_shows_count
        test_desktop_remove_preview_shows_count
        test_remove_missing_path_under_root_is_resolved_cleanly
        test_claude_json_move_renames_project_key
        test_claude_json_move_subfolders_only
        test_claude_json_move_keeps_existing_target
        test_claude_json_move_backs_up_file
        test_claude_json_remove_deletes_entries
        test_claude_json_remove_last_remaining_entry
        test_claude_json_remove_missing_project_with_only_settings
        test_claude_json_previews_show_count
        test_backups_do_not_overwrite_same_second
        test_desktop_backup_does_not_mix_into_earlier_backup
        test_here_mode
        test_parents_flag
        test_parents_flag_not_set
        test_verify_healthy
        test_verify_session_only_project_healthy
        test_verify_ignores_remote_session
        test_verify_broken
        test_verify_broken_suggests_remove
        test_verify_healthy_no_remove_hint
        test_verify_reports_missing_session_only_project
        test_desktop_verify_reports_missing_project
        test_desktop_list_shows_record_count
        test_desktop_info_shows_record_count
        test_desktop_verify_ignores_ssh_record_without_sshconfig
        test_claude_json_info_shows_count
        test_info_basic
        test_info_shows_session_dates
        test_fix_explicit
        test_fix_to_session_only_project
        test_fix_to_without_history_file
        test_desktop_fix_updates_records_left_behind
        test_claude_json_fix_renames_entry_left_behind
        test_fix_auto_detect
        test_fix_auto_names_session_only_project
        test_fix_auto_ignores_remote_session
        test_fix_auto_rejects_non_numeric_selection
        test_fix_auto_accepts_numeric_selection
        test_fix_to_rejects_non_numeric_selection
        test_fix_auto_cancelled_not_counted
        test_fix_auto_without_history_file
        test_fix_nothing_broken
        # prune tests
        test_prune_orphaned
        test_prune_keeps_session_only_project
        test_prune_keeps_remote_session
        test_prune_nothing
        test_prune_dry_run
        # case-sensitivity tests
        test_case_insensitive_path
        # Windows path handling — helper tests
        test_encode_path_posix_basic
        test_encode_path_windows_git_bash_form
        test_encode_path_windows_forward_slash
        test_encode_path_windows_backslash
        test_encode_path_windows_lowercase_drive
        test_encode_path_windows_deep_multi_segment
        test_encode_path_windows_non_alnum
        test_encode_path_hyphen_collision_documented
        test_to_history_form_posix_identity
        test_to_history_form_windows
        test_to_history_form_windows_byte_exact
        test_from_history_form_posix_identity
        test_from_history_form_windows
        test_from_history_form_windows_byte_exact
        test_to_from_roundtrip_basic
        test_to_from_roundtrip_non_ascii
        test_to_from_roundtrip_with_spaces
        test_to_from_roundtrip_with_parens
        test_is_absolute_path_posix_relative_rejected
        test_is_absolute_path_windows_forms_accepted
        test_encode_path_unc_documented
        # Windows mode — integration tests
        test_win_list_with_real_projects
        test_win_list_normalizes_git_bash_cwd
        test_win_verify_broken
        test_win_prune_keeps_session_only_project
        test_win_remove_missing_project
        test_win_desktop_move_rewrites_record
        test_win_remove_path_with_missing_drive_folder
        test_win_claude_json_move_renames_both_key_forms
        test_win_move_basic
        test_win_move_rewrites_all_path_forms
        test_win_fix_explicit
        test_win_fix_auto_find_no_posix_leak
        test_win_move_with_spaces
        test_win_encoding_auto_detected
        test_encoding_flag_validation
    )

    # Run specific test or all tests
    if [[ $# -ge 1 ]]; then
        # Run specific test
        local test_name="$1"
        if declare -f "$test_name" > /dev/null; then
            run_test "$test_name" || true  # exit status comes from the summary below
        else
            echo "Error: Unknown test: $test_name"
            echo "Available tests:"
            for t in "${all_tests[@]}"; do
                echo "  $t"
            done
            exit 1
        fi
    else
        # Run all tests
        for test in "${all_tests[@]}"; do
            run_test "$test" || true
        done
    fi

    # Summary
    echo ""
    echo "==============================="
    echo "Results:"
    echo -e "  ${GREEN}Passed:${NC}  $TESTS_PASSED"
    echo -e "  ${RED}Failed:${NC}  $TESTS_FAILED"
    echo -e "  ${YELLOW}Skipped:${NC} $TESTS_SKIPPED"
    echo ""

    if [[ $TESTS_FAILED -gt 0 ]]; then
        exit 1
    fi
}

main "$@"
