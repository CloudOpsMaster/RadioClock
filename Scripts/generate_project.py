#!/usr/bin/env python3
"""Generate the standalone iOS app project and asset catalog using the standard library."""

import hashlib
import json
from pathlib import Path
import shutil

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "RadioClock.xcodeproj"
ASSETS = ROOT / "App/Assets.xcassets"
INFO = {"author": "xcode", "version": 1}


def asset(directory, source=None, **properties):
    destination = ASSETS / directory
    destination.mkdir(parents=True, exist_ok=True)
    if source:
        shutil.copyfile(source, destination / source.name)
    (destination / "Contents.json").write_text(
        json.dumps({"info": INFO, **properties}, indent=2) + "\n"
    )


def generate_assets():
    asset("")
    winter_tree = ROOT / "Design/WinterTree.png"
    asset("WinterTree.imageset", winter_tree, images=[
        {"filename": winter_tree.name, "idiom": "universal", "scale": "3x"}
    ])
    icon = ROOT / "Design/AppIcon.png"
    asset("AppIcon.appiconset", icon, images=[
        {"filename": icon.name, "idiom": "universal", "platform": "ios", "size": "1024x1024"}
    ])
    for source in sorted((ROOT / "Design/Icons").glob("*.png")):
        asset(source.stem + ".imageset", source,
              images=[{"filename": source.name, "idiom": "universal", "scale": "3x"}],
              properties={"template-rendering-intent": "template"})


def quote(value):
    return json.dumps(value)


class Project:
    def __init__(self):
        self.objects = {}

    def add(self, key, definition):
        identifier = hashlib.sha256(key.encode()).hexdigest()[:24].upper()
        self.objects[identifier] = definition
        return identifier

    def configuration(self, group, name, settings):
        build_settings = " ".join(f"{key} = {quote(value)};" for key, value in settings.items())
        return self.add(f"{group}-{name}", f"isa = XCBuildConfiguration; name = {name}; buildSettings = {{ {build_settings} }};")

    def configurations(self, group, common):
        debug = self.configuration(group, "Debug", {**common, "SWIFT_OPTIMIZATION_LEVEL": "-Onone"})
        release = self.configuration(group, "Release", common)
        return self.add(group + "-config", f"isa = XCConfigurationList; buildConfigurations = ({debug}, {release}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")

    def references(self, paths, known_type=None):
        refs, builds = [], []
        for path in paths:
            file_type = known_type or ("folder.assetcatalog" if path.endswith(".xcassets") else "text")
            ref = self.add(path, f"isa = PBXFileReference; lastKnownFileType = {file_type}; path = {quote(path)}; sourceTree = \"<group>\";")
            refs.append(ref)
            builds.append(self.add(path + "-build", f"isa = PBXBuildFile; fileRef = {ref};"))
        return refs, builds

    def write(self, root):
        PROJECT.mkdir(exist_ok=True)
        lines = ["// !$*UTF8*$!", "{", "\tarchiveVersion = 1;", "\tclasses = {};", "\tobjectVersion = 56;", "\tobjects = {"]
        for identifier, definition in self.objects.items():
            lines.append(f"\t\t{identifier} = {{ {definition} }};")
        lines += ["\t};", f"\trootObject = {root};", "}", ""]
        (PROJECT / "project.pbxproj").write_text("\n".join(lines))


def generate_project():
    project = Project()
    sources = sorted(str(path.relative_to(ROOT)) for group in ("App", "Core") for path in (ROOT / group).glob("*.swift"))
    source_refs, source_builds = project.references(sources, "sourcecode.swift")
    resource_refs, resource_builds = project.references([
        "App/Assets.xcassets", "Design/FallbackAlarm.wav", "Design/tokens.json",
        "Design/GoodMorning.wav", "Design/NotificationAlarm.wav", "Design/MorningNotification.wav",
        "App/Remote.html", "App/Remote.js", "App/Remote.css", "App/SeedStations.json"
    ])
    info = project.add("info", 'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "App/Info.plist"; sourceTree = "<group>";')
    product = project.add("app-product", 'isa = PBXFileReference; explicitFileType = wrapper.application; path = RadioClock.app; sourceTree = BUILT_PRODUCTS_DIR;')
    products = project.add("products", f'isa = PBXGroup; children = ({product}); name = Products; sourceTree = "<group>";')
    children = ", ".join(source_refs + resource_refs + [info, products])
    main = project.add("main-group", f'isa = PBXGroup; children = ({children}); sourceTree = "<group>";')
    phases = []
    for phase, files in [("Sources", source_builds), ("Frameworks", []), ("Resources", resource_builds)]:
        phases.append(project.add(phase, f"isa = PBX{phase}BuildPhase; buildActionMask = 2147483647; files = ({', '.join(files)}); runOnlyForDeploymentPostprocessing = 0;"))
    project_config = project.configurations("project", {
        "IPHONEOS_DEPLOYMENT_TARGET": "15.0", "SDKROOT": "iphoneos", "SWIFT_VERSION": "5.0"
    })
    target_config = project.configurations("target", {
        "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon", "INFOPLIST_FILE": "App/Info.plist",
        "PRODUCT_BUNDLE_IDENTIFIER": "local.radioclock.RadioClock", "PRODUCT_NAME": "$(TARGET_NAME)",
        "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator", "TARGETED_DEVICE_FAMILY": "1",
        "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks"
    })
    target = project.add("target", f'isa = PBXNativeTarget; buildConfigurationList = {target_config}; buildPhases = ({", ".join(phases)}); dependencies = (); name = RadioClock; productName = RadioClock; productReference = {product}; productType = "com.apple.product-type.application";')
    root = project.add("project", f'isa = PBXProject; buildConfigurationList = {project_config}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; knownRegions = (en, Base); mainGroup = {main}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = ({target});')
    project.write(root)
    shared = PROJECT / "xcshareddata/xcschemes"
    shared.mkdir(parents=True, exist_ok=True)
    reference = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="RadioClock.app" BlueprintName="RadioClock" ReferencedContainer="container:RadioClock.xcodeproj"/>'
    (shared / "RadioClock.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            {reference}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug"/>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0">
      <BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration="Release"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></ProfileAction>
   <AnalyzeAction buildConfiguration="Debug"/>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''')


if __name__ == "__main__":
    generate_assets()
    generate_project()
