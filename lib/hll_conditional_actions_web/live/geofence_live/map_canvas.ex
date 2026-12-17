defmodule HllConditionalActionsWeb.GeofenceLive.MapCanvas do
  @moduledoc """
  A layer drawn as an SVG in world coordinates: the tactical map, the A–J ×
  1–10 grid, the sectors numbered from one side, the areas and the players.

  With a `tool` it is also an editor: a click sends `map_click` with the
  point in centimetres, a drag with the rectangle tool sends `map_rect`.
  """

  use HllConditionalActionsWeb, :html

  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Layer
  alias HllConditionalActions.Geofence.Rect

  @columns ~w(A B C D E F G H I J)

  attr :id, :string, required: true
  attr :layer, Layer, required: true
  attr :team, :atom, default: :allies, doc: "the side the sectors are numbered from"
  attr :zones, :list, default: [], doc: "`%{mode: :allow | :deny, rects: [Rect]}`"
  attr :players, :list, default: [], doc: "`%{name, team, position, prohibited?}`"
  attr :tool, :string, default: nil, doc: "nil for a map that only shows"

  def map_canvas(assigns) do
    side = assigns.layer.side_cm
    half = side / 2

    assigns =
      assign(assigns,
        side: side,
        half: half,
        square: side / 10,
        font: side / 42,
        sectors: numbered_sectors(assigns.layer, assigns.team),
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
        "block aspect-square w-full touch-none select-none rounded-2xl bg-[#182a35]",
        @tool && "cursor-crosshair"
      ]}
      role="img"
      aria-label={gettext("Map of %{map}", map: @layer.map_name)}
    >
      <image
        href={@image}
        x={-@half}
        y={-@half}
        width={@side}
        height={@side}
        preserveAspectRatio="none"
        opacity="0.85"
      />

      <g stroke="white" stroke-opacity="0.35" vector-effect="non-scaling-stroke">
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

      <g fill="white" fill-opacity="0.8" font-size={@font} font-family="ui-sans-serif, system-ui">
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

      <g :for={{number, sector} <- @sectors}>
        <rect
          x={sector.bounds.x_min}
          y={sector.bounds.y_min}
          width={sector.bounds.x_max - sector.bounds.x_min}
          height={sector.bounds.y_max - sector.bounds.y_min}
          fill="none"
          stroke="white"
          stroke-opacity="0.85"
          stroke-width="2"
          stroke-dasharray="6 4"
          vector-effect="non-scaling-stroke"
        />
        <circle
          cx={elem(Rect.center(sector.bounds), 0)}
          cy={elem(Rect.center(sector.bounds), 1)}
          r={@font * 1.1}
          fill="#0f172a"
          fill-opacity="0.75"
        />
        <text
          x={elem(Rect.center(sector.bounds), 0)}
          y={elem(Rect.center(sector.bounds), 1) + @font * 0.38}
          fill="white"
          font-size={@font * 1.1}
          font-weight="700"
          font-family="ui-sans-serif, system-ui"
          text-anchor="middle"
        >
          {number}
        </text>
      </g>

      <g :for={zone <- @zones}>
        <rect
          :for={rect <- zone.rects}
          data-zone={zone.mode}
          x={rect.x_min}
          y={rect.y_min}
          width={rect.x_max - rect.x_min}
          height={rect.y_max - rect.y_min}
          fill={if zone.mode == :allow, do: "#22c55e", else: "#ef4444"}
          fill-opacity={if zone.mode == :allow, do: "0.22", else: "0.38"}
          stroke={if zone.mode == :allow, do: "#4ade80", else: "#f87171"}
          stroke-width="2"
          vector-effect="non-scaling-stroke"
        />
      </g>

      <g :for={player <- @players} data-player={player.name}>
        <circle
          cx={elem(player.position, 0)}
          cy={elem(player.position, 1)}
          r={if player.prohibited?, do: @side / 130, else: @side / 200}
          fill={if player.team == :allies, do: "#60a5fa", else: "#fb7185"}
          stroke={if player.prohibited?, do: "#facc15", else: "#0f172a"}
          stroke-width={if player.prohibited?, do: "3", else: "1"}
          vector-effect="non-scaling-stroke"
        >
          <title>{player.name}</title>
        </circle>
      </g>

      <g id={"#{@id}-draft"} phx-update="ignore">
        <rect
          data-draft
          class="hidden"
          fill="#facc15"
          fill-opacity="0.25"
          stroke="#facc15"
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
          svg.addEventListener("pointerdown", (event) => {
            if (!svg.dataset.tool || event.button !== 0) return
            this.start = at(event)
            this.moved = false
            svg.setPointerCapture(event.pointerId)
          })
          svg.addEventListener("pointermove", (event) => {
            if (!this.start || svg.dataset.tool !== "rect") return
            const b = box(this.start, at(event))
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

  defp columns, do: @columns

  defp numbered_sectors(layer, team) do
    layer
    |> Geofence.sectors_from_home(team)
    |> Enum.with_index(1)
    |> Enum.map(fn {sector, n} -> {n, sector} end)
  end
end
