# Container smoke tests - fast config validation without needing container runtime
# nix/tests/container-smoke-tests.nix

{ pkgs, ... }:

let
  # Test configs that match container expectations
  testSmtpdConf = pkgs.writeText "smtpd.conf" ''
    listen on localhost
    action "local" mbox
    match from any for local action "local"
  '';

in {
  # Verify rspamd config is parseable
  rspamd-config-check = pkgs.runCommand "rspamd-config-check" {
    nativeBuildInputs = [ pkgs.rspamd ];
  } ''
    # Use default rspamd config
    rspamadm configtest -c ${pkgs.rspamd}/etc/rspamd/rspamd.conf
    touch $out
  '';

  # Verify opensmtpd can parse a minimal config
  opensmtpd-config-check = pkgs.runCommand "opensmtpd-config-check" {
    nativeBuildInputs = [ pkgs.opensmtpd ];
  } ''
    smtpd -n -f ${testSmtpdConf}
    touch $out
  '';

  # Verify dovecot package is functional (config validation requires system users)
  dovecot-config-check = pkgs.runCommand "dovecot-config-check" {
    nativeBuildInputs = [ pkgs.dovecot ];
  } ''
    # Verify dovecot binaries are functional
    dovecot --version > /dev/null
    # doveadm without args prints usage and exits 0
    doveadm > /dev/null 2>&1 || true
    touch $out
  '';

  # Verify the Route53 DKIM change batch built from real rspamadm output:
  # every TXT string fits DNS's 255-byte limit, and the reassembled record
  # carries exactly the public key of the generated 4096-bit private key.
  dkim-route53-change-batch-check = pkgs.runCommand "dkim-route53-change-batch-check" {
    nativeBuildInputs = [
      pkgs.rspamd
      pkgs.openssl
      pkgs.python3
      (pkgs.callPackage ../nixos/dkim-route53-change-batch.nix { })
    ];
  } ''
    rspamadm dkim_keygen -b 4096 -s sel -d example.com -k key.pem > pub.txt
    dkim-route53-change-batch pub.txt sel._domainkey.example.com > batch.json

    # Expected public key, straight from the private key
    openssl pkey -in key.pem -pubout -outform DER > expected.der

    python3 -I - <<'EOF'
    import base64, json, re, subprocess

    batch = json.load(open("batch.json"))
    assert len(batch["Changes"]) == 1, batch
    change = batch["Changes"][0]
    assert change["Action"] == "CREATE", change
    rrset = change["ResourceRecordSet"]
    assert rrset["Name"] == "sel._domainkey.example.com", rrset
    assert rrset["Type"] == "TXT", rrset
    assert len(rrset["ResourceRecords"]) == 1, rrset

    value = rrset["ResourceRecords"][0]["Value"]
    # Value must be only quoted strings separated by single spaces
    assert re.fullmatch(r'"[^"]*"( "[^"]*")*', value), value
    strings = re.findall(r'"([^"]*)"', value)
    assert len(strings) > 1, "4096-bit key should need several strings"
    for s in strings:
        assert 0 < len(s) <= 255, f"string of {len(s)} bytes: {s!r}"

    record = "".join(strings)
    tags = dict(t.strip().split("=", 1) for t in record.split(";") if t.strip())
    assert tags["v"] == "DKIM1", tags
    assert tags["k"] == "rsa", tags
    der = base64.b64decode(tags["p"], validate=True)
    assert der == open("expected.der", "rb").read(), "public key mismatch"

    info = subprocess.run(
        ["openssl", "pkey", "-pubin", "-inform", "DER", "-noout", "-text"],
        input=der, capture_output=True, check=True).stdout.decode()
    assert "4096 bit" in info, info
    print(f"OK: {len(strings)} strings, max {max(map(len, strings))} bytes, 4096-bit key")
    EOF

    # Malformed input must be rejected
    echo 'not a dkim record' > bad.txt
    if dkim-route53-change-batch bad.txt x > /dev/null 2>&1; then
      echo "expected failure on malformed input" >&2
      exit 1
    fi

    touch $out
  '';
}
