# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

`clamp` (**CL**aude **A**I **M**ove **P**roject) is a bash utility that moves, fixes, lists, verifies, prunes, and manages Claude Code projects while preserving all session history and settings. It handles three interconnected data stores:

1. **Project folder** - The actual project directory with code and `.claude/` settings
2. **History folder** - `~/.claude/projects/[encoded-path]/` containing session JSONL files
3. **History index** - `~/.claude/history.jsonl` with project path references

The encoded path format replaces every non-alphanumeric character with `-`: `/path/to/my_dir.v2` becomes `-path-to-my-dir-v2`, and on Windows `D:\projects\foo` becomes `D--projects-foo`. Only `encode_path` in `clamp` may implement this rule (`test.sh` sources `clamp` and uses the same function).

Projects opened outside the CLI (e.g. the desktop app) have no `history.jsonl` entry. Their path is recovered from the `"cwd"` field of the session JSONLs: the cwd whose encoded form equals the session folder name (`_extract_session_projects`). Folders named `ssh-<uuid>` hold the desktop app's SSH sessions of a remote machine and are never treated as orphans.

## Testing

Run the test suite (works on Linux, macOS and Git Bash):
```bash
./test.sh                  # all tests
./test.sh test_basic_move  # one test
```

`test.sh` calls `clamp` through a wrapper that adds `--encoding posix`, so POSIX-form tests also pass under Git Bash; tests that pass `--encoding windows` afterwards override it. Tests that need drive-letter paths skip outside Git Bash, and tests that answer prompts use util-linux `script` (skipped where unavailable).

Test locally by running with `--dry-run` flag:
```bash
./clamp ./test-project ~/new-location --dry-run
```

## Key Implementation Details

- Uses `set -euo pipefail` for strict error handling
- Implements atomic rollback via EXIT trap if any step fails
- Handles macOS vs Linux `sed -i` differences
- Path resolution works for both existing and non-existing destination paths
- Must be compatible with bash 3.2 (macOS default) — no associative arrays
- Encoded path format is lossy (can't decode back) — use history.jsonl and session `cwd` records as the source of truth
- Path encoding mode: `posix` or `windows` (`--encoding`); detected from `uname` (MINGW/MSYS → `windows`) when not given. In `windows` mode, paths are handled in native form (`D:/foo`); `history.jsonl` stores them JSON-escaped (`D:\\foo`), and session JSONLs may also contain `D:/foo` and Git Bash form `/d/foo` — all three are rewritten on move/fix
- Prompts read from `/dev/tty` (`prompt_read`), so loops fed by here-strings don't swallow answers
- `_list_has` uses `grep -qFx --` (note `--` to handle values starting with `-`)

## Migration Sequence

The script performs operations in this order (critical for rollback):
1. Backup `history.jsonl`
2. Move project folder
3. Rename history folder in `~/.claude/projects/`
4. Update path references in `history.jsonl`

Rollback reverses these steps if any operation fails.
