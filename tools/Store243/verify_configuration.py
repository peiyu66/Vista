"""Fail if the shipping Vista app configurations differ in functional build flags."""
import json, shlex, subprocess

def settings(configuration):
    rows = json.loads(subprocess.check_output([
        'xcodebuild', '-project', 'VistaBrowser.xcodeproj', '-scheme', 'VistaBrowser',
        '-configuration', configuration, '-destination', 'generic/platform=visionOS',
        '-showBuildSettings', '-json',
    ]))
    return next(row['buildSettings'] for row in rows if row.get('target') == 'Vista')

release = settings('Release')
diagnostic = settings('Diagnostic')
for field, flag in (
    ('SWIFT_ACTIVE_COMPILATION_CONDITIONS', 'VISTA_DIAGNOSTICS'),
    ('GCC_PREPROCESSOR_DEFINITIONS', 'VISTA_DIAGNOSTICS=1'),
):
    ordinary = set(shlex.split(release[field]))
    logging = set(shlex.split(diagnostic[field]))
    assert flag not in ordinary and logging == ordinary | {flag}, (field, ordinary, logging)
for field in ('PRODUCT_BUNDLE_IDENTIFIER', 'MARKETING_VERSION', 'CURRENT_PROJECT_VERSION',
              'TARGETED_DEVICE_FAMILY', 'XROS_DEPLOYMENT_TARGET', 'SWIFT_OBJC_BRIDGING_HEADER',
              'HEADER_SEARCH_PATHS', 'OTHER_LDFLAGS'):
    a = release[field].replace("/Release-xros", "/CONFIG-xros")
    b = diagnostic[field].replace("/Diagnostic-xros", "/CONFIG-xros")
    assert a == b, (field, a, b)
assert release['CURRENT_PROJECT_VERSION'] == '244'
print('Release / Diagnostic Vista product flags and build metadata match; only logging flags differ.')
