#!/bin/bash
# Self-contained checks for the agent hardening. No network, no systemd, no root
# needed: scripts are sourced (they stop after their function definitions when
# sourced) and `creds` is a fake binary in a temp dir. Run: bash tests/test_hardening.sh
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
chmod 755 "$T"

PASS=0; FAILS=0
ok()   { echo "PASS: $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL: $1"; FAILS=$((FAILS+1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

TOKEN="st_$(printf 'ab%.0s' $(seq 32))"
SID="123e4567-e89b-42d3-a456-426614174000"
GW="https://gw.example.com/x"

# Fake creds: records every call; `reveal` prints $T/reveal.out.
cat > "$T/creds" <<FAKE
#!/bin/bash
echo "\$*" >> "$T/creds.calls"
[ "\$1" = reveal ] && cat "$T/reveal.out"
exit 0
FAKE
chmod 755 "$T/creds"

# --- 1. eval is gone from the agent -----------------------------------------
no_eval() { ! grep -vE '^[[:space:]]*#' "$1" | grep -qE '\beval\b'; }
check "agent contains no eval" no_eval "$REPO/ips1_agent.sh"
git -C "$REPO" show origin/main:ips1_agent.sh > "$T/old_agent.sh" 2>/dev/null && \
	check "(control) the eval check does catch the old agent" bash -c "$(declare -f no_eval); no_eval '$T/old_agent.sh'; [ \$? -ne 0 ]"

# --- 2. a hostile token is refused before sealing ---------------------------
rm -f "$T/marker" "$T/creds.calls"
(
	source "$REPO/ips1_agent.sh"; CREDS_BIN="$T/creds"
	seal_credentials "$GW" "st_\$(touch $T/marker)" "$SID" 2>"$T/err"
	echo $? > "$T/rc"
)
check "token with \$(touch ...) is refused (non-zero)" test "$(cat "$T/rc")" -ne 0
check "refused token never reached creds seal"        test ! -e "$T/creds.calls"
check "refused token never executed"                  test ! -e "$T/marker"
check "refusal says why"                              grep -q 'refusing to seal' "$T/err"
(
	source "$REPO/ips1_agent.sh"; CREDS_BIN="$T/creds"
	seal_credentials "$GW" "$TOKEN" "$SID"; echo $? > "$T/rc"
)
check "valid token is sealed (positive control)" bash -c "test \"\$(cat '$T/rc')\" -eq 0 && grep -q '^seal ' '$T/creds.calls'"
(
	source "$REPO/ips1_agent.sh"; CREDS_BIN="$T/creds"; rm -f "$T/creds.calls"
	seal_credentials "http://gw.example.com" "$TOKEN" "$SID" 2>/dev/null; echo $? > "$T/rc"
)
check "http:// gateway is not sealed" bash -c "test \"\$(cat '$T/rc')\" -ne 0 && test ! -e '$T/creds.calls'"

# --- 3. hostile `creds reveal` output is rejected, never executed -----------
reveal() {   # reveal <text>: run the real agent parser on it, report vars
	printf '%s\n' "$1" > "$T/reveal.out"
	(
		source "$REPO/ips1_agent.sh"; CREDS_BIN="$T/creds"
		SERVER_TOKEN=""; SID=""; GATEWAY_URL=""
		parse_creds < "$T/reveal.out" 2>/dev/null; echo "rc=$? tok=[$SERVER_TOKEN] sid=[$SID] gw=[$GATEWAY_URL]"
	)
}
rm -f "$T/marker"
out="$(reveal "SERVER_TOKEN=\"\$(touch $T/marker)\"")"
check 'SERVER_TOKEN="$(touch ...)" rejected, variable empty' bash -c "[[ '$out' == *rc=1* && '$out' == *'tok=[]'* ]]"
check 'command substitution in reveal output not executed'  test ! -e "$T/marker"
out="$(reveal "SERVER_TOKEN=\"\`touch $T/marker\`\"")"
check 'backtick value rejected, not executed' bash -c "[[ '$out' == *rc=1* ]] && test ! -e '$T/marker'"
out="$(reveal "SID=\"$SID\"
PATH=\"/tmp/evil\"")"
check 'key outside the allowlist rejects the whole store' bash -c "[[ '$out' == *rc=1* && '$out' == *'sid=[]'* ]]"
out="$(reveal "GATEWAY_URL=\"$GW\"
SERVER_TOKEN=\"$TOKEN\"
SID=\"$SID\"")"
check 'genuine reveal output is parsed (positive control)' bash -c "[[ '$out' == *rc=0* && '$out' == *'tok=[$TOKEN]'* && '$out' == *'sid=[$SID]'* && '$out' == *'gw=[$GW]'* ]]"

# --- 4. the updater refuses a symlinked target, installs atomically ---------
mkdir "$T/inst"; echo "victim-original" > "$T/victim"
echo "new-agent" > "$T/new_agent"
ln -s "$T/victim" "$T/inst/ips1_agent.sh"
(
	source "$REPO/ips1_update.sh"
	install_file "$T/new_agent" "$T/inst/ips1_agent.sh" "" "" 0750 2>"$T/err"; echo $? > "$T/rc"
)
check "updater refuses a symlinked target"      test "$(cat "$T/rc")" -ne 0
check "symlink target file was not written"     grep -qx victim-original "$T/victim"
check "refusal message names the symlink"       grep -q 'symlink' "$T/err"
check "no temp file left behind"                bash -c "! ls -A '$T/inst' | grep -q ips1-new"
rm "$T/inst/ips1_agent.sh"; echo old > "$T/inst/ips1_agent.sh"; ln "$T/inst/ips1_agent.sh" "$T/hardlink"
(
	source "$REPO/ips1_update.sh"
	install_file "$T/new_agent" "$T/inst/ips1_agent.sh" "" "" 0750; echo $? > "$T/rc"
)
check "regular target is replaced with explicit mode" bash -c "test \"\$(cat '$T/rc')\" -eq 0 && grep -qx new-agent '$T/inst/ips1_agent.sh' && test \"\$(stat -c %a '$T/inst/ips1_agent.sh')\" = 750"
check "replace is a rename (old inode untouched)"     grep -qx old "$T/hardlink"

# --- 5. the installer rejects hostile arguments (run unprivileged) ----------
# Copied to $T and run as nobody when we are root, so that even a broken
# validation can never touch this machine: it would stop at the root check.
cp "$REPO/ips1_install.sh" "$T/install.sh"; chmod 755 "$T/install.sh"
run_install() {   # run_install <gateway_url> <services>
	local runner=()
	if [ "$(id -u)" -eq 0 ]; then
		command -v setpriv >/dev/null || { echo "setpriv missing"; return 99; }
		runner=(setpriv --reuid=65534 --regid=65534 --clear-groups)
	fi
	IPS1_GATEWAY_URL="$1" "${runner[@]}" bash "$T/install.sh" x "$2" 0 >"$T/out" 2>&1; echo $? > "$T/rc"
}
run_install "https://gw.example.com" 'x"; id; #'
check "installer rejects CheckServices x\"; id; #"  bash -c "test \"\$(cat '$T/rc')\" -ne 0 && grep -q 'CheckServices' '$T/out'"
run_install "http://gw.example.com" "ssh"
check "installer rejects an http:// gateway URL"    bash -c "test \"\$(cat '$T/rc')\" -ne 0 && grep -q 'must be an https' '$T/out'"
run_install 'https://gw.example.com/$(id)' "ssh"
check "installer rejects shell syntax in the URL"   bash -c "test \"\$(cat '$T/rc')\" -ne 0 && grep -q 'must be an https' '$T/out'"
run_install "https://gw.example.com:8443/api" "ssh,mysql,apache2.service"
check "valid args pass validation (stop only at the root check)" grep -q 'run the install script as root' "$T/out"

echo
echo "passed: $PASS  failed: $FAILS"
[ "$FAILS" -eq 0 ]
