#!/usr/bin/env bash
# Trivy (dependency vulns + IaC misconfig) and gitleaks (secrets) via pinned container images.
# Both always run; exit non-zero if either finds something at/above the gate.
# Reports stream over stdout (no output bind mount), so this also works on docker-in-docker runners.
# ponytail: needs docker, so Linux runners only; add native binaries if macOS/Windows runners need this.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

src=$(realpath "${SCAN_PATH:-.}")
out=${RUNNER_TEMP:?}/ci-steps-scan
cache=${CI_STEPS_CACHE:-$RUNNER_TEMP}/trivy-cache  # set CI_STEPS_CACHE to keep the DB between runs
mkdir -p "$out" "$cache"
# Mounted at its real path and scanned as "." so SARIF paths are relative to it (code scanning maps them to repo files).
# ponytail: Trivy paths are relative to working-directory, so its SARIF locations are off for a subdir (gitleaks'
# history paths are repo-relative); prefix them if that matters.
run() { docker run --rm --user "$(id -u):$(id -g)" -v "$src:$src:ro" -w "$src" "$@"; }
rc=0

echo "::group::trivy ($SCANNERS, severity $SEVERITY)"
# Installed dependencies (bundler's vendor/bundle, node_modules) carry their own lockfiles; the project's lockfile
# already covers them, and scanning theirs reports the gems' development dependencies as if they were the project's.
# --config /dev/null: Trivy reads a trivy.yaml of the scanned repository, whose skip-files would hide findings without
# a word. .trivyignore works, and what it hides is listed.
if [[ -e $src/trivy.yaml ]]; then echo "::warning file=trivy.yaml::trivy.yaml is not used: a repository can't configure its own scan. Accept a finding in .trivyignore."; fi
base=(fs . --config /dev/null --cache-dir /cache --severity "$SEVERITY"
  --skip-dirs .git --skip-dirs '**/vendor/bundle' --skip-dirs '**/node_modules')
trivy_args=("${base[@]}" --scanners "$SCANNERS")
[[ $IGNORE_UNFIXED == true ]] && trivy_args+=(--ignore-unfixed)
run -v "$cache:/cache" "$TRIVY_IMAGE" "${trivy_args[@]}" --format sarif --quiet >"$out/trivy.sarif" || rc=1
run -v "$cache:/cache" "$TRIVY_IMAGE" "${trivy_args[@]}" --format table --show-suppressed --exit-code 1 || rc=1
if [[ -f $src/.trivyignore ]]; then  # what it hides is listed, so an ignore never goes unnoticed
  run -v "$cache:/cache" "$TRIVY_IMAGE" "${trivy_args[@]}" --format json --show-suppressed --quiet >"$out/trivy-ignored.json" || true
  trivy_suppressed "$out/trivy-ignored.json" "${SCAN_PATH:-.}"
fi
if [[ $IGNORE_UNFIXED == true && ,$SCANNERS, == *,vuln,* ]]; then
  run -v "$cache:/cache" "$TRIVY_IMAGE" "${base[@]}" --scanners vuln --format json --quiet >"$out/trivy-all.json" || true
  trivy_unfixed "$out/trivy-all.json" "${SCAN_PATH:-.}" "$SEVERITY"
  echo "unfixed=$UNFIXED" >>"$GITHUB_OUTPUT"
fi
echo "::endgroup::"

echo "::group::gitleaks ($([[ $HISTORY == true ]] && echo 'git history' || echo 'working tree'))"
gl=(--redact --no-banner --no-color --report-format sarif --report-path -)
if [[ $HISTORY == true ]]; then
  # History lives at the repo root: mount that (a subdirectory alone is not a git repo, and gitleaks would then scan
  # zero commits and report no leaks) and limit the log to the subdirectory.
  top=$(git -C "$src" rev-parse --show-toplevel 2>/dev/null) || die "history: true needs a git checkout at $src (or set history: false)"
  [[ $(git -C "$top" rev-parse --is-shallow-repository) == true ]] \
    && echo "::warning::shallow clone: gitleaks sees only the fetched commits, so a secret in an older one goes unnoticed; check out with fetch-depth: 0"
  rel=${src#"$top"}; rel=${rel#/}; rel=${rel:-.}  # src is in top, and both are real paths
  # --log-opts replaces gitleaks' defaults, so keep them (--full-history --all): every branch, no merge simplification.
  if [[ $rel != . ]]; then
    [[ $rel != *[[:space:]]* ]] || die "history scan: path '$rel' contains whitespace, which --log-opts can't express; set history: false or scan the repo root"
    gl+=(--log-opts "--full-history --all -- $rel")
  fi
  # GIT_ATTR_SOURCE = the empty tree: without it git prints "Binary files differ" for a path that .gitattributes marks
  # binary or -diff, and gitleaks never sees its lines.
  in_top() { docker run --rm --user "$(id -u):$(id -g)" -v "$top:$top:ro" -w "$top" \
    -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0="$top" \
    -e GIT_ATTR_SOURCE="$(git -C "$top" hash-object -t tree /dev/null)" "$GITLEAKS_IMAGE" "$@"; }
  in_top git . "${gl[@]}" --exit-code 1 >"$out/gitleaks.sarif" 2>"$out/gitleaks.log" || rc=1
  # git log shows no diff for a merge, so what someone typed while resolving a conflict is not in the history scan. Scan
  # the files too, and keep the lines git blames on a merge commit: the history scan has judged all others.
  args=(--exit-code 0); [[ ! -f $top/.gitleaks.toml ]] || args+=(--config .gitleaks.toml)
  if ! in_top dir "$rel" --redact --no-banner --no-color --report-format json --report-path - "${args[@]}" >"$out/gitleaks-files.json" 2>"$out/gitleaks-files.log"; then
    rc=1; cat "$out/gitleaks-files.log" >&2; echo "::error::gitleaks could not scan the files (above)"
  fi
  while IFS=$'\t' read -r rule line file; do
    b=$(git -C "$top" blame --porcelain -L "$line,$line" -- "$file" 2>/dev/null) || continue  # not in git
    read -r sha at _ <<<"$b"
    [[ $(git -C "$top" rev-list --parents -n1 "$sha" 2>/dev/null) == *' '*' '* ]] || continue
    was=$(sed -n 's/^filename //p' <<<"$b")
    ! grep -qsxF "$sha:$was:$rule:$at" "$top/.gitleaksignore" || continue
    rc=1
    jq --arg f "$was" --arg r "$rule" --arg c "$sha" --argjson l "$at" '.runs[0].results += [{ruleId: $r,
      message: {text: "\($r) has detected a secret for file \($f) at merge commit \($c)."}, partialFingerprints: {commitSha: $c},
      locations: [{physicalLocation: {artifactLocation: {uri: $f}, region: {startLine: $l}}}]}]' "$out/gitleaks.sarif" >"$out/merged.sarif" \
      && mv "$out/merged.sarif" "$out/gitleaks.sarif"
    echo "leak in the merge commit ${sha:0:12}: $rule in $was:$at" >&2
  done < <(jq -r '.[]? | [.RuleID, .StartLine, .File] | @tsv' "$out/gitleaks-files.json" 2>/dev/null)
else
  run "$GITLEAKS_IMAGE" dir . "${gl[@]}" --exit-code 1 >"$out/gitleaks.sarif" 2>"$out/gitleaks.log" || rc=1
fi
cat "$out/gitleaks.log" >&2
# gitleaks logs an error and still exits 0 ("no leaks found") when it can't read the input, e.g. a failing git log.
if grep -q ' ERR ' "$out/gitleaks.log"; then echo "::error::gitleaks could not scan everything (see ERR above)"; rc=1; fi
# One annotation per finding (secret values are redacted).
# A leak in the history stays there after the file is fixed: the message has the line that accepts it once revoked.
jq -r '.runs[].results[] | .locations[0].physicalLocation as $l | "\($l.artifactLocation.uri):\(.ruleId):\($l.region.startLine)" as $at
  | (.partialFingerprints.commitSha // "") as $c
  | "::error file=\($l.artifactLocation.uri),line=\($l.region.startLine)::gitleaks \(.ruleId) in \($l.artifactLocation.uri):\($l.region.startLine)"
    + (if $c == "" then "" else " (commit \($c[:12])). Revoke the secret. To accept the old commit after that, add this line to .gitleaksignore at the repository root: \($c):\($at)" end)' \
  "$out/gitleaks.sarif" 2>/dev/null || true
echo "::endgroup::"

for f in trivy gitleaks; do
  if jq -e '.runs' "$out/$f.sarif" >/dev/null 2>&1; then echo "$f-sarif=$out/$f.sarif" >>"$GITHUB_OUTPUT"
  else rc=1; echo "::error::$f left no report: nothing shows that it scanned anything"; fi
done
[[ $rc == 0 ]] || echo "::error::vulnerability scan found issues (see trivy/gitleaks output above)"
exit $rc
