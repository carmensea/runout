#!/bin/sh
set -eu
export LC_ALL=C

selfhost=$(cd "$(dirname "$0")" && pwd)
installer="$selfhost/install.ps1"
helper="$selfhost/runout-helper.ps1"

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

if grep -Ein -e '--accept-package-agreements|--accept-source-agreements|git[[:space:]]+clone' "$installer" "$helper"; then
    fail 'forbidden Docker install flags or source download commands'
fi

# The Windows scripts use explicit encodings for all file writes. Forbid these
# cmdlets entirely so the check also covers env paths passed through variables.
awk '
    function fail(message) {
        print FILENAME ":" FNR ": " message
        failed = 1
    }
    /[^ -~]/ { fail("expected ASCII text without tabs or CRLF") }
    /^[[:space:]]*($|#)/ { next }
    here != "" {
        if (substr($0, 1, 2) == here "@") here = ""
        next
    }
    {
        line = tolower($0)
        if (line ~ /write-host/ && line ~ /\$\{?[a-z0-9_:]*(secret|key|password)/) {
            fail("possible secret passed to Write-Host")
        }

        # Remove quoted strings and comments before looking for operators.
        code = ""
        quote = ""
        for (i = 1; i <= length(line); i++) {
            c = substr(line, i, 1)
            following = substr(line, i + 1, 1)
            if (quote != "") {
                if (c == "`" && quote == "\"") i++
                else if (c == quote && c == following) i++
                else if (c == quote) quote = ""
            } else if (c == "@" && (following == "\"" || following == "\047") &&
                       substr(line, i + 2) ~ /^[[:space:]]*$/) {
                here = following
                break
            } else if (c == "\"" || c == "\047") {
                quote = c
                code = code " "
            } else if (c == "#") {
                break
            } else {
                code = code c
            }
        }
        if (code ~ /(^|[^a-z0-9_-])(set-content|out-file)([^a-z0-9_-]|$)/) {
            fail("use explicitly encoded file writes")
        }
        if (code ~ /\?\?|&&|\|\||[[:space:]]\?[[:space:]]|-parallel|-ashashtable/) {
            fail("PowerShell 7-only syntax or option")
        }
    }
    END { exit failed }
' "$installer" "$helper" || fail 'Windows script compatibility checks'

unix_settings=$(sed -n '/^RUNOUT_PROJECT=/,/^EOF$/s/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$selfhost/configure.sh" | sort -u)
windows_settings=$(sed -n '/^RUNOUT_PROJECT=/,/^"@$/s/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$installer" | sort -u)
[ -n "$unix_settings" ] && [ "$unix_settings" = "$windows_settings" ] ||
    fail 'Windows settings keys differ from configure.sh'

unix_secrets=$(sed -n "s/^[[:space:]]*printf '\([A-Z][A-Z0-9_]*\)=%s.*/\1/p" "$selfhost/configure.sh" | sort -u)
windows_secrets=$(sed -n '/^SECRET_KEY_BASE=/,/^"@$/s/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$installer" | sort -u)
[ -n "$unix_secrets" ] && [ "$unix_secrets" = "$windows_secrets" ] ||
    fail 'Windows secrets keys differ from configure.sh'

printf '%s\n' 'Windows static checks passed'
