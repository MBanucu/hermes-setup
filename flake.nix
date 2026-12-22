{
  description = "Hermes Agent personal-assistant setup: herdr/freebuff dispatch, synchronized Markdown memory, NixOS and Termux installation";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    hermes-agent.url = "github:NousResearch/hermes-agent";
  };

  outputs = { self, nixpkgs, hermes-agent }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      packages = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          hermes = hermes-agent.packages.${system}.default;
        in
        {
          # Hermes with an isolated trial home, the herdr MCP server, the
          # freebuff-herdr skill, and the synchronized memory repository.
          hermes-trial = pkgs.writeShellApplication {
            name = "hermes";
            runtimeInputs = [ hermes pkgs.git pkgs.python3 ];
            text = ''
              export HERMES_HOME="''${HERMES_HOME:-$HOME/hermes-trial/home}"
              mkdir -p "$HERMES_HOME/skills/freebuff-herdr" \
                       "$HOME/hermes-trial/herdr-mcp"
              cp -f ${./herdr-mcp/herdr_mcp_server.py} \
                    "$HOME/hermes-trial/herdr-mcp/herdr_mcp_server.py"
              cp -f ${./skills/freebuff-herdr/SKILL.md} \
                    "$HERMES_HOME/skills/freebuff-herdr/SKILL.md"
              if [ ! -f "$HERMES_HOME/config.yaml" ]; then
                cat > "$HERMES_HOME/config.yaml" <<YAML
              model:
                provider: opencode-go
                default: deepseek-v4.1-flash
              mcp_servers:
                herdr:
                  command: python3
                  args:
                    - $HOME/hermes-trial/herdr-mcp/herdr_mcp_server.py
                  env:
                    HERDR_BIN: herdr
                    HERDR_MCP_AUDIT_LOG: $HOME/hermes-trial/audit.log
              YAML
              fi
              exec hermes "$@"
            '';
          };
          default = self.packages.${system}.hermes-trial;
        });

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.hermes-trial}/bin/hermes";
        };
      });

      # Home Manager module: wrapper on PATH plus automatic memory sync
      # (pull on start, then every two minutes; linger is a system setting,
      # enable it once with `loginctl enable-linger $USER`).
      homeManagerModules.default = { config, lib, pkgs, ... }:
        let cfg = config.services.hermes-setup;
        in {
          options.services.hermes-setup = {
            enable = lib.mkEnableOption "Hermes personal-assistant setup";
            memoryRepo = lib.mkOption {
              type = lib.types.str;
              default = "${config.home.homeDirectory}/hermes-memory";
              description = "Working copy of the synchronized memory repository.";
            };
          };
          config = lib.mkIf cfg.enable {
            home.packages = [ self.packages.${pkgs.system}.hermes-trial ];
            systemd.user.services.hermes-memory-sync = {
              Unit = {
                Description = "Synchronize Hermes memory repository";
                After = [ "network-online.target" ];
                Wants = [ "network-online.target" ];
              };
              Service = {
                Type = "oneshot";
                ExecStart = "${cfg.memoryRepo}/sync.sh sync";
              };
              Install.WantedBy = [ "default.target" ];
            };
            systemd.user.timers.hermes-memory-sync = {
              Unit.Description = "Periodic Hermes memory synchronization";
              Timer = {
                OnBootSec = "1min";
                OnUnitActiveSec = "2min";
                Persistent = true;
                Unit = "hermes-memory-sync.service";
              };
              Install.WantedBy = [ "timers.target" ];
            };
          };
        };

      # NixOS module: same sync automation as a user service for one user,
      # plus the wrapper in system packages.
      nixosModules.default = { config, lib, pkgs, ... }:
        let cfg = config.services.hermes-setup;
        in {
          options.services.hermes-setup = {
            enable = lib.mkEnableOption "Hermes personal-assistant setup";
            user = lib.mkOption {
              type = lib.types.str;
              description = "User whose memory repository is synchronized.";
            };
            memoryRepo = lib.mkOption {
              type = lib.types.str;
              default = "/home/${cfg.user}/hermes-memory";
              description = "Working copy of the synchronized memory repository.";
            };
          };
          config = lib.mkIf cfg.enable {
            environment.systemPackages = [
              self.packages.${pkgs.system}.hermes-trial
            ];
            users.users.${cfg.user}.linger = true;
            systemd.user.services.hermes-memory-sync = {
              description = "Synchronize Hermes memory repository";
              after = [ "network-online.target" ];
              wants = [ "network-online.target" ];
              serviceConfig = {
                Type = "oneshot";
                ExecStart = "${cfg.memoryRepo}/sync.sh sync";
              };
              wantedBy = [ "default.target" ];
            };
            systemd.user.timers.hermes-memory-sync = {
              description = "Periodic Hermes memory synchronization";
              timerConfig = {
                OnBootSec = "1min";
                OnUnitActiveSec = "2min";
                Persistent = true;
                Unit = "hermes-memory-sync.service";
              };
              wantedBy = [ "timers.target" ];
            };
          };
        };
    };
}
