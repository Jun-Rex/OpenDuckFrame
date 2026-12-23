# OpenDuckFrame App Icon

The [full-bleed source](../Branding/OpenDuckFrame-20261212/OpenDuckFrame-original.png) is the original 1254 × 1254 RGB image. The [generation prompt](../Branding/OpenDuckFrame-20261212/generation-prompt.txt) and [asset manifest](../Branding/OpenDuckFrame-20261212/asset-manifest.json) record its origin. The [November artwork](../Branding/OpenDuckFrame-20261103/) remains archived with the earlier ChuanFlow artwork and Icon Composer files.

Use the Pillow version pinned in `requirements.txt` to generate the opaque 1024 px sRGB master and the shipping icons from the repository root.

```sh
python3 Design/AppIcon/export_static_appicon.py --refresh-master
python3 Design/AppIcon/export_static_appicon.py --output Apps/Mac/Resources/Assets.xcassets/AppIcon.appiconset
python3 Design/AppIcon/export_static_appicon.py --check
python3 Design/AppIcon/check_appicon.py --shipping Apps/Mac/Resources/Assets.xcassets/AppIcon.appiconset
```
