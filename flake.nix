{
  description = "Reproducible NixOS-based email server with containerized mail stack";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    flake-utils.url = "github:numtide/flake-utils";

    # Config input - override for different configs:
    # deploy.sh auto-selects based on host architecture
    mail-server-config = {
      url = "path:./config/default-x86_64";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, flake-utils, mail-server-config }:
    let
      # Systems we support
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];

      # Helper to generate outputs for each system
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;

      # Nixpkgs instantiated for each system
      nixpkgsFor = forAllSystems (system: import nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: builtins.elem (nixpkgs.lib.getName pkg) [
          "terraform"
        ];
      });

      # Import mail server configuration from the config input
      # Merges account files from config/<name>/accounts/ into the users attribute
      mailServerConfig =
        let
          baseConfig = import "${mail-server-config}/mail-server.nix";
          accountsDir = "${mail-server-config}/accounts";
          accountUsers =
            if builtins.pathExists accountsDir then
              let
                entries = builtins.readDir accountsDir;
                userNames = builtins.attrNames entries;
              in
              builtins.listToAttrs (map (name: {
                inherit name;
                value = builtins.replaceStrings ["\n"] [""]
                  (builtins.readFile "${accountsDir}/${name}");
              }) userNames)
            else {};
        in
          baseConfig // { users = (baseConfig.users or {}) // accountUsers; };

      # NixOS VM tests: check name -> test file (each takes { pkgs, self })
      vmTests = {
        # VM integration test
        mail-server-integration = ./nix/tests/mail-server-test.nix;
        # Standalone OpenSMTPd test (no Dovecot or Rspamd needed)
        opensmtpd-standalone = ./nix/tests/opensmtpd-test.nix;
        # Standalone Dovecot test (IMAP/LMTP only)
        dovecot-standalone = ./nix/tests/dovecot-test.nix;
        # Mail delivery integration test (OpenSMTPd + Dovecot)
        mail-delivery = ./nix/tests/mail-delivery-test.nix;
        # Standalone Rspamd test (spam filtering without OpenSMTPd)
        rspamd-standalone = ./nix/tests/rspamd-test.nix;
        # OpenSMTPd + Rspamd integration test (spam filtering and DKIM signing)
        opensmtpd-rspamd = ./nix/tests/opensmtpd-rspamd-test.nix;
        # Dovecot + Rspamd integration test (spam/ham learning via IMAP)
        dovecot-rspamd = ./nix/tests/dovecot-rspamd-test.nix;
        # Format data volume service test (verifies disk formatting logic)
        format-data-volume = ./nix/tests/format-data-volume-test.nix;
        # Monit alerting test (verifies threshold detection)
        monit-alerts = ./nix/tests/monit-test.nix;
      };

      # Run a VM test with a foreign-architecture guest. The test driver and
      # qemu run natively on hostSystem; only the guest is emulated (QEMU TCG).
      # Guest packages are built for guestSystem (needs binfmt emulation or a
      # remote builder for guestSystem).
      mkEmulatedVmTest = { hostSystem, guestSystem }: testFile:
        let
          hostPkgs = nixpkgsFor.${hostSystem};
          guestPkgs = nixpkgsFor.${guestSystem};
          nixosLib = import "${nixpkgs}/nixos/lib" { inherit (nixpkgs) lib; };

          # Drop-in replacement for pkgs.testers.runNixOSTest, which would
          # otherwise use guestPkgs for the driver and qemu as well (making
          # them run under qemu-user too: double emulation).
          runNixOSTest = testModule: nixosLib.runTest {
            imports = [ testModule ];
            inherit hostPkgs;
            node.pkgs = guestPkgs;
            # qemu_test only includes the host's own target; full qemu has
            # qemu-system-<guest>
            qemu.package = hostPkgs.qemu;
            defaults = { lib, ... }: {
              # TCG can use multiple host threads (MTTCG); with fewer vCPUs
              # udev coldplug is slow enough that the backdoor's serial
              # device wait times out
              virtualisation.cores = lib.mkForce 4;
              systemd.settings.Manager = {
                DefaultDeviceTimeoutSec = lib.mkForce 1800;
                DefaultTimeoutStartSec = lib.mkForce 1800;
              };
            };
          };
        in
        # Tests keep the guest pkgs (their scripts run guest binaries such as
        # swaks inside the VM); only runNixOSTest is swapped.
        import testFile {
          pkgs = guestPkgs // { testers = guestPkgs.testers // { inherit runNixOSTest; }; };
          inherit self;
        };

    in
    {
      # Container images built with dockerTools
      packages = forAllSystems (system:
        let
          pkgs = nixpkgsFor.${system};
        in
        {
          opensmtpd-image = pkgs.callPackage ./nix/containers/opensmtpd.nix { };
          dovecot-image = pkgs.callPackage ./nix/containers/dovecot.nix { };
          rspamd-image = pkgs.callPackage ./nix/containers/rspamd.nix { };
          redis-image = pkgs.callPackage ./nix/containers/redis.nix { };

          # Convenience target to build all images
          all-images = pkgs.linkFarm "all-images" [
            { name = "opensmtpd-image"; path = self.packages.${system}.opensmtpd-image; }
            { name = "dovecot-image"; path = self.packages.${system}.dovecot-image; }
            { name = "rspamd-image"; path = self.packages.${system}.rspamd-image; }
            { name = "redis-image"; path = self.packages.${system}.redis-image; }
          ];

          # Terraform variables generated from Nix config
          tfvars = import ./nix/tfvars.nix {
            inherit pkgs mailServerConfig;
            mailDns = self.lib.mailDns;
          };

          # Terraform from pinned nixpkgs (for deploy.sh)
          terraform = pkgs.terraform;

          # AWS CLI from pinned nixpkgs (for deploy.sh)
          awscli = pkgs.awscli2;

          # OpenSSL and dig for e2e tests in deploy.sh
          openssl = pkgs.openssl;
          dig = pkgs.dnsutils;

          # mkpasswd for account password hashing
          mkpasswd = pkgs.mkpasswd;

          # swaks for SMTP testing in e2e
          swaks = pkgs.swaks;
        }
      );

      # NixOS configuration for the mail server
      # Architecture determined by mailServerConfig.architecture
      nixosConfigurations.mail-server = nixpkgs.lib.nixosSystem {
        system = mailServerConfig.architecture;
        modules = [
          ./nix/nixos/configuration.nix
          ./nix/nixos/hardware-ec2.nix
          ./nix/nixos/networking.nix
          ./nix/nixos/mail-server.nix
          ./nix/nixos/mail-dns.nix
          ./nix/nixos/monit-alerts.nix
        ];
        specialArgs = {
          inherit self mailServerConfig;
        };
      };

      # Export mail DNS records for tfvars
      # spfRecord and dmarcRecord are derivations containing validated strings
      # Use builtins.readFile to get the string (this forces validation)
      lib.mailDns = let
        dnsConfig = self.nixosConfigurations.mail-server.config.mailDns;
      in {
        # Derivations (build to get validated strings)
        inherit (dnsConfig) spfRecord dmarcRecord;
        # Config values
        spfEnabled = dnsConfig.spf.enable;
        dmarcEnabled = dnsConfig.dmarc.enable;
      };

      # Development shell with useful tools
      devShells = forAllSystems (system:
        let
          pkgs = nixpkgsFor.${system};
        in
        {
          default = pkgs.mkShell {
            buildInputs = with pkgs; [
              # Terraform for infrastructure
              terraform

              # AWS CLI for ECR and other AWS operations
              awscli2

              # Container tools
              podman
              skopeo

              # Useful utilities
              jq
              openssl

              # Mail testing
              swaks
            ];

            shellHook = ''
              echo "Email server development environment"
              echo ""
              echo "Available commands:"
              echo "  nix build .#opensmtpd-image  - Build OpenSMTPd container"
              echo "  nix build .#dovecot-image    - Build Dovecot container"
              echo "  nix build .#rspamd-image     - Build Rspamd container"
              echo "  nix build .#all-images       - Build all containers"
              echo ""
              echo "  nix flake check              - Run all tests"
              echo ""
              echo "  ./scripts/deploy.sh          - Deploy to EC2 via nixos-rebuild"
              echo "  ./scripts/deploy.sh --help   - Show deploy options"
              echo ""

              # Enable tab completion for deploy.sh
              source ./scripts/deploy-completion.bash 2>/dev/null || true
            '';
          };
        }
      );

      # Checks for CI
      checks = forAllSystems (system:
        let
          pkgs = nixpkgsFor.${system};
          smokeTests = import ./nix/tests/container-smoke-tests.nix { inherit pkgs self; };
        in
        {
          # Verify container images build
          opensmtpd-image = self.packages.${system}.opensmtpd-image;
          dovecot-image = self.packages.${system}.dovecot-image;
          rspamd-image = self.packages.${system}.rspamd-image;
          redis-image = self.packages.${system}.redis-image;

          # Config validation tests (fast, no containers needed)
          inherit (smokeTests)
            rspamd-config-check
            opensmtpd-config-check
            dovecot-config-check
            dkim-route53-change-batch-check;
        }
        # NixOS config and VM tests only on the configured architecture
        # (VM tests require KVM; nix flake check runs only checks matching host system)
        // (if system == mailServerConfig.architecture then {
          # Verify NixOS configuration evaluates
          nixos-config = self.nixosConfigurations.mail-server.config.system.build.toplevel;
        }
        # VM tests (see vmTests above)
        // builtins.mapAttrs (_: testFile: import testFile { inherit pkgs self; }) vmTests
        else {})
      );

      # aarch64 VM tests run from an x86_64 host (driver + qemu native, guest
      # emulated). Kept out of `checks` so `nix flake check` stays fast; run with
      #   nix build -L .#aarch64-vm-tests.<test>
      # Requires aarch64-linux in extra-platforms (binfmt) to build the guest.
      legacyPackages.x86_64-linux.aarch64-vm-tests =
        builtins.mapAttrs
          (_: mkEmulatedVmTest { hostSystem = "x86_64-linux"; guestSystem = "aarch64-linux"; })
          vmTests;
    };
}
