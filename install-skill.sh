#!/bin/bash
# ./install-skill.sh updates Claude, Codex and the shared skill.
# ./install-skill.sh --pi installs the Pi skill, extension and optional launcher.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
backup_root="$HOME/Library/Application Support/AnemllAgentHost/Skill Backups"
backup=""

install_skill_file() {
    local source="$1" relative="$2" mode="${3:-644}" file temp
    file="$HOME/$relative"
    [[ -s "$source" ]] || { echo "Missing skill file $source" >&2; exit 1; }
    if [[ -f "$file" ]]; then
        if cmp -s "$source" "$file" && [[ "$mode" != 755 || -x "$file" ]]; then return; fi
        if [[ -z "$backup" ]]; then
            mkdir -p "$backup_root"
            backup="$(mktemp -d "$backup_root/skill.XXXXXXXX")"
            echo "Backed up previous files in $backup"
        fi
        mkdir -p "$backup/$(dirname "$relative")"
        cp -p "$file" "$backup/$relative"
    elif [[ -e "$file" || -L "$file" ]]; then
        echo "Cannot replace $file" >&2
        exit 1
    fi
    mkdir -p "$(dirname "$file")"
    temp="$(mktemp "$file.XXXXXXXX")"
    install -m "$mode" "$source" "$temp"
    mv -f "$temp" "$file"
    echo "Updated $file"
}

if [[ "$#" -eq 0 ]]; then
    for path in .claude/skills .codex/skills/custom .agents/skills; do
        install_skill_file "$root/AnemllAgentHost/skills/SKILL.md" "$path/anemll-macos-agent/SKILL.md"
    done
elif [[ "$#" -eq 1 && "$1" == --pi ]]; then
    path=.pi/agent/skills/anemll-macos-agent
    launcher="$HOME/.local/bin/pi-mac"
    if [[ -e "$launcher" || -L "$launcher" ]] && [[ "$(readlink "$launcher" || true)" != "$HOME/$path/pi-mac" ]]; then
        echo "Another launcher exists at $launcher" >&2
        exit 1
    fi
    for file in screen-reader.mjs mac-ui.mjs connection.mjs prompt-history.mjs vision.mjs voice-editor.mjs ui.ts pi-mac SKILL.md; do
        mode=644
        if [[ "$file" == pi-mac ]]; then mode=755; fi
        install_skill_file "$root/pi/anemll-macos-agent/$file" "$path/$file" "$mode"
    done
    install_skill_file "$root/pi/extensions/anemll-mac.ts" ".pi/agent/extensions/anemll-mac.ts"
    mkdir -p "$HOME/.local/bin"
    if [[ ! -L "$launcher" ]]; then ln -s "$HOME/$path/pi-mac" "$launcher"; fi
    echo "Pi launcher ready at $launcher"
else
    echo "Usage: $0 [--pi]" >&2
    exit 2
fi
