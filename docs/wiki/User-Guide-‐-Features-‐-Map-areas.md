🧭 You are here : [Wiki home](https://github.com/fxsobr/hll_conditional_actions/wiki/Home) / [User Guide](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide) / [Features](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features) / [Map areas](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features-%E2%80%90-Map-areas)
***

# Map areas

> **Starts in test mode.** Until test mode is turned off, the module only
> records what it would have done: nobody is warned, killed or kicked.

## Menu

- [What it does](#what-it-does)
- [Drawing an area](#drawing-an-area)
- [The map](#the-map)
- [When an area is on](#when-an-area-is-on)
- [What happens to a player inside](#what-happens-to-a-player-inside)
- [Test mode and the event log](#test-mode-and-the-event-log)
- [Turning an area on from a rule](#turning-an-area-on-from-a-rule)
- [CRCON permissions](#crcon-permissions)
- [Where the map data comes from](#where-the-map-data-comes-from)

## What it does

A map area is a part of the map players must keep out of, or must stay in.
The common case: the enemy's last sector while the server is seeding, so a
handful of players are not farmed in their own spawn.

Every couple of seconds, while at least one area is on, the module reads
every player's position from CRCON, works out who is where they should not
be, and responds as the area says.

Install it per server from **Modules**. It appears under **Rules → Map
areas**.

## Drawing an area

The simple fields cover one zone:

- **Players must**: keep out of the area, or stay inside it.
- **Sectors**, counted from each side's own: 1 is the side's own first
  sector, 5 the enemy's last. The same area is the bottom row for one side
  and the top row for the other, and on Offensive it follows the attack
  direction.
- **Grid cells**: such as `E5`, or `E5.7` for one ninth of it (numpad
  layout: 7 8 9 on top, 1 2 3 at the bottom).
- **Only on these maps** and **Game mode**: leave empty to apply everywhere.

Sectors, cells and rectangles drawn on the map add up. For several
zones, use **Edit as JSON**. Rectangles are in world coordinates
(centimetres, x to the right, y down, centred on the map):

```json
{
  "id": "lastcap",
  "maps": ["kursk"],
  "zones": [
    { "id": "last", "mode": "deny", "sectors": [5] },
    { "id": "road", "mode": "deny", "rects": [[-5000, 40000, 5000, 60000]] }
  ]
}
```

Allow zones form the space players may be in; deny zones are cut out of
it. With no allow zone, the whole map is allowed.

**Tolerance at the edges** lets players a little over a line: it grows
allow zones and shrinks deny zones by that many centimetres.

## The map

The map shows the tactical map of a layer with the A–J × 1–10 grid and
the sectors, numbered for the side picked in **Sectors counted for**.
Areas to keep out of are red, areas to stay in green. Pick any map and
mode: this only changes what is shown, not where the area applies. When
the area is limited to some maps or a game mode, the map follows.

While an area is being edited, the map is also where it is drawn:

| Tool | Click | Drag |
|---|---|---|
| Cells | adds or takes out a cell, such as `E5` | |
| Ninths of a cell | adds or takes out a ninth, such as `E5.7` | |
| Sectors | adds or takes out a sector | |
| Rectangle | removes the rectangle clicked | draws a rectangle |

The fields beside the map follow every click, and the other way round.
Nothing is saved until **Save**.

**Show players live** reads every player's position every 3 seconds
while the page is open: allies blue, axis red, and those in a forbidden
area with a yellow ring. When the server is on another map, the page
says so and offers to show it. Outside the editor the map shows every
area that is on.

## When an area is on

- **Always**, while enabled.
- **Only while a rule keeps it on**: a rule's *Turn a map area on* action
  keeps it on for some minutes. A rule that runs every minute while the
  server has fewer than 40 players keeps the area on while seeding, and it
  turns itself off a few minutes after the rule stops matching.

The page also has **Turn on for 30 min** and **Turn off** for testing.

## What happens to a player inside

| What happens | Effect |
|---|---|
| Only record | Records the entry |
| Warn | Sends the warning, again every *seconds between* while inside |
| Warn, then kill | Warns, gives *seconds to leave* (with up to *warnings within that time*), then kills, again every *seconds between*; kicks after *this many kills*, if set |

The warning fills in `{area}`, `{seconds}` (left to leave) and `{cell}`.

Stepping out for a moment does not give the time back: the record clears
only after the player stays out for *seconds out of the area that clear
the record*.

Players on the spawn screen, the sides the area does not cover, and the
exemptions (VIPs, flags, player ids) are left alone.

## Test mode and the event log

**What happened** lists the latest events live: entries, warnings, kills,
kicks, failures and areas turned on and off. In test mode, warnings, kills
and kicks are marked *test*: nothing reached the game.

Turn test mode off only after the log shows the area catches the right
players. Events are kept for 14 days.

**Right now** shows the map being played, how many players have a
position and how many are in a forbidden area.

## Turning an area on from a rule

Two actions, under **Map areas** in the rule editor:

- **Turn a map area on**: the area's key and for how many minutes. Running
  it again extends the time.
- **Turn a map area off**.

Both act on the server, not on a player, and do nothing in a rule's test
mode beyond recording what they would have done.

## CRCON permissions

The server's key needs to read detailed players and the game state, and,
to act, to message, punish and kick players. The page warns when the key
lacks one.

## Where the map data comes from

The sectors, grid and capture zones come from
[hllrcon](https://github.com/timraay/hllrcon) (MIT), exported with
`scripts/export_geofence_maps.py`. On vertical maps hllrcon places the
capture zones one cell to the side; the export corrects that.
