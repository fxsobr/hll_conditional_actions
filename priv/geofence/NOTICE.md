`hll.json` is exported from hllrcon (https://github.com/timraay/hllrcon),
MIT licensed, by `scripts/export_geofence_maps.py`. The map data describes
Hell Let Loose, a trademark of Team17.

The export moves the soft capture zones of the maps whose sectors run top to
bottom back one cell, where hllrcon 2.1.1.1 places them one cell too far
right (the strongpoints themselves are right). Refresh the file when the
game adds a map; see the script for the command.
