#!/bin/bash
# Checks that an exported app is signed the way App Store Connect demands. The log is public and the
# certificate's name holds the developer's own name, so names are described but never shown.
app="$1"; work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
info=$(codesign -dvvv "$app" 2>&1)
sed -E 's/^(Authority=[^:]*):.*/\1/' <<< "$info" | grep -E '^(Authority|Signature|CodeDirectory|TeamIdentifier)'
codesign -d -r- "$app" 2>/dev/null > "$work/requirement"
(cd "$work" && codesign -d --extract-certificates "$app" 2>/dev/null)
openssl x509 -inform der -in "$work/codesign0" -out "$work/leaf.pem"
openssl x509 -in "$work/leaf.pem" -noout -subject -nameopt utf8,sep_multiline,sname > "$work/subject"
openssl asn1parse -in "$work/leaf.pem" | grep -A1 commonName | grep -oE '(UTF8|PRINTABLE|T61|BMP|IA5)STRING' | tail -1
python3 - "$work" <<'P'
import re, sys, unicodedata
w = sys.argv[1]
need = open(w + '/requirement', 'rb').read().decode('utf8', 'replace')
names = re.findall(r'subject\.CN\] = ("[^"]*"|0x[0-9a-fA-F]+|\S+)', need)
print('requirement:', re.sub(r'(subject\.CN\] = )("[^"]*"|0x[0-9a-fA-F]+|\S+)', r'\1<name>', need).strip())
subject = open(w + '/subject', 'rb').read().decode('utf8', 'replace')
real = re.search(r'CN\s*=\s*(.*)', subject)[1].strip()
for name in names:
    name = bytes.fromhex(name[2:]).decode('utf8', 'replace') if name.startswith('0x') else name.strip('"')
    n = unicodedata.normalize
    print('name: same', name == real, '| same when normalised', n('NFC', name) == n('NFC', real),
          '| certificate ascii', real.isascii(), 'composed', n('NFC', real) == real,
          '| requirement ascii', name.isascii(), 'composed', n('NFC', name) == name, '| lengths', len(real), len(name))
P
# Only this level of detail also tests the requirement, as Apple does.
verdict=$(codesign --verify --deep --strict --verbose=2 "$app" 2>&1); code=$?
sed 's/.*\.app: /verify: /' <<< "$verdict"
[ "$code" = 0 ] && grep -qE '^Authority=(Apple|iPhone) Distribution' <<< "$info"
