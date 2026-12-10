{ ... }:
{
  # Pi model catalog for the local Qwen4/Radiance (8092) and Inkling (8089,
  # 8091) services. assets/pi/models.json is policy; pi's own agent state
  # (auth, sessions, model cache) stays user-local under the same directory.
  # `force` re-links over hand edits.
  home.file.".pi/agent/models.json".source = ../assets/pi/models.json;
  home.file.".pi/agent/models.json".force = true;

  # Extra pi themes (built-ins are system/dark/light only). Linked by name so
  # pi discovers them as ~/.pi/agent/themes/<name>.json; select in /settings.
  # `force` lets activation replace a hand-made runtime symlink.
  home.file.".pi/agent/themes/chrome-orchid.json".source =
    ../assets/pi/themes/chrome-orchid.json;
  home.file.".pi/agent/themes/chrome-orchid.json".force = true;
  home.file.".pi/agent/themes/amethyst-mist.json".source =
    ../assets/pi/themes/amethyst-mist.json;
  home.file.".pi/agent/themes/amethyst-mist.json".force = true;

  # Extension replacing the built-in footer stats line (denser layout, no R
  # column). Extensions are auto-discovered by filename in this directory.
  home.file.".pi/agent/extensions/status-line.ts".source =
    ../assets/pi/extensions/status-line.ts;
  home.file.".pi/agent/extensions/status-line.ts".force = true;
}
