#!/bin/sh
# tests/acceptance/static.sh — frozen acceptance checks (no containers).
#
# Each check prints "PASS <id> <summary>" or "FAIL <id> <summary>" plus
# the evidence. The script exits 1 if any check fails. It never skips:
# a missing tool is a FAIL, not a pass.
#
# Usage: sh tests/acceptance/static.sh            (from the repo root)
#        PYTHON=/path/to/python sh tests/acceptance/static.sh
set -u

# shellcheck disable=SC1007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "${ROOT}" || exit 1

_failed=0
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; _failed=1; }

# ---------------------------------------------------------------------------
# Helper: print "<input_name>=<default>" for every input in action.yml
# that declares a default. Values are single-quoted in action.yml; ''
# inside a single-quoted YAML scalar is a literal '.
# ---------------------------------------------------------------------------
action_defaults() {
  awk '
    /^inputs:/                { in_inputs = 1; next }
    /^[^ ]/                   { in_inputs = 0 }
    in_inputs && /^  [a-z_]+:[ ]*$/ { name = $1; sub(":", "", name); next }
    in_inputs && /^    default:/ {
      v = $0
      sub(/^    default:[ ]*/, "", v)
      if (v ~ /^\x27.*\x27$/) { v = substr(v, 2, length(v) - 2); gsub(/\x27\x27/, "\x27", v) }
      print name "=" v
    }
  ' action.yml
}

# S1 — action.yml must be valid YAML (v2.11.14 shipped an unparseable one).
PY=${PYTHON:-python3}
if "${PY}" -c 'import yaml' >/dev/null 2>&1; then
  if _err=$("${PY}" -c 'import sys,yaml; yaml.safe_load(open("action.yml"))' 2>&1); then
    pass "S1 action.yml parses as YAML"
  else
    fail "S1 action.yml is not valid YAML: ${_err}"
  fi
else
  fail "S1 no YAML parser: install PyYAML (see 01-preflight.md) or set PYTHON=<python with yaml>"
fi

# S2 — for every input that declares a default in action.yml,
#      entrypoint.sh has a ': "${INPUT_X:=<same value>}"' fallback.
#      GitHub always injects the action.yml default; local runs, smoke
#      and integration tests do not. Any difference means tests and real
#      users run different configurations (this is how #334 hid).
_defaults=$(action_defaults)
_s2_bad=""
for _kv in ${_defaults}; do
  _name=${_kv%%=*}
  _ay=${_kv#*=}
  _var=$(printf '%s' "${_name}" | tr "[:lower:]" "[:upper:]")
  _line=$(grep -E "^: \"\\\$\{INPUT_${_var}:=" entrypoint.sh | head -1)
  if [ -z "${_line}" ]; then
    _s2_bad="${_s2_bad} ${_name}(no fallback in entrypoint.sh)"
    continue
  fi
  # shellcheck disable=SC2016
  _fb=$(printf '%s' "${_line}" | sed -n 's/^: "\${INPUT_[A-Z_]*:=\([^}]*\)}".*/\1/p')
  if [ "${_fb}" != "${_ay}" ]; then
    _s2_bad="${_s2_bad} ${_name}(entrypoint='${_fb}',action.yml='${_ay}')"
  fi
done
if [ -z "${_s2_bad}" ]; then
  pass "S2 entrypoint.sh fallbacks match action.yml defaults"
else
  fail "S2 entrypoint.sh fallbacks differ from action.yml:${_s2_bad}"
fi

# S3 — business rule: net_max_retries defaults to 1 (0 hangs lftp on
#      'mirror -R local/ /', see issue #334).
_nmr=$(printf '%s\n' "${_defaults}" | sed -n 's/^net_max_retries=//p')
if [ "${_nmr}" = "1" ]; then
  pass "S3a action.yml net_max_retries default is 1"
else
  fail "S3a action.yml net_max_retries default is '${_nmr}', expected '1'"
fi
# S3b — business rule: net_persist_retries defaults to 0 (lftp's own
#       default). Any other value makes lftp retry a '530 Login
#       incorrect' and replace it with 'max-retries exceeded', so the
#       user never sees why the login failed (issue #330). The action's
#       own max_retries loop still retries transient errors.
_npr=$(printf '%s\n' "${_defaults}" | sed -n 's/^net_persist_retries=//p')
if [ "${_npr}" = "0" ]; then
  pass "S3b action.yml net_persist_retries default is 0"
else
  fail "S3b action.yml net_persist_retries default is '${_npr}', expected '0'"
fi

# S4 — removed surface: upload_log_on_failure, exclude_delete and the
#      log_file output must be gone from the action contract, the code
#      and the user-facing docs (CHANGELOG.md may mention them).
_s4=$(grep -nE 'upload_log_on_failure|UPLOAD_LOG_ON_FAILURE|exclude_delete|EXCLUDE_DELETE|upload_log_artifact|log_file' \
        action.yml entrypoint.sh lib.sh README.md 2>/dev/null)
if [ -z "${_s4}" ]; then
  pass "S4 upload_log_on_failure / exclude_delete / log_file removed"
else
  fail "S4 removed features still referenced:"
  printf '%s\n' "${_s4}" | sed 's/^/     /' | head -40
fi

# S5 — Dockerfiles: no apk revision pins (pkg=X.Y.Z-rN breaks every
#      published tag when Alpine rotates the package), and the action
#      image does not install curl.
_s5=$(grep -nE '[a-z0-9.+_-]+=[0-9][^ ]*-r[0-9]+' \
        Dockerfile tests/Dockerfile.smoke tests/integration/Dockerfile.test-server 2>/dev/null \
        | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#')
if [ -z "${_s5}" ]; then
  pass "S5a no apk '-rN' revision pins in Dockerfiles"
else
  fail "S5a apk revision pins found:"
  printf '%s\n' "${_s5}" | sed 's/^/     /'
fi
if grep -vE '^[[:space:]]*#' Dockerfile | grep -qw curl; then
  fail "S5b Dockerfile still installs curl"
else
  pass "S5b Dockerfile does not install curl"
fi

# S6 — dead code removed: no-op lock shims and the one-shot backfill
#      script.
_s6=$(grep -rnE 'build_lock_acquire_script|build_lock_release_script|run_lftp_lock_release' \
        --include='*.sh' --include='*.bats' --include='*.yml' --include='Makefile' . 2>/dev/null \
        | grep -v '^./tests/acceptance/')
if [ -z "${_s6}" ] && [ ! -e scripts/backfill-releases.sh ]; then
  pass "S6 dead lock shims and scripts/backfill-releases.sh removed"
else
  fail "S6 dead code still present:"
  [ -e scripts/backfill-releases.sh ] && printf '     scripts/backfill-releases.sh exists\n'
  printf '%s\n' "${_s6}" | sed 's/^/     /' | head -20
fi

# S7 — action.yml is the Marketplace contract: descriptions must not
#      carry internal version history like "v2.11.14 (#330): ...".
_s7=$(grep -nE 'v[0-9]+\.[0-9]+(\.[0-9]+)?[^a-z]{0,3}\(#[0-9]+\)|\(#[0-9]+\)' action.yml)
if [ -z "${_s7}" ]; then
  pass "S7 action.yml descriptions carry no version/issue history"
else
  fail "S7 action.yml descriptions reference versions/issues:"
  printf '%s\n' "${_s7}" | cut -c1-140 | sed 's/^/     /'
fi

# S8 — the e2e workflow exists and drives the action through action.yml.
if [ -f .github/workflows/e2e.yml ] && grep -qE '^[[:space:]]+uses:[[:space:]]+\./[[:space:]]*$' .github/workflows/e2e.yml; then
  pass "S8 .github/workflows/e2e.yml runs the action with 'uses: ./'"
else
  fail "S8 .github/workflows/e2e.yml missing or does not contain 'uses: ./'"
fi

# S9 — acceptance suite is wired into make and CI.
if grep -qE '^acceptance:' Makefile && grep -q 'tests/acceptance' .github/workflows/ci.yml; then
  pass "S9 acceptance suite wired into Makefile and ci.yml"
else
  fail "S9 'make acceptance' target or ci.yml wiring missing"
fi

# S10 — tests/contract.sh must define ok()/fail() before first use.
#       On main it calls them at line ~63 but defines them at ~77, so
#       a broken action.yml prints "fail: command not found" and the
#       script still exits 0 (the #334 YAML guard never fired).
_def=$(grep -nE '^fail\(\)' tests/contract.sh | head -1 | cut -d: -f1)
_use=$(grep -nE '^[[:space:]]+(fail|ok) ' tests/contract.sh | head -1 | cut -d: -f1)
if [ -n "${_def}" ] && [ -n "${_use}" ] && [ "${_def}" -lt "${_use}" ]; then
  pass "S10 tests/contract.sh defines fail()/ok() before first use"
else
  fail "S10 tests/contract.sh uses fail/ok (line ${_use:-?}) before defining them (line ${_def:-?})"
fi

# S11 — ROADMAP.md was removed (#238): no file outside CHANGELOG.md
#       may still link to it.
_s11=$(grep -rn 'ROADMAP' --exclude-dir=.git --exclude=CHANGELOG.md . 2>/dev/null \
        | grep -v '^./tests/acceptance/static.sh:')
if [ -z "${_s11}" ]; then
  pass "S11 no reference to the removed ROADMAP.md"
else
  fail "S11 ROADMAP.md is gone but still referenced:"
  printf '%s\n' "${_s11}" | cut -c1-140 | sed 's/^/     /'
fi

# S12 — AGENTS.md states what the Dockerfile installs: the same lftp
#       pin, no curl in the "Stack" row or section (S5b), and any
#       quoted base digest is a prefix of the one on Dockerfile line 1,
#       and the "Alpine X.Y" in the Stack and Image base rows is the
#       major.minor of the Dockerfile:1 tag (FROM alpine:<tag>@sha256:<d>).
_lftp_pin=$(grep -oE 'lftp~[0-9.]+' Dockerfile | head -n 1)
_tag=$(sed -n '1s/^FROM alpine:\([^@[:space:]]*\).*/\1/p' Dockerfile)
_digest=$(sed -n '1s/^FROM alpine[^@[:space:]]*@sha256:\([0-9a-f]*\).*/\1/p' Dockerfile)
_tag_mm=$(printf '%s\n' "${_tag}" | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
_stack=$(awk '/^\| Stack \|/ { print } /^## / { s = ($0 == "## Stack") } s' AGENTS.md)
_s12=""
for _row in 'Stack' 'Image base'; do
  _mm=$(grep -E "^\| ${_row} \|" AGENTS.md | head -n 1 \
        | grep -oE 'Alpine [0-9]+\.[0-9]+' | head -n 1 | sed 's/^Alpine //')
  if [ -z "${_tag_mm}" ] || [ "${_mm}" != "${_tag_mm}" ]; then
    _s12="${_s12} alpine(AGENTS.md '${_row}' says ${_mm:-?}, Dockerfile tag '${_tag:-?}')"
  fi
done
if [ -z "${_lftp_pin}" ] || ! grep -qF "${_lftp_pin}" AGENTS.md; then
  _s12="${_s12} lftp(Dockerfile pins '${_lftp_pin:-?}', AGENTS.md does not say it)"
fi
if printf '%s\n' "${_stack}" | grep -qiw curl; then
  _s12="${_s12} curl(AGENTS.md Stack lists curl)"
fi
while read -r _d; do
  case "${_digest}" in
    "${_d}"*) ;;
    *) _s12="${_s12} digest(AGENTS.md ${_d} is not Dockerfile ${_digest:-?})" ;;
  esac
done <<EOF
$(grep -oE 'alpine(:[^@ ]*)?@sha256:[0-9a-f]+' AGENTS.md | sed 's/.*://')
EOF
if [ -z "${_s12}" ]; then
  pass "S12 AGENTS.md stack matches the Dockerfile"
else
  fail "S12 AGENTS.md stack differs from the Dockerfile:${_s12}"
fi

# S13 — the test images are built on the same Alpine tag and digest as
#       the action image, so the tests run the OpenSSL / busybox users
#       get. Each FROM is alpine:<tag>@sha256:<digest>; a missing tag or
#       digest fails. Dependabot bumps all three in one grouped PR
#       (.github/dependabot.yml, group dockerfile-base).
_s13=""
[ -n "${_tag}" ] && [ -n "${_digest}" ] \
  || _s13="${_s13} Dockerfile(${_tag:-?}@${_digest:-?})"
for _f in tests/integration/Dockerfile.test-server tests/Dockerfile.smoke; do
  _from=$(grep -E '^FROM alpine' "${_f}" | head -n 1)
  _t13=$(printf '%s\n' "${_from}" | sed -n 's/^FROM alpine:\([^@[:space:]]*\).*/\1/p')
  _d13=$(printf '%s\n' "${_from}" | sed -n 's/^FROM alpine[^@[:space:]]*@sha256:\([0-9a-f]*\).*/\1/p')
  [ -n "${_t13}" ] && [ -n "${_d13}" ] \
    && [ "${_t13}" = "${_tag}" ] && [ "${_d13}" = "${_digest}" ] \
    || _s13="${_s13} ${_f}(${_t13:-?}@${_d13:-?})"
done
if [ -z "${_s13}" ]; then
  pass "S13 test Dockerfiles use the Dockerfile:1 Alpine tag and digest"
else
  fail "S13 not on the Dockerfile:1 alpine:${_tag:-?}@${_digest:-?}:${_s13}"
fi

# S14 — no workflow uses the GitHub Actions cache. A cache entry is
#       scoped to the ref that wrote it, and a tag or branch run reads
#       only its own ref and the default branch. The release build
#       wrote one entry set per tag and no later run could read it, so
#       every release missed the cache and left ~6 MB of entries
#       behind. The build installs two apk packages in about a second;
#       there is nothing to cache. See AGENTS.md design decision 6.
_s14=$(grep -nE 'type=gha|cache-(from|to):|actions/cache[@/]' \
    .github/workflows/*.yml | grep -vE '^[^:]*:[0-9]+:[[:space:]]*#')
if [ -z "${_s14}" ]; then
  pass "S14 no workflow reads or writes the GitHub Actions cache"
else
  fail "S14 workflows use the GitHub Actions cache:"
  printf '%s\n' "${_s14}" | sed 's/^/  /'
fi

# S15 — release.yml validate-tag-input (FND-0025, FND-0026). The
#       workflow_dispatch `version` input is attacker-controlled text.
#       (a) the validator's run block holds no `${{ }}` expression
#           (a template expression in a shell comment is rendered
#           before bash runs, so a newline in the input injects script
#           lines ahead of the regex check);
#       (b) the raw `github.event.inputs.version` is read only by the
#           workflow concurrency group and the validator's RAW env;
#           every other consumer uses the validated job output;
#       (c) the validator rejects a multi-line value (grep anchors per
#           line, so 'v9.9.9<LF>x' used to pass) and still accepts a
#           plain tag.
#       RELEASE_YML overrides the file under test (used to prove the
#       check fails on the pre-fix workflow).
_rel=${RELEASE_YML:-.github/workflows/release.yml}
_s15=""
_tmp15=$(mktemp -d) || _tmp15=""
if [ -z "${_tmp15}" ] || [ ! -r "${_rel}" ] || ! command -v bash >/dev/null 2>&1; then
  _s15="${_s15} setup(need mktemp, bash and a readable ${_rel})"
else
  awk '
    /^      - name: Validate tag shape/ { step = 1; next }
    step && /^        run: \|/            { cap = 1; next }
    cap && /^          /                 { sub(/^          /, ""); print; next }
    cap && /^[[:space:]]*$/              { print ""; next }
    cap                                  { exit }
  ' "${_rel}" > "${_tmp15}/validator.sh"
  if [ ! -s "${_tmp15}/validator.sh" ]; then
    _s15="${_s15} (a)(validate-tag-input run block not found)"
  else
    # shellcheck disable=SC2016
    if grep -qF '${{' "${_tmp15}/validator.sh"; then
      _s15="${_s15} (a)(validator run block contains a template expression)"
    fi
    # (c) run the extracted block the way Actions does (bash).
    : > "${_tmp15}/out"
    _ml=$(printf 'v9.9.9\nx')
    if RAW="${_ml}" GITHUB_OUTPUT="${_tmp15}/out" bash "${_tmp15}/validator.sh" >/dev/null 2>&1 \
        || [ -s "${_tmp15}/out" ]; then
      _s15="${_s15} (c)(two-line value was accepted)"
    fi
    : > "${_tmp15}/out"
    if ! RAW="v1.2.3-rc.1" GITHUB_OUTPUT="${_tmp15}/out" bash "${_tmp15}/validator.sh" >/dev/null 2>&1 \
        || [ "$(cat "${_tmp15}/out")" != "TAG=v1.2.3-rc.1" ]; then
      _s15="${_s15} (c)(valid tag v1.2.3-rc.1 was not accepted)"
    fi
  fi
  rm -rf "${_tmp15}"
  # (b)
  _raw15=$(grep -n 'github\.event\.inputs\.version' "${_rel}" \
      | grep -vE '^[0-9]+:[[:space:]]*#' \
      | grep -vE '^[0-9]+:[[:space:]]*group: release-\$\{\{ github\.event\.inputs\.version \|\| github\.ref_name \}\}[[:space:]]*$' \
      | grep -vE '^[0-9]+:[[:space:]]*RAW: \$\{\{ github\.event\.inputs\.version \|\| github\.ref_name \}\}[[:space:]]*$')
  if [ -n "${_raw15}" ]; then
    _s15="${_s15} (b)(raw input still read:$(printf '%s' "${_raw15}" | tr '\n' ' '))"
  fi
fi
if [ -z "${_s15}" ]; then
  pass "S15 release.yml validator is injection-safe and consumers use its output"
else
  fail "S15 release.yml tag-input handling:${_s15}"
fi

# S16 — release.yml binds the signed tag to the built commit (FND-0027).
#       verify-tag-reachability and verify-tag-signature fetch the mutable
#       tag separately, so the commit build checks out (tag_commit) could
#       differ from the commit of the tag object whose signature was
#       verified. The first step of `build` ("bind-commit") must fail
#       unless both values are 40 lowercase hex characters and equal.
#       (a) the bind-commit run block is extracted and run under bash
#           with equal SHAs (exit 0) and with every bad pair (non-zero);
#       (b) the wiring: bind-commit is steps[0] of build, takes its two
#           values from the two verify jobs' outputs, build needs both
#           jobs, verify-tag-signature exports verified_commit from the
#           step that runs `git verify-tag` and `git rev-parse` on the
#           same ref, and the run block holds no `${{ }}` expression.
#       RELEASE_YML overrides the file under test (used to prove the
#       check fails on the pre-fix workflow).
_s16=""
_tmp16=$(mktemp -d) || _tmp16=""
if [ -z "${_tmp16}" ] || [ ! -r "${_rel}" ] || ! command -v bash >/dev/null 2>&1; then
  _s16="${_s16} setup(need mktemp, bash and a readable ${_rel})"
else
  s16_run() { # $1=VERIFIED_COMMIT $2=TAG_COMMIT
    VERIFIED_COMMIT="$1" TAG_COMMIT="$2" bash "${_tmp16}/bind.sh" >/dev/null 2>&1
  }
  s16_bad() { # $1=label $2=VERIFIED_COMMIT $3=TAG_COMMIT
    if s16_run "$2" "$3"; then
      _s16="${_s16} (a)($1 was accepted)"
    fi
  }
  awk '
    /^      - name: Fail if the verified tag commit differs from tag_commit/ { step = 1; next }
    step && /^        run: \|/            { cap = 1; next }
    cap && /^          /                 { sub(/^          /, ""); print; next }
    cap && /^[[:space:]]*$/              { print ""; next }
    cap                                  { exit }
  ' "${_rel}" > "${_tmp16}/bind.sh"
  if [ ! -s "${_tmp16}/bind.sh" ]; then
    _s16="${_s16} (a)(bind-commit run block not found)"
  else
    # shellcheck disable=SC2016
    if grep -qF '${{' "${_tmp16}/bind.sh"; then
      _s16="${_s16} (b)(bind-commit run block contains a template expression)"
    fi
    _a=$(printf 'a%.0s' $(seq 1 40))
    _b=$(printf 'b%.0s' $(seq 1 40))
    _up=$(printf 'A%.0s' $(seq 1 40))
    _39=$(printf 'a%.0s' $(seq 1 39))
    _41=$(printf 'a%.0s' $(seq 1 41))
    _nl=$(printf '%s\n%s' "${_a}" "${_b}")
    if ! s16_run "${_a}" "${_a}"; then
      _s16="${_s16} (a)(equal valid SHAs were rejected)"
    fi
    s16_bad "different valid SHAs" "${_a}" "${_b}"
    s16_bad "both empty" "" ""
    s16_bad "empty verified_commit" "" "${_a}"
    s16_bad "empty tag_commit" "${_a}" ""
    s16_bad "uppercase hex" "${_up}" "${_up}"
    s16_bad "39 characters" "${_39}" "${_39}"
    s16_bad "41 characters" "${_41}" "${_41}"
    s16_bad "41 characters (tag_commit only)" "${_a}" "${_41}"
    s16_bad "SHA plus newline plus second SHA" "${_nl}" "${_nl}"
    s16_bad "multi-line verified_commit, single tag_commit" "${_nl}" "${_a}"
  fi
  rm -rf "${_tmp16}"
  # (b) wiring, parsed as YAML.
  if "${PY}" -c 'import yaml' >/dev/null 2>&1; then
    _w16=$("${PY}" -I - "${_rel}" <<'PYEOF'
import re, sys, yaml

doc = yaml.safe_load(open(sys.argv[1]))
jobs = doc.get("jobs") or {}
bad = []
build = jobs.get("build") or {}
sig = jobs.get("verify-tag-signature") or {}

steps = build.get("steps") or []
first = steps[0] if steps else {}
if first.get("id") != "bind-commit":
    bad.append("build steps[0] is not bind-commit (id=%r)" % first.get("id"))
if first.get("name") != "Fail if the verified tag commit differs from tag_commit":
    bad.append("bind-commit step name differs (%r)" % first.get("name"))
env = first.get("env") or {}
if env.get("VERIFIED_COMMIT") != "${{ needs.verify-tag-signature.outputs.verified_commit }}":
    bad.append("bind-commit VERIFIED_COMMIT env is %r" % env.get("VERIFIED_COMMIT"))
if env.get("TAG_COMMIT") != "${{ needs.verify-tag-reachability.outputs.tag_commit }}":
    bad.append("bind-commit TAG_COMMIT env is %r" % env.get("TAG_COMMIT"))
if "${{" in (first.get("run") or ""):
    bad.append("bind-commit run block contains a template expression")

needs = build.get("needs") or []
if isinstance(needs, str):
    needs = [needs]
for j in ("verify-tag-signature", "verify-tag-reachability"):
    if j not in needs:
        bad.append("build.needs lacks %s" % j)

out = (sig.get("outputs") or {}).get("verified_commit")
if out != "${{ steps.verify.outputs.VERIFIED_COMMIT }}":
    bad.append("verify-tag-signature outputs.verified_commit is %r" % out)

vsteps = [s for s in (sig.get("steps") or []) if s.get("id") == "verify"]
if len(vsteps) != 1:
    bad.append("verify-tag-signature has %d steps with id verify" % len(vsteps))
else:
    run = vsteps[0].get("run") or ""
    if "git verify-tag" not in run:
        bad.append("verify step lacks git verify-tag")
    if 'git rev-parse "refs/tags/${TAG}^{commit}"' not in run:
        bad.append("verify step lacks git rev-parse of refs/tags/${TAG}^{commit}")
    if not re.search(r'VERIFIED_COMMIT=.*>>\s*"?\$GITHUB_OUTPUT"?', run):
        bad.append("verify step does not write VERIFIED_COMMIT to GITHUB_OUTPUT")
print("; ".join(bad))
PYEOF
    ) || _w16="could not parse ${_rel} as YAML"
    if [ -n "${_w16}" ]; then
      _s16="${_s16} (b)(${_w16})"
    fi
  else
    _s16="${_s16} (b)(no YAML parser: install PyYAML or set PYTHON)"
  fi
fi
if [ -z "${_s16}" ]; then
  pass "S16 release.yml build refuses a tag commit that differs from the verified one"
else
  fail "S16 release.yml tag-commit binding:${_s16}"
fi

# S17 — release.yml binds the tag object's own name to the ref (FND-0087).
#       `git verify-tag` checks the signature only, so an old signed tag
#       object re-pushed as refs/tags/<new> passed the `verify` step. The
#       step must now read the object's `tag` header (header block only)
#       and fail unless it equals ${TAG}.
#       (a) the verify run block is extracted and run under
#           `bash -c 'set -euo pipefail'` semantics with a `git` shim on
#           PATH (verify-tag succeeds, cat-file tag prints a crafted
#           object): a matching name passes and writes VERIFIED_COMMIT;
#           a different name, an empty name, a body line "tag <TAG>"
#           under a different header name, and a failing cat-file all
#           exit non-zero and write nothing;
#       (b) the cat-file/sed line is exactly
#           `sed -n '1,/^$/s/^tag //p'` (no `q`, so pipefail cannot
#           SIGPIPE cat-file) and sits after `git verify-tag` and before
#           the VERIFIED_COMMIT line.
#       RELEASE_YML overrides the file under test.
_s17=""
_tmp17=$(mktemp -d) || _tmp17=""
if [ -z "${_tmp17}" ] || [ ! -r "${_rel}" ] || ! command -v bash >/dev/null 2>&1; then
  _s17="${_s17} setup(need mktemp, bash and a readable ${_rel})"
else
  mkdir "${_tmp17}/bin" "${_tmp17}/rt"
  # git shim: fetch/show/config succeed; cat-file -t prints 'tag';
  # verify-tag prints GOODSIG + VALIDSIG matching the gpg shim;
  # cat-file tag prints $S17_OBJ (with PGP armour appended so detection passes,
  # or fails on the second call when S17_CATFILE_FAIL is set); rev-parse prints a fixed SHA.
  cat > "${_tmp17}/bin/git" <<'GITEOF'
#!/bin/sh
case "$1" in
  fetch|config) exit 0 ;;
  show) echo "-----BEGIN PGP PUBLIC KEY BLOCK-----"; exit 0 ;;
  verify-tag)
    printf '[GNUPG:] GOODSIG 0000000000000000 Test\n[GNUPG:] VALIDSIG AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA 2026-01-01 0 0 4 0 1 8 00 AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n' >&2
    exit 0
    ;;
  cat-file)
    if [ "$2" = "-t" ]; then
      echo "tag"
      exit 0
    fi
    if [ -n "${S17_CATFILE_FAIL:-}" ] && [ -f "${S17_SEEN}" ]; then
      exit 128
    fi
    : > "${S17_SEEN}"
    printf '%s\n-----BEGIN PGP SIGNATURE-----\nfake\n-----END PGP SIGNATURE-----\n' "${S17_OBJ}"
    ;;
  rev-parse) echo "0123456789abcdef0123456789abcdef01234567" ;;
  *) echo "git shim: unexpected: $*" >&2; exit 99 ;;
esac
GITEOF
  cat > "${_tmp17}/bin/gpg" <<'GPGEOF'
#!/bin/sh
case "$*" in
  *--list-keys*)
    printf 'pub:u:3072:1:0000000000000000:0:::\nfpr:::::::::AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA:\n'
    ;;
esac
exit 0
GPGEOF
  chmod +x "${_tmp17}/bin/git" "${_tmp17}/bin/gpg"
  awk '
    /^      - name: Verify tag signature/ { step = 1; next }
    step && /^        run: \|/            { cap = 1; next }
    cap && /^          /                 { sub(/^          /, ""); print; next }
    cap && /^[[:space:]]*$/              { print ""; next }
    cap                                  { exit }
  ' "${_rel}" > "${_tmp17}/verify.sh"
  if [ ! -s "${_tmp17}/verify.sh" ]; then
    _s17="${_s17} (a)(verify run block not found)"
  else
    # s17_run LABEL EXPECT(pass|fail) TAG OBJECT [catfile-fail] [pattern]
    s17_run() {
      : > "${_tmp17}/out"
      rm -rf "${_tmp17}/rt" "${_tmp17}/seen"
      mkdir -p "${_tmp17}/rt"
      S17_OBJ="$4" S17_CATFILE_FAIL="${5:-}" S17_SEEN="${_tmp17}/seen" TAG="$3" \
        RUNNER_TEMP="${_tmp17}/rt" GITHUB_OUTPUT="${_tmp17}/out" PATH="${_tmp17}/bin:${PATH}" \
        bash -c 'set -euo pipefail; . "$1"' _ "${_tmp17}/verify.sh" \
        > "${_tmp17}/log" 2>&1
      _rc=$?
      if [ "$2" = pass ]; then
        if [ "${_rc}" -ne 0 ]; then
          _s17="${_s17} (a)($1: rejected, rc=${_rc})"
        elif ! grep -qx 'VERIFIED_COMMIT=0123456789abcdef0123456789abcdef01234567' "${_tmp17}/out"; then
          _s17="${_s17} (a)($1: VERIFIED_COMMIT not written)"
        fi
      else
        if [ "${_rc}" -eq 0 ]; then
          _s17="${_s17} (a)($1: accepted)"
        fi
        if [ -s "${_tmp17}/out" ]; then
          _s17="${_s17} (a)($1: wrote GITHUB_OUTPUT)"
        fi
        if [ -n "${6:-}" ] && ! grep -qF "$6" "${_tmp17}/log"; then
          _s17="${_s17} (a)($1: missing message ${6})"
        fi
      fi
    }
    s17_obj() { # $1=header tag name, $2=message body
      printf 'object 0123456789abcdef0123456789abcdef01234567\ntype commit\ntag %s\ntagger t <t@example.invalid> 1 +0000\n\n%s\n' "$1" "$2"
    }
    _o_match=$(s17_obj v9.9.9 "release")
    _o_other=$(s17_obj v1.0.0 "release")
    _o_body=$(s17_obj v1.0.0 "tag v9.9.9")
    _o_none='object 0123456789abcdef0123456789abcdef01234567
type commit
tagger t <t@example.invalid> 1 +0000

release'
    s17_run "matching name" pass v9.9.9 "${_o_match}"
    s17_run "different name" fail v9.9.9 "${_o_other}" "" "::error::tag object is named 'v1.0.0' but was pushed as refs/tags/v9.9.9"
    s17_run "empty name (no tag header)" fail v9.9.9 "${_o_none}" "" "::error::refs/tags/v9.9.9 has no tag header"
    s17_run "body line 'tag <TAG>' with another header name" fail v9.9.9 "${_o_body}" "" "::error::tag object is named 'v1.0.0'"
    s17_run "cat-file failing" fail v9.9.9 "${_o_match}" 1
    # (b) static shape and order, on the extracted block.
    _l_sed=$(grep -n "git cat-file tag \"refs/tags/\${TAG}\" | sed -n '1,/^\$/s/^tag //p'" "${_tmp17}/verify.sh" | cut -d: -f1)
    _l_ver=$(grep -n 'git verify-tag ' "${_tmp17}/verify.sh" | head -n1 | cut -d: -f1)
    _l_out=$(grep -n '^  *VERIFIED_COMMIT=' "${_tmp17}/verify.sh" | head -n1 | cut -d: -f1)
    case "${_l_sed}" in
      ''|*[!0-9]*) _s17="${_s17} (b)(exact cat-file | sed -n '1,/^\$/s/^tag //p' line not found exactly once)" ;;
      *)
        if [ -z "${_l_ver}" ] || [ -z "${_l_out}" ] \
           || [ "${_l_sed}" -le "${_l_ver}" ] || [ "${_l_sed}" -ge "${_l_out}" ]; then
          _s17="${_s17} (b)(tag-name check is not between git verify-tag (${_l_ver:-?}) and VERIFIED_COMMIT (${_l_out:-?}): line ${_l_sed})"
        fi
        ;;
    esac
    if grep -nE "sed -n '1,/\^\\\$/[^']*q" "${_tmp17}/verify.sh" >/dev/null; then
      _s17="${_s17} (b)(sed range uses q)"
    fi
  fi
fi
rm -rf "${_tmp17}"
if [ -z "${_s17}" ]; then
  pass "S17 release.yml verify step requires the tag object name to equal the ref"
else
  fail "S17 release.yml tag-name binding:${_s17}"
fi

# S18 — release.yml publishes the public tags last (FND-0029, FND-0037).
#       The build pushes the image by digest, untagged. Smoke, SBOM,
#       cosign and attest use <image>@<digest>; only the final step
#       (`publish-tags`) creates the public tags from that digest,
#       version tags before :latest, never :latest for a pre-release.
#       (a) step order and wiring in the `build` job, parsed as YAML:
#           no step before publish-tags pushes a tag; publish-tags comes
#           after smoke, SBOM, cosign and both attest steps and is the
#           only `imagetools create`; digest directly follows build;
#           build has no `tags:`/`push:` and an `outputs:` with
#           push-by-digest/name-canonical/push and name= image_names;
#           every consumer reads steps.digest.outputs.digest as @D, only
#           the digest step reads steps.build.outputs.digest, and smoke
#           and SBOM no longer use the version tag;
#       (b) the digest regex and the per-tag digest comparison are in
#           the run blocks, which hold no `${{`;
#       (c) the digest step run under `bash -c 'set -euo pipefail'`:
#           a valid digest passes and writes digest=; empty, short,
#           uppercase and multi-line values fail and write nothing;
#       (d) the publish-tags block run with a fake `docker` and `jq` on
#           PATH (a tiny sed-based jq shim, with a NOTE, if jq is not
#           installed): digest match, mismatch, empty digest, empty
#           DIGEST and the pre-release cases;
#       (e) the meta step run with a fake env: stable and rc versions
#           give the right pre_release, all_tags and image_names.
#       RELEASE_YML overrides the file under test.
_s18=""
_tmp18=$(mktemp -d) || _tmp18=""
if [ -z "${_tmp18}" ] || [ ! -r "${_rel}" ] || ! command -v bash >/dev/null 2>&1; then
  _s18="${_s18} setup(need mktemp, bash and a readable ${_rel})"
else
  # (a) wiring, parsed as YAML.
  if "${PY}" -c 'import yaml' >/dev/null 2>&1; then
    _w18=$("${PY}" -I - "${_rel}" <<'PYEOF'
import re, sys, yaml

path = sys.argv[1]
doc = yaml.safe_load(open(path))
steps = ((doc.get("jobs") or {}).get("build") or {}).get("steps") or []
bad = []
DIG = "${{ steps.digest.outputs.digest }}"
IMG = "${{ steps.meta.outputs.image }}@" + DIG

def idx(pred):
    return [i for i, s in enumerate(steps) if pred(s)]

def blob(s):
    parts = [str(s.get("run") or "")]
    parts += [str(v) for v in (s.get("env") or {}).values()]
    parts += [str(v) for v in (s.get("with") or {}).values()]
    return "\n".join(parts)

def one(label, found):
    if len(found) != 1:
        bad.append("%s: expected 1 step, found %d" % (label, len(found)))
        return None
    return found[0]

build = one("build", idx(lambda s: s.get("id") == "build"))
digest = one("digest", idx(lambda s: s.get("id") == "digest"))
smoke = one("smoke", idx(lambda s: s.get("name") == "Smoke test the just-pushed image"))
sbom = one("sbom", idx(lambda s: str(s.get("uses") or "").startswith("anchore/sbom-action@")))
cosign = one("cosign", idx(lambda s: "cosign sign" in str(s.get("run") or "")))
pub = one("publish-tags", idx(lambda s: s.get("id") == "publish-tags"))
attest = idx(lambda s: str(s.get("uses") or "").startswith("actions/attest@"))
if len(attest) < 2:
    bad.append("expected 2 active attest steps, found %d" % len(attest))

creators = idx(lambda s: "imagetools create" in str(s.get("run") or ""))
if pub is None or creators != [pub]:
    bad.append("imagetools create runs in steps %r, expected only publish-tags (%r)" % (creators, pub))

if None not in (pub, smoke, sbom, cosign) and attest:
    for label, i in (("smoke", smoke), ("SBOM", sbom), ("cosign", cosign)):
        if pub <= i:
            bad.append("publish-tags (%d) is not after %s (%d)" % (pub, label, i))
    for i in attest:
        if pub <= i:
            bad.append("publish-tags (%d) is not after attest step %d" % (pub, i))
if None not in (build, digest) and digest != build + 1:
    bad.append("digest step (%d) does not directly follow build (%d)" % (digest, build))

# No step before publish-tags may push or move a tag.
if pub is not None:
    for i in range(pub):
        s = steps[i]
        w = s.get("with") or {}
        r = str(s.get("run") or "")
        if w.get("tags") or str(w.get("push")).lower() == "true":
            bad.append("step %d (%s) has tags:/push: before publish-tags" % (i, s.get("name")))
        if re.search(r"docker (push|tag)\b|buildx imagetools", r):
            bad.append("step %d (%s) pushes or tags in its run block before publish-tags" % (i, s.get("name")))

if build is not None:
    w = steps[build].get("with") or {}
    for k in ("tags", "push"):
        if k in w:
            bad.append("build step still has %s:" % k)
    o = str(w.get("outputs") or "")
    for need in ("type=image", "push-by-digest=true", "name-canonical=true", "push=true",
                 '"name=${{ steps.meta.outputs.image_names }}"'):
        if need not in o:
            bad.append("build outputs lacks %s (outputs=%r)" % (need, o))

def eq(label, got, want):
    if got != want:
        bad.append("%s is %r, expected %r" % (label, got, want))

meta = one("meta", idx(lambda s: s.get("id") == "meta"))
if meta is not None:
    eq("meta env REPO_OWNER", (steps[meta].get("env") or {}).get("REPO_OWNER"),
       "${{ github.repository_owner }}")
if smoke is not None:
    eq("smoke env IMAGE", (steps[smoke].get("env") or {}).get("IMAGE"), IMG)
if sbom is not None:
    eq("SBOM image", (steps[sbom].get("with") or {}).get("image"), IMG)
if cosign is not None:
    eq("cosign env DIGEST", (steps[cosign].get("env") or {}).get("DIGEST"), DIG)
    if "@${DIGEST}" not in steps[cosign].get("run", ""):
        bad.append("cosign run does not sign <image>@${DIGEST}")
for i in attest:
    eq("attest[%d] subject-digest" % i, (steps[i].get("with") or {}).get("subject-digest"), DIG)
for label, i in (("smoke", smoke), ("SBOM", sbom)):
    if i is not None and re.search(r"steps\.meta\.outputs\.(version|tag)\b", blob(steps[i])):
        bad.append("%s still references a tag (steps.meta.outputs.version/tag)" % label)

# steps.build.outputs.digest: parsed steps (all but digest) ...
for i, s in enumerate(steps):
    if i != digest and "steps.build.outputs.digest" in blob(s):
        bad.append("step %d (%s) reads steps.build.outputs.digest" % (i, s.get("name")))
# ... and every non-comment line of the file: exactly one reader.
n = sum(1 for l in open(path) if "steps.build.outputs.digest" in l and not l.lstrip().startswith("#"))
if n != 1:
    bad.append("steps.build.outputs.digest appears on %d non-comment lines, expected 1" % n)
print("; ".join(bad))
PYEOF
    ) || _w18="could not parse ${_rel} as YAML"
    if [ -n "${_w18}" ]; then
      _s18="${_s18} (a)(${_w18})"
    fi
  else
    _s18="${_s18} (a)(no YAML parser: install PyYAML or set PYTHON)"
  fi

  # run-block extraction, same awk as S15-S17.
  s18_extract() { # $1=step name prefix $2=output file
    awk -v name="      - name: $1" '
      index($0, name) == 1                 { step = 1; next }
      step && /^        run: \|/            { cap = 1; next }
      cap && /^          /                 { sub(/^          /, ""); print; next }
      cap && /^[[:space:]]*$/              { print ""; next }
      cap                                  { exit }
    ' "${_rel}" > "$2"
  }
  s18_extract "Validate the pushed image digest" "${_tmp18}/digest.sh"
  s18_extract "Publish the release tags" "${_tmp18}/publish.sh"
  s18_extract "Resolve tag, version and enabled registries" "${_tmp18}/meta.sh"

  # (b) static content of the run blocks.
  for _f in digest publish meta; do
    if [ ! -s "${_tmp18}/${_f}.sh" ]; then
      _s18="${_s18} (b)(${_f} run block not found)"
    fi
  done
  # shellcheck disable=SC2016
  if [ -s "${_tmp18}/digest.sh" ]; then
    grep -qF '^sha256:[0-9a-f]{64}$' "${_tmp18}/digest.sh" \
      || _s18="${_s18} (b)(digest regex missing from the digest step)"
    grep -qF '${{' "${_tmp18}/digest.sh" \
      && _s18="${_s18} (b)(digest run block contains a template expression)"
  fi
  # shellcheck disable=SC2016
  if [ -s "${_tmp18}/publish.sh" ]; then
    grep -qF "docker buildx imagetools inspect" "${_tmp18}/publish.sh" \
      && grep -qF "jq -r '.digest // empty'" "${_tmp18}/publish.sh" \
      && grep -qF '!= "${DIGEST}"' "${_tmp18}/publish.sh" \
      || _s18="${_s18} (b)(per-tag digest comparison missing from publish-tags)"
    grep -qF '${{' "${_tmp18}/publish.sh" \
      && _s18="${_s18} (b)(publish-tags run block contains a template expression)"
  fi
  # shellcheck disable=SC2016
  if [ -s "${_tmp18}/meta.sh" ]; then
    grep -qF 'Pre-release tag ${tag} must not publish a :latest alias' "${_tmp18}/meta.sh" \
      || _s18="${_s18} (e)(meta pre-release :latest guard missing)"
  fi

  _d_ok=$(printf 'a%.0s' $(seq 1 64))
  _d_other=$(printf 'b%.0s' $(seq 1 64))
  _D="sha256:${_d_ok}"
  _DO="sha256:${_d_other}"

  # (c) the digest step.
  if [ -s "${_tmp18}/digest.sh" ]; then
    s18_dig() { # $1=label $2=expect(pass|fail) $3=DIGEST
      : > "${_tmp18}/out"
      DIGEST="$3" GITHUB_OUTPUT="${_tmp18}/out" \
        bash -c 'set -euo pipefail; . "$1"' _ "${_tmp18}/digest.sh" > "${_tmp18}/log" 2>&1
      _rc=$?
      if [ "$2" = pass ]; then
        if [ "${_rc}" -ne 0 ]; then
          _s18="${_s18} (c)($1: rejected, rc=${_rc})"
        elif [ "$(cat "${_tmp18}/out")" != "digest=$3" ]; then
          _s18="${_s18} (c)($1: digest= not written)"
        fi
      else
        [ "${_rc}" -ne 0 ] || _s18="${_s18} (c)($1: accepted)"
        [ ! -s "${_tmp18}/out" ] || _s18="${_s18} (c)($1: wrote GITHUB_OUTPUT)"
      fi
    }
    s18_dig "valid digest" pass "${_D}"
    s18_dig "empty digest" fail ""
    s18_dig "short digest" fail "sha256:abc"
    s18_dig "63 hex characters" fail "sha256:${_d_ok%a}"
    s18_dig "uppercase hex" fail "sha256:$(printf 'A%.0s' $(seq 1 64))"
    s18_dig "uppercase prefix" fail "SHA256:${_d_ok}"
    s18_dig "no prefix" fail "${_d_ok}"
    s18_dig "digest plus newline plus junk" fail "$(printf '%s\nx' "${_D}")"
    s18_dig "newline before digest" fail "$(printf 'x\n%s' "${_D}")"
  fi

  # (d) the publish-tags step, with docker (and, if absent, jq) shims.
  if [ -s "${_tmp18}/publish.sh" ]; then
    mkdir "${_tmp18}/bin"
    cat > "${_tmp18}/bin/docker" <<'DEOF'
#!/bin/sh
# Logs create calls; answers inspect according to S18_INSPECT.
[ "$1 $2" = "buildx imagetools" ] || { echo "docker shim: unexpected: $*" >&2; exit 99; }
case "$3" in
  create) printf 'CREATE %s %s\n' "$5" "$6" >> "${S18_LOG}" ;;
  inspect)
    printf 'INSPECT %s\n' "$4" >> "${S18_LOG}"
    case "${S18_INSPECT}" in
      match) printf '{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"%s","size":1}\n' "${S18_D}" ;;
      other) printf '{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"%s","size":1}\n' "${S18_DO}" ;;
      nodigest) printf '{"mediaType":"application/vnd.oci.image.index.v1+json","size":1}\n' ;;
      emptydigest) printf '{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"","size":1}\n' ;;
      *) echo "docker shim: bad S18_INSPECT" >&2; exit 98 ;;
    esac
    ;;
  *) echo "docker shim: unexpected: $*" >&2; exit 99 ;;
esac
DEOF
    chmod +x "${_tmp18}/bin/docker"
    if command -v jq >/dev/null 2>&1; then
      _jq18=real
    else
      _jq18=shim
      printf 'NOTE S18: jq is not installed here; using a sed-based jq shim for "-r .digest // empty"\n'
      cat > "${_tmp18}/bin/jq" <<'JEOF'
#!/bin/sh
sed -n 's/.*"digest":"\([^"]*\)".*/\1/p'
JEOF
      chmod +x "${_tmp18}/bin/jq"
    fi
    _g=ghcr.io/acme/ftp-deployment-action
    _h=docker.io/acme/ftp-deployment-action
    _names="${_g},${_h}"
    _stable=$(printf '%s\n' "${_g}:1.2.3" "${_g}:v1.2.3" "${_g}:latest" "${_h}:1.2.3" "${_h}:v1.2.3" "${_h}:latest")
    _rc_tags=$(printf '%s\n' "${_g}:1.2.3-rc.1" "${_g}:v1.2.3-rc.1" "${_h}:1.2.3-rc.1" "${_h}:v1.2.3-rc.1")
    _rc_latest=$(printf '%s\n%s\n' "${_rc_tags}" "${_g}:latest")
    # s18_pub LABEL EXPECT DIGEST PRE TAGS INSPECT [nocreate]
    s18_pub() {
      : > "${_tmp18}/plog"
      S18_LOG="${_tmp18}/plog" S18_INSPECT="$6" S18_D="${_D}" S18_DO="${_DO}" \
        DIGEST="$3" PRE_RELEASE="$4" ALL_TAGS="$5" IMAGE_NAMES="${_names}" \
        PATH="${_tmp18}/bin:${PATH}" \
        bash -c 'set -euo pipefail; . "$1"' _ "${_tmp18}/publish.sh" > "${_tmp18}/log" 2>&1
      _rc=$?
      if [ "$2" = pass ]; then
        [ "${_rc}" -eq 0 ] || _s18="${_s18} (d)($1: rejected, rc=${_rc})"
      else
        [ "${_rc}" -ne 0 ] || _s18="${_s18} (d)($1: accepted)"
      fi
      if [ "${7:-}" = nocreate ] && grep -q '^CREATE' "${_tmp18}/plog"; then
        _s18="${_s18} (d)($1: created a tag before failing)"
      fi
    }
    s18_pub "matching digest" pass "${_D}" false "${_stable}" match
    # Order, source and coverage of the creates from that run.
    if ! awk -v D="${_D}" '
        $1 != "CREATE" { next }
        { n++; ref = $2; repo = ref; sub(/:[^:]*$/, "", repo)
          if ($3 != repo "@" D) { print "source of " ref " is " $3; bad = 1 }
          if (ref ~ /:latest$/) { latest++; seen = 1; r[repo] = r[repo] "L" }
          else { if (seen) { print "version tag " ref " after :latest"; bad = 1 }
                 ver++; r[repo] = r[repo] "V" } }
        END { if (n != 6 || ver != 4 || latest != 2) { print "creates: " n " (" ver " version, " latest " latest), expected 6 (4, 2)"; bad = 1 }
              for (k in r) if (r[k] !~ /V.*L$/) { print k " lacks version tags before :latest"; bad = 1 }
              if (length(r) != 2) { print "registries covered: " length(r); bad = 1 }
              exit bad }
      ' "${_tmp18}/plog" > "${_tmp18}/why"; then
      _s18="${_s18} (d)(matching digest: $(tr '\n' ' ' < "${_tmp18}/why"))"
    fi
    # every created tag was inspected afterwards
    if [ "$(grep -c '^INSPECT' "${_tmp18}/plog")" -ne 6 ]; then
      _s18="${_s18} (d)(matching digest: not every created tag was inspected)"
    fi
    s18_pub "inspect returns a different digest" fail "${_D}" false "${_stable}" other
    s18_pub "inspect returns no digest field" fail "${_D}" false "${_stable}" nodigest
    s18_pub "inspect returns an empty digest" fail "${_D}" false "${_stable}" emptydigest
    s18_pub "empty DIGEST" fail "" false "${_stable}" match nocreate
    s18_pub "malformed DIGEST" fail "sha256:abc" false "${_stable}" match nocreate
    s18_pub "pre-release with :latest in ALL_TAGS" fail "${_D}" true "${_rc_latest}" match nocreate
    s18_pub "pre-release without :latest" pass "${_D}" true "${_rc_tags}" match
    if grep -q ':latest' "${_tmp18}/plog" || [ "$(grep -c '^CREATE' "${_tmp18}/plog")" -ne 4 ]; then
      _s18="${_s18} (d)(pre-release without :latest: expected exactly 4 creates and no :latest)"
    fi
  fi

  # (e) the meta step with a fake environment.
  if [ -s "${_tmp18}/meta.sh" ]; then
    cp "${_tmp18}/meta.sh" "${_tmp18}/meta_run.sh"
    s18_meta() { # $1=label $2=tag $3=pre_release $4=expect :latest (yes|no)
      : > "${_tmp18}/mout"
      GITHUB_EVENT_NAME=push GITHUB_REF_NAME="$2" INPUT_VERSION="" REPO_OWNER=acme \
        DOCKERHUB_USERNAME=u DOCKERHUB_TOKEN=t AWS_ROLE_TO_ASSUME="" \
        GITHUB_OUTPUT="${_tmp18}/mout" \
        bash -c 'set -euo pipefail; . "$1"' _ "${_tmp18}/meta_run.sh" > "${_tmp18}/log" 2>&1 \
        || { _s18="${_s18} (e)($1: meta step failed)"; return; }
      grep -qx "pre_release=$3" "${_tmp18}/mout" \
        || _s18="${_s18} (e)($1: pre_release is not $3)"
      grep -qx "image_names=ghcr.io/acme/ftp-deployment-action,docker.io/acme/ftp-deployment-action" "${_tmp18}/mout" \
        || _s18="${_s18} (e)($1: image_names wrong)"
      # all_tags<<DELIM ... DELIM, as the runner parses it (the
      # delimiter is random, FND-0032).
      _tags=$(awk 'd != "" && $0 == d { exit } d != "" { print }
          d == "" && /^all_tags<</ { d = substr($0, 11) }' "${_tmp18}/mout")
      _nl=$(printf '%s\n' "${_tags}" | grep -c '.')
      _lt=$(printf '%s\n' "${_tags}" | grep -c ':latest$')
      if [ "$4" = yes ]; then
        [ "${_nl}" -eq 6 ] && [ "${_lt}" -eq 2 ] \
          || _s18="${_s18} (e)($1: all_tags has ${_nl} lines, ${_lt} :latest; expected 6 and 2)"
      else
        [ "${_nl}" -eq 4 ] && [ "${_lt}" -eq 0 ] \
          || _s18="${_s18} (e)($1: all_tags has ${_nl} lines, ${_lt} :latest; expected 4 and 0)"
      fi
    }
    s18_meta "stable v1.2.3" v1.2.3 false yes
    s18_meta "pre-release v1.2.3-rc.1" v1.2.3-rc.1 true no
  fi
fi
rm -rf "${_tmp18}"
if [ -z "${_s18}" ]; then
  pass "S18 release.yml pushes by digest and publishes the tags last, :latest after the gate"
else
  fail "S18 release.yml digest-first publishing:${_s18}"
fi

# S19 — the vsftpd test server is pinned by digest, the same one in the
#       e2e service image and both integration defaults. No updater
#       sees these references (.github/dependabot.yml notes); a
#       floating tag would change the server under test silently.
_s19=""
_ref19=""
for _f in .github/workflows/e2e.yml tests/integration/lib/common.sh \
    tests/integration/run-integration-tests.sh; do
  _r19=$(grep -v '^[[:space:]]*#' "${_f}" \
    | grep -oE '[A-Za-z0-9./-]*fauria/vsftpd([@:][^[:space:]"}]*)?')
  if [ "$(printf '%s\n' "${_r19}" | wc -l)" -ne 1 ] \
      || ! printf '%s\n' "${_r19}" \
      | grep -qxE '[A-Za-z0-9./-]*fauria/vsftpd@sha256:[0-9a-f]{64}'; then
    _s19="${_s19} ${_f}(${_r19:-?})"
  elif [ -z "${_ref19}" ]; then
    _ref19="${_r19}"
  elif [ "${_r19}" != "${_ref19}" ]; then
    _s19="${_s19} ${_f}(${_r19})"
  fi
done
if [ -z "${_s19}" ]; then
  pass "S19 e2e.yml and the integration scripts pin the same vsftpd digest"
else
  fail "S19 vsftpd image not pinned to one digest ${_ref19:-?}:${_s19}"
fi

# S20 — release.yml refuses a tag whose CHANGELOG.md has no usable
#       [X.Y.Z] section (FND-0030). The GitHub Release body is that
#       section; a missing or empty one used to fall back to generated
#       notes after the images were already published.
#       (a) the "Fail if CHANGELOG ..." run block and the workflow-level
#           CHANGELOG_SECTION_AWK are extracted and run under bash in a
#           throwaway git repo with TAG and TAG_COMMIT set: a present
#           section, a vX.Y.Z-rc.1 tag, an [Unreleased] block above (its
#           text must not leak) and the last section of the file pass;
#           a missing section, a missing CHANGELOG.md, an empty body and
#           a whitespace-only body exit 1 with an ::error:: line;
#       (b) the build job's "Extract CHANGELOG notes" step and the check
#           both use "${CHANGELOG_SECTION_AWK}", and the awk program
#           exists once (no second inline copy); build fails (::error::,
#           exit 1) on an empty result and no longer warns.
#       RELEASE_YML overrides the file under test.
_s20=""
_tmp20=$(mktemp -d) || _tmp20=""
if [ -z "${_tmp20}" ] || [ ! -r "${_rel}" ] || ! command -v bash >/dev/null 2>&1 \
    || ! command -v git >/dev/null 2>&1; then
  _s20="${_s20} setup(need mktemp, bash, git and a readable ${_rel})"
else
  # Workflow-level env block: 2-space key, 4-space body.
  awk '
    /^  CHANGELOG_SECTION_AWK: \|/ { cap = 1; next }
    cap && /^    /                 { sub(/^    /, ""); print; next }
    cap && /^[[:space:]]*$/        { print ""; next }
    cap                            { exit }
  ' "${_rel}" > "${_tmp20}/awk.txt"
  # A step's run block: 6-space "- name:", 10-space body.
  s20_step() { # $1=name prefix; prints the run block
    awk -v n="      - name: $1" '
      index($0, n) == 1               { step = 1; next }
      step && /^      - name:/        { exit }
      step && /^        run: \|/      { cap = 1; next }
      cap && /^          /            { sub(/^          /, ""); print; next }
      cap && /^[[:space:]]*$/         { print ""; next }
      cap                             { exit }
    ' "${_rel}"
  }
  s20_step 'Fail if CHANGELOG at the tag commit has no section' > "${_tmp20}/check.sh"
  s20_step 'Extract CHANGELOG notes for this version' > "${_tmp20}/extract.sh"
  if [ ! -s "${_tmp20}/awk.txt" ]; then
    _s20="${_s20} (a)(workflow-level CHANGELOG_SECTION_AWK not found)"
  elif [ ! -s "${_tmp20}/check.sh" ]; then
    _s20="${_s20} (a)(CHANGELOG check run block not found)"
  else
    # s20_run <label> <expect 0|1> <tag> <changelog-text|-> ; "-" = no file
    s20_run() {
      _r="${_tmp20}/repo"
      rm -rf "${_r}"; mkdir -p "${_r}"
      (
        cd "${_r}" || exit 1
        git init -q . \
          && if [ "$4" != "-" ]; then printf '%s' "$4" > CHANGELOG.md; fi \
          && echo x > f && git add . \
          && git -c user.email=t@example.invalid -c user.name=t \
               -c commit.gpgsign=false commit -q -m c
      ) >/dev/null 2>&1 || { _s20="${_s20} (a)($1: fixture setup failed)"; return; }
      _c=$(git -C "${_r}" rev-parse HEAD)
      (
        cd "${_r}" || exit 1
        CHANGELOG_SECTION_AWK=$(cat "${_tmp20}/awk.txt") \
          TAG="$3" TAG_COMMIT="${_c}" \
          bash --noprofile --norc "${_tmp20}/check.sh" > "${_tmp20}/out" 2>&1
      )
      _rc=$?
      if [ "${_rc}" -ne "$2" ]; then
        _s20="${_s20} (a)($1: exit ${_rc}, expected $2)"
      elif [ "$2" -ne 0 ] && ! grep -qF '::error::' "${_tmp20}/out"; then
        _s20="${_s20} (a)($1: failed without an ::error:: line)"
      fi
    }
    _nl='
'
    _foot="[1.2.3]: https://example.invalid/compare/v1.2.2...v1.2.3"
    s20_run "section present" 0 v1.2.3 "# Changelog${_nl}${_nl}## [1.2.3] - 2026-01-01${_nl}${_nl}- a change${_nl}${_nl}## [1.2.2] - 2025-12-01${_nl}${_nl}- old${_nl}"
    s20_run "section missing" 1 v1.2.3 "# Changelog${_nl}${_nl}## [1.2.2] - 2025-12-01${_nl}${_nl}- old${_nl}"
    s20_run "CHANGELOG.md missing" 1 v1.2.3 -
    s20_run "empty body" 1 v1.2.3 "# Changelog${_nl}${_nl}## [1.2.3] - 2026-01-01${_nl}## [1.2.2] - 2025-12-01${_nl}- old${_nl}"
    s20_run "whitespace-only body" 1 v1.2.3 "# Changelog${_nl}${_nl}## [1.2.3] - 2026-01-01${_nl}   ${_nl}${_nl}	${_nl}## [1.2.2] - 2025-12-01${_nl}- old${_nl}"
    s20_run "rc tag uses the [X.Y.Z] section" 0 v1.2.3-rc.1 "## [1.2.3] - 2026-01-01${_nl}${_nl}- a change${_nl}"
    s20_run "rc tag, no section" 1 v1.2.3-rc.1 "## [1.2.2] - 2025-12-01${_nl}${_nl}- old${_nl}"
    s20_run "last section in the file" 0 v1.2.3 "## [Unreleased]${_nl}${_nl}## [1.2.3] - 2026-01-01${_nl}${_nl}- a change${_nl}"
    s20_run "Unreleased text is not a section" 1 v1.2.3 "## [Unreleased]${_nl}${_nl}- pending${_nl}${_nl}## [1.2.2] - 2025-12-01${_nl}- old${_nl}"
    s20_run "version dots are literal" 1 v1.2.3 "## [1x2y3] - 2026-01-01${_nl}${_nl}- a change${_nl}"
    s20_run "footer-only body" 1 v1.2.3 "## [1.2.3] - 2026-01-01${_nl}${_nl}${_foot}${_nl}"
    # Unreleased above a real section: the awk must print only the
    # [1.2.3] body.
    _un="## [Unreleased]${_nl}${_nl}- PENDING-TEXT${_nl}${_nl}## [1.2.3] - 2026-01-01${_nl}${_nl}- shipped${_nl}${_nl}## [1.2.2] - 2025-12-01${_nl}- old${_nl}"
    _got=$(printf '%s' "${_un}" | awk -v v=1.2.3 "$(cat "${_tmp20}/awk.txt")")
    case "${_got}" in
      *PENDING-TEXT*) _s20="${_s20} (a)(Unreleased text leaked into the section)" ;;
      *shipped*) ;;
      *) _s20="${_s20} (a)(section body not printed)" ;;
    esac
    case "${_got}" in
      *old*) _s20="${_s20} (a)(next section leaked into the section)" ;;
    esac
    s20_run "Unreleased above a real section" 0 v1.2.3 "${_un}"
  fi
  # (b) wiring.
  if [ ! -s "${_tmp20}/extract.sh" ]; then
    _s20="${_s20} (b)(build 'Extract CHANGELOG notes' run block not found)"
  else
    for _f20 in check extract; do
      # shellcheck disable=SC2016
      if ! grep -qF '"${CHANGELOG_SECTION_AWK}"' "${_tmp20}/${_f20}.sh"; then
        _s20="${_s20} (b)(${_f20} step does not use \"\${CHANGELOG_SECTION_AWK}\")"
      fi
      if grep -qF 'heading_re' "${_tmp20}/${_f20}.sh"; then
        _s20="${_s20} (b)(${_f20} step has its own inline awk program)"
      fi
    done
    _n20=$(grep -cF 'next_heading_re = ' "${_rel}")
    [ "${_n20}" = 1 ] \
      || _s20="${_s20} (b)(the section awk program appears ${_n20} times in release.yml, expected 1)"
    grep -qF '::error::' "${_tmp20}/extract.sh" && grep -qE '^[[:space:]]*exit 1$' "${_tmp20}/extract.sh" \
      || _s20="${_s20} (b)(build extraction does not fail with ::error:: on an empty section)"
    if grep -qF '::warning::' "${_tmp20}/extract.sh"; then
      _s20="${_s20} (b)(build extraction still only warns)"
    fi
  fi
fi
rm -rf "${_tmp20}"
if [ -z "${_s20}" ]; then
  pass "S20 release.yml fails a tag with no usable CHANGELOG section; check and build share one awk"
else
  fail "S20 release.yml CHANGELOG section check:${_s20}"
fi

# S21 — release.yml has no empty-body / generated-notes fallback
#       (FND-0030, FND-0036): no body-empty file or output,
#       no generate_release_notes, and fail_on_unmatched_files is the
#       literal true (not an expression).
_s21=$(grep -vE '^[[:space:]]*#' "${_rel}" \
  | grep -nE 'body-empty|body_empty|generate_release_notes')
_ff21=$(grep -vE '^[[:space:]]*#' "${_rel}" | grep -F 'fail_on_unmatched_files')
if [ -n "${_s21}" ]; then
  fail "S21 release.yml still has an empty-body fallback:"
  printf '%s\n' "${_s21}" | sed 's/^/     /'
elif [ "$(printf '%s\n' "${_ff21}" | grep -c .)" -ne 1 ] \
    || ! printf '%s\n' "${_ff21}" | grep -qxE '[[:space:]]*fail_on_unmatched_files: true[[:space:]]*'; then
  fail "S21 fail_on_unmatched_files is not exactly one literal 'true': ${_ff21:-none}"
else
  pass "S21 release.yml has no empty-body fallback; fail_on_unmatched_files is always true"
fi

# S22 — .dockerignore is an allow-list that matches the Dockerfile: the
#       first rule is `*` and the `!` re-includes are exactly the files
#       the Dockerfile COPYs (FND-0073). A new COPY without a `!` line
#       fails the build ("not found"); a stale `!` line sends a file to
#       the build context for nothing. The Dockerfile must have no ADD,
#       --mount or --from copy, whose sources this check cannot read.
#       DOCKERFILE and DOCKERIGNORE override the files under test.
_df=${DOCKERFILE:-Dockerfile}
_di=${DOCKERIGNORE:-.dockerignore}
_s22=""
if [ ! -r "${_df}" ] || [ ! -r "${_di}" ]; then
  _s22=" setup(${_df} or ${_di} not readable)"
else
  _rules=$(grep -vE '^[[:space:]]*(#|$)' "${_di}")
  [ "$(printf '%s\n' "${_rules}" | head -n 1)" = '*' ] \
    || _s22="${_s22} (first rule is not '*': $(printf '%s\n' "${_rules}" | head -n 1))"
  _neg=$(printf '%s\n' "${_rules}" | sed '1d' | grep -vE '^!' )
  [ -z "${_neg}" ] || _s22="${_s22} (rules other than '!' after '*': $(printf '%s' "${_neg}" | tr '\n' ' '))"
  _allow=$(printf '%s\n' "${_rules}" | sed -n 's/^!//p' | sort)
  if grep -qE '^[[:space:]]*(ADD|COPY[[:space:]]+--)|--mount' "${_df}"; then
    _s22="${_s22} (Dockerfile uses ADD, COPY --flag or --mount; extend S22)"
  fi
  # COPY <src>... <dest>: every word but the last. Joins continuation lines.
  _copy=$(sed -e ':a' -e '/\\$/{N;s/\\\n/ /;ba' -e '}' "${_df}" \
    | awk '$1 == "COPY" { for (i = 2; i < NF; i++) print $i }' | sort -u)
  [ -n "${_copy}" ] || _s22="${_s22} (no COPY sources found in ${_df})"
  if [ "${_copy}" != "$(printf '%s\n' "${_allow}" | sort -u)" ]; then
    _s22="${_s22} (COPY sources [$(printf '%s' "${_copy}" | tr '\n' ' ')] differ from '!' lines [$(printf '%s' "${_allow}" | tr '\n' ' ')])"
  fi
fi
if [ -z "${_s22}" ]; then
  pass "S22 .dockerignore allow-lists exactly the files the Dockerfile COPYs"
else
  fail "S22 .dockerignore vs Dockerfile:${_s22}"
fi

# S23 — every file the Dockerfile COPYs into /app gets an explicit mode in
#       a RUN chmod (FND-0038). COPY keeps the build context's mode, so a
#       context made under umask 077 gives USER lftp an unreadable
#       /app/lib.sh. Each COPY source <name> needs /app/<name> as an
#       argument of a `chmod <octal mode>` in a RUN (continuations and
#       `&&` handled). A COPY with --chmod, or any ADD, fails with a clear
#       message (not accepted: the mode would not be visible to this
#       check). DOCKERFILE overrides the file under test.
_s23=""
if [ ! -r "${_df}" ]; then
  _s23=" setup(${_df} not readable)"
else
  if grep -qE '^[[:space:]]*(ADD|COPY[[:space:]]+--)' "${_df}"; then
    _s23="${_s23} (Dockerfile uses ADD or COPY --flag such as --chmod; S23 cannot read the mode, extend S23)"
  fi
  _joined=$(sed -e ':a' -e '/\\$/{N;s/\\\n/ /;ba' -e '}' "${_df}")
  _copy23=$(printf '%s\n' "${_joined}" \
    | awk '$1 == "COPY" { for (i = 2; i < NF; i++) print $i }' | sort -u)
  [ -n "${_copy23}" ] || _s23="${_s23} (no COPY sources found in ${_df})"
  # "<mode> <path>" for each argument of each chmod in a RUN line.
  _modes23=$(printf '%s\n' "${_joined}" | awk '
    $1 == "RUN" {
      state = 0
      for (i = 2; i <= NF; i++) {
        w = $i
        if (w == "&&" || w == ";" || w == "||") { state = 0; continue }
        if (state == 0) { if (w == "chmod") state = 1; continue }
        if (state == 1) { mode = w; state = 2; continue }
        print mode " " w
      }
    }')
  for _f23 in ${_copy23}; do
    _m23=$(printf '%s\n' "${_modes23}" | awk -v p="/app/${_f23}" '$2 == p { print $1 }')
    if [ -z "${_m23}" ]; then
      _s23="${_s23} (/app/${_f23} has no explicit chmod)"
    else
      for _x23 in ${_m23}; do
        printf '%s\n' "${_x23}" | grep -qE '^[0-7][0-7][0-7][0-7]?$' \
          || _s23="${_s23} (/app/${_f23} mode '${_x23}' is not octal)"
      done
    fi
  done
fi
if [ -z "${_s23}" ]; then
  pass "S23 every file COPYed into /app has an explicit octal chmod in a RUN"
else
  fail "S23 Dockerfile COPY vs chmod:${_s23}"
fi

# S24 — no workflow `run:` script contains a ${{ }} expression (FND-0035).
#       Such a value must be passed through the step's env: and read as
#       "${VAR}", so the runner never splices it into the shell text.
#       `${{ }}` in if:, with:, env: values, concurrency: and outputs: is
#       fine and ignored. Covers release.yml, ci.yml and e2e.yml.
_s24=""
if "${PY}" -c 'import yaml' >/dev/null 2>&1; then
  _s24=$("${PY}" -I - "${_rel}" "${CI_YML:-.github/workflows/ci.yml}" \
      "${E2E_YML:-.github/workflows/e2e.yml}" <<'PYEOF'
import sys, yaml

bad = []
for path in sys.argv[1:]:
    try:
        doc = yaml.safe_load(open(path))
        jobs = doc["jobs"]
        if not isinstance(jobs, dict) or not jobs:
            raise ValueError("no jobs")
        for jname, job in jobs.items():
            for i, step in enumerate(job.get("steps") or []):
                run = step.get("run")
                if run is None:
                    continue
                if not isinstance(run, str):
                    raise ValueError("job %s step %d: run is not a string" % (jname, i))
                for line in run.splitlines():
                    if "${{" in line:
                        bad.append("%s: job %s step %d (%s): %s" % (
                            path, jname, i, step.get("name") or step.get("id") or "?",
                            line.strip()))
    except Exception as exc:
        bad.append("%s: cannot be checked: %s" % (path, exc))
print("; ".join(bad))
PYEOF
  ) || _s24="could not run the YAML walk"
else
  _s24="no YAML parser: install PyYAML or set PYTHON"
fi
if [ -z "${_s24}" ]; then
  pass "S24 no workflow run: script contains a template expression"
else
  fail "S24 workflow run: scripts contain \${{ }} (move it to env:): ${_s24}"
fi

# S25 — release.yml verifies PGP signatures with the same anchored
#       detection as scripts/verify-tag.sh (FND-0102, the counterpart of
#       FND-0019), rejecting SSH-signed, unsigned, and lightweight tags
#       even when the tag message quotes a PGP signature armour line.
#       (a) the verify-tag-signature "Verify tag signature" run block is
#           extracted with PyYAML and run under bash in a throwaway git
#           repo (with a bare origin/main) with crafted tag objects and
#           a `gpg` shim on PATH: SSH-signed tags whose message has the
#           text mid-line or as a whole armour line, an unsigned
#           annotated tag quoting it and a lightweight tag exit 1 with
#           "has no PGP signature" and never call gpg; a PGP-signed tag
#           exits 1 with ".github/trusted-signers.asc is missing" when
#           origin/main lacks .asc, and calls `gpg --batch --quiet
#           --import` when .asc is present (including when its message
#           has a whole SSH armour line);
#       (b) the step's awk program has the same three lines as
#           detect_signature in scripts/verify-tag.sh (static match;
#           the script itself is not run).
#       RELEASE_YML overrides the file under test.
_s25=""
_tmp25=$(mktemp -d) || _tmp25=""
if [ -z "${_tmp25}" ] || [ ! -r "${_rel}" ] || ! command -v bash >/dev/null 2>&1 \
    || ! command -v git >/dev/null 2>&1; then
  _s25="${_s25} setup(need mktemp, bash, git and a readable ${_rel})"
elif ! "${PY}" -c 'import yaml' >/dev/null 2>&1; then
  _s25="${_s25} no YAML parser: install PyYAML or set PYTHON"
elif ! "${PY}" -I - "${_rel}" > "${_tmp25}/step.sh" 2> "${_tmp25}/pyerr" <<'PYEOF'
import sys, yaml

doc = yaml.safe_load(open(sys.argv[1]))
steps = ((doc.get("jobs") or {}).get("verify-tag-signature") or {}).get("steps") or []
runs = [s.get("run") for s in steps
        if s.get("id") == "verify" or str(s.get("name") or "") == "Verify tag signature"]
if len(runs) != 1 or not isinstance(runs[0], str) or not runs[0].strip():
    sys.exit("expected 1 'Verify tag signature' step with a run block, found %d" % len(runs))
sys.stdout.write(runs[0])
PYEOF
then
  _s25="${_s25} (a)(cannot extract the verify step: $(cat "${_tmp25}/pyerr"))"
else
  mkdir "${_tmp25}/bin" "${_tmp25}/repo" "${_tmp25}/seed"
  cat > "${_tmp25}/bin/gpg" <<'GPGEOF'
#!/bin/sh
printf '%s\n' "$*" >> "${S25_GPG_LOG}"
GPGEOF
  chmod +x "${_tmp25}/bin/gpg"
  _nl='
'
  _ssh="-----BEGIN SSH SIGNATURE-----${_nl}U1NIU0lHAAAAAQ==${_nl}-----END SSH SIGNATURE-----"
  _pgp="-----BEGIN PGP SIGNATURE-----${_nl}${_nl}iQEzBAABCAAdFiEE${_nl}=AbCd${_nl}-----END PGP SIGNATURE-----"
  # g25: git in the fixture repo, without the global or system config.
  g25() { _d25=$1; shift; GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "${_d25}" "$@"; }
  # s25_tag NAME MESSAGE: write a tag object for HEAD named NAME in repo/.
  s25_tag() {
    printf 'object %s\ntype commit\ntag %s\ntagger t <t@example.invalid> 1 +0000\n\n%s\n' \
      "${_c25}" "$1" "$2" > "${_tmp25}/obj"
    _o=$(g25 "${_tmp25}/repo" hash-object -t tag -w "${_tmp25}/obj") \
      && g25 "${_tmp25}/repo" update-ref "refs/tags/$1" "${_o}"
  }
  if ! {
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git init -q --bare -b main "${_tmp25}/origin.git" \
        && g25 "${_tmp25}/seed" init -q -b main . \
        && g25 "${_tmp25}/seed" remote add origin "${_tmp25}/origin.git" \
        && mkdir -p "${_tmp25}/seed/.github" \
        && echo key > "${_tmp25}/seed/.github/trusted-signers.asc" \
        && g25 "${_tmp25}/seed" add -A \
        && g25 "${_tmp25}/seed" -c user.email=t@example.invalid -c user.name=t \
             -c commit.gpgsign=false commit -q -m "with asc" \
        && g25 "${_tmp25}/seed" push -q origin main \
        && GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git clone -q "${_tmp25}/origin.git" "${_tmp25}/repo" \
        && g25 "${_tmp25}/repo" tag v0.0.1
    } >/dev/null 2>&1; then
    _s25="${_s25} (a)(fixture repo setup failed)"
  else
    _c25=$(g25 "${_tmp25}/repo" rev-parse HEAD)
    {
      s25_tag v0.0.2 "release, see BEGIN PGP SIGNATURE in the docs${_nl}${_ssh}" \
        && s25_tag v0.0.3 "release${_nl}-----BEGIN PGP SIGNATURE-----${_nl}not a real block${_nl}${_ssh}" \
        && s25_tag v0.0.4 "unsigned, quotes -----BEGIN PGP SIGNATURE----- mid-line" \
        && s25_tag v0.0.5 "release${_nl}${_pgp}" \
        && s25_tag v0.0.6 "release${_nl}-----BEGIN SSH SIGNATURE-----${_nl}not a real block${_nl}${_pgp}"
    } >/dev/null 2>&1 || _s25="${_s25} (a)(tag object fixtures failed)"
  fi
  # s25_set_asc yes|no: control whether origin/main has .github/trusted-signers.asc
  s25_set_asc() {
    if [ "$1" = yes ]; then
      mkdir -p "${_tmp25}/seed/.github"
      echo key > "${_tmp25}/seed/.github/trusted-signers.asc"
      g25 "${_tmp25}/seed" add -A
    else
      g25 "${_tmp25}/seed" rm -q -f .github/trusted-signers.asc
    fi
    g25 "${_tmp25}/seed" -c user.email=t@example.invalid -c user.name=t \
      -c commit.gpgsign=false commit -q --allow-empty -m "asc=$1"
    g25 "${_tmp25}/seed" push -q origin main
  }
  # s25_run LABEL TAG EXPECT(nopgp|missing|import)
  s25_run() {
    rm -rf "${_tmp25}/rt"; mkdir -p "${_tmp25}/rt"
    : > "${_tmp25}/gpg.log"
    if [ "$3" = missing ]; then
      s25_set_asc no >/dev/null 2>&1
    else
      s25_set_asc yes >/dev/null 2>&1
    fi
    (
      cd "${_tmp25}/repo" || exit 99
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null S25_GPG_LOG="${_tmp25}/gpg.log" \
        TAG="$2" RUNNER_TEMP="${_tmp25}/rt" GITHUB_OUTPUT="${_tmp25}/gh_out" \
        PATH="${_tmp25}/bin:${PATH}" \
        bash --noprofile --norc "${_tmp25}/step.sh"
    ) > "${_tmp25}/out" 2>&1
    _rc=$?
    case $3 in
      nopgp)
        if [ "${_rc}" -ne 1 ] || ! grep -qF 'has no PGP signature' "${_tmp25}/out"; then
          _s25="${_s25} (a)($1: expected non-PGP rejection, rc=${_rc}: $(head -n 3 "${_tmp25}/out" | tr '\n' ' '))"
        elif [ -s "${_tmp25}/gpg.log" ]; then
          _s25="${_s25} (a)($1: gpg was called)"
        fi
        ;;
      missing)
        if [ "${_rc}" -ne 1 ] || ! grep -qF 'ERROR: .github/trusted-signers.asc is missing' "${_tmp25}/out"; then
          _s25="${_s25} (a)($1: expected the .asc-missing error, rc=${_rc}: $(head -n 3 "${_tmp25}/out" | tr '\n' ' '))"
        fi
        ;;
      import)
        if ! grep -qF -- '--import' "${_tmp25}/gpg.log"; then
          _s25="${_s25} (a)($1: expected gpg --import, rc=${_rc}: $(head -n 3 "${_tmp25}/out" | tr '\n' ' '))"
        fi
        ;;
    esac
  }
  if [ -z "${_s25}" ]; then
    s25_run "SSH tag, message has the text mid-line" v0.0.2 nopgp
    s25_run "SSH tag, message has a whole PGP armour line" v0.0.3 nopgp
    s25_run "unsigned annotated tag quoting the armour" v0.0.4 nopgp
    s25_run "lightweight tag" v0.0.1 nopgp
    s25_run "PGP tag, no .asc" v0.0.5 missing
    s25_run "PGP tag, .asc present" v0.0.5 import
    s25_run "PGP tag, message has a whole SSH armour line" v0.0.6 import
  fi
  # (b) same awk lines as verify-tag.sh's detect_signature.
  # shellcheck disable=SC2016
  for _l25 in '$0 == "-----BEGIN PGP SIGNATURE-----" { fmt = "pgp" }' \
      '$0 == "-----BEGIN SSH SIGNATURE-----" { fmt = "ssh" }' \
      'END { if (fmt == "") fmt = "unsigned"; print fmt }'; do
    grep -qF -- "${_l25}" "${_tmp25}/step.sh" \
      || _s25="${_s25} (b)(verify step lacks: ${_l25})"
    grep -qF -- "${_l25}" scripts/verify-tag.sh \
      || _s25="${_s25} (b)(scripts/verify-tag.sh lacks: ${_l25})"
  done
fi
rm -rf "${_tmp25}"
if [ -z "${_s25}" ]; then
  pass "S25 release.yml accepts only PGP signatures with the same anchored detection as verify-tag.sh"
else
  fail "S25 release.yml PGP detection:${_s25}"
fi

# S26 — every tracked shell script is in the shellcheck lint set
#       (FND-0094). The expected set is computed here with the rule the
#       Makefile documents: every tracked *.sh, plus every other tracked
#       file (not *.bats) whose first line is a sh/bash/dash/ksh/ash
#       shebang. The actual set is every non-option word of the
#       `shellcheck` lines that `make -n shellcheck` prints (a glob word
#       counts for the scripts it matches), so a hand-kept list that
#       misses a script, a narrowed glob or a filter that drops one fails.
#       Fails closed: no git checkout or no make is a FAIL.
_s26=""
_tmp26=$(mktemp -d 2>/dev/null) || _tmp26=""
if [ -z "${_tmp26}" ]; then
  _s26=" cannot create a temporary directory"
elif ! command -v git >/dev/null 2>&1; then
  _s26=" git not found (the lint set is discovered with git ls-files)"
elif [ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" != "true" ]; then
  _s26=" ${ROOT} is not a git checkout"
elif ! command -v make >/dev/null 2>&1; then
  _s26=" make not found"
elif ! git ls-files >"${_tmp26}/tracked" 2>"${_tmp26}/err"; then
  _s26=" git ls-files failed: $(cat "${_tmp26}/err")"
elif ! make -n --no-print-directory shellcheck >"${_tmp26}/plan" 2>"${_tmp26}/err"; then
  _s26=" make -n shellcheck failed: $(cat "${_tmp26}/err")"
else
  : >"${_tmp26}/expected"
  while IFS= read -r _f26; do
    case "${_f26}" in (*.bats) continue ;; esac
    [ -f "${_f26}" ] || continue
    case "${_f26}" in
      (*.sh) printf '%s\n' "${_f26}" >>"${_tmp26}/expected"; continue ;;
    esac
    if head -n 1 "${_f26}" \
        | grep -Eq '^#![[:space:]]*[^[:space:]]*/(env[[:space:]]+)?(sh|bash|dash|ksh|ash)([[:space:]]|$)'; then
      printf '%s\n' "${_f26}" >>"${_tmp26}/expected"
    fi
  done <"${_tmp26}/tracked"
  awk '$1 == "shellcheck" {
         for (i = 2; i <= NF; i++) if (substr($i, 1, 1) != "-") print $i
       }' "${_tmp26}/plan" >"${_tmp26}/linted"
  if [ ! -s "${_tmp26}/expected" ]; then
    _s26=" no tracked shell scripts found (git ls-files returned none)"
  fi
  # A linted word may be a glob the recipe shell expands
  # (tests/integration/scenarios/*.sh); match each script against every
  # word as a case pattern, so a literal path and a glob both count.
  while IFS= read -r _f26; do
    _hit26=0
    while IFS= read -r _w26; do
      # shellcheck disable=SC2254
      case "${_f26}" in ${_w26}) _hit26=1; break ;; esac
    done <"${_tmp26}/linted"
    [ "${_hit26}" -eq 1 ] || _s26="${_s26} ${_f26}(tracked, not linted)"
  done <"${_tmp26}/expected"
fi
[ -n "${_tmp26}" ] && rm -rf "${_tmp26}"
if [ -z "${_s26}" ]; then
  pass "S26 make shellcheck lints every tracked shell script"
else
  fail "S26 shellcheck lint set:${_s26}"
fi

if [ "${_failed}" -ne 0 ]; then
  printf '\nRESULT: FAIL\n'
  exit 1
fi
printf '\nRESULT: PASS\n'
