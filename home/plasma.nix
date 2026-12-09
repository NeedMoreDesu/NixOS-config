{
  plasma-manager,
  config,
  lib,
  ...
}:
{
  imports = [ plasma-manager.homeModules.plasma-manager ];

  programs.plasma = {
    enable = true;

    # plasma-manager's panels desktop script normally deletes
    # plasma-org.kde.plasma.desktop-appletsrc first, to stop it growing
    # (upstream #76). Plasma 6 keeps the desktop wallpaper in that same file,
    # and a wallpaper written by a desktop script *after* the wipe is not
    # repainted by the running plasmashell (its wallpaper item keeps the old
    # pixmap until the item is recreated at next login) - this is why GUI
    # wallpaper changes kept reverting. The deletion is disabled below, and
    # the wallpaper is declared here so it is re-applied after the panel
    # layout is rebuilt (wallpaper script priority 3 > panels priority 2).
    #
    # The value is a STRING under XDG data, not a path literal: a flake path
    # (`../assets/wallpaper.jpg`) stringifies to
    # /nix/store/<flake-git-source>/assets/wallpaper.jpg, which nothing in the
    # built system references, so nyx's nix-collect-garbage deletes it and the
    # wallpaper falls back to the default. The xdg.dataFile below points at
    # the home-manager generation (a GC root) instead.
    workspace = {
      wallpaper = "${config.xdg.dataHome}/wallpapers/wallpaper.jpg";
      # 3840x2160 source, screens are 16:9: crop rather than distort.
      wallpaperFillMode = "preserveAspectCrop";
    };

    # Keep plasma-org.kde.plasma.desktop-appletsrc: it is the only on-disk
    # home of the desktop wallpaper and other live containment state. The
    # upstream growth fix (#76) makes plasmashell fall back to the default
    # wallpaper; a little stale applet config is the cheaper trade. If the
    # file ever grows, prune it once, while plasmashell is stopped.
    startup.desktopScript."panels".preCommands = lib.mkForce "";

    # Direct keyboard-layout selection (KWin's global shortcut actions, named
    # after the xkb layout descriptions: extraLayouts.description / evdev.xml).
    # Meta+Alt+N is free; Super rides the physical Ctrl key (xremap
    # Control_L->Super_L), so this is the Mac "Option+Cmd+N" muscle-memory
    # version. Alt+Space cycles (xkb option), and
    # Meta+Alt+K / Meta+Alt+L (next / last-used) are KWin defaults.
    shortcuts = {
      "KDE Keyboard Layout Switcher" = {
        "Switch keyboard layout to English (UK, Macintosh) with grave" = "Meta+Alt+1";
        "Switch keyboard layout to Ukrainian" = "Meta+Alt+2";
      };
      # kwin section keys = kglobalshortcutsrc action names.
      "kwin" = {
        "Switch One Desktop to the Left" = "Meta+Left";
        "Switch One Desktop to the Right" = "Meta+Right";
        "Window to Previous Desktop" = "Meta+Ctrl+Left";
        "Window to Next Desktop" = "Meta+Ctrl+Right";
        # Directional focus defaults to Meta+Alt+arrows, colliding with the
        # desktop actions above. Tiling + Alt+Tab cover focus instead.
        "Switch Window Left" = "none";
        "Switch Window Right" = "none";
        "Switch Window Up" = "none";
        "Switch Window Down" = "none";
        "Window Maximize" = "Meta+Up";
        "Window Restore" = "Meta+Down";
        "Overview" = "Meta+Tab";
        # Meta+Tab is a DEFAULT secondary binding of the window switcher;
        # re-assert single bindings here so Overview owns Meta+Tab /
        # Meta+Shift+Tab exclusively.
        "Walk Through Windows" = "Alt+Tab";
        "Walk Through Windows (Reverse)" = "Alt+Shift+Tab";
        # Tiling keeps the KWin-default Meta+Left/Right. Top/Bottom stay
        # pinned "none" so they don't collide with Meta+Up/Down
        # (maximize/restore); "none" in the custom field kills the default.
        "Window Quick Tile Left" = "Meta+Alt+Left";
        "Window Quick Tile Right" = "Meta+Alt+Right";
        "Window Quick Tile Top" = "none";
        "Window Quick Tile Bottom" = "none";
      };
    };

    # Idle policy: lock at 20m, panel power-off at 25m, suspend at 40m
    # (kwinrc/kcfg defaults were 5m/10m). Journal proof that powerdevil used
    # to auto-suspend unasked (Nov 8 16:40, Nov 9 01:47, 16:14) - now an
    # explicit, declared policy.
    powerdevil.AC = {
      turnOffDisplay.idleTimeout = 25 * 60;
      autoSuspend = {
        action = "sleep";
        idleTimeout = 40 * 60;
      };
    };

    configFile = {
      "kwinrc"."Xwayland"."Scale" = 2.0;
      # Klipper clipboard auto-mirror was tested and rejected (2026-11-07,
      # see the pasteboard branch's DESIGN.md §12); pinned false so
      # re-enabling it via the KCM doesn't silently become policy.
      "klipperrc"."General"."SyncClipboards" = false;
      # kscreenlocker Daemon.Timeout is in MINUTES (kcfg Double), Autolock
      # default true; LockGrace default 5s.
      "kscreenlockerrc"."Daemon"."Timeout" = 20;
      # All 8 legacy screen edges/corners pinned to None (Overview moved
      # to Meta+Tab); GUI-configured corners would otherwise drift. These
      # only cover the built-in actions (Show Desktop, KRunner, ...) -
      # effect-registered borders are separate, see Effect-overview below.
      "kwinrc"."ElectricBorders" = {
        Top = "None";
        TopRight = "None";
        Right = "None";
        BottomRight = "None";
        Bottom = "None";
        BottomLeft = "None";
        Left = "None";
        TopLeft = "None";
      };
      # The Overview effect registers its OWN screen edge: its kcfg
      # defaults BorderActivate to ElectricTopLeft, so the top-left corner
      # opened Overview even with every [ElectricBorders] entry None.
      # ElectricNone is the enum sentinel (9, what the Screen Edges KCM
      # writes for "No Action") and reserves no edge.
      "kwinrc"."Effect-overview"."BorderActivate" = "9";
    };

    # Mirrors ~/.config/plasma-org.kde.plasma.desktop-appletsrc:
    # left-edge panel with stock widget order.
    panels = [
      {
        location = "left";
        floating = true;
        opacity = "translucent";
        # plasma-manager has no option for this one yet; stored as
        # floatingApplets in the containment's [General] group.
        extraSettings = "panel.floatingApplets = true;";
        widgets = [
          {
            kickoff = { };
          }
          {
            iconTasks = {
              # Dock pins; list order = dock order. GUI pin/drag edits are
              # wiped by the next nyx (the declared section is rewritten).
              launchers = [
                "applications:com.seance.app.desktop"
                "applications:librewolf.desktop"
                "applications:SourceGit.desktop"
                "applications:emacs.desktop"
                # Slot 5: Thunderbird (nixpkgs `thunderbird`, see
                # docs/packages.md). Upstream desktop file name, and its
                # StartupWMClass=thunderbird matches the pin under
                # grouping.method = byProgramName.
                "applications:thunderbird.desktop"
              ];
              # One icon per application: Emacs frames come from the shared
              # daemon (home/emacs.nix); grouping is required for the pin to
              # absorb them instead of showing a second task button.
              behavior.grouping.method = "byProgramName";
              # Global dock: running windows stay visible regardless of the
              # current virtual desktop/activity (defaults filter per desktop).
              behavior.showTasks.onlyInCurrentDesktop = false;
              behavior.showTasks.onlyInCurrentActivity = false;
            };
          }
          "org.kde.plasma.marginsseparator"
          # Keyboard layout indicator: standalone widget, NOT a tray item —
          # plasma-manager cannot configure widgets nested in the tray
          # (items.configs is upstream dead code, nix-community/plasma-manager#504),
          # and as its own widget it can pin displayStyle=flag (country-flag
          # emoji, rendered via KCountryFlagEmojiIconEngine + Noto Color Emoji).
          {
            keyboardLayout.displayStyle = "flag";
          }
          {
            systemTray = {
              items = {
                shown = [ ];
                # Plasmashell's PlasmoidRegistry auto-nests EVERY applet whose
                # metadata says X-Plasma-NotificationAreaCategory +
                # EnabledByDefault (keyboardlayout = Hardware/default-true),
                # so exclusion must be declared here, not just via GUI removal.
                # keyboardlayout is the standalone flag widget above; the
                # tray-nested clone is the duplicate this kills.
                extra = [
                  "org.kde.plasma.devicenotifier"
                  "org.kde.plasma.cameraindicator"
                  "org.kde.plasma.notifications"
                  "org.kde.plasma.manage-inputmethod"
                  "org.kde.plasma.clipboard"
                  "org.kde.plasma.mediacontroller"
                  "org.kde.plasma.brightness"
                  "org.kde.kscreen"
                  "org.kde.plasma.networkmanagement"
                  "org.kde.plasma.bluetooth"
                  "org.kde.plasma.printmanager"
                  "org.kde.plasma.volume"
                  "org.kde.plasma.battery"
                  "org.kde.plasma.weather"
                  "org.kde.plasma.dwellclicker"
                  "org.kde.plasma.keyboardindicator"
                  "org.kde.merkuro.contact.applet"
                ];
              };
            };
          }
          "org.kde.plasma.showdesktop"
          {
            pager = {
              general.displayedText = "desktopNumber";
            };
          }
        ];
      }

      # Thin top bar: one systemmonitor widget in a custom "textonly"-style
      # face (assets/plasma/ksysguard/sensorfaces/org.kde.mika.mutedtextonly)
      # shows related stats as grouped rows, then a separator and the
      # Bluetooth charge widget, then a spacer and the clock at the right
      # end. Why custom: the stock textonly face hard-codes the theme's
      # bright text color, and ksystemstats only publishes instantaneous
      # 500ms rates. The fork draws label+value in muted gray, rolls a 10s
      # average for the network/disk RATE rows (download/upload/read/write),
      # groups related sensors into one row, and renders used/total pairs
      # (RAM, VRAM) as "used / total". Labels via SensorLabels; sensor IDs
      # verified live against ksystemstats:
      # `qdbus --literal org.kde.ksystemstats1 /org/kde/ksystemstats1 allSensors`.
      # On this host gpu0 is the discrete Navi 48 (RX 9070) and gpu1 is the
      # Granite Ridge iGPU; the GPU row uses gpu0 and the iGPU row uses gpu1
      # so usage and VRAM all refer to the same device. The DSK1 row is the
      # root filesystem on the internal SSD only (see the sensor comment).
      {
        location = "top";
        height = 30;
        opacity = "translucent";
        widgets = [
          {
            systemMonitor = {
              displayStyle = "org.kde.mika.mutedtextonly";
              # color is a REQUIRED submodule option here (no default).
              # Empty labels append the value to the row without a label
              # (temperatures, and the total half of a used/total pair).
              sensors = [
                {
                  name = "cpu/all/usage";
                  label = "CPU";
                  color = "110,140,150";
                }
                {
                  name = "cpu/all/maximumTemperature";
                  label = "";
                  color = "110,140,150";
                }
                {
                  name = "gpu/gpu0/usage";
                  label = "GPU";
                  color = "130,120,150";
                }
                {
                  name = "gpu/gpu0/usedVram";
                  label = "";
                  color = "130,120,150";
                }
                {
                  name = "gpu/gpu0/totalVram";
                  label = "";
                  color = "130,120,150";
                }
                {
                  name = "gpu/gpu0/temperature";
                  label = "";
                  color = "130,120,150";
                }
                {
                  name = "gpu/gpu1/usage";
                  label = "iGPU";
                  color = "100,150,145";
                }
                {
                  name = "gpu/gpu1/usedVram";
                  label = "";
                  color = "100,150,145";
                }
                {
                  name = "gpu/gpu1/totalVram";
                  label = "";
                  color = "100,150,145";
                }
                {
                  name = "memory/physical/used";
                  label = "RAM";
                  color = "115,145,115";
                }
                {
                  name = "memory/physical/total";
                  label = "";
                  color = "115,145,115";
                }
                {
                  name = "network/all/download";
                  label = "↓";
                  color = "150,150,100";
                }
                {
                  name = "network/all/upload";
                  label = "↑";
                  color = "160,130,95";
                }
                {
                  name = "disk/all/read";
                  label = "R";
                  color = "160,105,105";
                }
                {
                  name = "disk/all/write";
                  label = "W";
                  color = "150,110,135";
                }
                # DSK1 = the single internal SSD (root fs, nvme0n1p2).
                # Deliberately NOT disk/all/usedPercent: "all" sums every
                # local filesystem ksystemstats knows, so the 3.6 TiB
                # removable sda (and its veracrypt dm-1) polluted the
                # number — it was a compound of unrelated volumes, not the
                # internal disk. ksystemstats keys mounted filesystems by
                # UUID; the whole-device "internal drive" entries
                # (disk/nvme0n1) only expose I/O rates + size, no
                # usedPercent, so the root fs UUID is the only per-disk
                # percentage sensor. Re-derive it after a reformat:
                # `lsblk -o NAME,UUID,LABEL,MOUNTPOINT`.
                {
                  name = "disk/640474f5-42cd-4714-a700-5becf9edfd85/usedPercent";
                  label = "DSK1";
                  color = "140,140,140";
                }
              ];
              # Face config (org.kde.mika.mutedtextonly/General): one row per
              # related group, with the colored indicator at the row start.
              settings = {
                "org.kde.mika.mutedtextonly/General" = {
                  groupSensors = true;
                  showIndicators = true;
                };
              };
            };
          }
          # Separator between the system stats and the Bluetooth charge widget.
          "org.kde.plasma.marginsseparator"
          # Connected Bluetooth device charge, one label per device by type
          # (K keyboard, M mouse, H headphones; see the applet's
          # contents/tools/bt-battery.sh). Own applet because ksystemstats
          # has no battery sensors — UPower/BlueZ are the only sources.
          "org.kde.mika.btbattery"
          {
            panelSpacer = { };
          }
          {
            digitalClock = {
              date = {
                enable = true;
                # "14 Nov 2026"
                format = {
                  custom = "dd MMM yyyy";
                };
                position = "besideTime";
              };
            };
          }
        ];
      }
    ];
  };

  # KDE 6.8's xdg-desktop-autostart.target can win the race against
  # plasmashell. Graphical autostart apps then start without
  # WAYLAND_DISPLAY/DISPLAY and abort ("no Qt platform plugin"), and
  # plasma-manager's panels script deletes plasma-org.kde.plasma.desktop-appletsrc
  # before its qdbus call fails, leaving Plasma's default bottom panel
  # (2026-11-21, after nyx -l). Hold the whole autostart target until the
  # compositor/session server are up.
  home.file.".config/systemd/user/xdg-desktop-autostart.target.d/10-wait-for-plasma.conf".text = ''
    [Unit]
    After=plasma-kwin_wayland.service plasma-ksmserver.service plasma-plasmashell.service
  '';

  # Custom ksysguard sensor face used by the top-bar systemmonitor widget:
  # muted label/value text plus a 10s rolling average for the network/disk
  # rate rows (the stock textonly face can do neither).
  xdg.dataFile."ksysguard/sensorfaces/org.kde.mika.mutedtextonly".source =
    ../assets/plasma/ksysguard/sensorfaces/org.kde.mika.mutedtextonly;

  # Top-bar Bluetooth battery stat (org.kde.mika.btbattery). Plasma5Support's
  # executable data source runs contents/tools/bt-battery.sh, which intersects
  # the BlueZ connected set with UPower's charge levels, so only current
  # Bluetooth peripherals show up (a Magic Keyboard on USB does not).
  xdg.dataFile."plasma/plasmoids/org.kde.mika.btbattery".source =
    ../assets/plasma/plasmoids/org.kde.mika.btbattery;

  # Desktop wallpaper referenced by programs.plasma.workspace.wallpaper. Keep
  # it in XDG data so the store copy is GC-rooted by the home-manager
  # generation (see the comment there).
  xdg.dataFile."wallpapers/wallpaper.jpg".source = ../assets/wallpaper.jpg;
}
