#!/usr/bin/env bash
# Build one static PHP for the native runtime: the CLI and FPM binaries, plus
# the extensions that can only exist as shared objects.
#
#   scripts/build.sh 8.4 out/ [8.4.26]
#
# Leaves in <outdir>: php-native-<v>, php-native-fpm-<v>, modules/*.so
set -euo pipefail

VERSION="${1:?usage: build.sh <php-minor> <outdir> [patch]}"
OUTDIR="${2:?usage: build.sh <php-minor> <outdir> [patch]}"
PATCH="${3:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# A prerelease has no GA tarball, so its source URL is pinned here, and the
# extensions that do not compile against it yet are dropped. Both mirror how
# lerd already treats a prerelease when it builds container images.
PRERELEASE_LINE="$(grep -E "^$VERSION " "$ROOT/prerelease.txt" 2>/dev/null || true)"
CUSTOM_URL=""
DROP=""
if [ -n "$PRERELEASE_LINE" ]; then
  CUSTOM_URL="$(echo "$PRERELEASE_LINE" | awk '{print $3}')"
  DROP="$(grep -vE '^#|^$' "$ROOT/unbuildable-prerelease.txt" | tr '\n' '|' | sed 's/|$//')"
  echo "build.sh: $VERSION is a prerelease, building from $CUSTOM_URL"
fi
# A released minor can still outrun its extensions; unbuildable.txt names them.
MINOR_DROP="$(awk -v v="$VERSION" '$1 == v {print $2}' "$ROOT/unbuildable.txt" | tr '\n' '|' | sed 's/|$//')"
if [ -n "$MINOR_DROP" ]; then
  DROP="${DROP:+$DROP|}$MINOR_DROP"
  echo "build.sh: $VERSION builds without ${MINOR_DROP//|/, }"
fi
# Given only the minor, spc asks php.net for its newest patch on every runner,
# and while a release is rolling out two runners can get different answers.
# The patch the plan chose is fetched by name instead, so both architectures
# build the same source.
if [ -z "$CUSTOM_URL" ] && [ -n "$PATCH" ]; then
  CUSTOM_URL="https://www.php.net/distributions/php-$PATCH.tar.xz"
fi

filter_exts() {
  # grep exits 1 when every line is dropped, which pipefail would treat as fatal.
  if [ -z "$DROP" ]; then cat; else grep -vE "^($DROP)$" || true; fi
}

# brand_php_src makes `php -v` report "Built by lerd" instead of the build
# tool's name. The value is a configure variable spc sets on its own command
# line, so it cannot be overridden from the environment, and spc runs buildconf
# before configure, which regenerates the generated `configure` from
# configure.ac. That leaves exactly one durable target: configure.ac inside the
# tarball spc extracts, since spc re-extracts php-src on every build.
brand_php_src() {
  local tarball inner staging
  tarball="$(ls downloads/php-"$VERSION"*.tar.* 2>/dev/null | head -1)"
  if [ -z "$tarball" ]; then
    echo "build.sh: no php-src tarball for $VERSION; skipping the build-provider brand" >&2
    return 0
  fi
  staging="$(mktemp -d)"
  tar -xf "$tarball" -C "$staging"
  inner="$(find "$staging" -maxdepth 1 -mindepth 1 -type d | head -1)"

  sed -i.bak 's|\["\$PHP_BUILD_PROVIDER"\]|["lerd"]|' "$inner/configure.ac"
  rm -f "$inner/configure.ac.bak"
  if ! grep -q '\["lerd"\]' "$inner/configure.ac"; then
    echo "build.sh: could not brand the build provider; php -v will name the build tool" >&2
    rm -rf "$staging"
    return 0
  fi

  ( cd "$staging" && tar -cJf "$OLDPWD/$tarball" "$(basename "$inner")" )
  rm -rf "$staging"
}

STATIC_EXTS="$(filter_exts < "$ROOT/extensions.txt" | tr '\n' ',' | sed 's/,$//')"
# Optional ImageMagick delegates spc skips unless named: lcms2 keeps ICC
# profiles, xz and zstd read lzma and zstd compressed images.
EXTRA_LIBS="lcms2,xz,zstd"
SHARED_EXTS="$(filter_exts < "$ROOT/shared-extensions.txt" | tr '\n' ',' | sed 's/,$//')"

# The libraries are the slow part and are shared across PHP versions, so a
# matrix job that caches buildroot/ and downloads/ spends about three minutes
# per version instead of fourteen.
# Always the newest stable static-php-cli, never nightly. fetch-spc.sh records
# which one it was, and that record ships with the release.
[ -x ./spc ] || "$ROOT/scripts/fetch-spc.sh" .

./spc doctor --auto-fix
download_args=(--with-php="$VERSION" --ignore-cache-sources=php-src --for-libs="$EXTRA_LIBS")
if [ -n "$SHARED_EXTS" ]; then
  download_args+=(--for-extensions="$STATIC_EXTS,$SHARED_EXTS")
else
  download_args+=(--for-extensions="$STATIC_EXTS")
fi
[ -n "$CUSTOM_URL" ] && download_args+=(--custom-url="php-src:$CUSTOM_URL")
# spc fetches whatever release is newest, even one that refuses this PHP, so
# each shared extension is pinned to the newest stable release that supports
# it. A custom source is always re-fetched, so a cached one cannot leak across.
for ext in ${SHARED_EXTS//,/ }; do
  case "$ext" in
    xdebug) package=xdebug/xdebug ;;
    pcov)   package=pecl/pcov ;;
    *) echo "build.sh: no Packagist package known for shared extension $ext" >&2; exit 1 ;;
  esac
  resolved="$("$ROOT/scripts/resolve-shared-ext.py" "$package" "${PATCH:-$VERSION}")"
  echo "build.sh: $ext ${resolved%% *} for PHP ${PATCH:-$VERSION}"
  download_args+=(--custom-git="ext-$ext:${resolved%% *}:${resolved#* }")
done
# Sources whose spc default does not build here, or differs from what shipped.
while read -r minor artifact url; do
  [ "$minor" = "$VERSION" ] || [ "$minor" = "*" ] || continue
  echo "build.sh: $artifact pinned to $url"
  download_args+=(--custom-url="$artifact:$url")
done < <(grep -vE '^#|^$' "$ROOT/source-pins.txt")
./spc download "${download_args[@]}"

brand_php_src
# spc 3 re-downloads in build unless told not to, which drops the pinned sources.
build_args=("$STATIC_EXTS" --build-cli --build-fpm --no-download --with-libs="$EXTRA_LIBS")
# spc 3 links with -dead_strip on macOS, which strips Zend API symbols nothing in
# the binary calls, and shared extensions like lerd_devtools then fail to load.
export SPC_DEFAULT_LDFLAGS=""
# A prerelease drops the shared extensions entirely, so do not pass an empty
# 8.1 and 8.2 ship a bcmath written with K&R function definitions, which C23
# removed. spc patches the shipped configure to probe -std=gnu17 instead of
# gnu23, but it then runs buildconf --force, which regenerates configure from
# the runner's autoconf and puts the gnu23 probe back. That is why the build
# only breaks on images whose clang can actually do C23. Autoconf reads its
# cache from the environment, and that survives buildconf.
case "$VERSION" in
  8.1|8.2) export ac_cv_prog_cc_c23=no ;;
esac

# --build-shared: spc reads that as a request to build nothing and errors.
[ -n "$SHARED_EXTS" ] && build_args+=(--build-shared="$SHARED_EXTS")
./spc build "${build_args[@]}"

mkdir -p "$OUTDIR/modules"
# The toolchain that produced this binary travels with it.
[ -f BUILD-INFO.txt ] && cp BUILD-INFO.txt "$OUTDIR/BUILD-INFO.txt"
cp buildroot/bin/php     "$OUTDIR/php-native-$VERSION"
cp buildroot/bin/php-fpm "$OUTDIR/php-native-fpm-$VERSION"
cp buildroot/modules/*.so "$OUTDIR/modules/" 2>/dev/null || true

# SPX serves its control panel from files rather than from the extension, and
# the path it is built with is inside a container image. Carried here so a host
# install has a copy to point at; without it the profiler answers its own
# dashboard with "File not found."
# spc extracts an extension into php-src rather than beside it, so SPX's
# assets sit under ext/spx. The other paths are kept in case that moves.
for ui in source/php-src/ext/spx/assets/web-ui source/spx/assets/web-ui source/php-spx/assets/web-ui; do
  if [ -d "$ui" ]; then
    mkdir -p "$OUTDIR/share/php-spx/assets"
    cp -R "$ui" "$OUTDIR/share/php-spx/assets/"
    break
  fi
done
[ -d "$OUTDIR/share/php-spx/assets/web-ui" ] || \
  echo "build.sh: SPX web UI assets not found; the profiler dashboard will be unavailable" >&2

# Fail loudly here rather than shipping a binary that boots and then cannot run
# a framework. 7.4 and 8.0 fail this way: they compile only once the XML
# extensions are stripped, and nothing real runs without them.
#
# -n so the verdict is about this binary and not about any php.ini the build
# machine happens to carry, and one captured run rather than a pipe per
# extension: grep -q exits on the first match, which leaves php killed by
# SIGPIPE and pipefail reporting a present extension as missing.
MODULES="$("$OUTDIR/php-native-$VERSION" -n -m)"
for required in dom simplexml xml intl mbstring 'opcache|Zend OPcache'; do
  if ! grep -qiE "^($required)$" <<<"$MODULES"; then
    echo "build.sh: php $VERSION is missing ${required%%|*}; refusing to publish it" >&2
    exit 1
  fi
done

# The Debug window's query lens needs this collector, and it only exists as a
# shared object here because the tree it compiles against is spc's. Absent
# source is not fatal: a binary without it is still a working PHP, and lerd's
# doctor reports the lens as unavailable rather than leaving it silently empty.
if [ -d "${LERD_DEVTOOLS_SRC:-}" ]; then
  "$ROOT/scripts/build-devtools.sh" source/php-src "$LERD_DEVTOOLS_SRC" "$OUTDIR" \
    || echo "build.sh: lerd_devtools was not built; the query lens will be unavailable" >&2
else
  echo "build.sh: LERD_DEVTOOLS_SRC unset, skipping the query-capture collector" >&2
fi

VERSION_BANNER="$("$OUTDIR/php-native-$VERSION" -n --version)"
echo "$VERSION_BANNER"
# spc can quietly build its default PHP instead of the one asked for.
BUILT="$("$OUTDIR/php-native-$VERSION" -n -r 'echo PHP_VERSION;')"
case "$BUILT" in
  "${PATCH:-$VERSION}"|"${PATCH:-$VERSION}".*) ;;
  *) echo "build.sh: asked for PHP ${PATCH:-$VERSION} but built $BUILT" >&2; exit 1 ;;
esac

if ! grep -q "Built by lerd" <<<"$VERSION_BANNER"; then
  echo "build.sh: warning, this binary does not report lerd as its build provider" >&2
fi
