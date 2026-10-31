{ self }:
{
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}:
let
  cfg = config.programs.niri;
  value = builtins.toJSON;
  arguments = values: lib.concatMapStringsSep " " value (lib.toList values);
  properties =
    attrs: lib.concatStringsSep " " (lib.mapAttrsToList (name: v: "${name}=${value v}") attrs);
  block =
    name: args: children:
    "${value name} ${args} {\n${children}\n}";
  binds = cfg.settings.binds or { };
  bindProperties = if binds ? repeat then properties { inherit (binds) repeat; } else "";
  nodes =
    children:
    lib.concatStringsSep "\n" (
      if builtins.isList children then map nodes children else lib.mapAttrsToList node children
    );
  generic = v: v ? _args || v ? _props || v ? _children;
  node =
    name: v:
    if name == "_children" then
      nodes v
    else if builtins.isAttrs v then
      if generic v then
        let
          args = lib.concatStringsSep " " (
            lib.filter (s: s != "") [
              (arguments (v._args or [ ]))
              (properties (v._props or { }))
            ]
          );
        in
        if v ? _children then block name args (nodes v._children) else "${value name} ${args}"
      else if
        builtins.elem name [
          "position"
          "default-floating-position"
          "active-gradient"
          "inactive-gradient"
          "urgent-gradient"
        ]
        || (name == "variable-refresh-rate" && v ? on-demand)
      then
        "${value name} ${properties v}"
      else if name == "block-out-from" && v ? target then
        "${value name} ${value v.target} ${properties (removeAttrs v [ "target" ])}"
      else
        block name "" (nodes v)
    else if builtins.isList v && lib.all builtins.isAttrs v then
      block name "" (lib.concatMapStringsSep "\n" nodes v)
    else
      "${value name} ${arguments v}";
  rule =
    name: attrs:
    block name "" (
      lib.concatStringsSep "\n" (
        (map (v: "match ${properties v}") (attrs.matches or [ ]))
        ++ (map (v: "exclude ${properties v}") (attrs.excludes or [ ]))
        ++ [
          (nodes (
            removeAttrs attrs [
              "matches"
              "excludes"
            ]
          ))
        ]
      )
    );
  parts = [
    (nodes (
      removeAttrs cfg.settings [
        "binds"
        "outputs"
        "workspaces"
        "window-rules"
        "layer-rules"
        "spawn-at-startup"
        "spawn-sh-at-startup"
      ]
    ))
    (lib.optionalString (binds != { }) (
      block "binds" bindProperties (
        lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            key: binding:
            block key (properties (removeAttrs binding [ "action" ])) (
              lib.concatStringsSep "\n" (
                lib.mapAttrsToList (
                  name: v:
                  if builtins.isAttrs v && v != { } && !(generic v) then
                    "${value name} ${properties v}"
                  else
                    node name v
                ) binding.action
              )
            )
          ) (removeAttrs binds [ "repeat" ])
        )
      )
    ))
  ]
  ++ (lib.mapAttrsToList (name: v: block "output" (value name) (nodes v)) (
    cfg.settings.outputs or { }
  ))
  ++ (lib.mapAttrsToList (name: v: block "workspace" (value name) (nodes v)) (
    cfg.settings.workspaces or { }
  ))
  ++ (map (rule "window-rule") (cfg.settings.window-rules or [ ]))
  ++ (map (rule "layer-rule") (cfg.settings.layer-rules or [ ]))
  ++ (map (v: "spawn-at-startup ${arguments v}") (cfg.settings.spawn-at-startup or [ ]))
  ++ (map (v: "spawn-sh-at-startup ${value v}") (cfg.settings.spawn-sh-at-startup or [ ]))
  ++ [ cfg.extraConfig ];
  text = lib.concatStringsSep "\n" parts;
in
{
  # Keep Niri's desktop integrations declarative here without inheriting the
  # nixpkgs module's Nautilus and Secret Service defaults.
  disabledModules = [ "programs/wayland/niri.nix" ];

  options.programs.niri = {
    enable = lib.mkEnableOption "Niri, a scrollable-tiling Wayland compositor";
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.niri;
      defaultText = lib.literalExpression "self.packages.\${pkgs.stdenv.hostPlatform.system}.niri";
      description = "The Niri package to use.";
    };

    settings = lib.mkOption {
      type = lib.types.submodule {
        freeformType = lib.types.attrsOf lib.types.anything;
        options = lib.genAttrs [ "window-rules" "layer-rules" "spawn-at-startup" "spawn-sh-at-startup" ] (
          name:
          lib.mkOption {
            type = lib.types.listOf lib.types.anything;
            default = [ ];
            description = "Niri ${name}.";
          }
        );
      };
      default = { };
      description = ''
        Niri settings for /etc/niri/config.kdl. This fallback is used when no
        CLI config flag, NIRI_CONFIG or ~/.config/niri/config.kdl is present.
        It is not merged with other configuration.
        Bindings contain action and optional properties such as repeat.
        Nodes can use _args for scalar arguments, _props for properties and
        _children for child nodes as an attrset or an ordered list of attrsets.
        Top-level _children also supports ordered and repeated nodes.
        Relative include paths fail validation because it runs in /nix/store.
      '';
    };
    extraConfig = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Additional KDL appended to the fallback configuration. Relative include paths fail validation because it runs in /nix/store.";
    };
    checkConfig = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Validate the generated configuration with niri validate.";
    };
    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default =
        if !cfg.enable || !(lib.any (part: part != "") parts) then
          null
        else if cfg.checkConfig then
          pkgs.runCommand "niri-config.kdl" { } ''
            cp ${pkgs.writeText "niri-config.kdl" text} $out
            ${lib.getExe cfg.package} validate -c $out
          ''
        else
          pkgs.writeText "niri-config.kdl" text;
      readOnly = true;
      internal = true;
      description = "Generated fallback configuration, or null when no configuration is supplied.";
    };
  };
  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (import (modulesPath + "/programs/wayland/wayland-session.nix") {
        inherit lib pkgs;
        enableWlrPortal = false;
        enableXWayland = false;
      })
      {
        environment.systemPackages = [ cfg.package ];
        services.displayManager.sessionPackages = [ cfg.package ];
        services.displayManager.defaultSession = lib.mkDefault "niri";
        systemd.packages = [ cfg.package ];

        xdg.portal = {
          enable = lib.mkDefault true;
          config.niri = {
            default = [
              "gnome"
              "gtk"
            ];
            "org.freedesktop.impl.portal.Access" = "gtk";
            "org.freedesktop.impl.portal.FileChooser" = "gtk";
            "org.freedesktop.impl.portal.Notification" = "gtk";
          };
          extraPortals = [ pkgs.xdg-desktop-portal-gnome ];
        };

        services.gnome.at-spi2-core.enable = lib.mkDefault true;
        environment.etc = lib.mkIf (cfg.configFile != null) {
          "niri/config.kdl".source = cfg.configFile;
        };
        systemd.user.services.niri = {
          reloadTriggers = lib.optional (cfg.configFile != null) cfg.configFile;
          restartIfChanged = false;
          enableDefaultPath = false;
          serviceConfig.ExecReload = "${lib.getExe cfg.package} msg action load-config-file";
        };
      }
    ]
  );
}
