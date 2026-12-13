#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
TMP="$(mktemp -d)"
touch "$TMP/started"
# Tests open UserDefaults suites with fresh names, and removing a suite's keys
# leaves its plist behind. Thousands of those left cfprefsd refusing every new
# domain, so drop the ones this run created.
cleanup() {
  find "$HOME/Library/Preferences" -maxdepth 1 -name '*.plist' -newer "$TMP/started" \
    \( -iname '*test*' -o -iname '*probe*' -o -name 'safariplus.*' -o -name 'issue-*' \) -delete 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

run() {
  echo "[test] $*"
  "$@"
}

case "${1:-all}" in
  all|--javascript|--native) ;;
  *) echo 'Usage: run-ci-tests.sh [--javascript|--native]' >&2; exit 2 ;;
esac
if [[ "${1:-all}" != --native ]]; then
  for test in scripts/test_*.mjs; do
    run node "$test"
  done
fi
[[ "${1:-all}" == --javascript ]] && exit 0

# CI supplies its cached build directory. Local tests use the signed build
# Safari already uses instead of creating another unsigned app installation.
if [[ -z "${SAFARIPLUS_DERIVED_DATA:-}" ]]; then
  for candidate in "$HOME"/Library/Developer/Xcode/DerivedData/SafariPlus-*/Build/Products/Debug/SafariPlus.app; do
    if [[ -d "$candidate" ]]; then
      SAFARIPLUS_DERIVED_DATA="${candidate%/Build/Products/Debug/SafariPlus.app}"
      break
    fi
  done
fi
: "${SAFARIPLUS_DERIVED_DATA:?Set SAFARIPLUS_DERIVED_DATA to the existing signed Xcode build directory}"
build_args=()
# The app scheme builds SafariPlusCore too, and catches app and extension
# code that no longer compiles against it. CI's build jobs already compile the
# app for macOS and iOS, so here CI builds only the framework, for one
# architecture.
scheme=SafariPlus
if [[ "${CI:-}" == "true" ]]; then
  scheme=SafariPlusCore
  build_args+=(CODE_SIGNING_ALLOWED=NO COMPILATION_CACHE_ENABLE_CACHING=YES ARCHS=arm64)
fi
CORE_DERIVED_DATA="$SAFARIPLUS_DERIVED_DATA"
# Xcode resolves the WBEngine package against this XCFramework, so it must be
# current before the build starts.
echo "[test] building WBE.xcframework"
"$ROOT/Packages/filter-engine/scripts/build-xcframework.sh" > "$TMP/wbe-build.log" 2>&1 || {
  cat "$TMP/wbe-build.log"
  exit 1
}
echo "[test] building $scheme"
(
  started=$SECONDS
  xcodebuild -project SafariPlus.xcodeproj \
    -scheme "$scheme" \
    -configuration Debug \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$CORE_DERIVED_DATA" \
    ${build_args[@]+"${build_args[@]}"} \
    build > "$TMP/core-build.log" 2>&1
  status=$?
  echo "[test] $scheme build finished in $((SECONDS - started))s"
  exit $status
) &
core_build=$!
CORE_PRODUCTS="$CORE_DERIVED_DATA/Build/Products/Debug"
export SAFARIPLUS_CORE_PRODUCTS="$CORE_PRODUCTS"
COMPILER_BUNDLES=(
  SAFARIPLUS_LESS_BUNDLE="$ROOT/SafariPlusCore/Resources/UserStyleCompiler/less.min.js"
  SAFARIPLUS_STYLUS_BUNDLE="$ROOT/SafariPlusCore/Resources/UserStyleCompiler/stylus/stylus-jsc.js"
)

# Native tests are queued as scripts in $TMP/jobs and run in parallel. Jobs of
# kind "core" start once the SafariPlusCore build above has finished.
mkdir "$TMP/jobs"
job_count=0
job() {
  local kind="$1" name="$2"
  job_count=$((job_count + 1))
  JOB="$TMP/jobs/$(printf %03d "$job_count").$kind.sh"
  printf 'set -euo pipefail\ncd %q\necho %q\n' "$ROOT" "[test] $name" > "$JOB"
}
step() {
  printf '%q ' "$@" >> "$JOB"
  echo >> "$JOB"
}
queue() {
  job "$1" "${*:2}"
  step "${@:2}"
}

compile_core_test() {
  local name="$1"
  local test="$2"
  shift 2
  local test_source="$TMP/$name.swift"
  if grep -Eq '^(@testable )?import SafariPlusCore' "$test"; then
    cp "$test" "$test_source"
  else
    {
      echo 'import SafariPlusCore'
      cat "$test"
    } > "$test_source"
  fi
  job core "$name ($test)"
  step swiftc -parse-as-library \
    -F "$CORE_PRODUCTS" -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" -L "$CORE_PRODUCTS" \
    -framework SafariPlusCore \
    -Xlinker -rpath -Xlinker "$CORE_PRODUCTS" \
    "$@" "$test_source" -o "$TMP/$name"
  step "$TMP/$name"
}

compile_direct_test() {
  local name="$1" kind=direct
  shift
  [[ "$*" == *"$CORE_PRODUCTS"* ]] && kind=core
  job "$kind" "$name (${!#})"
  step swiftc -parse-as-library "$@" -o "$TMP/$name"
  step "$TMP/$name"
}

# Standalone AppKit / WebKit tests (run concurrently with the core framework build).
compile_direct_test macos-ui \
  SafariPlus/InfoPresentation.swift \
  SafariPlus/MacReorderableList.swift \
  SafariPlus/LiquidGlassDesignSystem.swift \
  SafariPlus/SwiftUICompatibility.swift \
  SafariPlus/Haptics.swift \
  SafariPlus/ListDisplayOrder.swift \
  SafariPlus/StableSnapshot.swift \
  SafariPlus/AppTabView.swift \
  SafariPlus/MainWindowFrameRestorer.swift \
  SafariPlus/SwipeBackNavigation.swift \
  scripts/test_macos_ui.swift
compile_direct_test userscript-world-isolation scripts/test_userscript_world_isolation.swift

# Core-module API tests (linked against the freshly built SafariPlusCore framework).
job core "policy proofs and Swift conformance"
step npm --prefix scripts/proofs ci --ignore-scripts --no-audit --no-fund
step npm --prefix scripts/proofs test

compile_core_test content-blocker-pipeline scripts/test_content_blocker_pipeline.swift \
  scripts/helpers/content_blocker_verdict.swift SafariPlus/ListDisplayOrder.swift
compile_core_test content-blocker-cache-fast-paths scripts/test_content_blocker_cache_fast_paths.swift
compile_core_test zapper scripts/test_zapper.swift
compile_core_test site-and-feature-preferences scripts/test_site_and_feature_preferences.swift
compile_core_test userscripts scripts/test_userscripts.swift
compile_core_test backup-restore scripts/test_backup_restore.swift SafariPlus/BackupManager.swift
compile_core_test protobuf-and-persistence scripts/test_protobuf_and_persistence.swift
compile_core_test filter-downloads-and-validation scripts/test_filter_downloads_and_validation.swift
compile_core_test auto-update-and-locks scripts/test_auto_update_and_locks.swift
compile_core_test dnr-rules scripts/test_dnr_rules.swift
compile_core_test catalog-and-app-presentation scripts/test_catalog_and_app_presentation.swift \
  SafariPlus/FilterListSetup.swift \
  SafariPlus/AnnoyanceTopic.swift \
  SafariPlus/FilterListLoader.swift \
  SafariPlus/LocalizationHelpers.swift \
  SafariPlus/ConcurrentLogManager.swift \
  SafariPlus/LogTimeZone.swift \
  SafariPlus/FilterListPresentation.swift \
  SafariPlus/ListDisplayOrder.swift \
  SafariPlus/ContentRowMetadata.swift \
  SafariPlus/LiquidGlassDesignSystem.swift \
  SafariPlus/Haptics.swift \
  SafariPlus/SwiftUICompatibility.swift \
  SafariPlus/FilterListDuplicates.swift \
  SafariPlus/ApplyFilterConfiguration.swift \
  SafariPlus/ApplyChangesViewModel.swift \
  SafariPlus/SafariExtensionSetupSupport.swift \
  SafariPlus/AppMode.swift \
  SafariPlus/BasicBundle.swift \
  SafariPlus/FilterCategorySupport.swift \
  SafariPlus/SafariHealth.swift \
  SafariPlus/AdGuardSyntaxHighlighter.swift

job core "userstyle-compiler (scripts/test_userstyle_compiler.swift)"
step swiftc -parse-as-library \
  -F "$CORE_PRODUCTS" -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" -L "$CORE_PRODUCTS" \
  -framework SafariPlusCore -Xlinker -rpath -Xlinker "$CORE_PRODUCTS" \
  scripts/test_userstyle_compiler.swift -o "$TMP/userstyle-compiler"
step env "${COMPILER_BUNDLES[@]}" "$TMP/userstyle-compiler"

for test in scripts/test_*.sh; do
  if [[ "$test" == scripts/test_apply_sheet_presentation.sh ]]; then
    # This parameterized suite runs in the simulator job in CI.
    if [[ -n "${SAFARIPLUS_UI_TEST_SIMULATOR:-}" ]]; then
      queue direct bash "$test" "$SAFARIPLUS_UI_TEST_SIMULATOR"
    else
      echo "[test] $test runs separately; set SAFARIPLUS_UI_TEST_SIMULATOR to include it locally"
    fi
  else
    queue direct bash "$test"
  fi
done

JOBS="${SAFARIPLUS_TEST_JOBS:-$(sysctl -n hw.ncpu)}"
run_jobs() {
  local file
  for file in "$TMP"/jobs/*."$1".sh; do
    [[ -e "$file" ]] || continue
    while (( $(jobs -rp | wc -l) >= JOBS )); do sleep 0.05; done
    {
      local started=$SECONDS
      if bash "$file" > "${file%.sh}.log" 2>&1; then status=PASS; else status=FAIL; touch "${file%.sh}.failed"; fi
      echo "$status $(head -1 "${file%.sh}.log" | sed 's/^\[test\] //') ($((SECONDS - started))s)"
    } &
  done
}
run_jobs direct
if wait "$core_build"; then
  run_jobs core
else
  tail -40 "$TMP/core-build.log"
  touch "$TMP/core-build.failed"
fi
wait

failed=0
for log in "$TMP"/jobs/*.log; do
  [[ -e "${log%.log}.failed" ]] || continue
  failed=$((failed + 1))
  echo "=== FAILED: $(head -1 "$log")"
  cat "$log"
done
if [[ -e "$TMP/core-build.failed" ]]; then echo "SafariPlusCore build failed; core tests did not run"; exit 1; fi
if (( failed > 0 )); then echo "$failed of $job_count native tests failed"; exit 1; fi
echo "All $job_count native tests passed"
