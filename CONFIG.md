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
parallel-jobs = 1                    # amount of cores to use for parallel patching, if not set $(nproc) is used
compression-level = 9                # module zip compression level
remove-rv-integrations-checks = true # remove checks from the revanced integrations

patches-source = "revanced/revanced-patches" # where to fetch patches bundle from. default: "revanced/revanced-patches"
cli-source = "j-hc/revanced-cli"             # where to fetch cli from. default: "j-hc/revanced-cli"
# options like cli-source can also set per app
rv-brand = "ReVanced Extended" # rebrand from 'ReVanced' to something different. default: "ReVanced"

patches-version = "v2.160.0" # 'latest', 'dev', or a version number. default: "latest"
cli-version = "v5.0.0"       # 'latest', 'dev', or a version number. default: "latest"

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
include-stock = true                                       # includes stock apk in the module. default: true
exclusive-patches = false                                  # exclude all patches by default. default: false
apkmirror-dlurl = "https://www.apkmirror.com/apk/inc/app"
uptodown-dlurl = "https://spotify.en.uptodown.com/android"
module-prop-name = "some-app-magisk"                       # magisk module prop name.
dpi = "360-480dpi"                               # used to select apk variant from apkmirror. default: nodpi
arch = "arm64-v8a"                                         # 'arm64-v8a', 'arm-v7a', 'all', 'both'. 'both' downloads both arm64-v8a and arm-v7a. default: all
riplib = true                                              # enables ripping x86 and x86_64 libs from apks with j-hc revanced cli. default: true

```

## Reseam patcher

Use Reseam for patch repositories that publish signed `.reseam` bundles instead of legacy `.mpp` or `.rvp` files:

```toml
reseam-cli-source = "Reseam/reseam"
reseam-cli-version = "latest"

[Some-App]
patcher = "reseam"
patches-source = "owner/patches"
patches-version = "dev"
reseam-args = [
  "--option", "GmsCore support.packageNameYouTube=app.example.youtube",
  "--option", "GmsCore support.gmsCoreVendorGroupId=app.revanced",
  "--enable", "Change version code",
]
```

`reseam-args` is a TOML array of individual CLI arguments. Existing `included-patches` and `excluded-patches` options are also translated to Reseam's `--enable` and `--disable` arguments. The bundle signing key is read from the release's `patches.json` index and passed to Reseam as a trust key.

Reseam builds currently run on GNU/Linux x86_64 (the GitHub Actions `ubuntu-latest` runner). With `arch = "all"`, no ABI filter is passed, so all ABIs present in the downloaded or merged APK remain; selecting a specific ABI passes Reseam's `--abi` option and removes other ABI libraries. Reseam output is signed with this repository's existing `ks.jhc.pk8` and matching certificate, converted to DER for the CLI. Keep the same package name and signing key when publishing updates to an already-installed app.
