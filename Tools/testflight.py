#!/usr/bin/env python3
"""Prepares signing for TestFlight, and reports on uploaded builds.

Why this exists: Apple's cloud signing breaks when the developer's name has a letter such as "ö". The
certificate stores it as one character, the signature asks for two, and App Store Connect answers
"Invalid Signature" (https://developer.apple.com/forums/thread/843700). codesign with a certificate of
our own can name the team instead.

The certificate's private key is derived from the App Store Connect key, so it need not be stored
anywhere: the same certificate is found again on every run instead of a new one being made. Whoever has
the App Store Connect key could make such a certificate anyway.

The log is public: never print names, addresses or keys.

  testflight.py prepare <folder>   key.pem, cert.pem, app.mobileprovision, app.entitlements
  testflight.py invite             after an upload: waits for the build, lets the account holder test it
  testflight.py tester             lets one more person test: see .github/workflows/tester.yml
"""
import base64, hashlib, hmac, json, os, pathlib, secrets, subprocess, sys, time
import urllib.error, urllib.parse, urllib.request
from datetime import datetime, timedelta, timezone

API = 'https://api.appstoreconnect.apple.com'
env = os.environ


def fail(text):
    sys.exit(f'::error::{text}')


def openssl(*args, data=None):
    result = subprocess.run(['openssl', *args], input=data, capture_output=True)
    if result.returncode:
        fail(f'openssl {args[0]} failed: {result.stderr.decode(errors="replace")[:300]}')
    return result.stdout


# --- App Store Connect ---

def p8():
    """The key as a proper file, however it was pasted."""
    body = ''.join(env['KEY'].replace('-----BEGIN PRIVATE KEY-----', '').replace('-----END PRIVATE KEY-----', '').split())
    return body, '-----BEGIN PRIVATE KEY-----\n' + '\n'.join(body[i:i + 64] for i in range(0, len(body), 64)) + '\n-----END PRIVATE KEY-----\n'


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b'=').decode()


def raw_signature(der):
    """r and s as 32 bytes each, from openssl's form."""
    assert der[0] == 0x30
    at, parts = 2, []
    for _ in range(2):
        length = der[at + 1]
        parts.append(int.from_bytes(der[at + 2:at + 2 + length], 'big').to_bytes(32, 'big'))
        at += 2 + length
    return b''.join(parts)


def token():
    now = int(time.time())
    text = b64(json.dumps({'alg': 'ES256', 'kid': env['KEY_ID'].strip(), 'typ': 'JWT'}).encode()) + '.' + b64(json.dumps(
        {'iss': env['ISSUER_ID'].strip(), 'iat': now - 30, 'exp': now + 900, 'aud': 'appstoreconnect-v1'}).encode())
    read, write = os.pipe()
    os.write(write, p8()[1].encode())
    os.close(write)
    result = subprocess.run(['openssl', 'dgst', '-sha256', '-sign', f'/dev/fd/{read}'], input=text.encode(), capture_output=True, pass_fds=[read])
    os.close(read)
    if result.returncode:
        fail('The App Store Connect key could not be read. Paste the whole .p8 file into ASC_KEY_P8.')
    return text + '.' + b64(raw_signature(result.stdout))


def call(method, path, body=None, allow=()):
    request = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body else None, headers={
        'Authorization': 'Bearer ' + token(), 'Content-Type': 'application/json'})
    for attempt in range(4):
        try:
            with urllib.request.urlopen(request, timeout=60) as reply:
                data = reply.read()
                return json.loads(data) if data else {}
        except urllib.error.HTTPError as error:
            if error.code in allow:
                return None
            if method == 'GET' and error.code >= 500 and attempt < 3:
                time.sleep(5)
                continue
            try:
                reasons = [f"{e.get('code')}: {e.get('title')}" for e in json.load(error)['errors']]
            except Exception:
                reasons = []
            fail(f'App Store Connect refused {method} {path.split("?")[0]}: {error.code} {"; ".join(reasons)}')
        except urllib.error.URLError:
            if method != 'GET' or attempt == 3:
                raise
            time.sleep(5)


def find(kind, **filters):
    query = {'limit': '200'}
    query.update({k if k in ('sort', 'include') or k.startswith('fields') else f'filter[{k}]': v for k, v in filters.items()})
    return call('GET', f'/v1/{kind}?' + urllib.parse.urlencode(query))['data']


# --- The signing key ---

def is_prime(n):
    if any(n % p == 0 for p in SMALL):
        return False
    d, s = n - 1, 0
    while d % 2 == 0:
        d, s = d // 2, s + 1
    for _ in range(40):
        x = pow(secrets.randbelow(n - 3) + 2, d, n)
        if x in (1, n - 1):
            continue
        for _ in range(s - 1):
            x = x * x % n
            if x == n - 1:
                break
        else:
            return False
    return True


SMALL = [p for p in range(3, 2000, 2) if all(p % q for q in range(3, int(p ** .5) + 1, 2))]


def signing_key(secret):
    """A 2048-bit RSA key that is always the same for the same secret."""
    seed = hmac.new(secret.encode(), b'photo backup signing key 1', hashlib.sha256).digest()
    counter = 0

    def prime():
        nonlocal counter
        while True:
            block = b''
            for _ in range(4):
                block += hmac.new(seed, counter.to_bytes(8, 'big'), hashlib.sha256).digest()
                counter += 1
            n = int.from_bytes(block, 'big') | 3 << 1022 | 1
            if n % 65537 != 1 and is_prime(n):
                return n

    p, q, e = prime(), prime(), 65537
    d = pow(e, -1, (p - 1) * (q - 1))

    def number(n):
        data = n.to_bytes(n.bit_length() // 8 + 1, 'big')
        return b'\x02' + size(len(data)) + data

    def size(n):
        if n < 128:
            return bytes([n])
        data = n.to_bytes((n.bit_length() + 7) // 8, 'big')
        return bytes([0x80 | len(data)]) + data

    body = b''.join(map(number, (0, p * q, e, d, p, q, d % (p - 1), d % (q - 1), pow(q, -1, p))))
    text = base64.encodebytes(b'\x30' + size(len(body)) + body).decode()
    return f'-----BEGIN RSA PRIVATE KEY-----\n{text}-----END RSA PRIVATE KEY-----\n'


def prepare(folder):
    os.umask(0o077)
    folder = pathlib.Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    key = folder / 'key.pem'
    key.write_text(signing_key(p8()[0]))
    openssl('rsa', '-in', str(key), '-check', '-noout')
    ours = openssl('rsa', '-in', str(key), '-pubout')
    pem = folder / 'cert.pem'

    def use(certificate):
        pem.write_bytes(openssl('x509', '-inform', 'der', data=base64.b64decode(certificate['attributes']['certificateContent'])))
        return openssl('x509', '-in', str(pem), '-noout', '-pubkey') == ours

    soon = (datetime.now(timezone.utc) + timedelta(days=14)).isoformat()
    certificate = next((c for c in find('certificates', certificateType='DISTRIBUTION')
                        if c['attributes']['expirationDate'] > soon and use(c)), None)
    if certificate:
        print('Using the existing certificate')
    else:
        request = openssl('req', '-new', '-key', str(key), '-subj', '/CN=App build', '-sha256').decode()
        certificate = call('POST', '/v1/certificates', {'data': {'type': 'certificates', 'attributes': {
            'certificateType': 'DISTRIBUTION', 'csrContent': request}}})['data']
        print('Made a new distribution certificate')
        if not use(certificate):
            fail('The new certificate does not belong to this key')

    bundle = next((b for b in find('bundleIds', identifier=env['BUNDLE_ID']) if b['attributes']['identifier'] == env['BUNDLE_ID']), None)
    if not bundle:
        fail('This bundle ID is not registered with Apple')
    # Tied to this one certificate, so a renewed certificate gets a new profile.
    name = 'App build ' + certificate['id']
    profile = next((p for p in find('profiles', name=name) if p['attributes']['name'] == name), None)
    if profile and (profile['attributes']['profileState'] != 'ACTIVE' or profile['attributes']['expirationDate'] < soon):
        call('DELETE', f"/v1/profiles/{profile['id']}")
        profile = None
    if not profile:
        profile = call('POST', '/v1/profiles', {'data': {
            'type': 'profiles', 'attributes': {'name': name, 'profileType': 'IOS_APP_STORE'},
            'relationships': {
                'bundleId': {'data': {'type': 'bundleIds', 'id': bundle['id']}},
                'certificates': {'data': [{'type': 'certificates', 'id': certificate['id']}]}}}})['data']
        print('Made a new profile')
    (folder / 'app.mobileprovision').write_bytes(base64.b64decode(profile['attributes']['profileContent']))
    team, bundle_id = env['TEAM_ID'].strip(), env['BUNDLE_ID'].strip()
    (folder / 'app.entitlements').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>{team}.{bundle_id}</string>
  <key>com.apple.developer.team-identifier</key><string>{team}</string>
  <key>beta-reports-active</key><true/>
  <key>get-task-allow</key><false/>
</dict></plist>
''')


def invite():
    app = next((a for a in find('apps', bundleId=env['BUNDLE_ID']) if a['attributes']['bundleId'] == env['BUNDLE_ID']), None)
    if not app:
        fail('There is no app with this bundle ID in App Store Connect')
    version, build = env['GITHUB_RUN_NUMBER'], None
    for _ in range(60):
        build = next(iter(find('builds', app=app['id'], version=version)), None)
        state = build['attributes']['processingState'] if build else 'not listed yet'
        print(datetime.now().strftime('%H:%M:%S'), 'build', version, state, flush=True)
        if state == 'VALID':
            break
        if state in ('FAILED', 'INVALID'):
            fail(f'Apple rejected the build: {state}')
        time.sleep(20)
    else:
        print('::warning::Apple is still processing the build. It will appear in TestFlight by itself.')

    # Only people who already have access to the account can be internal testers.
    groups = [g for g in find('betaGroups', app=app['id']) if g['attributes']['isInternalGroup']]
    if groups:
        group = groups[0]
        print('Using the existing internal group')
    else:
        group = call('POST', '/v1/betaGroups', {'data': {
            'type': 'betaGroups', 'attributes': {'name': 'Me', 'isInternalGroup': True, 'hasAccessToAllBuilds': True},
            'relationships': {'app': {'data': {'type': 'apps', 'id': app['id']}}}}})['data']
        print('Made an internal testing group')
    if call('GET', f"/v1/betaGroups/{group['id']}/betaTesters?limit=1")['data']:
        print('The group already has a tester')
        return
    owners = [u['attributes'] for u in find('users', roles='ACCOUNT_HOLDER')]
    if len(owners) != 1:
        print('::warning::Add yourself as an internal tester in App Store Connect')
        return
    call('POST', '/v1/betaTesters', {'data': {
        'type': 'betaTesters', 'attributes': {'email': owners[0]['username'], 'firstName': owners[0]['firstName'], 'lastName': owners[0]['lastName']},
        'relationships': {'betaGroups': {'data': [{'type': 'betaGroups', 'id': group['id']}]}}}})
    print('Invited the account holder')


def tester():
    """Adds the person whose encrypted address is in ADDRESS. Without one, prints the key to encrypt it with.

    An internal tester must first be a user in App Store Connect, so the first run invites them as one and
    a second run, after they accept, adds them to the testing group.
    """
    key = signing_key('tester address ' + p8()[0])
    path = pathlib.Path(env['RUNNER_TEMP']) / 'address.pem'
    path.touch(0o600)
    path.write_text(key)
    if not env.get('ADDRESS'):
        print(openssl('rsa', '-in', str(path), '-pubout').decode())
        return
    email = openssl('pkeyutl', '-decrypt', '-inkey', str(path), '-pkeyopt', 'rsa_padding_mode:oaep', '-pkeyopt', 'rsa_oaep_md:sha256',
                    data=base64.b64decode(env['ADDRESS'])).decode().strip()
    print('::add-mask::' + email)
    app = next((a for a in find('apps', bundleId=env['BUNDLE_ID']) if a['attributes']['bundleId'] == env['BUNDLE_ID']), None)
    group = next((g for g in find('betaGroups', app=app['id']) if g['attributes']['isInternalGroup']), None) if app else None
    if not group:
        fail('Run the TestFlight workflow first')
    users = [u['attributes'] for u in find('users')]
    user = next((u for u in users if u['username'].lower() == email.lower()), None)
    if user:
        print('This person is a user in App Store Connect, account holder:', 'ACCOUNT_HOLDER' in user['roles'])
        members = call('GET', f"/v1/betaGroups/{group['id']}/betaTesters?limit=200")['data']
        member = next((m['attributes'] for m in members if (m['attributes'].get('email') or '').lower() == email.lower()), None)
        if member:
            print('Already in the testing group, state:', member.get('state'))
            return
        call('POST', '/v1/betaTesters', {'data': {
            'type': 'betaTesters', 'attributes': {'email': user['username'], 'firstName': user['firstName'], 'lastName': user['lastName']},
            'relationships': {'betaGroups': {'data': [{'type': 'betaGroups', 'id': group['id']}]}}}})
        print('Added to the testing group. Apple sends the TestFlight invitation by email.')
        return
    pending = next((i['attributes'] for i in find('userInvitations') if i['attributes']['email'].lower() == email.lower()), None)
    if pending:
        print('Already invited to App Store Connect, not accepted yet. Expires', pending['expirationDate'])
        return
    # Marketing is the narrowest role that Apple lists for internal testers, and it sees this app only.
    owner = next(u for u in users if 'ACCOUNT_HOLDER' in u['roles'])
    call('POST', '/v1/userInvitations', {'data': {
        'type': 'userInvitations', 'attributes': {'email': email, 'firstName': owner['firstName'], 'lastName': owner['lastName'],
                                                  'roles': ['MARKETING'], 'allAppsVisible': False, 'provisioningAllowed': False},
        'relationships': {'visibleApps': {'data': [{'type': 'apps', 'id': app['id']}]}}}})
    print('Invited to App Store Connect. Once they accept, run this again.')


if __name__ == '__main__':
    if sys.argv[1:2] == ['prepare']:
        prepare(sys.argv[2])
    elif sys.argv[1:] == ['invite']:
        invite()
    elif sys.argv[1:] == ['tester']:
        tester()
    else:
        sys.exit(__doc__)
