#!/usr/bin/env bash
# Set the version and publish to npm, or publish a packed tarball: see action.yml.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]] || die "not a semver: '$VERSION'"
case ${ACCESS:-} in ''|public|restricted) ;; *) die "access must be public, restricted or empty, not '$ACCESS'" ;; esac
case ${PROVENANCE:=auto} in auto|true|false) ;; *) die "provenance must be auto, true or false, not '$PROVENANCE'" ;; esac
if [[ -n ${PACKAGE:-} ]]; then
  [[ -f $PACKAGE ]] || die "no such tarball: $PACKAGE"
  PACKAGE=$(realpath "$PACKAGE")
  manifest=$(tar -xzOf "$PACKAGE" package/package.json) || die "$PACKAGE is not an npm pack tarball"
  [[ $(jq -r .version <<<"$manifest") == "$VERSION" ]] || die "$PACKAGE is version $(jq -r .version <<<"$manifest"), not $VERSION"
else
  npm version "$VERSION" --no-git-tag-version --allow-same-version >/dev/null
  manifest=$(cat package.json)
fi
name=$(jq -r .name <<<"$manifest")
tag=${DIST_TAG:-auto}
if [[ $tag == auto ]]; then if [[ $VERSION == *-* ]]; then tag=next; else tag=latest; fi; fi
if [[ -n ${TOKEN:-} ]]; then
  # Private userconfig so the token never lands in the repo's .npmrc.
  npmrc="$(state_dir)/npmrc"
  host=${REGISTRY#*://}
  echo "//${host%/}/:_authToken=\${NODE_AUTH_TOKEN}" >"$npmrc"
  export NPM_CONFIG_USERCONFIG=$npmrc NODE_AUTH_TOKEN=$TOKEN
elif [[ ${DRY_RUN:-false} != true ]]; then
  # Trusted publishing needs npm >= 11.5.1.
  [[ $(printf '%s\n' 11.5.1 "$(npm -v)" | sort -t. -k1,1n -k2,2n -k3,3n | head -1) == 11.5.1 ]] || npm install -g --silent npm@11.21.3
fi

# Who can see the package. npm's --access also changes a package that exists, so it is passed only when someone chose
# it (the input, or publishConfig.access), when the package can't be private anyway (no scope), or for the first
# publish from a public repository. The first publish from any other repository must say.
access=${ACCESS:-$(jq -r '.publishConfig.access // empty' <<<"$manifest")}
public_repo=false; [[ ${REPO_PRIVATE:-} == false ]] && public_repo=true
if [[ -z $access && $name != @* ]]; then access=public
elif [[ -z $access && -n ${TOKEN:-} ]]; then   # without a token it exists: trusted publishing is set up on the package
  if ! seen=$(npm view "$name" name --registry "$REGISTRY" 2>&1); then
    grep -q E404 <<<"$seen" || die "can't look up $name on $REGISTRY: $(tail -3 <<<"$seen")"
    [[ $public_repo == true ]] || die "$name isn't on $REGISTRY yet (or the token can't see it), and this repository isn't public: set access to restricted or public (or publishConfig.access in package.json), so that a private package isn't published for everyone."
    access=public
  fi
fi
args=(publish ${PACKAGE:+"$PACKAGE"} --registry "$REGISTRY" ${access:+--access "$access"} --tag "$tag")

# Provenance: npm supports it only for public packages from public repositories. With trusted publishing npm decides
# that itself, so auto adds the flag only when publishing with a token.
if [[ ${DRY_RUN:-false} == true ]]; then args+=(--dry-run)
elif [[ $PROVENANCE != auto ]]; then args+=("--provenance=$PROVENANCE")
elif [[ -n ${TOKEN:-} && $public_repo == true && -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} && $(forge) == github ]]; then
  status=''
  if [[ -z $access ]]; then status=$(npm access get status "$name" --registry "$REGISTRY" 2>/dev/null) || status=''; fi
  if [[ $access == public || $status == *': public' ]]; then
    args+=(--provenance)
  else echo "$name isn't a public package: published without provenance"; fi
fi
echo "+ npm ${args[*]}"
pkg="$name@$VERSION" already=''
# published: this very package is in the registry, so an earlier run got this far (or the answer got lost).
published() {
  local there file=${PACKAGE:-} d
  there=$(npm view "$pkg" dist.integrity --registry "$REGISTRY" 2>/dev/null) && [[ $there == sha512-* ]] || return 1
  if [[ -z $file ]]; then  # a file, not pack --json: the package's own scripts print to the same output
    d=$(mktemp -d "$(state_dir)/pack.XXXXXX") && npm pack --pack-destination "$d" >/dev/null 2>&1 || return 1
    file=$(find "$d" -name '*.tgz' | head -1)
    [[ -n $file ]] || return 1
  fi
  [[ sha512-$(openssl dgst -sha512 -binary "$file" | base64 | tr -d '\n') == "$there" ]] || die "$pkg is in the registry with other contents: give this commit a new version"
}
npm "${args[@]}" || {
  rc=$?
  [[ ${DRY_RUN:-false} != true ]] && published || exit "$rc"
  already=' (published by an earlier run)'
  echo "::notice::$pkg is in the registry already, with the same contents: going on"
}
echo "package=$pkg" >>"$GITHUB_OUTPUT"
echo "### npm $pkg ($tag)$([[ ${DRY_RUN:-false} == true ]] && echo ' — dry run')$already" >>"$GITHUB_STEP_SUMMARY"
