#!/usr/bin/env bash
# Regression tests for the build steps in build/root/install.sh and
# run/nobody/start.sh.
#
# Covers binhex/arch-crafty-4#12 (Files tab HTTP 500 caused by a symlinked
# server directory), the related backup exclusion mismatch, and the venv
# verification guards added for binhex/arch-crafty-4#14.
# Upstream reference: https://gitlab.com/crafty-controller/crafty-4/-/issues/752
#
# Usage:
#   bash build/tests/test_crafty_source_patches.sh
#
# Environment overrides:
#   INSTALL_SH=/path/to/install.sh   test an alternate build script
#   START_SH=/path/to/start.sh       test an alternate run script
#   CRAFTY_SRC=/path/to/crafty-4     patch a real checkout instead of fixtures
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALL_SH="${INSTALL_SH:-${REPO_ROOT}/build/root/install.sh}"
START_SH="${START_SH:-${REPO_ROOT}/run/nobody/start.sh}"
CRAFTY_SRC="${CRAFTY_SRC:-}"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "${TEST_TMP}"' EXIT

FILES_REL="app/classes/web/routes/api/servers/server/files.py"
HELPERS_REL="app/classes/helpers/file_helpers.py"

UNPATCHED_COMPARE="PurePath(raw_path), PurePath(server_path)"
PATCHED_COMPARE="PurePath(raw_path), PurePath(Path(server_path).resolve())"
UNPATCHED_BACKUP="path_to_zip: Path = Path(path_to_zip)"
PATCHED_BACKUP="path_to_zip: Path = Path(path_to_zip).resolve()"

FAILURES=0

pass() {
	echo "[PASS] $*"
}

fail() {
	echo "[FAIL] $*"
	FAILURES=$((FAILURES + 1))
}

count_occurrences() {
	local pattern="${1}"
	local file="${2}"
	local count
	count="$(grep -o -F "${pattern}" "${file}" | wc -l || true)"
	printf '%s' "${count}"
}

extract_patch_block() {
	local install_sh="${1}"
	awk '
    /^# crafty source patches$/ { in_block = 1 }
    in_block {
      print
      if ($0 ~ /^sed -i/ && $0 ~ /crafty_helpers_py_replace/) exit
    }
  ' "${install_sh}"
}

write_synthetic_fixture() {
	local fixture_root="${1}"
	mkdir -p "${fixture_root}/app/classes/web/routes/api/servers/server" "${fixture_root}/app/classes/helpers"
	cat >"${fixture_root}/${FILES_REL}" <<'EOF'
from pathlib import Path, PurePath


def relative_child(raw_path, server_path):
    return PurePath.relative_to(
        PurePath(raw_path), PurePath(server_path)
    )


def relative_child_again(raw_path, server_path):
    return PurePath.relative_to(
        PurePath(raw_path), PurePath(server_path)
    )
EOF
	cat >"${fixture_root}/${HELPERS_REL}" <<'EOF'
from pathlib import Path


def excluded_matches(path_to_zip, excluded_dirs):
    ex_replace = [
        Path(str(Path(path_to_zip, p))).resolve().as_posix()
        for p in excluded_dirs
    ]
    path_to_zip: Path = Path(path_to_zip)
    return [
        str(item)
        for item in path_to_zip.rglob("*")
        if any(item.is_relative_to(entry) for entry in ex_replace)
    ]
EOF
}

make_source_fixture() {
	local fixture_root="${1}"
	if [[ -n "${CRAFTY_SRC}" ]]; then
		if [[ ! -f "${CRAFTY_SRC}/${FILES_REL}" || ! -f "${CRAFTY_SRC}/${HELPERS_REL}" ]]; then
			fail "CRAFTY_SRC='${CRAFTY_SRC}' does not contain the expected Crafty source files"
			return 1
		fi
		mkdir -p "${fixture_root}/app/classes/web/routes/api/servers/server" "${fixture_root}/app/classes/helpers"
		cp "${CRAFTY_SRC}/${FILES_REL}" "${fixture_root}/${FILES_REL}"
		cp "${CRAFTY_SRC}/${HELPERS_REL}" "${fixture_root}/${HELPERS_REL}"
	else
		write_synthetic_fixture "${fixture_root}"
	fi
}

run_from_block() {
	local block_file="${1}"
	local target_root="${2}"
	local wrapper="${TEST_TMP}/run_patch.sh"
	{
		echo "set -e"
		printf 'install_path=%q\n' "${target_root}"
		cat "${block_file}"
	} >"${wrapper}"
	bash "${wrapper}"
}

extract_block() {
	local script="${1}"
	local start_marker="${2}"
	local end_marker="${3}"
	awk -v start="${start_marker}" -v end="${end_marker}" '
    $0 == start { in_block = 1 }
    in_block && $0 == end { exit }
    in_block
  ' "${script}"
}

extract_block_to_eof() {
	local script="${1}"
	local start_marker="${2}"
	awk -v start="${start_marker}" '
    $0 == start { in_block = 1 }
    in_block
  ' "${script}"
}

# fake venv interpreter: reports a python prefix, an import exit code, and the
# launched app path so the guards can be exercised without a real virtualenv
write_fake_venv() {
	local venv_path="${1}"
	local reported_prefix="${2}"
	local import_exit="${3:-0}"
	mkdir -p "${venv_path}/bin"
	cat >"${venv_path}/bin/python3" <<EOF
#!/usr/bin/env bash
if [[ "\${1}\${2}" == *sys.prefix* ]]; then
  echo "${reported_prefix}"
  exit 0
fi
if [[ "\${1}\${2}" == *main.py* ]]; then
  echo "LAUNCH:\${1}"
  exit 0
fi
exit ${import_exit}
EOF
	chmod +x "${venv_path}/bin/python3"
}

run_venv_guard() {
	local block_file="${1}"
	local variable_name="${2}"
	local path_value="${3}"
	local wrapper="${TEST_TMP}/run_venv_guard.sh"
	{
		echo "set -e"
		printf '%s=%q\n' "${variable_name}" "${path_value}"
		cat "${block_file}"
	} >"${wrapper}"
	bash "${wrapper}"
}

echo "== symlink path semantics (root cause) =="
SERVER_ID="test-server"
REAL_ROOT="${TEST_TMP}/config/crafty/servers"
OPT_ROOT="${TEST_TMP}/opt/crafty/servers"
mkdir -p "${REAL_ROOT}/${SERVER_ID}/config" "${TEST_TMP}/opt/crafty"
printf 'motd=hi\n' >"${REAL_ROOT}/${SERVER_ID}/config/server.properties"
ln -s "${REAL_ROOT}" "${OPT_ROOT}"
STORED="${OPT_ROOT}/${SERVER_ID}"
RAW="$(realpath "${STORED}/config/server.properties")"
if [[ "${RAW}" == "${STORED}/"* ]]; then
	fail "symlink mismatch not reproduced: '${RAW}' unexpectedly under '${STORED}'"
else
	pass "bug reproduced: resolved child is not under the stored path"
fi
STORED_RESOLVED="$(realpath "${STORED}")"
if [[ "${RAW}" == "${STORED_RESOLVED}/"* ]]; then
	pass "fix semantics confirmed: canonical stored path matches the resolved child"
else
	fail "canonical stored path '${STORED_RESOLVED}' still does not match '${RAW}'"
fi

echo
echo "== install.sh syntax =="
if bash -n "${INSTALL_SH}"; then
	pass "bash -n ${INSTALL_SH}"
else
	fail "bash -n ${INSTALL_SH}"
fi

echo
echo "== patch block =="
BLOCK_FILE="${TEST_TMP}/patch_block.sh"
if [[ ! -f "${INSTALL_SH}" ]]; then
	fail "install script not found: ${INSTALL_SH}"
elif ! extract_patch_block "${INSTALL_SH}" >"${BLOCK_FILE}" || [[ ! -s "${BLOCK_FILE}" ]]; then
	fail "patch block not found in ${INSTALL_SH} (production fix missing)"
else
	pass "patch block found in ${INSTALL_SH}"

	# Refuse to execute anything that spilled past the patch step: an unbounded
	# extraction could otherwise run the rest of install.sh (pacman, chown, ...).
	if grep -qE 'python\.sh|pacman|chmod|chown|cleanup\.sh|refresh\.sh|init\.sh' "${BLOCK_FILE}"; then
		fail "extracted patch block contains unexpected build commands; refusing to run it"
		echo
		echo "${FAILURES} test(s) failed."
		exit 1
	fi
	pass "extracted patch block is bounded to the patch step"
	if tail -n 1 "${BLOCK_FILE}" | grep -qF 'crafty_helpers_py_replace'; then
		pass "patch block ends at the backup exclusion patch step"
	else
		fail "patch block does not end at the expected step"
	fi

	FIXTURE="${TEST_TMP}/fixture"
	if make_source_fixture "${FIXTURE}"; then
		pristine_files="$(count_occurrences "${UNPATCHED_COMPARE}" "${FIXTURE}/${FILES_REL}")"
		pristine_backup="$(count_occurrences "${UNPATCHED_BACKUP}" "${FIXTURE}/${HELPERS_REL}")"
		if [[ "${pristine_files}" -eq 2 ]]; then
			pass "fixture has 2 upstream Files API comparison sites"
		else
			fail "fixture has ${pristine_files} upstream comparison sites, expected 2"
		fi
		if [[ "${pristine_backup}" -eq 1 ]]; then
			pass "fixture has 1 upstream backup exclusion site"
		else
			fail "fixture has ${pristine_backup} upstream backup sites, expected 1"
		fi

		if run_from_block "${BLOCK_FILE}" "${FIXTURE}" >"${TEST_TMP}/patch.log" 2>&1; then
			patched_files="$(count_occurrences "${PATCHED_COMPARE}" "${FIXTURE}/${FILES_REL}")"
			patched_backup="$(count_occurrences "${PATCHED_BACKUP}" "${FIXTURE}/${HELPERS_REL}")"
			if [[ "${patched_files}" -eq 2 ]]; then
				pass "patch resolved server_path at both Files API comparison sites"
			else
				fail "patch produced ${patched_files} resolved comparison sites, expected 2"
			fi
			if [[ "${patched_backup}" -eq 1 ]]; then
				pass "patch resolved path_to_zip at the backup exclusion site"
			else
				fail "patch produced ${patched_backup} resolved backup sites, expected 1"
			fi
			if command -v python3 >/dev/null 2>&1; then
				if python3 -m py_compile "${FIXTURE}/${FILES_REL}" "${FIXTURE}/${HELPERS_REL}" 2>/dev/null; then
					pass "patched sources are valid Python"
				else
					fail "patched sources failed python3 -m py_compile"
				fi
			else
				echo "[SKIP] python3 unavailable, skipping syntax compilation"
			fi
		else
			fail "patch block failed against the fixture"
			cat "${TEST_TMP}/patch.log"
		fi

		echo
		echo "== guard (upstream drift) =="
		DRIFT="${TEST_TMP}/drift"
		mkdir -p "${DRIFT}/app/classes/web/routes/api/servers/server" "${DRIFT}/app/classes/helpers"
		printf 'from pathlib import Path, PurePath\n\n\ndef single(raw_path, server_path):\n    return PurePath.relative_to(\n        PurePath(raw_path), PurePath(server_path)\n    )\n' >"${DRIFT}/${FILES_REL}"
		printf 'from pathlib import Path\n\n\ndef keep(path_to_zip):\n    return path_to_zip\n' >"${DRIFT}/${HELPERS_REL}"
		if run_from_block "${BLOCK_FILE}" "${DRIFT}" >"${TEST_TMP}/drift.log" 2>&1; then
			fail "guard did not fail the build when Files API pattern was missing"
		elif grep -qF '[crit]' "${TEST_TMP}/drift.log"; then
			pass "guard failed the build loudly when Files API pattern was missing"
		else
			fail "guard failed without a [crit] message"
		fi

		if run_from_block "${BLOCK_FILE}" "${FIXTURE}" >"${TEST_TMP}/rerun.log" 2>&1; then
			fail "guard did not fail the build when source was already patched"
		elif grep -qF 'already contains the crafty server path patch' "${TEST_TMP}/rerun.log"; then
			pass "guard failed the build loudly when source was already patched"
		else
			fail "already-patched guard failed without the expected message"
		fi

		HELPERS_DRIFT="${TEST_TMP}/helpers_drift"
		write_synthetic_fixture "${HELPERS_DRIFT}"
		printf 'from pathlib import Path\n\n\ndef keep(path_to_zip):\n    return path_to_zip\n' >"${HELPERS_DRIFT}/${HELPERS_REL}"
		if run_from_block "${BLOCK_FILE}" "${HELPERS_DRIFT}" >"${TEST_TMP}/helpers_drift.log" 2>&1; then
			fail "guard did not fail the build when backup exclusion pattern was missing"
		elif grep -qF 'Expected 1 crafty backup exclude patch match' "${TEST_TMP}/helpers_drift.log"; then
			pass "guard failed the build loudly when backup exclusion pattern was missing"
		else
			fail "backup exclusion guard failed without the expected message"
		fi

		IMPORT_DRIFT="${TEST_TMP}/import_drift"
		mkdir -p "${IMPORT_DRIFT}/app/classes/web/routes/api/servers/server" "${IMPORT_DRIFT}/app/classes/helpers"
		printf 'from pathlib import PurePath\n\n\ndef a(raw_path, server_path):\n    return PurePath.relative_to(\n        PurePath(raw_path), PurePath(server_path)\n    )\n\n\ndef b(raw_path, server_path):\n    return PurePath.relative_to(\n        PurePath(raw_path), PurePath(server_path)\n    )\n' >"${IMPORT_DRIFT}/${FILES_REL}"
		printf 'from pathlib import Path\n\n\ndef keep(path_to_zip):\n    path_to_zip: Path = Path(path_to_zip)\n    return path_to_zip\n' >"${IMPORT_DRIFT}/${HELPERS_REL}"
		if run_from_block "${BLOCK_FILE}" "${IMPORT_DRIFT}" >"${TEST_TMP}/import_drift.log" 2>&1; then
			fail "guard did not fail the build when the Path import was missing"
		elif grep -qF 'Expected Path import' "${TEST_TMP}/import_drift.log"; then
			pass "guard failed the build loudly when the Path import was missing"
		else
			fail "import guard failed without the expected message"
		fi

		ALIAS_DRIFT="${TEST_TMP}/alias_drift"
		mkdir -p "${ALIAS_DRIFT}/app/classes/web/routes/api/servers/server" "${ALIAS_DRIFT}/app/classes/helpers"
		printf 'from pathlib import PurePath, Path as P\n\n\ndef a(raw_path, server_path):\n    return PurePath.relative_to(\n        PurePath(raw_path), PurePath(server_path)\n    )\n' >"${ALIAS_DRIFT}/${FILES_REL}"
		printf 'from pathlib import Path\n\n\ndef keep(path_to_zip):\n    path_to_zip: Path = Path(path_to_zip)\n    return path_to_zip\n' >"${ALIAS_DRIFT}/${HELPERS_REL}"
		if run_from_block "${BLOCK_FILE}" "${ALIAS_DRIFT}" >"${TEST_TMP}/alias_drift.log" 2>&1; then
			fail "guard did not fail the build when Path was imported under an alias"
		elif grep -qF 'Expected Path import' "${TEST_TMP}/alias_drift.log"; then
			pass "guard failed the build loudly when Path was imported under an alias"
		else
			fail "alias guard failed without the expected message"
		fi

		MISSING_FILE="${TEST_TMP}/missing_file"
		write_synthetic_fixture "${MISSING_FILE}"
		rm -f "${MISSING_FILE}/${FILES_REL}"
		if run_from_block "${BLOCK_FILE}" "${MISSING_FILE}" >"${TEST_TMP}/missing_file.log" 2>&1; then
			fail "guard did not fail the build when a target file was missing"
		elif grep -qF 'Expected file' "${TEST_TMP}/missing_file.log"; then
			pass "guard failed the build loudly when a target file was missing"
		else
			fail "file guard failed without the expected message"
		fi
	fi
fi

echo
echo "== venv verification (install.sh) =="
INSTALL_VENV_BLOCK="${TEST_TMP}/install_venv_block.sh"
if ! extract_block "${INSTALL_SH}" '# venv verification' '# container perms' >"${INSTALL_VENV_BLOCK}" ||
	[[ ! -s "${INSTALL_VENV_BLOCK}" ]]; then
	fail "venv verification block not found in ${INSTALL_SH} (production fix missing)"
else
	pass "venv verification block found in ${INSTALL_SH}"

	# Refuse to execute anything that spilled past the verification step: an
	# unbounded extraction could otherwise run the rest of install.sh.
	if grep -qE 'python\.sh|pacman|chmod|chown|cleanup\.sh|refresh\.sh|init\.sh' "${INSTALL_VENV_BLOCK}"; then
		fail "extracted venv verification block contains unexpected build commands; refusing to run it"
	else
		pass "extracted venv verification block is bounded to the verification step"

		GOOD_VENV="${TEST_TMP}/venv-good"
		write_fake_venv "${GOOD_VENV}" "${GOOD_VENV}"
		if run_venv_guard "${INSTALL_VENV_BLOCK}" virtualenv_path "${GOOD_VENV}" >"${TEST_TMP}/venv_good.log" 2>&1; then
			pass "build guard accepts a virtualenv whose interpreter resolves to the venv"
		else
			fail "build guard rejected a usable virtualenv"
			cat "${TEST_TMP}/venv_good.log"
		fi

		MISSING_VENV="${TEST_TMP}/venv-missing"
		mkdir -p "${MISSING_VENV}/bin"
		if run_venv_guard "${INSTALL_VENV_BLOCK}" virtualenv_path "${MISSING_VENV}" >"${TEST_TMP}/venv_missing.log" 2>&1; then
			fail "build guard did not fail the build when the venv interpreter was missing"
		elif grep -qF '[crit]' "${TEST_TMP}/venv_missing.log" && grep -qF "${MISSING_VENV}/bin/python3" "${TEST_TMP}/venv_missing.log"; then
			pass "build guard failed the build loudly when the venv interpreter was missing"
		else
			fail "missing interpreter guard failed without naming the interpreter"
			cat "${TEST_TMP}/venv_missing.log"
		fi

		FALLTHROUGH_VENV="${TEST_TMP}/venv-fallthrough"
		write_fake_venv "${FALLTHROUGH_VENV}" '/usr'
		if run_venv_guard "${INSTALL_VENV_BLOCK}" virtualenv_path "${FALLTHROUGH_VENV}" >"${TEST_TMP}/venv_fallthrough.log" 2>&1; then
			fail "build guard did not fail the build when the interpreter resolved to the system python"
		elif grep -qF '[crit]' "${TEST_TMP}/venv_fallthrough.log"; then
			pass "build guard failed the build loudly when the interpreter was not the venv python"
		else
			fail "system python guard failed without a [crit] message"
		fi

		NO_REQUIREMENTS_VENV="${TEST_TMP}/venv-no-requirements"
		write_fake_venv "${NO_REQUIREMENTS_VENV}" "${NO_REQUIREMENTS_VENV}" 1
		if run_venv_guard "${INSTALL_VENV_BLOCK}" virtualenv_path "${NO_REQUIREMENTS_VENV}" >"${TEST_TMP}/venv_requirements.log" 2>&1; then
			fail "build guard did not fail the build when requirements were not importable"
		elif grep -qF '[crit]' "${TEST_TMP}/venv_requirements.log" && grep -qF 'peewee' "${TEST_TMP}/venv_requirements.log"; then
			pass "build guard failed the build loudly when requirements were not importable"
		else
			fail "requirements guard failed without naming the missing module"
			cat "${TEST_TMP}/venv_requirements.log"
		fi

		REAL_VENV="${TEST_TMP}/venv-real"
		if command -v python3 >/dev/null 2>&1 && python3 -m venv "${REAL_VENV}" >/dev/null 2>&1; then
			REAL_SITE="$("${REAL_VENV}/bin/python3" -c 'import site; print(site.getsitepackages()[0])' 2>/dev/null || true)"
			[[ -n "${REAL_SITE}" ]] && printf '' >"${REAL_SITE}/peewee.py"
			if run_venv_guard "${INSTALL_VENV_BLOCK}" virtualenv_path "${REAL_VENV}" >"${TEST_TMP}/venv_real.log" 2>&1; then
				pass "build guard accepts a real python virtualenv with requirements present"
			else
				fail "build guard rejected a real python virtualenv"
				cat "${TEST_TMP}/venv_real.log"
			fi

			rm -f "${REAL_VENV}/bin/python3" "${REAL_VENV}"/bin/python3.* "${REAL_VENV}/bin/python"
			if run_venv_guard "${INSTALL_VENV_BLOCK}" virtualenv_path "${REAL_VENV}" >"${TEST_TMP}/venv_unlinked.log" 2>&1; then
				fail "build guard did not fail on the reported #14 state (venv without interpreter links)"
			elif grep -qF '[crit]' "${TEST_TMP}/venv_unlinked.log"; then
				pass "build guard fails the build on the reported #14 state (venv without interpreter links)"
			else
				fail "unlinked venv guard failed without a [crit] message"
			fi
		else
			echo "[SKIP] python3 unavailable or venv creation failed, skipping real virtualenv checks"
		fi
	fi
fi

echo
echo "== start.sh syntax =="
if bash -n "${START_SH}"; then
	pass "bash -n ${START_SH}"
else
	fail "bash -n ${START_SH}"
fi

echo
echo "== venv verification (start.sh) =="
START_VENV_BLOCK="${TEST_TMP}/start_venv_block.sh"
if ! extract_block "${START_SH}" '# venv verification' '# run app' >"${START_VENV_BLOCK}" ||
	[[ ! -s "${START_VENV_BLOCK}" ]]; then
	fail "venv verification block not found in ${START_SH} (production fix missing)"
else
	pass "venv verification block found in ${START_SH}"

	if grep -qE 'mkdir|symlink|cp |source |python\.sh|pacman|chmod|chown' "${START_VENV_BLOCK}"; then
		fail "extracted venv verification block contains unexpected runtime commands; refusing to run it"
	else
		pass "extracted venv verification block is bounded to the verification step"

		GOOD_ROOT="${TEST_TMP}/crafty-good"
		write_fake_venv "${GOOD_ROOT}/venv" "${GOOD_ROOT}/venv"
		if run_venv_guard "${START_VENV_BLOCK}" crafty_install_path "${GOOD_ROOT}" >"${TEST_TMP}/start_good.log" 2>&1; then
			pass "start guard accepts a venv whose interpreter resolves to the venv"
		else
			fail "start guard rejected a usable venv"
			cat "${TEST_TMP}/start_good.log"
		fi

		UNLINKED_ROOT="${TEST_TMP}/crafty-unlinked"
		mkdir -p "${UNLINKED_ROOT}/venv/bin"
		if run_venv_guard "${START_VENV_BLOCK}" crafty_install_path "${UNLINKED_ROOT}" >"${TEST_TMP}/start_unlinked.log" 2>&1; then
			fail "start guard did not fail when the venv interpreter was missing"
		elif grep -qF '[ERROR]' "${TEST_TMP}/start_unlinked.log" && grep -qF "${UNLINKED_ROOT}/venv/bin/python3" "${TEST_TMP}/start_unlinked.log"; then
			pass "start guard failed loudly when the venv interpreter was missing"
		else
			fail "start guard failed without naming the missing interpreter"
			cat "${TEST_TMP}/start_unlinked.log"
		fi

		FALLTHROUGH_ROOT="${TEST_TMP}/crafty-fallthrough"
		write_fake_venv "${FALLTHROUGH_ROOT}/venv" '/usr'
		if run_venv_guard "${START_VENV_BLOCK}" crafty_install_path "${FALLTHROUGH_ROOT}" >"${TEST_TMP}/start_fallthrough.log" 2>&1; then
			fail "start guard did not fail when python3 resolved to the system interpreter"
		elif grep -qF '[ERROR]' "${TEST_TMP}/start_fallthrough.log"; then
			pass "start guard failed loudly when python3 resolved to the system interpreter"
		else
			fail "start guard failed without an [ERROR] message"
		fi
	fi
fi

echo
echo "== start.sh launch (venv interpreter, not PATH) =="
START_LAUNCH_BLOCK="${TEST_TMP}/start_launch_block.sh"
if ! extract_block_to_eof "${START_SH}" '# venv verification' >"${START_LAUNCH_BLOCK}" ||
	[[ ! -s "${START_LAUNCH_BLOCK}" ]]; then
	fail "venv verification and launch block not found in ${START_SH} (production fix missing)"
else
	pass "venv verification and launch block found in ${START_SH}"

	if tail -n 1 "${START_LAUNCH_BLOCK}" | grep -qF '/main.py"'; then
		pass "launch block ends at the app invocation"
	else
		fail "launch block does not end at the app invocation"
	fi

	LAUNCH_ROOT="${TEST_TMP}/crafty-launch"
	mkdir -p "${LAUNCH_ROOT}"
	printf '' >"${LAUNCH_ROOT}/main.py"
	write_fake_venv "${LAUNCH_ROOT}/venv" "${LAUNCH_ROOT}/venv"
	if launch_output="$(run_venv_guard "${START_LAUNCH_BLOCK}" crafty_install_path "${LAUNCH_ROOT}" 2>&1)"; then
		if [[ "${launch_output}" == *"LAUNCH:${LAUNCH_ROOT}/main.py"* ]]; then
			pass "start.sh launches the app with the venv interpreter"
		else
			fail "start.sh did not launch the app with the venv interpreter"
			echo "${launch_output}"
		fi
	else
		fail "start.sh launch block failed"
		echo "${launch_output}"
	fi
fi

echo
if [[ "${FAILURES}" -eq 0 ]]; then
	echo "All tests passed."
	exit 0
fi
echo "${FAILURES} test(s) failed."
exit 1
