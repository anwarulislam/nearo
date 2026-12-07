# Sourced by the build scripts.
#
#   sign_nearo_app APP ROOT CODESIGN_ARGS...
#
# Signs inside-out so each extension keeps the entitlements in
# ROOT/<Name>/<Name>.entitlements. `codesign --deep` would re-sign them
# without entitlements, and macOS never loads an unsandboxed extension.

sign_nearo_app() {
  local app=$1 root=$2
  shift 2
  local code name
  for code in "$app"/Contents/Frameworks/*.framework(N) "$app"/Contents/Helpers/*(N); do
    codesign --force "$@" "$code" || return 1
  done
  for code in "$app"/Contents/PlugIns/*.appex(N); do
    name=${code:t:r}
    [[ -f "$root/$name/$name.entitlements" ]] || { print -u2 "Missing $name/$name.entitlements"; return 1; }
    codesign --force "$@" --entitlements "$root/$name/$name.entitlements" "$code" || return 1
  done
  codesign --force "$@" "$app" || return 1
  codesign --verify --deep --strict "$app"
}
