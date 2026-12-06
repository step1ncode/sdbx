# shellcheck shell=bash
# /etc/sdbx-shell.sh - banner and prompt for interactive bash in the sandbox.
# Sourced from /etc/bash.bashrc. It must print nothing for non-interactive
# shells: scp, sftp and "sdbx ssh <slot> <command>" depend on a silent shell.
case $- in
*i*) ;;
*) return ;;
esac

# Prompt in the radare2 style: the "address" is the exit status of the last
# command, so a failing tool is visible at a glance. Red means failure.
__sdbx_prompt() {
	local rc=$?
	local colour='\[\e[1;32m\]'
	if [ "$rc" -ne 0 ]; then colour='\[\e[1;31m\]'; fi
	PS1="${colour}[$(printf '0x%08x' "$rc")]\[\e[0m\] \[\e[1;33m\]sandbox\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]> "
}
PROMPT_COMMAND=__sdbx_prompt

# Banner: one line picked at random from /etc/sdbx-fortunes.
if [ -z "${SDBX_NO_BANNER-}" ]; then
	printf '\e[1;33m'
	cat <<'EOF'
         _ _
 ___  __| | |____  __
/ __|/ _` | '_ \ \/ /
\__ \ (_| | |_) >  <
|___/\__,_|_.__/_/\_\
 step in sandbox: a jailed Firecracker microVM
EOF
	printf '\e[0m'
	if [ -r /etc/sdbx-fortunes ]; then
		printf ' -- %s\n' "$(grep -v '^#' /etc/sdbx-fortunes | shuf -n 1)"
	fi
	if [ -n "${https_proxy-}" ]; then
		printf '\n samples: ~/samples   tools: sdbx-tools   network: allowlisted HTTPS only\n'
		printf ' Proxy: %s (already in the environment). No DNS, no direct connections.\n' "$https_proxy"
	else
		printf '\n samples: ~/samples   tools: sdbx-tools   network: none, by design\n'
	fi
	printf ' This VM and its disk are destroyed at "sdbx down". Copy results out first.\n\n'
fi
