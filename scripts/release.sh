#!/bin/bash
# Builds the public release: dist/release.noindex/uxietranscribe-<version>.dmg and its SHA-256.
#
#   scripts/release.sh [--unsigned] [commit]     the commit is HEAD when none is named
#
# Only the files of that commit are built. Where the project keeps a list of its public files, those it names;
# in the public repository, which has no such list, that is every file of the commit.
# Signing needs a self-signed code signing certificate named "uxietranscribe" in the keychain. Every release
# signed with it keeps the permissions people gave the version before.
#
# --unsigned signs ad hoc instead, to try the script without the certificate. That DMG is not for release.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
unset UXIE_LANE

name="uxietranscribe"
usage="Usage: $0 [--unsigned] [commit]"
unsigned=""
ref=""
for argument in "$@"; do
  case "$argument" in
    --unsigned) unsigned=1 ;;
    -* | "") echo "$usage" >&2; exit 1 ;;
    *)
      [ -z "$ref" ] || { echo "$usage" >&2; exit 1; }
      ref=$argument ;;
  esac
done
ref=${ref:-HEAD}
if ! commit=$(git rev-parse --verify --quiet --short "$ref^{commit}"); then
  echo "There is no commit called $ref." >&2
  exit 1
fi
# A project with a list of public files is never built whole: a commit without the list stops here.
listed=""
if git cat-file -e "$commit:docs/public-files.txt" 2>/dev/null; then
  listed=1
elif [ -f docs/public-files.txt ]; then
  echo "Commit $commit has no docs/public-files.txt, so what is public in it isn't known." >&2
  exit 1
fi

suffix=""
if [ -n "$unsigned" ]; then
  identity="-"
  suffix="-unsigned"
else
  # A self-signed certificate is not "valid" to macOS, so it is looked for among all of them.
  identity=$(security find-identity -p codesigning | awk -v want="\"$name\"" '$3 == want { print $2 }' | sort -u)
  if [ "$(printf '%s' "$identity" | grep -c .)" -ne 1 ]; then
    echo "Expected exactly one code signing certificate named \"$name\" in the keychain." >&2
    exit 1
  fi
fi

mkdir -p "$root/.build/release" "$root/dist/release.noindex"
# A fresh folder every time, so nothing left from an earlier run can end up in a release.
run=$(mktemp -d "$root/.build/release/run.XXXXXX")
source_folder="$run/source"
stage="$run/stage"
mkdir "$source_folder" "$stage"
# The list is read from the commit too, so an edit that isn't committed changes nothing.
if [ -n "$listed" ]; then
  list=$(git show "$commit:docs/public-files.txt")
  paths=()
  while IFS= read -r line; do
    case "$line" in "" | \#*) continue ;; esac
    if git cat-file -e "$commit:$line" 2>/dev/null; then
      paths+=("$line")
    else
      echo "Warning: docs/public-files.txt names $line, which is not committed." >&2
    fi
  done <<< "$list"
  git archive "$commit" -- "${paths[@]}" | tar -x -C "$source_folder"
else
  git archive "$commit" | tar -x -C "$source_folder"
fi

# Nothing of the Mac that builds may end up in the app: paths are rewritten, and debug records are stripped below.
build=(swift build -c release --product "$name" --package-path "$source_folder" --scratch-path "$run/build"
  -debug-info-format none
  -Xswiftc -file-prefix-map -Xswiftc "$root=." -Xcc "-ffile-prefix-map=$root=.")
"${build[@]}"
bin=$("${build[@]}" --show-bin-path)

app="$stage/dmg/$name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/$name" "$app/Contents/MacOS/"
strip -S -x "$app/Contents/MacOS/$name"
cp "$source_folder/Resources/Info.plist" "$app/Contents/"
cp "$source_folder/Resources/AppIcon.icns" "$source_folder/LICENSE" "$source_folder/NOTICES.md" \
  "$app/Contents/Resources/"
find "$bin" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$app/Contents/Resources/" \;
ln -s /Applications "$stage/dmg/Applications"

xattr -cr "$app"
codesign --force --options runtime --timestamp=none \
  --entitlements "$source_folder/Resources/uxietranscribe.entitlements" --sign "$identity" "$app"
codesign --verify --strict "$app"
# The certificate made for this holds only its name. Never release what another one signed.
signature=$(codesign -dvvv "$app" 2>&1 | grep -v '^Executable=')
if grep -qE '@|Apple Development' <<< "$signature"; then
  echo "The signature names someone. Nothing is released." >&2
  exit 1
fi
if [ "$identity" != "-" ] && ! grep -qx "Authority=$name" <<< "$signature"; then
  echo "The app isn't signed by \"$name\"." >&2
  exit 1
fi

symbols=$(find "$stage/dmg" dist/release.noindex -name '*.dSYM')
if [ -n "$symbols" ]; then
  echo "Debug symbols lie with what goes out. Nothing is released:" >&2
  echo "$symbols" >&2
  exit 1
fi

# Search the exact files and the app for this Mac's account, folders and git identity. The words come from the
# Mac, so none of them is written here.
{ printf '%s\n' "$HOME" "$root"; printf '/%s/\n' Users Volumes; } > "$run/paths.txt"
# Names are matched as whole words, so the account name doesn't match a longer word it begins.
# An account name the app's own name begins with is the app's brand. Its home folder is still searched for.
account=$(id -un)
case "$name" in "$account"*) account="" ;; esac
{ echo "$account"; git config user.email || true; git config user.email | sed 's/.*@//' || true
  git config user.name || true; git config user.name | tr ' ' '\n' || true; } |
  awk 'length >= 3' | sort -u > "$run/names.txt"
email='[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'
# What is meant to be there is taken out of the text, and everything left is searched, the rest of its line too:
# the copyright line, the bundle identifier, the app's own address, picture scales and made-up addresses.
copyright=$(grep -m1 '^Copyright (c) ' "$source_folder/LICENSE" | sed 's/[][\.*^$|]/\\&/g')
expected() {
  LC_ALL=C sed -E -e 's/com\.[a-z]+\.uxietranscribe//g' -e 's#github\.com/[a-z0-9-]+/uxietranscribe##g' \
    -e 's/@[0-9]x\./ /g' -e 's/[A-Za-z0-9._%+-]+@example\.com//g' | LC_ALL=C sed "s|$copyright||g"
}
# grep says 1 when it finds nothing. Anything above means the search didn't happen.
find_in() {
  local status=0
  LC_ALL=C grep "$@" || status=$?
  if [ "$status" -gt 1 ]; then
    echo "The search for personal details failed." >&2
    exit 3
  fi
}
found="$run/found.txt"
: > "$found"
search() { # the text to search, where it came from
  { find_in -aniF -f "$run/paths.txt" "$1"
    find_in -aniwF -f "$run/names.txt" "$1"
    find_in -anoE "$email" "$1"; } | sed "s|^|$2: |" >> "$found"
}
(cd "$source_folder" && find . ) > "$run/list.txt"
(cd "$stage/dmg" && find . ) >> "$run/list.txt"
expected < "$run/list.txt" > "$run/text"
search "$run/text" "file names"
while IFS= read -r file; do
  case "$file" in
    *.icns | *.png | *.gif) strings -a "$file" | expected > "$run/text" ;;
    *) expected < "$file" > "$run/text" ;;
  esac
  search "$run/text" "${file#"$source_folder"/}"
done < <(find "$source_folder" -type f)
# The program is searched byte for byte. The paths of the Mac that built it lie in its symbol table, which
# `strings` and `strings -a` don't show.
while IFS= read -r file; do
  case "$file" in
    */Contents/MacOS/*) LC_ALL=C tr '\000' '\n' < "$file" | expected > "$run/text" ;;
    *.icns | *.png | *.gif) strings -a "$file" | expected > "$run/text" ;;
    *) expected < "$file" > "$run/text" ;;
  esac
  search "$run/text" "${file#"$stage"/dmg/}"
done < <(find "$stage/dmg" -type f)
expected <<< "$signature" > "$run/text"
search "$run/text" "signature"
if [ -s "$found" ]; then
  echo "Personal details, or what looks like them, would be published ($(grep -c . "$found") lines):" >&2
  cut -c1-200 "$found" | head -60 >&2
  echo "Full list: $found" >&2
  exit 2
fi

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
dmg="$name-$version$suffix.dmg"
hdiutil create -ov -quiet -volname "$name" -srcfolder "$stage/dmg" -fs HFS+ -format UDZO "dist/release.noindex/$dmg"
# Look inside the finished image: it must hold exactly what was staged, with the same bytes. It is made straight
# from a fresh folder as HFS+, never through a writable or APFS image, which keep the content of deleted files.
mounted="$run/mounted"
mkdir "$mounted"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mounted" "dist/release.noindex/$dmg"
trap 'hdiutil detach -quiet "$mounted" || true' EXIT
(cd "$stage/dmg" && find . | sort) > "$run/staged.txt"
(cd "$mounted" && find . | sort) > "$run/inside.txt"
if ! diff "$run/staged.txt" "$run/inside.txt" >&2; then
  echo "The image doesn't hold exactly what was built. Nothing is released." >&2
  rm "dist/release.noindex/$dmg"
  exit 1
fi
while IFS= read -r file; do
  if [ -f "$stage/dmg/$file" ] && ! [ -L "$stage/dmg/$file" ]; then cmp "$stage/dmg/$file" "$mounted/$file"; fi
done < "$run/staged.txt"
echo "In the image:"
sed -n 's|^\./|  |p' "$run/inside.txt"
hdiutil detach -quiet "$mounted"
trap - EXIT
(cd dist/release.noindex && shasum -a 256 "$dmg" | tee "$dmg.sha256")
# Which commit the image was built from, so that only an image of the published files is published.
echo "$commit" > "dist/release.noindex/$dmg.commit"
echo "Built dist/release.noindex/$dmg from $commit"
codesign -d -r- "$app" 2>&1 | grep -v '^Executable='
rm -rf "$run/build"
