{ ... }:
{
  # Pi model catalog for the local Inkling services. assets/pi/models.json is
  # policy; pi's own agent state (auth, sessions, model cache) stays
  # user-local under the same directory. `force` re-links over hand edits.
  home.file.".pi/agent/models.json".source = ../assets/pi/models.json;
  home.file.".pi/agent/models.json".force = true;
}
