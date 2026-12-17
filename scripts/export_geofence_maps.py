"""Export the map geometry of hllrcon to priv/geofence/hll.json.

hllrcon (https://github.com/timraay/hllrcon, MIT) is already installed in
CRCON's backend image, so the simplest way to refresh the file after a game
update is to run this script there and keep its output:

    docker exec -i hll_rcon_tool-backend_1-1 python - \\
        < scripts/export_geofence_maps.py > priv/geofence/hll.json

Everything is in world centimetres, x to the right and y down, as on the
in-game map: A1 is the top-left square.
"""

import json
import sys
from importlib.metadata import version

import hllrcon

HOME = {
    "left to right": "left",
    "right to left": "right",
    "top to bottom": "top",
    "bottom to top": "bottom",
}
OWNER = {1: "allies", 2: "axis"}


def rect(bounds):
    (x_min, y_min), (x_max, y_max) = bounds
    return [x_min, y_min, x_max, y_max]


def home(direction):
    return HOME[getattr(direction, "value", direction)]


fixed = 0


def soft(objective):
    """The soft capture rectangle, which must hold the strongpoint.

    hllrcon 2.1.1.1 places it one cell too far right on the maps whose
    sectors run top to bottom (Kursk, Foy, ...), while the strongpoint itself
    matches the in-game map; such a rectangle is moved back one cell.
    """
    global fixed
    x_min, y_min, x_max, y_max = rect(objective.soft_capture_zone.shape.bounds_cm)
    x, y = objective.hard_capture_zone.shape.position_cm[:2]
    width = x_max - x_min

    def holds(x0, x1):
        return x0 <= x <= x1 and y_min <= y <= y_max

    if holds(x_min, x_max):
        return [x_min, y_min, x_max, y_max]
    if holds(x_min - width, x_max - width):
        fixed += 1
        return [x_min - width, y_min, x_max - width, y_max]
    raise ValueError(f"{objective.name}: the strongpoint is outside its capture zone")


layers = list(hllrcon.HLLLayer.all())

# The in-game map is a square of ten by ten squares centred on the origin,
# five sector cells wide: its side comes from the map's large (non-skirmish)
# grid.
maps = {}
for layer in layers:
    if layer.game_mode.id.lower() == "skirmish":
        continue
    side = 5 * max(layer.grid.cell_size_cm)
    entry = maps.setdefault(layer.map.id, {"name": layer.map.pretty_name, "side_cm": side})
    entry["side_cm"] = max(entry["side_cm"], side)

out = []
for layer in layers:
    if layer.map.id not in maps:
        continue
    out.append(
        {
            "id": layer.id,
            "map": layer.map.id,
            "mode": layer.game_mode.id.lower(),
            "home": {"allies": home(layer.map.allies_direction), "axis": home(layer.map.axis_direction)},
            "sectors": [
                {
                    "bounds": rect(sector.bounds_cm),
                    "owner": OWNER.get(getattr(sector.initially_controlled_by, "id", None)),
                    "objectives": [
                        {
                            "id": objective.id,
                            "name": objective.name,
                            "soft": soft(objective),
                            "hard": list(objective.hard_capture_zone.shape.position_cm),
                            "radius": objective.hard_capture_zone.shape.radius_cm,
                        }
                        for objective in sector.objectives
                    ],
                }
                for sector in layer.sectors
            ],
        }
    )

print(f"moved {fixed} capture zones back one cell", file=sys.stderr)
print(
    json.dumps(
        {"source": f"hllrcon {version('hllrcon')}", "maps": maps, "layers": out},
        indent=1,
        sort_keys=True,
    )
)
