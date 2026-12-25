#!/usr/bin/env bash
# =============================================================================
# ci-public-hygiene.sh - Shell syntax, ASCII/LF, and public-repo leak guard
#
# Checks:
#   1) `bash -n` on all tracked *.sh files.
#   2) Strict pure-ASCII + LF-only check on hardened/new scripts (plus any *.sh
#      changed relative to --diff-base when supplied).
#   3) Optional `shellcheck -S warning` on hardened/new scripts if installed.
#   4) Public-repo zero-business-leak guard using one-way SHA-256 digests (zero
#      downstream identifiers hardcoded in plaintext) plus optional env var
#      FORBIDDEN_TERMS_REGEX supplied by CI repository settings.
#
# Usage:
#   bash scripts/ci-public-hygiene.sh [--mode all|diff] [--diff-base REF]
# =============================================================================
set -euo pipefail

MODE="all"
DIFF_BASE=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode)
            [ "$#" -ge 2 ] || { echo "ERROR: --mode requires all|diff" >&2; exit 2; }
            MODE="$2"
            shift 2
            ;;
        --diff-base)
            [ "$#" -ge 2 ] || { echo "ERROR: --diff-base requires a git ref" >&2; exit 2; }
            DIFF_BASE="$2"
            shift 2
            ;;
        -h|--help)
            sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

case "$MODE" in
    all|diff) ;;
    *) echo "ERROR: --mode must be 'all' or 'diff'" >&2; exit 2 ;;
esac

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR"

PY_CMD="python3"
command -v python3 >/dev/null 2>&1 || PY_CMD="python"

# 1) bash -n on all tracked *.sh scripts
echo "[1/4] Checking bash -n on all tracked *.sh files..."
SH_COUNT=0
while IFS= read -r shfile; do
    [ -n "$shfile" ] || continue
    [ -f "$shfile" ] || continue
    bash -n "$shfile"
    SH_COUNT=$((SH_COUNT + 1))
done < <(git ls-files '*.sh')
echo "OK: bash -n passed on ${SH_COUNT} shell scripts."

# 2) Strict ASCII + LF check on v1.1.0 hardened/new scripts (+ newly added *.sh if diff-base set)
HARDENED_SCRIPTS=(
    "scripts/bao-bootstrap.sh"
    "scripts/bao-raft-backup.sh"
    "scripts/ci-public-hygiene.sh"
    "scripts/render-config.sh"
    "scripts/migrate.sh"
)
if [ -n "$DIFF_BASE" ]; then
    while IFS= read -r added_sh; do
        [ -n "$added_sh" ] || continue
        HARDENED_SCRIPTS+=("$added_sh")
    done < <(git diff --name-only --diff-filter=A "${DIFF_BASE}...HEAD" -- '*.sh' || true)
fi

echo "[2/4] Checking strict ASCII + LF on hardened/changed scripts..."
"$PY_CMD" - "${HARDENED_SCRIPTS[@]}" <<'PYEOF'
import os, sys

seen = set()
errors = []
for path in sys.argv[1:]:
    if path in seen or not os.path.isfile(path):
        continue
    seen.add(path)
    data = open(path, "rb").read()
    if b"\r\n" in data:
        errors.append(f"{path}: contains CRLF line endings")
    bad = [i for i, b in enumerate(data) if b > 127]
    if bad:
        errors.append(f"{path}: contains {len(bad)} non-ASCII byte(s) (first offset {bad[0]})")

if errors:
    for e in errors:
        print(f"ERROR: {e}", file=sys.stderr)
    sys.exit(1)
print(f"OK: ASCII + LF passed on {len(seen)} hardened/changed script(s).")
PYEOF

# 3) Optional shellcheck on hardened scripts
echo "[3/4] Running shellcheck (if installed)..."
if command -v shellcheck >/dev/null 2>&1; then
    sc_targets=()
    for p in "${HARDENED_SCRIPTS[@]}"; do
        [ -f "$p" ] && sc_targets+=("$p")
    done
    # Deduplicate
    mapfile -t sc_unique < <(printf '%s\n' "${sc_targets[@]}" | sort -u)
    shellcheck -S warning "${sc_unique[@]}"
    echo "OK: shellcheck passed on ${#sc_unique[@]} script(s)."
else
    echo "SKIP: shellcheck not installed in current environment."
fi

# 4) Public-repo forbidden-term guard (one-way SHA-256 digests; zero plaintext terms)
echo "[4/4] Running public-repo leak guard (mode=${MODE})..."
"$PY_CMD" - "$MODE" "$DIFF_BASE" <<'PYEOF'
import hashlib, os, re, subprocess, sys

mode, diff_base = sys.argv[1], sys.argv[2]

# One-way SHA-256 hex digests of lowercased disallowed downstream identifiers,
# business key names, bucket names, and external vendor/table names.
# No plaintext downstream identifiers are stored in this public repository.
BLOCKED_SHA256 = {
    "e2a85ecf43898c10acdbeea657c6595b9c656a9e285efd1d216b634b888de73f",
    "a84e6f012f847b12daec75e155529d2dd4ca5643c10f4e6e90101793a3f29166",
    "da2b914b493663d970536b4706429a5451d6de133f43b3a104895b121929ee53",
    "4a1c76c7fcb0fca816de9118e3053328981ef4b88fc3918f6d5f9468d2b601df",
    "2d41dcc7927b34b089a90f40c4fa6a5340604702bc8a89d62efaccf42bbdb22d",
    "ed07c1396aca98882d46e56ac72c694b5a8a5716e2c0dab336570072bade2ecf",
    "859f4ab1afcb6b06ab9bf9a17b671077c416fb18accc64957f1e4598a05025ad",
    "776a48c2337604249a80b1cd59d15f603ec6e6d333234728631f7b00aaf1928a",
    "082184e44c37feb87c7374be36aae974ec6126849b6dd351e2974811748dc552",
    "19e7cd7be5efe4a881f325dfcc61d7325a1065e18dd092b82c4cba25707caeba",
    "eee885899ffccfb2e8caf07c14122b83c278525f97b9f4c29bec422551c13a12",
    "ef8ef0d64526209adc4c885180dbe3f31e3744f045090244b96229a2eb44c814",
    "9f1fbb5cda6d66eff50d0256afb200c370a33616cfc31d70e8a27014e0c9b67a",
    "20b1255c13a3c38be24ad4964c8fddfc04f5ba08fc10c93a56453dc3c52465bc",
    "5b9477f2de7572694d42b363916e82971c8d2c66485da254a837cffd62d0e905",
    "9fff854a49cce9818f9d86fa6f5685efb5e2a56350e5ae6b5b73f4988365c021",
    "e508261b918bbc139b039dc8861c6efe71322f75adfa3dbaec8cbf14eaecf940",
    "3d15b9e0183ebf340491ab31bf45bd9caa717033b7af989455a230279cf2093c",
    "7c25d6aa499e94190b94c09e1d689fcec391d200ad13dd54e96ebfd32de1ec82",
    "1ecb3ba10a167e3ca33427f45b18844b123b4b0ba86f7f6cf602794eca36e19c",
}

extra_regex_raw = os.environ.get("FORBIDDEN_TERMS_REGEX", "").strip()
extra_regex = re.compile(extra_regex_raw, re.I) if extra_regex_raw else None

GENERIC_SECRET_PATTERNS = [
    ("private_key_header", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |DSA |ENCRYPTED )?PRIVATE KEY-----")),
    ("aws_access_key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
]

if mode == "diff":
    base = diff_base or "HEAD"
    cmd = ["git", "diff", "--name-only", "--diff-filter=AM", base]
    files = subprocess.check_output(cmd).decode("utf-8", errors="replace").splitlines()
else:
    files = subprocess.check_output(["git", "ls-files"]).decode("utf-8", errors="replace").splitlines()

findings = []
for rel in files:
    if not rel or not os.path.isfile(rel):
        continue
    data = open(rel, "rb").read()
    if b"\x00" in data[:4096]:
        continue
    text = data.decode("utf-8", errors="replace")
    for lineno, line in enumerate(text.splitlines(), 1):
        low = line.lower()
        toks = set(re.findall(r"[a-z0-9][a-z0-9._-]*[a-z0-9]|[a-z0-9]+", low))
        toks |= set(re.findall(r"[a-z0-9][a-z0-9_-]*[a-z0-9]|[a-z0-9]+", low))
        toks |= set(re.findall(r"[a-z0-9]+", low))
        for run in re.findall(r"[\u4e00-\u9fff]+", line):
            rlen = len(run)
            for k in (2, 3, 4):
                for idx in range(0, max(0, rlen - k + 1)):
                    toks.add(run[idx:idx + k])
        hit_hash = None
        for tok in toks:
            h = hashlib.sha256(tok.encode("utf-8")).hexdigest()
            if h in BLOCKED_SHA256:
                hit_hash = h[:12]
                break
        if hit_hash:
            findings.append(f"{rel}:{lineno}: blocked identifier match (sha256:{hit_hash})")
            continue
        if extra_regex and extra_regex.search(line):
            findings.append(f"{rel}:{lineno}: matched FORBIDDEN_TERMS_REGEX")
            continue
        if rel != "scripts/ci-public-hygiene.sh":
            for pname, pat in GENERIC_SECRET_PATTERNS:
                if pat.search(line):
                    findings.append(f"{rel}:{lineno}: generic secret pattern ({pname})")
                    break

if findings:
    print(f"ERROR: Public-repo hygiene guard found {len(findings)} issue(s):", file=sys.stderr)
    for item in findings[:50]:
        print(f"  - {item}", file=sys.stderr)
    sys.exit(1)

print(f"OK: Public-repo hygiene guard passed ({len(files)} file(s) scanned, 0 hits).")
PYEOF
