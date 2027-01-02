# Keep the compiler beside the sealed standard library from the same release.
BLOOD_TAG="0.0.30"
BLOOD_COMMIT="c28f09053cb2fdabfd3bd6ee6aa8222ad3614309"
BLOOD_MACOS_TAR_SHA256="302e8fa1c7cdf15822870f8c4577eb7fd1f4796f06beedba6f545f2ac55007ed"
BLOOD_LINUX_TAR_SHA256="634709a5df3dcea0b6922ad6d48c426cfe92987f1457c4a13e678ab4915cf1ab"
BLOOD_LINUX_ARM64_TAR_SHA256="db755c912a1de54152ba1cb7bebcc0cf7266356416df4f29e650df3bae96a387"
BLOOD_WINDOWS_ZIP_SHA256="cd2afe5aeeb4a63d72cf7800b27bb349a99b069ddbae7592852778dbf9fddbec"
BLOOD_MACOS_SHA256="f2e9986967b3ada0822e812c0e2bb3642258170ad10f06b35ed996df7ad625c8"
BLOOD_LINUX_SHA256="40aa10632fa7fbcbbbd40fef9c830db6f9e4e7b67546ec5d76a7f82db5a077d4"
BLOOD_LINUX_ARM64_SHA256="6619fcfba4e84a667992238244ff1f5ee4976969926751c405ee6ff948d14f4e"
BLOOD_WINDOWS_SHA256="b140ce823490fffd26022b20d885490147b599a667d5eb3be40050dd8a7fad71"

_sb_has_std_store() {
  local bdir store
  bdir="$(dirname "$1")"
  if [ -f "$bdir/std-store/sysroot.k2" ]; then
    store="$bdir/std-store"
  else
    store="$bdir/../share/blood/std-store"
  fi
  [ -f "$store/sysroot.k2" ] && [ -d "$store/k2-std" ]
}

_sb_sha256_matches() {
  local file expected actual
  file="$1"
  expected="$2"
  [ -n "$expected" ] || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file" 2>/dev/null | cut -d' ' -f1)" || return 1
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$file" 2>/dev/null | cut -d' ' -f1)" || return 1
  else
    return 1
  fi
  [ "$actual" = "$expected" ]
}

_sb_resolve_blood() {
  local rel expected local_bin dir cand
  case "$(uname -s)/$(uname -m)" in
    Darwin/arm64)                              rel="blood";         expected="$BLOOD_MACOS_SHA256" ;;
    Linux/x86_64)                              rel="blood";         expected="$BLOOD_LINUX_SHA256" ;;
    Linux/aarch64|Linux/arm64)                 rel="blood";         expected="$BLOOD_LINUX_ARM64_SHA256" ;;
    MINGW*/x86_64|MSYS*/x86_64|CYGWIN*/x86_64) rel="bin/blood.exe"; expected="$BLOOD_WINDOWS_SHA256" ;;
    MINGW*|MSYS*|CYGWIN*)                      rel="bin/blood.exe"; expected="" ;;
    *)                                         rel="blood";         expected="" ;;
  esac
  local_bin="$ROOT/.toolchain/$BLOOD_TAG/$rel"
  if [ -x "$local_bin" ] || { [ "$rel" = "bin/blood.exe" ] && [ -f "$local_bin" ]; }; then
    BLOOD="$local_bin"
    return 0
  fi
  # Reuse a shared `blood toolchain install` copy only when its std-store and pinned SHA-256 match.
  if [ -n "${HOME:-}" ] && [ -n "$expected" ]; then
    for dir in "$HOME/.blood/toolchains/v$BLOOD_TAG" "$HOME/.blood/toolchains/$BLOOD_TAG"; do
      cand="$dir/$rel"
      if { [ -x "$cand" ] || { [ "$rel" = "bin/blood.exe" ] && [ -f "$cand" ]; }; } \
        && _sb_has_std_store "$cand" \
        && _sb_sha256_matches "$cand" "$expected"; then
        BLOOD="$cand"
        return 0
      fi
    done
  fi
  BLOOD="$local_bin"
}

if [ -n "${SWITCHBLADE_BLOOD:-}" ]; then
  BLOOD="$SWITCHBLADE_BLOOD"
else
  _sb_resolve_blood
fi

ensure_std_store() {
  local bdir store
  bdir="$(dirname "$BLOOD")"
  if [ -n "${BLOOD_STD_STORE:-}" ]; then
    store="$BLOOD_STD_STORE"
  elif [ -f "$bdir/std-store/sysroot.k2" ]; then
    store="$bdir/std-store"
  else
    store="$bdir/../share/blood/std-store"
  fi
  if [ ! -f "$store/sysroot.k2" ] || [ ! -d "$store/k2-std" ]; then
    echo "Missing Blood $BLOOD_TAG std-store. Run ./scripts/install-toolchain.sh." >&2
    return 1
  fi
  if [ -e "$ROOT/std/package.blood" ]; then
    echo "An old std/ package would shadow the pinned std-store. Move std/ aside before building." >&2
    return 1
  fi
  export BLOOD_STD_STORE="$store"
}

# Blood 0.0.28 invokes bare `tar` to inspect and unpack .zip FFI archives on
# Windows, expecting System32's bsdtar. Under Git Bash, /usr/bin/tar (GNU tar)
# comes first on PATH and rejects .zip files. Prepend System32 only for the
# compiler invocation so caller shell scripts keep GNU find and sort.
run_blood() {
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
      local sys32="/c/Windows/System32"
      if [ -n "${SYSTEMROOT:-}" ] && command -v cygpath >/dev/null 2>&1; then
        sys32="$(cygpath -u "$SYSTEMROOT")/System32"
      fi
      if [ -f "$sys32/tar.exe" ]; then
        PATH="$sys32:$PATH" "$BLOOD" "$@"
        return
      fi
      ;;
  esac
  "$BLOOD" "$@"
}
