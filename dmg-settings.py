# dmgbuild settings for Baymac's installer window. package-dmg.sh passes the app path as -D app=…
# dmgbuild writes the window layout itself, so packaging needs no Finder scripting.
import os

app = defines["app"]  # noqa: F821 (provided by dmgbuild)

format = "UDZO"
files = [app]
# The icon's label reads "Baymac", not "Baymac.app".
hide_extensions = [os.path.basename(app)]

# DMGBackground@2x.png next to it is picked up for Retina screens. Its card below the icon says
# how to get past Gatekeeper's "Apple could not verify" alert on these unnotarized builds.
background = "Resources/DMGBackground.png"
# Only Baymac is in the window: opening it from here installs it (see SelfInstall.swift).
# The window size includes Finder's 28 pt title bar; the content matches the 520 × 420 background.
# Finder may still show a tab bar and path bar if the person turned them on, which hides about
# 60 pt at the bottom, so the background leaves that much empty below the card.
window_rect = ((200, 120), (520, 448))
default_view = "icon-view"
icon_size = 112
text_size = 13
icon_locations = {os.path.basename(app): (260, 160)}

show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
