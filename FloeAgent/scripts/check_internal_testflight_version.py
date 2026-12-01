#!/usr/bin/env python3
"""Confirm version and build availability using read-only App Store Connect calls."""
import os
import re
import subprocess
import sys
import urllib.parse

from prepare_testflight import rows


def endpoint(path, filters):
    return path + '?' + urllib.parse.urlencode(filters)


def check_version(tag, build):
    if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', tag) or not re.fullmatch(r'[1-9][0-9]*', build):
        raise ValueError('Supply a semantic release tag and positive integer build number')
    version = tag[1:]
    os.environ['ASC_TOKEN'] = subprocess.check_output(
        [sys.executable, 'scripts/generate_asc_jwt.py'], text=True).strip()
    apps = rows(endpoint('/v1/apps', {'filter[bundleId]': 'org.floeagent.ios'}))
    if len(apps) != 1:
        raise ValueError('Expected exactly one Floe Agent app')
    app_id = apps[0]['id']
    builds = rows(endpoint('/v1/builds', {
        'filter[app]': app_id, 'fields[builds]': 'version', 'limit': '200',
    }))
    used = (row['attributes']['version'] for row in builds)
    newest = max((int(number) for number in used if number.isascii() and number.isdecimal()), default=0)
    if int(build) <= newest:
        raise ValueError(f'Build must be greater than latest existing integer build {newest}')
    versions = rows(endpoint('/v1/preReleaseVersions', {
        'filter[app]': app_id, 'filter[platform]': 'IOS', 'filter[version]': version,
    }))
    if versions:
        raise ValueError(f'Version {version} already exists in App Store Connect')
    print(f'App Store Connect confirms {version} ({build}) is available. Latest existing build: {newest}.')


if __name__ == '__main__':
    try:
        check_version(os.environ['RELEASE_TAG'], os.environ['APP_BUILD'])
    except (ValueError, RuntimeError) as error:
        sys.exit(str(error))
