#!/bin/bash
# Builds deskhand and puts the build (Deskhand.app and the skill) into every Claude Code install of the deskhand
# plugin on this Mac (~/.claude and $CLAUDE_CONFIG_DIR), to use a change without making a release. Restart Claude
# Code afterwards: a running session keeps the old MCP server. Built with the same Developer ID as the release, the
# app keeps its Screen Recording grant.
set -euo pipefail
cd "$(dirname "$0")/.."
./build.sh
for config in "$HOME/.claude" ${CLAUDE_CONFIG_DIR:+"$CLAUDE_CONFIG_DIR"}; do
    for install in "$config"/plugins/cache/deskhand/deskhand/*/; do
        [ -d "$install/Deskhand.app" ] || continue
        rm -rf "$install/Deskhand.app" "$install/skills"
        ditto bin/Deskhand.app "$install/Deskhand.app"
        cp -R skills "$install/skills"
        echo "Installed into $install"
    done
done
