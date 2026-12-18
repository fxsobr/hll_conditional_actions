defmodule HllConditionalActionsWeb.GeofenceLive.MapCanvas do
  @moduledoc """
  A layer drawn as an SVG in world coordinates: the tactical map, the A–J ×
  1–10 grid, the sectors numbered from each side's home, the areas and the
  players.

  Sectors carry the number each side gives them (`team: :both`), or one
  side's number when the area being edited is for that side only. Areas are
  hatched when players must keep out and plain when they must stay inside;
  the one picked in the list is outlined, and while editing the other areas
  that are on show faded.

  With a `tool` it is also an editor: a click sends `map_click` with the
  point in centimetres, a drag with the rectangle tool sends `map_rect`, and
  the cell under the pointer is outlined with its name.

  It can also show where players entered the areas (`heat`, faint dots
  that add up), a player's `trail` (a line, oldest end faded) and `marks`
  (a ringed point with a label, for a moment under review). Players with
  an `href` link to it; `labels` writes their names.
  """

  use HllConditionalActionsWeb, :html

  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Layer
  alias HllConditionalActions.Geofence.Rect

  @columns ~w(A B C D E F G H I J)

  attr :id, :string, required: true
  attr :layer, Layer, required: true

  attr :team, :atom,
    default: :both,
    values: [:allies, :axis, :both],
    doc: "whose sector numbers to show"

  attr :zones, :list,
    default: [],
    doc: "`%{mode: :allow | :deny, rects: [Rect], style: :normal | :selected | :muted}`"

  attr :players, :list,
    default: [],
    doc: "`%{name, team, position, prohibited?}`, `href`, `role` (drawn with its icon)"

  attr :tool, :string, default: nil, doc: "nil for a map that only shows"
  attr :heat, :list, default: [], doc: "`{x, y}` where players entered"
  attr :trail, :list, default: [], doc: "`{x, y}`, oldest first"
  attr :marks, :list, default: [], doc: "`%{position: {x, y}, label}`"
  attr :labels, :boolean, default: false, doc: "write the players' names"

  attr :spawns, :list,
    default: [],
    doc: "spawn points (`Geofences.Spawns.points/3`); HQs are not drawn"

  def map_canvas(assigns) do
    side = assigns.layer.side_cm
    half = side / 2

    assigns =
      assign(assigns,
        side: side,
        half: half,
        square: side / 10,
        font: side / 42,
        sectors: numbered_sectors(assigns.layer),
        image: "/images/tac-maps/#{assigns.layer.map}.webp"
      )

    ~H"""
    <svg
      id={@id}
      phx-hook=".GeofenceMap"
      data-tool={@tool}
      data-side={@side}
      viewBox={"#{-@half} #{-@half} #{@side} #{@side}"}
      class={[
        "block aspect-square w-full touch-none select-none rounded-2xl bg-secondary",
        @tool && "cursor-crosshair"
      ]}
      role="img"
      aria-label={gettext("Map of %{map}", map: @layer.map_name)}
    >
      <defs>
        <pattern
          id={"#{@id}-deny"}
          patternUnits="userSpaceOnUse"
          width={@side / 70}
          height={@side / 70}
          patternTransform="rotate(45)"
        >
          <rect
            width={@side / 70}
            height={@side / 70}
            style="fill: var(--color-error); fill-opacity: 0.16"
          />
          <rect
            width={@side / 230}
            height={@side / 70}
            style="fill: var(--color-error); fill-opacity: 0.55"
          />
        </pattern>
      </defs>

      <image
        href={@image}
        x={-@half}
        y={-@half}
        width={@side}
        height={@side}
        preserveAspectRatio="none"
        opacity="0.85"
      />

      <g stroke="white" stroke-opacity="0.3">
        <line
          :for={i <- 1..9}
          x1={-@half + i * @square}
          x2={-@half + i * @square}
          y1={-@half}
          y2={@half}
          stroke-width="1"
          vector-effect="non-scaling-stroke"
        />
        <line
          :for={i <- 1..9}
          y1={-@half + i * @square}
          y2={-@half + i * @square}
          x1={-@half}
          x2={@half}
          stroke-width="1"
          vector-effect="non-scaling-stroke"
        />
      </g>

      <g fill="white" fill-opacity="0.8" font-size={@font} font-family="ui-monospace, monospace">
        <text
          :for={{letter, i} <- Enum.with_index(columns())}
          x={-@half + (i + 0.5) * @square}
          y={-@half + @font * 1.1}
          text-anchor="middle"
        >
          {letter}
        </text>
        <text
          :for={i <- 1..10}
          x={-@half + @font * 0.4}
          y={-@half + (i - 0.5) * @square + @font * 0.35}
        >
          {i}
        </text>
      </g>

      <g :for={{allies, axis, sector} <- @sectors}>
        <rect
          x={sector.bounds.x_min}
          y={sector.bounds.y_min}
          width={sector.bounds.x_max - sector.bounds.x_min}
          height={sector.bounds.y_max - sector.bounds.y_min}
          fill="none"
          stroke="white"
          stroke-opacity="0.6"
          stroke-width="1.5"
          stroke-dasharray="6 5"
          vector-effect="non-scaling-stroke"
        />
        <.sector_badge
          :for={{team, number, offset} <- badges(@team, allies, axis)}
          team={team}
          number={number}
          center={Rect.center(sector.bounds)}
          offset={offset}
          font={@font}
        />
      </g>

      <g :for={zone <- @zones} data-zone={zone.mode} data-style={zone[:style] || :normal}>
        <rect
          :for={rect <- zone.rects}
          x={rect.x_min}
          y={rect.y_min}
          width={rect.x_max - rect.x_min}
          height={rect.y_max - rect.y_min}
          style={zone_style(zone, @id)}
          stroke-width={if zone[:style] == :selected, do: "3", else: "2"}
          stroke-dasharray={if zone[:style] == :muted, do: "4 4"}
          vector-effect="non-scaling-stroke"
        />
      </g>

      <g :if={@heat != []} data-heat fill="var(--color-warning)" fill-opacity="0.18">
        <circle :for={{x, y} <- @heat} cx={x} cy={y} r={@side / 90} />
      </g>

      <polyline
        :if={length(@trail) > 1}
        data-trail
        points={Enum.map_join(@trail, " ", fn {x, y} -> "#{x},#{y}" end)}
        fill="none"
        style="stroke: var(--color-primary)"
        stroke-width="2.5"
        stroke-linejoin="round"
        vector-effect="non-scaling-stroke"
      />
      <circle
        :if={@trail != []}
        cx={elem(List.last(@trail), 0)}
        cy={elem(List.last(@trail), 1)}
        r={@side / 160}
        style="fill: var(--color-primary)"
        stroke="#0f100e"
        stroke-width="1.5"
        vector-effect="non-scaling-stroke"
      />

      <g :for={mark <- @marks} data-mark={mark.label}>
        <circle
          cx={elem(mark.position, 0)}
          cy={elem(mark.position, 1)}
          r={@side / 70}
          fill="none"
          style="stroke: var(--color-warning)"
          stroke-width="3"
          vector-effect="non-scaling-stroke"
        />
        <text
          x={elem(mark.position, 0)}
          y={elem(mark.position, 1) - @side / 55}
          text-anchor="middle"
          font-size={@font}
          font-weight="700"
          style="fill: var(--color-warning)"
          paint-order="stroke"
          stroke="#0f100e"
          stroke-width={@font / 4}
        >
          {mark.label}
        </text>
      </g>

      <.spawn_point
        :for={point <- @spawns}
        :if={point.kind != :hq}
        point={point}
        side={@side}
        font={@font}
      />

      <%= for player <- @players do %>
        <a :if={player[:href]} href={player.href} data-phx-link="redirect" data-phx-link-state="push">
          <.player_dot player={player} side={@side} font={@font} labels={@labels} />
        </a>
        <.player_dot :if={!player[:href]} player={player} side={@side} font={@font} labels={@labels} />
      <% end %>

      <g id={"#{@id}-draft"} phx-update="ignore">
        <rect
          data-hover
          class="hidden"
          style="fill: var(--color-primary); fill-opacity: 0.12; stroke: var(--color-primary)"
          stroke-width="1.5"
          stroke-dasharray="4 3"
          vector-effect="non-scaling-stroke"
          pointer-events="none"
        />
        <text
          data-hover-label
          class="hidden"
          style="fill: var(--color-primary)"
          font-size={@font * 1.1}
          font-weight="700"
          font-family="ui-monospace, monospace"
          paint-order="stroke"
          stroke="#0f100e"
          stroke-width={@font / 4}
          pointer-events="none"
        />
        <rect
          data-draft
          class="hidden"
          style="fill: var(--color-primary); fill-opacity: 0.2; stroke: var(--color-primary)"
          stroke-width="2"
          vector-effect="non-scaling-stroke"
        />
      </g>
    </svg>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".GeofenceMap">
      export default {
        mounted() {
          const svg = this.el
          const draft = svg.querySelector("[data-draft]")
          const hover = svg.querySelector("[data-hover]")
          const label = svg.querySelector("[data-hover-label]")
          const columns = "ABCDEFGHIJ"
          const at = (event) => {
            const p = svg.createSVGPoint()
            p.x = event.clientX
            p.y = event.clientY
            const r = p.matrixTransform(svg.getScreenCTM().inverse())
            return {x: Math.round(r.x), y: Math.round(r.y)}
          }
          const box = (a, b) => ({
            x: Math.min(a.x, b.x), y: Math.min(a.y, b.y),
            width: Math.abs(a.x - b.x), height: Math.abs(a.y - b.y)
          })
          const hide = () => { hover.classList.add("hidden"); label.classList.add("hidden") }
          // The cell (or ninth) under the pointer, outlined and named.
          const showCell = (point) => {
            const tool = svg.dataset.tool
            if (tool !== "cell" && tool !== "ninth") return hide()
            const side = Number(svg.dataset.side), half = side / 2, square = side / 10
            const col = Math.floor((point.x + half) / square), row = Math.floor((point.y + half) / square)
            if (col < 0 || col > 9 || row < 0 || row > 9) return hide()
            let x = -half + col * square, y = -half + row * square, size = square
            let name = columns[col] + (row + 1)
            if (tool === "ninth") {
              size = square / 3
              const c = Math.min(2, Math.floor((point.x - x) / size))
              const r = Math.min(2, Math.floor((point.y - y) / size))
              name += "." + [7, 8, 9, 4, 5, 6, 1, 2, 3][r * 3 + c]
              x += c * size
              y += r * size
            }
            for (const [k, v] of Object.entries({x, y, width: size, height: size})) hover.setAttribute(k, v)
            label.setAttribute("x", x + size / 2)
            label.setAttribute("y", y + size + side / 30)
            label.setAttribute("text-anchor", "middle")
            label.textContent = name
            hover.classList.remove("hidden")
            label.classList.remove("hidden")
          }
          svg.addEventListener("pointerleave", hide)
          svg.addEventListener("pointerdown", (event) => {
            if (!svg.dataset.tool || event.button !== 0) return
            this.start = at(event)
            this.moved = false
            svg.setPointerCapture(event.pointerId)
          })
          svg.addEventListener("pointermove", (event) => {
            const point = at(event)
            if (!this.start) return showCell(point)
            if (svg.dataset.tool !== "rect") return
            const b = box(this.start, point)
            if (b.width + b.height < Number(svg.dataset.side) / 150) return
            this.moved = true
            for (const k in b) draft.setAttribute(k, b[k])
            draft.classList.remove("hidden")
          })
          svg.addEventListener("pointerup", (event) => {
            if (!this.start) return
            const start = this.start, end = at(event)
            this.start = null
            draft.classList.add("hidden")
            if (svg.dataset.tool === "rect" && this.moved) {
              this.pushEvent("map_rect", {x0: start.x, y0: start.y, x1: end.x, y1: end.y})
            } else {
              this.pushEvent("map_click", {x: end.x, y: end.y})
            }
          })
        }
      }
    </script>
    """
  end

  # CRCON's role icons (`priv/static/images/hll/roles`, MIT), white on
  # nothing: drawn on a disc of the side's colour.
  @role_icons ~w(antitank armor armycommander artillery artilleryobserver assault
                 automaticrifleman crewman engineer gunner heavymachinegunner infantry
                 medic officer operator recon rifleman sniper spotter support tankcommander)

  @doc false
  def role_icon(role) when role in @role_icons, do: "/images/hll/roles/#{role}.png"
  def role_icon(_role), do: nil

  attr :point, :map, required: true
  attr :side, :float, required: true
  attr :font, :float, required: true

  # The game's spawn beacons, drawn: a garrison is a flag over a ringed
  # point, an outpost a triangle on a pole. In the side's colour over a dark
  # halo; faded when nobody spawned there for a few minutes.
  defp spawn_point(assigns) do
    assigns = assign(assigns, u: assigns.side / 65)

    ~H"""
    <g
      data-spawn={@point.kind}
      data-team={@point.team}
      opacity={if @point.recent?, do: "1", else: "0.5"}
      transform={"translate(#{@point.x} #{@point.y})"}
      stroke-linecap="round"
      stroke-linejoin="round"
    >
      <title>{spawn_title(@point)}</title>
      <g
        :for={{colour, width} <- [{"#0f100e", 4.5}, {team_color(@point.team), 2}]}
        style={"stroke: #{colour}; fill: #{colour}"}
        stroke-width={width}
        vector-effect="non-scaling-stroke"
      >
        <%= if @point.kind == :garrison do %>
          <circle cy={@u * 0.55} r={@u * 0.42} fill="none" vector-effect="non-scaling-stroke" />
          <circle cy={@u * 0.55} r={@u * 0.14} vector-effect="non-scaling-stroke" />
          <line y1={@u * 0.13} y2={-@u * 1.1} vector-effect="non-scaling-stroke" />
          <polygon
            points={"0,#{-@u * 1.1} #{@u * 0.95},#{-@u * 0.82} 0,#{-@u * 0.5}"}
            vector-effect="non-scaling-stroke"
          />
        <% else %>
          <line y1={-@u * 1.1} y2={@u * 0.1} vector-effect="non-scaling-stroke" />
          <polygon
            points={"#{-@u * 0.62},#{@u * 0.95} #{@u * 0.62},#{@u * 0.95} 0,#{@u * 0.05}"}
            fill="none"
            vector-effect="non-scaling-stroke"
          />
        <% end %>
      </g>
    </g>
    """
  end

  defp spawn_title(point) do
    kind =
      if point.kind == :garrison,
        do: gettext("Garrison (deduced from the spawns)"),
        else: gettext("Outpost (deduced from the spawns)")

    squads = if point.squads == [], do: "", else: " · " <> Enum.join(point.squads, ", ")
    "#{kind} · " <> ngettext("1 spawn", "%{count} spawns", point.spawns) <> squads
  end

  attr :player, :map, required: true
  attr :side, :float, required: true
  attr :font, :float, required: true
  attr :labels, :boolean, default: false

  defp player_dot(assigns) do
    icon = role_icon(assigns.player[:role])
    radius = if icon, do: assigns.side / 80, else: assigns.side / 200
    assigns = assign(assigns, icon: icon, radius: radius)

    ~H"""
    <g data-player={@player.name} data-role={@icon && @player.role}>
      <circle
        :if={@player[:prohibited?]}
        cx={elem(@player.position, 0)}
        cy={elem(@player.position, 1)}
        r={@radius * 1.6}
        fill="none"
        style="stroke: var(--color-warning)"
        stroke-width="2.5"
        vector-effect="non-scaling-stroke"
      />
      <circle
        cx={elem(@player.position, 0)}
        cy={elem(@player.position, 1)}
        r={@radius}
        style={"fill: #{team_color(@player.team)}"}
        stroke="#0f100e"
        stroke-width="1.5"
        vector-effect="non-scaling-stroke"
      >
        <title>{@player.name}</title>
      </circle>
      <image
        :if={@icon}
        href={@icon}
        x={elem(@player.position, 0) - @radius * 0.8}
        y={elem(@player.position, 1) - @radius * 0.8}
        width={@radius * 1.6}
        height={@radius * 1.6}
        pointer-events="none"
      />
      <text
        :if={@labels}
        x={elem(@player.position, 0)}
        y={elem(@player.position, 1) - @radius * 1.4}
        text-anchor="middle"
        font-size={@font * 0.6}
        fill="white"
        paint-order="stroke"
        stroke="#0f100e"
        stroke-width={@font / 6}
      >
        {@player.name}
      </text>
    </g>
    """
  end

  attr :team, :atom, required: true
  attr :number, :integer, required: true
  attr :center, :any, required: true
  attr :offset, :float, required: true
  attr :font, :float, required: true

  defp sector_badge(assigns) do
    {x, y} = assigns.center
    assigns = assign(assigns, x: x + assigns.offset * assigns.font * 1.25, y: y)

    ~H"""
    <circle
      cx={@x}
      cy={@y}
      r={@font * 1.05}
      fill="#0f100e"
      fill-opacity="0.8"
      style={"stroke: #{team_color(@team)}"}
      stroke-width="1.5"
      vector-effect="non-scaling-stroke"
    />
    <text
      x={@x}
      y={@y + @font * 0.38}
      style={"fill: #{team_color(@team)}"}
      font-size={@font * 1.05}
      font-weight="700"
      font-family="ui-sans-serif, system-ui"
      text-anchor="middle"
      data-sector={"#{@team}-#{@number}"}
    >
      {@number}
    </text>
    """
  end

  defp team_color(:allies), do: "var(--color-allies)"
  defp team_color(_axis), do: "var(--color-axis)"

  defp badges(:both, allies, axis), do: [{:allies, allies, -1.0}, {:axis, axis, 1.0}]
  defp badges(:axis, _allies, axis), do: [{:axis, axis, 0.0}]
  defp badges(_allies, allies, _axis), do: [{:allies, allies, 0.0}]

  defp zone_style(zone, id) do
    muted? = zone[:style] == :muted

    "fill: #{zone_fill(zone, id)}; fill-opacity: #{if muted?, do: 0.35, else: 1}; " <>
      "stroke: #{zone_stroke(zone)}; stroke-opacity: #{if muted?, do: 0.5, else: 1}"
  end

  defp zone_fill(%{mode: :allow}, _id),
    do: "color-mix(in srgb, var(--color-allies) 22%, transparent)"

  defp zone_fill(_deny, id), do: "url(##{id}-deny)"

  defp zone_stroke(%{style: :selected}), do: "var(--color-primary)"
  defp zone_stroke(%{mode: :allow}), do: "var(--color-allies)"
  defp zone_stroke(_deny), do: "var(--color-error)"

  defp columns, do: @columns

  # Each sector with the number the Allies and the Axis give it.
  defp numbered_sectors(layer) do
    count = length(layer.sectors)

    layer
    |> Geofence.sectors_from_home(:allies)
    |> Enum.with_index(1)
    |> Enum.map(fn {sector, n} -> {n, count + 1 - n, sector} end)
  end
end
