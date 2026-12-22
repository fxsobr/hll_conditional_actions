🧭 You are here : [Wiki home](https://github.com/fxsobr/hll_conditional_actions/wiki/Home) / [User Guide](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide) / [Features](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features) / [Team balance](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features-%E2%80%90-Team-balance)
***

# Team balance

> **Simulation only.** The module measures every match and works out who
> it *would* move. Nobody is switched yet: the plans are there to be judged
> before anything acts for real.

## Menu

- [Why](#why)
- [The balance rating](#the-balance-rating)
- [Groups that move together](#groups-that-move-together)
- [The decision in the preparation](#the-decision-in-the-preparation)
- [Players who rest](#players-who-rest)
- [The page](#the-page)
- [The simulator](#the-simulator)
- [The report](#the-report)
- [Settings](#settings)
- [First install](#first-install)

## Why

In a community where the same clans play every night, one side tends to be
stacked. Measured on 45 days of a busy community's matches:

- most full Warfare matches ended **5-0**
- on the next map the game swaps the factions, but **9 in 10 winners stay
  together** on one team, and that group **wins again 62%** of the time
- the side whose players were rated 40+ points higher won **93%** of the
  time

So the stack has to be broken up as a group of players, not as a faction.

## The balance rating

Every player gets a rating, worked out like an Elo season's (the
*balanced* preset of [Achievements and seasons](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features-%E2%80%90-Achievements-and-seasons)):
the team's result, the sectors held and the player's own performance
against their team. Unlike a season, it **never resets**.

A player with few matches counts closer to 1000 (a tenth of the way per
match, in full after 10), so one lucky match does not make a newcomer a
star.

It learns from CRCON's match history: every few minutes the matches that
ended are read, with each player's squad and the result.

## Groups that move together

The balance never splits:

- **a squad** — it moves whole or not at all
- **frequent partners** — two players who finished 3+ matches in the same
  squad (configurable) count as one group, even if they ended up in two
  squads this time

A group with the **commander** never moves.

Moving a squad has a cost the game imposes: a switched player lands with no
squad (RCON cannot put anybody in one), and the leader has to make it again.
That is why the plan prefers small groups and players with no squad.

Players with no squad — CRCON calls them *unassigned*, and in the
preparation they can be a third of the server — each move alone. (Before
0.7.1 they were taken for one squad named "unassigned", too big to move,
which left most plans with nobody to move.)

## The decision in the preparation

Teams can only be switched in the **two minutes of preparation** of a
match, never after. So the decision is taken then (45 seconds after the
match starts), from what is known: **the previous match** and the teams as
they stand.

When a match ends, the module records its result, each team's kills and
points, and who won. In the next preparation it decides whether the match
gets a plan, by one of four **rules**:

| Rule | A plan when |
| --- | --- |
| **Dominant previous match** (default) | The previous match had a dominant winner — at least **150%** of the loser's kills or **130%** of its points — and at least **85%** of those winners are on one side again |
| **Rating gap** | The teams' average ratings are at least *Unbalanced from* (**35** points) apart |
| **Both** | Both of the above |
| **Either** | Either of the above |

The previous match is the most reliable sign: on the real history, the
dominant group, together again, won the next match 83–88% of the time,
while a rating gap at the start of the warmup says much less.

A plan then moves or swaps groups — the one that closes the gap most
first — until the gap is under half the trigger, within the **most players
moved** and with the head counts at most **2** apart. The previous winners
count **30 points** stronger while planning, so the plan breaks the group up
rather than only evening the averages.

If CRCON does not show the teams yet in the preparation, the previous
match's teams stand in, swapped (the game swaps the factions on the next
map); the plan says so.

When the match ends, the plan is marked with whether the group **won
again** — what the balance is meant to stop.

## Players who rest

A player a plan moved is not moved again for **3 hours** (configurable,
0 to turn it off), on any server. Without it, the simulator showed a few
strong players paying for most plans — one would have been moved 26 times
in two weeks.

## The page

**Community → Balance** (`/balance`):

| Part | What it shows |
| --- | --- |
| **Numbers** | Matches measured in the last 7 days, how many were unbalanced, the average gap and with the plans, and how often the stronger team won again |
| **Right now** | Each server's teams with their average rating and the gap, read from CRCON |
| **Match by match** | Every match: map, result, both teams' ratings and whether the group won again. *Would move N* when the rule fired; *Unbalanced, no plan* when the teams were at least *Unbalanced from* apart but the rule did not fire; *Balanced* only under it. Open one for the groups and players |
| **Settings** | Per server — see below |

Viewing it takes `view_progression`; changing the settings,
`manage_progression`.

## The simulator

**Community → Balance → Simulator** replays the balance over past matches
with settings you pick, to choose them on evidence. It compares six ways of
deciding when a match gets a plan:

| Rule | Acts when |
| --- | --- |
| **Rating gap** | The teams' average ratings are at least *Unbalanced from* apart |
| **Previous match** | The match before had a dominant winner — at least the set share of the loser's kills or points — and enough of those winners are on one side again |
| **Two in a row** | *Previous match*, and that dominant group had already won the match before it: two dominant wins in a row by the same players (the rule of Squad's TeamBalancer). Acts less often, on surer cases |
| **Both** | Both of the above |
| **Either** | Either of the above |
| **Previous or big gap** | *Previous match*, or the teams at least *Big gap* apart (50 points by default): the first stomp of a run, which no previous match announces |

*A 5-0 in up to (minutes) is dominant* (0, off, by default; try 30) makes a
fast 5-0 dominant whatever the kills and points: a rush of the sectors can
win in 12 minutes with fewer kills than the loser. Since 0.8.1 the real
decision has the same setting (*... or a 5-0 in up to (minutes)*).

*Save these settings* keeps the simulator's settings for the server: its
tab opens on them next time. It does not change the decision.

For each it shows how many matches it acts on, how many of the fast
matches (over in 30 minutes) and of the **repeated stomps** (the previous
match's dominant winners, together again, winning again) it catches, the
gap and the stronger side's chance before and after, and how many players
it moves. *Who would pay for it* lists the players a rule would move most.

*Does the rating predict?* shows, for each band of gap, how often the
stronger side won and how often the match was over in 30 minutes — the
table the chances are read from.

It takes the same settings as the real decision, the rest time included.

*Teams read* picks which teams the rules read and the plans move:

- **In the warmup, as the balance decides** (the default) — the players
  there in the two minutes of preparation. The commander stays, as in the
  real decision. Matches with fewer than 60 players kept from the warmup are
  not judged; the page says how many were
- **As the match finished** — how the simulator read them up to 0.9.6. By
  the end many have left the side that was losing, so the matches look more
  decided than anybody could know: on CAV #1's 30 days to 21 December 2026
  the *Rating gap* rule read an 89% chance for the favourite this way and
  77% on the warmup teams

The previous match's dominant group is always read on how that match
finished: that is known when the next warmup starts.

Two sources of matches:

- **History** — CRCON's matches with today's ratings. Months of data, but
  optimistic: the ratings already learned from those results.
- **Measured live** — the plans the module recorded, with the ratings they
  had then (every plan keeps the roster it saw since 0.5.0). Honest, and
  growing with every match. The final score comes from CRCON's history: up
  to 0.9.6 a plan read it a moment before the last sector counted, and one
  5-0 in five was kept as 4-1. Since 0.9.7 it is the one the `MATCH ENDED`
  line tells

### What do the fast stomps have in common?

A 5-0 says little by itself: it is how a Warfare match ends whenever a side
takes every sector before the clock, and on CAV #1 86% do. What players feel
is a sweep in 30 minutes or less — about a third of the matches.

The simulator compares the warmup of those with the other matches': the
rating gap, the gap between each side's five best, the level gap, extra
players on one side, players, officers, squads of three or more with no
leader, sides with no commander, and players under level 50. The history has
no roles or levels, so only *Measured live* shows them all. Below, how often
each map played 15 times or more ends in a fast stomp.

**Stands out** means the difference is bigger than comparing nine things at
once turns up by chance (a rank test at 2.8 standard deviations); **Could be
chance** means it is not. Only the warmup is compared: what happens later —
the losing side emptying, its officers leaving — is often the result of the
stomp, not its cause.

On CAV #1's 459 matches in the 30 days to 21 December 2026, nothing about
the teams stood out, the rating gap included. Two maps did: Mortain (62% fast
stomps) and Kursk (15%). Evening the ratings changes who is likely to win;
nothing here shows it makes for fewer stomps.

### Which measure predicts best?

The average rating hides a team of a few stars and many beginners: it reads
as even with a team of steady players. The simulator reads the same matches
nine ways:

- **Average rating** — what the balance uses
- **Average and the 15 best of each side** — half and half (Squad's
  TeamBalancer)
- **Players above 1000 count 50, 100 or 200% more** — a player rated 1300
  counts 1450, 1600 or 1900 (Battlefield's AdKats weighs its stars far more
  than linearly)

Those five read the teams as they finished the match. Four more read only
the players on the server when the warmup ended — what the balance can know
when it decides:

- **Average rating, warmup teams** — the balance rating, on the warmup
  teams
- **Average rating and the side the map favours, warmup teams** — the
  same, with the map's lean added (see below)
- **The side the map favours** — no players at all, only how often each
  side has won on that map
- **Win rating by situation, warmup teams** — see below
- **Players' win impact, warmup teams** — see below
- **Players' win impact, teams as they played (HLLRecords)** — the same
  impacts on everyone who played the match, by the share they played. It
  knows who stayed and who left, so the balance could never read it in the
  warmup: it says how uneven the teams that actually played were, like
  HLLRecords' *Match balance*

For each: how often the stronger side won; among the quarter of matches it
reads as most uneven, how often the stronger side won and how many were over
in 30 minutes; how many of all the fast matches fall in that quarter; and the
gap that flags as many matches as your trigger does on the average, since
weighing the stars makes every gap bigger. A measure that cannot read some
matches (no timeline kept yet, a map with no lean) says how many it read.

#### The win rating by situation

The idea behind HLLRecords' *Win ELO*, on the matches this app keeps. Since
0.8.0 the app keeps, for every match, when each player joined, switched sides
or squads and left, and when each sector changed hands — CRCON records both
in its match history; older matches are read again a few at a time.

Every stretch a player spends on one side is a small bet on that side: its
chance to win, from both sides' strength (each player weighed by how long
they were there), the score when the stretch began and the side the map
favours. When the match ends, the rating moves by how surprising the result
was:

- winning as the underdog, or after joining the side that was behind, is
  worth a lot; a win the strength and the score already promised, little
- leaving a side that goes on to lose still counts half a match: leaving
  early does not escape the loss
- a new player's rating moves faster, settling as their matches add up
- kills and points do not count — only winning does

When it predicts a match, each player one side has over the other at the
warmup is worth 10 points to that side.

It only learns from the matches that ended before the one it predicts, so
unlike the *History* source it is never flattered by the result. Only in the
simulator; the real decision keeps the balance rating. In December 2026 it
foresaw the winner at the warmup in about two thirds of the matches,
slightly less often than the balance rating on CAV #1.

#### The players' win impact

The idea behind HLLRecords' *Match balance*: how much having a player on a
side moves its chance to win, learned from every kept match at once. Each
match counts every player by the share of it they played for the Allies
minus the share for the Axis, plus the map's lean; the impacts that best
explain who won are fitted together, each pulled towards average until
the results say otherwise, so a new player or one with few matches counts
as average. Kills, points and the final score do not count.

Like the win rating, each match only reads impacts learned from the
matches that ended before it. On CAV #1's 387 matches of Sep-Dec 2026 it
foresaw the warmup as well as the win rating (66.4% against 66.7%, slightly
better on the log loss) and put 37 fast matches in its most uneven quarter
against 33. Read on the teams as they played, it foresaw 69.1%.

It does not explain every stomp: the Hurtgen Forest 5-0 of 18 December
that HLLRecords gave the Allies 83% read 38% at the warmup and 32% as
played. HLLRecords learns from every server it reads, so it knows players
this app only sees on CAV's servers.

The simulator lists the ten players with the most and the least impact
among those with 10 matches or more, in rating points.

#### The side the map favours

Some maps lean hard to one side: on CAV's servers the Allies won 70% of
Hurtgen Forest and 64% of Omaha Beach, but 29% of Kursk (Sep-Dec 2026).
The win rating learns each map's lean from the results before the match,
starting from five wins each way, so a map seen a few times leans little.

*The side the map favours counts (%)* (100 by default) adds that lean to
the gap the rules read, in balance rating points, and the plans even the
teams around it: on a map the Allies win 60% of the time, the Axis are
left about 22 points stronger. 0 turns it off. One point of balance rating
at the warmup was worth 0.018 in the log-odds of winning on CAV's 498
warmups of Nov-Dec 2026; that turns the lean into points.

On CAV #1's last 30 days (Measured live), adding the map raised how often
the stronger side won from 68.7% to 69.2%, the most uneven quarter from
77.6% to 81.6%, and the fast matches caught there from 28% to 31%. Only in
the simulator; the real decision does not count the map.

*Players above 1000 count more (%)* replays the balance with that weight:
the gaps, the trigger and the plans all use it, so the plans break the stars
up. Only in the simulator; the real decision keeps the average.

*Extra points for the previous winners* counts the previous dominant group
as that much stronger when planning, so the plan breaks the group up rather
than only evening the averages.

## The report

**Community → Balance → Report** shows what stomps and maps cost the
server, over the last 14, 30 or 45 days. For each match followed by another
on the same server (starting within 10 minutes), it counts how many of its
players (10 minutes or more) were in the next one, and how many more or
fewer players the next one had **at a time** (the playtime over the
length, so a long match with players coming and going does not read fuller
than it was).

Both are also shown **against the same hour**: compared with the other
matches of that server that ended at the same hour of the day. A stomp at
the end of the night is followed by an emptier server whatever the stomp
did; against the same hour, that part is taken out. Who stayed still leans
on length: in a long match more players leave on their own.

- **Do stomps cost players?** — fast 5-0s (30 minutes or less), slow 5-0s
  and close matches (4-1, 3-2), side by side
- **Less played maps** — maps with under 3% of the matches each, against
  all the others
- **Map by map** — every map and mode: matches, players, who stayed, the
  next match's players, how many were stomps and the length

## Settings

| Setting | Default | |
| --- | --- | --- |
| **When a match gets a plan** | Dominant previous match | See [the rules](#the-decision-in-the-preparation) |
| **Unbalanced from** | 35 points | The gap from which a match gets a plan; the plan aims for half |
| **Winner's kills / points** | 150% / 130% of the loser's | What makes a previous match dominant |
| **... or a 5-0 in up to (minutes)** | 0 (off) | A 5-0 over that fast is dominant whatever the kills and points; 30 caught the most fast matches in the simulator |
| **Winners still together** | 85% | On one side, for the rule to fire |
| **Extra points for the previous winners** | 30 | |
| **A moved player rests for** | 3 hours | |
| **Most players moved per match** | 12 | |
| **Most extra players on one team** | 2 | |
| **Matches in one squad to count as a group** | 3 | |
| **Post each unbalanced match on Discord** | — | A [webhook](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features-%E2%80%90-Discord) for the plans |

## First install

The ratings start empty. **Learn from the history again** reads the latest
500 matches of every server with the module from CRCON and learns from them
in order — a few minutes, in the background. It can be run again at any time;
it starts from scratch.

***

**←** [Players](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features-%E2%80%90-Players) · **↑** [Features](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features) · [Live cockpit and feed](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features-%E2%80%90-Live-feed) **→**
