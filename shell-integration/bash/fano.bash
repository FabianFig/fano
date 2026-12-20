# Optional, per-shell OSC 133 integration. Source manually after enabling
# [shell_integration].enabled in Fano's config. Existing PROMPT_COMMAND entries
# are retained. Bash 4.4+ provides PS0 for the output-start boundary; no DEBUG
# trap is installed.
[[ $- == *i* ]] || return 0

# Bash 4.4 added PS0, which is expanded after an interactive command is read
# and before it runs. Prefixing an OSC marker preserves the prior PS0 value
# byte-for-byte while avoiding the non-composable DEBUG trap mechanism.
if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
    if [[ ${__fano_ps0_installed:-0} != 1 ]]; then
        PS0=$'\e]133;C\a'"${PS0-}"
        __fano_ps0_installed=1
    fi
    __fano_output_boundaries=1
else
    __fano_output_boundaries=0
fi

__fano_url_encode() {
    local LC_ALL=C value=$1 out= ch encoded i
    for ((i = 0; i < ${#value}; i++)); do
        ch=${value:i:1}
        case $ch in
            [a-zA-Z0-9/._~-]) out+=$ch ;;
            *) printf -v encoded '%%%02X' "'$ch"; out+=$encoded ;;
        esac
    done
    printf '%s' "$out"
}

__fano_prompt() {
    local result=$?
    if [[ ${__fano_prompt_seen:-0} == 1 ]]; then
        printf '\e]133;D;%d\a' "$result"
    fi
    __fano_prompt_seen=1
    printf '\e]7;file://%s%s\a' "${HOSTNAME%%.*}" "$( __fano_url_encode "$PWD" )"
    printf '\e]133;A\a\e]133;B\a'
    __fano_armed=1
    return "$result"
}

if [[ ${__fano_prompt_installed:-0} != 1 ]]; then
    __fano_pc_decl=$(declare -p PROMPT_COMMAND 2>/dev/null || :)
    case $__fano_pc_decl in
        'declare -a'*) PROMPT_COMMAND=(__fano_prompt "${PROMPT_COMMAND[@]}") ;;
        *)
            if [[ -n ${PROMPT_COMMAND:-} ]]; then
                PROMPT_COMMAND="__fano_prompt; ${PROMPT_COMMAND}"
            else
                PROMPT_COMMAND=__fano_prompt
            fi
            ;;
    esac
    __fano_prompt_installed=1
fi
