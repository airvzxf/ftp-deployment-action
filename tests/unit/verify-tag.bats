#!/usr/bin/env bats
# tests/unit/verify-tag.bats — tests for scripts/verify-tag.sh (PGP-only).
#
# FND-0018: verify-tag.sh must read `.github/trusted-signers.asc` from
# origin/main (after fetching it), as release.yml does, not from the
# working tree. SSH-signed tags are rejected.
#
# Every test builds a throwaway fixture under $BATS_TEST_TMPDIR:
#
#   origin.git  bare repo, branch main; the "remote"
#   seed/       clone used to publish allow-list commits to origin
#   work/       full (non-shallow) clone; the script under test is
#               copied to work/scripts/verify-tag.sh because the
#               script resolves REPO_ROOT from its own path
#
# HOME, git system/global config and GNUPGHOME are isolated, so the
# real repo's remotes/tags/config and the user's keys are never used.

SCRIPT_UNDER_TEST_DEFAULT="${BATS_TEST_DIRNAME}/../../scripts/verify-tag.sh"

setup() {
  FIX="${BATS_TEST_TMPDIR}/fix"
  mkdir -p "${FIX}/home"
  export HOME="${FIX}/home"
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_CONFIG_GLOBAL=/dev/null
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
  export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  export GNUPGHOME="${FIX}/gnupg"
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  SCRIPT="${VERIFY_TAG_SCRIPT:-${SCRIPT_UNDER_TEST_DEFAULT}}"
}

teardown() {
  if [ -d "${GNUPGHOME:-/nonexistent}" ] && command -v gpgconf >/dev/null 2>&1; then
    gpgconf --kill all >/dev/null 2>&1 || true
  fi
}

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

need_pgp() {
  command -v gpg >/dev/null 2>&1 || skip "gpg not available"
  command -v git >/dev/null 2>&1 || skip "git not available"
}

need_ssh() {
  command -v ssh-keygen >/dev/null 2>&1 || skip "ssh-keygen not available"
  command -v git >/dev/null 2>&1 || skip "git not available"
}

# new_pgp_key NAME EMAIL: generates a PGP key in ${GNUPGHOME}, writes
# ${FIX}/NAME.fpr and ${FIX}/NAME.asc
new_pgp_key() {
  local name="$1" email="$2" fpr
  mkdir -p -m700 "${GNUPGHOME}"
  if ! gpg --batch --quiet --passphrase '' \
        --quick-gen-key "${name} <${email}>" ed25519 sign never \
        2>"${FIX}/gpg.err"; then
    skip "gpg cannot generate a key here: $(cat "${FIX}/gpg.err")"
  fi
  fpr=$(gpg --batch --list-secret-keys --with-colons "${email}" | awk -F: '/^fpr/{print $10; exit}')
  [ -n "${fpr}" ]
  printf '%s' "${fpr}" > "${FIX}/${name}.fpr"
  gpg --batch --armor --export "${fpr}" > "${FIX}/${name}.asc"
}

# new_ssh_key NAME -> ${FIX}/NAME{,.pub}
new_ssh_key() {
  ssh-keygen -q -t ed25519 -N '' -C "$1" -f "${FIX}/$1"
}

# make_fixture: origin.git (main), seed/, work/ (full clone)
make_fixture() {
  git init -q --bare -b main "${FIX}/origin.git"
  git init -q -b main "${FIX}/seed"
  git -C "${FIX}/seed" remote add origin "${FIX}/origin.git"
  mkdir -p "${FIX}/seed/.github" "${FIX}/seed/scripts"
  echo base > "${FIX}/seed/README"
  git -C "${FIX}/seed" add -A
  git -C "${FIX}/seed" commit -q -m "base"
  git -C "${FIX}/seed" commit -q --allow-empty -m "second"
  git -C "${FIX}/seed" push -q origin main
}

# publish_asc FILE: origin/main gets FILE as .github/trusted-signers.asc
publish_asc() {
  cp "$1" "${FIX}/seed/.github/trusted-signers.asc"
  git -C "${FIX}/seed" add .github
  git -C "${FIX}/seed" commit -q -m "allow-list: update .asc"
  git -C "${FIX}/seed" push -q origin main
}

# make_work: full clone of origin, with the script under test copied in
make_work() {
  git clone -q "${FIX}/origin.git" "${FIX}/work"
  mkdir -p "${FIX}/work/scripts"
  cp "${SCRIPT}" "${FIX}/work/scripts/verify-tag.sh"
  chmod +x "${FIX}/work/scripts/verify-tag.sh"
}

pgp_tag() {
  local tag="$1" keyname="$2" fpr
  fpr=$(cat "${FIX}/${keyname}.fpr")
  if ! git -C "${FIX}/work" -c gpg.format=openpgp \
        -c user.signingkey="${fpr}" tag -s -m "${tag}" "${tag}" 2>"${FIX}/tag.err"; then
    skip "cannot create PGP-signed tags here: $(cat "${FIX}/tag.err")"
  fi
}

ssh_tag() {
  if ! git -C "${FIX}/work" -c gpg.format=ssh \
        -c user.signingkey="${FIX}/$2" tag -s -m "$1" "$1" 2>"${FIX}/tag.err"; then
    skip "cannot create SSH-signed tags here: $(cat "${FIX}/tag.err")"
  fi
}

msg_file() {
  printf '%s\n' "$@" > "${FIX}/msg"
}

ssh_tag_msg() {
  if ! git -C "${FIX}/work" -c gpg.format=ssh \
        -c user.signingkey="${FIX}/$2" tag -s -F "${FIX}/msg" "$1" 2>"${FIX}/tag.err"; then
    skip "cannot create SSH-signed tags here: $(cat "${FIX}/tag.err")"
  fi
}

pgp_tag_msg() {
  local tag="$1" keyname="$2" fpr
  fpr=$(cat "${FIX}/${keyname}.fpr")
  if ! git -C "${FIX}/work" -c gpg.format=openpgp \
        -c user.signingkey="${fpr}" tag -s -F "${FIX}/msg" "${tag}" 2>"${FIX}/tag.err"; then
    skip "cannot create PGP-signed tags here: $(cat "${FIX}/tag.err")"
  fi
}

verify() {
  cd "${FIX}/work"
  run scripts/verify-tag.sh "$1"
}

refute_line_prefix() {
  local _l
  for _l in "${lines[@]}"; do
    if [[ "${_l}" == "$1"* ]]; then
      printf 'unexpected line: %s\n--- output ---\n%s\n' "${_l}" "${output}" >&2
      return 1
    fi
  done
}

# stray_allowlist_commit KEYNAME: in work/, create a commit whose
# .github/trusted-signers.asc holds only key KEYNAME
stray_allowlist_commit() {
  git -C "${FIX}/work" checkout -q --detach
  mkdir -p "${FIX}/work/.github"
  cp "${FIX}/$1.asc" "${FIX}/work/.github/trusted-signers.asc"
  git -C "${FIX}/work" add .github/trusted-signers.asc
  git -C "${FIX}/work" commit -q --allow-empty -m "stray allow-list: $1"
  git -C "${FIX}/work" rev-parse HEAD > "${FIX}/stray.id"
  git -C "${FIX}/work" checkout -q main
}

rename_tag() {
  git -C "${FIX}/work" update-ref "refs/tags/$2" \
    "$(git -C "${FIX}/work" rev-parse "refs/tags/$1")"
}

# ---------------------------------------------------------------------------
# FND-0018: PGP allow-list comes from origin/main (no SSH allow-list needed)
# ---------------------------------------------------------------------------

@test "FND-0018: PGP tag signed by a key on origin/main verifies even if the working tree dropped .asc" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA
  cp "${FIX}/keyB.asc" "${FIX}/work/.github/trusted-signers.asc"

  verify v99.0.1
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: v99.0.1 is signed by a key in .github/trusted-signers.asc"* ]]
}

@test "FND-0018: PGP tag signed by a key only in the working tree is rejected" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.2 keyB
  cp "${FIX}/keyB.asc" "${FIX}/work/.github/trusted-signers.asc"

  verify v99.0.2
  [ "$status" -eq 1 ]
  refute_line_prefix "OK: "
}

@test "FND-0018: a PGP key revoked on origin/main is rejected although the working tree still lists it" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.3 keyA
  publish_asc "${FIX}/keyB.asc"

  verify v99.0.3
  [ "$status" -eq 1 ]
  refute_line_prefix "OK: "
}

@test "FND-0018: PGP tag verifies with the .asc only on origin/main and no .github/trusted-signers" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.4 keyA
  rm -f "${FIX}/work/.github/trusted-signers.asc"

  verify v99.0.4
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: v99.0.4 is signed by a key in .github/trusted-signers.asc"* ]]
}

@test "FND-0018: PGP tag fails when .asc is absent on origin/main" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  make_work
  pgp_tag v99.0.4 keyA
  mkdir -p "${FIX}/work/.github"
  cp "${FIX}/keyA.asc" "${FIX}/work/.github/trusted-signers.asc"

  verify v99.0.4
  [ "$status" -eq 1 ]
  [[ "$output" == *"trusted-signers.asc missing or empty on origin/main"* ]]
  refute_line_prefix "OK: "
}

# ---------------------------------------------------------------------------
# SSH-signed tags are rejected (PGP-only policy)
# ---------------------------------------------------------------------------

@test "PGP-only: SSH-signed tag is rejected" {
  need_ssh
  new_ssh_key sshA
  make_fixture
  make_work
  ssh_tag v99.9.1 sshA

  verify v99.9.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"signature format: ssh"* ]]
  [[ "$output" == *"SSH tag signatures are not accepted"* ]]
  refute_line_prefix "OK: "
}

@test "PGP-only: SSH-signed tag whose message quotes BEGIN PGP SIGNATURE is rejected" {
  need_ssh
  new_ssh_key sshA
  make_fixture
  make_work
  msg_file "release v3.1.0" "-----BEGIN PGP SIGNATURE-----" "not a real block"
  ssh_tag_msg v3.1.0 sshA
  git -C "${FIX}/work" cat-file tag refs/tags/v3.1.0 | grep -qx -e '-----BEGIN PGP SIGNATURE-----'

  verify v3.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"signature format: ssh"* ]]
  [[ "$output" == *"SSH tag signatures are not accepted"* ]]
  refute_line_prefix "OK: "
}

# ---------------------------------------------------------------------------
# FND-0086: a stray local ref named origin/main must not supply the list
# ---------------------------------------------------------------------------

@test "FND-0086: a stray local TAG named origin/main cannot resurrect a revoked PGP key" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.5 keyA
  stray_allowlist_commit keyA
  git -C "${FIX}/work" tag origin/main "$(cat "${FIX}/stray.id")"
  publish_asc "${FIX}/keyB.asc"

  verify v99.0.5
  [ "$status" -eq 1 ]
  refute_line_prefix "OK: "
  [ "$(git -C "${FIX}/work" rev-parse refs/tags/origin/main^{commit})" = "$(cat "${FIX}/stray.id")" ]
}

@test "FND-0086: a stray local BRANCH named origin/main cannot resurrect a revoked PGP key" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.6 keyA
  stray_allowlist_commit keyA
  git -C "${FIX}/work" branch origin/main "$(cat "${FIX}/stray.id")"
  publish_asc "${FIX}/keyB.asc"

  verify v99.0.6
  [ "$status" -eq 1 ]
  refute_line_prefix "OK: "
  [ "$(git -C "${FIX}/work" rev-parse refs/heads/origin/main)" = "$(cat "${FIX}/stray.id")" ]
}

@test "FND-0086: stray local tag and branch named origin/main do not block a key on origin/main" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.7 keyA
  stray_allowlist_commit keyB
  git -C "${FIX}/work" tag origin/main "$(cat "${FIX}/stray.id")"
  git -C "${FIX}/work" branch origin/main "$(cat "${FIX}/stray.id")"

  verify v99.0.7
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: v99.0.7 is signed by a key in .github/trusted-signers.asc"* ]]
}

@test "FND-0018: unreachable origin fails with the 'could not fetch origin main' message" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA
  git -C "${FIX}/work" remote set-url origin "${FIX}/does-not-exist.git"

  verify v99.0.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERROR: could not fetch origin main"* ]]
  refute_line_prefix "OK: "
}

@test "FND-0018: running on a full clone never makes it shallow" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA
  [ ! -e "${FIX}/work/.git/shallow" ]

  verify v99.0.1
  [ "$status" -eq 0 ]
  [ ! -e "${FIX}/work/.git/shallow" ]
  [ "$(git -C "${FIX}/work" rev-parse --is-shallow-repository)" = "false" ]
}

@test "FND-0018: the allow-list temp dir is not left behind" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA
  export TMPDIR="${FIX}/tmp"
  mkdir -p "${TMPDIR}"

  verify v99.0.1
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "${TMPDIR}")" ]
}

@test "FND-0018: a legacy lightweight tag exits 0 without needing origin" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  git -C "${FIX}/work" tag v1.3.3
  git -C "${FIX}/work" remote set-url origin "${FIX}/does-not-exist.git"

  verify v1.3.3
  [ "$status" -eq 0 ]
  [[ "$output" == *"lightweight tag"* ]]
  [[ "$output" != *"could not fetch"* ]]
}

@test "verify-tag: no argument is a usage error (exit 2)" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  cd "${FIX}/work"
  run scripts/verify-tag.sh
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# FND-0087: the signed tag object's own `tag` header must name the ref
# ---------------------------------------------------------------------------

@test "FND-0087: PGP-signed tag object copied to another ref name is rejected" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.1.2 keyA
  rename_tag v99.1.2 v99.1.3

  verify v99.1.2
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: v99.1.2 is signed by a key in .github/trusted-signers.asc"* ]]

  verify v99.1.3
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERROR: tag object is named 'v99.1.2' but is stored as refs/tags/v99.1.3"* ]]
  refute_line_prefix "OK: "
}

# ---------------------------------------------------------------------------
# FND-0017 / FND-0019: unsigned tags, signature-format detection, refs/tags
# ---------------------------------------------------------------------------

@test "FND-0017: a lightweight non-legacy tag v3.2.0 exits 1 and mentions release.yml" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  git -C "${FIX}/work" tag v3.2.0

  verify v3.2.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"signature format: lightweight"* ]]
  [[ "$output" == *"ERROR"* ]]
  [[ "$output" == *"release.yml"* ]]
  refute_line_prefix "INFO: "
}

@test "FND-0017: an unsigned annotated non-legacy tag v3.2.0 exits 1 and says unsigned" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  git -C "${FIX}/work" tag -a -m "v3.2.0" v3.2.0

  verify v3.2.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"signature format: unsigned"* ]]
  [[ "$output" == *"unsigned annotated tag"* ]]
  [[ "$output" == *"release.yml"* ]]
  refute_line_prefix "INFO: "
}

@test "FND-0017: a name that only resembles a legacy tag (v1.3.4) is not exempt" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  git -C "${FIX}/work" tag v1.3.4

  verify v1.3.4
  [ "$status" -eq 1 ]
  [[ "$output" == *"release.yml"* ]]
}

@test "FND-0017: every listed legacy name exits 0 as a lightweight tag without needing origin" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  git -C "${FIX}/work" remote set-url origin "${FIX}/does-not-exist.git"
  for t in v1.0-alpha.1 v1.0-alpha.2 v1.1 v1.2.0 v1.3.0 v1.3.1 v1.3.2 v1.3.3; do
    git -C "${FIX}/work" tag "$t"
    verify "$t"
    [ "$status" -eq 0 ]
    [[ "$output" == *"INFO: $t is a lightweight tag"* ]]
  done
}

@test "FND-0017: an unsigned annotated legacy tag (v1.1) exits 0 with INFO" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  git -C "${FIX}/work" tag -a -m "v1.1" v1.1

  verify v1.1
  [ "$status" -eq 0 ]
  [[ "$output" == *"INFO: v1.1 is an unsigned annotated tag"* ]]
}

@test "FND-0019: PGP-signed tag whose message has a BEGIN SSH SIGNATURE line verifies as pgp" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  msg_file "release v3.1.1" "-----BEGIN SSH SIGNATURE-----" "not a real block"
  pgp_tag_msg v3.1.1 keyA
  git -C "${FIX}/work" cat-file tag refs/tags/v3.1.1 | grep -qx -e '-----BEGIN SSH SIGNATURE-----'

  verify v3.1.1
  [ "$status" -eq 0 ]
  [[ "$output" == *"signature format: pgp"* ]]
  [[ "$output" == *"OK: v3.1.1 is signed by a key in .github/trusted-signers.asc"* ]]
}

@test "FND-0019: PGP tag naming BEGIN SSH SIGNATURE, signed by an unlisted developer-keyring key, is rejected" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyB.asc"
  make_work
  msg_file "release v3.1.2" "-----BEGIN SSH SIGNATURE-----" "mentions the other format"
  pgp_tag_msg v3.1.2 keyA

  # Plain git verify-tag with the developer keyring would pass:
  run git -C "${FIX}/work" -c gpg.format=openpgp verify-tag refs/tags/v3.1.2
  [ "$status" -eq 0 ]

  verify v3.1.2
  [ "$status" -eq 1 ]
  [[ "$output" == *"signature format: pgp"* ]]
  refute_line_prefix "OK: "
}

@test "FND-0017: a branch named like a signed tag does not change the result" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v3.3.0 keyA
  git -C "${FIX}/work" branch v3.3.0 main

  verify v3.3.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"signature format: pgp"* ]]
  [[ "$output" == *"OK: v3.3.0 is signed by a key in .github/trusted-signers.asc"* ]]
  [[ "$output" != *"ambiguous"* ]]
}

@test "FND-0017: a branch named like a missing tag is not taken for the tag (exit 1, not found)" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  git -C "${FIX}/work" branch v3.3.1 main

  verify v3.3.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"not found locally"* ]]
}

@test "FND-0017: a stray refs/<tag> pointing at a commit cannot turn a signed tag into INFO" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v3.3.2 keyA
  git -C "${FIX}/work" update-ref refs/v3.3.2 "$(git -C "${FIX}/work" rev-parse main)"

  verify v3.3.2
  [ "$status" -eq 0 ]
  [[ "$output" == *"signature format: pgp"* ]]
  [[ "$output" == *"OK: v3.3.2 is signed by a key in .github/trusted-signers.asc"* ]]
}

@test "FND-0017: a stray refs/<tag> pointing at a signed tag object cannot make a lightweight tag pass" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v3.3.3 keyA
  git -C "${FIX}/work" update-ref refs/v3.3.3 "$(git -C "${FIX}/work" rev-parse refs/tags/v3.3.3)"
  git -C "${FIX}/work" tag -d v3.3.3 >/dev/null
  git -C "${FIX}/work" tag v3.3.3 main

  verify v3.3.3
  [ "$status" -eq 1 ]
  [[ "$output" == *"signature format: lightweight"* ]]
  [[ "$output" == *"release.yml"* ]]
  refute_line_prefix "OK: "
}

# ---------------------------------------------------------------------------
# FND-0022: SCRIPT_DIR/REPO_ROOT resolution ignores CDPATH
# ---------------------------------------------------------------------------

make_cdpath_decoy() {
  mkdir -p "${FIX}/decoy/scripts"
  export CDPATH="${FIX}/decoy"
}

@test "FND-0022: with CDPATH pointing at a decoy scripts/ dir, a legacy lightweight tag still exits 0" {
  command -v git >/dev/null 2>&1 || skip "git not available"
  make_fixture
  make_work
  git -C "${FIX}/work" tag v1.3.3
  git -C "${FIX}/work" remote set-url origin "${FIX}/does-not-exist.git"
  make_cdpath_decoy

  verify v1.3.3
  [ "$status" -eq 0 ]
  [[ "$output" == *"INFO: v1.3.3 is a lightweight tag"* ]]
  [[ "$output" != *"decoy"* ]]
}

@test "FND-0022: with CDPATH pointing at a decoy scripts/ dir, REPO_ROOT is still the work repo" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA
  make_cdpath_decoy

  verify v99.0.1
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: v99.0.1 is signed by a key in .github/trusted-signers.asc"* ]]
  [[ "$output" != *"decoy"* ]]
}

# ---------------------------------------------------------------------------
# FND-0021: TMPDIR with spaces/globs; repo-local gpg.program override
# ---------------------------------------------------------------------------

@test "FND-0021: a TMPDIR with a space, brackets and a glob character still verifies a trusted PGP tag" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA
  export TMPDIR="${FIX}/tmp dir [x] *"
  mkdir -p "${TMPDIR}"
  : > "${TMPDIR}/decoy"

  verify v99.0.1
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: v99.0.1 is signed by a key in .github/trusted-signers.asc"* ]]
}

@test "FND-0021: a repo-local gpg.program that always succeeds does not make an unlisted PGP key pass" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.2 keyB
  cat > "${FIX}/fake-gpg" <<'FAKE'
#!/bin/sh
echo '[GNUPG:] GOODSIG 0000000000000000 fake' >&2
echo '[GNUPG:] VALIDSIG 0000000000000000000000000000000000000000 2026-01-01 0 0 4 0 22 8 00 0000000000000000000000000000000000000000' >&2
exit 0
FAKE
  chmod +x "${FIX}/fake-gpg"
  git -C "${FIX}/work" config gpg.program "${FIX}/fake-gpg"

  verify v99.0.2
  [ "$status" -eq 1 ]
  refute_line_prefix "OK: "
}

# ---------------------------------------------------------------------------
# FND-0020: a corrupt trusted-signers.asc is reported, exit 1
# ---------------------------------------------------------------------------

@test "FND-0020: a corrupt .asc on origin/main fails with exit 1 and the import error" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  echo "this is not a key" > "${FIX}/corrupt.asc"
  publish_asc "${FIX}/corrupt.asc"
  make_work
  pgp_tag v99.0.3 keyA

  verify v99.0.3
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERROR: could not import origin/main:.github/trusted-signers.asc into the temporary keyring"* ]]
  refute_line_prefix "OK: "
}

# ---------------------------------------------------------------------------
# FND-0024: INT and TERM exit 130/143 and remove the temp dirs
# ---------------------------------------------------------------------------

signal_run() {
  mkdir -p "${FIX}/fakebin" "${FIX}/sigtmp"
  rm -f "${FIX}/fetching"
  REAL_GIT=$(command -v git)
  cat > "${FIX}/fakebin/git" <<FAKE
#!/bin/sh
for a in "\$@"; do
  if [ "\$a" = fetch ]; then
    echo \$\$ > "${FIX}/fetching.tmp"
    mv "${FIX}/fetching.tmp" "${FIX}/fetching"
    exec sleep 30
  fi
done
exec "${REAL_GIT}" "\$@"
FAKE
  chmod +x "${FIX}/fakebin/git"
  cat > "${FIX}/runner.sh" <<'RUN'
set -m
sig=$1
scripts/verify-tag.sh "$2" >"$3/out" 2>&1 &
pid=$!
i=0
while [ ! -f "$3/fetching" ]; do
  i=$((i + 1))
  [ "$i" -le 200 ] || { kill -KILL "$pid" 2>/dev/null; exit 99; }
  sleep 0.05
done
kill -"$sig" "$pid"
kill -KILL "$(cat "$3/fetching")" 2>/dev/null
wait "$pid"
exit $?
RUN
  cd "${FIX}/work"
  run env TMPDIR="${FIX}/sigtmp" PATH="${FIX}/fakebin:${PATH}" \
    bash "${FIX}/runner.sh" "$1" v99.0.1 "${FIX}"
}

@test "FND-0024: SIGINT during the fetch exits 130 and leaves no temp dir" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA

  signal_run INT
  [ "$status" -eq 130 ]
  [ -z "$(ls -A "${FIX}/sigtmp")" ]
  refute_line_prefix "OK: "
}

@test "FND-0024: SIGTERM during the fetch exits 143 and leaves no temp dir" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA

  signal_run TERM
  [ "$status" -eq 143 ]
  [ -z "$(ls -A "${FIX}/sigtmp")" ]
  refute_line_prefix "OK: "
}

# ---------------------------------------------------------------------------
# FND-0023: cwd semantics and .git/config untouched
# ---------------------------------------------------------------------------

@test "FND-0023: run from outside any repo, the tag is 'not found locally' (exit 1)" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.1 keyA
  mkdir -p "${FIX}/norepo"
  export GIT_CEILING_DIRECTORIES="${FIX}"

  cd "${FIX}/norepo"
  run "${FIX}/work/scripts/verify-tag.sh" v99.0.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"tag v99.0.1 not found locally"* ]]
}

@test "FND-0023: run from another repo, that repo's tag is verified against this repo's origin/main" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  git init -q -b main "${FIX}/other"
  git -C "${FIX}/other" commit -q --allow-empty -m other
  fpr=$(cat "${FIX}/keyA.fpr")
  git -C "${FIX}/other" -c gpg.format=openpgp -c user.signingkey="${fpr}" \
    tag -s -m v99.0.3 v99.0.3 2>"${FIX}/tag.err" \
    || skip "cannot create PGP-signed tags here: $(cat "${FIX}/tag.err")"

  cd "${FIX}/other"
  run "${FIX}/work/scripts/verify-tag.sh" v99.0.3
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: v99.0.3 is signed by a key in .github/trusted-signers.asc"* ]]
}

@test "FND-0023: a failed verification exits 1 and .git/config is left unchanged" {
  need_pgp
  new_pgp_key keyA a@example.invalid
  new_pgp_key keyB b@example.invalid
  make_fixture
  publish_asc "${FIX}/keyA.asc"
  make_work
  pgp_tag v99.0.2 keyB
  cp "${FIX}/work/.git/config" "${FIX}/config.before"

  verify v99.0.2
  [ "$status" -eq 1 ]
  cmp "${FIX}/config.before" "${FIX}/work/.git/config"
}
