#!/bin/sh
# scripts/verify-tag.sh — re-verify a release tag against the in-repo
# PGP trusted-signers allow-list, locally.
#
# Mirrors the relevant step of `airvzxf/moagan`'s
# `scripts/gauntlet.sh` (the v0 draft) but is a single-purpose script
# rather than a multi-step gauntlet, because ftp-deployment-action
# has no pre-commit / pre-push hook layer.
#
# Why this script exists
# ----------------------
# The release workflow runs `git verify-tag` on every push of a
# `v*.*.*` tag. That covers the production case. This script
# re-verifies the same allow-list **locally**, so the operator can
# catch a missing or stale allow-list entry *before* pushing the tag
# — and so any future contributor can re-verify a PGP-signed tag
# without poking at their `~/.gnupg`.
#
# Like release.yml, it reads `.github/trusted-signers.asc` from
# `origin/main`, not from the working tree, so a key revoked on main
# is revoked here too, whatever branch or tag is checked out. For a
# PGP-signed tag it runs
# `git fetch --no-tags origin +refs/heads/main:refs/remotes/origin/main`
# first and needs network access to `origin`; it cannot run offline.
#
# Only PGP-signed tags are accepted (plus the documented legacy
# unsigned tags in `is_legacy_unsigned`). SSH-signed tags are
# rejected, matching `release.yml`.
#
# It deliberately writes **nothing** to the developer's environment:
#
#   * `GNUPGHOME` is a `mktemp -d` (cleaned by trap on exit, INT or
#     TERM) so the PGP keyring import never lands in permanent
#     `~/.gnupg`, and `git verify-tag` never consults it.
#   * Git config is passed only via per-invocation `git -c` overrides
#     (see `vgit` below); there is no temp repo and nothing is ever
#     written to the developer's `.git/config`.
#   * The allow-list is copied out of `origin/main` into a
#     `mktemp -d` (cleaned by the same trap). The only change to the
#     repository that holds this script is the fetch, which refreshes
#     `refs/remotes/origin/main` (and FETCH_HEAD, and may add objects);
#     it never makes the clone shallow.
#
# Usage
# -----
#   scripts/verify-tag.sh <tag>
#
# Where <tag> is a tag (e.g. `v4.0.2`) that exists as `refs/tags/<tag>`
# in the git repository of the caller's current directory. Run it from
# inside the clone (see the note on the working directory below).
#
# Exit codes
# ----------
#   0  tag is PGP-signed by a key in `.github/trusted-signers.asc`, or
#      is one of the legacy tags listed in SECURITY.md ("Legacy
#      lightweight tags": v1.0-alpha.1, v1.0-alpha.2, v1.1, v1.2.0,
#      v1.3.0 … v1.3.3) and is lightweight or an unsigned annotated tag
#      (informational: an INFO line, no fetch, no signature check). The
#      list is hard-coded in `is_legacy_unsigned`; it is not read from
#      SECURITY.md.
#   1  tag is not found locally, or it is SSH-signed / lightweight /
#      unsigned and not a listed legacy tag (release.yml would reject
#      it), or its PGP signature could not be verified against
#      origin/main's `.github/trusted-signers.asc` (including when gpg
#      is not installed or origin/main has no .asc or import fails), or
#      its tag header does not name <tag>, or the tag object cannot be
#      read, or origin/main could not be fetched, or a mktemp fails.
#   2  usage error.
#   130 interrupted (SIGINT), after removing the temp dirs.
#   143 terminated (SIGTERM), after removing the temp dirs.
#
# Dependencies
# ------------
#   * git (always present in the maintainer's environment).
#   * gpg (required to import `.github/trusted-signers.asc` and verify
#     PGP-signed tags).
#   * mktemp, awk, sed and grep (POSIX tools; awk detects the format,
#     sed reads the tag header).

set -eu

# Resolve repo root from the script's own location. Only the fetch and
# the allow-list reads (`git -C "${REPO_ROOT}"`) use it; the tag
# lookups and `git verify-tag` (rev-parse, cat-file, vgit) run in the
# caller's cwd, so the script is NOT cwd-independent: outside a repo it
# reports "tag not found locally", and in another repo it verifies that
# repo's tag against this repo's origin/main allow-list. `CDPATH=` and
# >/dev/null keep an exported CDPATH from sending cd elsewhere and
# printing (FND-0022).
# shellcheck disable=SC1007
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" >/dev/null && pwd)
# shellcheck disable=SC1007
REPO_ROOT=$(CDPATH= cd -- "${SCRIPT_DIR}/.." >/dev/null && pwd)

# Remove the temp dirs. The trap names this function rather than
# embedding the paths, so it reads them when it runs and a path with a
# quote in it cannot change the trap command (FND-0024). The trap is
# set before the first mktemp, so a failed second mktemp still removes
# the first dir. INT and TERM clean up and then exit with the usual
# 128+signal status instead of resuming the script.
ALLOWLIST_DIR=
VERIFY_GNUPGHOME=
cleanup() {
  if [ -n "${VERIFY_GNUPGHOME}" ] && command -v gpgconf >/dev/null 2>&1; then
    GNUPGHOME="${VERIFY_GNUPGHOME}" gpgconf --kill all >/dev/null 2>&1 || true
  fi
  [ -z "${ALLOWLIST_DIR}" ] || rm -rf -- "${ALLOWLIST_DIR}"
  [ -z "${VERIFY_GNUPGHOME}" ] || rm -rf -- "${VERIFY_GNUPGHOME}"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# The allow-list is read from origin/main (see fetch_allowlist),
# as release.yml does, into this temp dir.
ALLOWLIST_DIR=$(mktemp -d) || exit 1
# Isolated keyring for every `git verify-tag` run: it holds only
# origin/main's trusted-signers.asc, never ~/.gnupg.
VERIFY_GNUPGHOME=$(mktemp -d) || exit 1
chmod 700 "${VERIFY_GNUPGHOME}"
TRUSTED_PGP="${ALLOWLIST_DIR}/trusted-signers.asc"

# git with per-invocation `-c` overrides, so the script never touches
# the developer's `.git/config`. A function rather than a command
# string, so a path with spaces or glob characters stays one argument
# (FND-0021). Pinning gpg.format=openpgp and gpg.program=gpg stops a
# value set in the developer's repo .git/config (or global config) from
# pointing verify-tag at a program that fakes a pass; gpg.x509.program
# and gpg.ssh.program are set to false because neither format is valid
# here. GNUPGHOME is set on the git command itself, so the isolated
# keyring reaches git without relying on env prefixes on a function
# call.
vgit() {
  GNUPGHOME="${VERIFY_GNUPGHOME}" \
    git -c gpg.format=openpgp -c gpg.program=gpg \
    -c gpg.ssh.program=false -c gpg.x509.program=false "$@"
}

# Fetch origin/main and copy its PGP allow-list into ALLOWLIST_DIR,
# mirroring release.yml's verify-tag-signature step: `.asc` is
# required and must be non-empty.
fetch_allowlist() {
  if ! git -C "${REPO_ROOT}" fetch --no-tags origin \
      +refs/heads/main:refs/remotes/origin/main; then
    printf 'ERROR: could not fetch origin main; the allow-list on origin/main is what CI uses, so the check cannot run offline\n' >&2
    exit 1
  fi
  # Full ref: a bare `origin/main` would resolve to a local tag or
  # branch of that name before the remote-tracking ref just fetched.
  if ! git -C "${REPO_ROOT}" show "refs/remotes/origin/main:.github/trusted-signers.asc" \
      > "${TRUSTED_PGP}" 2>/dev/null || [ ! -s "${TRUSTED_PGP}" ]; then
    printf 'ERROR: .github/trusted-signers.asc missing or empty on origin/main\n' >&2
    exit 1
  fi
}

# Detect the tag's signature format. Output: 'pgp', 'ssh', 'unsigned'
# (an annotated tag without a signature block) or 'lightweight' (not a
# tag object). It takes the signature to start at the LAST line that is
# exactly a BEGIN PGP/SSH SIGNATURE marker, so text in the message body
# cannot change the result. The object is captured first (POSIX sh has
# no pipefail).
detect_signature() {
  _tag=$1
  if ! git cat-file -t "refs/tags/${_tag}" 2>/dev/null \
      | grep -qx 'tag'; then
    printf 'lightweight\n'
    return 0
  fi
  if ! _obj=$(git cat-file tag "refs/tags/${_tag}"); then
    printf 'ERROR: could not read tag object refs/tags/%s\n' "${_tag}" >&2
    exit 1
  fi
  printf '%s\n' "${_obj}" | awk '
    $0 == "-----BEGIN PGP SIGNATURE-----" { fmt = "pgp" }
    $0 == "-----BEGIN SSH SIGNATURE-----" { fmt = "ssh" }
    END { if (fmt == "") fmt = "unsigned"; print fmt }'
}

# Verify a PGP signature against origin/main's `.github/trusted-signers.asc`
# inside the isolated temp GNUPGHOME, requiring both GOODSIG and a
# VALIDSIG primary fingerprint present in the imported allow-list.
verify_pgp_signature() {
  _tag=$1
  if [ ! -s "${TRUSTED_PGP}" ]; then
    printf 'ERROR: origin/main:.github/trusted-signers.asc missing or empty\n' >&2
    return 1
  fi
  if ! command -v gpg >/dev/null 2>&1; then
    printf 'ERROR: tag is PGP-signed but gpg is not installed\n' >&2
    return 1
  fi

  # Use GNUPGHOME rather than --homedir so the same call works with
  # gpg 1.x and 2.x. Report corrupt/non-key .asc with gpg's stderr
  # and exit 1 rather than gpg's own status (FND-0020).
  if ! _import_err=$(GNUPGHOME="${VERIFY_GNUPGHOME}" gpg --batch \
      --import "${TRUSTED_PGP}" 2>&1 >/dev/null); then
    printf 'ERROR: could not import origin/main:.github/trusted-signers.asc into the temporary keyring\n' >&2
    printf '%s\n' "${_import_err}" >&2
    exit 1
  fi

  _fprs="${ALLOWLIST_DIR}/fingerprints"
  GNUPGHOME="${VERIFY_GNUPGHOME}" gpg --batch --with-colons --list-keys \
    | awk -F: '$1=="pub"{w=1;next} $1=="fpr"&&w{print $10;w=0}' > "${_fprs}"
  if [ ! -s "${_fprs}" ]; then
    printf 'ERROR: could not import origin/main:.github/trusted-signers.asc into the temporary keyring\n' >&2
    exit 1
  fi

  _status_file="${ALLOWLIST_DIR}/status"
  _rc=0
  vgit verify-tag --raw "refs/tags/${_tag}" 2> "${_status_file}" || _rc=$?
  _signer=$(awk '$1=="[GNUPG:]" && $2=="VALIDSIG" {print $NF}' "${_status_file}")
  if [ "${_rc}" -eq 0 ] \
      && grep -q '^\[GNUPG:\] GOODSIG ' "${_status_file}" \
      && [ -n "${_signer}" ] \
      && grep -qxF "${_signer}" "${_fprs}"; then
    return 0
  fi
  cat "${_status_file}" >&2
  return 1
}

# The legacy tags that SECURITY.md ("Legacy lightweight tags") lists
# as intentionally unsigned. Listed one by one, not as a range, so a
# new unsigned tag can never match.
is_legacy_unsigned() {
  case $1 in
    v1.0-alpha.1|v1.0-alpha.2|v1.1|v1.2.0|v1.3.0|v1.3.1|v1.3.2|v1.3.3)
      return 0
      ;;
  esac
  return 1
}

# Require the tag object's own `tag <name>` header to equal the ref
# name. `git verify-tag` does not check it, so an old signed tag
# object re-pushed under a new name would otherwise pass. Run only
# after the signature verified, so the name is covered by it. The
# object is captured first (POSIX sh has no pipefail) so a failing
# cat-file cannot turn into a silently empty name.
check_tag_name() {
  _tag=$1
  if ! _obj=$(git cat-file tag "refs/tags/${_tag}"); then
    printf 'ERROR: could not read tag object refs/tags/%s\n' "${_tag}" >&2
    exit 1
  fi
  _name=$(printf '%s\n' "${_obj}" | sed -n '1,/^$/s/^tag //p')
  if [ -z "${_name}" ]; then
    printf 'ERROR: refs/tags/%s has no tag header (not a tag object)\n' \
      "${_tag}" >&2
    exit 1
  fi
  if [ "${_name}" != "${_tag}" ]; then
    printf "ERROR: tag object is named '%s' but is stored as refs/tags/%s\\n" \
      "${_name}" "${_tag}" >&2
    exit 1
  fi
}

usage() {
  printf 'usage: %s <tag>\n' "$0" >&2
  printf '  e.g. %s v4.0.2\n' "$0" >&2
}

main() {
  if [ $# -ne 1 ]; then
    usage
    exit 2
  fi
  tag=$1

  case ${tag} in
    v*) : ;;
    *)
      printf 'ERROR: %s does not look like a release tag (expected vX.Y.Z)\n' \
        "${tag}" >&2
      usage
      exit 2
      ;;
  esac

  # The tag must exist locally. The release pipeline uses
  # `actions/checkout` with `fetch-tags`, so the runner always has
  # the tag; locally we expect the developer to have run
  # `git fetch --tags`.
  if ! git rev-parse --verify --quiet "refs/tags/${tag}" >/dev/null; then
    printf 'ERROR: tag %s not found locally. Run: git fetch --tags\n' \
      "${tag}" >&2
    exit 1
  fi

  sig=$(detect_signature "${tag}")
  printf 'Tag %s signature format: %s\n' "${tag}" "${sig}"

  case ${sig} in
    pgp)
      fetch_allowlist
      verify_pgp_signature "${tag}"
      check_tag_name "${tag}"
      printf 'OK: %s is signed by a key in .github/trusted-signers.asc\n' "${tag}"
      ;;
    ssh)
      printf 'ERROR: %s is SSH-signed; SSH tag signatures are not accepted (release.yml requires PGP).\n' \
        "${tag}" >&2
      printf '  See SECURITY.md, "Tag signing policy".\n' >&2
      exit 1
      ;;
    lightweight|unsigned)
      if [ "${sig}" = lightweight ]; then
        _kind='a lightweight tag'
      else
        _kind='an unsigned annotated tag'
      fi
      # Only the legacy v1.0-alpha.1 … v1.3.3 tags listed in
      # SECURITY.md are intentionally unsigned; they exit 0 so a
      # routine check of v1.3.3 does not alarm a CI that has opted
      # into this script. Any other unsigned tag is an error, as in
      # release.yml.
      if is_legacy_unsigned "${tag}"; then
        printf 'INFO: %s is %s (no signature), a documented legacy tag.\n' \
          "${tag}" "${_kind}"
        printf '  See SECURITY.md, "Legacy lightweight tags".\n'
        exit 0
      fi
      printf 'ERROR: %s is %s (no signature); release.yml would reject it.\n' \
        "${tag}" "${_kind}" >&2
      printf '  Only the legacy tags listed in SECURITY.md "Tag signing policy" may be unsigned.\n' >&2
      exit 1
      ;;
    *)
      printf 'ERROR: unknown signature format for %s\n' "${tag}" >&2
      exit 1
      ;;
  esac
}

main "$@"
