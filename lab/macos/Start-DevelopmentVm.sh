#!/bin/sh
set -eu
set -f

if [ "$#" -lt 2 ] || [ "$#" -gt 4 ]; then
    printf '%s\n' 'Usage: sh Start-DevelopmentVm.sh <windows-ssh-host> <windows-checkout-path> [Provision|Restore|Repair|Configure] [mac-private-key-path]' >&2
    exit 2
fi

host=$1
checkout=$2
action=${3:-Provision}
key=${4:-"$HOME/.ssh/m365dsc-development-ed25519"}

case "$host" in
    ''|-*|*[!A-Za-z0-9._@:-]*)
        printf '%s\n' 'Use an SSH host alias or user@hostname without spaces or shell characters.' >&2
        exit 2 ;;
esac
case "$action" in
    Provision|Restore|Repair|Configure) ;;
    *) printf '%s\n' 'Choose Provision, Restore, Repair or Configure.' >&2; exit 2 ;;
esac
if [ -z "$checkout" ]; then
    printf '%s\n' 'The Windows checkout path must not be empty.' >&2
    exit 2
fi
for command in ssh ssh-keygen iconv base64; do
    if ! command -v "$command" >/dev/null 2>&1; then
        printf 'Required command not found: %s\n' "$command" >&2
        exit 1
    fi
done
case "$key" in
    *'"'*|*\\*|*'
'*) printf '%s\n' 'Key paths containing quotes, backslashes, or newlines are not supported.' >&2; exit 2 ;;
esac

umask 077
mkdir -p "$(dirname "$key")"
if [ -L "$key" ] || [ -L "$key.pub" ]; then
    printf '%s\n' 'SSH key files must not be symbolic links. Neither file was changed.' >&2
    exit 1
fi
if [ ! -e "$key" ] && [ ! -e "$key.pub" ]; then
    if [ "$action" = Configure ]; then
        printf '%s\n' 'Configure requires the existing key already authorized on the VM; it does not generate or authorize a new key.' >&2
        exit 1
    fi
    if [ "$action" = Repair ]; then
        printf '%s\n' 'Repair requires the existing Mac key pair; it does not generate a new key.' >&2
        exit 1
    fi
    printf '%s\n' 'Creating a dedicated SSH key on this Mac. Choose a non-empty passphrase when prompted.'
    ssh-keygen -t ed25519 -a 100 -f "$key" -C 'm365dsc-development'
elif [ ! -f "$key" ] || [ ! -f "$key.pub" ]; then
    printf '%s\n' 'A key or its .pub file already exists without its counterpart. Neither file was overwritten.' >&2
    exit 1
fi

if ssh-keygen -y -P '' -f "$key" >/dev/null 2>&1; then
    printf '%s\n' 'The SSH private key has no passphrase. Protect it with ssh-keygen -p -f <key-path>, then retry.' >&2
    exit 1
fi
printf '%s\n' 'Unlock the Mac SSH key to verify it matches its public key.'
derived=$(ssh-keygen -y -f "$key") || {
    printf '%s\n' 'Unable to unlock or read the private key; provisioning was not started.' >&2
    exit 1
}
set -- $derived
derived_key="${1:-} ${2:-}"
read -r public_type public_data _ < "$key.pub"
if [ "$derived_key" != "$public_type $public_data" ]; then
    printf '%s\n' 'The public and private SSH keys do not match. Neither key was changed.' >&2
    exit 1
fi

control_path=${M365DSC_SSH_CONTROL_PATH:-}
control_dir=
master_started=0
existing=
updated=
cleanup() {
    if [ -n "$existing" ]; then rm -f -- "$existing"; fi
    if [ -n "$updated" ]; then rm -f -- "$updated"; fi
    if [ "$master_started" -eq 1 ]; then
        if ! ssh -S "$control_path" -O exit -- "$host" >/dev/null 2>&1; then
            printf '%s\n' 'Warning: could not close the temporary SSH connection cleanly.' >&2
        fi
    fi
    if [ -n "$control_dir" ]; then
        rm -f -- "$control_path"
        rmdir -- "$control_dir" || printf '%s\n' 'Warning: could not remove the temporary SSH control directory.' >&2
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
if [ -z "$control_path" ]; then
    control_dir=$(mktemp -d /tmp/m365dsc.XXXXXXXX)
    control_path="$control_dir/c"
    printf 'Opening one reusable SSH connection to %s.\n' "$host"
    if ! ssh -M -S "$control_path" -o ControlPersist=300 -o ClearAllForwardings=yes \
        -o ServerAliveInterval=30 -o ServerAliveCountMax=6 -fN -- "$host"; then
        printf '%s\n' 'Could not open the Windows SSH connection; no remote operation was started.' >&2
        exit 1
    fi
    master_started=1
fi
if ! ssh -S "$control_path" -O check -- "$host" >/dev/null 2>&1; then
    printf '%s\n' 'The shared Windows SSH connection is unavailable; no remote operation was started.' >&2
    exit 1
fi

encode_utf16() {
    printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n'
}
checkout_encoded=$(encode_utf16 "$checkout")
public_encoded=$(encode_utf16 "$public_type $public_data")
remote_action=$action
if [ "$action" = Configure ]; then
    remote_action=SshSetup
    printf '%s\n' 'Configure does not add or verify a key on the VM. Continue only if this key is already authorized there.'
fi
command_text="\$ErrorActionPreference = 'Stop'; try { \$root = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$checkout_encoded')); \$key = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$public_encoded')); & (Join-Path \$root 'lab\\Azure\\32 Manage Development VM.ps1') -Action '$remote_action' -SshPublicKey \$key; if (-not \$?) { exit 1 } } catch { Write-Error \$_ -ErrorAction Continue; exit 1 }"
encoded_command=$(encode_utf16 "$command_text")
printf 'Using private key %s on this Mac; only the public key is sent to %s.\n' "$key" "$host"
details_text="\$ErrorActionPreference = 'Stop'; try { \$root = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$checkout_encoded')); & (Join-Path \$root 'lab\\Azure\\32 Manage Development VM.ps1') -SshClientDetails; if (-not \$?) { exit 1 } } catch { Write-Error \$_ -ErrorAction Continue; exit 1 }"
details_command=$(encode_utf16 "$details_text")
if ! private_ip=$(ssh -T -S "$control_path" -o ClearAllForwardings=yes -- "$host" "pwsh -NoLogo -NoProfile -EncodedCommand $details_command"); then
    printf '%s\n' 'Could not retrieve development connection details from the Windows host.' >&2
    exit 1
fi
private_ip=$(printf '%s' "$private_ip" | tr -d '\r')
if ! printf '%s\n' "$private_ip" | awk '
    BEGIN { FS="."; valid=0 }
    NF == 4 && $0 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
        if ($1 <= 255 && $2 <= 255 && $3 <= 255 && $4 <= 255) valid=1
    }
    END { if (NR != 1 || !valid) exit 1 }
'; then
    printf '%s\n' 'Could not retrieve a valid private VM address; local SSH config was not changed.' >&2
    exit 1
fi

ssh_dir="$HOME/.ssh"
config="$ssh_dir/config"
if [ -L "$config" ] || { [ -e "$config" ] && [ ! -f "$config" ]; }; then
    printf '%s\n' 'SSH config is a link or not a regular file; it was not changed.' >&2
    exit 1
fi
existing=$(mktemp "$ssh_dir/.m365dsc-existing.XXXXXX")
updated=$(mktemp "$ssh_dir/.m365dsc-config.XXXXXX")
if [ -f "$config" ]; then
    if ! awk '
        /^# BEGIN M365DSC DEVELOPMENT$/ { if (inside || seen++) exit 2; inside=1; next }
        /^# END M365DSC DEVELOPMENT$/ { if (!inside) exit 2; inside=0; next }
        !inside {
            line=tolower($0)
            if (line ~ /^[[:space:]]*host[[:space:]=]/) {
                sub(/^[[:space:]]*host[[:space:]]*=?[[:space:]]*/, "", line)
                n=split(line, fields, /[[:space:]]+/)
                for (i=1; i<=n; i++) if (fields[i] == "m365dsc-development") exit 3
            }
            print
        }
        END { if (inside) exit 2 }
    ' "$config" > "$existing"; then
        printf '%s\n' 'SSH config contains a conflicting host or malformed development block; it was not changed.' >&2
        exit 1
    fi
fi
{
    printf '%s\n' '# BEGIN M365DSC DEVELOPMENT' 'Host m365dsc-development'
    printf '    HostName %s\n    User developer\n    IdentityFile "%s"\n    IdentitiesOnly yes\n' "$private_ip" "$key"
    printf '%s\n' '# END M365DSC DEVELOPMENT'
    cat "$existing"
} > "$updated"
chmod 600 "$updated"
mv -f -- "$updated" "$config"
printf 'Prepared SSH config: %s (retained if provisioning is cancelled).\n' "$config"
if ! ssh -S "$control_path" -O check -- "$host" >/dev/null 2>&1; then
    printf '%s\n' 'The shared Windows SSH connection was lost; no remote operation was started.' >&2
    exit 1
fi
if ! ssh -tt -S "$control_path" -o ClearAllForwardings=yes -- "$host" "pwsh -NoLogo -NoProfile -EncodedCommand $encoded_command"; then
    printf '%s\n' 'The Windows operation or SSH connection failed; inspect the preceding error before retrying.' >&2
    exit 1
fi
