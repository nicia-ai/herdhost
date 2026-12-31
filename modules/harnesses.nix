{ config, lib, pkgs, inputs, ... }:
let
  inherit (config.herdhost) deniedCommands;
  inherit (config.users.users.agent) home;
  agents = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};
  json = pkgs.formats.json { };

  apiKeyVariables = [
    "ANTHROPIC_API_KEY"
    "GEMINI_API_KEY"
    "OPENAI_API_KEY"
    "OPENROUTER_API_KEY"
  ];
  keysFile = "${home}/.config/herdhost/keys.env";
  # Caches every sandboxed session shares.
  sharedCaches = [
    ".cache/pnpm"
    ".cache/sccache"
    ".cache/uv"
    ".cargo"
    ".local/share/pnpm/store"
    ".local/state/pnpm"
  ];
  keysTemplate = pkgs.writeText "keys.env" ''
    # API keys for the coding harnesses, loaded by every new shell. Leave a key
    # commented out to use a subscription login instead.
    ${lib.concatMapStringsSep "\n" (name: "#${name}=") apiKeyVariables}
  '';

  claudeDefaults = json.generate "claude-settings.json" {
    sandbox = {
      enabled = true;
      failIfUnavailable = true;
      network.allowedDomains = [
        "api.github.com"
        "github.com"
        "registry.npmjs.org"
        "index.crates.io"
        "static.crates.io"
        "pypi.org"
        "files.pythonhosted.org"
      ];
      # sccache startup notification and Cargo's jobserver use Unix IPC.
      network.allowAllUnixSockets = true;
      filesystem.allowWrite = map (directory: "~/${directory}") sharedCaches;
    };
  };

  antigravityDefaults = json.generate "antigravity-settings.json" {
    permissions.deny = map (command: "command(${command})") deniedCommands;
  };
in
lib.mkIf config.herdhost.harnesses {
  environment.systemPackages = [
    agents.antigravity-cli
    agents.claude-code
    agents.codex
    agents.herdr
    agents.opencode
    # Claude Code's sandbox
    pkgs.bubblewrap
    pkgs.socat
  ];

  # Machine-level policy. Each harness merges it over the user's own settings,
  # which stay writable.
  environment.etc = {
    "claude-code/managed-settings.json" = {
      mode = "0444"; # a real file: Claude Code warns about links out of /etc
      source = json.generate "claude-managed-settings.json" {
        env.DISABLE_AUTOUPDATER = "1";
        permissions.deny = map (command: "Bash(${command}:*)") deniedCommands;
        sandbox.credentials = {
          files = map (path: { inherit path; mode = "deny"; }) [ "~/.ssh" keysFile ];
          envVars = map (name: { inherit name; mode = "deny"; }) apiKeyVariables;
        };
      };
    };

    "opencode/opencode.json".source = json.generate "opencode.json" {
      "$schema" = "https://opencode.ai/config.json";
      autoupdate = false;
      permission.bash = lib.genAttrs (map (command: "${command}*") deniedCommands) (_: "deny");
    };

    "codex/rules/herdhost.rules".text = lib.concatMapStrings (command: ''
      prefix_rule(pattern = ${builtins.toJSON (lib.splitString " " command)}, decision = "forbidden", justification = "This is a human step")
    '') deniedCommands;
  };

  # `C` copies only when the target does not exist, so these are first-boot
  # defaults that the user and the harnesses are free to change.
  systemd.tmpfiles.rules = [
    "d ${home}/.config 0755 agent users -"
    "d ${home}/.config/herdhost 0700 agent users -"
    "C ${keysFile} 0600 agent users - ${keysTemplate}"
    "d ${home}/.claude 0700 agent users -"
    "C ${home}/.claude/settings.json 0600 agent users - ${claudeDefaults}"
    "d ${home}/.codex 0700 agent users -"
    "d ${home}/.config/opencode 0755 agent users -"
    "d ${home}/.gemini 0700 agent users -"
    "d ${home}/.gemini/antigravity-cli 0700 agent users -"
    "C ${home}/.gemini/antigravity-cli/settings.json 0600 agent users - ${antigravityDefaults}"
  ]
  # The sandbox can only bind directories that already exist. Parents are listed
  # so they belong to `agent` rather than root.
  ++ map (directory: "d ${home}/${directory} 0755 agent users -") (
    [
      ".cache"
      ".local"
      ".local/share"
      ".local/share/pnpm"
      ".local/state"
    ]
    ++ sharedCaches
  );

  programs.bash.interactiveShellInit = ''
    if [ -O ${keysFile} ]; then
      set -a
      source ${keysFile}
      set +a
    fi
  '';
}
