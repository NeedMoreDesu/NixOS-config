# Per-host shell entry, sourced from ~/.bashrc (once the repo is cloned on
# boxxo and wired up there). Server host: no local AI services and no agent
# CLIs (llm-agents is not imported), so no BOX_DEFAULT_PORTS and no
# agents.sh; `nyx` builds the boxxo key.
NYX_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NYX_HOST=boxxo

. "$NYX_REPO/shell/box.sh"
. "$NYX_REPO/shell/nyx.sh"
. "$NYX_REPO/shell/aliases.sh"