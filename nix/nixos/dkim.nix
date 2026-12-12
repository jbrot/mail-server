# DKIM key manager - generates keys on first boot and optionally creates Route53 TXT records
# nix/nixos/dkim.nix

{ config, lib, pkgs, ... }:

let
  cfg = config.services.dkimKeyManager;

  changeBatchBuilder = pkgs.callPackage ./dkim-route53-change-batch.nix { };

  keyPath = "/data/rspamd/dkim/${cfg.domain}.${cfg.selector}.key";
  pubKeyPath = "/data/rspamd/dkim/${cfg.domain}.${cfg.selector}.txt";
  dnsRecordName = "${cfg.selector}._domainkey.${cfg.domain}";
in
{
  options.services.dkimKeyManager = {
    enable = lib.mkEnableOption "DKIM key manager";

    domain = lib.mkOption {
      type = lib.types.str;
      description = "Email domain for DKIM signing";
    };

    selector = lib.mkOption {
      type = lib.types.str;
      default = "mail";
      description = "DKIM selector";
    };

    keyBits = lib.mkOption {
      type = lib.types.ints.between 2048 4096;
      default = 4096;
      description = ''
        RSA key size in bits for newly generated keys. Existing keys are not
        regenerated; change the selector to rotate to a new key.
        RFC 8301 requires verifiers to support 1024-4096 bit keys.
      '';
    };

    route53 = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Create Route53 TXT record for DKIM public key";
      };

      zoneId = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Route53 hosted zone ID";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.dkim-key-manager = {
      description = "Generate DKIM key and optionally create Route53 record";
      wantedBy = [ "multi-user.target" ];
      before = [ "podman-rspamd.service" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };

      path = [ pkgs.rspamd pkgs.awscli2 pkgs.jq changeBatchBuilder ];

      script = ''
        set -euo pipefail

        KEY_PATH="${keyPath}"
        PUB_PATH="${pubKeyPath}"
        SELECTOR="${cfg.selector}"
        DOMAIN="${cfg.domain}"
        DNS_RECORD="${dnsRecordName}"

        # Check if key already exists
        if [ -f "$KEY_PATH" ]; then
          echo "DKIM key already exists at $KEY_PATH"
          exit 0
        fi

        ${lib.optionalString cfg.route53.enable ''
        # Check if Route53 record already exists
        EXISTING=$(aws route53 list-resource-record-sets \
          --hosted-zone-id "${cfg.route53.zoneId}" \
          --query "ResourceRecordSets[?Name=='$DNS_RECORD.' && Type=='TXT']" \
          --output json)

        if [ "$(echo "$EXISTING" | jq 'length')" -gt 0 ]; then
          echo "ERROR: Route53 TXT record for $DNS_RECORD already exists!"
          echo "This means a DKIM key was previously generated but is now missing."
          echo "Either restore the key or use a different selector."
          exit 1
        fi
        ''}

        # Generate the key into temporary files. The key only moves to KEY_PATH
        # once everything (including publishing DNS) has succeeded, because the
        # existence of KEY_PATH is what marks this service as done. A failed
        # run is therefore retried in full on the next start, instead of
        # leaving rspamd signing with a key whose DNS record was never created.
        TMP_KEY="$KEY_PATH.new"
        TMP_PUB="$PUB_PATH.new"
        rm -f "$TMP_KEY" "$TMP_PUB"

        echo "Generating ${toString cfg.keyBits}-bit DKIM key for $DOMAIN with selector $SELECTOR..."
        mkdir -p "$(dirname "$KEY_PATH")"
        rspamadm dkim_keygen -b ${toString cfg.keyBits} -s "$SELECTOR" -d "$DOMAIN" \
          -k "$TMP_KEY" > "$TMP_PUB"

        # Fix permissions for rspamd container (UID 3000)
        chown 3000:3000 "$TMP_KEY" "$TMP_PUB"
        chmod 600 "$TMP_KEY"
        chmod 644 "$TMP_PUB"

        ${lib.optionalString cfg.route53.enable ''
        # Build the change batch (splits the record into <=255-byte strings)
        CHANGE_BATCH=$(dkim-route53-change-batch "$TMP_PUB" "$DNS_RECORD")

        echo "Creating Route53 TXT record for $DNS_RECORD..."
        aws route53 change-resource-record-sets \
          --hosted-zone-id "${cfg.route53.zoneId}" \
          --change-batch "$CHANGE_BATCH"

        echo "Route53 TXT record created successfully"
        ''}

        # Commit: public record first, private key last
        mv -f "$TMP_PUB" "$PUB_PATH"
        mv -f "$TMP_KEY" "$KEY_PATH"

        echo "DKIM key generated successfully"
      '';
    };
  };
}
