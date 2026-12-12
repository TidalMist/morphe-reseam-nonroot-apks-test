# Config

Adding another revanced app is as easy as this:
```toml
[Some-App]
apkmirror-dlurl = "https://www.apkmirror.com/apk/inc/app"
# or uptodown-dlurl = "https://app.en.uptodown.com/android"
```

## More about other options:

There exists an example below with all defaults shown and all the keys explicitly set.  
**All keys are optional** (except download urls) and are assigned to their default values if not set explicitly.  

```toml
parallel-jobs = 1                    # reserved; parallel patching is currently disabled and forced to one worker
compression-level = 9                # module zip compression level
remove-rv-integrations-checks = true # remove checks from ReVanced/Morphe patch integrations; can be overridden per profile

patches-source = "ReVanced/revanced-patches" # GitHub repository used to resolve patch release assets.
# ReVanced CLI default: "ReVanced/revanced-cli". Per-profile cli-source overrides it.
# options like cli-source can also set per app
rv-brand = "ReVanced" # output brand. default: "ReVanced"

patches-version = "latest" # 'latest', 'dev', or an exact release tag. default: "latest"
cli-version = "latest"       # 'latest', 'dev', or an exact release tag. default: "latest"

[Some-App]
app-name = "SomeApp" # if set, release name becomes SomeApp instead of Some-App. default is same as table name, which is 'Some-App' here.
enabled = true       # whether to build the app. default: true
build-mode = "apk"   # 'both', 'apk' or 'module'. default: apk

# 'auto' option gets the latest possible version supported by all the included patches
# 'latest' gets the latest stable without checking patches support. 'beta' gets the latest beta/alpha
# whitespace seperated list of patches to exclude. default: ""
version = "auto"     # 'auto', 'latest', 'beta' or a version number (e.g. '17.40.41'). default: auto

# optional args to be passed to cli. can be used to set patch options
# multiline strings in the config is supported
patcher-args = """\
  -OdarkThemeBackgroundColor=#FF0F0F0F \
  -Oanother-option=value \
  """

excluded-patches = """\
  'Some Patch' \
  'Some Other Patch' \
  """

included-patches = "'Some Patch'"                          # whitespace seperated list of non-default patches to include. default: ""
include-stock = "merged"                                 # "disable", "merged" or "split". default: "merged"
exclusive-patches = false                                  # exclude all patches by default. default: false
apkmirror-dlurl = "https://www.apkmirror.com/apk/inc/app"
uptodown-dlurl = "https://spotify.en.uptodown.com/android"
# Archive.org accepts either one URL (legacy format) or an ordered list.
archive-dlurl = [
  "https://archive.org/download/first-archive/apks/com.example.app",
  "https://archive.org/download/second-archive/apks/com.example.app"
]
module-prop-name = "some-app-magisk"                       # magisk module prop name.
dpi = "360-480dpi"                               # used to select apk variant from apkmirror. default: nodpi
arch = "arm64-v8a"                                         # 'arm64-v8a', 'arm-v7a', 'all', 'both'. 'both' downloads both arm64-v8a and arm-v7a. default: all

```

## Build runtime requirements

The builder requires Python 3.11 or newer. It uses Python's standard-library TOML/JSON parsers to preserve the order in which profiles are declared in the config file; `jq` object iteration is not used for build ordering. The Termux helper installs Python automatically.

## Automatic patch engine detection

The builder detects the patch engine from the file extension of the patch bundle attached to the selected GitHub Release. You do not need a `patcher` setting in app profiles.

- `.reseam` selects the Reseam CLI and signed Reseam bundle workflow.
- `.rvp` selects the ReVanced CLI workflow (default CLI source: `ReVanced/revanced-cli`).
- `.mpp` selects the Morphe CLI workflow (default CLI source: `MorpheApp/morphe-cli`, which redirects to the current Morphe desktop repository).

The bundle format is read from the actual assets in the selected release. Repository names do not determine the patch engine. Extra non-bundle assets such as `patches.json` are ignored; multiple assets of the same bundle format are accepted for Reseam, while mixed or ambiguous ReVanced/Morphe bundles are rejected. An explicit per-profile `cli-source` overrides the default CLI source. The `remove-rv-integrations-checks` setting can also be overridden per profile when the selected format uses the ReVanced/Morphe bundle path.

The ReVanced and Morphe patching workflows remain separate from Reseam. ReVanced/Morphe share the existing CLI-based build and post-processing path; the selected bundle format determines the default CLI source. An explicit per-profile `cli-source` still takes precedence.

**Current ReVanced source note:** the default `ReVanced/revanced-patches` GitHub repository is currently unavailable to the GitHub API (HTTP 451). The GitLab mirror is source code, not a drop-in GitHub Release containing an `.rvp` asset. The official ReVanced API exposes a direct `.rvp` download, but this builder does not yet support direct bundle URLs; the normal ReVanced profiles therefore remain blocked until a supported bundle source is configured.

The optional `patcher` key is retained only as a compatibility assertion for custom configs: use `revanced-morphe` for `.rvp`/`.mpp` or `reseam` for `.reseam`. It is not required in normal profiles. Unknown formats, mixed formats across `reseam-bundles`, or ambiguous release assets stop the build instead of choosing an arbitrary file. If an enabled profile cannot download its CLI or patch bundles, the build also stops rather than publishing an incomplete set.

Reseam settings:

```toml
reseam-cli-source = "Reseam/reseam"
reseam-cli-version = "latest"

[Some-App]
patches-source = "owner/patches"
patches-version = "latest"
reseam-bundles = ["owner/patches", "another-owner/extra-patches"]
reseam-index-url = "https://example.org/patches.json"
reseam-options-file = "reseam-options.json"
reseam-args = ["--option", "GmsCore support.packageNameYouTube=app.rvx.android.youtube"]
```

Each configured source contributes every `.reseam` asset in the selected release. Its `patches.json` supplies the bundle trust key; `reseam-index-url` can be used when the release does not contain that asset. The builder checks patch names and option keys against the combined bundle catalogs. Builder-managed arguments (`--bundle`, `--trust`, `--output`, `--key`, `--cert`, `--abi`) must not be supplied in `reseam-args`.

The optional options file has this shape:

```json
{
  "patches": {
    "Theme": {
      "enabled": true,
      "options": {
        "darkThemeColor": "#FF000000"
      }
    },
    "GmsCore support": {
      "options": {
        "packageNameYouTube": "app.rvx.android.youtube"
      }
    }
  }
}
```

Unknown patch names or option keys stop the build instead of being silently ignored. Existing `included-patches`, `excluded-patches`, `exclusive-patches`, and `reseam-args` remain supported.

Reseam requires the Linux x86_64 CLI. Termux on ARM devices cannot execute it; use GitHub Actions on ubuntu-latest for Reseam profiles. ReVanced/Morphe requires Android SDK Build Tools available through ANDROID_HOME or ANDROID_SDK_ROOT.

With `arch = "all"`, the selected patcher runs once to produce a universal APK. A shared post-processing stage discovers the native ABIs actually present and creates one signed, aligned APK per ABI. For an explicit architecture, Reseam receives its matching `--abi` value and the post-processing stage verifies that only that ABI remains. `arch = "both"` continues to run separate arm64-v8a and arm-v7a builds. The universal intermediate is not published.

Every final APK is checked for ZIP integrity, package identity, ABI contents, 16 KiB native-library alignment, and signature. The existing `ks.jhc.pk8` and `ks.jhc.x509.pem` signing identity is retained. Use `output-package-name` in a profile if the patched package identity differs from the patcher's known default.
