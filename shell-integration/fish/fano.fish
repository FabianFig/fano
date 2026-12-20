# Optional, per-shell OSC 133 integration. Source manually after enabling
# [shell_integration].enabled in Fano's config. Fish 4 emits prompt markers
# natively; this script adds command-start/completion and OSC 7 cwd reporting.
if not status is-interactive
    return
end
function __fano_preexec --on-event fish_preexec
    set -l commandline "$argv[1]"
    if test "$FANO_REPORT_COMMAND_TEXT" = 1; and test (string length -- "$commandline") -le 256
        set -l encoded (string escape --style=url -- "$commandline")
        set -l percent_count (string match --all --regex '%' -- "$encoded" | count)
        set -l utf8_bytes (math (string length -- "$encoded") - 2 \* $percent_count)
        if test $utf8_bytes -le 256
            printf '\e]133;C;cmdline_url=%s\a' "$encoded"
        else
            printf '\e]133;C\a'
        end
    else
        printf '\e]133;C\a'
    end
end

function __fano_postexec --on-event fish_postexec
    set -l result $status
    printf '\e]133;D;%d\a' $result
end

# Fish 4 marks prompts natively. Earlier versions need prompt boundaries here.
if string match -qr '^4\.' -- $version
    function __fano_cwd --on-event fish_prompt
        set -l encoded_pwd (string escape --style=url -- $PWD)
        printf '\e]7;file://%s%s\a' (hostname) $encoded_pwd
    end
else
    function __fano_prompt_start --on-event fish_prompt
        set -l encoded_pwd (string escape --style=url -- $PWD)
        printf '\e]7;file://%s%s\a' (hostname) $encoded_pwd
        printf '\e]133;A\a\e]133;B\a'
    end
end
