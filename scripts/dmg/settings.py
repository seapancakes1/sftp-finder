# dmgbuild settings for Moor's disk image. scripts/release.sh runs:
#   dmgbuild -s scripts/dmg/settings.py -D app=PATH/Moor.app \
#            -D background=ART/background.png Moor OUT/Moor.dmg
# dmgbuild finds background@2x.png next to background.png and combines
# the two for Retina screens. Icon positions match scripts/dmg/background.swift.
import os.path

application = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
appname = os.path.basename(application)

format = "ULFO"  # LZFSE; Moor needs macOS 15, which reads it
filesystem = "HFS+"
files = [application]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(application, "Contents", "Resources", "AppIcon.icns")

background = defines["background"]  # noqa: F821
window_rect = ((200, 140), (660, 420))
default_view = "icon-view"
show_icon_preview = False
show_status_bar = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
include_icon_view_settings = True
arrange_by = None
icon_size = 112
text_size = 13
icon_locations = {
    appname: (180, 190),
    "Applications": (480, 190),
}
