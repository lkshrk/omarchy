#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

test_dir=$(mktemp -d)
trap 'rm -rf "${test_dir:?}"' EXIT

stubs="$test_dir/stubs"
mkdir -p "$stubs"
printf '#!/bin/bash\nexit 0\n' >"$stubs/omarchy-shell"
chmod +x "$stubs/omarchy-shell"

write_plugin() {
  mkdir -p "$1"
  cat >"$1/manifest.json" <<JSON
{
  "schemaVersion": 1,
  "id": "$2",
  "name": "$2",
  "version": "1.0.0",
  "kinds": ["service"],
  "entryPoints": { "service": "Service.qml" }
}
JSON
  printf 'import QtQuick\nItem {}\n' >"$1/Service.qml"
}

list_plugins() {
  jq -n '{ schemaVersion: 1, plugins: $ARGS.positional }' --args "$@" >"$upstream/plugins.json"
}

commit() {
  git -C "$upstream" add -A
  git -C "$upstream" -c user.name=Test -c user.email=test@example.com commit -qm "$1"
}

new_fixture() {
  work=$(mktemp -d "$test_dir/case.XXXXXX")
  upstream="$work/upstream"
  outside="$work/outside"
  plugins="$work/home/.config/omarchy/plugins"
  write_plugin "$upstream/plugins/clock" acme.clock
  write_plugin "$upstream/plugins/weather" acme.weather
  list_plugins plugins/clock plugins/weather
  git -C "$upstream" init -q
  commit "Initial"
}

run() {
  HOME="$work/home" OMARCHY_PATH="$ROOT" PATH="$stubs:$ROOT/bin:$PATH" "$@" 2>&1
}

add() {
  run omarchy-plugin-add "$upstream" --yes "$@"
}

checkouts() {
  find "$plugins/.repos" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l
}

# --- Add ---------------------------------------------------------------------

new_fixture
output=$(add) && fail "plugin add guesses which plugin of a collection to add" "$output"
grep -qF "acme.clock" <<<"$output" && grep -qF "acme.weather" <<<"$output" ||
  fail "plugin add names the plugins a collection offers" "$output"
output=$(add --plugin acme.nope) && fail "plugin add accepts a plugin the collection lacks" "$output"
[[ -z $(ls -A "$plugins") ]] || fail "plugin add leaves files behind after refusing" "$(ls -A "$plugins")"
pass "plugin add asks for one of a collection's plugins and cleans up when refused"

output=$(add --plugin acme.clock) || fail "plugin add adds one plugin of a collection" "$output"
[[ -f $plugins/acme.clock/manifest.json && ! -e $plugins/acme.weather ]] ||
  fail "plugin add adds only the chosen plugin" "$(ls -A "$plugins")"
run omarchy-plugin-catalog | jq -e 'any(.[]; .id == "acme.clock") and all(.[]; .id != "acme.weather")' >/dev/null ||
  fail "the catalog lists only the chosen plugin"
output=$(add --plugin acme.weather) || fail "plugin add adds a second plugin of a collection" "$output"
(( $(checkouts) == 1 )) || fail "plugins of one collection share a checkout"
pass "plugin add shares one checkout between a collection's plugins"

# The gum stub says yes to every prompt and picks the last plugin.
if script -qec true /dev/null >/dev/null 2>&1; then
  new_fixture
  printf '#!/bin/bash\n[[ $1 != "choose" ]] || tail -n 1\n' >"$stubs/gum"
  printf '#!/bin/bash\nexit 0\n' >"$stubs/omarchy-plugin-enable"
  chmod +x "$stubs/gum" "$stubs/omarchy-plugin-enable"
  output=$(run script -qec "omarchy-plugin-add '$upstream'" /dev/null) || true
  [[ -L $plugins/acme.weather && ! -e $plugins/acme.clock ]] ||
    fail "plugin add adds the plugin chosen in a terminal" "$output"
  rm "$stubs/gum" "$stubs/omarchy-plugin-enable"
  pass "plugin add offers a collection's plugins in a terminal"
else
  skip "script -qec unavailable; skipping the terminal choice"
fi

for escape in absolute parent link; do
  new_fixture
  write_plugin "$outside" acme.outside
  case $escape in
  absolute)
    list_plugins "$outside"
    ;;
  parent)
    # Five levels up from the staged clone is $work.
    list_plugins ../../../../../outside
    ;;
  link)
    ln -s "$outside" "$upstream/plugins/outside"
    list_plugins plugins/outside
    ;;
  esac
  commit "Escape"
  output=$(add --plugin acme.outside) && fail "plugin add follows a path out of the repo: $escape" "$output"
  grep -qF "is not a folder inside the repo" <<<"$output" ||
    fail "plugin add explains the refused path: $escape" "$output"
  [[ ! -e $plugins/acme.outside ]] || fail "plugin add links a folder outside the repo: $escape"
done
pass "plugin add refuses collection paths that leave the repo"

new_fixture
add --plugin acme.clock >/dev/null
write_plugin "$upstream" acme.root
commit "Become a single plugin"
run omarchy-plugin-update --yes >/dev/null
output=$(add --plugin acme.weather) || fail "plugin add keeps using an installed collection's list" "$output"
[[ -L $plugins/acme.weather ]] || fail "plugin add links from a collection that gained a root manifest" "$output"
pass "plugin add still treats an installed collection as one after it gains a root manifest"

new_fixture
add --plugin acme.clock >/dev/null
rm "$plugins/acme.clock"
echo '// new' >>"$upstream/plugins/clock/Service.qml"
commit "Change clock"
output=$(add --plugin acme.clock) || fail "plugin add replaces a checkout nothing links to" "$output"
grep -qF '// new' "$plugins/acme.clock/Service.qml" || fail "plugin add reuses a stale checkout nothing links to"
(( $(checkouts) == 1 )) || fail "plugin add leaves the stale checkout behind"
pass "plugin add clones afresh when nothing links to the old checkout"

# --- Update ------------------------------------------------------------------

new_fixture
add --plugin acme.clock >/dev/null
add --plugin acme.weather >/dev/null
write_plugin "$upstream/plugins/extra" acme.extra
list_plugins plugins/clock plugins/weather plugins/extra
echo '// new' >>"$upstream/plugins/clock/Service.qml"
commit "Change clock, add extra"
output=$(run omarchy-plugin-update acme.weather --yes) || fail "plugin update updates a collection" "$output"
grep -qF '// new' "$plugins/acme.clock/Service.qml" || fail "plugin update updates every plugin of the collection"
[[ ! -e $plugins/acme.extra ]] || fail "plugin update installs a plugin nobody asked for"
pass "plugin update updates a collection's installed plugins together"

good=$(git -C "$upstream" rev-parse HEAD)
git -C "$upstream" rm -q plugins/clock/Service.qml
commit "Break clock"
output=$(run omarchy-plugin-update --yes) && fail "plugin update accepts a broken plugin in a collection" "$output"
[[ $(git -C "$plugins/acme.weather" rev-parse HEAD) == "$good" && -f $plugins/acme.clock/Service.qml ]] ||
  fail "plugin update rolls a collection back when one plugin breaks" "$output"

git -C "$upstream" reset -q --hard "$good"
git -C "$upstream" rm -q -r plugins/clock
write_plugin "$outside" acme.clock
ln -s "$outside" "$upstream/plugins/clock"
commit "Point clock outside the repo"
output=$(run omarchy-plugin-update --yes) && fail "plugin update follows a plugin out of the repo" "$output"
[[ $(git -C "$plugins/acme.weather" rev-parse HEAD) == "$good" ]] ||
  fail "plugin update rolls back an escaping plugin" "$output"
pass "plugin update rolls the whole collection back when one plugin fails"

# --- Remove ------------------------------------------------------------------

output=$(run omarchy-plugin-remove acme.clock --yes) || fail "plugin remove removes a collection's plugin" "$output"
[[ ! -L $plugins/acme.clock && -f $plugins/acme.weather/manifest.json ]] ||
  fail "plugin remove keeps the checkout another plugin uses"
output=$(run omarchy-plugin-remove acme.weather --yes) || fail "plugin remove removes the last plugin" "$output"
(( $(checkouts) == 0 )) || fail "plugin remove deletes the checkout nothing uses"
pass "plugin remove deletes a collection's checkout with its last plugin"
