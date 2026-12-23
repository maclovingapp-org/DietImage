#!/bin/bash
# Validates a built Diet Image.app: structure, architectures, signatures,
# hardened runtime on engines, entitlements, version agreement across every
# target, licenses and the Macloving updater. Usage: verify_bundle.sh <App.app>
source "$(dirname "$0")/common.sh"
APP="${1:?usage: verify_bundle.sh Diet Image.app}"
[ -d "$APP" ] || fail "$APP does not exist"
C="$APP/Contents"
errors=0
check() { if eval "$2"; then printf '  \033[32m✓\033[0m %s\n' "$1"; else printf '  \033[31m✗\033[0m %s\n' "$1"; errors=$((errors+1)); fi; }
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

log "Verifying $APP"
check "main executable is arm64" "lipo -archs '$C/MacOS/Diet Image' | grep -qw arm64"
intel="$(find "$APP" -type f -perm -u+x -print0 | xargs -0 -I{} sh -c 'a=$(lipo -archs "{}" 2>/dev/null) && [ "$a" != arm64 ] && echo "{}"' || true)"
check "every binary is arm64 only (no Intel slices)" "[ -z \"\$intel\" ]"
[ -z "$intel" ] || printf '    %s\n' $intel
for tool in mozjpeg-jpegtran mozjpeg-cjpeg dietimage-png dietimage-gif dietimage-webp dietimage-jpegcheck dietimage-jxl dietimage; do
  check "helper $tool present, arm64, signed" "[ -x '$C/Helpers/$tool' ] && lipo -archs '$C/Helpers/$tool' | grep -qw arm64 && codesign --verify --strict '$C/Helpers/$tool' 2>/dev/null"
done
for tool in mozjpeg-jpegtran mozjpeg-cjpeg dietimage-png dietimage-gif dietimage-webp dietimage-jpegcheck dietimage-jxl; do
  check "engine $tool runs with the hardened runtime" "codesign -dv '$C/Helpers/$tool' 2>&1 | grep -c runtime >/dev/null"
  check "engine $tool self-test" "'$C/Helpers/$tool' $( [[ $tool == mozjpeg-* ]] && echo -version || echo --version) >/dev/null 2>&1"
done
check "CLI reports version" "'$C/Helpers/dietimage' --version | grep -q '^dietimage '"
check "frameworks embedded" "[ -d '$C/Frameworks/DietImageKit.framework' ] && [ -d '$C/Frameworks/Sparkle.framework' ]"
check "Quick Action extension embedded" "[ -d '$C/PlugIns/DietImageQuickAction.appex' ]"
check "Share extension embedded" "[ -d '$C/PlugIns/DietImageShare.appex' ]"
check "whole bundle signature is valid (deep, strict)" "codesign --verify --deep --strict '$APP' 2>/dev/null"

# Certificate-signed builds: one Team ID and the hardened runtime everywhere
# (library validation needs the shared Team ID). Ad-hoc builds skip this.
team_of() { codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }
TEAM="$(team_of "$APP")"
if [ -n "$TEAM" ] && [ "$TEAM" != "not set" ]; then
  for code in "$APP" "$C/Frameworks/DietImageKit.framework" "$C/Frameworks/Sparkle.framework" "$C"/PlugIns/*.appex "$C"/Helpers/*; do
    check "$(basename "$code") signed by team $TEAM" "[ \"\$(team_of '$code')\" = '$TEAM' ]"
  done
  for code in "$APP" "$C"/PlugIns/*.appex "$C/Helpers/dietimage"; do
    check "$(basename "$code") runs with the hardened runtime" "codesign -dv '$code' 2>&1 | grep -c 'flags=.*runtime' >/dev/null"
  done
fi

ENT="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)"
check "App Sandbox enabled" "grep -q 'com.apple.security.app-sandbox' <<<\"\$ENT\""
check "user-selected read-write only file entitlement" "grep -q 'files.user-selected.read-write' <<<\"\$ENT\""
check "network client entitlement (MaclovingKit)" "grep -q 'network.client' <<<\"\$ENT\""
check "no Keychain Sharing group" "! grep -q 'keychain-access-groups' <<<\"\$ENT\""
for forbidden in files.all device.camera device.microphone personal-information.addressbook personal-information.calendars personal-information.location automation.apple-events cs.disable-library-validation; do
  check "does not request $forbidden" "! grep -q '$forbidden' <<<\"\$ENT\""
done

for code in "$APP" "$C"/PlugIns/*.appex "$C"/Helpers/*; do
  check "$(basename "$code") has no debugger entitlement (get-task-allow)" \
    "! codesign -d --entitlements - --xml '$code' 2>/dev/null | grep -c 'get-task-allow' >/dev/null"
done

V="$(plist "$C/Info.plist" CFBundleShortVersionString)"; B="$(plist "$C/Info.plist" CFBundleVersion)"
check "app version $V ($B) matches Config/Version.xcconfig" "[ '$V' = '$(xcconfig_value MARKETING_VERSION)' ] && [ '$B' = '$(xcconfig_value CURRENT_PROJECT_VERSION)' ]"
for ext in DietImageQuickAction DietImageShare; do
  EP="$C/PlugIns/$ext.appex/Contents/Info.plist"
  check "$ext version matches app" "[ '$(plist "$EP" CFBundleShortVersionString)' = '$V' ] && [ '$(plist "$EP" CFBundleVersion)' = '$B' ]"
done
KP="$C/Frameworks/DietImageKit.framework/Resources/Info.plist"
check "DietImageKit version matches app" "[ '$(plist "$KP" CFBundleShortVersionString)' = '$V' ] && [ '$(plist "$KP" CFBundleVersion)' = '$B' ]"
check "CLI embedded version matches app" "'$C/Helpers/dietimage' --version | grep -q \"^dietimage $V \""
check "Sparkle public key set, feed left to MaclovingKit" "[ -n '$(plist "$C/Info.plist" SUPublicEDKey)' ] && [ -z '$(plist "$C/Info.plist" SUFeedURL)' ]"
check "MaclovingKit linked (macloving.app feed)" "grep -aq 'https://macloving.app' '$C/MacOS/Diet Image'"
check "no private key material in bundle" "! grep -rIl 'PRIVATE KEY' '$APP' >/dev/null 2>&1"
check "dependency manifest and licenses bundled" "python3 -c \"import json,sys,os; m=json.load(open('$C/Resources/Licenses/DependencyManifest.json')); sys.exit(0 if all(os.path.exists('$C/Resources/Licenses/'+d['licenseFile']) for d in m['dependencies']) else 1)\""
check "app icon compiled" "[ -f '$C/Resources/AppIcon.icns' ] && [ -f '$C/Resources/Assets.car' ]"

[ "$errors" -eq 0 ] || fail "$errors bundle check(s) failed."
log "Bundle verified."
