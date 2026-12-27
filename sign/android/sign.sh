#!/usr/bin/env bash
# Sign FILE (.aab: jarsigner; .apk: zipalign + apksigner), or every unsigned .aab / .apk under FILE when it is a
# directory, with the key KEY_ALIAS of the base64 KEYSTORE. Passwords come from CI_STEPS_STOREPASS / CI_STEPS_KEYPASS
# and reach the tools by environment name, never on a command line.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/mobile.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/mobile.sh"
[[ -f ${FILE:-} || -d ${FILE:-} ]] || die "no file to sign: '${FILE:-}'"
[[ -n ${KEYSTORE:-} && -n ${CI_STEPS_STOREPASS:-} && -n ${KEY_ALIAS:-} ]] || die "keystore, keystore-password and key-alias are required"
export CI_STEPS_STOREPASS CI_STEPS_KEYPASS=${CI_STEPS_KEYPASS:-$CI_STEPS_STOREPASS}
{ command -v jarsigner && command -v keytool; } >/dev/null || die "no JDK on PATH (keytool, jarsigner): run setup/android or actions/setup-java"

dir=$(mktemp -d "$(state_dir)/sign.XXXXXX")
trap 'rm -rf "$dir"' EXIT
ks=$dir/keystore
base64 -d >"$ks" <<<"$KEYSTORE" 2>/dev/null || base64 -D >"$ks" <<<"$KEYSTORE" 2>/dev/null || die "keystore is not valid base64"
[[ -s $ks ]] || die "keystore is empty"

# The certificate of the alias: proves the passwords and alias before signing, and gives the fingerprint.
cert=$(keytool -list -v -keystore "$ks" -storepass:env CI_STEPS_STOREPASS -alias "$KEY_ALIAS" 2>&1) \
  || die "can't open alias '$KEY_ALIAS' in the keystore: $(grep -m1 -iE 'error|exception' <<<"$cert" | sed 's/^.*Exception: //')"
sha=$(sed -nE 's/^[[:space:]]*SHA256:[[:space:]]*([0-9A-F:]+).*/\1/p' <<<"$cert" | head -1)
[[ -n $sha ]] || die "no SHA-256 fingerprint for alias '$KEY_ALIAS'"
if [[ -n ${EXPECTED_SHA256:-} ]]; then
  want=$(tr -d ': ' <<<"$EXPECTED_SHA256" | tr '[:lower:]' '[:upper:]')
  [[ $(tr -d ':' <<<"$sha") == "$want" ]] || die "the key '$KEY_ALIAS' has certificate SHA-256 $sha, not the expected $EXPECTED_SHA256"
fi

# sign_one FILE: writes FILE-signed.aab / .apk next to it.
sign_one() {
  local in out v signers zipalign apksigner page
  in=$1
  out=${in%.*}-signed.${in##*.}
  case $in in
    *.aab)
      # jarsigner adds a signature beside an existing one: drop Gradle's first (zip -d exits 12 when nothing matches).
      cp "$in" "$dir/unsigned.aab"
      zip -qd "$dir/unsigned.aab" 'META-INF/*.SF' 'META-INF/*.RSA' 'META-INF/*.EC' 'META-INF/*.DSA' 'META-INF/MANIFEST.MF' || (( $? == 12 )) \
        || die "could not remove the old signature from $in"
      jarsigner -keystore "$ks" -storepass:env CI_STEPS_STOREPASS -keypass:env CI_STEPS_KEYPASS -digestalg SHA-256 \
        -signedjar "$out" "$dir/unsigned.aab" "$KEY_ALIAS" >/dev/null || die "jarsigner failed"
      v=$(jarsigner -verify -verbose -certs "$out" 2>&1) || die "the signed AAB does not verify: $(tail -3 <<<"$v")"
      grep -q 'jar verified' <<<"$v" || die "the signed AAB does not verify"
      signers=$(keytool -printcert -jarfile "$out" 2>/dev/null | sed -nE 's/^[[:space:]]*SHA256:[[:space:]]*([0-9A-F:]+).*/\1/p' | sort -u)
      ;;
    *.apk)
      zipalign=$(build_tool zipalign) apksigner=$(build_tool apksigner)
      # 16 KB page alignment of native libraries (required for Android 15+ devices) where zipalign supports it.
      if grep -q -- '-P <pagesize_kb>' <<<"$("$zipalign" 2>&1)"; then page=(-P 16); else page=(-p); fi
      "$zipalign" -f "${page[@]}" 4 "$in" "$dir/aligned.apk" || die "zipalign failed"
      # apksigner replaces every existing signature.
      "$apksigner" sign --ks "$ks" --ks-pass env:CI_STEPS_STOREPASS --key-pass env:CI_STEPS_KEYPASS --ks-key-alias "$KEY_ALIAS" \
        --out "$out" "$dir/aligned.apk" || die "apksigner failed"
      v=$("$apksigner" verify --print-certs "$out" 2>&1) || die "the signed APK does not verify: $(tail -3 <<<"$v")"
      # "Signer #1 certificate SHA-256 digest: <hex>" (build-tools 36 and older); 37 names the scheme instead
      # ("V3.0 Signer: certificate ..."), and a signer can be named by its SDK range ("Signer (minSdkVersion=…)").
      signers=$(sed -nE 's/^([A-Za-z0-9.]+ )?Signer[^:]*:? certificate SHA-256 digest: ([0-9a-fA-F]+)[[:space:]]*$/\2/p' <<<"$v" | tr '[:lower:]' '[:upper:]' | sed 's/../&:/g; s/:$//' | sort -u)
      [[ -n $signers ]] || die "found no signer in the output of $apksigner verify --print-certs: $(grep -iE 'signer|digest' <<<"$v" | head -5)"
      rm -f "$out.idsig"
      ;;
    *) die "not an .aab or .apk: $in" ;;
  esac
  # Exactly one signer, ours: Gradle's debug signature is gone.
  [[ $signers == "$sha" ]] || die "$out is signed by '$(paste -sd' ' - <<<"$signers")', expected only $sha"
  echo "signed $out with '$KEY_ALIAS' (certificate SHA-256 $sha)"
  signed+=("$out")
}

signed=()
if [[ -d $FILE ]]; then
  while IFS= read -r f; do if [[ -n $f ]]; then sign_one "$f"; fi; done < <(find "$FILE" -type f \( -name '*.aab' -o -name '*.apk' \) -not -name '*-signed.*' | sort)
  (( ${#signed[@]} > 0 )) || die "no .aab or .apk under $FILE"
else
  sign_one "$FILE"
fi
{ echo "file=${signed[0]}"; echo "files<<CI_STEPS_EOF"; printf '%s\n' "${signed[@]}"; echo "CI_STEPS_EOF"
  echo "certificate-sha256=$sha"; } >>"$GITHUB_OUTPUT"
