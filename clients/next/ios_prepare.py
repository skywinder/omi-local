"""Configure a materialized upstream iOS Runner for the Omi Local Next client."""
import argparse
import json
import plistlib
import shutil
import subprocess
from pathlib import Path
from xml.etree import ElementTree as ET

from cv1_protocol import cv1_feature_masks, cv1_uuids


HERE = Path(__file__).resolve().parent
BUNDLE = 'org.omilocal.next'
NAME = 'Omi Next'
WATCH_TARGET = 'OmiWatch'
WATCH_BUNDLE = BUNDLE + '.watchkitapp'
PHONE_SOURCES = ('NextCV1.swift', 'WatchMemo.swift', 'WatchInbox.swift', 'NextWatch.swift')
ICON = 'NextAppIcon'
CONFIGS = {'Debug-dev', 'Profile-dev', 'Release-dev'}


def prepare_project(project_file):
    project = json.loads(subprocess.check_output(['/usr/bin/plutil', '-convert', 'json', '-o', '-', project_file]))
    objects = project['objects']
    root = objects[project['rootObject']]
    runner_id, = [ref for ref in root['targets'] if objects[ref].get('name') == 'Runner']
    runner = objects[runner_id]
    watch_id, = [ref for ref in root['targets'] if objects[ref].get('name') == 'omiWatchApp']
    watch = objects[watch_id]
    root['targets'] = [runner_id, watch_id]
    root['packageReferences'] = []
    root['attributes'].pop('TargetAttributes', None)
    dependency, = [ref for ref in runner['dependencies'] if objects[ref].get('target') == watch_id]
    objects[dependency].pop('platformFilter', None)
    runner['dependencies'] = [dependency]
    configure_watch(objects, watch)
    runner['packageProductDependencies'] = []

    # Keep the donor Flutter build, resources and pod integration. Only selected
    # native sources enter this binary. The archived upstream sources stay on disk.
    files = {
        'PBXSourcesBuildPhase': {'AppDelegate.swift'},
        'PBXResourcesBuildPhase': {'Assets.xcassets', 'Main.storyboard', 'LaunchScreen.storyboard'},
        'PBXFrameworksBuildPhase': {'Pods_Runner.framework'},
    }
    scripts = {'Run Script', 'Thin Binary'}
    kept = []
    for ref in runner['buildPhases']:
        phase = objects[ref]
        kind = phase['isa']
        if kind in files:
            allowed = files[kind]
            selected = []
            names = set()
            for build_file in phase['files']:
                file = objects.get(objects[build_file].get('fileRef'), {})
                name = file.get('name') or file.get('path')
                if name in allowed:
                    selected.append(build_file)
                    names.add(name)
            if names != allowed:
                raise ValueError(f'Upstream Runner membership changed in {kind}: {names}')
            phase['files'] = selected
        elif kind == 'PBXCopyFilesBuildPhase' and phase.get('name') == 'Embed Watch Content':
            embedded, = phase['files']
            if objects[embedded]['fileRef'] != watch['productReference']:
                raise ValueError('Unexpected watch companion in Runner')
            objects[embedded].pop('platformFilter', None)
            objects[embedded]['settings'] = {'ATTRIBUTES': ['RemoveHeadersOnCopy']}
            phase.pop('platformFilter', None)
        elif kind != 'PBXShellScriptBuildPhase' or phase.get('name') not in scripts:
            # pod install generates its own phases for the selected plugins.
            continue
        kept.append(ref)
    if sum(objects[ref].get('name') == 'Embed Watch Content' for ref in kept) != 1:
        raise ValueError('Missing watch embedding phase')
    runner['buildPhases'] = kept
    # Add the isolated bridge next to the Runner's AppDelegate in the Xcode project.
    sources, = [objects[ref] for ref in kept if objects[ref]['isa'] == 'PBXSourcesBuildPhase']
    delegate = objects[sources['files'][0]]['fileRef']
    group, = [item for item in objects.values() if delegate in item.get('children', [])]
    for index, filename in enumerate(PHONE_SOURCES):
        bridge_file, bridge_build = [f'A7B3C1{n:018X}' for n in (2 * index + 1, 2 * index + 2)]
        if bridge_file in objects or bridge_build in objects:
            raise ValueError('Review new upstream Xcode object identifiers')
        objects[bridge_file] = {'isa': 'PBXFileReference', 'lastKnownFileType': 'sourcecode.swift',
                                'path': filename, 'sourceTree': '<group>'}
        objects[bridge_build] = {'isa': 'PBXBuildFile', 'fileRef': bridge_file}
        group['children'].append(bridge_file)
        sources['files'].append(bridge_build)
    for owner in (root, runner):
        config_list = objects[owner['buildConfigurationList']]
        kept_configs = [ref for ref in config_list['buildConfigurations'] if objects[ref]['name'] in CONFIGS]
        if {objects[ref]['name'] for ref in kept_configs} != CONFIGS:
            raise ValueError('Expected three dev build configurations')
        config_list['buildConfigurations'] = kept_configs
        config_list['defaultConfigurationName'] = 'Release-dev'
        for ref in kept_configs:
            settings = objects[ref]['buildSettings']
            # Flutter needs a concrete iPhone destination when embedding a watch.
            # Let Xcode select its slice. An ARCHS override using NATIVE_ARCH_ACTUAL
            # makes every concrete iPhone ineligible during destination discovery.
            settings['ONLY_ACTIVE_ARCH[sdk=iphonesimulator*]'] = 'YES'
            for key in list(settings):
                if key.startswith(('DEVELOPMENT_TEAM', 'CODE_SIGN_ENTITLEMENTS', 'PROVISIONING_PROFILE',
                                   'SWIFT_OBJC_BRIDGING_HEADER')):
                    del settings[key]
            if owner is runner:
                settings.pop('ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES', None)
                # Silero obtains this C symbol through DynamicLibrary.process().
                flags = settings.get('OTHER_LDFLAGS', ['$(inherited)'])
                if isinstance(flags, str):
                    flags = [flags]
                settings['OTHER_LDFLAGS'] = [*flags, '-Wl,-u,_OrtGetApiBase']
                settings.update({
                    'PRODUCT_BUNDLE_IDENTIFIER': BUNDLE, 'APP_BUNDLE_IDENTIFIER': BUNDLE,
                    'BUNDLE_DISPLAY_NAME': NAME, 'BUNDLE_NAME': NAME, 'INFOPLIST_KEY_CFBundleDisplayName': NAME,
                    'INFOPLIST_FILE': 'Runner/Info.plist', 'CODE_SIGN_STYLE': 'Automatic',
                    'ASSETCATALOG_COMPILER_APPICON_NAME': ICON,
                    'DEVELOPMENT_TEAM': '$(OMI_APPLE_TEAM_ID)',
                    'SWIFT_OBJC_BRIDGING_HEADER': '', 'CODE_SIGN_ENTITLEMENTS': '',
                    'FLUTTER_TARGET': 'lib/main_local_next.dart',
                })
    project_file.write_bytes(plistlib.dumps(project, sort_keys=False))


def configure_watch(objects, watch):
    """Reuse the pinned single-target watch container, with only Next sources."""
    watch.update(name=WATCH_TARGET, productName=WATCH_TARGET, dependencies=[], packageProductDependencies=[])
    objects[watch['productReference']]['path'] = WATCH_TARGET + '.app'
    group, = watch['fileSystemSynchronizedGroups']
    if objects[group]['isa'] != 'PBXFileSystemSynchronizedRootGroup':
        raise ValueError('Review watch source membership')
    objects[group].update(path=WATCH_TARGET + '/Sources', exceptions=[])
    for ref in watch['buildPhases']:
        phase = objects[ref]
        if phase['isa'] not in {'PBXSourcesBuildPhase', 'PBXFrameworksBuildPhase', 'PBXResourcesBuildPhase'}:
            raise ValueError('Review new upstream watch phases')
        phase['files'] = []
    configs = objects[watch['buildConfigurationList']]
    refs = [ref for ref in configs['buildConfigurations'] if objects[ref]['name'] in CONFIGS]
    if {objects[ref]['name'] for ref in refs} != CONFIGS:
        raise ValueError('Expected three watch dev configurations')
    configs.update(buildConfigurations=refs, defaultConfigurationName='Release-dev')
    generated, = [ref for ref, obj in objects.items() if obj.get('path') == 'Flutter/Generated.xcconfig']
    for ref in refs:
        objects[ref]['baseConfigurationReference'] = generated
        objects[ref]['buildSettings'] = {
            'PRODUCT_NAME': WATCH_TARGET, 'PRODUCT_BUNDLE_IDENTIFIER': WATCH_BUNDLE,
            'SKIP_INSTALL': 'YES', 'SDKROOT': 'watchos', 'SUPPORTED_PLATFORMS': 'watchos watchsimulator',
            # The donor project uses the iOS-only ARCHS_STANDARD_64_BIT.
            # On device the watch SDK needs its own set, including arm64_32.
            'ARCHS': '$(ARCHS_STANDARD)',
            'TARGETED_DEVICE_FAMILY': '4', 'WATCHOS_DEPLOYMENT_TARGET': '10.0',
            'CURRENT_PROJECT_VERSION': '$(FLUTTER_BUILD_NUMBER)', 'MARKETING_VERSION': '$(FLUTTER_BUILD_NAME)',
            'GENERATE_INFOPLIST_FILE': 'YES', 'INFOPLIST_FILE': WATCH_TARGET + '/Info.plist',
            'INFOPLIST_KEY_WKCompanionAppBundleIdentifier': BUNDLE,
            'DEVELOPMENT_TEAM': '$(OMI_APPLE_TEAM_ID)', 'CODE_SIGN_STYLE': 'Automatic',
            'ASSETCATALOG_COMPILER_APPICON_NAME': ICON, 'SWIFT_VERSION': '5.0',
            'OTHER_LDFLAGS': '', 'HEADER_SEARCH_PATHS': '', 'LIBRARY_SEARCH_PATHS': '',
            'FRAMEWORK_SEARCH_PATHS': '', 'SWIFT_OBJC_BRIDGING_HEADER': '', 'CODE_SIGN_ENTITLEMENTS': '',
            'LD_RUNPATH_SEARCH_PATHS': ['$(inherited)', '@executable_path/Frameworks'],
        }


def prepare_watch(ios):
    target = ios / WATCH_TARGET
    sources = target / 'Sources'
    # A synchronized group compiles everything in this generated folder.
    # Recreate it so removed files cannot survive a second materialization.
    if sources.exists():
        shutil.rmtree(sources)
    shutil.copytree(HERE / 'watch', sources)
    shutil.copyfile(HERE / 'ios/WatchMemo.swift', sources / 'WatchMemo.swift')
    assets = sources / 'Assets.xcassets'
    icons = assets / f'{ICON}.appiconset'
    shutil.copytree(HERE / 'ios' / f'{ICON}.appiconset', icons)
    catalog = json.loads((icons / 'Contents.json').read_text())
    catalog['images'][0]['platform'] = 'watchos'
    (icons / 'Contents.json').write_text(json.dumps(catalog))
    (assets / 'Contents.json').write_text(json.dumps({'info': catalog['info']}))
    info = {
        'CFBundleDisplayName': NAME, 'WKApplication': True, 'WKCompanionAppBundleIdentifier': BUNDLE,
        'NSMicrophoneUsageDescription': 'Record dictation on this watch, including when your iPhone is away.',
        'UIBackgroundModes': ['audio'],
    }
    (target / 'Info.plist').write_bytes(plistlib.dumps(info))


def prepare_info(runner):
    # Flutter checks Runner/Info.plist for watch companionship even when Xcode's
    # INFOPLIST_FILE points elsewhere. Keep one manifest in this prepared Runner.
    original = plistlib.loads((runner / 'Info.plist').read_bytes())
    keys = {'CFBundleDevelopmentRegion', 'CFBundleExecutable', 'CFBundleIdentifier', 'CFBundleInfoDictionaryVersion',
            'CFBundleName', 'CFBundleDisplayName', 'CFBundlePackageType', 'CFBundleShortVersionString',
            'CFBundleVersion', 'LSRequiresIPhoneOS', 'UIApplicationSceneManifest', 'UIMainStoryboardFile',
            'UISupportedInterfaceOrientations', 'UISupportedInterfaceOrientations~ipad',
            'CADisableMinimumFrameDurationOnPhone', 'UIApplicationSupportsIndirectInputEvents'}
    info = {key: val for key, val in original.items() if key in keys}
    scene, = info['UIApplicationSceneManifest']['UISceneConfigurations']['UIWindowSceneSessionRoleApplication']
    scene['UISceneDelegateClassName'] = '$(PRODUCT_MODULE_NAME).NextSceneDelegate'
    info.update({
        'CFBundleDisplayName': NAME, 'CFBundleName': NAME, 'UILaunchStoryboardName': 'LaunchScreen',
        'NSMicrophoneUsageDescription': 'Record audio to your paired Omi Local server.',
        'NSBluetoothAlwaysUsageDescription': 'Connect to your selected Omi wearable and receive audio and button events.',
        'UIBackgroundModes': ['audio', 'bluetooth-central'],
        'NSLocalNetworkUsageDescription': f'{NAME} connects to your paired recording server.',
        'NSAppTransportSecurity': {'NSAllowsLocalNetworking': True, 'NSExceptionDomains': {
            '100.64.0.0/10': {'NSExceptionAllowsInsecureHTTPLoads': True},
        }},
    })
    (runner / 'Info.plist').write_bytes(plistlib.dumps(info))


def prepare_scheme(path):
    scheme = ET.parse(path)
    build = scheme.find('BuildAction')
    runner = scheme.find('LaunchAction/BuildableProductRunnable/BuildableReference')
    if build is None or runner is None or runner.get('BlueprintName') != 'Runner':
        raise ValueError('Expected a dev scheme that launches Runner')
    # CocoaPods builds the engine in Runner's normal build phase. The donor's
    # SPM-only preaction cannot substitute for an actual Runner build action.
    build[:] = []
    entries = ET.SubElement(build, 'BuildActionEntries')
    entry = ET.SubElement(entries, 'BuildActionEntry', {
        key: 'YES' for key in ('buildForTesting', 'buildForRunning', 'buildForProfiling',
                              'buildForArchiving', 'buildForAnalyzing')})
    ET.SubElement(entry, 'BuildableReference', runner.attrib)
    scheme.find('ProfileAction').set('buildConfiguration', 'Profile-dev')
    scheme.write(path, encoding='utf-8', xml_declaration=True)


def prepare(app):
    if (app.parent / 'upstream-revision').read_text().strip() != json.loads((HERE / 'upstream.json').read_text())['commit']:
        raise ValueError('Prepare the pinned disposable app with prepare.py')
    ios = app / 'ios'
    runner = ios / 'Runner'
    prepare_project(ios / 'Runner.xcodeproj' / 'project.pbxproj')
    prepare_info(runner)
    shutil.copytree(HERE / 'ios' / f'{ICON}.appiconset',
                    runner / 'Assets.xcassets' / f'{ICON}.appiconset', dirs_exist_ok=True)
    shutil.copyfile(HERE / 'ios' / 'AppDelegate.swift', runner / 'AppDelegate.swift')
    (runner / 'NextCV1.swift').write_text((HERE / 'ios/NextCV1.swift').read_text() + '\n' +
                                         (HERE / 'ios/CV1Protocol.swift').read_text() + '\n' + swift_cv1_uuids(app))
    shutil.copyfile(HERE / 'ios' / 'Podfile', ios / 'Podfile')
    for name in PHONE_SOURCES[1:]:
        shutil.copyfile(HERE / 'ios' / name, runner / name)
    prepare_watch(ios)
    # Runner embeds OmiWatch through the explicit target dependency.
    for scheme in (ios / 'Runner.xcodeproj' / 'xcshareddata' / 'xcschemes').glob('*.xcscheme'):
        if scheme.name != 'dev.xcscheme':
            scheme.unlink()
        else:
            prepare_scheme(scheme)


def swift_cv1_uuids(app):
    constants = [f'  static let {name} = CBUUID(string: "{value}")'
                 for name, value in cv1_uuids(app).items()]
    constants.extend(f'  static let {name} = {value}' for name, value in cv1_feature_masks(app).items())
    return 'private enum CV1UUID {\n' + '\n'.join(constants) + '\n}\n'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    prepare(parser.parse_args().app.resolve())
