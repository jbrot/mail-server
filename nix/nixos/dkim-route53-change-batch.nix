# Builds a Route53 change batch (JSON) that CREATEs a DKIM TXT record from
# rspamadm dkim_keygen output.
# nix/nixos/dkim-route53-change-batch.nix
#
# Usage: dkim-route53-change-batch <rspamadm-output.txt> <record-name>
#
# DNS TXT records are made of character-strings of at most 255 bytes each, and
# Route53 rejects longer strings. Keys of 2048 bits and up don't fit in one
# string, so the record content is re-split into <=255-byte quoted strings.
# DKIM verifiers concatenate them without separators (RFC 6376 3.6.2.2).

{ writeScriptBin, python3 }:

writeScriptBin "dkim-route53-change-batch" ''
  #!${python3}/bin/python3 -I
  import json
  import re
  import sys

  MAX_STRING = 255

  if len(sys.argv) != 3:
      sys.exit("usage: dkim-route53-change-batch <rspamadm-output.txt> <record-name>")

  pub_path, record_name = sys.argv[1], sys.argv[2]
  with open(pub_path) as f:
      strings = re.findall(r'"([^"]*)"', f.read())

  content = "".join(strings)
  if not content.startswith("v=DKIM1") or "p=" not in content:
      sys.exit(f"{pub_path}: no DKIM record found in rspamadm output")
  if "\\" in content:
      sys.exit(f"{pub_path}: unexpected backslash in DKIM record")

  chunks = [content[i:i + MAX_STRING] for i in range(0, len(content), MAX_STRING)]

  json.dump({
      "Changes": [{
          "Action": "CREATE",
          "ResourceRecordSet": {
              "Name": record_name,
              "Type": "TXT",
              "TTL": 3600,
              "ResourceRecords": [
                  {"Value": " ".join(f'"{c}"' for c in chunks)},
              ],
          },
      }],
  }, sys.stdout, indent=2)
  print()
''
