# Swift test runner, verdict filter, bundle layout resolver, and selfchecks.
# Sourced by tools/ci/check.sh (after tools/ci/common.sh).

# The marks Swift Testing starts its own lines with: a test or suite started, passed, failed,
# passed with a known issue, did not run to its end (skipped or cancelled), and details.
SWIFT_TESTING_MARK='(◇|✔|✘|━|➜|↳)'

# swift_tests_verdict LOG: fails unless the swift test run of LOG passed with at least one test,
# and every test ran to its end with no issue (`every-check-runs`). Only the runners' own lines
# count, so a test named with the word skipped, or a line a test printed, changes nothing. The
# summary counts skipped and cancelled tests among those it ran, so they are looked for apart. An
# XCTest failure that XCTExpectFailure expected, XCTest's known issue, counts in no summary: its
# own lines are looked for.
swift_tests_verdict() {
  local log=$1 summary count bad
  bad=$(grep -E "^✘ |^➜ |^$SWIFT_TESTING_MARK (Test|Suite) .* with [1-9][0-9]* known issues?\.\$|^Test Case '.*' (failed|skipped) \(|^[[:space:]]*Executed [0-9]+ tests?, with [1-9][0-9]* tests? skipped|^[[:space:]]*Executed [0-9]+ tests?, with ([0-9]+ tests? skipped and )?[1-9][0-9]* failures?|^XCTExpectFailure: |:[0-9]+: Expected failure in -\[" "$log" | head -n 20 || true)
  if [ -n "$bad" ]; then
    echo "a test failed, was skipped, was cancelled or has a known issue:" >&2
    printf '%s\n' "$bad" >&2
    return 1
  fi
  summary=$(grep -E '^✔ Test run with [0-9]+ tests? in [0-9]+ suites? passed after [0-9.]+ seconds\.$' "$log" | tail -n 1 || true)
  if [ -z "$summary" ]; then
    echo "no passing Swift Testing summary" >&2
    return 1
  fi
  count=$(printf '%s\n' "$summary" | sed -E 's/^✔ Test run with ([0-9]+) tests?.*/\1/')
  if [ "$count" -eq 0 ]; then
    echo "the run held no test: $summary" >&2
    return 1
  fi
  printf '%s\n' "${summary#✔ }"
}

# swift_xctest_verdict LOG: fails unless an XCTest run in LOG executed at least one test with zero
# failures, zero skipped tests, and zero expected failures (`XCTExpectFailure`). Prints the passing
# summary line on stdout.
swift_xctest_verdict() {
  local log=$1 summary bad
  bad=$(grep -E "^Test Case '.*' (failed|skipped) \(|^[[:space:]]*Executed [0-9]+ tests?, with [1-9][0-9]* tests? skipped|^[[:space:]]*Executed [0-9]+ tests?, with ([0-9]+ tests? skipped and )?[1-9][0-9]* failures?|^XCTExpectFailure: |:[0-9]+: Expected failure in -\[" "$log" | head -n 20 || true)
  if [ -n "$bad" ]; then
    echo "an XCTest failed, was skipped, or has an expected failure:" >&2
    printf '%s\n' "$bad" >&2
    return 1
  fi
  summary=$(grep -E '^[[:space:]]*Executed [1-9][0-9]* tests?, with 0 failures \(0 unexpected\) in [0-9.]+ \([0-9.]+\) seconds$' "$log" | tail -n 1 || true)
  if [ -z "$summary" ]; then
    echo "no passing XCTest summary with at least one executed test" >&2
    return 1
  fi
  printf '%s\n' "$(printf '%s' "$summary" | sed -E 's/^[[:space:]]+//')"
}

# swift_tests_failures LOG: prints up to 80 lines of LOG that name what failed in a swift test run.
# Progress lines (`◇`, `✔`, `➜`) are skipped first so parameterised test labels like `error:` in
# `malformedManifestsAreRefused(from:to:error:)` never crowd out the real failures.
swift_tests_failures() {
  awk '
    {
      gsub(/\033\[[0-9;]*m/, "")
      if ($0 ~ /^(◇|✔|➜) /) next
      if ($0 ~ /^✘ |^[[:space:]]*↳ |recorded an issue|^Test Case \047.*\047 failed|(^|:[0-9]+: )error:|Fatal error:/) {
        print
        if (++n >= 80) exit
      }
    }
  ' "$1"
}

# swift_test_targets PACKAGE_SWIFT: prints each active `.testTarget(name: "...")` declared in
# PACKAGE_SWIFT (ignoring // and nested /* ... */ comments), sorted cleanly.
swift_test_targets() {
  local manifest=$1
  [ -f "$manifest" ] || { echo "swift test: missing manifest $manifest" >&2; return 1; }
  perl -e '
    use strict;
    use warnings;
    my $file = shift @ARGV;
    open my $fh, "<", $file or die "swift test: cannot open $file: $!\n";
    my $t = do { local $/; <$fh> };
    close $fh;
    $t =~ s/\r\n/\n/g;
    my $o = "";
    pos($t) = 0;
    while (pos($t) < length $t) {
      if ($t =~ /\G\/\*/gc) {
        my $depth = 1;
        while ($depth && pos($t) < length $t) {
          if ($t =~ /\G\/\*/gc) { $depth++ }
          elsif ($t =~ /\G\*\//gc) { $depth-- }
          elsif ($t =~ /\G\n/gc) { $o .= "\n" }
          else { $t =~ /\G./gcs }
        }
        $o .= " ";
      }
      elsif ($t =~ /\G\/\/[^\n]*/gc) { }
      elsif ($t =~ /\G("(?:\\.|[^"\\])*")/gcs) { $o .= $1 }
      elsif ($t =~ /\G([^\/*"]+)/gc) { $o .= $1 }
      else { $t =~ /\G(.)/gcs; $o .= $1 }
    }
    my @targets;
    my %seen;
    while ($o =~ /\.testTarget\s*\(\s*name\s*:\s*"([^"]+)"/gs) {
      if (!$seen{$1}++) { push @targets, $1; }
    }
    if (!@targets) {
      print STDERR "swift test: no .testTarget(name: ...) found in $file\n";
      exit 1;
    }
    for my $name (sort @targets) {
      print "$name\n";
    }
  ' "$manifest"
}

# swift_package_name PACKAGE_SWIFT: prints the declared `Package(name: "...")` name from
# PACKAGE_SWIFT (ignoring // and nested /* ... */ comments).
swift_package_name() {
  local manifest=$1
  [ -f "$manifest" ] || { echo "swift test: missing manifest $manifest" >&2; return 1; }
  perl -e '
    use strict;
    use warnings;
    my $file = shift @ARGV;
    open my $fh, "<", $file or die "swift test: cannot open $file: $!\n";
    my $t = do { local $/; <$fh> };
    close $fh;
    $t =~ s/\r\n/\n/g;
    my $o = "";
    pos($t) = 0;
    while (pos($t) < length $t) {
      if ($t =~ /\G\/\*/gc) {
        my $depth = 1;
        while ($depth && pos($t) < length $t) {
          if ($t =~ /\G\/\*/gc) { $depth++ }
          elsif ($t =~ /\G\*\//gc) { $depth-- }
          elsif ($t =~ /\G\n/gc) { $o .= "\n" }
          else { $t =~ /\G./gcs }
        }
        $o .= " ";
      }
      elsif ($t =~ /\G\/\/[^\n]*/gc) { }
      elsif ($t =~ /\G("(?:\\.|[^"\\])*")/gcs) { $o .= $1 }
      elsif ($t =~ /\G([^\/*"]+)/gc) { $o .= $1 }
      else { $t =~ /\G(.)/gcs; $o .= $1 }
    }
    if ($o =~ /\bPackage\s*\(\s*name\s*:\s*"([^"]+)"/s) {
      print "$1\n";
      exit 0;
    }
    print STDERR "swift test: no Package(name: ...) found in $file\n";
    exit 1;
  ' "$manifest"
}

# swift_test_shard_filters TARGET SHARDS: reads newline-delimited test IDs emitted by
# `swiftpm-testing-helper --list-tests` on stdin, validates that every entry belongs to TARGET with
# no duplicates, and prints up to SHARDS lines of `<expected_count>\t<anchored_regex>` partitioning
# every discovered test round-robin across shards.
swift_test_shard_filters() {
  local target=$1 shards=$2
  perl -e '
    use strict;
    use warnings;
    my ($target, $shards) = @ARGV;
    die "swift test shard: invalid arguments\n"
      unless defined $target && $target ne "" && defined $shards && $shards =~ /^[1-9][0-9]*$/;
    my $prefix = "$target.";
    my @tests;
    my %seen;
    while (my $line = <STDIN>) {
      $line =~ s/\r?\n$//;
      next if $line eq "";
      if (index($line, $prefix) != 0 || $line =~ /[\t\0]/) {
        print STDERR "swift test shard: unexpected test id for $target: $line\n";
        exit 1;
      }
      if ($seen{$line}++) {
        print STDERR "swift test shard: duplicate test id: $line\n";
        exit 1;
      }
      push @tests, $line;
    }
    if (!@tests) {
      print STDERR "swift test shard: no tests discovered for $target\n";
      exit 1;
    }
    for my $t (@tests) {
      my $pos = 0;
      while ((my $slash = index($t, "/", $pos)) != -1) {
        my $pfx = substr($t, 0, $slash);
        if ($seen{$pfx}) {
          print STDERR "swift test shard: prefix collision: $pfx vs $t\n";
          exit 1;
        }
        $pos = $slash + 1;
      }
    }
    $shards = scalar(@tests) if $shards > scalar(@tests);
    my @buckets = map { [] } (1 .. $shards);
    for (my $i = 0; $i < @tests; $i++) {
      push @{ $buckets[$i % $shards] }, $tests[$i];
    }
    for my $b (@buckets) {
      my @escaped = map {
        my $s = $_;
        $s =~ s/([\\\.\+\*\?\^\$\(\)\[\]\{\}\|])/\\$1/g;
        $s;
      } @$b;
      print scalar(@escaped), "\t^(", join("|", @escaped), ")(/|\$)\n";
    }
  ' "$target" "$shards"
}

# swift_regex_escape TEXT: escapes regex metacharacters in TEXT for Swift Testing `--filter`.
swift_regex_escape() {
  perl -e 'my $s = shift; $s =~ s/([\\\.\+\*\?\^\$\(\)\[\]\{\}\|])/\\$1/g; print $s' "$1"
}

# swift_partition_unified_ids OUT_DIR TARGET...: reads `--list-tests` lines from a unified
# `<PkgName>PackageTests` bundle on stdin, validates there are no duplicates or undeclared target
# prefixes, verifies every declared TARGET has at least one test, writes per-target ID lists into
# `OUT_DIR/ids.<TARGET>`, and prints `<TARGET>\t<count>` per target.
swift_partition_unified_ids() {
  local out_dir=$1
  shift
  perl -e '
    use strict;
    use warnings;
    my $out_dir = shift @ARGV;
    my @targets = @ARGV;
    die "swift test: no declared targets\n" unless @targets;
    my %declared = map { $_ => [] } @targets;
    my %seen;
    my $total = 0;
    while (my $line = <STDIN>) {
      $line =~ s/\r?\n$//;
      next if $line eq "";
      if ($line =~ /[\t\0]/) {
        print STDERR "swift test: malformed test id in unified bundle: $line\n";
        exit 1;
      }
      my $dot = index($line, ".");
      if ($dot <= 0) {
        print STDERR "swift test: test id missing target prefix in unified bundle: $line\n";
        exit 1;
      }
      my $mod = substr($line, 0, $dot);
      if (!exists $declared{$mod}) {
        print STDERR "swift test: unexpected test target '\''$mod'\'' in unified bundle (id: $line)\n";
        exit 1;
      }
      if ($seen{$line}++) {
        print STDERR "swift test: duplicate test id in unified bundle: $line\n";
        exit 1;
      }
      push @{ $declared{$mod} }, $line;
      $total++;
    }
    if ($total == 0) {
      print STDERR "swift test: unified bundle reported zero Swift Testing tests\n";
      exit 1;
    }
    my $missing = 0;
    for my $t (@targets) {
      my $list = $declared{$t};
      if (!@$list) {
        print STDERR "swift test: unified bundle has no Swift Testing tests for declared target $t\n";
        $missing = 1;
        next;
      }
      open my $fh, ">", "$out_dir/ids.$t" or die "swift test: cannot write $out_dir/ids.$t: $!\n";
      for my $id (@$list) {
        print $fh "$id\n";
      }
      close $fh;
      print "$t\t", scalar(@$list), "\n";
    }
    exit 1 if $missing;
  ' "$out_dir" "$@"
}

# swift_run_xctest_bundle XCTEST_HELPER BUNDLE XC_JSON [COUNT_FILE]: discovers XCTest cases in
# BUNDLE via XCTEST_HELPER, validates the discovery JSON schema and recursively counts leaf XCTest
# cases, optionally writes the discovered count to COUNT_FILE, and runs `xcrun xctest` (or
# `$RAVINE_SWIFT_XCTEST_BIN` for selfcheck) if any XCTest cases exist.
swift_run_xctest_bundle() {
  local xctest_helper=$1 bundle=$2 xc_json=$3 count_file=${4:-} xc_count
  SWIFT_TESTING_ENABLED=0 "$xctest_helper" "$bundle" "$xc_json" || return $?
  xc_count=$(node -e '
    const fs = require("node:fs");
    const d = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    if (!d || typeof d !== "object" || !Array.isArray(d.tests)) {
      throw new Error("invalid xctest discovery JSON: missing tests array");
    }
    function countLeaves(node) {
      if (!node || typeof node !== "object" || typeof node.name !== "string") {
        throw new Error("invalid xctest discovery JSON: malformed test node");
      }
      if (node.tests === undefined || node.tests === null) {
        return 1;
      }
      if (!Array.isArray(node.tests)) {
        throw new Error("invalid xctest discovery JSON: non-array tests field");
      }
      let n = 0;
      for (const child of node.tests) {
        n += countLeaves(child);
      }
      return n;
    }
    let total = 0;
    for (const child of d.tests) {
      total += countLeaves(child);
    }
    process.stdout.write(String(total));
  ' "$xc_json") || return $?
  if [ -n "$count_file" ]; then
    printf '%s\n' "$xc_count" >"$count_file" || return $?
  fi
  if [ "$xc_count" -gt 0 ]; then
    if [ -n "${RAVINE_SWIFT_XCTEST_BIN:-}" ]; then
      SWIFT_TESTING_ENABLED=0 "$RAVINE_SWIFT_XCTEST_BIN" "$bundle" || return $?
    else
      SWIFT_TESTING_ENABLED=0 xcrun xctest "$bundle" || return $?
    fi
  fi
}

# swift_tests APP [VERDICT_FILE]: runs declared `.testTarget` bundles in APP concurrently via
# `swiftpm-testing-helper` and `swiftpm-xctest-helper` on 3+ CPU hosts (falling back to serial
# `swift test --skip-build` on 1-2 CPU hosts or if either helper is unavailable). Supports BOTH:
#   - Layout A (per-target bundles): `$bin_dir/<Target>.xctest/Contents/MacOS/<Target>` for every
#     declared `.testTarget` (Xcode 27 / Swift 6.4+ `swiftbuild`).
#   - Layout B (unified bundle): `$bin_dir/<PkgName>PackageTests.xctest/Contents/MacOS/<PkgName>PackageTests`
#     (Xcode 26 / Swift 6.3 `native` build system), verifying every declared target has tests via
#     `--list-tests`, running non-E2E targets concurrently via `--filter "^<Target>\."`, sharding
#     `RavineE2ETests` dynamically, and running `swiftpm-xctest-helper` once on the unified bundle.
# Fails closed if neither layout is complete. Honors `RAVINE_SWIFT_BIN_DIR` when precomputed.
swift_tests() {
  (
    local app=$1 verdict_file=${2:-} bin_dir swift_bin tc_usr helper xctest_helper dev_dir plat cpus targets_raw
    local targets=() bundle tgt exe logs=() names=() expected_counts=() job_kinds=() job_is_e2e_shard=()
    local job_xc_count_files=() job_xc_logs=() job_pids=()
    local i status=0 total=0 swift_testing_ran_total=0 combined="" summary n exp kind is_e2e wait_rc
    local e2e_shards e2e_ids e2e_spec shard_exps=() shard_pats=() s_exp s_pat shard_n s run_xc
    local e2e_sharded=0 e2e_expected_total=0 e2e_ran_total=0
    local present_targets=0 missing_target_exe="" layout="" pkg_name="" unified_name="" unified_bundle="" unified_exe=""
    local list_err all_ids part_out p_tgt p_cnt discovered_total=0 escaped_tgt tgt_cnt
    local xc_count_file="" xc_cf="" xc_log="" xc_count="" xc_summary="" xc_ran=""
    swift_test_dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-app-tests.XXXXXX") || exit 1
    swift_test_pids=()
    swift_test_use_pgid=1
    if [ "${RAVINE_IN_BG_WORKER:-0}" = "1" ]; then swift_test_use_pgid=0; fi
    cleanup_swift_tests() {
      local p d all_pids=() alive=() next_alive=() tries=0 any_alive
      if [ "${#swift_test_pids[@]}" -gt 0 ]; then
        for p in "${swift_test_pids[@]}"; do
          [ -n "$p" ] || continue
          all_pids+=("$p")
          while IFS= read -r d; do
            if [ -n "$d" ]; then all_pids+=("$d"); fi
          done < <(descendants_of "$p")
          if [ "${swift_test_use_pgid:-0}" -eq 1 ]; then
            kill -TERM -- "-$p" 2>/dev/null || true
          fi
        done
        if [ "${#all_pids[@]}" -gt 0 ]; then
          kill -TERM "${all_pids[@]}" 2>/dev/null || true
          alive=("${all_pids[@]}")
        fi
        while [ "$tries" -lt 20 ]; do
          any_alive=0
          next_alive=()
          if [ "${#alive[@]}" -gt 0 ]; then
            for p in "${alive[@]}"; do
              if kill -0 "$p" 2>/dev/null; then
                next_alive+=("$p")
                any_alive=1
              fi
            done
          fi
          if [ "${#next_alive[@]}" -gt 0 ]; then
            alive=("${next_alive[@]}")
          else
            alive=()
          fi
          if [ "${swift_test_use_pgid:-0}" -eq 1 ]; then
            for p in "${swift_test_pids[@]}"; do
              [ -n "$p" ] || continue
              if kill -0 -- "-$p" 2>/dev/null; then
                any_alive=1
                if ! kill -0 "$p" 2>/dev/null; then
                  kill -TERM -- "-$p" 2>/dev/null || true
                fi
              fi
            done
          fi
          if [ "$any_alive" -eq 0 ]; then break; fi
          sleep 0.1
          tries=$((tries + 1))
        done
        for p in "${swift_test_pids[@]}"; do
          [ -n "$p" ] || continue
          if [ "${swift_test_use_pgid:-0}" -eq 1 ] && kill -0 -- "-$p" 2>/dev/null; then
            kill -KILL -- "-$p" 2>/dev/null || true
          fi
          while IFS= read -r d; do
            if [ -n "$d" ] && kill -0 "$d" 2>/dev/null; then alive+=("$d"); fi
          done < <(descendants_of "$p")
        done
        if [ "${#alive[@]}" -gt 0 ]; then
          kill -KILL "${alive[@]}" 2>/dev/null || true
        fi
        for p in "${swift_test_pids[@]}"; do
          [ -n "$p" ] || continue
          wait "$p" 2>/dev/null || true
        done
        swift_test_pids=()
      fi
      if [ -n "${swift_test_dir:-}" ]; then
        rm -rf "$swift_test_dir" 2>/dev/null || true
        swift_test_dir=
      fi
    }
    trap 'cleanup_swift_tests' EXIT
    trap 'cleanup_swift_tests; exit 130' INT
    trap 'cleanup_swift_tests; exit 143' TERM

    cpus=${RAVINE_SWIFT_TEST_CPUS:-$(cpu_count)}
    if [ -n "${RAVINE_SWIFT_TESTING_HELPER:-}" ] || [ -n "${RAVINE_SWIFT_XCTEST_HELPER:-}" ]; then
      helper=${RAVINE_SWIFT_TESTING_HELPER:-}
      xctest_helper=${RAVINE_SWIFT_XCTEST_HELPER:-}
      plat=${RAVINE_SWIFT_PLATFORM_DIR:-}
      tc_usr=${RAVINE_SWIFT_TOOLCHAIN_USR:-}
    else
      swift_bin=$(xcrun --find swift 2>/dev/null || true)
      tc_usr=""
      if [ -n "$swift_bin" ]; then tc_usr=$(dirname "$(dirname "$swift_bin")"); fi
      helper="${tc_usr:+$tc_usr/libexec/swift/pm/swiftpm-testing-helper}"
      xctest_helper="${tc_usr:+$tc_usr/libexec/swift/pm/swiftpm-xctest-helper}"
      dev_dir=$(xcode-select -p 2>/dev/null || true)
      plat="${dev_dir:+$dev_dir/Platforms/MacOSX.platform/Developer}"
    fi

    if [ "$cpus" -ge 3 ] && [ -x "$helper" ] && [ -x "$xctest_helper" ] && [ -d "$plat/Library/Frameworks" ] && [ -d "$plat/usr/lib" ]; then
      if [ -n "${RAVINE_SWIFT_BIN_DIR:-}" ]; then
        if [ ! -d "$RAVINE_SWIFT_BIN_DIR" ]; then
          echo "swift test: RAVINE_SWIFT_BIN_DIR is not a directory: $RAVINE_SWIFT_BIN_DIR" >&2
          exit 1
        fi
        bin_dir=$RAVINE_SWIFT_BIN_DIR
      else
        bin_dir=$(cd "$app" && swift build --show-bin-path -Xswiftc -warnings-as-errors) || exit 1
      fi

      targets_raw=$(swift_test_targets "$app/Package.swift") || exit 1
      while IFS= read -r tgt; do
        if [ -n "$tgt" ]; then targets+=("$tgt"); fi
      done <<< "$targets_raw"
      if [ "${#targets[@]}" -eq 0 ]; then
        echo "swift test: no test targets declared in $app/Package.swift" >&2
        exit 1
      fi

      for tgt in "${targets[@]}"; do
        bundle="$bin_dir/$tgt.xctest"
        exe="$bundle/Contents/MacOS/$tgt"
        if [ -d "$bundle" ] && [ -x "$exe" ]; then
          present_targets=$((present_targets + 1))
        elif [ -z "$missing_target_exe" ]; then
          missing_target_exe="$exe"
        fi
      done

      if [ "$present_targets" -eq "${#targets[@]}" ]; then
        layout="per-target"
      elif [ "$present_targets" -gt 0 ]; then
        echo "swift test: missing declared test bundle executable $missing_target_exe" >&2
        exit 1
      else
        pkg_name=$(swift_package_name "$app/Package.swift" 2>/dev/null || true)
        if [ -z "$pkg_name" ]; then
          echo "swift test: missing declared test bundle executable $missing_target_exe (and could not determine package name from $app/Package.swift)" >&2
          exit 1
        fi
        unified_name="${pkg_name}PackageTests"
        unified_bundle="$bin_dir/$unified_name.xctest"
        unified_exe="$unified_bundle/Contents/MacOS/$unified_name"
        if [ -d "$unified_bundle" ] && [ -x "$unified_exe" ]; then
          layout="unified"
        else
          echo "swift test: missing declared test bundle executable $missing_target_exe (and no unified bundle $unified_exe)" >&2
          exit 1
        fi
      fi

      export DYLD_FRAMEWORK_PATH="$plat/Library/Frameworks${DYLD_FRAMEWORK_PATH:+:$DYLD_FRAMEWORK_PATH}"
      export DYLD_LIBRARY_PATH="$plat/usr/lib${tc_usr:+:$tc_usr/lib/swift/macosx}${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
      i=0

      if [ "$layout" = "per-target" ]; then
        for tgt in "${targets[@]}"; do
          bundle="$bin_dir/$tgt.xctest"
          exe="$bundle/Contents/MacOS/$tgt"
          if [ "$tgt" = "RavineE2ETests" ]; then
            if [ "$cpus" -ge 6 ]; then
              e2e_shards=4
            else
              e2e_shards=2
            fi
            if e2e_ids=$(cd "$app" && "$helper" --test-bundle-path "$exe" "$exe" --list-tests --testing-library swift-testing 2>/dev/null) \
              && [ -n "$e2e_ids" ] \
              && e2e_spec=$(printf '%s\n' "$e2e_ids" | swift_test_shard_filters "$tgt" "$e2e_shards" 2>/dev/null); then
              shard_exps=()
              shard_pats=()
              while IFS=$'\t' read -r s_exp s_pat; do
                if [ -n "$s_exp" ] && [ -n "$s_pat" ]; then
                  shard_exps+=("$s_exp")
                  shard_pats+=("$s_pat")
                fi
              done <<< "$e2e_spec"
              shard_n=${#shard_exps[@]}
              if [ "$shard_n" -ge 2 ]; then
                e2e_sharded=1
                e2e_expected_total=0
                s=0
                while [ "$s" -lt "$shard_n" ]; do
                  s_exp=${shard_exps[$s]}
                  s_pat=${shard_pats[$s]}
                  e2e_expected_total=$((e2e_expected_total + s_exp))
                  names+=("$tgt[$((s + 1))/$shard_n]")
                  logs+=("$swift_test_dir/$i.log")
                  expected_counts+=("$s_exp")
                  job_kinds+=("swift-testing")
                  job_is_e2e_shard+=(1)
                  run_xc=0
                  if [ "$s" -eq $((shard_n - 1)) ]; then
                    run_xc=1
                    job_xc_count_files+=("$swift_test_dir/$i.xc.count")
                    job_xc_logs+=("$swift_test_dir/$i.xc.log")
                  else
                    job_xc_count_files+=("")
                    job_xc_logs+=("")
                  fi
                  if [ "$swift_test_use_pgid" -eq 1 ]; then set -m; fi
                  (
                    trap - EXIT INT TERM
                    cd "$app" || exit 1
                    if [ "$run_xc" -eq 1 ]; then
                      xc_rc=0
                      swift_run_xctest_bundle "$xctest_helper" "$bundle" "$swift_test_dir/$i.xc.json" "$swift_test_dir/$i.xc.count" >"$swift_test_dir/$i.xc.log" 2>&1 || xc_rc=$?
                      if [ "$xc_rc" -ne 0 ]; then
                        cat "$swift_test_dir/$i.xc.log"
                        exit "$xc_rc"
                      fi
                    fi
                    "$helper" --test-bundle-path "$exe" "$exe" --testing-library swift-testing --filter "$s_pat"
                  ) </dev/null >"$swift_test_dir/$i.log" 2>&1 &
                  swift_test_pids+=("$!")
                  if [ "$swift_test_use_pgid" -eq 1 ]; then set +m; fi
                  i=$((i + 1))
                  s=$((s + 1))
                done
                continue
              fi
            else
              echo "swift test: note: $tgt sharding unavailable; running unsharded" >&2
            fi
          fi
          names+=("$tgt")
          logs+=("$swift_test_dir/$i.log")
          expected_counts+=("")
          job_kinds+=("swift-testing")
          job_is_e2e_shard+=(0)
          job_xc_count_files+=("$swift_test_dir/$i.xc.count")
          job_xc_logs+=("$swift_test_dir/$i.xc.log")
          if [ "$swift_test_use_pgid" -eq 1 ]; then set -m; fi
          (
            trap - EXIT INT TERM
            cd "$app" || exit 1
            xc_rc=0
            swift_run_xctest_bundle "$xctest_helper" "$bundle" "$swift_test_dir/$i.xc.json" "$swift_test_dir/$i.xc.count" >"$swift_test_dir/$i.xc.log" 2>&1 || xc_rc=$?
            if [ "$xc_rc" -ne 0 ]; then
              cat "$swift_test_dir/$i.xc.log"
              exit "$xc_rc"
            fi
            "$helper" --test-bundle-path "$exe" "$exe" --testing-library swift-testing
          ) </dev/null >"$swift_test_dir/$i.log" 2>&1 &
          swift_test_pids+=("$!")
          if [ "$swift_test_use_pgid" -eq 1 ]; then set +m; fi
          i=$((i + 1))
        done
      else
        # Layout B: unified `<PkgName>PackageTests.xctest` bundle.
        list_err="$swift_test_dir/list.err"
        if ! all_ids=$(cd "$app" && "$helper" --test-bundle-path "$unified_exe" "$unified_exe" --list-tests --testing-library swift-testing 2>"$list_err"); then
          echo "swift test: failed to list Swift Testing tests in $unified_exe" >&2
          cat "$list_err" >&2
          exit 1
        fi
        part_out=$(printf '%s\n' "$all_ids" | swift_partition_unified_ids "$swift_test_dir" "${targets[@]}") || exit 1
        discovered_total=0
        while IFS=$'\t' read -r p_tgt p_cnt; do
          if [ -n "$p_tgt" ] && [ -n "$p_cnt" ]; then
            discovered_total=$((discovered_total + p_cnt))
          fi
        done <<< "$part_out"
        if [ "$discovered_total" -eq 0 ]; then
          echo "swift test: unified bundle $unified_exe discovered zero tests" >&2
          exit 1
        fi

        # Run XCTest discovery + execution once on the unified bundle concurrently with Swift Testing.
        xc_count_file="$swift_test_dir/xctest.count"
        names+=("$unified_name(XCTest)")
        logs+=("$swift_test_dir/$i.log")
        expected_counts+=("")
        job_kinds+=("xctest")
        job_is_e2e_shard+=(0)
        job_xc_count_files+=("$xc_count_file")
        job_xc_logs+=("$swift_test_dir/$i.log")
        if [ "$swift_test_use_pgid" -eq 1 ]; then set -m; fi
        (
          trap - EXIT INT TERM
          cd "$app" || exit 1
          swift_run_xctest_bundle "$xctest_helper" "$unified_bundle" "$swift_test_dir/xctest.json" "$xc_count_file"
        ) </dev/null >"$swift_test_dir/$i.log" 2>&1 &
        swift_test_pids+=("$!")
        if [ "$swift_test_use_pgid" -eq 1 ]; then set +m; fi
        i=$((i + 1))

        for tgt in "${targets[@]}"; do
          tgt_cnt=$(wc -l < "$swift_test_dir/ids.$tgt" | tr -d ' ')
          if [ "$tgt" = "RavineE2ETests" ]; then
            if [ "$cpus" -ge 6 ]; then
              e2e_shards=4
            else
              e2e_shards=2
            fi
            if e2e_spec=$(swift_test_shard_filters "$tgt" "$e2e_shards" < "$swift_test_dir/ids.$tgt" 2>/dev/null); then
              shard_exps=()
              shard_pats=()
              while IFS=$'\t' read -r s_exp s_pat; do
                if [ -n "$s_exp" ] && [ -n "$s_pat" ]; then
                  shard_exps+=("$s_exp")
                  shard_pats+=("$s_pat")
                fi
              done <<< "$e2e_spec"
              shard_n=${#shard_exps[@]}
              if [ "$shard_n" -ge 2 ]; then
                e2e_sharded=1
                e2e_expected_total=0
                s=0
                while [ "$s" -lt "$shard_n" ]; do
                  s_exp=${shard_exps[$s]}
                  s_pat=${shard_pats[$s]}
                  e2e_expected_total=$((e2e_expected_total + s_exp))
                  names+=("$tgt[$((s + 1))/$shard_n]")
                  logs+=("$swift_test_dir/$i.log")
                  expected_counts+=("$s_exp")
                  job_kinds+=("swift-testing")
                  job_is_e2e_shard+=(1)
                  job_xc_count_files+=("")
                  job_xc_logs+=("")
                  if [ "$swift_test_use_pgid" -eq 1 ]; then set -m; fi
                  (
                    trap - EXIT INT TERM
                    cd "$app" || exit 1
                    "$helper" --test-bundle-path "$unified_exe" "$unified_exe" --testing-library swift-testing --filter "$s_pat"
                  ) </dev/null >"$swift_test_dir/$i.log" 2>&1 &
                  swift_test_pids+=("$!")
                  if [ "$swift_test_use_pgid" -eq 1 ]; then set +m; fi
                  i=$((i + 1))
                  s=$((s + 1))
                done
                continue
              fi
            else
              echo "swift test: note: $tgt sharding unavailable; running unsharded" >&2
            fi
          fi
          escaped_tgt=$(swift_regex_escape "$tgt")
          names+=("$tgt")
          logs+=("$swift_test_dir/$i.log")
          expected_counts+=("$tgt_cnt")
          job_kinds+=("swift-testing")
          job_is_e2e_shard+=(0)
          job_xc_count_files+=("")
          job_xc_logs+=("")
          if [ "$swift_test_use_pgid" -eq 1 ]; then set -m; fi
          (
            trap - EXIT INT TERM
            cd "$app" || exit 1
            "$helper" --test-bundle-path "$unified_exe" "$unified_exe" --testing-library swift-testing --filter "^${escaped_tgt}\."
          ) </dev/null >"$swift_test_dir/$i.log" 2>&1 &
          swift_test_pids+=("$!")
          if [ "$swift_test_use_pgid" -eq 1 ]; then set +m; fi
          i=$((i + 1))
        done
      fi

      job_pids=("${swift_test_pids[@]}")
      i=0
      while [ "$i" -lt "${#job_pids[@]}" ]; do
        pid=${job_pids[$i]}
        tgt=${names[$i]}
        exp=${expected_counts[$i]}
        kind=${job_kinds[$i]}
        is_e2e=${job_is_e2e_shard[$i]}
        xc_cf=${job_xc_count_files[$i]}
        xc_log=${job_xc_logs[$i]}
        wait_rc=0
        wait "$pid" || wait_rc=$?
        swift_test_pids[$i]=""
        if [ "$wait_rc" -ne 0 ]; then
          echo "swift test failed ($tgt); what failed:" >&2
          swift_tests_failures "${logs[$i]}" >&2
          echo "the end of the run ($tgt):" >&2
          tail -n 60 "${logs[$i]}" >&2
          status=1
        else
          if [ "$kind" = "swift-testing" ]; then
            if ! summary=$(swift_tests_verdict "${logs[$i]}"); then
              echo "swift test verdict failed ($tgt):" >&2
              tail -n 60 "${logs[$i]}" >&2
              status=1
            else
              n=$(printf '%s\n' "$summary" | sed -E 's/^Test run with ([0-9]+) tests?.*/\1/')
              if [ -n "$exp" ] && [ "$n" -ne "$exp" ]; then
                echo "swift test count mismatch ($tgt): ran $n tests, expected $exp" >&2
                tail -n 60 "${logs[$i]}" >&2
                status=1
              else
                if [ "$is_e2e" -eq 1 ]; then
                  e2e_ran_total=$((e2e_ran_total + n))
                fi
                swift_testing_ran_total=$((swift_testing_ran_total + n))
                total=$((total + n))
                combined="${combined:+$combined; }$tgt: $summary"
              fi
            fi
          fi
          if [ -n "$xc_cf" ]; then
            xc_count=""
            if [ -f "$xc_cf" ]; then xc_count=$(cat "$xc_cf" 2>/dev/null || true); fi
            case "$xc_count" in
              '' | *[!0-9]*)
                echo "swift test xctest discovery failed ($tgt): missing or invalid count '$xc_count'" >&2
                tail -n 60 "$xc_log" >&2
                status=1
                ;;
              0)
                ;;
              *)
                if ! xc_summary=$(swift_xctest_verdict "$xc_log"); then
                  echo "swift test xctest verdict failed ($tgt):" >&2
                  tail -n 60 "$xc_log" >&2
                  status=1
                else
                  xc_ran=$(printf '%s\n' "$xc_summary" | sed -E 's/^Executed ([0-9]+) tests?.*/\1/')
                  if [ "$xc_ran" -lt "$xc_count" ]; then
                    echo "swift test xctest count mismatch ($tgt): ran $xc_ran tests, discovered $xc_count" >&2
                    tail -n 60 "$xc_log" >&2
                    status=1
                  else
                    total=$((total + xc_ran))
                    if [ "$kind" = "xctest" ]; then
                      combined="${combined:+$combined; }$tgt: $xc_summary"
                    else
                      combined="${combined:+$combined; }$tgt(XCTest): $xc_summary"
                    fi
                  fi
                fi
                ;;
            esac
          fi
        fi
        i=$((i + 1))
      done
      swift_test_pids=()
      if [ "$status" -eq 0 ] && [ "$e2e_sharded" -eq 1 ] && [ "$e2e_ran_total" -ne "$e2e_expected_total" ]; then
        echo "swift test shard total mismatch (RavineE2ETests): ran $e2e_ran_total tests, discovered $e2e_expected_total" >&2
        status=1
      fi
      if [ "$status" -eq 0 ] && [ "$layout" = "unified" ] && [ "$swift_testing_ran_total" -ne "$discovered_total" ]; then
        echo "swift test unified total mismatch: ran $swift_testing_ran_total Swift Testing tests, discovered $discovered_total" >&2
        status=1
      fi
      [ "$status" -eq 0 ] || exit "$status"
      printf 'swift test: %s\n' "$combined"
      if [ -n "$verdict_file" ]; then
        printf '%s\t%s\n' "$total" "swift test: $combined" >"$verdict_file"
      fi
    else
      local log="$swift_test_dir/serial.log"
      status=0
      if [ -n "${CI:-}" ]; then
        (cd "$app" && swift test --skip-build) 2>&1 | tee "$log" || status=${PIPESTATUS[0]}
      else
        (cd "$app" && swift test --skip-build) >"$log" 2>&1 || status=$?
      fi
      if [ "$status" -ne 0 ]; then
        echo "swift test failed; what failed:" >&2
        swift_tests_failures "$log" >&2
        echo "the end of the run:" >&2
        tail -n 60 "$log" >&2
        exit "$status"
      fi
      if ! summary=$(swift_tests_verdict "$log"); then
        tail -n 60 "$log" >&2
        exit 1
      fi
      printf 'swift test: %s\n' "$summary"
      if [ -n "$verdict_file" ]; then
        total=$(printf '%s\n' "$summary" | sed -E 's/^Test run with ([0-9]+) tests?.*/\1/')
        printf '%s\t%s\n' "$total" "swift test: $summary" >"$verdict_file"
      fi
    fi
  )
}

# swift_tests_selfcheck: the verdict, failure filter, manifest parser, sharder, and both SwiftPM
# bundle layouts (Layout A per-target bundles and Layout B unified `<PkgName>PackageTests` bundle)
# catch what they must (`check-must-catch-a-fault`).
swift_tests_selfcheck() {
  (
    local repo_root=${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}
    local dir dir_q log fake_pkg status=0 out i parsed pkg_name
    dir=$(mktemp -d "${TMPDIR:-/tmp}/ravine-app-selfcheck.XXXXXX") || exit 1
    dir_q=$(printf '%q' "$dir")
    trap "rm -rf $dir_q" EXIT
    trap "rm -rf $dir_q; exit 130" INT
    trap "rm -rf $dir_q; exit 143" TERM
    log="$dir/run.log"
    fake_pkg="$dir/Package.swift"
    swift_run() {
      printf '\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds\n'
      printf '◇ Test run started.\n'
      printf '%s\n' "$@"
    }
    taken() {
      swift_run "$@" >"$log"
      swift_tests_verdict "$log" >/dev/null 2>&1
    }
    taken '◇ Test "restore is skipped: the head holds" started.' 'engine: Test connection skipped.' \
      'engine: retried with 2 failures before succeeding' 'engine: summary with 1 test skipped in simulation' \
      '✔ Test "restore is skipped: the head holds" passed after 0.001 seconds.' '✔ Test a() passed after 0.001 seconds.' \
      '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' ||
      { echo "swift-tests.sh: a run whose every test passed was refused" >&2; status=1; }
    taken '✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run that held no test was taken" >&2; status=1; }
    taken '➜ Test b() skipped: "off"' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run with a skipped test was taken" >&2; status=1; }
    taken '➜ Suite S skipped.' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run with a skipped suite was taken" >&2; status=1; }
    taken '➜ Test c() was cancelled after 0.001 seconds: "not now"' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run with a cancelled test was taken" >&2; status=1; }
    taken '━ Test k() passed after 0.001 seconds with 1 known issue.' \
      '━ Test run with 2 tests in 1 suite passed after 0.001 seconds with 1 known issue.' &&
      { echo "swift-tests.sh: a run with a known issue was taken" >&2; status=1; }
    taken '✘ Test a() failed after 0.001 seconds with 1 issue.' '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run with a failed test was taken" >&2; status=1; }
    taken "Test Case '-[T.X testSkip]' skipped (0.001 seconds)." \
      '	 Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.001 (0.001) seconds' \
      '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run with an XCTest test skipped was taken" >&2; status=1; }
    taken "Test Case '-[T.X testFail]' failed (0.001 seconds)." \
      '	 Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.001) seconds' \
      '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run with a failed XCTest was taken" >&2; status=1; }
    taken 'XCTExpectFailure: matcher accepted Assertion Failure at T.swift:4: XCTAssertEqual failed: ("1") is not equal to ("2")' \
      "T.swift:4: Expected failure in -[T.X testKnown]: XCTAssertEqual failed: (\"1\") is not equal to (\"2\")Reason: (known bug)" \
      "Test Case '-[T.X testKnown]' passed (0.001 seconds)." \
      '	 Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds' \
      '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run with an XCTest expected failure was taken" >&2; status=1; }
    taken '✔ Test a() passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run with no summary was taken" >&2; status=1; }
    taken '✔ Test a() passed after 0.001 seconds.' 'engine: ✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' &&
      { echo "swift-tests.sh: a run whose only summary a test printed was taken" >&2; status=1; }

    # XCTest standalone verdict selfchecks (used for both Layout A and Layout B XCTest verification).
    printf 'app: mock report with 1 test skipped and with 2 failures in test fixture\n\t Executed 2 tests, with 0 failures (0 unexpected) in 0.003 (0.004) seconds\n' >"$log"
    swift_xctest_verdict "$log" >/dev/null 2>&1 ||
      { echo "swift-tests.sh: swift_xctest_verdict refused a passing XCTest summary with benign stdout" >&2; status=1; }
    printf '\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds\n' >"$log"
    swift_xctest_verdict "$log" >/dev/null 2>&1 &&
      { echo "swift-tests.sh: swift_xctest_verdict accepted 0 executed XCTests" >&2; status=1; }
    printf '\t Executed 2 tests, with 1 failure (0 unexpected) in 0.003 (0.004) seconds\n' >"$log"
    swift_xctest_verdict "$log" >/dev/null 2>&1 &&
      { echo "swift-tests.sh: swift_xctest_verdict accepted a failing XCTest summary" >&2; status=1; }
    printf '\t Executed 2 tests, with 1 test skipped and 1 failure (0 unexpected) in 0.003 (0.004) seconds\n' >"$log"
    swift_xctest_verdict "$log" >/dev/null 2>&1 &&
      { echo "swift-tests.sh: swift_xctest_verdict accepted a skipped+failing XCTest summary" >&2; status=1; }
    printf "Test Case '-[T.X testSkip]' skipped (0.001 seconds).\n\t Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.001 (0.001) seconds\n" >"$log"
    swift_xctest_verdict "$log" >/dev/null 2>&1 &&
      { echo "swift-tests.sh: swift_xctest_verdict accepted a skipped XCTest" >&2; status=1; }
    printf 'XCTExpectFailure: expected\n\t Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\n' >"$log"
    swift_xctest_verdict "$log" >/dev/null 2>&1 &&
      { echo "swift-tests.sh: swift_xctest_verdict accepted XCTExpectFailure" >&2; status=1; }

    : >"$log"
    for i in $(seq 1 100); do
      printf '◇ Test case passing 3 arguments from → "a", to → "b", error → badVersion at v to malformedManifestsAreRefused(from:to:error:) started.\n' >>"$log"
      printf '✔ Test case passing 3 arguments from → "a", to → "b", error → badVersion at v to malformedManifestsAreRefused(from:to:error:) passed after 0.001 seconds.\n' >>"$log"
    done
    printf 'engine: error: expected negative check\n' >>"$log"
    printf '\033[31m✘\033[0m Test foo() recorded an issue at T.swift:9:5: Expectation failed\n' >>"$log"
    printf '↳ first sync timed out\n' >>"$log"
    printf '✘ Test foo() failed after 5.001 seconds with 1 issue.\n' >>"$log"
    printf 'T.swift:4: error: -[T.X testBad] : XCTAssertEqual failed\n' >>"$log"
    printf "Test Case '-[T.X testBad]' failed (0.002 seconds).\n" >>"$log"
    printf 'error: no tests found\n' >>"$log"
    printf 'App.swift:12: Fatal error: unexpected nil\n' >>"$log"
    out=$(swift_tests_failures "$log")
    if printf '%s\n' "$out" | grep -qE '^(◇|✔|➜) |engine: error:'; then
      echo "swift-tests.sh: swift_tests_failures kept a progress or benign log line" >&2
      status=1
    fi
    for i in 'Test foo() recorded an issue' '↳ first sync timed out' 'Test foo() failed' \
      'T.swift:4: error:' "Test Case '-[T.X testBad]' failed" 'error: no tests found' 'Fatal error: unexpected nil'; do
      if ! printf '%s\n' "$out" | grep -Fq "$i"; then
        echo "swift-tests.sh: swift_tests_failures missed: $i" >&2
        status=1
      fi
    done

    cat >"$fake_pkg" <<'EOF'
// Package(name: "CommentedOutPkg")
/* outer /* inner */ Package(name: "BlockCommentPkg") */
let package = Package(
    /* inline */ name: "FakePkg",
    targets: [
        // .testTarget(name: "CommentedOutTests"),
        /* outer /* inner */ .testTarget(name: "BlockCommentTests"), */
        .testTarget(
            name: "AlphaTests",
            dependencies: []
        ),
        .testTarget(name: "BetaTests"),
    ]
)
EOF
    parsed=$(swift_test_targets "$fake_pkg" | tr '\n' ',')
    if [ "$parsed" != "AlphaTests,BetaTests," ]; then
      echo "swift-tests.sh: swift_test_targets parsed '$parsed', expected 'AlphaTests,BetaTests,'" >&2
      status=1
    fi
    pkg_name=$(swift_package_name "$fake_pkg")
    if [ "$pkg_name" != "FakePkg" ]; then
      echo "swift-tests.sh: swift_package_name parsed '$pkg_name', expected 'FakePkg'" >&2
      status=1
    fi
    printf 'let package = Package(targets: [])\n' >"$fake_pkg"
    if swift_test_targets "$fake_pkg" >/dev/null 2>&1; then
      echo "swift-tests.sh: swift_test_targets accepted a manifest with zero test targets" >&2
      status=1
    fi
    if swift_package_name "$fake_pkg" >/dev/null 2>&1; then
      echo "swift-tests.sh: swift_package_name accepted a manifest with no name" >&2
      status=1
    fi
    parsed=$(swift_test_targets "$repo_root/app/Package.swift" | tr '\n' ',')
    if [ -z "$parsed" ] || ! printf '%s' "$parsed" | grep -Fq 'RavineAppTests,'; then
      echo "swift-tests.sh: swift_test_targets failed on app/Package.swift (got '$parsed')" >&2
      status=1
    fi
    pkg_name=$(swift_package_name "$repo_root/app/Package.swift")
    if [ "$pkg_name" != "Ravine" ]; then
      echo "swift-tests.sh: swift_package_name failed on app/Package.swift (got '$pkg_name')" >&2
      status=1
    fi

    local shard_out shard_counts shard_lines
    shard_out=$(printf '%s\n' \
      'RavineE2ETests.S/a()' \
      'RavineE2ETests.S/b(x:)' \
      'RavineE2ETests.S/c()' \
      'RavineE2ETests.S/d()' \
      'RavineE2ETests.S/e()' | swift_test_shard_filters RavineE2ETests 3) || {
      echo "swift-tests.sh: swift_test_shard_filters failed on valid 5-test input" >&2
      status=1
    }
    shard_counts=$(printf '%s\n' "$shard_out" | cut -f1 | tr '\n' ',')
    if [ "$shard_counts" != "2,2,1," ]; then
      echo "swift-tests.sh: swift_test_shard_filters counts '$shard_counts', expected '2,2,1,'" >&2
      status=1
    fi
    if ! printf '%s\n' "$shard_out" | grep -Fq '^(RavineE2ETests\.S/a\(\)|RavineE2ETests\.S/d\(\))(/|$)'; then
      echo "swift-tests.sh: swift_test_shard_filters produced unexpected anchored regex: $shard_out" >&2
      status=1
    fi
    shard_lines=$(printf '%s\n' 'RavineE2ETests.S/a()' 'RavineE2ETests.S/b()' | swift_test_shard_filters RavineE2ETests 4 | wc -l | tr -d ' ')
    if [ "$shard_lines" != "2" ]; then
      echo "swift-tests.sh: swift_test_shard_filters did not cap shard count to test count (got $shard_lines)" >&2
      status=1
    fi
    if printf '' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "swift-tests.sh: swift_test_shard_filters accepted empty input" >&2
      status=1
    fi
    if printf '%s\n' 'RavineE2ETests.S/a()' 'RavineE2ETests.S/a()' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "swift-tests.sh: swift_test_shard_filters accepted duplicate test IDs" >&2
      status=1
    fi
    if printf '%s\n' 'OtherTarget.S/a()' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "swift-tests.sh: swift_test_shard_filters accepted foreign target test ID" >&2
      status=1
    fi
    if printf '%s\n' 'RavineE2ETests.S' 'RavineE2ETests.S!' 'RavineE2ETests.S/a()' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "swift-tests.sh: swift_test_shard_filters accepted /-prefix collision" >&2
      status=1
    fi
    if printf '%s\n' 'RavineE2ETests.S/f()' 'RavineE2ETests.S/f()/File.swift:12:6' | swift_test_shard_filters RavineE2ETests 2 >/dev/null 2>&1; then
      echo "swift-tests.sh: swift_test_shard_filters accepted overload /-prefix collision" >&2
      status=1
    fi

    # End-to-end Layout A (per-target bundles) and Layout B (unified bundle) selfchecks.
    local mock_plat="$dir/plat" mock_app="$dir/app" mock_bin="$dir/bin" mock_tools="$dir/tools"
    local mock_helper="$mock_tools/swiftpm-testing-helper"
    local mock_xc_helper="$mock_tools/swiftpm-xctest-helper"
    local mock_xctest="$mock_tools/xctest"
    local calls_file="$dir/calls.log" verdict_file="$dir/verdict" v_line v_cnt
    mkdir -p "$mock_plat/Library/Frameworks" "$mock_plat/usr/lib" "$mock_app" "$mock_tools"

    cat >"$mock_app/Package.swift" <<'EOF'
let package = Package(
    name: "Ravine",
    targets: [
        .testTarget(name: "RavineClientTests"),
        .testTarget(name: "RavineAppTests"),
        .testTarget(name: "RavineE2ETests"),
    ]
)
EOF

    cat >"$mock_helper" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
bundle_exe=""
list_mode=0
filter=""
while [ $# -gt 0 ]; do
  case "$1" in
    --test-bundle-path) bundle_exe=$2; shift 2 ;;
    --list-tests) list_mode=1; shift ;;
    --testing-library) shift 2 ;;
    --filter) filter=$2; shift 2 ;;
    *) shift ;;
  esac
done
ids_file="${bundle_exe}.ids"
if [ -n "${MOCK_CALLS_LOG:-}" ]; then
  printf 'helper\t%s\tlist=%s\tfilter=%s\n' "$(basename "$bundle_exe")" "$list_mode" "$filter" >>"$MOCK_CALLS_LOG"
fi
if [ "${MOCK_LIST_FAIL:-0}" = "1" ] && [ "$list_mode" -eq 1 ]; then
  echo "mock list-tests failed" >&2
  exit 1
fi
if [ "$list_mode" -eq 1 ]; then
  cat "$ids_file"
  exit 0
fi
matched=$(perl -e '
  use strict;
  use warnings;
  my ($file, $pat) = @ARGV;
  open my $fh, "<", $file or die $!;
  my $n = 0;
  while (my $line = <$fh>) {
    $line =~ s/\r?\n$//;
    next if $line eq "";
    if ($pat eq "" || $line =~ /$pat/) { $n++; }
  }
  print "$n\n";
' "$ids_file" "$filter")
if [ "${MOCK_DROP_ONE_E2E:-0}" = "1" ] && printf '%s' "$filter" | grep -q 'RavineE2ETests'; then
  matched=$((matched > 0 ? matched - 1 : 0))
fi
printf '◇ Test run started.\n'
printf '✔ Test run with %s tests in 1 suite passed after 0.001 seconds.\n' "$matched"
EOF
    chmod +x "$mock_helper"

    cat >"$mock_xc_helper" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
bundle=$1
out_json=$2
if [ -n "${MOCK_CALLS_LOG:-}" ]; then
  printf 'xctest_helper\t%s\n' "$(basename "$bundle")" >>"$MOCK_CALLS_LOG"
fi
case "${MOCK_XC_MODE:-empty}" in
  empty) printf '{"name":"All Tests","tests":[]}\n' >"$out_json" ;;
  empty_suite) printf '{"name":"All Tests","tests":[{"name":"EmptySuite","tests":[]}]}\n' >"$out_json" ;;
  one) printf '{"name":"All Tests","tests":[{"name":"LegacySuite","tests":[{"name":"testOne"}]}]}\n' >"$out_json" ;;
  nested_two) printf '{"name":"All Tests","tests":[{"name":"Bundle.xctest","tests":[{"name":"SuiteA","tests":[{"name":"testOne"},{"name":"testTwo"}]}]}]}\n' >"$out_json" ;;
  badjson) printf '{"name":"All Tests"}\n' >"$out_json" ;;
  fail) echo "mock xctest discovery failed" >&2; exit 1 ;;
esac
EOF
    chmod +x "$mock_xc_helper"

    cat >"$mock_xctest" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
bundle=$1
if [ -n "${MOCK_CALLS_LOG:-}" ]; then
  printf 'xctest\t%s\n' "$(basename "$bundle")" >>"$MOCK_CALLS_LOG"
fi
case "${MOCK_XCTEST_RUN:-pass}" in
  pass)
    printf "Test Case '-[LegacySuite testOne]' passed (0.001 seconds).\n"
    printf '\t Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\n'
    ;;
  two)
    printf "Test Case '-[SuiteA testOne]' passed (0.001 seconds).\n"
    printf "Test Case '-[SuiteA testTwo]' passed (0.001 seconds).\n"
    printf '\t Executed 2 tests, with 0 failures (0 unexpected) in 0.002 (0.002) seconds\n'
    ;;
  zero)
    printf '\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds\n'
    ;;
  skip)
    printf "Test Case '-[LegacySuite testOne]' skipped (0.001 seconds).\n"
    printf '\t Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.001 (0.001) seconds\n'
    ;;
  fail)
    printf "Test Case '-[LegacySuite testOne]' failed (0.001 seconds).\n"
    printf '\t Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.001) seconds\n'
    exit 1
    ;;
esac
EOF
    chmod +x "$mock_xctest"

    make_bundle() {
      local bdir=$1 bname=$2
      shift 2
      mkdir -p "$bdir/$bname.xctest/Contents/MacOS"
      printf '#!/bin/sh\nexit 0\n' >"$bdir/$bname.xctest/Contents/MacOS/$bname"
      chmod +x "$bdir/$bname.xctest/Contents/MacOS/$bname"
      printf '%s\n' "$@" >"$bdir/$bname.xctest/Contents/MacOS/$bname.ids"
    }

    run_mock_swift_tests() {
      RAVINE_SWIFT_TEST_CPUS=6 \
      RAVINE_SWIFT_TESTING_HELPER="$mock_helper" \
      RAVINE_SWIFT_XCTEST_HELPER="$mock_xc_helper" \
      RAVINE_SWIFT_XCTEST_BIN="$mock_xctest" \
      RAVINE_SWIFT_PLATFORM_DIR="$mock_plat" \
      RAVINE_SWIFT_BIN_DIR="$mock_bin" \
      MOCK_CALLS_LOG="$calls_file" \
      swift_tests "$mock_app" "$verdict_file"
    }

    # Layout A: all per-target bundles present -> passes with E2E sharding (4 shards) and exact total (10).
    rm -rf "$mock_bin" "$calls_file" "$verdict_file" && mkdir -p "$mock_bin"
    make_bundle "$mock_bin" RavineClientTests 'RavineClientTests.S/a()' 'RavineClientTests.S/b()'
    make_bundle "$mock_bin" RavineAppTests 'RavineAppTests.S/a()' 'RavineAppTests.S/b()' 'RavineAppTests.S/c()'
    make_bundle "$mock_bin" RavineE2ETests \
      'RavineE2ETests.S/e1()' 'RavineE2ETests.S/e2()' 'RavineE2ETests.S/e3()' 'RavineE2ETests.S/e4()' 'RavineE2ETests.S/e5()'
    if ! run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout A (per-target bundles) failed on valid fixture" >&2
      status=1
    else
      v_line=$(cat "$verdict_file" 2>/dev/null || true)
      v_cnt=${v_line%%$'\t'*}
      if [ "$v_cnt" != "10" ]; then
        echo "swift-tests.sh: Layout A reported total '$v_cnt', expected '10'" >&2
        status=1
      fi
    fi

    # Layout A with empty XCTest suite (0 leaf tests) must NOT run xctest and keeps total = 10.
    rm -f "$calls_file" "$verdict_file"
    if ! MOCK_XC_MODE=empty_suite run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout A failed on empty XCTest suite" >&2
      status=1
    else
      if grep -q $'^xctest\t' "$calls_file"; then
        echo "swift-tests.sh: Layout A invoked xctest when discovery had only an empty suite" >&2
        status=1
      fi
    fi

    # Layout A with nested leaf XCTests (2 leaf tests per bundle * 3 bundles = 6 XCTests) passes with total = 16.
    rm -f "$calls_file" "$verdict_file"
    if ! MOCK_XC_MODE=nested_two MOCK_XCTEST_RUN=two run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout A refused valid nested leaf XCTests" >&2
      status=1
    else
      v_line=$(cat "$verdict_file" 2>/dev/null || true)
      v_cnt=${v_line%%$'\t'*}
      if [ "$v_cnt" != "16" ]; then
        echo "swift-tests.sh: Layout A with 6 leaf XCTests reported total '$v_cnt', expected '16'" >&2
        status=1
      fi
    fi

    # Layout A XCTest enforcement: 0 executed, under-executed, skipped, failing, or bad JSON MUST fail closed!
    if MOCK_XC_MODE=one MOCK_XCTEST_RUN=zero run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout A accepted xc_count > 0 that executed 0 XCTests" >&2
      status=1
    fi
    if MOCK_XC_MODE=nested_two MOCK_XCTEST_RUN=pass run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout A accepted 1 executed XCTest when 2 leaf XCTests were discovered" >&2
      status=1
    fi
    if MOCK_XC_MODE=one MOCK_XCTEST_RUN=skip run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout A accepted a skipped XCTest" >&2
      status=1
    fi
    if MOCK_XC_MODE=one MOCK_XCTEST_RUN=fail run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout A accepted a failing XCTest" >&2
      status=1
    fi
    if MOCK_XC_MODE=badjson run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout A accepted invalid xctest discovery JSON" >&2
      status=1
    fi

    # Partial Layout A (missing RavineAppTests.xctest) MUST fail closed even if a stale unified bundle exists!
    rm -rf "$mock_bin/RavineAppTests.xctest" "$calls_file" "$verdict_file"
    make_bundle "$mock_bin" RavinePackageTests \
      'RavineClientTests.S/a()' 'RavineAppTests.S/a()' 'RavineE2ETests.S/e1()'
    if run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: partial Layout A with stale unified bundle was accepted instead of failing closed" >&2
      status=1
    fi

    # Empty bin_dir (neither Layout A nor Layout B) MUST fail closed!
    rm -rf "$mock_bin" "$calls_file" "$verdict_file" && mkdir -p "$mock_bin"
    if run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: empty bin_dir with no test bundles was accepted" >&2
      status=1
    fi

    # Wrong unified package name (`OtherPackageTests.xctest`) MUST fail closed!
    make_bundle "$mock_bin" OtherPackageTests \
      'RavineClientTests.S/a()' 'RavineAppTests.S/a()' 'RavineE2ETests.S/e1()'
    if run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: unified bundle with mismatched package name was accepted" >&2
      status=1
    fi

    # Layout B: unified `RavinePackageTests.xctest` -> verifies --list-tests, per-target filters,
    # E2E sharding (4 shards), single xctest_helper call, and exact total count (10).
    rm -rf "$mock_bin" "$calls_file" "$verdict_file" && mkdir -p "$mock_bin"
    make_bundle "$mock_bin" RavinePackageTests \
      'RavineClientTests.S/a()' 'RavineClientTests.S/b()' \
      'RavineAppTests.S/a()' 'RavineAppTests.S/b()' 'RavineAppTests.S/c()' \
      'RavineE2ETests.S/e1()' 'RavineE2ETests.S/e2()' 'RavineE2ETests.S/e3()' 'RavineE2ETests.S/e4()' 'RavineE2ETests.S/e5()'
    if ! run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B (unified bundle) failed on valid fixture" >&2
      status=1
    else
      v_line=$(cat "$verdict_file" 2>/dev/null || true)
      v_cnt=${v_line%%$'\t'*}
      if [ "$v_cnt" != "10" ]; then
        echo "swift-tests.sh: Layout B reported total '$v_cnt', expected '10'" >&2
        status=1
      fi
      if ! grep -Fq $'helper\tRavinePackageTests\tlist=1\tfilter=' "$calls_file"; then
        echo "swift-tests.sh: Layout B did not call --list-tests on RavinePackageTests" >&2
        status=1
      fi
      if ! grep -Fq $'helper\tRavinePackageTests\tlist=0\tfilter=^RavineClientTests\\.' "$calls_file" \
        || ! grep -Fq $'helper\tRavinePackageTests\tlist=0\tfilter=^RavineAppTests\\.' "$calls_file"; then
        echo "swift-tests.sh: Layout B did not run non-E2E targets with anchored target filters" >&2
        status=1
      fi
      local e2e_calls xc_calls
      e2e_calls=$(grep -c 'filter=\^(RavineE2ETests\\.' "$calls_file" || true)
      if [ "$e2e_calls" -ne 4 ]; then
        echo "swift-tests.sh: Layout B ran $e2e_calls E2E shards, expected 4" >&2
        status=1
      fi
      xc_calls=$(grep -c $'^xctest_helper\tRavinePackageTests\.xctest$' "$calls_file" || true)
      if [ "$xc_calls" -ne 1 ]; then
        echo "swift-tests.sh: Layout B called xctest_helper $xc_calls times, expected 1" >&2
        status=1
      fi
    fi

    # Layout B on a 3-CPU host (e.g. GitHub Actions macos-26) shards RavineE2ETests into 2 shards.
    rm -f "$calls_file" "$verdict_file"
    if ! RAVINE_SWIFT_TEST_CPUS=3 \
      RAVINE_SWIFT_TESTING_HELPER="$mock_helper" \
      RAVINE_SWIFT_XCTEST_HELPER="$mock_xc_helper" \
      RAVINE_SWIFT_XCTEST_BIN="$mock_xctest" \
      RAVINE_SWIFT_PLATFORM_DIR="$mock_plat" \
      RAVINE_SWIFT_BIN_DIR="$mock_bin" \
      MOCK_CALLS_LOG="$calls_file" \
      swift_tests "$mock_app" "$verdict_file" >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B on 3-CPU host failed" >&2
      status=1
    else
      e2e_calls=$(grep -c 'filter=\^(RavineE2ETests\\.' "$calls_file" || true)
      if [ "$e2e_calls" -ne 2 ]; then
        echo "swift-tests.sh: Layout B on 3-CPU host ran $e2e_calls E2E shards, expected 2" >&2
        status=1
      fi
    fi

    # Layout B with E2E shard count mismatch MUST fail closed!
    rm -f "$calls_file" "$verdict_file"
    if MOCK_DROP_ONE_E2E=1 run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted an E2E shard count mismatch" >&2
      status=1
    fi

    # Layout B with empty XCTest suite -> 0 leaf tests, xctest not called, total = 10.
    rm -f "$calls_file" "$verdict_file"
    if ! MOCK_XC_MODE=empty_suite run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B failed on empty XCTest suite" >&2
      status=1
    else
      if grep -q $'^xctest\t' "$calls_file"; then
        echo "swift-tests.sh: Layout B invoked xctest when discovery had only an empty suite" >&2
        status=1
      fi
    fi

    # Layout B with 1 passing XCTest -> passes with total = 11 (10 Swift Testing + 1 XCTest).
    rm -f "$calls_file" "$verdict_file"
    if ! MOCK_XC_MODE=one MOCK_XCTEST_RUN=pass run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B refused a valid unified bundle with 1 passing XCTest" >&2
      status=1
    else
      v_line=$(cat "$verdict_file" 2>/dev/null || true)
      v_cnt=${v_line%%$'\t'*}
      if [ "$v_cnt" != "11" ]; then
        echo "swift-tests.sh: Layout B with 1 XCTest reported total '$v_cnt', expected '11'" >&2
        status=1
      fi
    fi

    # Layout B with 2 nested leaf XCTests -> passes with total = 12, fails if 0 or only 1 executed.
    rm -f "$calls_file" "$verdict_file"
    if ! MOCK_XC_MODE=nested_two MOCK_XCTEST_RUN=two run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B refused a valid unified bundle with 2 nested leaf XCTests" >&2
      status=1
    else
      v_line=$(cat "$verdict_file" 2>/dev/null || true)
      v_cnt=${v_line%%$'\t'*}
      if [ "$v_cnt" != "12" ]; then
        echo "swift-tests.sh: Layout B with 2 leaf XCTests reported total '$v_cnt', expected '12'" >&2
        status=1
      fi
    fi
    if MOCK_XC_MODE=nested_two MOCK_XCTEST_RUN=zero run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted xc_count > 0 that executed 0 XCTests" >&2
      status=1
    fi
    if MOCK_XC_MODE=nested_two MOCK_XCTEST_RUN=pass run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted 1 executed XCTest when 2 leaf XCTests were discovered" >&2
      status=1
    fi

    # Layout B with skipped XCTest, failing XCTest, or failing/invalid xctest discovery MUST fail closed!
    if MOCK_XC_MODE=one MOCK_XCTEST_RUN=skip run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted a skipped XCTest" >&2
      status=1
    fi
    if MOCK_XC_MODE=one MOCK_XCTEST_RUN=fail run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted a failing XCTest" >&2
      status=1
    fi
    if MOCK_XC_MODE=badjson run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted invalid xctest discovery JSON" >&2
      status=1
    fi
    if MOCK_XC_MODE=fail run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted failing xctest discovery" >&2
      status=1
    fi
    if MOCK_LIST_FAIL=1 run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted failing --list-tests" >&2
      status=1
    fi

    # Bash 3.2 `set -eu -o pipefail` exit-trap check: sourcing common.sh + swift-tests.sh and
    # running swift_tests must exit cleanly with zero unbound-variable stderr messages.
    local trap_err="$dir/trap.err"
    rm -f "$calls_file" "$verdict_file" "$trap_err"
    if ! RAVINE_SWIFT_TEST_CPUS=6 \
      RAVINE_SWIFT_TESTING_HELPER="$mock_helper" \
      RAVINE_SWIFT_XCTEST_HELPER="$mock_xc_helper" \
      RAVINE_SWIFT_XCTEST_BIN="$mock_xctest" \
      RAVINE_SWIFT_PLATFORM_DIR="$mock_plat" \
      RAVINE_SWIFT_BIN_DIR="$mock_bin" \
      /bin/bash -eu -o pipefail -c '
        RAVINE_NO_TRAPS=1 source "$1/tools/ci/common.sh"
        source "$1/tools/ci/lib/swift-tests.sh"
        swift_tests "$2" "$3" >/dev/null
      ' _ "$repo_root" "$mock_app" "$verdict_file" 2>"$trap_err"; then
      echo "swift-tests.sh: /bin/bash -eu -o pipefail swift_tests trap check failed:" >&2
      cat "$trap_err" >&2
      status=1
    elif grep -q 'unbound variable' "$trap_err"; then
      echo "swift-tests.sh: /bin/bash -eu -o pipefail exit trap hit unbound variable:" >&2
      cat "$trap_err" >&2
      status=1
    fi

    # Layout B missing tests for one declared target (`RavineAppTests`) MUST fail closed!
    rm -rf "$mock_bin" && mkdir -p "$mock_bin"
    make_bundle "$mock_bin" RavinePackageTests \
      'RavineClientTests.S/a()' 'RavineE2ETests.S/e1()' 'RavineE2ETests.S/e2()'
    if run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted unified bundle missing tests for declared target RavineAppTests" >&2
      status=1
    fi

    # Layout B containing an undeclared target ID MUST fail closed!
    rm -rf "$mock_bin" && mkdir -p "$mock_bin"
    make_bundle "$mock_bin" RavinePackageTests \
      'RavineClientTests.S/a()' 'RavineAppTests.S/a()' 'RavineE2ETests.S/e1()' 'UndeclaredTests.S/x()'
    if run_mock_swift_tests >/dev/null 2>&1; then
      echo "swift-tests.sh: Layout B accepted unified bundle containing undeclared target ID" >&2
      status=1
    fi

    exit "$status"
  )
}
