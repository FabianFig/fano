#!/usr/bin/env bash
set -e

if [[ $- != *i* ]]; then
    printf 'FANO_BASH_TEST_REQUIRES_INTERACTIVE\n' >&2
    exit 2
fi

PS0='FANO_PRIOR_PS0'
__fano_test_prompt_command() { :; }
PROMPT_COMMAND=(__fano_test_prompt_command)
source "${FANO_BASH_HOOK_PATH:?set FANO_BASH_HOOK_PATH to the installed hook path}"

[[ $PS0 == $'\e]133;C\aFANO_PRIOR_PS0' ]]
[[ ${#__fano_ps0_installed} -eq 1 ]]
[[ ${PROMPT_COMMAND[0]} == __fano_prompt ]]
[[ ${PROMPT_COMMAND[1]} == __fano_test_prompt_command ]]
[[ -z $(trap -p DEBUG) ]]
[[ $__fano_output_boundaries == 1 ]]
source "${FANO_BASH_HOOK_PATH}"
[[ ${#PROMPT_COMMAND[@]} -eq 2 ]]
[[ $PS0 == $'\e]133;C\aFANO_PRIOR_PS0' ]]
# A pre-existing prompt handler must still observe the failed command status.
set +e
(exit 7)
__fano_prompt >/dev/null
__fano_test_status=$?
set -e
[[ $__fano_test_status -eq 7 ]]
printf 'FANO_BASH_PS0_BOUNDARY_AND_HOOK_PRESERVATION_OK\n'
