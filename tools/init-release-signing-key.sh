#!/usr/bin/env bash
# Generate or rotate OSCAR's persistent Ed25519 release signing keypair (C-4).
#
# Key security & maintainer-handoff invariants:
#   - Private keys are NEVER written inside the git repository checkout.
#   - Private keys are written with mode 0600 inside an owner-only (0700) directory.
#   - Public keys are written to dist/release/release-signing-pubkey.pem so every
#     release bundle automatically embeds the pinned verification key(s).
#   - --rotate appends the new public key to dist/release/release-signing-pubkey.pem
#     for a zero-downtime 2-release bridge rotation.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage:
  tools/init-release-signing-key.sh [options]

Options:
  --out-dir <DIR>       Directory OUTSIDE the git repository for the private key
                        (default: $HOME/.oscar-release-keys)
  --repo <OWNER/REPO>   GitHub repository for `gh secret set` instructions
                        (default: auto-detected from `origin`, else ORNL/oscar)
  --rotate              Append the new public key to dist/release/release-signing-pubkey.pem
                        for zero-downtime 2-release bridge rotation (max 16 keys)
  --force               Replace an existing dist/release/release-signing-pubkey.pem
                        instead of refusing (use --rotate for live fleets)
  --no-commit-pubkey    Do not write dist/release/release-signing-pubkey.pem
  -h, --help            Show this help message
EOF
}

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
out_dir="${HOME}/.oscar-release-keys"
gh_repo=""
rotate_mode=false
force_replace=false
write_pubkey=true

while (($#)); do
    case "$1" in
        --out-dir)
            shift
            [[ $# -gt 0 && -n ${1:-} ]] || fail "--out-dir requires a directory path"
            out_dir=$1
            ;;
        --repo)
            shift
            [[ $# -gt 0 && -n ${1:-} ]] || fail "--repo requires OWNER/REPO"
            gh_repo=$1
            ;;
        --rotate) rotate_mode=true ;;
        --force) force_replace=true ;;
        --no-commit-pubkey) write_pubkey=false ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unknown option: $1 (use --help)" ;;
    esac
    shift
done

command -v openssl >/dev/null 2>&1 || fail "openssl is required to generate Ed25519 release signing keys."
command -v python3 >/dev/null 2>&1 || fail "python3 is required to validate paths and PEM key bundles."

if [[ -z $gh_repo ]]; then
    origin_url=$(git -C "$repo_root" remote get-url origin 2>/dev/null || true)
    if [[ $origin_url =~ github\.com[:/]([^/]+/[^/.]+)(\.git)?$ ]]; then
        gh_repo=${BASH_REMATCH[1]}
    else
        gh_repo="ORNL/oscar"
    fi
fi

# Refuse any output directory inside (or equal to) the git repository checkout.
resolved_out=$(python3 - "$repo_root" "$out_dir" <<'PY'
import pathlib, sys
repo = pathlib.Path(sys.argv[1]).resolve()
out = pathlib.Path(sys.argv[2]).expanduser().resolve(strict=False)
if out == repo or repo in out.parents:
    raise SystemExit(f"Refusing to write private signing key inside git checkout ({repo}): {out}")
print(out)
PY
) || exit 1

target_pubkey="${repo_root}/dist/release/release-signing-pubkey.pem"
if $write_pubkey && [[ -f $target_pubkey ]] && ! $rotate_mode && ! $force_replace; then
    fail "$target_pubkey already exists. Pass --rotate to append a bridge key for zero-downtime rotation, or --force to replace it."
fi

umask 077
mkdir -p "$resolved_out"
chmod 700 "$resolved_out"

stamp=$(date -u +%Y%m%d-%H%M%SZ)
priv_key="${resolved_out}/oscar-release-signing-${stamp}.key.pem"
pub_key="${resolved_out}/oscar-release-signing-${stamp}.pub.pem"

[[ ! -e $priv_key && ! -e $pub_key ]] || fail "Key file already exists: $priv_key"

openssl genpkey -algorithm ED25519 -out "$priv_key" >/dev/null 2>&1 || fail "Failed to generate Ed25519 private key (requires OpenSSL >= 1.1.1)."
chmod 600 "$priv_key"
openssl pkey -in "$priv_key" -pubout -out "$pub_key" >/dev/null 2>&1 || fail "Failed to derive Ed25519 public key."
chmod 644 "$pub_key"

# Self-test round-trip sign & verify before touching repository files.
self_tmp=$(mktemp -d "${TMPDIR:-/tmp}/oscar-key-selftest.XXXXXX")
trap 'rm -rf -- "$self_tmp"' EXIT
printf 'oscar-ed25519-release-key-selftest-%s\n' "$stamp" >"$self_tmp/payload.bin"
openssl pkeyutl -sign -inkey "$priv_key" -rawin -in "$self_tmp/payload.bin" -out "$self_tmp/payload.bin.sig"
openssl pkeyutl -verify -pubin -inkey "$pub_key" -rawin -in "$self_tmp/payload.bin" -sigfile "$self_tmp/payload.bin.sig" >/dev/null 2>&1 \
    || fail "Ed25519 keypair self-test failed."

pubkey_fp=$(openssl pkey -pubin -in "$pub_key" -outform DER 2>/dev/null | sha256sum | awk '{print $1}')

key_count=1
if $write_pubkey; then
    key_count=$(python3 - "$target_pubkey" "$pub_key" "$rotate_mode" <<'PY'
import os, pathlib, re, sys

target = pathlib.Path(sys.argv[1])
new_pub = pathlib.Path(sys.argv[2]).read_text(encoding="ascii").replace("\r\n", "\n").strip()
rotate = sys.argv[3] == "true"

blocks = []
if rotate and target.exists():
    existing = target.read_text(encoding="utf-8", errors="strict")
    blocks = [
        b.replace("\r\n", "\n").strip()
        for b in re.findall(r"-----BEGIN PUBLIC KEY-----\r?\n[\s\S]*?-----END PUBLIC KEY-----", existing)
    ]
    if not blocks:
        raise SystemExit(f"Existing {target} contains no valid PEM PUBLIC KEY blocks")
    if new_pub in blocks:
        raise SystemExit("Newly generated public key already exists in target bundle")

blocks.append(new_pub)
if len(blocks) > 16:
    raise SystemExit(f"Cannot append key: bundle would exceed 16 keys ({len(blocks)})")

target.parent.mkdir(parents=True, exist_ok=True)
tmp = target.with_suffix(".pem.tmp")
tmp.write_text("\n".join(blocks) + "\n", encoding="ascii")
os.chmod(tmp, 0o644)
os.replace(tmp, target)
print(len(blocks))
PY
    ) || exit 1
fi

printf '\n=== OSCAR Ed25519 Release Signing Keypair Ready ===\n'
printf 'Private key (0600, KEEP OFF GIT): %s\n' "$priv_key"
printf 'Public key  (0644):               %s\n' "$pub_key"
printf 'SPKI SHA-256 fingerprint:         %s\n' "$pubkey_fp"
if $write_pubkey; then
    printf 'Pinned repo bundle (%s key(s)):    %s\n' "$key_count" "$target_pubkey"
fi

cat <<EOF

Next steps (persistent org signing & zero-friction maintainer handoff):

1. Store an encrypted backup of the private key in your organization's shared
   secret vault (so future maintainers never lose signing continuity):
     ${priv_key}

2. Commit and push the pinned public key bundle (safe to publish publicly):
     git add dist/release/release-signing-pubkey.pem
     git commit -m "chore(release): pin Ed25519 release signing public key"
     git push

EOF

if $rotate_mode && [[ $key_count -gt 1 ]]; then
    cat <<EOF
3. Zero-downtime 2-release bridge rotation sequence:
   a. Cut Bridge Release N using the PREVIOUS OSCAR_RELEASE_SIGNING_PRIVATE_KEY
      secret while dist/release/release-signing-pubkey.pem contains BOTH keys.
      Deployed OSCAR servers verify Release N with the old key and adopt the
      bundled [old, new] trust file.
   b. After Bridge Release N is published, rotate the GitHub Actions secret:
        gh secret set OSCAR_RELEASE_SIGNING_PRIVATE_KEY --repo ${gh_repo} < "${priv_key}"
   c. Cut Release N+1 (signed automatically with the new key). Every server on
      Release N verifies Release N+1 cleanly.
   d. Optional (Release N+2): remove the retired first PEM block from
      dist/release/release-signing-pubkey.pem.

EOF
else
    cat <<EOF
3. Upload the private key to GitHub Actions repository secrets (requires admin):
     gh secret set OSCAR_RELEASE_SIGNING_PRIVATE_KEY --repo ${gh_repo} < "${priv_key}"

   (Every future maintainer with release-tag permission automatically produces
   signed .sig releases via .github/workflows/release.yml without touching the
   private key directly.)

EOF
fi

cat <<EOF
4. After verifying vault backup and GitHub secret upload, shred the local copy:
     shred -u "${priv_key}"
EOF
