#!/usr/bin/env python3
"""Exercise the exact iOS release profile preflight without signing secrets."""
import copy
import datetime
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
PREFLIGHT = (ROOT / 'scripts/ios-release.sh').read_text().split("<<'PYPROFILES'\n", 1)[1].split('\nPYPROFILES', 1)[0]
TEAM = 'RIVERTEAM1'


def profile(bundle):
    return {
        'TeamIdentifier': [TEAM],
        'Platform': ['iOS'],
        'ExpirationDate': datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) + datetime.timedelta(days=30),
        'DeveloperCertificates': [b'original-distribution-certificate'],
        'Entitlements': {
            'application-identifier': TEAM + '.' + bundle,
            'com.apple.security.application-groups': ['group.cool.gravitas.river'],
            'keychain-access-groups': [TEAM + '.*'],
        },
    }


class SigningProfiles(unittest.TestCase):
    def setUp(self):
        self.app = profile('cool.gravitas.river')
        self.extension = profile('cool.gravitas.river.NotificationService')

    def validate(self, expected=True):
        with tempfile.TemporaryDirectory() as directory:
            paths = [Path(directory) / name for name in ['app.plist', 'extension.plist']]
            for path, value in zip(paths, [self.app, self.extension]):
                path.write_bytes(plistlib.dumps(value))
            result = subprocess.run([sys.executable, '-c', PREFLIGHT, TEAM, *map(str, paths)], capture_output=True, text=True)
            self.assertEqual(result.returncode == 0, expected, result.stderr)

    def test_matching_store_profiles_allow_the_shared_group_and_keychain(self):
        self.validate()

    def test_both_profiles_must_include_the_app_group(self):
        for name in ['app', 'extension']:
            with self.subTest(name=name):
                original = copy.deepcopy(getattr(self, name))
                getattr(self, name)['Entitlements']['com.apple.security.application-groups'] = []
                self.validate(False)
                setattr(self, name, original)

    def test_extension_cannot_belong_to_another_account_or_app(self):
        self.extension['TeamIdentifier'] = ['OTHERTEAM1']
        self.validate(False)
        self.extension = profile('another.app')
        self.validate(False)

    def test_extension_must_allow_the_existing_app_keychain(self):
        self.extension['Entitlements']['keychain-access-groups'] = [TEAM + '.another.app']
        self.validate(False)

    def test_expired_or_device_specific_profiles_are_rejected(self):
        self.extension['ExpirationDate'] = datetime.datetime(2020, 1, 1)
        self.validate(False)
        self.extension = profile('cool.gravitas.river.NotificationService')
        self.extension['ProvisionedDevices'] = ['test-device']
        self.validate(False)

    def test_both_profiles_use_the_original_distribution_certificate(self):
        self.extension['DeveloperCertificates'] = [b'different-distribution-certificate']
        self.validate(False)


if __name__ == '__main__':
    unittest.main()
