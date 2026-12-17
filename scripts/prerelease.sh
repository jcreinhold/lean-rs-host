#!/usr/bin/env bash
# scripts/prerelease.sh — run every pre-release gate locally.
#
# This script is the local mirror of `.github/workflows/release.yml`'s
# `verify` job: it pins the workspace to a single Lean toolchain,
# builds the Lake packages, exports `LEAN_SYSROOT`, then runs the same
# Rust gates CI runs (fmt, clippy, actionlint, nextest, doc tests,
# loader regressions, rustdoc, the docs.rs simulation and the public-API
# baseline diff).
#
# Two modes:
#
#   * Host mode (default): runs against whichever Rust + elan + Lean
#     toolchains are already on `PATH`. Fast for iterative work.
#   * Docker mode (`--docker`): builds the
#     `scripts/Dockerfile.prerelease` image (cached) and re-executes
#     this script inside it. The container's environment matches the
#     Ubuntu-24.04 `ubuntu-latest` cell in CI bit-for-bit.
#
# Failures print the failing gate's name and exit non-zero. The
# `lean-toolchain` files are pinned/restored under a trap, so an
# interrupted run leaves no on-disk drift.
#
# Usage:
#   scripts/prerelease.sh                  # all gates, host mode
#   scripts/prerelease.sh --docker         # all gates, in container
#   scripts/prerelease.sh --docker --docker-platform linux/amd64
#                                          # CI-exact (slow on Apple Silicon)
#   scripts/prerelease.sh --quick          # skip public-API diff
#   scripts/prerelease.sh --no-publicapi   # skip public-API diff
#   scripts/prerelease.sh --lean-version X.Y.Z   # try a bump candidate
#   scripts/prerelease.sh --help

set -euo pipefail

# -- defaults ---------------------------------------------------------------

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
if [[ $(<"$REPO_ROOT/lean-toolchain") =~ ^leanprover/lean4:v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
	DEFAULT_LEAN_VERSION="${BASH_REMATCH[1]}"
else
	printf 'Invalid Lean release pin in %s/lean-toolchain\n' "$REPO_ROOT" >&2
	exit 2
fi

LEAN_VERSION="$DEFAULT_LEAN_VERSION"
RUN_PUBLIC_API=1
USE_DOCKER=0
DOCKER_PLATFORM=""

DOCKERFILE="$REPO_ROOT/scripts/Dockerfile.prerelease"
DOCKER_IMAGE_TAG="lean-rs-host-prerelease"

# Default docker platform: match the host architecture so the
# container runs natively. Apple Silicon → linux/arm64, Intel/AMD →
# linux/amd64. CI runs on linux/amd64 (ubuntu-latest); pass
# `--docker-platform linux/amd64` explicitly on Apple Silicon for a
# CI-exact reproduction (slow because of QEMU emulation, and certain
# timing- or syscall-sensitive tests behave differently under QEMU).
case "$(uname -m)" in
arm64 | aarch64) HOST_DOCKER_PLATFORM="linux/arm64" ;;
x86_64 | amd64) HOST_DOCKER_PLATFORM="linux/amd64" ;;
*) HOST_DOCKER_PLATFORM="" ;;
esac

# -- logging ----------------------------------------------------------------

# ANSI styling, suppressed when stdout is not a TTY (CI logs, redirects).
if [[ -t 1 ]]; then
	BOLD=$'\033[1m'
	GREEN=$'\033[32m'
	RED=$'\033[31m'
	YELLOW=$'\033[33m'
	RESET=$'\033[0m'
else
	BOLD=""
	GREEN=""
	RED=""
	YELLOW=""
	RESET=""
fi

log_step() { printf '\n%s==>%s %s%s%s\n' "$BOLD" "$RESET" "$BOLD" "$*" "$RESET"; }
log_ok() { printf '%s✓%s %s\n' "$GREEN" "$RESET" "$*"; }
log_warn() { printf '%s!%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
log_err() { printf '%s✗%s %s\n' "$RED" "$RESET" "$*" >&2; }

# -- arg parsing ------------------------------------------------------------

usage() {
	sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
	case "$1" in
	--docker)
		USE_DOCKER=1
		shift
		;;
	--no-publicapi)
		RUN_PUBLIC_API=0
		shift
		;;
	--quick)
		RUN_PUBLIC_API=0
		shift
		;;
	--lean-version)
		if [[ $# -lt 2 ]]; then
			log_err "--lean-version requires a value"
			exit 2
		fi
		LEAN_VERSION="$2"
		shift 2
		;;
	--lean-version=*)
		LEAN_VERSION="${1#*=}"
		shift
		;;
	--docker-platform)
		if [[ $# -lt 2 ]]; then
			log_err "--docker-platform requires a value"
			exit 2
		fi
		DOCKER_PLATFORM="$2"
		shift 2
		;;
	--docker-platform=*)
		DOCKER_PLATFORM="${1#*=}"
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		log_err "unknown argument: $1"
		usage >&2
		exit 2
		;;
	esac
done

# -- docker entrypoint ------------------------------------------------------

# When `--docker` is set, build the image (cached on the Dockerfile +
# build args) and re-exec this script inside a container that mounts
# the repo. The recursive call drops `--docker`; everything else flows
# through verbatim.
if [[ "$USE_DOCKER" == 1 ]]; then
	if ! command -v docker >/dev/null 2>&1; then
		log_err "docker not found on PATH"
		exit 2
	fi
	if [[ ! -f "$DOCKERFILE" ]]; then
		log_err "Dockerfile not found at $DOCKERFILE"
		exit 2
	fi

	platform="${DOCKER_PLATFORM:-$HOST_DOCKER_PLATFORM}"
	if [[ -z "$platform" ]]; then
		log_err "could not determine docker platform (uname -m: $(uname -m)); pass --docker-platform"
		exit 2
	fi
	# Volume names include the platform so a switch between amd64
	# and arm64 cleanly starts a fresh build cache instead of
	# tripping on mixed-arch artifacts.
	platform_tag="${platform//\//-}"

	log_step "Building Docker image (Lean ${LEAN_VERSION}, ${platform})"
	docker build \
		--platform "$platform" \
		--file "$DOCKERFILE" \
		--build-arg "LEAN_VERSION=${LEAN_VERSION}" \
		--tag "${DOCKER_IMAGE_TAG}:${LEAN_VERSION}-${platform_tag}" \
		"$REPO_ROOT/scripts"

	# The host repo is bind-mounted read-only at /repo-source; on
	# entry the container rsyncs into a writable /workspace volume,
	# excluding target/ and every .lake/ (build artifacts whose
	# embedded paths and architecture would otherwise leak from the
	# host into the container — host macOS .dylibs masquerading as
	# Linux .so files, /Users/... paths baked into compiled test
	# fixtures, etc.). cargo caches stay on dedicated volumes so
	# incremental compilation survives across invocations.
	args=("--lean-version" "$LEAN_VERSION")
	[[ "$RUN_PUBLIC_API" == 0 ]] && args+=("--no-publicapi")

	log_step "Running pre-release gates inside container (${platform})"
	# shellcheck disable=SC2016 # the $@ inside the bash -c body is
	# expanded inside the container, not by this shell.
	exec docker run --rm \
		--init \
		--platform "$platform" \
		--workdir /workspace \
		--mount "type=bind,source=${REPO_ROOT},target=/repo-source,readonly" \
		--mount "type=volume,source=lean-rs-host-prerelease-workspace-${platform_tag},target=/workspace" \
		--mount "type=volume,source=lean-rs-host-prerelease-cargo-registry-${platform_tag},target=/root/.cargo/registry" \
		--mount "type=volume,source=lean-rs-host-prerelease-cargo-git-${platform_tag},target=/root/.cargo/git" \
		"${DOCKER_IMAGE_TAG}:${LEAN_VERSION}-${platform_tag}" \
		bash -c '
			set -euo pipefail
			rsync -a --delete \
				--exclude=target \
				--exclude=.lake \
				/repo-source/ /workspace/
			exec bash /workspace/scripts/prerelease.sh "$@"
		' -- "${args[@]}"
fi

# -- host preflight ---------------------------------------------------------

cd "$REPO_ROOT"

require_cmd() {
	if ! command -v "$1" >/dev/null 2>&1; then
		log_err "required command not found: $1${2:+ ($2)}"
		exit 2
	fi
}

require_cmd cargo "install via https://rustup.rs"
require_cmd rustup
require_cmd cargo-nextest "cargo install cargo-nextest --locked"
require_cmd lake "install via elan + leanprover/lean4"
require_cmd lean
require_cmd python3
require_cmd git

OS_KIND="$(uname -s)"
case "$OS_KIND" in
Linux | Darwin) ;;
*)
	log_err "unsupported OS: $OS_KIND (Linux and Darwin only)"
	exit 2
	;;
esac

# Select the release before changing any checkout pins.
if ! LEAN_SYSROOT=$("$REPO_ROOT/scripts/lean-release-prefix.sh" "$LEAN_VERSION"); then
	log_err "could not select Lean ${LEAN_VERSION}; install it with: elan toolchain install leanprover/lean4:v${LEAN_VERSION}"
	exit 2
fi
export LEAN_SYSROOT

# -- toolchain pinning ------------------------------------------------------

# The Lake packages embed the toolchain version in their lean-toolchain
# files; the host Rust build picks LEAN_SYSROOT from the selected release. We
# pin every relevant file to the target version, then restore on exit
# so an interrupted run does not leave the tree in a half-pinned state.
TOOLCHAIN_FILES=(
	"$REPO_ROOT/lean-toolchain"
	"$REPO_ROOT/crates/lean-rs-host/shims/lean-rs-interop-shims/lean-toolchain"
	"$REPO_ROOT/crates/lean-rs-host/shims/lean-rs-host-shims/lean-toolchain"
	"$REPO_ROOT/fixtures/lean/lean-toolchain"
	"$REPO_ROOT/fixtures/metadata-qualification/lean/lean-toolchain"
	"$REPO_ROOT/templates/shipped-lean-crate/lean/lean-toolchain"
)

declare -a BACKED_UP=()
FIXTURE_ROOTS=(
	"$REPO_ROOT/fixtures/lean"
)
declare -a FIXTURE_MODES=()

# Invoked via `trap restore_toolchains EXIT`; the trap dispatch hides
# the call from shellcheck.
# shellcheck disable=SC2329
restore_toolchains() {
	local status=$? cleanup_failed=0 i path
	# Each restore is conditional so errexit cannot abandon the remaining paths.
	for ((i = 0; i < ${#FIXTURE_MODES[@]}; i++)); do
		if ! chmod "${FIXTURE_MODES[$i]}" "${FIXTURE_ROOTS[$i]}"; then
			log_err "Could not restore fixture mode: ${FIXTURE_ROOTS[$i]}"
			cleanup_failed=1
		fi
	done
	for ((i = 0; i < ${#BACKED_UP[@]}; i++)); do
		path="${BACKED_UP[$i]}"
		if [[ -f "${path}.bak" ]]; then
			if ! mv "${path}.bak" "$path"; then
				log_err "Could not restore Lean pin: $path"
				cleanup_failed=1
			fi
		fi
	done
	if [[ "$status" == 0 && "$cleanup_failed" != 0 ]]; then
		status=1
	fi
	exit "$status"
}
trap restore_toolchains EXIT

for path in "${TOOLCHAIN_FILES[@]}"; do
	if [[ -f "$path" ]]; then
		# A byte-identical pin should not invalidate Cargo or Lake outputs.
		if cmp -s "$path" <(printf 'leanprover/lean4:v%s\n' "$LEAN_VERSION"); then
			continue
		elif [[ "$?" != 1 ]]; then
			log_err "Could not compare Lean pin: $path"
			exit 2
		fi
		cp "$path" "${path}.bak"
		BACKED_UP+=("$path")
	fi
	printf 'leanprover/lean4:v%s\n' "$LEAN_VERSION" >"$path"
done

# -- gate runner ------------------------------------------------------------

declare -a PASSED=()
declare -a FAILED=()
declare -a SKIPPED=()

# `run_gate NAME COMMAND ARGS...` runs the gate and records its
# pass/fail status. Output is streamed live; the run terminates only
# if all gates have been attempted.
run_gate() {
	local name="$1"
	shift
	log_step "$name"
	local start
	start=$SECONDS
	if "$@"; then
		local elapsed=$((SECONDS - start))
		log_ok "$name (${elapsed}s)"
		PASSED+=("$name")
	else
		local rc=$?
		local elapsed=$((SECONDS - start))
		log_err "$name FAILED in ${elapsed}s (exit $rc)"
		FAILED+=("$name")
	fi
}

# -- gates ------------------------------------------------------------------

# Use the root pin read before any temporary --lean-version override.
check_head_consistency() {
	local head="$DEFAULT_LEAN_VERSION"
	log_step "Lean release: $head"

	local -a problems=()

	# Committed lean-toolchain pins (sanitizer.yml/compile-fail.yml have
	# no repin step; they build against these).
	local f tracked_pins
	if ! tracked_pins=$(git -C "$REPO_ROOT" ls-files -- 'lean-toolchain' ':(glob)**/lean-toolchain') || [[ -z "$tracked_pins" ]]; then
		log_err "could not enumerate tracked Lean pins in $REPO_ROOT"
		return 1
	fi
	local pin i
	while IFS= read -r f; do
		# This run may have repinned the file for --lean-version; check the pin it saved.
		pin="$REPO_ROOT/$f"
		for ((i = 0; i < ${#BACKED_UP[@]}; i++)); do
			if [[ "${BACKED_UP[$i]}" == "$pin" ]]; then
				pin="$pin.bak"
			fi
		done
		grep -Fqx "leanprover/lean4:v$head" "$pin" || problems+=("$f does not pin v$head")
	done <<<"$tracked_pins"

	# Workflow heads.
	local wf
	for wf in sanitizer.yml compile-fail.yml release-recover.yml release.yml; do
		grep -q "LEAN_VERSION_HEAD: \"$head\"" "$REPO_ROOT/.github/workflows/$wf" ||
			problems+=(".github/workflows/$wf LEAN_VERSION_HEAD != $head")
	done

	# Check the release matrix and the CI matrix's fallback expression.
	grep -q "lean_version: \[\"$head\"\]" "$REPO_ROOT/.github/workflows/release.yml" ||
		problems+=("release.yml verify matrix != $head")
	python3 -B "$REPO_ROOT/scripts/check_ci_default_lean.py" "$REPO_ROOT/.github/workflows/ci.yml" "$head" ||
		problems+=("ci.yml default matrix check failed")
	(cd "$REPO_ROOT" && python3 -B -m unittest scripts.tests.test_ci_default_lean) ||
		problems+=("CI default matrix check fixtures failed")

	# Head-gated steps in ci.yml (actionlint, package/docs.rs simulation,
	# nightly install, public-API diff) must key on the head.
	local v
	while IFS= read -r v; do
		[[ "$v" == "$head" ]] || problems+=("ci.yml head-gated step keys on $v, not $head")
	done < <(grep -o "lean_version == '[^']*'" "$REPO_ROOT/.github/workflows/ci.yml" | sed "s/lean_version == '//; s/'//" | sort -u)

	if ((${#problems[@]} > 0)); then
		local p
		for p in "${problems[@]}"; do log_err "stale head reference: $p"; done
		return 1
	fi
}

run_gate "Toolchain head consistency" check_head_consistency

# This job owns the fixture roots for the run. Run no competing build or
# clean against them until this script exits.
for dir in "${FIXTURE_ROOTS[@]}"; do
	mode=$(python3 -c 'import os,sys; print(format(os.stat(sys.argv[1]).st_mode & 0o7777, "o"))' "$dir")
	FIXTURE_MODES+=("$mode")
	chmod 700 "$dir"
done

# The worker qualifier builds the bundled shims in its private checkout.
log_step "Building the scalar fixture"
(cd "$REPO_ROOT/fixtures/lean" && lake build)

run_gate "cargo fmt --check" \
	cargo fmt --all --check

# CI's `rust-line-width` job checks the Rust lines each push adds against
# rustfmt.toml's max_width, which `cargo fmt` does not enforce in string
# literals and comments. Check every line added since the last release tag.
check_rust_line_width() {
	local base
	base=$(git -C "$REPO_ROOT" describe --tags --abbrev=0 --match 'v*' 2>/dev/null) ||
		base=90e5bf2d5ae7af5d28bb219fd29bfa7d0ab7a1f0 # Last combined release in an untagged checkout.
	(cd "$REPO_ROOT" && python3 -B scripts/check_rust_line_width.py "$base")
}

run_gate "Rust line width since the last release tag" check_rust_line_width

run_gate "cargo clippy --all-targets -- -D warnings" \
	cargo clippy --workspace --all-targets -- -D warnings

if command -v actionlint >/dev/null 2>&1; then
	run_gate "actionlint workflows" \
		actionlint \
		"$REPO_ROOT/.github/workflows/ci.yml" \
		"$REPO_ROOT/.github/workflows/release.yml" \
		"$REPO_ROOT/.github/workflows/release-recover.yml" \
		"$REPO_ROOT/.github/workflows/sanitizer.yml" \
		"$REPO_ROOT/.github/workflows/compile-fail.yml"
else
	log_warn "actionlint not installed; skipping (install: go install github.com/rhysd/actionlint/cmd/actionlint@latest)"
	SKIPPED+=("actionlint workflows")
fi

run_sdk_worker_tests() {
	if [[ "$OS_KIND" == "Darwin" ]]; then
		command -v gtimeout >/dev/null || {
			log_err "GNU gtimeout is required"
			return 1
		}
	else
		command -v timeout >/dev/null || {
			log_err "GNU timeout is required"
			return 1
		}
	fi
	cargo fetch --locked --manifest-path "$REPO_ROOT/fixtures/metadata-qualification/app/Cargo.toml" || return
	local selection
	selection=$(python3 -B "$REPO_ROOT/scripts/qualify_metadata.py" broken-import --emit-host-selection --run-typed --workspace-shims) || return
	LEAN_RS_TEST_ORDINARY_HOST_SHIMS=$(printf '%s\n' "$selection" | sed -n 's/^LEAN_RS_TEST_ORDINARY_HOST_SHIMS=//p')
	LEAN_RS_TEST_REMAINING_FILTER=$(printf '%s\n' "$selection" | sed -n 's/^LEAN_RS_TEST_REMAINING_FILTER=//p')
	if [[ -z "$LEAN_RS_TEST_ORDINARY_HOST_SHIMS" || -z "$LEAN_RS_TEST_REMAINING_FILTER" ]]; then
		log_err "Missing SDK worker test selections"
		LEAN_RS_TEST_REMAINING_FILTER=
		return 1
	fi
	export LEAN_RS_TEST_ORDINARY_HOST_SHIMS
}

LEAN_RS_TEST_REMAINING_FILTER=
run_gate "Required SDK worker tests" run_sdk_worker_tests

# nextest on Linux preloads libgcc_s.so.1 — Lean's `libleanshared.so`
# statically links its own libstdc++ + `_Unwind_*` symbols, which shadow
# glibc's libgcc_s when the dylib is dlopened. Rust panic unwinding
# then can't find `catch_unwind` landing pads and aborts. Preloading the
# system libgcc_s forces it to win the symbol resolution race. The
# workflow hardcodes the x86_64 path; we resolve via the dynamic loader
# instead so the script also works on aarch64 hosts.
#
# Keep Docker runs serial to stay within their VM memory limit.
run_nextest() (
	if [[ -z "$LEAN_RS_TEST_REMAINING_FILTER" ]]; then
		log_err "Worker test setup failed; workspace tests did not start"
		return 1
	fi
	local env_args=(env RUST_BACKTRACE=0)
	if [[ "$OS_KIND" == "Linux" ]]; then
		env_args+=("LD_PRELOAD=libgcc_s.so.1")
	fi
	if [[ -f /.dockerenv ]]; then
		env_args+=("NEXTEST_TEST_THREADS=1")
		# The default 8-iteration `session_create_drop_loop_small`
		# accumulates enough per-import Lean residual to OOM-kill in
		# a Docker cgroup; reduce to 4.
		env_args+=("LEAN_RS_LEAK_LOOP_ITERS=4")
	fi
	"${env_args[@]}" python3 -B "$REPO_ROOT/scripts/qualify_metadata.py" workspace-tests "$LEAN_RS_TEST_REMAINING_FILTER"
)

run_gate "cargo nextest run --workspace --profile ci" \
	run_nextest

run_gate "cargo test --doc --workspace" \
	cargo test --doc --workspace
run_gate "cargo doc --no-deps --workspace" \
	env RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --workspace
run_gate "cargo doc --no-deps --workspace (DOCS_RS=1)" \
	env DOCS_RS=1 RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --workspace

# Local runs almost always have uncommitted changes — the script's
# whole point is to verify before tagging. CI's clean checkout doesn't
# need this flag; the workflow omits it for that reason.
run_gate "Packaged host, workers and docs.rs simulation" \
	python3 -B "$REPO_ROOT/scripts/check_package_docsrs.py" --allow-dirty

if [[ "$RUN_PUBLIC_API" == 1 ]]; then
	# The CI gate pins both cargo-public-api and nightly rustdoc. An enabled
	# API gate must fail when that pair is unavailable or mismatched rather
	# than report success without checking the committed baselines.
	# Keep these pins in lockstep with ci.yml / release.yml / Dockerfile.prerelease.
	PUBLIC_API_PIN="0.52.0"
	PUBLIC_API_NIGHTLY="nightly-2026-06-18"
	run_public_api_diff() {
		if ! command -v cargo-public-api >/dev/null 2>&1; then
			log_err "cargo-public-api not installed (install: cargo install cargo-public-api@${PUBLIC_API_PIN} --locked)"
			return 1
		fi
		if ! rustup run "$PUBLIC_API_NIGHTLY" rustc --version >/dev/null 2>&1; then
			log_err "pinned ${PUBLIC_API_NIGHTLY} unavailable (install: rustup toolchain install ${PUBLIC_API_NIGHTLY} --profile minimal)"
			return 1
		fi
		local tool_version
		if ! tool_version="$(cargo "+${PUBLIC_API_NIGHTLY}" public-api --version 2>/dev/null | awk '{print $2}')"; then
			log_err "could not query cargo-public-api with ${PUBLIC_API_NIGHTLY}"
			return 1
		fi
		if [[ "$tool_version" != "$PUBLIC_API_PIN" ]]; then
			log_err "cargo-public-api version ${tool_version} differs from required ${PUBLIC_API_PIN} (install: cargo install cargo-public-api@${PUBLIC_API_PIN} --locked)"
			return 1
		fi

		mkdir -p target/tmp || return 1
		local fail=0
		for crate in lean-rs-host-contract lean-rs-host-native lean-rs-host \
			lean-rs-worker-protocol lean-rs-worker-parent lean-rs-worker-child; do
			local baseline="$REPO_ROOT/docs/api-review/${crate}-public.txt"
			if [[ ! -f "$baseline" ]]; then
				log_err "Missing baseline: $baseline"
				fail=1
				continue
			fi
			local actual
			if ! actual="$(mktemp target/tmp/public-api.XXXXXX)"; then
				log_err "Could not create temporary API output for $crate"
				return 1
			fi
			if ! CARGO_INCREMENTAL=0 cargo "+${PUBLIC_API_NIGHTLY}" public-api \
				--simplified -p "$crate" >"$actual"; then
				log_err "Public-API generation failed for $crate"
				fail=1
			elif ! diff -u "$baseline" "$actual"; then
				log_err "Public-API drift for $crate. Review the change before regenerating its baseline."
				fail=1
			fi
			if ! rm -f "$actual"; then
				log_err "Could not remove temporary API output for $crate"
				fail=1
			fi
		done
		return "$fail"
	}
	run_gate "Public-API baseline diff" \
		run_public_api_diff
else
	SKIPPED+=("public-API baseline diff (--no-publicapi)")
fi

# -- summary ----------------------------------------------------------------

printf '\n%s====== Pre-release summary ======%s\n' "$BOLD" "$RESET"
printf 'Lean version: %s\n' "$LEAN_VERSION"
printf 'OS:           %s\n' "$OS_KIND"
printf 'Mode:         host\n'
printf '\npassed (%d):\n' "${#PASSED[@]}"
for name in "${PASSED[@]}"; do printf '  %s✓%s %s\n' "$GREEN" "$RESET" "$name"; done

if ((${#SKIPPED[@]} > 0)); then
	printf '\nskipped (%d):\n' "${#SKIPPED[@]}"
	for name in "${SKIPPED[@]}"; do printf '  %s-%s %s\n' "$YELLOW" "$RESET" "$name"; done
fi

if ((${#FAILED[@]} > 0)); then
	printf '\n%sfailed (%d):%s\n' "$RED" "${#FAILED[@]}" "$RESET"
	for name in "${FAILED[@]}"; do printf '  %s✗%s %s\n' "$RED" "$RESET" "$name"; done
	exit 1
fi

printf '\n%sAll gates passed.%s\n' "$GREEN" "$RESET"
